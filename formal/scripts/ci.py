#!/usr/bin/env python3
"""CI driver for the Halmos proofs (#302).

The manifest `formal/ci/tiers.json` lists every `check_*` function once, with the contract it runs in, the build it needs
(`default` or `model`), a tier (`fast` runs on every pull request, `slow` and `model` run on the schedule, one job each) and
an estimated run time in minutes. `check` fails if the manifest and the test sources disagree, so a new proof cannot be left
out of CI by accident. `run` executes a selection and exits non-zero unless every selected function PASSED.

    python -I formal/scripts/ci.py check
    python -I formal/scripts/ci.py sync                      # add new functions as `fast`, drop removed ones
    python -I formal/scripts/ci.py matrix slow|model         # GitHub matrix (JSON) for the scheduled workflow
    python -I formal/scripts/ci.py run fast                  # all fast proofs, one Halmos call per contract
    python -I formal/scripts/ci.py run slow --id <contract>.<function>
    python -I formal/scripts/ci.py run model --id <contract>
"""

import argparse
import json
import os
import pathlib
import re
import subprocess
import sys
import time

ROOT = pathlib.Path(__file__).resolve().parents[2]
TESTS = ROOT / "formal" / "test"
MANIFEST = ROOT / "formal" / "ci" / "tiers.json"
HALMOS = ROOT / "formal" / ".venv" / "bin" / "halmos"
MODEL_FLAGS = [
    "--forge-build-out",
    "formal/out-model",
    "--solver",
    "cvc5-int",
    "--solver-timeout-assertion",
    "600000",
]
RESULT = re.compile(r"^\[(PASS|FAIL|TIMEOUT|ERROR)\]\s+(\w+)\(.*?time:\s*([\d.]+)s")
TIERS = ("fast", "slow", "model")


def parse_sources():
    """Map contract -> {"build", "functions"} from the Halmos test sources (concrete contracts only)."""
    contracts = {}
    for path in sorted(TESTS.glob("*.sol")):
        if path.name.endswith(".fuzz.t.sol"):
            continue
        current = None
        for line in path.read_text().splitlines():
            m = re.match(r"^(abstract\s+)?contract\s+(\w+)(?:\s+is\s+([\w,\s]+?))?\s*\{", line)
            if m:
                current = m.group(2)
                bases = [b.strip() for b in (m.group(3) or "").split(",") if b.strip()]
                contracts[current] = {
                    "abstract": bool(m.group(1)),
                    "bases": bases,
                    "own": [],
                    "file": path.name,
                }
                continue
            f = re.match(r"^\s*function\s+(check_\w+)\s*\(", line)
            if f and current:
                contracts[current]["own"].append(f.group(1))
    out = {}
    for name, c in contracts.items():
        if c["abstract"]:
            continue
        model = "Model" in name
        fns = list(c["own"])
        if not model:
            stack = list(c["bases"])
            while stack:
                b = stack.pop()
                if b in contracts and contracts[b]["abstract"]:
                    fns += contracts[b]["own"]
                    stack += contracts[b]["bases"]
        if fns:
            out[name] = {"build": "model" if model else "default", "functions": sorted(set(fns)), "file": c["file"]}
    return out


def load():
    return json.loads(MANIFEST.read_text())


def save(data):
    data["tests"].sort(key=lambda t: (t["contract"], t["function"]))
    MANIFEST.write_text(json.dumps(data, indent=2) + "\n")


def source_ids():
    return {(c, f): info["build"] for c, info in parse_sources().items() for f in info["functions"]}


def cmd_check(_):
    src = source_ids()
    data = load()
    errs = []
    listed = {}
    for t in data["tests"]:
        key = (t["contract"], t["function"])
        if key in listed:
            errs.append(f"duplicate {key[0]}.{key[1]}")
        listed[key] = t
        if t["tier"] not in TIERS:
            errs.append(f"{key[0]}.{key[1]}: unknown tier {t['tier']}")
        if key in src and (src[key] == "model") != (t["tier"] == "model"):
            errs.append(f"{key[0]}.{key[1]}: tier {t['tier']} does not match the {src[key]} build")
    for key in sorted(set(src) - set(listed)):
        errs.append(f"{key[0]}.{key[1]} is not in the manifest (run `ci.py sync`)")
    for key in sorted(set(listed) - set(src)):
        errs.append(f"{key[0]}.{key[1]} is in the manifest but not in the sources (run `ci.py sync`)")
    for e in errs:
        print("ERROR:", e)
    if errs:
        sys.exit(1)
    counts = {t: sum(1 for x in data["tests"] if x["tier"] == t) for t in TIERS}
    print(f"OK: {len(listed)} proofs ({counts['fast']} fast, {counts['slow']} slow, {counts['model']} model)")


def cmd_sync(_):
    src = source_ids()
    data = load()
    kept = [t for t in data["tests"] if (t["contract"], t["function"]) in src]
    have = {(t["contract"], t["function"]) for t in kept}
    for (c, f), build in sorted(src.items()):
        if (c, f) not in have:
            kept.append({"contract": c, "function": f, "tier": "model" if build == "model" else "fast", "minutes": 1})
    data["tests"] = kept
    save(data)
    cmd_check(None)


def select(tier, only):
    """Proofs of a tier; `only` is `Contract.function`, or just `Contract` for the model tier (one build per contract)."""
    data = load()
    tests = [t for t in data["tests"] if t["tier"] == tier]
    if only:
        if tier == "model":
            tests = [t for t in tests if t["contract"] == only]
        else:
            tests = [t for t in tests if f"{t['contract']}.{t['function']}" == only]
        if not tests:
            sys.exit(f"no {tier} proof named {only}")
    return tests


def cmd_matrix(args):
    tests = select(args.tier, None)
    if args.tier == "model":
        groups = {}
        for t in tests:
            groups[t["contract"]] = groups.get(t["contract"], 0) + t["minutes"]
        include = [{"id": c, "minutes": m} for c, m in sorted(groups.items())]
    else:
        include = [{"id": f"{t['contract']}.{t['function']}", "minutes": t["minutes"]} for t in tests]
    print(json.dumps({"include": include}))


def halmos_call(contract, functions, build):
    regex = "^(" + "|".join(functions) + ")\\("
    cmd = [str(HALMOS), "--contract", contract, "--function", regex]
    env = dict(os.environ)
    if build == "model":
        cmd += MODEL_FLAGS
        env["FOUNDRY_PROFILE"] = "model"
        env.setdefault("HALMOS_ALLOW_DOWNLOAD", "1")
    t0 = time.time()
    proc = subprocess.run(cmd, cwd=ROOT, env=env, capture_output=True, text=True)
    out = re.sub(r"\x1b\[[0-9;]*m", "", proc.stdout + proc.stderr)
    results = {}
    for line in out.splitlines():
        m = RESULT.match(line)
        if m:
            results[m.group(2)] = {"status": m.group(1), "seconds": float(m.group(3))}
    return proc.returncode, results, out, time.time() - t0


def cmd_run(args):
    tests = select(args.tier, args.id)
    by_contract = {}
    for t in tests:
        by_contract.setdefault((t["contract"], "model" if t["tier"] == "model" else "default"), []).append(t["function"])
    report, failed = [], False
    for (contract, build), fns in sorted(by_contract.items()):
        print(f"::group::{contract} ({len(fns)} proofs, {build} build)", flush=True)
        rc, results, out, secs = halmos_call(contract, fns, build)
        print(out[-4000:] if rc or any(r["status"] != "PASS" for r in results.values()) else "", flush=True)
        for fn in fns:
            r = results.get(fn)
            status = r["status"] if r else "MISSING"
            report.append({"contract": contract, "function": fn, "status": status, "seconds": r["seconds"] if r else None})
            print(f"{status:8} {contract}.{fn}" + (f" ({r['seconds']:.0f}s)" if r else ""), flush=True)
            failed |= status != "PASS"
        print(f"::endgroup:: {contract} took {secs:.0f}s", flush=True)
    if args.report:
        pathlib.Path(args.report).write_text(json.dumps({"commit": os.environ.get("GITHUB_SHA", ""), "results": report}, indent=2))
    n_pass = sum(1 for r in report if r["status"] == "PASS")
    print(f"{n_pass}/{len(report)} proofs passed")
    sys.exit(1 if failed else 0)


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(required=True)
    sub.add_parser("check").set_defaults(fn=cmd_check)
    sub.add_parser("sync").set_defaults(fn=cmd_sync)
    m = sub.add_parser("matrix")
    m.add_argument("tier", choices=("slow", "model"))
    m.set_defaults(fn=cmd_matrix)
    r = sub.add_parser("run")
    r.add_argument("tier", choices=TIERS)
    r.add_argument("--id")
    r.add_argument("--report")
    r.set_defaults(fn=cmd_run)
    args = p.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
