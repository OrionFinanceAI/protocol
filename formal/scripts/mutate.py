#!/usr/bin/env python3
"""Mutation testing of the Halmos proofs (#302).

`formal/mutations.json` lists contract mutations. A mutant is *caught* when at least one of its listed proofs FAILS on the
mutated contract; it *survived* when all of them PASS; it is *inconclusive* on timeout, error or a missing result. The
score is caught / total. Mutations are applied to a temporary copy of the working tree, never to the tree itself.

    python -I formal/scripts/mutate.py check                 # every mutation still applies and names existing proofs
    python -I formal/scripts/mutate.py list                  # ids, as a GitHub matrix (JSON)
    python -I formal/scripts/mutate.py run <id> [--report r.json]
    python -I formal/scripts/mutate.py score r1.json r2.json ... [--summary out.md] [--min 1.0]
"""

import argparse
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[2]
MUTATIONS = ROOT / "formal" / "mutations.json"
MANIFEST = ROOT / "formal" / "ci" / "tiers.json"
HALMOS = ROOT / "formal" / ".venv" / "bin" / "halmos"
RESULT = re.compile(r"^\[(PASS|FAIL|TIMEOUT|ERROR)\]\s+(\w+)\(")
MODEL_FLAGS = ["--forge-build-out", "formal/out-model", "--solver", "cvc5-int", "--solver-timeout-assertion", "300000"]
COPY = ("contracts", "formal/test", "formal/model", "foundry.toml", "halmos.toml", "package.json")


def mutants():
    return json.loads(MUTATIONS.read_text())["mutants"]


def get(mid):
    for m in mutants():
        if m["id"] == mid:
            return m
    sys.exit(f"unknown mutant {mid}")


def cmd_check(_):
    errs, seen = [], set()
    manifest = json.loads(MANIFEST.read_text())["tests"]
    for m in mutants():
        if m["id"] in seen:
            errs.append(f"duplicate id {m['id']}")
        seen.add(m["id"])
        path = ROOT / m["file"]
        if not path.is_file() or m["old"] not in path.read_text():
            errs.append(f"{m['id']}: the replaced text is not in {m['file']} any more")
        if m["old"] == m["new"]:
            errs.append(f"{m['id']}: old and new are equal")
        for t in m["tests"]:
            hits = [x for x in manifest if x["contract"] == t["contract"] and x["function"].startswith(t["function"])]
            if not hits:
                errs.append(f"{m['id']}: no proof {t['contract']}.{t['function']}")
            elif any((x["tier"] == "model") != (m["build"] == "model") for x in hits):
                errs.append(f"{m['id']}: build {m['build']} does not match {t['contract']}")
    for e in errs:
        print("ERROR:", e)
    if errs:
        sys.exit(1)
    print(f"OK: {len(seen)} mutations")


def cmd_list(_):
    print(json.dumps({"include": [{"id": m["id"]} for m in mutants()]}))


def make_copy():
    tmp = pathlib.Path(tempfile.mkdtemp(prefix="mutant-"))
    for item in COPY:
        src = ROOT / item
        dst = tmp / item
        dst.parent.mkdir(parents=True, exist_ok=True)
        if src.is_dir():
            shutil.copytree(src, dst)
        else:
            shutil.copy2(src, dst)
    (tmp / "node_modules").symlink_to(ROOT / "node_modules")
    return tmp


def run_halmos(tmp, test, build):
    regex = "^" + test["function"]
    cmd = [str(HALMOS), "--contract", test["contract"], "--function", regex, "--early-exit"]
    env = dict(os.environ)
    if build == "model":
        cmd += MODEL_FLAGS
        env["FOUNDRY_PROFILE"] = "model"
        env.setdefault("HALMOS_ALLOW_DOWNLOAD", "1")
    proc = subprocess.run(cmd, cwd=tmp, env=env, capture_output=True, text=True)
    out = re.sub(r"\x1b\[[0-9;]*m", "", proc.stdout + proc.stderr)
    return [RESULT.match(line).groups() for line in out.splitlines() if RESULT.match(line)], proc.returncode


def expected_functions(test):
    manifest = json.loads(MANIFEST.read_text())["tests"]
    return {
        x["function"]
        for x in manifest
        if x["contract"] == test["contract"] and x["function"].startswith(test["function"])
    }


def cmd_run(args):
    m = get(args.id)
    t0 = time.time()
    tmp = make_copy()
    try:
        target = tmp / m["file"]
        text = target.read_text()
        if m["old"] not in text:
            sys.exit(f"{m['id']}: the replaced text is not in {m['file']}")
        target.write_text(text.replace(m["old"], m["new"], 1))
        results, outcome = [], "survived"
        for test in m["tests"]:
            res, code = run_halmos(tmp, test, m["build"])
            results.append({"test": f"{test['contract']}.{test['function']}", "results": [{"function": f, "status": s} for s, f in res]})
            if any(s == "FAIL" for s, _ in res):
                outcome = "caught"
                break
            passed = {f for s, f in res if s == "PASS"}
            complete = expected_functions(test) <= passed and all(s == "PASS" for s, _ in res)
            if not complete or code != 0:
                outcome = "inconclusive"
        report = {"id": m["id"], "outcome": outcome, "tests": results, "seconds": round(time.time() - t0)}
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    print(json.dumps(report))
    if args.report:
        pathlib.Path(args.report).write_text(json.dumps(report, indent=2))


def cmd_score(args):
    reports = []
    for p in args.reports:
        reports.append(json.loads(pathlib.Path(p).read_text()))
    total = len(mutants())
    by = {r["id"]: r for r in reports}
    caught = sum(1 for r in by.values() if r["outcome"] == "caught")
    missing = [m["id"] for m in mutants() if m["id"] not in by]
    bad = [r for r in by.values() if r["outcome"] != "caught"]
    score = caught / total if total else 1.0
    lines = [
        "## Mutation score",
        "",
        f"**{caught}/{total} caught ({score:.1%})**, {len(missing)} not run, {len(bad)} survived or inconclusive.",
        "",
    ]
    if bad or missing:
        lines += ["| Mutant | Outcome |", "| --- | --- |"]
        lines += [f"| {r['id']} | {r['outcome']} |" for r in sorted(bad, key=lambda r: r["id"])]
        lines += [f"| {i} | not run |" for i in missing]
    text = "\n".join(lines) + "\n"
    print(text)
    if args.summary:
        pathlib.Path(args.summary).write_text(text)
    sys.exit(0 if score >= args.min else 1)


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(required=True)
    sub.add_parser("check").set_defaults(fn=cmd_check)
    sub.add_parser("list").set_defaults(fn=cmd_list)
    r = sub.add_parser("run")
    r.add_argument("id")
    r.add_argument("--report")
    r.set_defaults(fn=cmd_run)
    s = sub.add_parser("score")
    s.add_argument("reports", nargs="+")
    s.add_argument("--summary")
    s.add_argument("--min", type=float, default=1.0)
    s.set_defaults(fn=cmd_score)
    args = p.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
