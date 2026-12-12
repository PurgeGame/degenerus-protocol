#!/usr/bin/env python3
"""Identity-input gate for the randomness property.

scripts/lib/rng_flow.py lists every decision a VRF word reaches (a branch, an index or key, a call
target or an argument to an outside contract), the storage variables in the decision's data slice
(its identity inputs) and the entries that can write each variable. Each (decision, input, player
writer) triple is a row; scripts/rng-input-manifest.tsv must classify every row.

Manifest lines:
  D  <decision>  <level>  <inputs>  <class or ->  <reason>
     one per live decision; <inputs> is the decision's storage inputs (comma separated), so a
     changed slice is drift. A class here covers every row of the decision.
  R  <CLASS>  <decision or *>  <input or *>  <writer or *>  <witness>  <reason>
     a pattern; the most specific matching pattern classifies a row
     (decision+input+writer > decision+input > decision > input+writer > input > writer).

Classes and their machine checks:
  FROZEN-LOCK      the writer exits early while the window is open. Witness: guard variables
                   (GAME.rngLockedFlag|...) of which one must dominate every write of the input
                   reachable from the writer, or test:<path::fn> calling the writer.
  KEY-SEPARATED    during the window the writer writes another key or buffer side than the
                   decision reads. Witness: seal:<function> (exists in contracts/) and
                   test:<path::fn> (exists).
  SEALED-BEFORE    the input is copied or sealed at the request, or the decision runs inside the
                   request transaction. Witness: seal:<function> or test:<path::fn>.
  AMOUNT-RULED     the input only sizes an amount (owner ruling: post-request amount differences
                   from live reads are part of the game).
  RULED-<name>     an owner ruling; <name> is one of RULINGS below. RULED-OPEN-CRANK rows may name
                   only the permissionless crank entries as writers.
  UNSURE           not settled; reported, does not fail.
  FINDING          a player-writable input can change a selection after the request; fails.

The gate fails on an unclassified row (I-01), a pattern or decision line that matches nothing live
(I-02), an unknown class or ruling (I-03), a FINDING (I-04), a failed witness check (I-05), a live
decision without a D line (I-06) and a D line whose inputs differ from the live slice (I-07).

Usage:
  scripts/check-rng-inputs.py <forge-out> | --facts f.json
  scripts/check-rng-inputs.py --facts f.json --write    regenerate (keeps reviewed classes)
  scripts/check-rng-inputs.py --self-test
  scripts/check-rng-inputs.py --mutants <workdir>       seeded-bug campaign (heavy: builds trees)
"""

from __future__ import annotations

import argparse
import json
import re
import sys
import tempfile
from collections import Counter, defaultdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "lib"))
from rng_gates import GREEN, NC, RED, ROOT, load_facts, test_calls, test_exists  # noqa: E402

MANIFEST = ROOT / "scripts" / "rng-input-manifest.tsv"
CRANK = {"GAME.mineRun(uint32)", "GAME.minerAction()"}
LOCKS = ("GAME.rngLockedFlag",)
CLASSES = {"FROZEN-LOCK", "KEY-SEPARATED", "SEALED-BEFORE", "AMOUNT-RULED", "UNSURE", "FINDING"}
RULINGS = {
    "OPEN-CRANK": "permissionless in-order crank: its only inputs are gas settings; who calls first is no lever",
    "CHUNK-SPLIT": "results that differ only by where mining calls split work are not issues",
    "CLAIMANT-TIMING": "a claimant chooses when to claim (the property's own carve-out)",
    "FOIL-CLAIM-TIMING": "claimFoilMatch timing in its window, live level, EV cap, boon lanes",
    "FOIL-SHARED-SEED": "foil currency and spin seeds carry no wallet id",
    "POSTWORD-BOON": "spending a held boon after a word is public",
    "QUEST-AT-REQUEST": "quests roll at the request from the prior applied word",
    "LOAN-WORD-TIMING": "repay or seizure after seeing the word is within the rules",
    "SMURF-ACCOUNTS": "extra IDs of one owner are one person",
    "VRF-STALL-14D": "findings that need a 14-day VRF stall are out of scope",
    "COINFLIP-RAW-WORD": "the coin win bit is the raw word plus nudges",
    "REWARDS-UNCAPPED": "rewards are never capped to a budget",
}
HEADER = """# Identity-input manifest for the randomness completeness gate (scripts/check-rng-inputs.py).
# Generated rows come from scripts/lib/rng_flow.py; classes are the reviewed judgement.
# D lines: one per decision (inputs = its storage slice). R lines: classification patterns.
# Columns: D  decision  level  inputs  class  reason
#          R  CLASS  decision|*  input|*  writer|*  witness  reason
"""


def live_rows(facts):
    """[(decision id, input, writer)] for player-writable inputs."""
    inputs = facts["inputs"]
    rows = []
    for d in facts["decisions"]:
        for v in d["inputs"]:
            for w in inputs.get(v, {}).get("player", []):
                rows.append((d["id"], v, w))
    return rows


def parse(path: Path):
    dlines, rlines = {}, []
    for n, line in enumerate(path.read_text().splitlines(), 1):
        if not line.strip() or line.startswith("#"):
            continue
        c = line.split("\t")
        if c[0] == "D":
            c += [""] * (6 - len(c))
            dlines[c[1]] = {"level": c[2], "inputs": c[3], "class": c[4], "reason": c[5], "line": n}
        elif c[0] == "R":
            c += [""] * (7 - len(c))
            rlines.append({"class": c[1], "d": c[2], "v": c[3], "w": c[4], "witness": c[5],
                           "reason": c[6], "line": n})
    return dlines, rlines


SPEC = [("d", "v", "w"), ("d", "v"), ("d",), ("v", "w"), ("v",), ("w",)]


def _key(r):
    have = tuple(k for k in ("d", "v", "w") if r[k] != "*")
    return have


def classify(facts, dlines, rlines):
    """{row: pattern} and the patterns that matched."""
    index = defaultdict(list)
    for r in rlines:
        index[_key(r)].append(r)
    lookup = {}
    for spec, rs in index.items():
        for r in rs:
            lookup.setdefault((spec, tuple(r[k] for k in spec)), r)
    out = {}
    for row in live_rows(facts):
        d, v, w = row
        dl = dlines.get(d)
        if dl and dl["class"] not in ("", "-"):
            out[row] = ("D", d)
            continue
        vals = {"d": d, "v": v, "w": w}
        for spec in SPEC:
            r = lookup.get((spec, tuple(vals[k] for k in spec)))
            if r is not None:
                out[row] = r
                break
    return out


_SEALS: dict = {}


def _seal_ok(root, name):
    key = (str(root), name)
    if key not in _SEALS:
        pat = re.compile(rf"\bfunction\s+{re.escape(name)}\s*\(")
        _SEALS[key] = any(pat.search(p.read_text()) for p in (root / "contracts").rglob("*.sol"))
    return _SEALS[key]


def check(facts, manifest: Path, root=ROOT, quiet=False):
    _WIT.clear()
    fails = []
    dlines, rlines = parse(manifest)
    live_d = {d["id"]: d for d in facts["decisions"]}
    entries = {e["entry"]: e for e in facts["entries"]}
    for did, d in live_d.items():
        dl = dlines.get(did)
        if dl is None:
            fails.append(f"I-06 decision without a D line: {did}")
            continue
        ins = ",".join(sorted(v for v in d["inputs"] if v in facts["inputs"]))
        if dl["inputs"] != ins:
            fails.append(f"I-07 inputs of {did} changed: manifest [{dl['inputs']}] live [{ins}]")
        if dl["class"] not in ("", "-") and not _class_ok(dl["class"]):
            fails.append(f"I-03 unknown class {dl['class']} on D line {did}")
        if dl["class"] == "FINDING":
            fails.append(f"I-04 FINDING (decision): {did}: {dl['reason']}")
    for did in sorted(set(dlines) - set(live_d)):
        fails.append(f"I-02 stale D line: {did}")
    for r in rlines:
        if not _class_ok(r["class"]):
            fails.append(f"I-03 unknown class {r['class']} (line {r['line']})")
    got = classify(facts, dlines, rlines)
    used = set()
    unclassified = 0
    for row in live_rows(facts):
        r = got.get(row)
        if r is None:
            unclassified += 1
            if unclassified <= 200:
                fails.append(f"I-01 unclassified row: decision {row[0]} | input {row[1]} | writer {row[2]}")
            continue
        if isinstance(r, tuple):
            continue
        used.add(r["line"])
        problem = _witness(facts, r, row, entries, root)
        if problem:
            fails.append(f"I-05 line {r['line']} {r['class']} {row[1]} by {row[2]}: {problem}")
        if r["class"] == "FINDING":
            fails.append(f"I-04 FINDING: decision {row[0]} | input {row[1]} | writer {row[2]}: {r['reason']}")
    if unclassified > 200:
        fails.append(f"I-01 ... {unclassified - 200} more unclassified rows")
    for r in rlines:
        if r["line"] not in used:
            fails.append(f"I-02 stale pattern (matches no live row), line {r['line']}: "
                         f"{r['class']} {r['d']} | {r['v']} | {r['w']}")
    if not quiet:
        rows = live_rows(facts)
        cls = Counter()
        for row in rows:
            r = got.get(row)
            if r is None:
                cls["unclassified"] += 1
            elif isinstance(r, tuple):
                cls[dlines[r[1]]["class"]] += 1
            else:
                cls[r["class"]] += 1
        lv = Counter(d["level"] for d in facts["decisions"])
        print(f"decisions: {len(live_d)} (word {lv.get('W', 0)}, stored selection {lv.get('S', 0)}, "
              f"amount {lv.get('Q', 0)}); inputs: {len(facts['inputs'])}; rows: {len(rows)}")
        print("rows by class: " + ", ".join(f"{k}={v}" for k, v in sorted(cls.items())))
    return fails


def _class_ok(c):
    if c in CLASSES:
        return True
    return c.startswith("RULED-") and c[len("RULED-"):] in RULINGS


_WIT: dict = {}


def _witness(facts, r, row, entries, root):
    """Witness check of one row; cached per (pattern, input, writer), the only parts it reads."""
    key = (r["line"], row[1], row[2])
    if key not in _WIT:
        _WIT[key] = _witness_check(facts, r, row, entries, root)
    return _WIT[key]


def _witness_check(facts, r, row, entries, root):
    d, v, w = row
    c = r["class"]
    wit = r["witness"]
    parts = dict(p.split(":", 1) for p in wit.split(";") if ":" in p)
    if c == "FROZEN-LOCK":
        if "test" in parts:
            e = entries.get(w)
            if e is None or not test_calls(root, parts["test"], e["signature"], e["contract"]):
                return f"test {parts['test']} does not call {w}"
            return None
        if w.startswith("ANY."):
            return "a pseudo writer (outside state, forced ETH) cannot be lock-guarded"
        names = set(wit.split("|"))
        have = set(facts["inputs"].get(v, {}).get("guards", {}).get(w, []))
        if not names & have:
            return f"no named guard ({wit}) dominates every write (guards: {sorted(have)[:6]})"
        return None
    if c == "KEY-SEPARATED":
        if "seal" not in parts or not _seal_ok(root, parts["seal"]):
            return f"seal function missing ({parts.get('seal')})"
        if "test" not in parts or not test_exists(root, parts["test"]):
            return f"witness test missing ({parts.get('test')})"
        return None
    if c == "SEALED-BEFORE":
        if "seal" in parts:
            return None if _seal_ok(root, parts["seal"]) else f"seal function missing ({parts['seal']})"
        if "test" in parts:
            return None if test_exists(root, parts["test"]) else f"witness test missing ({parts['test']})"
        return "names no seal or test"
    if c == "RULED-OPEN-CRANK" and w not in CRANK:
        return f"{w} is not the permissionless crank"
    return None


def write(facts, manifest: Path):
    """Regenerate: D lines for every live decision (reviewed classes kept), reviewed R lines
    kept when they still match, and automatic proposals for the rest."""
    old_d, old_r = parse(manifest) if manifest.is_file() else ({}, [])
    lines = [HEADER.rstrip("\n")]
    for d in sorted(facts["decisions"], key=lambda d: d["id"]):
        ins = ",".join(sorted(v for v in d["inputs"] if v in facts["inputs"]))
        od = old_d.get(d["id"])
        cls = od["class"] if od else ("AMOUNT-RULED" if d["level"] == "Q" else "-")
        reason = od["reason"] if od else ("a quantity: the word reaches it only through a product or quotient"
                                          " of live amounts" if d["level"] == "Q" else "")
        lines.append("\t".join(["D", d["id"], d["level"], ins, cls, reason]))
    kept = [r for r in old_r if not r["reason"].startswith("auto:")]
    for r in kept:
        lines.append("\t".join(["R", r["class"], r["d"], r["v"], r["w"], r["witness"], r["reason"]]))
    have = {(r["d"], r["v"], r["w"]) for r in kept}
    for w in sorted(CRANK):
        if ("*", "*", w) not in have:
            lines.append("\t".join(["R", "RULED-OPEN-CRANK", "*", "*", w, "",
                                    "auto: the permissionless crank; its only inputs are gas settings"]))
    for v, info in sorted(facts["inputs"].items()):
        ws = [w for w in info["player"] if w not in CRANK]
        if not ws or ("*", v, "*") in have:
            continue
        guarded = [w for w in ws if set(info["guards"].get(w, [])) & set(LOCKS)]
        if len(guarded) == len(ws):
            lines.append("\t".join(["R", "FROZEN-LOCK", "*", v, "*", "|".join(LOCKS),
                                    "auto: every player writer exits early under the daily lock"]))
            continue
        for w in ws:
            if ("*", v, w) in have:
                continue
            if w in guarded:
                lines.append("\t".join(["R", "FROZEN-LOCK", "*", v, w, "|".join(LOCKS),
                                        "auto: exits early under the daily lock"]))
            else:
                lines.append("\t".join(["R", "UNSURE", "*", v, w, "", "auto: not yet reviewed"]))
    manifest.write_text("\n".join(lines) + "\n")
    # drop automatic proposals that classify nothing
    dl, rl = parse(manifest)
    used = {r["line"] for r in classify(facts, dl, rl).values() if not isinstance(r, tuple)}
    keep = []
    for n, line in enumerate(manifest.read_text().splitlines(), 1):
        c = line.split("\t")
        if c[0] == "R" and n not in used and len(c) > 6 and c[6].startswith("auto:"):
            continue
        keep.append(line)
    manifest.write_text("\n".join(keep) + "\n")


def self_test():
    ok = True
    facts = {
        "decisions": [
            {"id": "a.sol::F.pick()::index::q[i]", "level": "W", "inputs": ["G.queue", "G.cursor"]},
            {"id": "a.sol::F.pay()::branch::win", "level": "W", "inputs": ["G.stake"]},
            {"id": "a.sol::F.amt()::branch::x > cap", "level": "Q", "inputs": ["G.cap"]},
        ],
        "inputs": {
            "G.queue": {"player": ["GAME.buy(uint32)", "GAME.mineRun(uint32)"],
                        "guards": {"GAME.buy(uint32)": ["GAME.rngLockedFlag"]}},
            "G.cursor": {"player": ["GAME.mineRun(uint32)"], "guards": {}},
            "G.stake": {"player": ["COINFLIP.deposit(uint256)"], "guards": {"COINFLIP.deposit(uint256)": []}},
            "G.cap": {"player": ["GAME.setCap(uint256)"], "guards": {}},
        },
        "entries": [{"entry": "GAME.buy(uint32)", "signature": "buy(uint32)", "contract": "GAME"},
                    {"entry": "COINFLIP.deposit(uint256)", "signature": "deposit(uint256)", "contract": "COINFLIP"}],
    }
    with tempfile.TemporaryDirectory() as d:
        root = Path(d)
        (root / "contracts").mkdir()
        (root / "contracts/C.sol").write_text("contract C { function _swapTicketSlot() internal {} }\n")
        (root / "test").mkdir()
        (root / "test/t.t.sol").write_text("contract T { function test_sep() public { } }\n")
        base = HEADER + "\n".join([
            "D\ta.sol::F.pick()::index::q[i]\tW\tG.cursor,G.queue\t-\t",
            "D\ta.sol::F.pay()::branch::win\tW\tG.stake\t-\t",
            "D\ta.sol::F.amt()::branch::x > cap\tQ\tG.cap\tAMOUNT-RULED\tquantity",
            "R\tRULED-OPEN-CRANK\t*\t*\tGAME.mineRun(uint32)\t\tcrank",
            "R\tFROZEN-LOCK\t*\tG.queue\tGAME.buy(uint32)\tGAME.rngLockedFlag\tlock",
            "R\tKEY-SEPARATED\t*\tG.stake\t*\tseal:_swapTicketSlot;test:test/t.t.sol::test_sep\tnext day"]) + "\n"
        cases = [
            ("matching manifest passes", lambda t: t, None),
            ("new decision caught", lambda t: t.replace("D\ta.sol::F.pay()::branch::win\tW\tG.stake\t-\t\n", ""), "I-06"),
            ("changed decision slice caught", lambda t: t.replace("G.cursor,G.queue", "G.queue"), "I-07"),
            ("stale decision caught", lambda t: t + "D\tgone\tW\t\t-\t\n", "I-02"),
            ("unclassified row caught", lambda t: t.replace("R\tKEY-SEPARATED\t*\tG.stake\t*\tseal:_swapTicketSlot;test:test/t.t.sol::test_sep\tnext day\n", ""), "I-01"),
            ("stale pattern caught", lambda t: t + "R\tUNSURE\t*\tG.gone\t*\t\tx\n", "I-02"),
            ("unknown class caught", lambda t: t.replace("R\tKEY-SEPARATED", "R\tBOGUS"), "I-03"),
            ("unknown ruling caught", lambda t: t.replace("RULED-OPEN-CRANK", "RULED-MADE-UP"), "I-03"),
            ("finding fails", lambda t: t.replace("R\tKEY-SEPARATED", "R\tFINDING"), "I-04"),
            ("lock guard that does not dominate caught", lambda t: t.replace("G.queue\tGAME.buy(uint32)\tGAME.rngLockedFlag", "G.queue\tGAME.buy(uint32)\tGAME.prizePoolFrozen"), "I-05"),
            ("missing seal function caught", lambda t: t.replace("seal:_swapTicketSlot", "seal:_noSuchSeal"), "I-05"),
            ("missing witness test caught", lambda t: t.replace("test_sep\tnext", "test_gone\tnext"), "I-05"),
            ("crank ruling on another writer caught", lambda t: t.replace("R\tFROZEN-LOCK\t*\tG.queue\tGAME.buy(uint32)\tGAME.rngLockedFlag", "R\tRULED-OPEN-CRANK\t*\tG.queue\tGAME.buy(uint32)\t"), "I-05"),
        ]
        for label, mutate, code in cases:
            m = root / "m.tsv"
            m.write_text(mutate(base))
            fails = check(facts, m, root, quiet=True)
            hit = (not fails) if code is None else any(f.startswith(code) for f in fails)
            print(f"{GREEN + 'PASS' if hit else RED + 'FAIL'}{NC} self-test: {label}")
            if not hit:
                print("   ", fails[:3])
            ok = ok and hit
    return ok


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("out", nargs="?", help="Foundry build directory with build-info")
    ap.add_argument("--facts")
    ap.add_argument("--manifest", default=str(MANIFEST))
    ap.add_argument("--write", action="store_true")
    ap.add_argument("--self-test", action="store_true")
    ap.add_argument("--mutants", metavar="WORKDIR")
    ap.add_argument("--report", action="store_true", help="list UNSURE and FINDING rows by input")
    args = ap.parse_args()
    if args.self_test:
        sys.exit(0 if self_test() else 1)
    if args.mutants:
        import rng_mutants  # noqa: E402
        sys.exit(rng_mutants.run(Path(args.mutants)))
    facts = load_facts(args)
    if facts.get("errors") or facts.get("unresolved"):
        for e in facts.get("errors", []):
            print(f"{RED}FAIL{NC} analysis error: {e}")
        for u in facts.get("unresolved", []):
            print(f"{RED}FAIL{NC} UNRESOLVED {u['kind']} {u['file']} {u['function']}: {u['why']}")
        sys.exit(1)
    if args.write:
        write(facts, Path(args.manifest))
    fails = check(facts, Path(args.manifest))
    if args.report:
        report(facts, Path(args.manifest))
    for f in fails:
        print(f"{RED}FAIL{NC} {f}")
    if fails:
        print(f"{RED}FAIL{NC} identity-input manifest drift ({len(fails)})")
        sys.exit(1)
    print(f"{GREEN}PASS{NC} every (decision, input, player writer) row is classified")


def report(facts, manifest):
    dlines, rlines = parse(manifest)
    got = classify(facts, dlines, rlines)
    by = defaultdict(lambda: [0, set(), set()])
    for row, r in got.items():
        c = dlines[r[1]]["class"] if isinstance(r, tuple) else r["class"]
        if c in ("UNSURE", "FINDING"):
            b = by[(c, row[1], row[2])]
            b[0] += 1
            b[1].add(row[0])
    for (c, v, w), (n, ds, _) in sorted(by.items()):
        print(f"{c}\t{v}\t{w}\trows={n}\tdecisions={len(ds)}")


if __name__ == "__main__":
    main()
