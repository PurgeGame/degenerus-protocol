"""Shared helpers for the randomness completeness gates (check-rng-entries.py, check-rng-inputs.py).

The facts come from scripts/lib/rng_flow.py (SlithIR analysis of a Foundry build). They are cached
in the build directory by source digest, so both gates share one analysis run.
"""

from __future__ import annotations

import hashlib
import json
import re
import sys
from collections import Counter, defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HANDLERS = ("test/fuzz/handlers/AnyInputHandler.sol", "test/fuzz/handlers/RngTwinHandler.sol")

RED = "\033[0;31m"
GREEN = "\033[0;32m"
NC = "\033[0m"


def load_facts(args) -> dict:
    """Facts from --facts, else computed (and cached) from the build directory."""
    if getattr(args, "facts", None):
        return json.loads(Path(args.facts).read_text())
    if not getattr(args, "out", None):
        sys.exit("give a Foundry build directory (forge build --skip test --build-info) or --facts")
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import rng_flow  # noqa: E402  (imports Slither)

    return rng_flow.compute_facts(Path(args.out).resolve(), ROOT)


def read_tsv(path: Path) -> list[list[str]]:
    rows = []
    for line in path.read_text().splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        cols = line.split("\t")
        if cols[0] in ("CLASS", "ENTRY"):
            continue
        rows.append(cols)
    return rows


_FILE_FUNCS: dict[str, dict[str, str]] = {}


def file_functions(path: Path) -> dict[str, str]:
    """Functions defined in a Solidity file; a name inside a comment or a string does not count."""
    key = str(path.resolve())
    if key not in _FILE_FUNCS:
        _FILE_FUNCS[key] = solidity_functions(path.read_text()) if path.is_file() else {}
    return _FILE_FUNCS[key]


def strip_comments_strings(text: str) -> str:
    """Comments and the contents of string literals blanked (line breaks kept)."""
    out, i, n = [], 0, len(text)
    while i < n:
        c = text[i]
        if text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append("".join(ch if ch == "\n" else " " for ch in text[i:j]))
            i = j
        elif c in "\"'":
            j = i + 1
            while j < n and text[j] != c:
                j += 2 if text[j] == "\\" else 1
            out.append(c + " " * (min(j, n) - i - 1) + (c if j < n else ""))
            i = j + 1
        else:
            out.append(c)
            i += 1
    return "".join(out)


def solidity_functions(text: str) -> dict[str, str]:
    """name -> body text for every function in a Solidity source (brace matched). Definitions and
    braces are read with comments and string literals blanked (a name inside either never counts);
    the bodies keep their original text (signature strings in calls stay visible)."""
    out = {}
    raw = text
    text = strip_comments_strings(raw)
    for m in re.finditer(r"\bfunction\s+(\w+)\s*\(", text):
        start = text.find("{", m.end())
        semi = text.find(";", m.end())
        if start < 0 or (0 <= semi < start):
            continue
        depth, i = 0, start
        while i < len(text):
            c = text[i]
            if c == "{":
                depth += 1
            elif c == "}":
                depth -= 1
                if depth == 0:
                    break
            i += 1
        out.setdefault(m[1], raw[m.start():i + 1])
    return out


def handler_targets(text: str) -> dict[str, str]:
    """Handler address names -> deployment keys (`address(game)` and `game` are the Game)."""
    names = {"address(game)": "GAME", "game": "GAME"}
    for m in re.finditer(r"address\s+internal\s+constant\s+(\w+)\s*=\s*ContractAddresses\.(\w+)", text):
        names[m[1]] = m[2]
    return names


def door_calls(root: Path = ROOT) -> dict[tuple[str, str], list[str]]:
    """(deployment key, signature) -> handler doors (`file::function`) whose body sends it."""
    out: dict[tuple[str, str], list[str]] = {}
    targets = {}
    for rel in HANDLERS:
        p = root / rel
        if p.is_file():
            targets.update(handler_targets(p.read_text()))
    for rel in HANDLERS:
        p = root / rel
        if not p.is_file():
            continue
        for name, body in solidity_functions(p.read_text()).items():
            for m in re.finditer(r"_call\(\s*[^,]+,\s*([\w().]+)\s*,[^;]*?encodeWithSignature\(\s*\"([^\"]+)\"",
                                 body, re.S):
                key = targets.get(m[1].strip())
                if key:
                    out.setdefault((key, m[2]), []).append(f"{rel}::{name}")
    return out


def _hints(key: str) -> list[str]:
    parts = [p for p in key.lower().split("_") if p]
    out = {p for p in parts if len(p) >= 4} | {key.lower().replace("_", "")} | {p[:3] for p in parts if len(p) >= 3}
    return sorted(out)


def test_calls(root: Path, ref: str, signature: str, key: str | None = None) -> bool:
    """`path::test` exists and its body calls the entry: the signature string, or
    `<receiver>.<name>(` with a receiver that names the contract (when `key` is given)."""
    if "::" not in ref:
        return False
    rel, fn = ref.split("::", 1)
    body = file_functions(root / rel).get(fn)
    if body is None:
        return False
    if "handlers/" in rel and "_call(" in body:
        # a handler door: the call must go to this entry's contract
        return key is None or any(r == f"{rel}::{fn}" for r in door_calls(root).get((key, signature), []))
    if f'"{signature}"' in body:
        return True
    if signature in ("receive()", "fallback()"):
        for m in re.finditer(r"address\((\w+)\)\.call\{value:[^}]*\}\(\s*\"\"\s*\)", body):
            if key is None or any(h in m[1].lower() for h in _hints(key)):
                return True
        return False
    name = signature.split("(")[0]
    for m in re.finditer(rf"([\w\]\[]+)\)?\s*\.{re.escape(name)}\s*[({{]", body):
        recv = m[1].lower()
        if key is None or any(h in recv for h in _hints(key)):
            return True
    return False


def test_exists(root: Path, ref: str) -> bool:
    if "::" not in ref:
        return False
    rel, fn = ref.split("::", 1)
    return fn in file_functions(root / rel)


# ---- execution evidence of the witness tests -----------------------------------------------------
# scripts/run-rng-witness-tests.py --evidence-dir writes one JSON per witness test, read from the
# Foundry traces of that run (forge test --json -vvvv; nothing in the test records anything):
#   {"format": EVIDENCE_FORMAT, "test": "path::name", "passed": bool, "sources_sha256": hex,
#    "addresses": {key: address}, "created": [address],
#    "calls":  [{"seq", "end", "phase", "depth", "to", "keys", "from", "from_keys", "sel", "ok", "kept",
#                "revert", "request_id"?, "word"?}],
#    "events": [{"seq", "event", "word", "kept", "emitter_keys"}],
#    "cheats": [{"seq", "cheat", "target", "data4"?, "id"?}]}
# seq orders every frame of the Deployment, Setup and Execution traces (pre-order); end is the
# last seq inside the frame; ok is the frame's own success, kept that the frame and every frame
# around it succeeded (its writes persisted); revert the first four bytes a failed frame returned.
# Only CALL frames to or from a deployed address, coordinator requests and cheatcode calls that
# mock, etch or roll back state are kept.
EVIDENCE_FORMAT = "rng-witness-evidence/1"
CHEATCODE = "0x7109709ecfa91a80626ff3989d68f67f5b1dd12d"
REQUEST_SIG = "requestRandomWords((bytes32,uint256,uint16,uint32,uint32,bytes))"
FULFIL_SIG = "rawFulfillRandomWords(uint256,uint256[])"
# events a word application emits (the word is the second data word)
APPLIED_EVENTS = ("DailyRngApplied(uint24,uint256,uint256)", "LootboxRngApplied(uint48,uint256,uint256)")
MOCK_CHEATS = {  # signature -> index of the target's calldata argument (None: no calldata filter)
    "mockCall(address,bytes,bytes)": 1, "mockCall(address,uint256,bytes,bytes)": 2,
    "mockCall(address,bytes4,bytes)": 1, "mockCall(address,uint256,bytes4,bytes)": 2,
    "mockCalls(address,bytes,bytes[])": 1, "mockCalls(address,uint256,bytes,bytes[])": 2,
    "mockCallRevert(address,bytes,bytes)": 1, "mockCallRevert(address,uint256,bytes,bytes)": 2,
    "mockCallRevert(address,bytes4,bytes)": 1, "mockCallRevert(address,uint256,bytes4,bytes)": 2,
    "mockFunction(address,address,bytes)": 2, "etch(address,bytes)": None}
CLEAR_CHEATS = ("clearMockedCalls()",)
SNAPSHOT_CHEATS = ("snapshot()", "snapshotState()")
ROLLBACK_CHEATS = ("revertTo(uint256)", "revertToState(uint256)", "revertToAndDelete(uint256)",
                   "revertToStateAndDelete(uint256)")


# workers the miner runs by an outside call (not a delegatecall): their frames are worker rows too
EXTERNAL_WORKER_SIGS = ("runGrowthWork(uint256)", "runRedemptionWork(uint256,uint256)",
                        "runCrapsReadWork(uint48,uint256)", "runCrapsMaintenance_g10712(uint256)")


def _result_flags(out: str):
    """(progressed, done) of a worker frame's returned MineFlipGas.Result (three words, the first
    two booleans), else (None, None)."""
    if len(out) != 192:
        return None, None
    a, b = _word(out, 0), _word(out, 1)
    if a.lstrip("0") not in ("", "1") or b.lstrip("0") not in ("", "1"):
        return None, None
    return a.endswith("1"), b.endswith("1")


# a test marks the start of each chunking variant with forge-std's
# `emit log_named_uint("rng-chunk-variant", k)` (from the test contract, outside the protocol)
MARKER_KEY = "rng-chunk-variant"
MARKER_SIG = "log_named_uint(string,uint256)"


def keccak(data: bytes) -> bytes:
    try:
        from Crypto.Hash import keccak as _k
        h = _k.new(digest_bits=256)
        h.update(data)
        return h.digest()
    except ImportError:
        from eth_hash.auto import keccak as _k2
        return _k2(data)


def selector(sig: str) -> str:
    """`0x` and the first four bytes of keccak256(signature)."""
    return "0x" + keccak(sig.encode()).hex()[:8]


def writer_selector(sig: str) -> str:
    """The calldata prefix a call to the writer `sig` carries: `0x` (empty calldata, a plain value
    transfer) for `receive()`, else its selector."""
    return "0x" if sig == "receive()" else selector(sig)


def abi_signature(writer: str, enums=frozenset()) -> tuple[str, str] | None:
    """(deployment key, ABI signature) of a writer `KEY.name(types)`: an enum (by its last name
    component, possibly an array) reads as uint8; None for an ambient writer or a malformed one."""
    m = re.fullmatch(r"([A-Z][A-Z0-9_]*)\.(\w+)\((.*)\)", writer)
    if not m or m[1] == "ANY":
        return None
    types = []
    depth, cur = 0, ""
    for ch in m[3]:
        if ch == "," and depth == 0:
            types.append(cur)
            cur = ""
            continue
        depth += (ch == "(") - (ch == ")")
        cur += ch
    if cur.strip():
        types.append(cur)
    out = []
    for t in types:
        t = t.strip().replace(" ", "")
        tm = re.fullmatch(r"([\w.]+)((?:\[\d*\])*)", t)
        out.append("uint8" + tm[2] if tm and tm[1].split(".")[-1] in enums else t)
    return m[1], f"{m[2]}({','.join(out)})"


_DIGESTS: dict[str, str] = {}


def sources_digest(root: Path) -> str:
    """sha256 over the paths and bytes of every .sol file under contracts/ and test/ (the sources
    a witness run executes); cached per root."""
    key = str(Path(root).resolve())
    if key not in _DIGESTS:
        h = hashlib.sha256()
        for sub in ("contracts", "test"):
            base = Path(root) / sub
            for p in sorted(base.rglob("*.sol")) if base.is_dir() else []:
                h.update(str(p.relative_to(root)).encode() + b"\0" + p.read_bytes() + b"\0")
        _DIGESTS[key] = h.hexdigest()
    return _DIGESTS[key]


def load_evidence(path: Path) -> dict:
    """{path::name: evidence} from a directory of per-test evidence files or one file (a single
    evidence object or a list of them); a file of another format is ignored."""
    path = Path(path)
    files = sorted(path.glob("*.json")) if path.is_dir() else [path] if path.is_file() else []
    out = {}
    for f in files:
        try:
            x = json.loads(f.read_text())
        except (OSError, ValueError):
            continue
        for ev in x if isinstance(x, list) else [x]:
            if isinstance(ev, dict) and ev.get("format") == EVIDENCE_FORMAT and isinstance(ev.get("test"), str):
                out[ev["test"]] = ev
    return out


def _word(data: str, i: int) -> str:
    """The i-th 32-byte word of hex data (no 0x), or ''."""
    return data[64 * i:64 * (i + 1)]


def _marker(data: str):
    """The variant number of a `log_named_uint(MARKER_KEY, k)` log's data, else None."""
    d = data[2:]
    try:
        off, val = int(_word(d, 0), 16) * 2, int(_word(d, 1), 16)
        n = int(d[off:off + 64], 16)
        key = bytes.fromhex(d[off + 64:off + 64 + 2 * n]).decode()
    except (ValueError, UnicodeDecodeError):
        return None
    return val if key == MARKER_KEY else None


def _cheat_args(sig: str, data: str):
    """(target address, first four bytes of the mocked calldata or None) of a cheatcode call."""
    target = "0x" + _word(data, 0)[24:] if len(_word(data, 0)) == 64 else None
    idx = MOCK_CHEATS.get(sig)
    if idx is None:
        return target, None
    w = _word(data, idx)
    if "bytes4" in sig.split(",")[idx]:
        return target, "0x" + w[:8] if w else None
    try:
        off = int(w, 16) * 2
        n = int(data[off:off + 64], 16)
    except ValueError:
        return target, ""
    return target, "0x" + data[off + 64:off + 64 + 2 * min(n, 4)]


def extract_evidence(traces, addresses: dict) -> dict:
    """{"calls", "events", "cheats", "created"} of a test's Foundry trace arenas
    ([[kind, {"arena": [...]}], ...], in phase order) with addresses {key: address}."""
    by_addr = defaultdict(list)
    for k, a in addresses.items():
        by_addr[a.lower()].append(k)
    req, ful = selector(REQUEST_SIG), selector(FULFIL_SIG)
    applied = {"0x" + keccak(s.encode()).hex(): s.split("(")[0] for s in APPLIED_EVENTS}
    marker_topic = "0x" + keccak(MARKER_SIG.encode()).hex()
    cheats = {selector(s): s for s in list(MOCK_CHEATS) + list(CLEAR_CHEATS) + list(SNAPSHOT_CHEATS)
              + list(ROLLBACK_CHEATS)}
    calls, events, cheat_rows, created, workers, markers = [], [], [], [], [], []
    ext_sels = {selector(x) for x in EXTERNAL_WORKER_SIGS}
    code_sha = {}
    seq = 0
    for phase, body in traces or []:
        arena = (body or {}).get("arena") or []
        base = seq
        ctx, kept, ends = {}, {}, {}
        for n in arena:
            t = n["trace"]
            p = n.get("parent")
            kind = t.get("kind", "")
            addr = (t.get("address") or "").lower()
            ctx[n["idx"]] = ctx.get(p, addr) if kind in ("DELEGATECALL", "CALLCODE") and p is not None else addr
            kept[n["idx"]] = bool(t.get("success")) and (p is None or kept.get(p, False))
        # the last pre-order index inside each frame
        for n in reversed(arena):
            i = n["idx"]
            ends[i] = max([i] + [ends[c] for c in n.get("children", [])])
        for n in arena:
            i, t = n["idx"], n["trace"]
            s = base + i
            seq = max(seq, s + 1)
            kind = t.get("kind", "")
            to = (t.get("address") or "").lower()
            data = (t.get("data") or "0x")[2:]
            sel = "0x" + data[:8]
            out = (t.get("output") or "0x")[2:]
            if kind in ("CREATE", "CREATE2") and kept[i]:
                created.append(to)
                code_sha[to] = hashlib.sha256(bytes.fromhex(out[:len(out) // 2 * 2])).hexdigest()[:32]
            for lg in n.get("logs", []):
                raw = lg.get("raw_log") or {}
                topics = raw.get("topics") or []
                if topics and topics[0].lower() in applied:
                    w = _word((raw.get("data") or "0x")[2:], 1)
                    events.append({"seq": s, "event": applied[topics[0].lower()],
                                   "word": "0x" + w if len(w) == 64 else None, "kept": kept[i],
                                   "emitter_keys": sorted(by_addr.get(ctx[i], []))})
            if to in by_addr and (kind == "DELEGATECALL" or kind == "CALL" and sel in ext_sels):
                # a module (worker) run in a deployed contract's context, or a worker the miner calls
                # outside: the crank's stop points; its returned Result says whether it progressed
                # and finished
                prog, done = _result_flags(out) if t.get("success") else (None, None)
                workers.append({"seq": s, "end": base + ends[i], "to": to, "keys": sorted(by_addr[to]), "sel": sel,
                                "ok": bool(t.get("success")), "kept": kept[i], "kind": kind,
                                "progressed": prog, "done": done,
                                "data_sha": hashlib.sha256(bytes.fromhex(data[:len(data) // 2 * 2])).hexdigest()[:16]})
            for lg in n.get("logs", []) if not by_addr.get(ctx[i]) else []:
                raw = lg.get("raw_log") or {}
                topics = raw.get("topics") or []
                if topics and topics[0].lower() == marker_topic:
                    m = _marker(raw.get("data") or "0x")
                    if m is not None:
                        markers.append({"seq": s, "variant": m, "kept": kept[i]})
            if kind != "CALL":
                continue
            frm = (t.get("caller") or "").lower()
            if to == CHEATCODE:
                sig = cheats.get(sel)
                if sig:
                    target, data4 = _cheat_args(sig, data[8:])
                    row = {"seq": s, "cheat": sig.split("(")[0], "sig": sig, "target": target}
                    if sig in MOCK_CHEATS and MOCK_CHEATS[sig] is not None:
                        row["data4"] = data4
                    if sig.startswith("etch("):
                        # the etched code's digest: etching back the code the address was created
                        # with changes nothing
                        try:
                            off = int(_word(data[8:], 1), 16) * 2
                            n = int(data[8:][off:off + 64], 16)
                            code = bytes.fromhex(data[8:][off + 64:off + 64 + 2 * n])
                            row["code_sha"] = hashlib.sha256(code).hexdigest()[:32]
                        except ValueError:
                            pass
                    if sig in SNAPSHOT_CHEATS and len(out) >= 64:
                        row["id"] = int(out[:64], 16)
                    if sig in ROLLBACK_CHEATS and len(data) >= 72:
                        row["id"] = int(data[8:72], 16)
                    cheat_rows.append(row)
                continue
            if to not in by_addr and frm not in by_addr and sel != req:
                continue
            row = {"seq": s, "end": base + ends[i], "phase": phase, "depth": t.get("depth"), "to": to,
                   "keys": sorted(by_addr.get(to, [])), "from": frm, "from_keys": sorted(by_addr.get(frm, [])),
                   "sel": sel, "ok": bool(t.get("success")), "kept": kept[i],
                   "revert": None if t.get("success") else ("0x" + out[:8] if len(out) >= 8 else "0x")}
            if sel == req and t.get("success") and len(out) >= 64:
                row["request_id"] = int(out[:64], 16)
            if sel == ful and len(data) >= 8 + 64 * 4:
                row["request_id"] = int(_word(data[8:], 0), 16)
                w = _word(data[8:], 3)
                row["word"] = "0x" + w if len(w) == 64 else None
            calls.append(row)
    return {"calls": calls, "events": events, "cheats": cheat_rows, "created": sorted(set(created)), "code_sha": code_sha,
            "workers": workers, "markers": markers}


def chunk_variants(ev: dict, crank) -> list:
    """The crank's stop points per marked variant of a test's evidence: [{"variant": k,
    "stopped_at": "<stop>|<stop>|..", "stops": [...], "failed_calls": n, "matched": true, "calls":
    [{"stop": <worker selector or ->, "broke": bool, "ran": [worker selectors], "resumed": [worker
    selectors]}]}], one stop per crank call
    (crank: [(key, selector)], outermost calls only) that succeeded and was not rolled back inside
    the variant (a probe: a rollback, before the next marker, to a snapshot taken after the
    variant's marker and before the call). A stop is `KEY.selector:calldata-digest` of the worker
    delegatecall the call broke at (the first that failed inside it), else of the last one that
    succeeded; `-` when no worker ran. `resumed`: the outermost worker frames of the call that
    progressed while a previous call of the variant had left that worker unfinished (its frame was
    that call's stop and broke or returned done false): the worker continued its own list. Calls
    before the first marker belong to no variant. `matched`: the variant's results equalled the
    reference (the test passed: the determinism test asserts each variant against it). Empty when
    the test marks no variant (MARKER_KEY) or did not pass."""
    if not ev.get("passed"):
        return []
    marks = sorted((m for m in ev.get("markers") or [] if m.get("kept")), key=lambda m: m["seq"])
    if not marks:
        return []
    calls = ev.get("calls") or []
    cr = [c for c in calls if any(k in c["keys"] and c["sel"] == sel_ for k, sel_ in crank)]
    outer = [c for c in cr if not any(o is not c and o["seq"] < c["seq"] <= o["end"] for o in cr)]
    workers = ev.get("workers") or []
    cheats = ev.get("cheats") or []
    snaps = {x.get("id"): x["seq"] for x in cheats if x["cheat"] in ("snapshot", "snapshotState")}
    out = []
    for j, m in enumerate(marks):
        hi = marks[j + 1]["seq"] if j + 1 < len(marks) else float("inf")
        stops, failed, calls = [], 0, []
        unfinished = {}             # worker selector -> a previous call stopped inside it unfinished
        for c in outer:
            if not m["seq"] < c["seq"] < hi:
                continue
            if not c["ok"]:
                failed += 1
                continue
            if any(x["cheat"].startswith("revertTo") and c["seq"] < x["seq"] < hi
                   and m["seq"] < snaps.get(x.get("id"), -1) < c["seq"] for x in cheats):
                continue          # a probe rolled back inside the variant
            inner = [w for w in workers if c["seq"] < w["seq"] <= c["end"]]
            broke = next((w for w in inner if not w["ok"]), None)
            w = broke or (max((w for w in inner if w["ok"]), key=lambda w: w["seq"]) if inner else None)
            stops.append("-" if w is None else f"{w['keys'][0]}.{w['sel']}:{w['data_sha']}" + ("!" if broke else ""))
            # per call: the worker it stopped at and every worker it ran (function-level, from the
            # call trace), so a gate can ask whether a stop on a row's path precedes a run of the row
            outer_w = [x for x in inner if not any(o is not x and o["seq"] < x["seq"] <= o.get("end", o["seq"])
                                                   for o in inner)]
            resumed = [x["sel"] for x in outer_w if x["ok"] and x.get("progressed") is True and unfinished.get(x["sel"])]
            for x in outer_w:
                if x["ok"] and x.get("done") is True:
                    unfinished[x["sel"]] = False
            if w is not None:
                top = next((o for o in outer_w if o["seq"] <= w["seq"] <= o.get("end", o["seq"])), w)
                unfinished[top["sel"]] = bool(broke) or (top["ok"] and top.get("done") is False)
            calls.append({"stop": "-" if w is None else w["sel"], "broke": bool(broke),
                          "ran": [x["sel"] for x in inner if x["ok"]], "resumed": resumed})
        out.append({"variant": m["variant"], "stopped_at": "|".join(stops), "stops": stops, "failed_calls": failed,
                    "matched": True, "calls": calls})
    return out


def window_problem(ev: dict, key: str, sel: str, crank, mode: str = "call", revert: str | None = None,
                   window: str = "consume") -> str | None:
    """None when the evidence shows the writer `key`/`sel` executing inside a request window.

    A request is a kept call with the coordinator request selector made by a deployed contract
    (its returned id); its fulfilment the first kept call back to that contract with the
    fulfilment selector and that id; its consumption the first kept crank call (crank: [(key,
    selector)]) after the fulfilment inside which a deployed contract emits a word-application
    event carrying the fulfilled word. A writer call goes to the writer's deployed address (CREATEd
    by the test) with its selector (`0x`, empty calldata, for `receive()`), from outside the deployed
    contracts, with no live mock or etch of that address (a mock whose calldata cannot match the
    selector excepted; clearMockedCalls ends mocks; an etch ends at an etch of the address's own
    created code or at a rollback to a snapshot taken while it held that code). Windows are judged inside one state history (_branches: a rollback to a snapshot
    starts another). mode "call": the call and every frame around it succeed and it lies after a
    request and before that request's consumption in the same history (window "pre-fulfil": before
    its fulfilment). mode "refused": the
    call itself reverts with the selector `revert`, after a request and before its consumption (if
    any). The test must have passed."""
    if not ev.get("passed"):
        return "the witness test did not pass in the evidence run"
    addr = (ev.get("addresses") or {}).get(key)
    if not addr:
        return f"the evidence maps no deployed address to {key}"
    addr = addr.lower()
    if addr not in set(ev.get("created") or []):
        return f"the test never deployed {key} at {addr}"
    all_calls = ev.get("calls") or []
    cheats = ev.get("cheats") or []
    req, ful = selector(REQUEST_SIG), selector(FULFIL_SIG)
    if not any(c["sel"] == req and c["kept"] and c["from_keys"] and "request_id" in c for c in all_calls):
        return "no coordinator request runs in the test"

    def mocked(c):
        # mocks are cheatcode settings: they outlive rollbacks and end only at clearMockedCalls;
        # an etch is state: a later etch of the address's own created code ends it, and so does a
        # rollback to a snapshot taken while the address held its own code
        live, etched, at_snap = False, False, {}
        for x in cheats:
            if x["seq"] >= c["seq"]:
                break
            if x["cheat"] == "clearMockedCalls":
                live = False
            elif x["cheat"] in ("snapshot", "snapshotState"):
                at_snap[x.get("id")] = etched
            elif x["cheat"].startswith("revertTo"):
                # a rollback to an unknown snapshot keeps the address as it stands
                etched = at_snap.get(x.get("id"), etched)
            elif x.get("sig") in MOCK_CHEATS and (x.get("target") or "").lower() == addr:
                if x["cheat"] == "etch":
                    own = (ev.get("code_sha") or {}).get(addr)
                    etched = not (x.get("code_sha") and own and x["code_sha"] == own)
                    continue
                d4 = x.get("data4")
                if d4 is None or len(d4) < 10 or d4.lower() == sel.lower():
                    live = True
        return live or etched

    stats = Counter()
    for calls, events in _branches(ev):
        reqs = [c for c in calls if c["sel"] == req and c["kept"] and c["from_keys"] and "request_id" in c]
        crank_calls = [c for c in calls if c["kept"] and any(k in c["keys"] and c["sel"] == s_ for k, s_ in crank)]
        events = [e for e in events if e["kept"] and e["emitter_keys"]]
        wins = []
        for r in reqs:
            f = next((c for c in calls if c["seq"] > r["seq"] and c["sel"] == ful and c["kept"] and c["to"] == r["from"]
                      and c.get("request_id") == r["request_id"]), None)
            cons = None
            if f is not None and f.get("word"):
                cons = next((c for c in crank_calls if c["seq"] > f["seq"] and any(
                    c["seq"] <= e["seq"] <= c["end"] and e["word"] and int(e["word"], 16) == int(f["word"], 16)
                    for e in events)), None)
            wins.append((r, f, cons))
        stats["branches"] += 1
        stats["requests"] += len(reqs)
        stats["fulfilled"] += sum(1 for _r, f, _c in wins if f)
        stats["applied"] += sum(1 for _r, _f, c in wins if c)
        for c in calls:
            if addr != c["to"] or c["sel"] != sel or c["from_keys"]:
                continue
            stats["writer calls"] += 1
            if mocked(c):
                stats["mocked"] += 1
                continue
            if mode == "refused":
                if c["ok"] or (c.get("revert") or "").lower() != (revert or "").lower():
                    continue
                if any(r["seq"] < c["seq"] and (cons is None or c["seq"] < cons["seq"]) for r, _f, cons in wins):
                    return None
                continue
            if not c["kept"]:
                continue
            stats["kept"] += 1
            for r, f, cons in wins:
                end = f if window == "pre-fulfil" else cons
                if end is not None and r["seq"] < c["seq"] < end["seq"]:
                    return None
    seen_ = ", ".join(f"{stats[k]} {k}" for k in ("branches", "requests", "fulfilled", "applied", "writer calls",
                                                   "kept", "mocked"))
    if not stats["writer calls"]:
        return f"no call to {key} {sel} from outside the protocol runs in the test ({seen_})"
    if mode == "refused":
        return f"no call to {key} {sel} reverts with {revert} inside a request window ({seen_})"
    return (f"no kept, unmocked call to {key} {sel} lies after a coordinator request and before "
            + ("its fulfilment" if window == "pre-fulfil" else "a crank call that applies its word") + f" ({seen_})")


def _branches(ev: dict):
    """The test's state histories as (calls, events) lists: a rollback to a snapshot ends the
    history it discards (still a history the test ran, up to the rollback) and continues from the
    history as it stood at the snapshot; a rollback to an unknown snapshot continues from nothing.
    A window is judged inside one history, so a call whose effect a rollback discarded before the
    word was applied never counts."""
    items = sorted([(c["seq"], 0, "c", c) for c in ev.get("calls") or []]
                   + [(e["seq"], 1, "e", e) for e in ev.get("events") or []]
                   + [(x["seq"], 2, "x", x) for x in ev.get("cheats") or []
                      if x["cheat"] in ("snapshot", "snapshotState") or x["cheat"].startswith("revertTo")],
                   key=lambda t: (t[0], t[1]))
    hist, snaps, out = [], {}, []
    for _s, _o, kind, x in items:
        if kind == "x":
            if x["cheat"].startswith("revertTo"):
                out.append(hist)
                n = snaps.get(x.get("id"))
                hist = list(hist[:n]) if n is not None else []
                if x["cheat"].endswith("AndDelete"):
                    snaps.pop(x.get("id"), None)
            else:
                snaps[x.get("id")] = len(hist)
            continue
        hist.append((kind, x))
    out.append(hist)
    return [([x for k, x in h if k == "c"], [x for k, x in h if k == "e"]) for h in out]


# ---- synthetic traces (self-tests) ---------------------------------------------------------------
TEST_CONTRACT = "0x7fa9385be102ac3eac297483dd6233d62b3e1496"


def synth_address(key: str) -> str:
    return "0x" + hashlib.sha256(key.encode()).hexdigest()[:40]


def calldata(sig: str, *words: int) -> str:
    """Hex calldata: a signature's selector (or raw `0x` hex) and 32-byte words."""
    head = sig if sig.startswith("0x") else selector(sig)
    return head + "".join(f"{x:064x}" for x in words)


def synth_traces(addresses: dict, frames: list, created=None) -> list:
    """Foundry-shaped trace arenas ([[phase, {"arena": [...]}]]) for self-tests: a Setup phase that
    CREATEs `created` (default every address) and an Execution phase whose test call makes
    `frames`. A frame: {"to": key or address, "data": hex, "ok": bool, "out": hex, "kind": "CALL",
    "frm": key or None (the test contract), "logs": [(event signature, [words])], "sub": [frames]}."""
    def addr(x):
        return addresses.get(x, x) if x else TEST_CONTRACT

    def arena_of(top_kind, top_frames):
        arena = []

        def add(f, parent, depth, caller):
            i = len(arena)
            node = {"parent": parent, "children": [], "idx": i,
                    "trace": {"depth": depth, "success": f.get("ok", True), "caller": caller,
                              "address": addr(f.get("to")), "kind": f.get("kind", "CALL"), "data": f.get("data", "0x"),
                              "output": f.get("out", "0x")},
                    "logs": [{"raw_log": {"topics": ["0x" + keccak(e.encode()).hex()],
                                          "data": ws if isinstance(ws, str) else "0x" + "".join(f"{x:064x}" for x in ws)}}
                             for e, ws in f.get("logs", [])]}
            arena.append(node)
            if parent is not None:
                arena[parent]["children"].append(i)
            for sub in f.get("sub", []):
                add(sub, i, depth + 1, addr(f.get("to")) if f.get("kind", "CALL") != "DELEGATECALL" else caller)
            return i
        add({"to": TEST_CONTRACT, "data": "0x0a9254e4" if top_kind == "Setup" else "0x2b483bc0",
             "sub": top_frames}, None, 0, "0x1804c8ab1f12e6bbf3894d4083f33e07309d1f38")
        return {"arena": arena}
    made = [{"to": a, "kind": "CREATE", "data": "0x60806040"} for a in (created if created is not None
                                                                         else sorted(set(addresses.values())))]
    return [["Setup", arena_of("Setup", made)], ["Execution", arena_of("Execution", frames)]]


def synth_window(writer_frames, word=12345, rid=1, crank=("GAME", "mineRun(uint32)")) -> list:
    """Frames of one request window: the Game requests, the writer frames run, the coordinator
    fulfils and the crank applies the word."""
    return ([{"to": "GAME", "data": calldata("0x12345678"), "sub": [
                {"to": "VRF_COORDINATOR", "data": calldata(REQUEST_SIG), "out": f"0x{rid:064x}"}]}]
            + list(writer_frames)
            + [{"to": "VRF_COORDINATOR", "data": calldata("fulfillRandomWords(uint256,uint256)", rid, word), "sub": [
                {"to": "GAME", "data": calldata(FULFIL_SIG, rid, 64, 1, word)}]},
               {"to": crank[0], "data": calldata(crank[1], 0), "logs": [(APPLIED_EVENTS[0], [1, word, 0])]}])


def synthetic_evidence(root: Path, refs, writers, enums=frozenset()) -> dict:
    """{ref: evidence} where every test in refs runs every writer inside one request window
    (self-tests of the static binding: the evidence rules have their own cases)."""
    sigs = [x for x in (abi_signature(w, enums) for w in sorted(set(writers))) if x]
    keys = sorted({k for k, _ in sigs} | {"GAME", "SDGNRS", "VRF_COORDINATOR"})
    addresses = {k: synth_address(k) for k in keys}
    frames = synth_window([{"to": k, "data": "0x" if s == "receive()" else calldata(s)} for k, s in sigs])
    out = {}
    for ref in refs:
        ev = extract_evidence(synth_traces(addresses, frames), addresses)
        out[ref] = {"format": EVIDENCE_FORMAT, "test": ref, "passed": True, "sources_sha256": sources_digest(root),
                    "addresses": addresses, **ev}
    return out


def marker_frame(k: int) -> dict:
    """A self-test frame: the test's helper emitting the variant marker `k`."""
    key = MARKER_KEY.encode()
    data = f"{64:064x}{k:064x}{len(key):064x}" + key.hex() + "00" * ((32 - len(key) % 32) % 32)
    return {"to": "0x" + "cd" * 20, "data": calldata("0x55555555"), "logs": [(MARKER_SIG, "0x" + data)]}


def chunk_evidence(evs: dict, root: Path, crank_writers, enums=frozenset()) -> dict:
    """{path::test: {"variants": chunk_variants(..)}} for the evidence of this tree's sources whose
    test passed and marks variants; crank_writers are the crank entries (`KEY.name(types)`)."""
    crank = [(k, selector(sg)) for k, sg in (abi_signature(w, enums) for w in crank_writers) if k]
    out = {}
    for ref, ev in evs.items():
        if ev.get("sources_sha256") != sources_digest(root) or not ev.get("passed"):
            continue
        v = chunk_variants(ev, crank)
        if v:
            out[ref] = {"variants": v}
    return out
