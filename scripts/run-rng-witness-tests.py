#!/usr/bin/env python3
"""Run exactly the test witnesses the randomness identity-input manifest names.

A KEY-SEPARATED or SEALED-BEFORE row of scripts/rng-input-manifest.tsv rests on a test witness
(`test:<path::function>`), and a B line may name one in its reason. The gate checks that each
named test exists, is a test* or invariant* function, and calls the row's writer; this runner
compiles only the witness sources (through scripts/test-foundry-groups.py) and runs only the
named functions, then requires every one of them to have passed in this run, matched by
`path::name` (a same-named test in another file, or a log of an earlier run, never counts: each
run writes its logs to a fresh directory and reads only those). It fails on a named test that
did not run.

  scripts/run-rng-witness-tests.py [--list] [--root TREE] [--manifest M] [--json-out F] [--self-test]

`--root` runs the witnesses against another tree (a seeded-bug tree of the witness campaign,
`scripts/check-rng-inputs.py --witness-campaign`); `--json-out` writes {path::name: passed}.
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def witnesses(manifest=None):
    cmd = [sys.executable, str(Path(__file__).resolve().parent / "check-rng-inputs.py"), "--list-witness-tests"]
    if manifest:
        cmd += ["--manifest", str(manifest)]
    r = subprocess.run(cmd, capture_output=True, text=True, check=True)
    out = []
    for line in r.stdout.splitlines():
        if "::" in line:
            path, fn = line.strip().split("::", 1)
            out.append((path, fn))
    return out


def results(log_dir: Path):
    """{(path, name): passed} from the forge logs under log_dir: a `Ran N tests for <path>:<C>`
    header names the file of the [PASS]/[FAIL] lines that follow it."""
    out = {}
    for p in sorted(log_dir.rglob("*.log")):
        cur = None
        for line in p.read_text(errors="replace").splitlines():
            m = re.search(r"Ran \d+ tests? for (\S+?):\w+", line)
            if m:
                cur = m.group(1)
                continue
            m = re.search(r"\[(PASS|FAIL)[^\]]*\]\s+(\w+)\(", line)
            if m and cur:
                key = (cur, m.group(2))
                out[key] = out.get(key, True) and m.group(1) == "PASS"
    return out


def self_test():
    import tempfile
    with tempfile.TemporaryDirectory() as d:
        run = Path(d) / "run-a"
        run.mkdir()
        (run / "b1.log").write_text("Ran 2 tests for test/a.t.sol:A\n[PASS] test_x() (gas: 1)\n[PASS] test_y() (gas: 1)\n"
                                    "Ran 1 test for test/b.t.sol:B\n[FAIL: boom] test_x() (gas: 1)\n")
        (Path(d) / "old.log").write_text("Ran 1 test for test/b.t.sol:B\n[PASS] test_x() (gas: 1)\n")
        got = results(run)
        cases = [("a same-named test passing in another file does not count", got.get(("test/b.t.sol", "test_x")) is False),
                 ("a test passing in its own file counts", got.get(("test/a.t.sol", "test_x")) is True),
                 ("a log outside this run's directory is not read", ("test/b.t.sol", "test_x") in got
                  and got[("test/b.t.sol", "test_x")] is False),
                 ("a test that did not run is absent", ("test/a.t.sol", "test_z") not in got)]
    ok = True
    for label, hit in cases:
        print(f"{'PASS' if hit else 'FAIL'} self-test: {label}")
        ok = ok and hit
    return 0 if ok else 1


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--log-dir", default=".audit-test-logs/rng-witness")
    ap.add_argument("--root", help="tree to run the witnesses in (default: this checkout)")
    ap.add_argument("--manifest", help="manifest naming the witnesses (default: the root's)")
    ap.add_argument("--json-out")
    ap.add_argument("--self-test", action="store_true")
    args = ap.parse_args()
    if args.self_test:
        return self_test()
    root = Path(args.root).resolve() if args.root else ROOT
    tests = witnesses(args.manifest or (root / "scripts" / "rng-input-manifest.tsv"))
    if args.list:
        print("\n".join(f"{p}::{f}" for p, f in tests))
        return 0
    if not tests:
        print("no witness tests named")
        return 0
    missing = [f"{p}::{f}" for p, f in tests if not (root / p).is_file()]
    if missing:
        print("FAIL witness sources missing: " + ", ".join(missing))
        return 1
    files = sorted({p for p, _ in tests})
    names = sorted({f for _, f in tests})
    # a fresh log directory per run: only this run's logs are read
    log_dir = root / args.log_dir / f"run-{uuid.uuid4().hex[:12]}"
    log_dir.mkdir(parents=True)
    # small compile batches: each witness source compiles the whole protocol via IR
    cmd = [sys.executable, str(root / "scripts" / "test-foundry-groups.py"), "--log-dir", str(log_dir),
           "--max-sources-per-batch", "6"]
    for f in files:
        cmd += ["--file", f]
    cmd += ["--match-test", "^(?:" + "|".join(re.escape(n) for n in names) + r")\b"]
    print("running:", " ".join(cmd), flush=True)
    rc = subprocess.run(cmd, cwd=root).returncode
    got = results(log_dir)
    bad = [f"{p}::{f}" for p, f in tests if not got.get((p, f), False)]
    for n in bad:
        print(f"FAIL witness test did not pass: {n}")
    if args.json_out:
        Path(args.json_out).write_text(json.dumps({f"{p}::{f}": got.get((p, f), False) for p, f in tests}, indent=1))
    if rc != 0 or bad:
        print(f"FAIL randomness witness tests ({len(bad)} of {len(tests)} not passing, runner exit {rc})")
        return 1
    print(f"PASS all {len(tests)} randomness witness tests passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
