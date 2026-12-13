#!/usr/bin/env python3
"""Run exactly the test witnesses the randomness identity-input manifest names.

A KEY-SEPARATED or SEALED-BEFORE row of scripts/rng-input-manifest.tsv rests on a test witness
(`test:<path::function>`), and a B line may name one in its reason. The gate checks that each
named test exists; this runner compiles only the witness sources (through
scripts/test-foundry-groups.py) and runs only the named functions, then requires every one of
them to have passed. It fails on a named test that did not run.

  scripts/run-rng-witness-tests.py [--list]
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def witnesses():
    r = subprocess.run([sys.executable, str(ROOT / "scripts" / "check-rng-inputs.py"), "--list-witness-tests"],
                       capture_output=True, text=True, check=True)
    out = []
    for line in r.stdout.splitlines():
        if "::" in line:
            path, fn = line.strip().split("::", 1)
            out.append((path, fn))
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--log-dir", default=".audit-test-logs/rng-witness")
    args = ap.parse_args()
    tests = witnesses()
    if args.list:
        print("\n".join(f"{p}::{f}" for p, f in tests))
        return 0
    if not tests:
        print("no witness tests named")
        return 0
    missing = [f"{p}::{f}" for p, f in tests if not (ROOT / p).is_file()]
    if missing:
        print("FAIL witness sources missing: " + ", ".join(missing))
        return 1
    files = sorted({p for p, _ in tests})
    names = sorted({f for _, f in tests})
    log_dir = ROOT / args.log_dir
    log_dir.mkdir(parents=True, exist_ok=True)
    # small compile batches: each witness source compiles the whole protocol via IR
    cmd = [sys.executable, str(ROOT / "scripts" / "test-foundry-groups.py"), "--log-dir", str(log_dir),
           "--max-sources-per-batch", "6"]
    for f in files:
        cmd += ["--file", f]
    cmd += ["--match-test", "^(?:" + "|".join(re.escape(n) for n in names) + r")\b"]
    print("running:", " ".join(cmd), flush=True)
    rc = subprocess.run(cmd, cwd=ROOT).returncode
    text = "\n".join(p.read_text(errors="replace") for p in log_dir.rglob("*.log"))
    passed = set(re.findall(r"\[PASS\]\s+(\w+)\(", text))
    failed = set(re.findall(r"\[FAIL[^\]]*\]\s+(\w+)\(", text))
    bad = [n for n in names if n not in passed or n in failed]
    for n in bad:
        print(f"FAIL witness test did not pass: {n}")
    if rc != 0 or bad:
        print(f"FAIL randomness witness tests ({len(bad)} of {len(names)} not passing, runner exit {rc})")
        return 1
    print(f"PASS all {len(names)} randomness witness tests passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
