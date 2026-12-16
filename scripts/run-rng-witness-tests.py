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

  scripts/run-rng-witness-tests.py [--list] [--root TREE] [--manifest M] [--json-out F]
                                   [--evidence-dir DIR] [--self-test]

`--root` runs the witnesses against another tree (a seeded-bug tree of the witness campaign,
`scripts/check-rng-inputs.py --witness-campaign`); `--json-out` writes {path::name: passed}.

`--evidence-dir DIR` runs the same tests with Foundry's own tracing (`forge test --json -vvvv`;
the tests record nothing themselves, so no cheatcode warms an account or turns on mapping
recording) and writes one execution-evidence JSON per witness test into DIR (format in
scripts/lib/rng_gates.py): every external call to or from a deployed protocol address with its
selector, order, depth and outcome, the coordinator requests and fulfilments, the word-application
events, the cheatcode calls that mock, etch, edit state, move the clock or roll back state, and
the run environment (the Foundry build and any environment override). Addresses map to their
ContractAddresses keys through the Foundry deployment the runner patches in
(scripts/lib/patchForFoundry.js). The gate reads DIR with `--witness-evidence DIR`; pass and fail
then come from the JSON results.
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
sys.path.insert(0, str(Path(__file__).resolve().parent / "lib"))
import rng_gates  # noqa: E402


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


def vault_share_nonces(root: Path) -> dict:
    """{share symbol: CREATE nonce of the Vault} for the share tokens DegenerusVault creates (DGVE,
    DGVF): the Vault's `new` expressions in source order take nonces 1, 2, ..; a share is named by
    its symbol literal (the second constructor argument)."""
    src = (root / "contracts" / "DegenerusVault.sol").read_text(errors="replace")
    src = re.sub(r"//[^\n]*|/\*.*?\*/", "", src, flags=re.S)
    out = {}
    for n, m in enumerate(re.finditer(r"\bnew\s+(\w+)\s*\(", src), start=1):
        if m.group(1) != "DegenerusVaultShare":
            continue
        sym = re.match(r'\s*"[^"]*"\s*,\s*"(\w+)"', src[m.end():])
        if sym:
            out[sym.group(1)] = n
    return out


def address_map(root: Path) -> dict:
    """{ContractAddresses key: address} of the Foundry deployment test-foundry-groups.py patches in:
    the protocol at CREATE(test contract, PROTOCOL_START_NONCE..), the two mocks before it, and the
    Vault's share tokens (DGVE, DGVF) at CREATE(VAULT, nonce) per vault_share_nonces. The gate
    accepts an address only if the trace shows it created."""
    shares = vault_share_nonces(root)
    js = ("import {predictAddresses} from './scripts/lib/predictAddresses.js';"
          "import {FOUNDRY_TEST_CONTRACT, PROTOCOL_START_NONCE} from './scripts/lib/patchForFoundry.js';"
          "import {ethers} from 'ethers';"
          "const p = Object.fromEntries(predictAddresses(FOUNDRY_TEST_CONTRACT, PROTOCOL_START_NONCE));"
          "p.VRF_COORDINATOR = ethers.getCreateAddress({from: FOUNDRY_TEST_CONTRACT, nonce: 1});"
          "p.STETH_TOKEN = ethers.getCreateAddress({from: FOUNDRY_TEST_CONTRACT, nonce: 2});"
          f"const shares = {json.dumps(shares)};"
          "for (const [k, n] of Object.entries(shares)) p[k] = ethers.getCreateAddress({from: p.VAULT, nonce: n});"
          "console.log(JSON.stringify(p));")
    r = subprocess.run(["node", "--input-type=module", "-e", js], cwd=root, capture_output=True, text=True, check=True)
    return {k: v.lower() for k, v in json.loads(r.stdout).items()}


_STEPS = re.compile(r'"steps"\s*:\s*\[')


def reduced_lines(path: Path, chunk: int = 1 << 24):
    """The lines of a forge log with every trace's "steps" list cut down to the SSTORE storage
    changes, streamed: a -vvvvv run records every opcode (~27 bytes per gas), so the raw line can
    be gigabytes; here only the text outside step lists and the kept steps
    ({"storage_change": ..} with reason SSTORE) are ever held. Each step object is decoded on its
    own (json raw_decode), so a step's strings never confuse the scan (an unescaped `"steps":[`
    can only be a key)."""
    dec = json.JSONDecoder()
    buf, pos, out, eof = "", 0, [], False
    with path.open(errors="replace") as fh:
        def more():
            nonlocal buf, pos, eof
            got = fh.read(chunk)
            eof = not got
            buf, pos = buf[pos:] + got, 0
        more()
        while True:
            m_ = _STEPS.search(buf, pos)
            i = m_.start() if m_ else -1
            j = buf.find("\n", pos)
            if j >= 0 and (i < 0 or j < i):
                out.append(buf[pos:j])
                yield "".join(out)
                out, pos = [], j + 1
                continue
            if i < 0:
                if eof:
                    if pos < len(buf) or out:
                        yield "".join(out) + buf[pos:]
                    return
                cut = max(pos, len(buf) - 64)       # a key split across reads
                out.append(buf[pos:cut])
                pos = cut
                more()
                continue
            out.append(buf[pos:m_.end()])
            pos = m_.end()
            kept = []
            while True:
                while pos < len(buf) and buf[pos] in " \t\r,":
                    pos += 1
                if pos == len(buf):
                    if eof:
                        raise ValueError(f"{path}: unterminated steps list")
                    more()
                    continue
                if buf[pos] == "]":
                    out.append(",".join(kept) + "]")
                    pos += 1
                    break
                try:
                    st, end = dec.raw_decode(buf, pos)
                except ValueError:
                    if eof:
                        raise
                    more()
                    continue
                sc = st.get("storage_change") if isinstance(st, dict) else None
                if isinstance(sc, dict) and sc.get("reason") == "SSTORE":
                    kept.append(json.dumps({"storage_change": sc}))
                pos = end


def json_results(log_dir: Path):
    """Yield (path, name, result) for every test of the `forge test --json` objects in the logs
    under log_dir (a log line starting with `{`; other lines are compiler or runner output). Lines
    are read through reduced_lines: trace steps other than SSTOREs are dropped while streaming."""
    for p in sorted(log_dir.rglob("*.log")):
        if True:
            for line in reduced_lines(p):
                if not line.startswith("{"):
                    continue
                try:
                    obj = json.loads(line)
                except ValueError:
                    continue
                for suite, body in obj.items():
                    if not isinstance(body, dict) or "test_results" not in body:
                        continue
                    path = suite.rsplit(":", 1)[0]
                    for name, res in body["test_results"].items():
                        yield path, name.split("(")[0], res
                del obj


def evidence_of(ref: str, res: dict, addresses: dict, digest: str, config=None) -> dict:
    ev = rng_gates.extract_evidence(res.get("traces"), addresses)
    return {"format": rng_gates.EVIDENCE_FORMAT, "test": ref, "passed": res.get("status") == "Success",
            "status": res.get("status"), "reason": res.get("reason"), "kind": res.get("kind"),
            "sources_sha256": digest, "run_config": config, "addresses": addresses, **ev}


def patched_pins(log_dir: Path):
    """The sha256 of the patched contracts/ContractAddresses.sol every batch of the run compiled
    (test-foundry-groups.py's per-batch input manifests, captured after its address patch); None
    when the batches disagree or recorded none."""
    seen = set()
    for p in log_dir.rglob("*-inputs.json"):
        try:
            h = json.loads(p.read_text()).get("contracts/ContractAddresses.sol")
        except (OSError, ValueError, AttributeError):
            h = None
        seen.add(h)
    return seen.pop() if len(seen) == 1 and None not in seen else None


def forge_version():
    try:
        r = subprocess.run(["forge", "--version"], capture_output=True, text=True)
    except OSError:
        return None
    return r.stdout if r.returncode == 0 else None


def _pin(root: Path, sha="c07d504b4ae67754584f4e05ff0c547a43c50f7b"):
    """A CI toolchain pin in a self-test tree."""
    (root / ".github" / "workflows").mkdir(parents=True, exist_ok=True)
    (root / ".github" / "workflows" / "ci.yml").write_text(f"env:\n  AUDIT_FOUNDRY_VERSION: nightly-{sha}\n")
    rng_gates._FORGE_CONFIG[str(root.resolve())] = "c" * 64


def _evidence_cases():
    """(label, passes) for the evidence rules on synthetic Foundry-shaped traces, each read through
    extract_evidence (the runner's reader) and judged by window_problem (the gate's rule)."""
    g = rng_gates
    keys = ("GAME", "SDGNRS", "COINFLIP", "VRF_COORDINATOR", "OTHER", "CRAPS", "PARIMUTUEL", "WWXRP", "JACKPOTS")
    ad = {k: g.synth_address(k) for k in keys}
    W = g.calldata("deposit(uint256)", 1)
    sel = g.selector("deposit(uint256)")
    crank = [("GAME", g.selector("mineRun(uint32)")), ("GAME", g.selector("minerAction()")),
             ("SDGNRS", g.selector("gameAdvance(uint32)"))]
    wcall = {"to": "COINFLIP", "data": W}
    bad = "0x" + g.selector("RngLocked()")[2:] + "00" * 4

    def enc_bytes_call(sig, a, *blobs):
        """ABI calldata for (address, bytes...)."""
        head, tail = [int(a, 16)], ""
        off = 32 * (1 + len(blobs))
        for b in blobs:
            head.append(off)
            raw = bytes.fromhex(b[2:])
            seg = f"{len(raw):064x}" + raw.hex() + "00" * ((32 - len(raw) % 32) % 32)
            tail += seg
            off += len(seg) // 2
        return g.calldata(sig, *head) + tail

    def mock(data4):
        return {"to": g.CHEATCODE, "data": enc_bytes_call("mockCall(address,bytes,bytes)", ad["COINFLIP"], data4, "0x")}

    def ev(frames, passed=True, created=None):
        x = g.extract_evidence(g.synth_traces(ad, frames, created), ad)
        return {"format": g.EVIDENCE_FORMAT, "test": "t::x", "passed": passed, "addresses": ad, **x}

    real = Path(__file__).resolve().parents[1]          # this tree's storage layouts

    def judge(e, mode="call", revert=None, window="consume", key="COINFLIP", s_=sel):
        return g.window_problem(e, key, s_, crank, mode, revert, window, real)
    req = lambda rid=1: {"to": "GAME", "data": g.calldata("0x12345678"), "sub": [
        {"to": "VRF_COORDINATOR", "data": g.calldata(g.REQUEST_SIG), "out": f"0x{rid:064x}"}]}
    ful = lambda rid=1, word=12345: {"to": "VRF_COORDINATOR", "data": g.calldata("0x11111111"), "sub": [
        {"to": "GAME", "data": g.calldata(g.FULFIL_SIG, rid, 64, 1, word)}]}
    crk = lambda word=12345, ok=True, via="GAME", sig="mineRun(uint32)": {
        "to": via, "data": g.calldata(sig, 0), "ok": ok, "logs": [(g.APPLIED_EVENTS[0], [1, word, 0])]}
    snap = {"to": g.CHEATCODE, "data": g.calldata("snapshotState()"), "out": f"0x{7:064x}"}
    roll = {"to": g.CHEATCODE, "data": g.calldata("revertToState(uint256)", 7), "out": f"0x{1:064x}"}
    win = g.synth_window
    cases = [
        ("a kept writer call after the request and before the applying crank passes", judge(ev(win([wcall]))) is None),
        ("the writer call after the fulfilment, before the crank, passes",
         judge(ev([req(), ful(), wcall, crk()])) is None),
        ("a writer call before the request fails", judge(ev([wcall] + win([]))) is not None),
        ("a writer call after the crank applied the word fails", judge(ev(win([]) + [wcall])) is not None),
        ("a reverted writer call (a swallowed try/catch or low-level call) fails",
         judge(ev(win([dict(wcall, ok=False, out=bad)]))) is not None),
        ("a writer call inside a frame that later reverts fails",
         judge(ev(win([{"to": "0x" + "ab" * 20, "data": g.calldata("0x22222222"), "ok": False, "sub": [wcall]}]))) is not None),
        ("a writer call through a test helper contract passes",
         judge(ev(win([{"to": "0x" + "ab" * 20, "data": g.calldata("0x22222222"), "sub": [wcall]}]))) is None),
        ("a mocked writer selector fails", judge(ev(win([mock(sel), wcall]))) is not None),
        ("a mock with empty calldata on the writer's address fails", judge(ev(win([mock("0x"), wcall]))) is not None),
        ("a mock of another selector on the writer's address live in the window fails (it can change what the "
         "protocol computes there)", judge(ev(win([mock(g.selector("other()")), wcall]))) is not None),
        ("a mock live in the window and cleared before the call still fails",
         judge(ev(win([mock(sel), {"to": g.CHEATCODE, "data": g.calldata("clearMockedCalls()")}, wcall]))) is not None),
        ("a mock of a protocol address cleared before the request still blocks (code substitution in any phase)",
         judge(ev([mock(sel), {"to": g.CHEATCODE, "data": g.calldata("clearMockedCalls()")}] + win([wcall]))) is not None),
        ("etching back the code the writer's address was created with does not block",
         (lambda e: judge(e) is None)(dict(ev(win([wcall])), cheats=[{"seq": 0, "cheat": "etch", "sig": "etch(address,bytes)",
                                                                      "target": ad["COINFLIP"], "code_sha": "c0de"}],
                                           code_sha={ad["COINFLIP"]: "c0de"}))),
        ("an etched writer address fails",
         judge(ev(win([{"to": g.CHEATCODE, "data": enc_bytes_call("etch(address,bytes)", ad["COINFLIP"], "0x00")}, wcall]))) is not None),
        ("a foreign etch later replaced by the address's own created code still fails (the foreign code may have "
         "written state)",
         (lambda e: judge(e) is not None)(dict(ev(win([wcall])), cheats=[
             {"seq": 0, "cheat": "etch", "sig": "etch(address,bytes)", "target": ad["COINFLIP"], "code_sha": "beef"},
             {"seq": 1, "cheat": "etch", "sig": "etch(address,bytes)", "target": ad["COINFLIP"], "code_sha": "c0de"}],
             code_sha={ad["COINFLIP"]: "c0de"}))),
        ("an etch of the own code followed by a foreign etch fails",
         (lambda e: judge(e) is not None)(dict(ev(win([wcall])), cheats=[
             {"seq": 0, "cheat": "etch", "sig": "etch(address,bytes)", "target": ad["COINFLIP"], "code_sha": "c0de"},
             {"seq": 1, "cheat": "etch", "sig": "etch(address,bytes)", "target": ad["COINFLIP"], "code_sha": "beef"}],
             code_sha={ad["COINFLIP"]: "c0de"}))),
        ("a foreign etch undone by a rollback to a snapshot taken before it does not block",
         (lambda e: judge(e) is None)(dict(ev(win([wcall])), cheats=[
             {"seq": 0, "cheat": "snapshotState", "sig": "snapshotState()", "target": None, "id": 7},
             {"seq": 1, "cheat": "etch", "sig": "etch(address,bytes)", "target": ad["COINFLIP"], "code_sha": "beef"},
             {"seq": 2, "cheat": "revertToState", "sig": "revertToState(uint256)", "target": None, "id": 7}],
             code_sha={ad["COINFLIP"]: "c0de"}))),
        ("a foreign etch made after the snapshot a rollback returns to still blocks when made again",
         (lambda e: judge(e) is not None)(dict(ev(win([wcall])), cheats=[
             {"seq": 0, "cheat": "etch", "sig": "etch(address,bytes)", "target": ad["COINFLIP"], "code_sha": "beef"},
             {"seq": 1, "cheat": "snapshotState", "sig": "snapshotState()", "target": None, "id": 7},
             {"seq": 2, "cheat": "revertToState", "sig": "revertToState(uint256)", "target": None, "id": 7}],
             code_sha={ad["COINFLIP"]: "c0de"}))),
        ("a mock outlives a rollback to a snapshot taken before it",
         (lambda e: judge(e) is not None)(dict(ev(win([wcall])), cheats=[
             {"seq": 0, "cheat": "snapshotState", "sig": "snapshotState()", "target": None, "id": 7},
             {"seq": 1, "cheat": "mockCall", "sig": "mockCall(address,bytes,bytes)", "target": ad["COINFLIP"], "data4": sel},
             {"seq": 2, "cheat": "revertToState", "sig": "revertToState(uint256)", "target": None, "id": 7}]))),
        ("receive(): a kept empty-calldata value call inside the window passes",
         judge(ev(win([{"to": "COINFLIP", "data": "0x"}])), s_=g.writer_selector("receive()")) is None),
        ("receive(): a call with calldata is no receive() call",
         judge(ev(win([wcall])), s_=g.writer_selector("receive()")) is not None),
        ("the writer's selector at another address (another contract) fails",
         judge(ev(win([dict(wcall, to="OTHER")]))) is not None),
        ("the writer's selector called by a protocol contract (not a player call) fails",
         judge(ev(win([{"to": "GAME", "data": g.calldata("0x33333333"), "sub": [wcall]}]))) is not None),
        ("a writer address the test never deployed fails",
         judge(ev(win([wcall]), created=[ad[k] for k in keys if k != "COINFLIP"])) is not None),
        ("a window whose request is never fulfilled fails", judge(ev([req(), wcall, crk()])) is not None),
        ("a crank applying another word does not close the window (fails)",
         judge(ev([req(), wcall, ful(word=5), crk(word=6)])) is not None),
        ("a fulfilment of another request id does not count (fails)",
         judge(ev([req(1), wcall, ful(rid=2), crk()])) is not None),
        ("a reverted crank call does not consume the word (fails)",
         judge(ev([req(), wcall, ful(), crk(ok=False)])) is not None),
        ("the sDGNRS crank entry consumes the word (passes)",
         judge(ev([req(), wcall, ful(), crk(via="SDGNRS", sig="gameAdvance(uint32)")])) is None),
        ("a word applied inside a delegatecall of the crank counts (passes)",
         judge(ev([req(), wcall, ful(), {"to": "GAME", "data": g.calldata("mineRun(uint32)", 0), "sub": [
             {"to": "OTHER", "kind": "DELEGATECALL", "data": g.calldata("0x44444444"),
              "logs": [(g.APPLIED_EVENTS[1], [3, 12345, 1])]}]}])) is None),
        ("a request the test sends to the coordinator itself does not open a window (fails)",
         judge(ev([{"to": "VRF_COORDINATOR", "data": g.calldata(g.REQUEST_SIG), "out": f"0x{1:064x}"}, wcall, ful(),
                   crk()])) is not None),
        ("a state rollback to a snapshot taken before the call fails",
         judge(ev([req(), snap, wcall, roll, ful(), crk()])) is not None),
        ("a rollback to a snapshot taken after the call does not block",
         judge(ev([req(), wcall, snap, roll, ful(), crk()])) is None),
        ("a branch run from a snapshot after the request (writer, fulfilment, crank, then rollback) passes",
         judge(ev([req(), dict(snap), ful(), crk(), roll, wcall, ful(word=777), crk(word=777)])) is None),
        ("a branch whose writer call is rolled back before its word is applied fails",
         judge(ev([req(), snap, wcall, roll, ful(), crk()])) is not None),
        ("a failed test fails", judge(ev(win([wcall]), passed=False)) is not None),
        ("pre-fulfil window: a call before the fulfilment passes",
         judge(ev([req(), wcall, ful()]), window="pre-fulfil") is None),
        ("pre-fulfil window: a call after the fulfilment fails",
         judge(ev([req(), ful(), wcall, crk()]), window="pre-fulfil") is not None),
        ("refused mode: the call reverting with the named selector inside the window passes",
         judge(ev(win([dict(wcall, ok=False, out=bad)])), "refused", bad[:10]) is None),
        ("refused mode: a revert with another selector fails",
         judge(ev(win([dict(wcall, ok=False, out="0x08c379a0")])), "refused", bad[:10]) is not None),
        ("refused mode: a call that lands fails", judge(ev(win([wcall])), "refused", bad[:10]) is not None),
        ("refused mode: a revert before any request fails",
         judge(ev([dict(wcall, ok=False, out=bad)] + win([])), "refused", bad[:10]) is not None),
    ]
    # reviewer 6b P6-P8 and the history replay
    helper = "0x" + "ab" * 20
    ad_m = dict(ad, GAME_TICKET_MODULE=g.synth_address("GAME_TICKET_MODULE"))

    def ev_m(frames):
        x = g.extract_evidence(g.synth_traces(ad_m, frames), ad_m)
        return {"format": g.EVIDENCE_FORMAT, "test": "t::m", "passed": True, "addresses": ad_m, **x}

    def cheat(sig, *words):
        return {"to": g.CHEATCODE, "data": g.calldata(sig, *words)}
    gid = int(ad["GAME"], 16)
    fx_end = g.fixture_end_frame()
    load4 = dict(cheat("load(address,bytes32)", gid, 4), out=f"0x{0:064x}")
    sload4 = dict(load4, kind="STATICCALL")
    sload0 = lambda w: dict(cheat("load(address,bytes32)", gid, 0), out=f"0x{w:064x}", kind="STATICCALL")  # noqa: E731

    def seed_call(slots):
        # a call to the Game while it holds the seeder; slots: the SSTOREs Foundry recorded (None:
        # no steps, as in every setUp trace)
        steps = [] if slots is None else [{"storage_change": {"key": hex(x), "value": "0x1", "reason": "SSTORE"}}
                                          for x in slots]
        return {"to": "GAME", "data": g.calldata("0x5eed5eed"), "steps": steps}
    seeder_in = {"to": g.CHEATCODE, "data": enc_bytes_call("etch(address,bytes)", ad["GAME"], "0x5e")}
    seeder_out = {"to": g.CHEATCODE, "data": enc_bytes_call("etch(address,bytes)", ad["GAME"], "0x")}

    def ev_setup(setup, body=()):
        x = g.extract_evidence(g.synth_traces(ad, list(body) + win([wcall]), setup=setup), ad)
        return {"format": g.EVIDENCE_FORMAT, "test": "t::x", "passed": True, "addresses": ad, **x}
    noise = {"to": "GAME", "data": g.calldata("0x99999999")}
    snap2 = {"to": g.CHEATCODE, "data": g.calldata("snapshotState()"), "out": f"0x{8:064x}"}
    roll2 = {"to": g.CHEATCODE, "data": g.calldata("revertToState(uint256)", 8), "out": f"0x{1:064x}"}
    gbuy = {"to": "GAME", "data": g.calldata("buy(uint256)", 1), "sub": [
        {"to": "GAME_TICKET_MODULE", "kind": "DELEGATECALL", "data": g.calldata("buy(uint256)", 1)}]}
    etch_mod = {"to": g.CHEATCODE, "data": enc_bytes_call("etch(address,bytes)", ad_m["GAME_TICKET_MODULE"], "0x00")}
    rec = g.extract_evidence(g.synth_traces(ad, [cheat("store(address,bytes32,bytes32)", gid, 1, 2),
                                                 cheat("copyStorage(address,address)", int(helper, 16), gid),
                                                 cheat("setNonce(address,uint64)", gid, 9), cheat("cool(address)", gid),
                                                 cheat("deal(address,uint256)", gid, 5),
                                                 cheat("setArbitraryStorage(address)", gid),
                                                 cheat("warp(uint256)", 9), cheat("deleteStateSnapshot(uint256)", 7)]), ad)
    cases += [
        ("P6 a writer call whose own frame runs the consuming crank (a hook mines inside it) fails: the call must "
         "end before the crank call starts",
         judge(ev([req(), ful(), {"to": "COINFLIP", "data": W, "sub": [
             {"to": helper, "data": g.calldata("0x22222222"), "sub": [crk()]}]}])) is not None),
        ("P6 control: the same writer call ending before the crank call passes",
         judge(ev([req(), ful(), {"to": "COINFLIP", "data": W, "sub": [
             {"to": helper, "data": g.calldata("0x22222222")}]}, crk()])) is None),
        ("P7 an etch of the module the writer delegatecalls (any protocol address, not only the writer's) fails",
         g.window_problem(ev_m([etch_mod, req(), gbuy, ful(), crk()]), "GAME", g.selector("buy(uint256)"), crank)
         is not None),
        ("P7 control: the same window without the etch passes",
         g.window_problem(ev_m([req(), gbuy, ful(), crk()]), "GAME", g.selector("buy(uint256)"), crank) is None),
        ("P8 a vm.store on a protocol address before the window fails (state the protocol never wrote)",
         judge(ev([cheat("store(address,bytes32,bytes32)", gid, 1, 2)] + win([wcall]))) is not None),
        ("P8 the deploy fixture's vm.store in the Setup phase before its rng-fixture-end marker does not block",
         judge(ev_setup([cheat("store(address,bytes32,bytes32)", gid, 1, 2), fx_end])) is None),
        # setUp policy: seeding allowed and recorded, RNG machinery seeding refused, code
        # substitution blocked unless a seeder etch is restored within setUp
        ("setUp: a deal of a protocol balance after the fixture-end marker passes and is recorded as seeding",
         judge(ev_setup([fx_end, cheat("deal(address,uint256)", gid, 10 ** 21)])) is None
         and [(r["cheat"], r["keys"], r["phase"]) for r in ev_setup([fx_end, cheat("deal(address,uint256)", gid, 1)])["seeded"]]
         == [("deal", ["GAME"], "Setup")]),
        ("setUp: a store into a non-RNG Game slot after the marker passes (GameFunding-style ledger seeding)",
         judge(ev_setup([fx_end, cheat("store(address,bytes32,bytes32)", gid, 68, 7)])) is None),
        ("setUp: a setNonce of a protocol address passes", judge(ev_setup([fx_end, cheat("setNonce(address,uint64)", gid, 9)]))
         is None),
        ("setUp: a store into lootboxRngPacked (slot 24) refuses the witness",
         judge(ev_setup([fx_end, cheat("store(address,bytes32,bytes32)", gid, 24, 7)])) is not None),
        ("setUp: a store into rngWordByDay[1] (slot 588) refuses",
         judge(ev_setup([fx_end, cheat("store(address,bytes32,bytes32)", gid, 588, 7)])) is not None),
        ("setUp: a store into the Craps RNG slots' data (keccak(2831) + 5) refuses",
         judge(ev_setup([fx_end, cheat("store(address,bytes32,bytes32)", int(ad["CRAPS"], 16),
                                       int.from_bytes(g.keccak((2831).to_bytes(32, "big")), "big") + 5, 1)])) is not None),
        ("setUp: a header store (slot 0) changing only dailyIdx, right after a vm.load of it, passes",
         judge(ev_setup([fx_end, dict(cheat("load(address,bytes32)", gid, 0), out=f"0x{0x0102030405:064x}"),
                         cheat("store(address,bytes32,bytes32)", gid, 0, 0x0102030405 ^ (0x09 << 24))])) is None),
        ("setUp: a header store (slot 0) changing rngLockedFlag after a vm.load refuses",
         judge(ev_setup([fx_end, dict(cheat("load(address,bytes32)", gid, 0), out=f"0x{0:064x}"),
                         cheat("store(address,bytes32,bytes32)", gid, 0, 1 << (8 * 19))])) is not None),
        ("setUp: a header store (slot 0) with no load before it refuses (its bytes cannot be told apart)",
         judge(ev_setup([fx_end, cheat("store(address,bytes32,bytes32)", gid, 0, 9 << 24)])) is not None),
        ("setUp: the shared fixture's seeding (slot 4's lastDailyRequestWallDay, after a load) before its "
         "rng-fixture-end marker passes", judge(ev_setup([load4, cheat("store(address,bytes32,bytes32)", gid, 4, 9 << 216),
                                                          fx_end])) is None),
        # 7b-6 / S3: vm.load is a view cheatcode, traced as a STATICCALL; the pairing holds only with
        # nothing between the load and the store that can change state (7b-3)
        ("7b-6 S3 the shared fixture's slot-4 seeding with the load traced as a STATICCALL (as Foundry does) passes",
         judge(ev_setup([sload4, cheat("store(address,bytes32,bytes32)", gid, 4, 9 << 216), fx_end])) is None),
        ("7b-6 S3 a header store changing only dailyIdx after a STATICCALL load passes",
         judge(ev_setup([fx_end, sload0(0x0102030405), cheat("store(address,bytes32,bytes32)", gid, 0, 0x0102030405 ^ (0x09 << 24))]))
         is None),
        ("7b-6 S3 a header store changing rngLockedFlag after a STATICCALL load refuses",
         judge(ev_setup([fx_end, sload0(0), cheat("store(address,bytes32,bytes32)", gid, 0, 1 << (8 * 19))])) is not None),
        ("7b-3 load, rollback to a snapshot, store: the load does not pair (the store sets rngLockedFlag) and refuses",
         judge(ev_setup([fx_end, snap2, noise, sload0(1 << (8 * 19) | (0x09 << 24)), roll2,
                         cheat("store(address,bytes32,bytes32)", gid, 0, 1 << (8 * 19) | (0x08 << 24))]))
         is not None),
        ("7b-3 control: the same load and store with no rollback between pair (only dailyIdx changes: passes)",
         judge(ev_setup([fx_end, snap2, noise, roll2, sload0(1 << (8 * 19) | (0x09 << 24)),
                         cheat("store(address,bytes32,bytes32)", gid, 0, 1 << (8 * 19) | (0x08 << 24))]))
         is None),
        ("7b-3 the fixture allowlist: load, rollback, store of slot 4 before the marker does not pair and refuses",
         judge(ev_setup([snap2, sload4, roll2, cheat("store(address,bytes32,bytes32)", gid, 4, 9 << 216), fx_end]))
         is not None),
        ("7b-3 a non-static frame between the load and the store (a helper that may write) breaks the pairing",
         judge(ev_setup([fx_end, sload0(0x0102030405), {"to": helper, "data": g.calldata("0x22222222")},
                         cheat("store(address,bytes32,bytes32)", gid, 0, 0x0102030405 ^ (0x09 << 24))])) is not None),
        # 7b-1: cheatcodes that rewrite protocol state without a store row
        # round-19 machinery: the draw tables a word picks from (incinerator header, BAF draw day, BAF board)
        ("setUp: a store into WWXRP._incinHeader (slot 39) refuses",
         judge(ev_setup([fx_end, cheat("store(address,bytes32,bytes32)", int(ad["WWXRP"], 16), 39, 5)])) is not None),
        ("setUp: a store into the BAF board (JACKPOTS slot 3, bafTop) refuses",
         judge(ev_setup([fx_end, cheat("store(address,bytes32,bytes32)", int(ad["JACKPOTS"], 16), 3, 5)])) is not None),
        ("setUp: a store into COINFLIP slot 4 changing bafDrawDay (bytes 16..18) after a load refuses",
         judge(ev_setup([fx_end, dict(cheat("load(address,bytes32)", int(ad["COINFLIP"], 16), 4), out=f"0x{0:064x}",
                                      kind="STATICCALL"),
                         cheat("store(address,bytes32,bytes32)", int(ad["COINFLIP"], 16), 4, 7 << 128)])) is not None),
        ("setUp: a store into JACKPOTS slot 2 changing only lastBafResolvedDay (bytes 0..2) after a load passes",
         judge(ev_setup([fx_end, dict(cheat("load(address,bytes32)", int(ad["JACKPOTS"], 16), 2), out=f"0x{0:064x}",
                                      kind="STATICCALL"),
                         cheat("store(address,bytes32,bytes32)", int(ad["JACKPOTS"], 16), 2, 7)])) is None),
        # 8b G3: the test body acting as a protocol contract (a prank) is a state edit
        ("8b G3 a call into COINFLIP pranked as GAME inside the request window refuses the window",
         judge(ev(win([{"to": "COINFLIP", "frm": "GAME", "data": g.calldata("creditFlip_g317(uint32,uint256)", 1, 5)},
                       wcall]))) is not None),
        ("8b G3 a pranked protocol call before the window refuses too (it changed the state the window ran on)",
         judge(ev([{"to": "COINFLIP", "frm": "GAME", "data": g.calldata("creditFlip_g317(uint32,uint256)", 1, 5)}]
                  + win([wcall]))) is not None),
        ("8b G3 control: the coordinator's own fulfilment callback (pranked as VRF_COORDINATOR) is no edit",
         judge(ev([req(), wcall, {"to": "GAME", "frm": "VRF_COORDINATOR", "data": g.calldata(g.FULFIL_SIG, 1, 64, 1, 12345)},
                   crk()])) is None),
        ("8b G3 recheck: the fulfilment selector pranked as the coordinator into COINFLIP (not GAME) is an edit",
         judge(ev([req(), wcall, {"to": "COINFLIP", "frm": "VRF_COORDINATOR",
                                  "data": g.calldata(g.FULFIL_SIG, 1, 64, 1, 12345)}, ful(), crk()])) is not None),
        ("8b G3 recheck: a pranked fulfilment for an id the Game never requested (a test-chosen word) is an edit",
         judge(ev([{"to": "GAME", "frm": "VRF_COORDINATOR", "data": g.calldata(g.FULFIL_SIG, 9, 64, 1, 777)}]
                  + win([wcall]))) is not None),
        ("8b G3 recheck control: the pranked coordinator answering the Game's own request passes",
         judge(ev([req(), wcall, {"to": "GAME", "frm": "VRF_COORDINATOR", "data": g.calldata(g.FULFIL_SIG, 1, 64, 1, 12345)},
                   crk()])) is None),
        ("8b G3 recheck: setUp prank(GAME) then COINFLIP.creditFlip_g317 refuses (protocol code on the machinery)",
         judge(ev_setup([fx_end, {"to": "COINFLIP", "frm": "GAME",
                                  "data": g.calldata("creditFlip_g317(uint32,uint256)", 1, 5)}])) is not None),
        ("8b G3 recheck: setUp prank(VRF_COORDINATOR) then GAME.rawFulfillRandomWords with a chosen word refuses",
         judge(ev_setup([fx_end, {"to": "GAME", "frm": "VRF_COORDINATOR",
                                  "data": g.calldata(g.FULFIL_SIG, 9, 64, 1, 777)}])) is not None),
        ("8b G3 recheck control: the shared fixture's allow-listed setUp call (GAME -> CRAPS maintenance) passes",
         judge(ev_setup([fx_end, {"to": "CRAPS", "frm": "GAME",
                                  "data": g.calldata("runCrapsMaintenance_g10712(uint256)", 1)}])) is None),
        ("7b-1 setUp vm.prank(GAME, true) (a delegate prank: foreign code on the Game's storage) refuses",
         judge(ev_setup([fx_end, cheat("prank(address,bool)", gid, 1), {"to": helper, "kind": "DELEGATECALL",
                                                                          "data": g.calldata("0x5eed5eed")}])) is not None),
        ("7b-1 a delegate prank on COINFLIP inside the request window refuses the window",
         judge(ev(win([cheat("startPrank(address,bool)", int(ad["COINFLIP"], 16), 1),
                       {"to": helper, "kind": "DELEGATECALL", "data": g.calldata("0x5eed5eed")}, wcall]))) is not None),
        ("7b-1 control: vm.prank(GAME, false) and a plain vm.prank change nothing (passes)",
         judge(ev(win([cheat("prank(address,bool)", gid, 0), cheat("prank(address)", gid), wcall]))) is None),
        ("7b-1 setUp vm.cloneAccount(other, GAME) refuses",
         judge(ev_setup([fx_end, cheat("cloneAccount(address,address)", int(helper, 16), gid)])) is not None),
        ("7b-1 vm.cloneAccount(other, COINFLIP) inside the request window refuses the window",
         judge(ev(win([cheat("cloneAccount(address,address)", int(helper, 16), int(ad["COINFLIP"], 16)), wcall])))
         is not None),
        ("7b-1 an unreviewed cheatcode (selectFork) refuses the evidence",
         judge(ev(win([cheat("selectFork(uint256)", 1), wcall]))) is not None
         and g.evidence_problem(ev(win([cheat("selectFork(uint256)", 1), wcall])), real) is not None),
        ("7b-1 pauseTracing (a view cheatcode that hides frames) refuses",
         judge(ev(win([dict(cheat("pauseTracing()"), kind="STATICCALL"), wcall]))) is not None),
        ("7b-1 control: reviewed harmless cheatcodes (label, expectRevert, getBlockTimestamp) pass",
         judge(ev(win([cheat("label(address,string)", gid, 64, 0), cheat("expectRevert()"),
                       dict(cheat("getBlockTimestamp()"), kind="STATICCALL"), wcall]))) is None),
        ("7b-1 evidence without unknown_cheats (an older reader) fails closed",
         judge({k_: v_ for k_, v_ in ev(win([wcall])).items() if k_ != "unknown_cheats"}) is not None),
        ("S1 setUp seeding rngWordCurrent and then emitting rng-fixture-end itself refuses (not the fixture's allowlist)",
         judge(ev_setup([cheat("store(address,bytes32,bytes32)", gid, 3, 0xBEEF), fx_end])) is not None),
        ("setUp: a store into slot 4 changing rngRequestDay before the marker refuses (outside the fixture's byte mask)",
         judge(ev_setup([load4, cheat("store(address,bytes32,bytes32)", gid, 4, 7), fx_end])) is not None),
        ("setUp: a fixture store with no vm.load before it is not the fixture's (bytes unknown): refuses",
         judge(ev_setup([cheat("store(address,bytes32,bytes32)", gid, 4, 9 << 216), fx_end])) is not None),
        ("setUp: a second rng-fixture-end marker refuses", judge(ev_setup([fx_end, fx_end])) is not None),
        ("setUp: rng-fixture-end from a call frame (not the setUp frame itself) refuses",
         judge(ev_setup([g.marker_frame(0, g.FIXTURE_KEY)])) is not None),
        ("S2 setUp seeding a Coinflip day result (coinflipDayResultPacked[5]) refuses",
         judge(ev_setup([fx_end, cheat("store(address,bytes32,bytes32)", int(ad["COINFLIP"], 16),
                                       int.from_bytes(g.keccak((5).to_bytes(32, "big") + (1).to_bytes(32, "big")), "big"),
                                       0xFFFF)])) is not None),
        ("setUp: seeding a Coinflip day result under a large key (2^20) refuses (no bounded key range passes it)",
         judge(ev_setup([fx_end, cheat("store(address,bytes32,bytes32)", int(ad["COINFLIP"], 16),
                                       int.from_bytes(g.keccak((1 << 20).to_bytes(32, "big") + (1).to_bytes(32, "big")),
                                                      "big"), 1)])) is not None),
        ("setUp: a store into a Game slot no variable explains (a large or nested key) refuses",
         judge(ev_setup([fx_end, cheat("store(address,bytes32,bytes32)", gid, (1 << 255) + 12345, 1)])) is not None),
        ("setUp: a small-key entry of a Game mapping outside the machinery (ticketQueue[5]) passes",
         judge(ev_setup([fx_end, cheat("store(address,bytes32,bytes32)", gid,
                                       int.from_bytes(g.keccak((5).to_bytes(32, "big") + (9).to_bytes(32, "big")), "big"),
                                       1)])) is None),
        ("S2 setUp seeding the Parimutuel outcome words (declared slot) refuses",
         judge(ev_setup([fx_end, cheat("store(address,bytes32,bytes32)", int(ad["PARIMUTUEL"], 16), 1, 0xFFFF)]))
         is not None),
        ("S2 setUp seeding a Game daily foil draw (dailyFoilDraw[1], slot 594) refuses",
         judge(ev_setup([fx_end, cheat("store(address,bytes32,bytes32)", gid, 594, 1)])) is not None),
        ("setUp: with no fixture-end marker, RNG seeding refuses", judge(ev_setup([cheat("store(address,bytes32,bytes32)",
                                                                                        gid, 4, 9)])) is not None),
        ("setUp: a fixture-end marker from a helper contract exempts no RNG seeding",
         judge(ev_setup([cheat("store(address,bytes32,bytes32)", gid, 4, 9), dict(fx_end, to=helper)])) is not None),
        ("setUp: copyStorage into the Game, setArbitraryStorage of Craps and loadAllocs refuse (every slot)",
         all(judge(ev_setup([fx_end, c_])) is not None for c_ in (
             cheat("copyStorage(address,address)", int(helper, 16), gid),
             cheat("setArbitraryStorage(address)", int(ad["CRAPS"], 16)), cheat("loadAllocs(string)", 32, 0)))),
        ("setUp: a seeder etch restored to the own code within setUp, whose stores are not recorded, refuses "
         "(unattributable)", judge(ev_setup([fx_end, seeder_in, seed_call(None), seeder_out])) is not None),
        ("setUp: the seeder pattern with recorded stores outside the RNG machinery passes",
         judge(ev_setup([fx_end, seeder_in, seed_call([68, 1]), seeder_out])) is None),
        ("setUp: the seeder pattern with a recorded store into rngWordCurrent (slot 3) refuses",
         judge(ev_setup([fx_end, seeder_in, seed_call([3]), seeder_out])) is not None),
        ("setUp: a seeder stub left in place (no restoring etch) blocks (R1b)",
         judge(ev_setup([fx_end, seeder_in, seed_call([68])])) is not None),
        ("setUp: a seeder restored only in the test body blocks", judge(ev_setup([fx_end, seeder_in, seed_call([68])],
                                                                               body=[seeder_out])) is not None),
        ("setUp: a mock of a protocol address in setUp blocks, even cleared",
         judge(ev_setup([mock(sel), cheat("clearMockedCalls()")])) is not None),
        ("test body: a deal of a protocol balance blocks", judge(ev([cheat("deal(address,uint256)", gid, 5)] + win([wcall])))
         is not None),
        ("P8 an etch of a protocol address in the Setup phase still blocks (other code runs in the window)",
         (lambda x: judge({"format": g.EVIDENCE_FORMAT, "test": "t::x", "passed": True, "addresses": ad, **x}) is not None)(
             g.extract_evidence(g.synth_traces(ad, win([wcall]), setup=[
                 {"to": g.CHEATCODE, "data": enc_bytes_call("etch(address,bytes)", ad["GAME"], "0x00")}]), ad))),
        ("P8 a vm.store on an outside address does not block",
         judge(ev([cheat("store(address,bytes32,bytes32)", int(helper, 16), 1, 2)] + win([wcall]))) is None),
        ("P8 a vm.store rolled back (to a snapshot taken before it) before the window does not block",
         judge(ev([snap, cheat("store(address,bytes32,bytes32)", gid, 1, 2), roll] + win([wcall]))) is None),
        ("P8 a mock of another protocol address live in the window fails",
         judge(ev(win([{"to": g.CHEATCODE, "data": enc_bytes_call("mockCall(address,bytes,bytes)", ad["GAME"], "0x", "0x")},
                       wcall]))) is not None),
        ("P8 state cheats are recorded with their target: store, copyStorage (its second address), setNonce, cool, "
         "deal, setArbitraryStorage; warp and snapshot deletes too",
         [(x["cheat"], x["target"]) for x in rec["cheats"]][:6] == [(c_, ad["GAME"]) for c_ in (
             "store", "copyStorage", "setNonce", "cool", "deal", "setArbitraryStorage")]
         and [x["cheat"] for x in rec["cheats"]][6:] == ["warp", "deleteStateSnapshot"]),
        ("a rollback to a snapshot taken in another branch restores that branch's history (a writer call that "
         "branch never ran does not count)",
         judge(ev([req(), snap, noise, snap2, roll, wcall, roll2, ful(), crk()])) is not None),
        ("control: the writer call in the branch the rollback restores counts",
         judge(ev([req(), snap, wcall, snap2, roll, noise, roll2, ful(), crk()])) is None),
    ]
    # the run environment the gate credits (run_config_problem) and what the sources digest covers
    import tempfile
    with tempfile.TemporaryDirectory() as d:
        r_ = Path(d)
        _pin(r_)
        fv = "forge Version: 1.6.0-nightly\nCommit SHA: c07d504b4ae67754584f4e05ff0c547a43c50f7b\n"
        r3env = {"FOUNDRY_BLOCK_TIMESTAMP": "5", "FOUNDRY_BLOCK_NUMBER": "7", "FOUNDRY_ETH_RPC_URL": "http://x",
                 "FOUNDRY_SENDER": "0x" + "00" * 19 + "aa", "FOUNDRY_FUZZ_DEPTH": "1", "DAPP_TEST_TIMESTAMP": "1",
                 "ETH_RPC_URL": "http://y", "HOME": "/h"}
        rc_ = lambda env, v=fv, cfg="c" * 64, pins="0" * 64: {"run_config": g.run_config(env, v, cfg, pins)}  # noqa: E731
        d0 = g.sources_digest(r_)
        (r_ / "foundry.toml").write_text("[profile.default]\nvia_ir = true\n")
        g._DIGESTS.pop(str(r_.resolve()), None)
        d1 = g.sources_digest(r_)
        (r_ / "lib/forge-std/src").mkdir(parents=True)
        (r_ / "lib/forge-std/src/Vm.sol").write_text("interface Vm {}")
        g._DIGESTS.pop(str(r_.resolve()), None)
        d2 = g.sources_digest(r_)
        cases += [
            ("run environment: the pinned Foundry build with no overrides is credited", g.run_config_problem(rc_({}), r_) is None),
            ("run environment: the default deployment profile named explicitly is credited",
             g.run_config_problem(rc_({"PROFILE": "eip170", "FOUNDRY_PROFILE": "default"}), r_) is None),
            ("run environment: another Foundry build fails",
             g.run_config_problem(rc_({}, fv.replace("c07d504b", "deadbeef")), r_) is not None),
            ("run environment: the lite profile (no via-IR: other gas, other stops) fails",
             g.run_config_problem(rc_({"FOUNDRY_PROFILE": "lite"}), r_) is not None),
            ("run environment: an overridden fuzz seed fails",
             g.run_config_problem(rc_({"FOUNDRY_FUZZ_SEED": "0x1"}), r_) is not None),
            ("run environment: another deployment profile fails",
             g.run_config_problem(rc_({"PROFILE": "glamsterdam"}), r_) is not None),
            ("run environment: evidence without one fails", g.run_config_problem({}, r_) is not None),
            ("the sources digest covers foundry.toml and forge-std", len({d0, d1, d2}) == 3),
            ("R3 run environment: FOUNDRY_* keys outside the old list (block timestamp, sender, RPC) are recorded",
             set(rc_(r3env)["run_config"]["env"]) == set(r3env) - {"HOME"}
             and rc_(r3env)["run_config"]["env"]["FOUNDRY_ETH_RPC_URL"] == "<redacted>"),
            ("R3 run environment: an overridden block timestamp (or any recorded FOUNDRY_* key) fails",
             g.run_config_problem(rc_({"FOUNDRY_BLOCK_TIMESTAMP": "5"}), r_) is not None),
            ("R3 run environment: a DAPP_* or ETH_RPC_URL variable fails",
             g.run_config_problem(rc_({"DAPP_TEST_TIMESTAMP": "5"}), r_) is not None
             and g.run_config_problem(rc_({"ETH_RPC_URL": "http://x"}), r_) is not None),
            ("R3 run environment: another effective forge configuration (forge config --json) fails",
             g.run_config_problem(rc_({}, cfg="d" * 64), r_) is not None),
            ("R3 run environment: a run without the patched ContractAddresses.sol hash fails",
             g.run_config_problem(rc_({}, pins=None), r_) is not None),
        ]
        # the digest follows the digested JS files' local imports (6b F)
        (r_ / "scripts/lib").mkdir(parents=True)
        (r_ / "scripts/lib/patchForFoundry.js").write_text('import { x } from "./patchContractAddresses.js";\n')
        (r_ / "scripts/lib/patchContractAddresses.js").write_text("import './vrfNativeConfig.js';\nexport const x = 1;\n")
        (r_ / "scripts/lib/vrfNativeConfig.js").write_text("export const y = 1;\n")
        g._DIGESTS.pop(str(r_.resolve()), None)
        d3 = g.sources_digest(r_)
        (r_ / "scripts/lib/vrfNativeConfig.js").write_text("export const y = 2;\n")
        g._DIGESTS.pop(str(r_.resolve()), None)
        d4 = g.sources_digest(r_)
        cases += [("F the digest covers the local modules a digested JS file imports, transitively",
                   g.js_closure(r_, g.DIGEST_FILES) == ["scripts/lib/patchContractAddresses.js",
                                                         "scripts/lib/patchForFoundry.js", "scripts/lib/vrfNativeConfig.js"]
                   and d3 != d4)]
        jd = r_ / "runlog"
        (jd / "b1").mkdir(parents=True)
        (jd / "b1/x-inputs.json").write_text(json.dumps({"contracts/ContractAddresses.sol": "a" * 64}))
        same = patched_pins(jd)
        (jd / "b1/y-inputs.json").write_text(json.dumps({"contracts/ContractAddresses.sol": "b" * 64}))
        cases += [("F the patched ContractAddresses.sol hash comes from the batches' input manifests, and batches "
                   "that disagree record none", same == "a" * 64 and patched_pins(jd) is None)]
    with tempfile.TemporaryDirectory() as d:
        cases += [("run environment: a tree without a CI Foundry pin credits no run",
                   g.run_config_problem({"run_config": g.run_config({}, "Commit SHA: c07d504b")}, Path(d)) is not None)]
    # chunking variants: per marked variant, each committed crank call's stop worker
    mod = "GAME_JACKPOT_MODULE"
    ad2 = dict(ad, GAME_MINER_MODULE=g.synth_address("GAME_MINER_MODULE"), **{mod: g.synth_address(mod)})

    def mine(items, ok=True, broke=False, via="GAME", sig="mineRun(uint32)"):
        work = [{"to": mod, "kind": "DELEGATECALL", "data": g.calldata("0x66666666", i)} for i in items]
        if broke:
            work.append({"to": mod, "kind": "DELEGATECALL", "data": g.calldata("0x66666666", 99), "ok": False})
        return {"to": via, "data": g.calldata(sig, 0), "ok": ok, "sub": [
            {"to": "GAME_MINER_MODULE", "kind": "DELEGATECALL", "data": g.calldata("0x77777777"), "sub": work}]}

    def chunks(frames):
        x = g.extract_evidence(g.synth_traces(ad2, frames), ad2)
        return g.chunk_variants({"passed": True, **x}, crank)
    two = chunks([snap, g.marker_frame(1), mine([1]), mine([2, 3]), roll, g.marker_frame(2), mine([1, 2, 3])])
    probe = chunks([g.marker_frame(1), mine([1]), snap, mine([2]), roll, mine([2, 3])])
    cases += [
        ("chunk variants: each marked variant lists its crank calls' stop workers, and they differ",
         [v["variant"] for v in two] == [1, 2] and len(two[0]["stops"]) == 2 and len(two[1]["stops"]) == 1
         and len({v["stopped_at"] for v in two}) == 2 and two[0]["stops"][1] == two[1]["stops"][0]),
        ("chunk variants: a probe rolled back inside the variant is not a stop",
         len(probe) == 1 and len(probe[0]["stops"]) == 2),
        ("chunk variants: a failed crank call is counted, not a stop; a broken worker is the stop",
         (lambda v: v[0]["failed_calls"] == 1 and len(v[0]["stops"]) == 1 and "!" in v[0]["stops"][0])(
             chunks([g.marker_frame(1), mine([1], ok=False), mine([1], broke=True)]))),
        ("chunk variants: sDGNRS.gameAdvance counts once (not again for its inner mineRun)",
         len(chunks([g.marker_frame(1), {"to": "SDGNRS", "data": g.calldata("gameAdvance(uint32)", 0),
                                         "sub": [dict(mine([1]), frm="SDGNRS")]}])[0]["stops"]) == 1),
        ("chunk variants: no marker, no variants", chunks([mine([1]), mine([2])]) == []),
    ]
    import tempfile
    with tempfile.TemporaryDirectory() as d:
        x = g.extract_evidence(g.synth_traces(ad2, [g.marker_frame(1), mine([1])]), ad2)
        _pin(Path(d))
        fresh = {"format": g.EVIDENCE_FORMAT, "test": "t::a", "passed": True, "sources_sha256": g.sources_digest(Path(d)),
                 "run_config": g.synth_run_config(Path(d)), **x}
        cw = ["GAME.mineRun(uint32)", "GAME.minerAction()", "SDGNRS.gameAdvance(uint32)"]
        det = "test/fuzz/MineFlipDeterminism.t.sol"
        sp = split_by_verbosity(["py", "groups.py", "--log-dir", "L", "--file", "test/a.t.sol", "--file", det,
                                 "--match-test", "^(x)"],
                                [("test/a.t.sol", "test_x"), (det, "test_chunking"), (det, "test_corroborate_gas")])
        cases += [("only the determinism witnesses' corroboration tests run at -vvvvv (traced SSTOREs); every "
                   "other test, their other determinism tests included, at -vvvv",
                   [(n_, v_, [a for a in c_ if a.endswith(".sol")], c_[-1]) for n_, c_, v_ in sp]
                   == [("traced", "-vvvv", ["test/a.t.sol", det], r"^(?:test_chunking|test_x)\b"),
                       ("steps", "-vvvvv", [det], r"^(?:test_corroborate_gas)\b")]
                   and all(c_[:4] == ["py", "groups.py", "--log-dir", "L"] for _n, c_, _v in sp))]
        cases += [("chunk evidence is read only from evidence of this tree's sources",
                   set(g.chunk_evidence({"t::a": fresh, "t::b": dict(fresh, test="t::b", sources_sha256="0")}, Path(d), cw))
                   == {"t::a"})]
    # a token the protocol CREATEs (the Vault's DGVE share) resolves through its own key and address
    ads = dict(ad, DGVE=g.synth_address("DGVE"))
    dcall = {"to": "DGVE", "data": W}

    def ev_s(frames, created=None):
        x = g.extract_evidence(g.synth_traces(ads, frames, created), ads)
        return {"format": g.EVIDENCE_FORMAT, "test": "t::s", "passed": True, "addresses": ads, **x}
    cases += [
        ("a writer on a protocol-created share token (DGVE) resolves to its address and passes when created",
         g.window_problem(ev_s(win([dcall])), "DGVE", sel, crank, "call", None, "consume") is None),
        ("a writer on a share token the trace never created fails",
         g.window_problem(ev_s(win([dcall]), created=[ads[k] for k in ads if k != "DGVE"]), "DGVE", sel, crank,
                          "call", None, "consume") is not None),
        ("a call at the share token's address does not count for another key",
         g.window_problem(ev_s(win([dcall])), "COINFLIP", sel, crank, "call", None, "consume") is not None)]
    with tempfile.TemporaryDirectory() as d:
        (Path(d) / "contracts").mkdir()
        (Path(d) / "contracts" / "DegenerusVault.sol").write_text(
            '// new DegenerusVaultShare("x", "XX", "y")\ncontract V {\n  function f() { a = new Other(1);\n'
            '    b = new DegenerusVaultShare("Flip", "DGVF", "f");\n    /* new DegenerusVaultShare("z","ZZ","z") */\n'
            '    c = new DegenerusVaultShare("Eth", "DGVE", "e"); } }\n')
        cases += [("Vault share nonces count every `new` in source order and skip comments",
                   vault_share_nonces(Path(d)) == {"DGVF": 2, "DGVE": 3})]
    real = Path(__file__).resolve().parents[1]
    if (real / "contracts" / "DegenerusVault.sol").is_file():
        cases += [("the Vault's share tokens take CREATE nonces DGVF 1, DGVE 2 in this tree",
                   vault_share_nonces(real) == {"DGVF": 1, "DGVE": 2})]
    return cases


def self_test():
    import tempfile
    ok = True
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
        # JSON logs: compiler noise lines are skipped; suites map to their files; fuzz names lose
        # their parameter list; evidence files round-trip through the gate's loader
        jrun = Path(d) / "run-j"
        jrun.mkdir()
        res = {"status": "Success", "kind": {"Unit": {"gas": 1}}, "traces": []}
        (jrun / "b.log").write_text("Compiling 3 files\n" + json.dumps(
            {"test/a.t.sol:A": {"test_results": {"test_x()": res, "testFuzz_y(uint256)": dict(res, status="Failure")}}}) + "\n")
        jr = {(p_, n_): r_["status"] for p_, n_, r_ in json_results(jrun)}
        # streamed step reduction: across tiny read chunks, only SSTORE steps survive, the rest of
        # the JSON is unchanged, and a "steps":[ inside a string is not taken for a key
        stp = [{"pc": 1, "op": "PUSH1", "stack": ["0x1"]},
               {"pc": 2, "op": "SSTORE", "storage_change": {"key": "0x5", "value": "0x1", "had_value": "0x0",
                                                             "reason": "SSTORE"}},
               {"pc": 3, "op": "SLOAD", "storage_change": {"key": "0x5", "value": "0x1", "reason": "SLOAD"}},
               {"pc": 4, "note": 'x "steps":[ y]'}]
        big = {"test/a.t.sol:A": {"test_results": {"test_s()": {"status": "Success", "traces": [["Execution", {
            "arena": [{"idx": 0, "trace": {"address": "0xab", "steps": stp, "data": '"steps":[1,2]'}},
                      {"idx": 1, "trace": {"steps": []}}]}]]}}}}
        (jrun / "s.log").write_text("noise line\n" + json.dumps(big) + "\n" + json.dumps(big)[:0] + "tail\n")
        red = [x for x in reduced_lines(jrun / "s.log", chunk=7)]
        want = json.loads(json.dumps(big))
        want["test/a.t.sol:A"]["test_results"]["test_s()"]["traces"][0][1]["arena"][0]["trace"]["steps"] = [
            {"storage_change": stp[1]["storage_change"]}]
        cases += [("streamed step reduction keeps only SSTORE steps and the rest of the JSON, at any read size",
                   red[0] == "noise line" and json.loads(red[1]) == want and red[2] == "tail")]
        cases += [("JSON results map suites to files and names without parameters",
                   jr == {("test/a.t.sol", "test_x"): "Success", ("test/a.t.sol", "testFuzz_y"): "Failure"})]
        edir = Path(d) / "ev"
        edir.mkdir()
        (edir / "a.json").write_text(json.dumps(evidence_of("test/a.t.sol::test_x", res, {"GAME": "0x01"}, "ab")))
        (edir / "junk.json").write_text(json.dumps({"format": "other", "test": "test/a.t.sol::test_y"}))
        le = rng_gates.load_evidence(edir)
        cases += [("the gate's loader reads the runner's evidence files and ignores other formats",
                   set(le) == {"test/a.t.sol::test_x"} and le["test/a.t.sol::test_x"]["passed"] is True)]
    cases += _evidence_cases()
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
    ap.add_argument("--evidence-dir", help="write per-test execution evidence (traced run) here")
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
    if args.evidence_dir:
        return evidence_run(root, cmd, log_dir, tests, Path(args.evidence_dir), args.json_out)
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


def split_by_verbosity(cmd, tests):
    """[(name, command, verbosity)]: the dedicated corroboration tests of the determinism witnesses
    (names starting rng_gates.CORROBORATION_PREFIX in rng_gates.CHUNK_WITNESS_FILES) at -vvvvv, so
    Foundry records the Execution steps whose SSTOREs corroborate their rng-chunk-wrote markers;
    every other witness, the determinism witnesses' other tests included, at -vvvv (a full
    determinism run at -vvvvv is ~27 bytes per gas: hundreds of GB). Each command keeps the base
    arguments of cmd, with its own --file arguments and a --match-test of its own names."""
    base, i = [], 0
    while i < len(cmd):
        if cmd[i] in ("--file", "--match-test"):
            i += 2
        else:
            base.append(cmd[i])
            i += 1
    deep = sorted((p, f) for p, f in tests if p in rng_gates.CHUNK_WITNESS_FILES
                  and f.startswith(rng_gates.CORROBORATION_PREFIX))
    rest = sorted(t for t in tests if t not in deep)
    out = []
    for name, ts, v in (("traced", rest, "-vvvv"), ("steps", deep, "-vvvvv")):
        if ts:
            files = sorted({p for p, _ in ts})
            names = sorted({f for _, f in ts})
            out.append((name, base + [a for f in files for a in ("--file", f)]
                        + ["--match-test", "^(?:" + "|".join(re.escape(n) for n in names) + r")\b"], v))
    return out


def evidence_run(root, cmd, log_dir, tests, out_dir: Path, json_out):
    """The witness run with Foundry tracing; results and evidence come from the JSON logs (the
    group runner's text totals are absent in JSON mode, so its exit code is not the verdict)."""
    addresses = address_map(root)
    digest = rng_gates.sources_digest(root)        # before the run patches ContractAddresses.sol
    import os
    run_env = dict(os.environ)
    config_sha = rng_gates.forge_config_sha(root, env=run_env)     # the configuration this run sees
    rc = 0
    for name, files, verbosity in split_by_verbosity(cmd, tests):
        sub = log_dir / name
        sub.mkdir(parents=True, exist_ok=True)
        run_cmd = files + ["--json", verbosity]
        run_cmd[run_cmd.index("--log-dir") + 1] = str(sub)
        print("running:", " ".join(run_cmd), flush=True)
        with (sub / "runner.out").open("w") as fh:
            rc = max(rc, subprocess.run(run_cmd, cwd=root, stdout=fh, stderr=subprocess.STDOUT).returncode)
    config = rng_gates.run_config(run_env, forge_version(), config_sha, patched_pins(log_dir))
    why = rng_gates.run_config_problem({"run_config": config}, root)
    if why:
        print(f"WARNING the gate will not credit this run's evidence: {why}")
    rng_gates._DIGESTS.pop(str(Path(root).resolve()), None)
    if rng_gates.sources_digest(root) != digest:
        print("FAIL the sources changed during the evidence run (or were not restored); no evidence written")
        return 1
    want = {f"{p}::{f}" for p, f in tests}
    out_dir.mkdir(parents=True, exist_ok=True)
    for old in out_dir.glob("*.json"):
        old.unlink()                               # only this run's evidence
    got, files = {}, {}
    for path, name, res in json_results(log_dir):
        ref = f"{path}::{name}"
        if ref not in want:
            continue
        ev = evidence_of(ref, res, addresses, digest, config)
        if ref in got:
            # a suite run twice (an imported helper suite): both runs must pass; keep the first trace
            if got[ref] and not ev["passed"]:
                first = json.loads(files[ref].read_text())
                first["passed"] = False
                files[ref].write_text(json.dumps(first))
            got[ref] = got[ref] and ev["passed"]
            continue
        got[ref] = ev["passed"]
        files[ref] = out_dir / (re.sub(r"[^\w.-]+", "_", ref) + ".json")
        files[ref].write_text(json.dumps(ev))
    bad = sorted(want - {r for r, ok in got.items() if ok})
    for n in bad:
        print(f"FAIL witness test did not pass: {n}")
    if json_out:
        Path(json_out).write_text(json.dumps({r: got.get(r, False) for r in sorted(want)}, indent=1))
    print(f"evidence for {len(got)} of {len(want)} witness tests in {out_dir} (group runner exit {rc})")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
