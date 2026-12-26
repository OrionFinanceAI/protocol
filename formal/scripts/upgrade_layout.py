#!/usr/bin/env python3
"""UPG-04: storage layouts of the upgradeable contracts against the layouts deployed on mainnet.

    python -I formal/scripts/upgrade_layout.py check      # current build against formal/upgrade/mainnet-baseline.json
    python -I formal/scripts/upgrade_layout.py selftest   # the checker rejects planted layout changes
    python -I formal/scripts/upgrade_layout.py baseline --config 0x...   # regenerate the baseline from the live chain
    python -I formal/scripts/upgrade_layout.py live       # the chain still runs the recorded implementations

`check` reads the `storageLayout` of the Foundry artifacts in formal/out-forge (build with
`forge build --root . --out formal/out-forge --cache-path formal/cache-forge --extra-output storageLayout`).
Rule: every non-gap variable of the baseline keeps its declaring contract, name, slot, offset and type; no other
variable overlaps one of them (new variables may use the space of a baseline `__gap` or follow the last variable);
a struct type used by a baseline variable keeps its members. Renames must be listed in the baseline's `renames`.

`baseline` and `live` read MAINNET_RPC_URL and ETHERSCAN_API_KEY from the environment and only make read-only calls.
"""

import argparse
import json
import os
import pathlib
import subprocess
import sys
import urllib.parse
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parents[2]
BASELINE = ROOT / "formal" / "upgrade" / "mainnet-baseline.json"
ARTIFACTS = ROOT / "formal" / "out-forge"
IMPL_SLOT = "0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc"
SEL = {
    "liquidityOrchestrator": "0x3a0dad8e",
    "priceAdapterRegistry": "0x015df993",
    "transparentVaultFactory": "0x849ede23",
    "encryptedVaultFactory": "0x91a848f3",
    "vaultBeacon": "0x9d343be1",
    "implementation": "0x5c60da1b",
}


def normalize(layout):
    types = layout["types"]
    vars_ = [
        {
            "contract": e["contract"].split(":")[-1],
            "label": e["label"],
            "slot": int(e["slot"]),
            "offset": e["offset"],
            "type": types[e["type"]]["label"],
            "bytes": int(types[e["type"]]["numberOfBytes"]),
        }
        for e in layout["storage"]
    ]
    structs = {}
    for t in types.values():
        if "members" in t:
            structs[t["label"]] = [
                [m["label"], int(m["slot"]), m["offset"], types[m["type"]]["label"]] for m in t["members"]
            ]
    return {"vars": vars_, "structs": structs}


def keyed(vars_, renames):
    """(declaring contract, label, nth occurrence) -> variable; labels are mapped through `renames`."""
    seen, out = {}, {}
    for v in vars_:
        label = renames.get(v["label"], v["label"])
        n = seen.get((v["contract"], label), 0)
        seen[(v["contract"], label)] = n + 1
        out[(v["contract"], label, n)] = v
    return out


def span(v):
    start = v["slot"] * 32 + v["offset"]
    return start, start + v["bytes"]


def compare(name, base, cur, renames):
    errs = []
    cur_by_key = keyed(cur["vars"], {})
    matched = set()
    fixed = []
    for key, b in keyed(base["vars"], renames).items():
        if b["label"].startswith("__gap"):
            continue
        fixed.append(b)
        c = cur_by_key.get(key)
        if c is None:
            errs.append(f"{name}: {b['contract']}.{b['label']} (slot {b['slot']}) is missing or was renamed")
            continue
        matched.add(id(c))
        for f in ("slot", "offset", "type", "bytes"):
            if b[f] != c[f]:
                errs.append(f"{name}: {b['contract']}.{b['label']}: {f} changed from {b[f]} to {c[f]}")
    for c in cur["vars"]:
        if id(c) in matched:
            continue
        lo, hi = span(c)
        for b in fixed:
            blo, bhi = span(b)
            if lo < bhi and blo < hi:
                errs.append(f"{name}: new variable {c['contract']}.{c['label']} overlaps {b['contract']}.{b['label']}")
    for label, members in base["structs"].items():
        if label in cur["structs"] and cur["structs"][label] != members:
            errs.append(f"{name}: struct {label} changed its members")
    return errs


def current_layout(name):
    path = ARTIFACTS / f"{name}.sol" / f"{name}.json"
    if not path.is_file():
        sys.exit(f"missing artifact {path}: build with --extra-output storageLayout (see the module docstring)")
    return normalize(json.loads(path.read_text())["storageLayout"])


def cmd_check(_):
    base = json.loads(BASELINE.read_text())
    errs = []
    for name, entry in base["contracts"].items():
        errs += compare(name, entry, current_layout(name), base.get("renames", {}).get(name, {}))
    for e in errs:
        print("ERROR:", e)
    if errs:
        sys.exit(1)
    print(f"OK: {len(base['contracts'])} contracts keep the deployed storage layout (append-only)")


def cmd_selftest(_):
    def v(contract, label, slot, offset=0, typ="uint256", size=32):
        return {"contract": contract, "label": label, "slot": slot, "offset": offset, "type": typ, "bytes": size}

    base = {
        "vars": [
            v("A", "x", 0),
            v("A", "owner", 1, 0, "address", 20),
            v("A", "flag", 1, 20, "bool", 1),
            v("A", "__gap", 2, 0, "uint256[10]", 320),
            v("B", "y", 12),
            v("B", "m", 13, 0, "struct S", 64),
        ],
        "structs": {"struct S": [["a", 0, 0, "uint256"], ["b", 1, 0, "uint256"]]},
    }

    def cur(f):
        c = json.loads(json.dumps(base))
        f(c)
        return c

    def rm(c, label):
        c["vars"] = [x for x in c["vars"] if x["label"] != label]

    def put(c, label, field, value):
        for x in c["vars"]:
            if x["label"] == label:
                x[field] = value

    ok = [
        ("identical", cur(lambda c: None)),
        ("variable in the gap", cur(lambda c: c["vars"].insert(3, v("A", "z", 2)))),
        ("gap shrunk, variable in it", cur(lambda c: (put(c, "__gap", "bytes", 288), c["vars"].insert(3, v("A", "z", 2))))),
        ("appended at the end", cur(lambda c: c["vars"].append(v("B", "w", 15)))),
        ("variable in the padding of a slot", cur(lambda c: c["vars"].insert(3, v("A", "f2", 1, 21, "bool", 1)))),
    ]
    bad = [
        ("variable removed", cur(lambda c: rm(c, "y"))),
        ("variable inserted before another", cur(lambda c: (c["vars"].insert(4, v("B", "w", 12)), put(c, "y", "slot", 13)))),
        ("slot changed", cur(lambda c: put(c, "y", "slot", 13))),
        ("offset changed", cur(lambda c: put(c, "flag", "offset", 21))),
        ("type changed", cur(lambda c: put(c, "x", "type", "uint128"))),
        ("size changed", cur(lambda c: put(c, "x", "bytes", 16))),
        ("renamed without a rename entry", cur(lambda c: put(c, "x", "label", "x2"))),
        ("gap overgrown over a variable", cur(lambda c: c["vars"].insert(3, v("A", "z", 12)))),
        ("struct member added", cur(lambda c: c["structs"]["struct S"].append(["c", 2, 0, "uint256"]))),
        ("declaring contract changed", cur(lambda c: put(c, "y", "contract", "C"))),
    ]
    failures = []
    for label, c in ok:
        if compare("T", base, c, {}):
            failures.append(f"rejected a valid change: {label}")
    for label, c in bad:
        if not compare("T", base, c, {}):
            failures.append(f"accepted an invalid change: {label}")
    if compare("T", base, cur(lambda c: put(c, "x", "label", "x2")), {"x": "x2"}):
        failures.append("rename entry not honoured")
    for f in failures:
        print("ERROR:", f)
    if failures:
        sys.exit(1)
    print(f"OK: {len(ok)} valid and {len(bad)} invalid layout changes classified correctly")


def rpc(method, params):
    req = urllib.request.Request(
        os.environ["MAINNET_RPC_URL"],
        json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode(),
        {"content-type": "application/json"},
    )
    return json.load(urllib.request.urlopen(req, timeout=60))["result"]


def addr_of(word):
    return "0x" + word[-40:]


def call_addr(to, name):
    return addr_of(rpc("eth_call", [{"to": to, "data": SEL[name]}, "latest"]))


def impl_of(proxy):
    return addr_of(rpc("eth_getStorageAt", [proxy, IMPL_SLOT, "latest"]))


def etherscan(address):
    q = urllib.parse.urlencode(
        {"chainid": 1, "module": "contract", "action": "getsourcecode", "address": address, "apikey": os.environ["ETHERSCAN_API_KEY"]}
    )
    return json.load(urllib.request.urlopen("https://api.etherscan.io/v2/api?" + q, timeout=60))["result"][0]


def find_solc(version):
    if os.environ.get("SOLC"):
        return os.environ["SOLC"]
    for p in pathlib.Path.home().glob(f"Library/Caches/hardhat-nodejs/compilers-v*/*/solc-*-{version}"):
        return str(p)
    for p in pathlib.Path.home().glob(f".svm/*/solc-{version.split('+')[0].lstrip('v')}"):
        return str(p)
    sys.exit(f"no solc {version} found: set SOLC to its path")


def live_contracts(config):
    out = {"OrionConfig": (config, "proxy")}
    out["LiquidityOrchestrator"] = (call_addr(config, "liquidityOrchestrator"), "proxy")
    out["PriceAdapterRegistry"] = (call_addr(config, "priceAdapterRegistry"), "proxy")
    for kind in ("Transparent", "Encrypted"):
        factory = call_addr(config, f"{kind.lower()}VaultFactory")
        out[f"{kind}VaultFactory"] = (factory, "proxy")
        out[f"Orion{kind}Vault"] = (call_addr(factory, "vaultBeacon"), "beacon")
    return out


def cmd_baseline(args):
    contracts, cache = {}, {}
    for name, (addr, kind) in live_contracts(args.config).items():
        impl = impl_of(addr) if kind == "proxy" else call_addr(addr, "implementation")
        info = etherscan(impl)
        if info["ContractName"] != name:
            sys.exit(f"{impl} is {info['ContractName']}, expected {name}")
        source = json.loads(info["SourceCode"][1:-1])
        source["settings"]["outputSelection"] = {"*": {"*": ["storageLayout"]}}
        key = json.dumps(source, sort_keys=True)
        if key not in cache:
            solc = find_solc(info["CompilerVersion"])
            run = subprocess.run([solc, "--standard-json"], input=key, capture_output=True, text=True, check=False)
            result = json.loads(run.stdout)
            if any(e["severity"] == "error" for e in result.get("errors", [])):
                sys.exit(result["errors"][0]["formattedMessage"])
            cache[key] = result["contracts"]
        found = [c[name] for path, c in cache[key].items() if name in c and path.endswith(f"/{name}.sol")]
        package = next(p for p in source["sources"] if p.endswith(f"/{name}.sol")).split("/contracts/")[0]
        contracts[name] = {
            kind: addr,
            "implementation": impl,
            "package": package.removeprefix("npm/"),
            "compiler": info["CompilerVersion"],
            **normalize(found[0]["storageLayout"]),
        }
    old = json.loads(BASELINE.read_text()).get("renames", {}) if BASELINE.is_file() else {}
    BASELINE.write_text(
        json.dumps(
            {
                "chainId": 1,
                "config": args.config,
                "source": "storage layouts compiled from the Etherscan-verified sources of the live implementations",
                "contracts": contracts,
                "renames": old,
            },
            indent=2,
        )
        + "\n"
    )
    print(f"wrote {BASELINE.relative_to(ROOT)}: {len(contracts)} contracts")


def cmd_live(_):
    base = json.loads(BASELINE.read_text())
    errs = []
    for name, (addr, kind) in live_contracts(base["config"]).items():
        entry = base["contracts"][name]
        impl = impl_of(addr) if kind == "proxy" else call_addr(addr, "implementation")
        if impl != entry["implementation"] or addr != entry[kind]:
            errs.append(f"{name}: the chain runs {impl} behind {addr}, the baseline records {entry['implementation']}")
    for e in errs:
        print("ERROR:", e)
    if errs:
        sys.exit(1)
    print("OK: the live implementations are the recorded ones")


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(required=True)
    sub.add_parser("check").set_defaults(fn=cmd_check)
    sub.add_parser("selftest").set_defaults(fn=cmd_selftest)
    sub.add_parser("live").set_defaults(fn=cmd_live)
    b = sub.add_parser("baseline")
    b.add_argument("--config", required=True)
    b.set_defaults(fn=cmd_baseline)
    args = p.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
