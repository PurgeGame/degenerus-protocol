#!/usr/bin/env python3
"""Baseline ratchet for the identity-input gate (scripts/check-rng-inputs.py).

The identity-input gate fails on every unsettled row. This check compares one gate run against a
recorded baseline and fails only on what the baseline does not already hold, so CI stays red for
new rows and green for the recorded ones. It is a regression check, not a proof: rows recorded in
the baseline are still unsettled, and docs/audit/RNG-GATE-STATUS.md states what they are.

Inputs: the gate's `--json-out` file (failures with code, d, v, w; summary.unsure maps
"input<TAB>writer" to the decisions it is UNSURE on) and the facts the gate ran on (for each
decision's live D line: level and rendered inputs with sides and mixing marks).

The baseline (gzipped JSON, no texts) holds
  failures   a 64-bit hash of every failure key (code, d, v, w), I-10 excepted (UNSURE rows are
             held per decision below); a failure whose d, v and w are all empty (a manifest-line
             failure such as I-02, I-03, I-14) adds its text with line numbers removed;
  decisions  per decision (64-bit hash of its id): a hash of its live D line, and a hash of its
             sorted UNSURE (input, writer) pairs.

The check fails when
  - a failure key is not in the baseline;
  - a decision is not in the baseline;
  - a decision's UNSURE-pair hash differs from the baseline (any change: a pair set that only
    shrank cannot be told apart from a changed one by its hash; re-record after review);
  - a decision's D-line hash differs and the decision still has an UNSURE row or a failure.
Removed failure keys, removed decisions and changed D lines with nothing unsettled are reported
and pass. A missing, unreadable or foreign baseline fails. The exit code is the verdict.

Usage:
  scripts/check-rng-baseline.py --gate-json g.json --facts f.json|<forge-out> [--baseline b.json.gz]
  scripts/check-rng-baseline.py --gate-json g.json --facts ... --write    record the baseline
  scripts/check-rng-baseline.py --self-test

Re-baseline (after the new rows are reviewed): run the gate with --json-out on a fresh facts
build, then this script with --write, and commit docs/audit/rng-gate-baseline.json.gz.
"""

from __future__ import annotations

import argparse
import gzip
import hashlib
import importlib.util
import json
import re
import sys
import tempfile
from collections import defaultdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "lib"))
from rng_gates import GREEN, NC, RED, ROOT  # noqa: E402

BASELINE = ROOT / "docs" / "audit" / "rng-gate-baseline.json.gz"
FORMAT = "rng-gate-baseline/1"
SHOW = 50


def _gate_module():
    spec = importlib.util.spec_from_file_location("check_rng_inputs", ROOT / "scripts" / "check-rng-inputs.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


_GATE = None


def rendered_inputs(d):
    """The gate's own rendering of a decision's inputs (sides and mixing marks)."""
    global _GATE
    if _GATE is None:
        _GATE = _gate_module()
    return _GATE.rendered_inputs(d)


def h64(s: str) -> str:
    return hashlib.blake2b(s.encode(), digest_size=8).hexdigest()


LINE_NO = re.compile(r"\bline \d+")


def failure_key(f) -> str | None:
    """The key a failure is recorded under, or None for I-10 (held per decision)."""
    if f.get("code") == "I-10":
        return None
    parts = [f.get("code", ""), f.get("d", ""), f.get("v", ""), f.get("w", "")]
    if not any(parts[1:]):
        parts.append(LINE_NO.sub("line #", f.get("text", "")))
    return h64("\x1f".join(parts))


def d_line(d) -> str:
    return h64(f"{d['level']}\t{rendered_inputs(d)}")


def unsure_pairs(gate) -> dict:
    """decision id -> sorted [(input, writer)] the gate left UNSURE on it."""
    per = defaultdict(set)
    for vw, ds in gate["summary"]["unsure"].items():
        v, w = vw.split("\t", 1)
        for did in ds:
            per[did].add((v, w))
    return {did: sorted(p) for did, p in per.items()}


def _pairs_hash(pairs) -> str:
    return h64("\n".join(f"{v}\t{w}" for v, w in pairs)) if pairs else ""


def gate_problem(gate) -> str:
    if not isinstance(gate, dict) or not isinstance(gate.get("failures"), list):
        return "the gate output has no failure list"
    if not isinstance(gate.get("summary"), dict) or not isinstance(gate["summary"].get("unsure"), dict):
        return ("the gate output has no row summary (the gate stopped before classifying rows: an analysis "
                "error or an unresolved site)")
    return ""


def build(gate, facts) -> dict:
    """The baseline of one gate run."""
    unsure = unsure_pairs(gate)
    keys = {k for k in map(failure_key, gate["failures"]) if k}
    decisions = {}
    for d in facts["decisions"]:
        decisions[h64(d["id"])] = [d_line(d), _pairs_hash(unsure.get(d["id"], []))]
    return {"format": FORMAT, "facts_digest": facts.get("digest", ""),
            "counts": {"failures": len(gate["failures"]), "failure_keys": len(keys), "decisions": len(decisions),
                       "unsure_pairs": len(gate["summary"]["unsure"]),
                       "unsure_rows": sum(len(p) for p in unsure.values())},
            "failures": sorted(keys), "decisions": dict(sorted(decisions.items()))}


def compare(base, gate, facts):
    """(failures, reports): failures are lines that fail the check, reports pass."""
    fails, reports = [], []
    unsure = unsure_pairs(gate)
    bf = set(base["failures"])
    live_keys = {}
    failed_d = set()
    for f in gate["failures"]:
        if f.get("d"):
            failed_d.add(f["d"])
        k = failure_key(f)
        if k:
            live_keys.setdefault(k, f)
    for k, f in live_keys.items():
        if k not in bf:
            fails.append(f"new failure {f.get('code')}: {f.get('text', '')[:300]}")
    gone = bf - set(live_keys)
    if gone:
        reports.append(f"{len(gone)} recorded failure keys no longer fail (re-record with --write to tighten)")
    bd = base["decisions"]
    seen = set()
    changed_ok = 0
    for d in facts["decisions"]:
        hd = h64(d["id"])
        seen.add(hd)
        rec = bd.get(hd)
        pairs = unsure.get(d["id"], [])
        if rec is None:
            fails.append(f"new decision {d['id']} ({d['level']}; {len(pairs)} UNSURE rows"
                         + (", with failures" if d["id"] in failed_d else "") + ")")
            continue
        if rec[1] != _pairs_hash(pairs):
            fails.append(f"UNSURE (input, writer) set of {d['id']} changed: now {len(pairs)} pairs"
                         + (f" ({'; '.join(f'{v} by {w}' for v, w in pairs[:3])}"
                            + (" ..." if len(pairs) > 3 else "") + ")" if pairs else ""))
        if rec[0] != d_line(d):
            if pairs or d["id"] in failed_d:
                fails.append(f"D line of {d['id']} changed (level {d['level']}, inputs [{rendered_inputs(d)[:200]}]) "
                             f"and it still has {len(pairs)} UNSURE rows"
                             + (" and failures" if d["id"] in failed_d else ""))
            else:
                changed_ok += 1
    if changed_ok:
        reports.append(f"{changed_ok} decisions changed their D line and have nothing unsettled")
    gone_d = set(bd) - seen
    if gone_d:
        reports.append(f"{len(gone_d)} recorded decisions are no longer live")
    if base.get("facts_digest") and facts.get("digest") and base["facts_digest"] != facts["digest"]:
        reports.append(f"facts digest {facts['digest'][:16]} differs from the baseline's {base['facts_digest'][:16]}")
    return fails, reports


def dump(base) -> bytes:
    raw = json.dumps(base, sort_keys=True, separators=(",", ":")).encode()
    return gzip.compress(raw, compresslevel=9, mtime=0)


def load_baseline(path: Path):
    """(baseline, problem)."""
    try:
        base = json.loads(gzip.decompress(path.read_bytes()))
    except FileNotFoundError:
        return None, f"no baseline at {path}"
    except (OSError, EOFError, ValueError) as e:
        return None, f"baseline {path} is unreadable: {e.__class__.__name__}: {e}"
    if not isinstance(base, dict) or base.get("format") != FORMAT:
        return None, f"baseline {path} is not a {FORMAT} file"
    if not isinstance(base.get("failures"), list) or not isinstance(base.get("decisions"), dict) or \
            not all(isinstance(r, list) and len(r) == 2 for r in base["decisions"].values()):
        return None, f"baseline {path} is malformed"
    return base, ""


def load_facts_path(p: Path) -> dict:
    if p.is_dir():
        p = p / "rng-flow-facts.json"
    return json.loads(p.read_text())


def run(gate, facts, baseline: Path, write=False, out=print) -> int:
    why = gate_problem(gate)
    if why:
        out(f"{RED}FAIL{NC} {why}")
        return 1
    if write:
        base = build(gate, facts)
        data = dump(base)
        baseline.parent.mkdir(parents=True, exist_ok=True)
        baseline.write_bytes(data)
        c = base["counts"]
        out(f"recorded {baseline}: {len(data):,} bytes; {c['failure_keys']:,} failure keys from {c['failures']:,} "
            f"failures, {c['decisions']:,} decisions, {c['unsure_pairs']:,} UNSURE pairs over {c['unsure_rows']:,} "
            f"(decision, input, writer) rows")
        return 0
    base, why = load_baseline(baseline)
    if why:
        out(f"{RED}FAIL{NC} {why}")
        return 1
    fails, reports = compare(base, gate, facts)
    for r in reports:
        out(f"note: {r}")
    for f in fails[:SHOW]:
        out(f"{RED}FAIL{NC} {f}")
    if len(fails) > SHOW:
        out(f"{RED}FAIL{NC} ... {len(fails) - SHOW} more")
    if fails:
        out(f"{RED}FAIL{NC} identity-input gate baseline: {len(fails)} rows not in the baseline")
        return 1
    out(f"{GREEN}PASS{NC} identity-input gate baseline: nothing beyond the recorded baseline "
        f"({len(base['failures']):,} failure keys, {len(base['decisions']):,} decisions)")
    return 0


def self_test() -> bool:
    ok = True

    def dec(did, level="W", inputs=("GAME.a",), mixed=(), sides=None):
        return {"id": did, "level": level, "inputs": list(inputs), "mixed_inputs": list(mixed), "sides": sides or {}}

    def world():
        facts = {"digest": "f0", "decisions": [
            dec("C.f()::d1", inputs=("GAME.a", "GAME.b")),
            dec("C.g()::d2", inputs=("GAME.c",), sides={"GAME.c": ["_rk"]}),
            dec("C.h()::d3", level="Q", inputs=("GAME.e",)),
            dec("C.k()::d4", inputs=())]}
        gate = {"failures": [
            {"code": "I-05", "d": "C.f()::d1", "v": "GAME.a", "w": "GAME.buy()", "text": "line 10 witness fails"},
            {"code": "I-07", "d": "C.h()::d3", "v": "GAME.e", "w": "", "text": "inputs changed"},
            {"code": "I-02", "d": "", "v": "", "w": "", "text": "stale pattern (matches no live row), line 40: X"},
            {"code": "I-10", "d": "", "v": "GAME.b", "w": "GAME.buy()", "text": "UNSURE ..."}],
            "summary": {"classes": {}, "unsure": {"GAME.b\tGAME.buy()": ["C.f()::d1"],
                                                  "GAME.c\tGAME.sell()": ["C.g()::d2"]}}}
        return facts, gate

    def case(name, mutate, want_rc, want_text=None, base_from=None):
        nonlocal ok
        facts, gate = world()
        with tempfile.TemporaryDirectory() as td:
            bp = Path(td) / "b.json.gz"
            if base_from is None:
                run(gate, facts, bp, write=True, out=lambda s: None)
            else:
                base_from(bp)
            mutate(facts, gate)
            lines = []
            rc = run(gate, facts, bp, out=lines.append)
        text = "\n".join(lines)
        good = rc == want_rc and (want_text is None or want_text in text)
        ok &= good
        print(f"{GREEN if good else RED}{'PASS' if good else 'FAIL'}{NC} self-test: {name}"
              + ("" if good else f" (rc {rc}; output: {text[:400]})"))

    def nothing(f, g):
        pass
    case("an identical run passes", nothing, 0, "PASS")

    def new_decision(f, g):  # M3-like: a planted read becomes a new decision with an UNSURE row
        f["decisions"].append(dec("C.m()::d5", inputs=("GAME.z",)))
        g["summary"]["unsure"]["GAME.z\tGAME.buy()"] = ["C.m()::d5"]
    case("a new decision fails", new_decision, 1, "new decision C.m()::d5")

    def new_clean_decision(f, g):
        f["decisions"].append(dec("C.m()::d6", inputs=()))
    case("a new decision fails even with nothing unsettled", new_clean_decision, 1, "new decision C.m()::d6")

    def dline_unsure(f, g):  # M2/M5-like: a planted input joins a decision that already has UNSURE rows
        f["decisions"][0]["inputs"].append("GAME.p")
    case("a changed D line with an UNSURE row fails", dline_unsure, 1, "D line of C.f()::d1 changed")

    def dline_mix(f, g):
        f["decisions"][0]["mixed_inputs"] = ["GAME.a"]
    case("a new mixing mark on a decision with UNSURE rows fails", dline_mix, 1, "D line of C.f()::d1 changed")

    def dline_side(f, g):
        f["decisions"][1]["sides"] = {"GAME.c": ["_wk"]}
    case("a buffered read moving side fails", dline_side, 1, "D line of C.g()::d2 changed")

    def dline_failure(f, g):  # no UNSURE row on d3, but it carries a failure
        f["decisions"][2]["level"] = "W"
    case("a changed D line on a decision with a failure fails", dline_failure, 1, "D line of C.h()::d3 changed")

    def dline_clean(f, g):
        f["decisions"][3]["inputs"] = ["GAME.q"]
    case("a changed D line with nothing unsettled passes with a report", dline_clean, 0,
         "1 decisions changed their D line and have nothing unsettled")

    def unsure_new_pair(f, g):
        g["summary"]["unsure"]["GAME.a\tGAME.sell()"] = ["C.f()::d1"]
    case("a new UNSURE pair on a recorded decision fails", unsure_new_pair, 1, "UNSURE (input, writer) set of C.f()::d1")

    def unsure_new_pair_old_input(f, g):
        g["summary"]["unsure"]["GAME.b\tGAME.buy()"].append("C.g()::d2")
    case("an UNSURE pair spreading to another decision fails", unsure_new_pair_old_input, 1,
         "UNSURE (input, writer) set of C.g()::d2")

    def new_failure(f, g):
        g["failures"].append({"code": "I-05", "d": "C.g()::d2", "v": "GAME.c", "w": "GAME.sell()", "text": "new"})
    case("a new failure key fails", new_failure, 1, "new failure I-05")

    def new_line_failure(f, g):
        g["failures"].append({"code": "I-03", "d": "", "v": "", "w": "", "text": "unknown class BOGUS (line 77)"})
    case("a new manifest-line failure (no d, v, w) fails by its text", new_line_failure, 1, "new failure I-03")

    def shifted_line(f, g):
        g["failures"][2]["text"] = "stale pattern (matches no live row), line 4000: X"
    case("a manifest-line failure whose line number moved passes", shifted_line, 0, "PASS")

    def i10_only(f, g):
        g["failures"][3]["text"] = "UNSURE reworded"
        g["failures"].append({"code": "I-10", "d": "", "v": "GAME.x", "w": "GAME.y()", "text": "UNSURE"})
    case("I-10 failures are not keys (their rows are held per decision)", i10_only, 0, "PASS")

    def removed_row(f, g):
        del g["failures"][0]
        del g["summary"]["unsure"]["GAME.c\tGAME.sell()"]
    case("a removed failure passes with a report", lambda f, g: g["failures"].pop(0), 0,
         "1 recorded failure keys no longer fail")
    case("a removed UNSURE row fails until re-recorded (its pair hash changed)", removed_row, 1,
         "UNSURE (input, writer) set of C.g()::d2")

    def removed_decision(f, g):
        f["decisions"].pop(3)
    case("a removed decision passes with a report", removed_decision, 0, "1 recorded decisions are no longer live")

    def no_summary(f, g):
        del g["summary"]
    case("a gate output without the row summary fails", no_summary, 1, "no row summary")

    case("a missing baseline fails", nothing, 1, "no baseline", base_from=lambda p: None)
    case("a corrupt baseline fails", nothing, 1, "unreadable", base_from=lambda p: p.write_bytes(b"\x1f\x8bjunk"))
    case("a truncated baseline fails", nothing, 1, "unreadable",
         base_from=lambda p: p.write_bytes(dump(build(*reversed(world())))[:-9]))
    case("a foreign gzip JSON fails", nothing, 1, "not a",
         base_from=lambda p: p.write_bytes(gzip.compress(b'{"format": "other"}')))
    case("a malformed baseline fails", nothing, 1, "malformed",
         base_from=lambda p: p.write_bytes(gzip.compress(json.dumps(
             {"format": FORMAT, "failures": [], "decisions": {"x": "y"}}).encode())))

    facts, gate = world()
    same = dump(build(gate, facts)) == dump(build(gate, json.loads(json.dumps(facts))))
    good = same and b"C.f()" not in gzip.decompress(dump(build(gate, facts))) and \
        b"witness" not in gzip.decompress(dump(build(gate, facts)))
    ok &= good
    print(f"{GREEN if good else RED}{'PASS' if good else 'FAIL'}{NC} self-test: the baseline is byte-stable and "
          f"carries no ids or texts")
    return ok


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--gate-json", help="the identity-input gate's --json-out file")
    ap.add_argument("--facts", help="the facts the gate ran on (a file, or a build directory holding rng-flow-facts.json)")
    ap.add_argument("--baseline", default=str(BASELINE))
    ap.add_argument("--write", action="store_true", help="record the baseline from this run")
    ap.add_argument("--self-test", action="store_true")
    args = ap.parse_args()
    if args.self_test:
        sys.exit(0 if self_test() else 1)
    if not args.gate_json or not args.facts:
        ap.error("--gate-json and --facts are required")
    try:
        gate = json.loads(Path(args.gate_json).read_text())
    except (OSError, ValueError) as e:
        print(f"{RED}FAIL{NC} gate output {args.gate_json} is unreadable: {e}")
        sys.exit(1)
    sys.exit(run(gate, load_facts_path(Path(args.facts)), Path(args.baseline), write=args.write))


if __name__ == "__main__":
    main()
