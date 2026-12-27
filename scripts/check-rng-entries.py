#!/usr/bin/env python3
"""Entry completeness gate for the randomness property.

Every externally callable state-changing function of every contract the EIP-170 profile deploys
(delegatecall modules excluded), and of every contract a deployed constructor creates into an
immutable (the Vault's DGVF and DGVE share tokens), is an entry. scripts/lib/rng_flow.py derives each entry's caller
class from the sender checks that dominate its effects (PLAYER when none does). Every row of
scripts/rng-entry-manifest.tsv names one entry, its class, and its coverage:

  doors:<file::function>[;...]   twin-world handler doors whose body sends this entry's call
  test:<path::test>              a dedicated test whose body calls the entry
  cleared:no-identity-input      the analysis finds no identity input this entry writes
  restricted                     the caller class is not PLAYER (reached through its callers)

The gate fails when a live entry is missing (E-01), a row names no live entry (E-02), a class
differs from the derived one (E-03), a PLAYER entry that writes an identity input has no door or
test (E-04), or a named door or test does not exist or does not call the entry (E-05), or a
cleared/restricted row no longer holds (E-06).

Usage:
  scripts/check-rng-entries.py <forge-out>       analyse the build (cached) and check
  scripts/check-rng-entries.py --facts f.json    check against saved facts
  scripts/check-rng-entries.py --write ...       rewrite the manifest (keeps reviewed notes)
  scripts/check-rng-entries.py --self-test       prove each failure mode is caught
  scripts/check-rng-entries.py ... --json-out f  also write the failures as JSON
"""

from __future__ import annotations

import argparse
import json
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "lib"))
from rng_gates import GREEN, NC, RED, ROOT, door_calls, load_facts, read_tsv, test_calls  # noqa: E402

MANIFEST = ROOT / "scripts" / "rng-entry-manifest.tsv"
HEADER = """# Entry manifest for the randomness completeness gates (scripts/check-rng-entries.py).
#
# One row per externally callable state-changing function of the deployed EIP-170 profile
# (delegatecall modules are reached through the Game facade and are not entries). CLASS is the
# caller class derived from source: PLAYER, or the fixed callers (CONTRACT:<key>, ROLE:<check>,
# STORAGE:<variable>) whose sender check dominates every effect. COVERAGE: doors:<handler
# doors> | test:<path::test> | cleared:no-identity-input | restricted. A restricted entry is
# reached by players only through its callers' entries, which are rows of their own.
#
# Columns: ENTRY  CLASS  COVERAGE  NOTE
ENTRY\tCLASS\tCOVERAGE\tNOTE
"""


def expected(facts, root=ROOT):
    doors = door_calls(root)
    rows = {}
    for e in facts["entries"]:
        key = e["contract"]
        found = doors.get((key, e["signature"]), [])
        if e["class"] != "PLAYER":
            cov = "restricted"
        elif not e["writes_input"]:
            cov = "cleared:no-identity-input"
        elif found:
            cov = "doors:" + ";".join(sorted(found))
        else:
            cov = ""
        rows[e["entry"]] = (e, cov)
    return rows


def check(facts, manifest: Path, root=ROOT, quiet=False):
    live = {e["entry"]: e for e in facts["entries"]}
    rows = {r[0]: r for r in read_tsv(manifest)}
    fails = []
    for name in sorted(set(live) - set(rows)):
        fails.append(f"E-01 live entry not in the manifest: {name} ({live[name]['class']})")
    for name in sorted(set(rows) - set(live)):
        fails.append(f"E-02 stale manifest row (no live entry): {name}")
    for name in sorted(set(rows) & set(live)):
        r = rows[name]
        e = live[name]
        cls = r[1] if len(r) > 1 else ""
        cov = r[2] if len(r) > 2 else ""
        if cls != e["class"]:
            fails.append(f"E-03 class mismatch for {name}: manifest {cls}, derived {e['class']}")
        if e["class"] != "PLAYER":
            if cov != "restricted":
                fails.append(f"E-06 {name}: a non-PLAYER entry's coverage is `restricted`")
            continue
        if cov == "cleared:no-identity-input":
            if e["writes_input"]:
                fails.append(f"E-06 {name}: cleared, but it writes an identity input")
            continue
        if cov == "restricted":
            fails.append(f"E-06 {name}: restricted, but the derived class is PLAYER")
            continue
        if not cov.startswith(("doors:", "test:")):
            if e["writes_input"]:
                fails.append(f"E-04 {name}: a PLAYER entry writing an identity input names no door or test")
            continue
        refs = cov.split(":", 1)[1].split(";")
        for ref in refs:
            ok = test_calls(root, ref, e["signature"], e["contract"])
            if not ok:
                fails.append(f"E-05 {name}: {ref} does not exist or does not call {e['signature']}")
    if not quiet:
        from collections import Counter
        c = Counter("PLAYER" if e["class"] == "PLAYER" else "restricted" for e in live.values())
        w = sum(1 for e in live.values() if e["class"] == "PLAYER" and e["writes_input"])
        print(f"entries: {len(live)} ({dict(c)}); PLAYER entries writing an identity input: {w}")
    return fails


def write(facts, manifest: Path, root=ROOT):
    old = {r[0]: r for r in read_tsv(manifest)} if manifest.is_file() else {}
    lines = [HEADER.rstrip("\n")]
    for name, (e, cov) in sorted(expected(facts, root).items()):
        o = old.get(name)
        note = o[3] if o and len(o) > 3 else ""
        if not cov and o and len(o) > 2 and o[2].startswith("test:"):
            cov = o[2]
        lines.append("\t".join([name, e["class"], cov, note]))
    manifest.write_text("\n".join(lines) + "\n")


def self_test():
    ok = True
    with tempfile.TemporaryDirectory() as d:
        root = Path(d)
        (root / "test/fuzz/handlers").mkdir(parents=True)
        (root / "test/fuzz/handlers/AnyInputHandler.sol").write_text(
            'contract H {\n address internal constant COIN = ContractAddresses.COIN;\n'
            ' function g_buy(uint256 a) external { _call(1, address(game), 0, abi.encodeWithSignature("buy(uint32)", 1)); }\n'
            ' function f_send(uint256 a) external { _call(2, COIN, 0, abi.encodeWithSignature("send(address)", a)); }\n}\n')
        (root / "test/x.t.sol").write_text('contract T { function test_claim() public { game.claim(1); } '
                                          'function test_other() public { coin.claim(1); } '
                                          'function test_raw() public { address(game).call(abi.encodeWithSignature("claim(uint32)", 1)); } '
                                          'function test_rawOther() public { address(coin).call(abi.encodeWithSignature("claim(uint32)", 1)); } '
                                          'function test_mocked() public { vm.mockCall(address(game), abi.encodeWithSignature("claim(uint32)", 1), ""); } }\n')
        facts = {"entries": [
            {"entry": "GAME.buy(uint32)", "contract": "GAME", "signature": "buy(uint32)", "class": "PLAYER", "writes_input": True},
            {"entry": "COIN.send(address)", "contract": "COIN", "signature": "send(address)", "class": "PLAYER", "writes_input": True},
            {"entry": "GAME.claim(uint32)", "contract": "GAME", "signature": "claim(uint32)", "class": "PLAYER", "writes_input": True},
            {"entry": "GAME.view2()", "contract": "GAME", "signature": "view2()", "class": "PLAYER", "writes_input": False},
            {"entry": "GAME.only()", "contract": "GAME", "signature": "only()", "class": "CONTRACT:COIN", "writes_input": True},
        ]}
        good = root / "m.tsv"
        good.write_text(HEADER + "\n".join([
            "GAME.buy(uint32)\tPLAYER\tdoors:test/fuzz/handlers/AnyInputHandler.sol::g_buy\t",
            "COIN.send(address)\tPLAYER\tdoors:test/fuzz/handlers/AnyInputHandler.sol::f_send\t",
            "GAME.claim(uint32)\tPLAYER\ttest:test/x.t.sol::test_claim\t",
            "GAME.view2()\tPLAYER\tcleared:no-identity-input\t",
            "GAME.only()\tCONTRACT:COIN\trestricted\t"]) + "\n")
        cases = [("matching manifest passes", lambda t: t, None)]
        cases.append(("missing entry caught", lambda t: t.replace("GAME.view2()\tPLAYER\tcleared:no-identity-input\t\n", ""), "E-01"))
        cases.append(("stale row caught", lambda t: t + "GAME.gone()\tPLAYER\tcleared:no-identity-input\t\n", "E-02"))
        cases.append(("class mismatch caught", lambda t: t.replace("GAME.only()\tCONTRACT:COIN", "GAME.only()\tPLAYER"), "E-03"))
        cases.append(("uncovered player entry caught", lambda t: t.replace("test:test/x.t.sol::test_claim", ""), "E-04"))
        cases.append(("door that sends another call caught",
                      lambda t: t.replace("AnyInputHandler.sol::f_send", "AnyInputHandler.sol::g_buy"), "E-05"))
        cases.append(("test that does not call the entry caught",
                      lambda t: t.replace("test:test/x.t.sol::test_claim", "test:test/x.t.sol::test_none"), "E-05"))
        cases.append(("test calling the name on another contract caught",
                      lambda t: t.replace("test:test/x.t.sol::test_claim", "test:test/x.t.sol::test_other"), "E-05"))
        cases.append(("low-level call to the entry's contract passes",
                      lambda t: t.replace("x.t.sol::test_claim", "x.t.sol::test_raw"), None))
        cases.append(("low-level call of the signature on another contract caught",
                      lambda t: t.replace("x.t.sol::test_claim", "x.t.sol::test_rawOther"), "E-05"))
        cases.append(("test that only mocks the entry caught",
                      lambda t: t.replace("x.t.sol::test_claim", "x.t.sol::test_mocked"), "E-05"))
        cases.append(("cleared entry that writes an input caught",
                      lambda t: t.replace("test:test/x.t.sol::test_claim", "cleared:no-identity-input"), "E-06"))
        base = good.read_text()
        for label, mutate, code in cases:
            m = root / "case.tsv"
            m.write_text(mutate(base))
            fails = check(facts, m, root, quiet=True)
            hit = (not fails) if code is None else any(f.startswith(code) for f in fails)
            print(f"{GREEN + 'PASS' if hit else RED + 'FAIL'}{NC} self-test: {label}")
            ok = ok and hit
    return ok


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("out", nargs="?", help="Foundry build directory with build-info")
    ap.add_argument("--facts", help="facts JSON from scripts/lib/rng_flow.py")
    ap.add_argument("--manifest", default=str(MANIFEST))
    ap.add_argument("--write", action="store_true")
    ap.add_argument("--self-test", action="store_true")
    ap.add_argument("--json-out", help="write the failures as JSON here")
    args = ap.parse_args()
    if args.self_test:
        sys.exit(0 if self_test() else 1)
    facts = load_facts(args)
    if facts.get("errors") or facts.get("unresolved"):
        if args.json_out:
            Path(args.json_out).write_text(json.dumps({"failures": [
                {"code": "UNRESOLVED", "d": u.get("function", ""), "v": "", "w": "", "text": json.dumps(u)}
                for u in facts.get("unresolved", [])] + [{"code": "ERROR", "d": "", "v": "", "w": "", "text": e}
                                                         for e in facts.get("errors", [])]}))
        for e in facts.get("errors", []):
            print(f"{RED}FAIL{NC} analysis error: {e}")
        for u in facts.get("unresolved", []):
            print(f"{RED}FAIL{NC} UNRESOLVED {u['kind']} {u['file']} {u['function']}: {u['why']}")
        sys.exit(1)
    if args.write:
        write(facts, Path(args.manifest))
    fails = check(facts, Path(args.manifest))
    if args.json_out:
        recs = []
        for f in fails:
            code, _, rest = f.partition(" ")
            if code in ("E-01", "E-02"):  # the entry name follows the message
                name = rest.split(": ", 1)[1].split(" (")[0]
            else:
                name = rest.removeprefix("class mismatch for ").split(":")[0]
            recs.append({"code": code, "d": name, "v": "", "w": "", "text": f})
        Path(args.json_out).write_text(json.dumps({"failures": recs}))
    for f in fails:
        print(f"{RED}FAIL{NC} {f}")
    if fails:
        print(f"{RED}FAIL{NC} entry manifest drift ({len(fails)})")
        sys.exit(1)
    print(f"{GREEN}PASS{NC} every entry is classified and every PLAYER entry that writes an identity input is covered")


if __name__ == "__main__":
    main()
