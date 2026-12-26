#!/usr/bin/env python3
"""Validate formal/properties.yml and render formal/PROPERTIES.md.

    formal/.venv/bin/python -I formal/scripts/properties.py check    # schema + cross-reference validation
    formal/.venv/bin/python -I formal/scripts/properties.py render   # (re)generate formal/PROPERTIES.md
    formal/.venv/bin/python -I formal/scripts/properties.py render --check   # fail if PROPERTIES.md is stale
"""
import re
import sys
from collections import Counter
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]
SRC = ROOT / "formal" / "properties.yml"
OUT = ROOT / "formal" / "PROPERTIES.md"

KINDS = {"rule", "invariant", "arithmetic", "structural"}
METHODS = {"halmos", "verus", "fuzz", "structural", "out-of-scope"}
STATUSES = {"todo", "specified", "proven", "violated", "out-of-scope"}
ID_RE = re.compile(r"^protocol/([A-Z]+)-(\d{2})$")
EXT_RE = re.compile(r"^external:[a-z0-9]+(-[a-z0-9]+)*$")
REQUIRED = ["id", "statement", "spec_ref", "kind", "method", "bounds", "assumes", "guarantees", "status", "test"]
AREAS = {
    "CFG": "OrionConfig",
    "REG": "PriceAdapterRegistry",
    "UPG": "Upgradeability",
    "LO": "LiquidityOrchestrator lifecycle",
    "CUS": "Custody",
    "VLT": "Vault accounting and flows",
    "FEE": "Fees",
    "COM": "State commitment",
}


class UniqueKeyLoader(yaml.SafeLoader):
    """SafeLoader that rejects duplicate mapping keys at every nesting level (PyYAML silently keeps the last)."""

    def construct_mapping(self, node, deep=False):
        seen = set()
        for key_node, _ in node.value:
            key = self.construct_object(key_node, deep=True)
            if key in seen:
                raise yaml.constructor.ConstructorError(
                    None, None, f"duplicate key {key!r}", key_node.start_mark
                )
            seen.add(key)
        return super().construct_mapping(node, deep)


def load():
    try:
        rows = yaml.load(SRC.read_text(), Loader=UniqueKeyLoader)
    except yaml.YAMLError as e:
        sys.exit(f"properties.yml: {e}")
    if not isinstance(rows, list):
        sys.exit("properties.yml must be a list")
    return rows


def validate(rows):
    errs = []
    bad = [n for n, r in enumerate(rows) if not isinstance(r, dict)]
    if bad:
        return [f"row {n}: must be a mapping" for n in bad]
    ids = [r.get("id") for r in rows]
    for dup, n in Counter(ids).items():
        if n > 1:
            errs.append(f"duplicate id {dup}")
    known = set(ids)
    for r in rows:
        i = r.get("id", "?")
        for k in REQUIRED:
            if k not in r:
                errs.append(f"{i}: missing field {k}")
        if not isinstance(r.get("id"), str) or not isinstance(r.get("statement"), str):
            errs.append(f"{i}: id and statement must be strings")
            continue
        if not isinstance(r.get("bounds"), dict):
            errs.append(f"{i}: bounds must be a mapping (use {{}} for none)")
            continue
        for k in ("assumes", "existing_tests"):
            v = r.get(k, [])
            if not isinstance(v, list) or not all(isinstance(x, str) for x in v):
                errs.append(f"{i}: {k} must be a list of strings")
        if any(e.startswith(f"{i}: ") and "must be" in e for e in errs):
            continue
        t = r.get("test")
        if t is not None and not (isinstance(t, str) or (isinstance(t, list) and t and all(isinstance(x, str) for x in t))):
            errs.append(f"{i}: test must be a string, a non-empty list of strings, or null")
            continue
        m = ID_RE.match(str(i))
        if not m:
            errs.append(f"{i}: id must match protocol/<AREA>-<NN>")
        elif m.group(1) not in AREAS:
            errs.append(f"{i}: unknown area {m.group(1)}")
        if r.get("kind") not in KINDS:
            errs.append(f"{i}: bad kind {r.get('kind')}")
        if r.get("method") not in METHODS:
            errs.append(f"{i}: bad method {r.get('method')}")
        if r.get("status") not in STATUSES:
            errs.append(f"{i}: bad status {r.get('status')}")
        if not isinstance(r.get("guarantees"), bool):
            errs.append(f"{i}: guarantees must be a bool")
        if r.get("method") in ("halmos", "fuzz") and not r.get("bounds"):
            errs.append(f"{i}: method {r.get('method')} needs non-empty bounds")
        for a in r.get("assumes") or []:
            if a.startswith("protocol/"):
                if a not in known:
                    errs.append(f"{i}: assumes unknown {a}")
                elif a == i:
                    errs.append(f"{i}: assumes itself")
            elif not EXT_RE.match(a):
                # public repo: no other repo's IDs, only protocol/... and external:<name>
                errs.append(f"{i}: assumption {a!r} must be protocol/<ID> or external:<name>")
        test = r.get("test")
        for one in ([test] if isinstance(test, str) else test or []):
            path, sep, fn = one.partition("::")
            f = ROOT / path
            prefixes = (f"check_{m.group(1)}_{m.group(2)}_",) if m else ()
            if (r.get("method") == "fuzz" or path.endswith(".fuzz.t.sol")) and m:
                prefixes += (f"testFuzz_{m.group(1)}_{m.group(2)}_",)
            if not f.is_file():
                errs.append(f"{i}: test file {path} not found")
            elif r.get("method") in ("halmos", "fuzz") and not (sep and fn):
                errs.append(f"{i}: {r.get('method')} test must be <file>::<function>")
            elif fn and not re.search(rf"\bfunction\s+{re.escape(fn)}\s*\(", f.read_text()):
                errs.append(f"{i}: test function {fn} is not declared in {path}")
            elif fn and m and not fn.startswith(prefixes):
                errs.append(f"{i}: test name must start with {' or '.join(prefixes)}")
        if r.get("status") == "proven" and not test:
            errs.append(f"{i}: proven requires a test")
        for t in r.get("existing_tests") or []:
            if not (ROOT / t).is_file():
                errs.append(f"{i}: existing_tests entry {t} not found")
    return errs


def cell(s):
    return " ".join(str(s).split()).replace("|", "\\|")


def render(rows):
    c_status = Counter(r["status"] for r in rows)
    c_method = Counter(r["method"] for r in rows)
    lines = [
        "<!-- GENERATED by formal/scripts/properties.py from formal/properties.yml. Do not edit. -->",
        "",
        "# Protocol property catalogue",
        "",
        "Source of truth: [`properties.yml`](properties.yml) (issue #296). Status and method definitions are in its header.",
        "Every proof is bounded: `bounds` records what each property is checked at.",
        "",
        f"{len(rows)} properties. Status: " + ", ".join(f"{n} {s}" for s, n in sorted(c_status.items())) + ". Method: "
        + ", ".join(f"{n} {m}" for m, n in sorted(c_method.items())) + ".",
        "",
    ]
    for area, title in AREAS.items():
        sel = [r for r in rows if r["id"].split("/")[1].startswith(area + "-")]
        if not sel:
            continue
        lines += [f"## {area}: {title}", "", "| ID | Statement | Kind | Method | Bounds | Assumes | Status | Existing tests |", "| --- | --- | --- | --- | --- | --- | --- | --- |"]
        for r in sel:
            bounds = ", ".join(f"{k}={v}" for k, v in (r["bounds"] or {}).items()) or "-"
            tests = [r["test"]] if isinstance(r["test"], str) else r["test"] or []
            test = " Test: " + ", ".join(f"`{t}`" for t in tests) + "." if tests else ""
            lines.append(
                "| {id} | {st}{test} | {kind} | {method} | {bounds} | {assumes} | {status} | {ex} |".format(
                    id=r["id"].split("/")[1],
                    st=cell(r["statement"]),
                    test=test,
                    kind=r["kind"],
                    method=r["method"],
                    bounds=cell(bounds),
                    assumes=cell(", ".join(a.split("/")[-1] if a.startswith("protocol/") else a for a in r["assumes"]) or "-"),
                    status=r["status"],
                    ex=cell(", ".join(f"`{t}`" for t in r.get("existing_tests") or []) or "-"),
                )
            )
        lines.append("")
    return "\n".join(lines)


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else "check"
    rows = load()
    errs = validate(rows)
    if errs:
        print("\n".join(errs))
        sys.exit(1)
    if cmd == "check":
        print(f"OK: {len(rows)} properties")
    elif cmd == "render":
        text = render(rows) + "\n"
        if "--check" in sys.argv:
            if not OUT.exists() or OUT.read_text() != text:
                sys.exit("formal/PROPERTIES.md is stale: run `render`")
            print("PROPERTIES.md up to date")
        else:
            OUT.write_text(text)
            print(f"wrote {OUT.relative_to(ROOT)}")
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
