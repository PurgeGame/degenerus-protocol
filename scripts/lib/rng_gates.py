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
    if "Eip170Game" not in (ROOT / "contracts/DegenerusGame.sol").read_text():
        sys.exit("Select the reviewed build first: PROFILE=eip170 node scripts/select-profile.js --no-pins, then rebuild")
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


def strip_comments_strings(text: str, keep_strings: bool = False) -> str:
    """Comments and the contents of string literals blanked (line breaks kept);
    `keep_strings` leaves the literals."""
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
            out.append(text[i:j + 1] if keep_strings else c + " " * (min(j, n) - i - 1) + (c if j < n else ""))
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
                                 strip_comments_strings(body, keep_strings=True), re.S):
                key = targets.get(m[1].strip())
                if key:
                    out.setdefault((key, m[2]), []).append(f"{rel}::{name}")
    return out


def _hints(key: str) -> list[str]:
    parts = [p for p in key.lower().split("_") if p]
    out = {p for p in parts if len(p) >= 4} | {key.lower().replace("_", "")} | {p[:3] for p in parts if len(p) >= 3}
    return sorted(out)


def _names_contract(recv: str, key: str, root: Path) -> bool:
    """The receiver names `key`'s contract: it holds a hint of the key that is not merely part of
    another deployment's name (`sdgnrs` is not DGNRS, `coinflip` is not COIN)."""
    p = root / "contracts/ContractAddresses.sol"
    text = p.read_text() if p.is_file() else ""
    own = key.lower().replace("_", "")
    names = (n.lower().replace("_", "") for n in re.findall(r"address\s+internal\s+constant\s+(\w+)", text))
    others = [n for n in names if n != own and n in recv]
    return any(h in recv and not any(h in n for n in others) for h in _hints(key))


def test_calls(root: Path, ref: str, signature: str, key: str | None = None) -> bool:
    """`path::test` exists and its body calls the entry: `<receiver>.call(abi.encodeWithSignature(
    "<signature>"`, or `<receiver>.<name>(`, with a receiver that names the contract (when `key` is
    given). A call written in a comment, or one that is only mocked, does not count."""
    if "::" not in ref:
        return False
    rel, fn = ref.split("::", 1)
    body = file_functions(root / rel).get(fn)
    if body is None:
        return False
    code = strip_comments_strings(body, keep_strings=True)
    bare = strip_comments_strings(body)
    if "handlers/" in rel and "_call(" in code:
        # a handler door: the call must go to this entry's contract
        return key is None or any(r == f"{rel}::{fn}" for r in door_calls(root).get((key, signature), []))
    for m in re.finditer(r"(\w+)\)?\s*\.(?:static)?call\s*(?:\{[^}]*\}\s*)?\(\s*abi\.encodeWithSignature\(\s*"
                         rf'"{re.escape(signature)}"', code):
        if key is None or _names_contract(m[1].lower(), key, root):
            return True
    if signature in ("receive()", "fallback()"):
        for m in re.finditer(r"address\((\w+)\)\.call\{value:[^}]*\}\(\s*\"\"\s*\)", bare):
            if key is None or _names_contract(m[1].lower(), key, root):
                return True
        return False
    name = signature.split("(")[0]
    for m in re.finditer(rf"([\w\]\[]+)\)?\s*\.{re.escape(name)}\s*[({{]", bare):
        if key is None or _names_contract(m[1].lower(), key, root):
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
#    "run_config": {"forge_version", "env", "forge_config_sha256", "patched_pins_sha256"},
#    "addresses": {key: address}, "created": [address], "code_sha": {address: hex},
#    "calls":  [{"seq", "end", "parent", "outer", "phase", "depth", "to", "keys", "from", "from_keys", "sel",
#                "ok", "kept", "revert", "gas", "data_sha", "sstores"?, "request_id"?, "word"?}],
#    "events": [{"seq", "event", "word", "kept", "emitter_keys"}],
#    "cheats": [{"seq", "phase", "cheat", "sig", "target", "delegate"?, "data4"?, "id"?, "code_sha"?,
#                "slot"?, "value"?}],
#    "workers": [{"seq", "end", "parent", "to", "keys", "sel", "ok", "kept", "kind", "progressed", "done",
#                 "data_sha"}],
#    "markers": [{"seq", "phase", "kind": "variant"|"matched"|"fixture-end", "variant", "kept", "root"}
#                | {"seq", "phase", "kind": "wrote", "account", "slot", "root", "chain", "kept"}],
#    "seeded":  [{"seq", "phase", "cheat", "target", "keys", "slot", "value", "old"}],
#    "sstores": [{"seq", "account", "kept", "slots", "np", "changes": [[slot, old, new]]}],
#    "unknown_cheats": [{"seq", "phase", "sel"}], "gas_metering": [seq], "frames_ns": [seq]}
# (cheats of store/coolSlot/load carry "slot", store and load also "value"; a call has "sstores",
# and the run's "sstores" has rows, only when Foundry recorded steps)
# seq orders every frame of the Deployment, Setup and Execution traces (pre-order); end is the
# last seq inside the frame; parent the seq of the enclosing frame; ok is the frame's own success,
# kept that the frame and every frame around it succeeded (its writes persisted); revert the
# first four bytes a failed frame returned. Only CALL frames to or from a deployed address,
# coordinator requests and the cheatcode calls that mock, etch, edit state, move the clock, or
# snapshot and roll back state are kept. sources_sha256 is sources_digest; run_config the
# Foundry build and environment overrides (run_config_problem).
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
# cheatcodes that edit an account's state outside its code (signature -> index of the target
# address argument; None: every account). StdCheats' deployCodeTo and ERC20 deal reach the trace
# as etch and store.
STATE_CHEATS = {"store(address,bytes32,bytes32)": 0, "copyStorage(address,address)": 1,
                "setArbitraryStorage(address)": 0, "setArbitraryStorage(address,bool)": 0, "cool(address)": 0,
                "coolSlot(address,bytes32)": 0, "deal(address,uint256)": 0, "setNonce(address,uint64)": 0,
                "setNonceUnsafe(address,uint64)": 0, "resetNonce(address)": 0, "loadAllocs(string)": None,
                # copies code, storage, balance and nonce of the first account onto the second
                "cloneAccount(address,address)": 1}
# pranks whose last argument makes the next call(s) a delegatecall run in the pranked account's
# context: with it set on a protocol address, the test runs foreign code on that account's storage
# (the frame and its SSTOREs are booked to the test contract): a state edit in every phase
DELEGATE_PRANKS = ("prank(address,bool)", "prank(address,address,bool)", "startPrank(address,bool)",
                   "startPrank(address,address,bool)")
# cheatcodes that replace an account's code or whole state: an edit in every phase (not seeding)
ALWAYS_EDIT_CHEATS = ("cloneAccount(address,address)",)
# block clock moves: new work can fall due across them
CLOCK_CHEATS = ("warp(uint256)", "roll(uint256)")
# reads of an account's storage: the word a test loads right before it stores tells which bytes
# the store changes
LOAD_CHEATS = ("load(address,bytes32)",)
CLEAR_CHEATS = ("clearMockedCalls()",)


def _load_allowlist() -> frozenset:
    """The reviewed harmless cheatcode signatures (rng_cheat_allowlist.txt beside this file); empty
    when the file is missing (every cheatcode then refuses)."""
    p = Path(__file__).resolve().parent / "rng_cheat_allowlist.txt"
    try:
        return frozenset(x.strip() for x in p.read_text().splitlines() if x.strip() and not x.startswith("#"))
    except OSError:
        return frozenset()


# every cheatcode call must be tracked (a table here) or reviewed harmless; any other selector
# (selectFork, createSelectFork, rollFork, transact, executeTransaction, pauseTracing, chainId,
# setBlockhash, setEvmVersion, attachDelegation, allowCheatcodes, makePersistent, ...) refuses the
# evidence (cheat_problem)
HARMLESS_CHEATS = _load_allowlist()
# gas-metering cheatcodes: harmless elsewhere, but under paused metering a gas-varying determinism
# variant varies nothing, so chunk evidence (the determinism and corroboration files) refuses them
GAS_METERING_CHEATS = ("pauseGasMetering()", "resumeGasMetering()", "resetGasMetering()")
SNAPSHOT_CHEATS = ("snapshot()", "snapshotState()")
ROLLBACK_CHEATS = ("revertTo(uint256)", "revertToState(uint256)", "revertToAndDelete(uint256)",
                   "revertToStateAndDelete(uint256)")
DELETE_CHEATS = ("deleteSnapshot(uint256)", "deleteStateSnapshot(uint256)", "deleteSnapshots()",
                 "deleteStateSnapshots()")


# the Coinflip credit the miner pays its bounty through (check-rng-inputs BOUNTY_CREDIT)
BOUNTY_CREDIT_SIG = "creditFlip_g317(uint32,uint256)"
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
# `emit log_named_uint("rng-chunk-variant", k)`, and after its own assertion that variant k's
# results equal the reference's, `emit log_named_uint("rng-chunk-matched", k)`; both count only
# when the test contract emits them in its own frame, outside every protocol frame
MARKER_KEY = "rng-chunk-variant"
MATCHED_KEY = "rng-chunk-matched"
# the deploy fixture's end: DeployProtocol emits `log_named_uint("rng-fixture-end", 0)` from the
# test contract after its fixture seeding; only fixture-phase state cheats before it are exempt
FIXTURE_KEY = "rng-fixture-end"
# the storage a variant's crank calls wrote: after a variant's last crank call (before the
# rollback that ends it), the test contract emits, once per distinct written slot,
# `log_named_bytes("rng-chunk-wrote", ..)`; _wrote_marker reads its payload
WROTE_KEY = "rng-chunk-wrote"
# the determinism witnesses' files (check-rng-inputs CHUNK_WITNESSES): the runner records their
# Execution steps (-vvvvv) so traced SSTOREs corroborate their write markers
CHUNK_WITNESS_FILES = ("test/fuzz/MineFlipDeterminism.t.sol", "test/fuzz/MineFlipDeterminismDegenesis.t.sol")
# only their tests named with this prefix run at -vvvvv: small dedicated corroboration runs (a
# reference and gas-varying variants over a small state) whose SSTOREs corroborate write markers
CORROBORATION_PREFIX = "test_corroborate"
BYTES_MARKER_SIG = "log_named_bytes(string,bytes)"
MARKER_SIG = "log_named_uint(string,uint256)"


def keccak(data: bytes) -> bytes:
    """Keccak-256 via pysha3 (CI pins safe-pysha3), pycryptodome or eth-hash, whichever is installed."""
    try:
        import sha3
        return sha3.keccak_256(data).digest()
    except ImportError:
        pass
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


# everything a witness run compiles or runs besides its environment: the sources and the
# libraries they import, the Foundry configuration (profiles, fuzz seed, via-IR, remappings), and
# the scripts that patch the deployment, predict its addresses and read the traces
DIGEST_TREES = ("contracts", "test", "lib/forge-std/src", "node_modules/@openzeppelin")
DIGEST_FILES = ("foundry.toml", "remappings.txt", "scripts/test-foundry-groups.py", "scripts/lib/batch_runner.py",
                "scripts/run-rng-witness-tests.py",
                "scripts/lib/rng_gates.py", "scripts/lib/rng_cheat_allowlist.txt", "scripts/lib/patchForFoundry.js", "scripts/lib/predictAddresses.js",
                "scripts/lib/selectProfile.js", "scripts/lib/deploymentProfiles.js", "package-lock.json")
_JS_IMPORT = re.compile(r"""(?:\bfrom\s*|\bimport\s*\(?\s*)["'](\.{1,2}/[^"']+)["']""")


def js_closure(root: Path, files) -> list:
    """The digested JS files and every local module they import, transitively (relative
    `import .. from "./x.js"`, `import "./x.js"`, `import("./x.js")`), as root-relative paths;
    package imports are pinned by package-lock.json."""
    root = Path(root).resolve()
    todo = [root / f for f in files if f.endswith(".js")]
    seen = set()
    while todo:
        p = todo.pop()
        try:
            p = p.resolve()
        except OSError:
            continue
        if p in seen or not p.is_file() or not p.is_relative_to(root):
            continue
        seen.add(p)
        for m in _JS_IMPORT.finditer(p.read_text(errors="replace")):
            q = p.parent / m.group(1)
            if q.suffix in (".js", ".mjs", ".cjs", ""):
                todo.append(q if q.suffix else q.with_suffix(".js"))
    return sorted(str(p.relative_to(root)) for p in seen)


def sources_digest(root: Path) -> str:
    """sha256 over the paths and bytes of every .sol file under DIGEST_TREES, of DIGEST_FILES (a
    missing file is hashed as absent) and of the local modules the digested JS files import
    (js_closure); cached per root."""
    key = str(Path(root).resolve())
    if key not in _DIGESTS:
        h = hashlib.sha256()
        for sub in DIGEST_TREES:
            base = Path(root) / sub
            for p in sorted(base.rglob("*.sol")) if base.is_dir() else []:
                h.update(str(p.relative_to(root)).encode() + b"\0" + p.read_bytes() + b"\0")
        for rel in DIGEST_FILES:
            p = Path(root) / rel
            h.update(rel.encode() + b"\0" + (p.read_bytes() if p.is_file() else b"<absent>") + b"\0")
        for rel in js_closure(root, DIGEST_FILES):
            if rel not in DIGEST_FILES:
                h.update(rel.encode() + b"\0" + (Path(root) / rel).read_bytes() + b"\0")
        _DIGESTS[key] = h.hexdigest()
    return _DIGESTS[key]


def facts_digest(root: Path) -> str:
    """The digest scripts/lib/rng_flow.py stamps on its facts (source_digest there): the contracts,
    the golden layouts, deployments/eip170.json, rng_flow.py itself and its Slither loader
    (check-slither.py). Facts carrying another digest describe another tree."""
    root = Path(root)
    h = hashlib.sha256()
    inputs = sorted((root / "contracts").rglob("*.sol")) + sorted((root / "scripts/layout/golden").glob("*.json"))
    inputs.append(root / "deployments" / "eip170.json")
    for p in inputs:
        h.update(str(p.relative_to(root)).encode())
        h.update(p.read_bytes())
    h.update((root / "scripts" / "lib" / "rng_flow.py").read_bytes())
    h.update((root / "scripts" / "check-slither.py").read_bytes())
    return h.hexdigest()


# the run environment a witness run records (run_config) and the gate requires: the pinned
# Foundry build, the default Foundry profile, the analysed deployment profile, no environment
# override of what foundry.toml sets (the digest covers foundry.toml), and the effective Foundry
# configuration (`forge config --json`) the gate's own clean environment gives
RUN_ENV_KEYS = ("PROFILE", "FOUNDRY_PROFILE", "FOUNDRY_ISOLATE", "FOUNDRY_FUZZ_RUNS", "FOUNDRY_FUZZ_SEED",
                "FOUNDRY_INVARIANT_RUNS", "FOUNDRY_INVARIANT_DEPTH", "FOUNDRY_INVARIANT_FAIL_ON_REVERT", "FOUNDRY_SOLC",
                "FOUNDRY_SOLC_VERSION", "FOUNDRY_VIA_IR", "FOUNDRY_OPTIMIZER", "FOUNDRY_OPTIMIZER_RUNS",
                "FOUNDRY_EVM_VERSION", "FOUNDRY_GAS_LIMIT", "FOUNDRY_BLOCK_GAS_LIMIT", "FOUNDRY_CONFIG",
                "FOUNDRY_ROOT", "NATIVE_PAID_MULTIPLIER", "DAPP_ROOT", "DAPP_CONFIG")
# the build the reviewed facts, manifest and baseline describe; not the repository's default build, so
# a witness run must name it (run-rng-witness-tests.py sets PROFILE when it is unset)
ANALYSIS_PROFILE = "eip170"
# every variable of these families is recorded (RPC values redacted) and any but the two defaults
# rejected: Foundry reads FOUNDRY_* / DAPP_* for every config key (block timestamp, sender, ..)
RUN_ENV_PREFIXES = ("FOUNDRY_", "DAPP_", "ETH_RPC", "MAINNET_RPC")
_FORGE_CONFIG: dict = {}


def forge_config_sha(root: Path, env=None):
    """sha256 of `forge config --json` (keys sorted) run in root, in env (default: a clean one with
    only PATH and HOME), or None when forge cannot run. Cached per root for the clean env."""
    import os
    clean = env is None
    key = str(Path(root).resolve())
    if clean and key in _FORGE_CONFIG:
        return _FORGE_CONFIG[key]
    env = {k: os.environ[k] for k in ("PATH", "HOME") if k in os.environ} if clean else env
    try:
        import subprocess
        r = subprocess.run(["forge", "config", "--json"], cwd=root, env=env, capture_output=True, text=True, timeout=120)
        out = hashlib.sha256(json.dumps(json.loads(r.stdout), sort_keys=True).encode()).hexdigest() \
            if r.returncode == 0 else None
    except Exception:
        out = None
    if clean:
        _FORGE_CONFIG[key] = out
    return out


def toolchain_pin(root: Path):
    """The Foundry nightly commit CI pins (AUDIT_FOUNDRY_VERSION: nightly-<sha> in
    .github/workflows/ci.yml), or None."""
    p = Path(root) / ".github" / "workflows" / "ci.yml"
    m = re.search(r"AUDIT_FOUNDRY_VERSION:\s*nightly-([0-9a-f]{7,40})", p.read_text()) if p.is_file() else None
    return m.group(1) if m else None


def run_config(env=None, forge_version=None, config_sha=None, patched_pins=None) -> dict:
    """What a witness run records about its environment: the forge build, every variable of
    RUN_ENV_KEYS and RUN_ENV_PREFIXES (RPC values redacted), the hash of the effective Foundry
    configuration it ran with, and the hash of the patched ContractAddresses.sol it compiled."""
    import os
    env = os.environ if env is None else env
    rec = {k: ("<redacted>" if "RPC" in k else v) for k, v in env.items()
           if v not in (None, "") and (k in RUN_ENV_KEYS or k.startswith(RUN_ENV_PREFIXES))}
    return {"forge_version": forge_version, "env": rec, "forge_config_sha256": config_sha,
            "patched_pins_sha256": patched_pins}


def run_config_problem(ev: dict, root: Path):
    """None when the evidence's run environment is the one the gate credits: the Foundry build
    CI pins (toolchain_pin), no environment override of the profile, fuzz seed, compiler or
    gas settings, and the analysed deployment profile (ANALYSIS_PROFILE) by name."""
    rc = ev.get("run_config")
    if not isinstance(rc, dict):
        return "the evidence records no run environment (run_config)"
    pin = toolchain_pin(root)
    if not pin:
        return "no Foundry pin (AUDIT_FOUNDRY_VERSION: nightly-<sha> in .github/workflows/ci.yml) to check the run against"
    fv = rc.get("forge_version") or ""
    m = re.search(r"Commit SHA:\s*([0-9a-f]+)", fv)
    if not m or not (m.group(1).startswith(pin) or pin.startswith(m.group(1))):
        return f"the evidence run used another Foundry build ({fv.splitlines()[:2]}; CI pins nightly-{pin})"
    env = rc.get("env")
    if not isinstance(env, dict):
        return "the evidence records no run environment (run_config.env)"
    if env.get("PROFILE") != ANALYSIS_PROFILE:
        return f"the evidence run did not select the analysed build (PROFILE={ANALYSIS_PROFILE})"
    ok_ = {("PROFILE", ANALYSIS_PROFILE), ("FOUNDRY_PROFILE", "default")}
    bad = sorted(k for k in env if (k, env[k]) not in ok_)
    if bad:
        return f"the evidence run overrode {bad} in its environment (profile, fuzz seed, compiler, block or gas settings)"
    want = forge_config_sha(root)
    if not want:
        return "forge cannot report this tree's configuration (forge config --json) to check the run against"
    if rc.get("forge_config_sha256") != want:
        return "the evidence run's effective Foundry configuration (forge config --json) is not this tree's"
    pins = rc.get("patched_pins_sha256")
    if not (isinstance(pins, str) and re.fullmatch(r"[0-9a-f]{64}", pins)):
        return f"the evidence records no single patched ContractAddresses.sol of the run ({pins!r})"
    return None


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
    """("variant", "matched" or "fixture-end", k) of a `log_named_uint(MARKER_KEY, MATCHED_KEY or
    FIXTURE_KEY, k)` log's data, else None."""
    d = data[2:]
    try:
        off, val = int(_word(d, 0), 16) * 2, int(_word(d, 1), 16)
        n = int(d[off:off + 64], 16)
        key = bytes.fromhex(d[off + 64:off + 64 + 2 * n]).decode()
    except (ValueError, UnicodeDecodeError):
        return None
    return {MARKER_KEY: ("variant", val), MATCHED_KEY: ("matched", val), FIXTURE_KEY: ("fixture-end", val)}.get(key)


def _wrote_marker(data: str):
    """(account, written slot hex, root slot hex, [(key hex, offset)]) of a
    `log_named_bytes(WROTE_KEY, abi.encode(address account, uint256 slot, uint256 rootSlot,
    bytes32[] keys, uint256[] offsets))` log's data, else None. The chain runs from the root out:
    s = rootSlot; s = uint(keccak256(abi.encode(keys[i], s))) + offsets[i]; the last s is slot."""
    d = data[2:]
    try:
        ks, vs = int(_word(d, 0), 16) * 2, int(_word(d, 1), 16) * 2
        n = int(d[ks:ks + 64], 16)
        # the key first, and every length bounded by the payload's own size
        if n != len(WROTE_KEY) or bytes.fromhex(d[ks + 64:ks + 64 + 2 * n]).decode() != WROTE_KEY:
            return None
        bl = int(d[vs:vs + 64], 16)
        if bl > len(d) // 2:
            return None
        b_ = d[vs + 64:vs + 64 + 2 * bl]
        acct, slot, root = "0x" + _word(b_, 0)[24:], int(_word(b_, 1), 16), int(_word(b_, 2), 16)
        ko, oo = int(_word(b_, 3), 16) * 2, int(_word(b_, 4), 16) * 2
        if ko + 64 > len(b_) or oo + 64 > len(b_):
            return None
        nk, no = int(b_[ko:ko + 64], 16), int(b_[oo:oo + 64], 16)
        if 64 * nk > len(b_) or 64 * no > len(b_):
            return None
        keys = [b_[ko + 64 * (j + 1):ko + 64 * (j + 2)] for j in range(nk)]
        offs = [int(b_[oo + 64 * (j + 1):oo + 64 * (j + 2)], 16) for j in range(no)]
    except (ValueError, UnicodeDecodeError):
        return None
    if nk != no or any(len(k) != 64 for k in keys):
        return None
    return acct.lower(), hex(slot), hex(root), list(zip(keys, offs))


def chain_ok(root_dir, keys, root_hex, chain) -> bool:
    """A write marker's mapping chain is credible: with no chain, nothing to check (the raw slot is
    attributed later); otherwise the root is a mapping's declared slot in the golden layout of the
    account's contract (keys: its deployment keys), the chain has that mapping's nesting depth,
    every offset but the last is 0 and the last stays within the value's word span (a struct:
    below MAX_STRUCT_WORDS; a fixed array: its own last word; an elementary value: 0; _value_words);
    for a mapping to a dynamic array (mapping(K => T[])) the chain adds one array data step
    (ARRAY_STEP) after the mapping steps."""
    if not chain:
        return True
    try:
        r_ = int(root_hex, 16)
    except (TypeError, ValueError):
        return False
    for k in keys or []:
        rows = golden_rows(root_dir, k) if root_dir is not None else None
        for r in rows or []:
            tl = str(r.get("typeLabel", ""))
            # a fixed array of mappings (mapping(..)[N], in place): element i's mapping sits at slot + i
            arr = re.fullmatch(r"(mapping\(.*\))\[(\d+)\]", tl) if r.get("encoding") == "inplace" else None
            if arr and 0 <= r_ - int(r.get("slot", -1)) < int(arr.group(2)):
                tl = arr.group(1)
            elif r.get("encoding") != "mapping" or int(r.get("slot", -1)) != r_:
                continue
            levels = _chain_levels(tl)
            if levels is not None and levels[-1] == "arr" and len(chain) == len(levels) - 1:
                levels = levels[:-2] + ["head"]      # the last mapping step reaches the array's length slot
            if levels is None or len(levels) != len(chain):
                continue
            offs = [int(o) for _k, o in chain]
            if any(o != 0 for o in offs[:-1]):
                continue
            if levels[-1] == "arr":
                # a mapping to a dynamic array: the last step is the array's data step (flagged,
                # zero key, an element slot below ARRAY_SPAN; the length is not in the evidence)
                if not offs[-1] & ARRAY_STEP or (offs[-1] & (ARRAY_STEP - 1)) >= ARRAY_SPAN \
                        or str(chain[-1][0]).strip("0") != "":
                    continue
            elif levels[-1] == "head":
                if offs[-1] != 0:
                    continue
            elif offs[-1] & ARRAY_STEP or not 0 <= offs[-1] <= _value_words(tl):
                continue
            return True
    return False


# a chain step whose offset has this bit set is a dynamic array's data step: s = keccak(s) + i, with
# i the offset's low bits (the element's slot index) and the step's key zero (rng-chunk-wrote; real
# member offsets are tiny)
ARRAY_STEP = 1 << 255


def chain_slot(root: int, chain) -> int:
    """The slot a mapping chain reaches from root (see _wrote_marker): a mapping step
    s = keccak(key . s) + offset; an array data step (offset with ARRAY_STEP) s = keccak(s) + i."""
    s_ = root
    for k_hex, off in chain:
        if off & ARRAY_STEP:
            s_ = (int.from_bytes(keccak(s_.to_bytes(32, "big")), "big") + (off & (ARRAY_STEP - 1))) % (1 << 256)
        else:
            s_ = (int.from_bytes(keccak(bytes.fromhex(k_hex) + s_.to_bytes(32, "big")), "big") + off) % (1 << 256)
    return s_


def _chain_levels(type_label: str):
    """The step kinds a mapping type's chain takes: one "map" per mapping level, then one "arr" when
    the innermost value is a dynamic array (uint256[]); None for nested dynamic arrays."""
    t, levels = type_label.strip(), []
    while t.startswith("mapping(") and t.endswith(")"):
        levels.append("map")
        inner = t[len("mapping("):-1]
        if "=>" not in inner:
            return None
        t = inner.split("=>", 1)[1].strip()
    if t.endswith("[]"):
        if t[:-2].endswith("]"):
            return None
        levels.append("arr")
    return levels


def wrote_frame(account: str, slot: int, chain=(), root=None) -> dict:
    """A self-test frame: the test contract emitting an `rng-chunk-wrote` marker for a written slot
    with its mapping chain from root (root defaults to slot, no chain)."""
    root = slot if root is None else root
    kb = WROTE_KEY.encode()
    sk = f"{len(kb):064x}" + kb.hex() + "00" * ((32 - len(kb) % 32) % 32)
    keys = "".join(k for k, _o in chain)
    offs = "".join(f"{o:064x}" for _k, o in chain)
    head = f"{int(account, 16):064x}{slot:064x}{root:064x}{5 * 32:064x}{(5 + 1 + len(chain)) * 32:064x}"
    body = head + f"{len(chain):064x}" + keys + f"{len(chain):064x}" + offs
    data = f"{64:064x}" + f"{64 + len(sk) // 2:064x}" + sk + f"{len(body) // 2:064x}" + body
    return {"to": TEST_CONTRACT, "data": calldata("0x55555555"), "logs": [(BYTES_MARKER_SIG, "0x" + data)]}

def _cheat_args(sig: str, data: str):
    """(target address, first four bytes of the mocked calldata or None) of a cheatcode call."""
    ti = STATE_CHEATS.get(sig, 0)
    target = "0x" + _word(data, ti)[24:] if ti is not None and len(_word(data, ti)) == 64 else None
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
    """The trace-read evidence fields (the format above, "created" through "frames_ns") of a test's
    Foundry trace arenas ([[kind, {"arena": [...]}], ...], in phase order) with addresses
    {key: address}."""
    by_addr = defaultdict(list)
    for k, a in addresses.items():
        by_addr[a.lower()].append(k)
    req, ful = selector(REQUEST_SIG), selector(FULFIL_SIG)
    applied = {"0x" + keccak(s.encode()).hex(): s.split("(")[0] for s in APPLIED_EVENTS}
    marker_topic = "0x" + keccak(MARKER_SIG.encode()).hex()
    bytes_topic = "0x" + keccak(BYTES_MARKER_SIG.encode()).hex()
    cheats = {selector(s): s for s in list(MOCK_CHEATS) + list(STATE_CHEATS) + list(CLOCK_CHEATS) + list(CLEAR_CHEATS)
              + list(SNAPSHOT_CHEATS) + list(ROLLBACK_CHEATS) + list(DELETE_CHEATS) + list(LOAD_CHEATS)}
    calls, events, cheat_rows, created, workers, markers, sstores = [], [], [], [], [], [], []
    unknown, frames_ns, gas_metering = [], [], []
    meter_sels = {selector(x) for x in GAS_METERING_CHEATS}
    harmless = {selector(x) for x in HARMLESS_CHEATS}
    dprank = {selector(x): x for x in DELEGATE_PRANKS}
    ext_sels = {selector(x) for x in EXTERNAL_WORKER_SIGS}
    code_sha = {}
    seq = 0
    for phase, body in traces or []:
        arena = (body or {}).get("arena") or []
        base = seq
        ctx, kept, ends, prot, np_ = {}, {}, {}, {}, {}
        # the phase's root frame is the test contract (its setUp, its test function)
        test_addr = (arena[0]["trace"].get("address") or "").lower() if arena else ""
        for n in arena:
            t = n["trace"]
            p = n.get("parent")
            kind = t.get("kind", "")
            addr = (t.get("address") or "").lower()
            ctx[n["idx"]] = ctx.get(p, addr) if kind in ("DELEGATECALL", "CALLCODE") and p is not None else addr
            kept[n["idx"]] = bool(t.get("success")) and (p is None or kept.get(p, False))
            # the frame runs inside a protocol frame (its own context or an enclosing one)
            prot[n["idx"]] = ctx[n["idx"]] in by_addr or (p is not None and prot.get(p, False))
            # the nearest frame, itself or an enclosing one, that runs outside every protocol account
            np_[n["idx"]] = n["idx"] if ctx[n["idx"]] not in by_addr else np_.get(p)
        # the last pre-order index inside each frame
        for n in reversed(arena):
            i = n["idx"]
            ends[i] = max([i] + [ends[c] for c in n.get("children", [])])
        for n in arena:
            i, t = n["idx"], n["trace"]
            s = base + i
            p_node = n.get("parent")
            par = None if p_node is None else base + p_node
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
                # and finished; parent is the frame that dispatched it
                prog, done = _result_flags(out) if t.get("success") else (None, None)
                workers.append({"seq": s, "end": base + ends[i], "parent": par, "to": to, "keys": sorted(by_addr[to]),
                                "sel": sel, "ok": bool(t.get("success")), "kept": kept[i], "kind": kind,
                                "progressed": prog, "done": done,
                                "data_sha": hashlib.sha256(bytes.fromhex(data[:len(data) // 2 * 2])).hexdigest()[:16]})
            # markers: only the test contract's own frames, never inside a protocol frame (a hook
            # the protocol calls, even back into the test contract, cannot mark)
            if t.get("steps"):
                # the frame's own SSTOREs in its storage context (a delegatecall writes its caller's
                # account); Foundry records steps only at -vvvvv, and never in setUp traces
                sc = [st["storage_change"] for st in t["steps"] if isinstance(st, dict)
                      and isinstance(st.get("storage_change"), dict) and st["storage_change"].get("reason") == "SSTORE"]
                ss = sorted({int(str(c_["key"]), 16) for c_ in sc})
                if ss:
                    # np: the nearest frame (this one or an enclosing one) outside every protocol
                    # account; changes: each SSTORE's slot, the word it replaced and the word it wrote
                    sstores.append({"seq": s, "account": ctx[i], "kept": kept[i], "slots": [hex(x) for x in ss],
                                    "np": None if np_.get(i) is None else base + np_[i],
                                    "changes": [[hex(int(str(c_["key"]), 16)),
                                                 None if c_.get("had_value") is None else hex(int(str(c_["had_value"]), 16)),
                                                 None if c_.get("value") is None else hex(int(str(c_["value"]), 16))]
                                                for c_ in sc]})
            if ctx[i] == test_addr and not prot[i]:
                # a log's place among the frame's own calls (Foundry's `ordering`): after the last
                # child call before it, so a marker the frame emits itself orders with its calls
                lpos, last = {}, None
                for o_ in n.get("ordering") or []:
                    if isinstance(o_, dict) and "Call" in o_:
                        ch_ = n.get("children", [])
                        last = ch_[o_["Call"]] if o_["Call"] < len(ch_) else last
                    elif isinstance(o_, dict) and "Log" in o_:
                        # logs after the same child call keep their own order (a matched marker
                        # and the write markers before it share that call)
                        lpos[o_["Log"]] = (base + ends[last] if last is not None else s) + 0.5 + o_["Log"] * 1e-7
                for li, lg in enumerate(n.get("logs", [])):
                    s_log = lpos.get(li, s)
                    raw = lg.get("raw_log") or {}
                    topics = raw.get("topics") or []
                    if topics and topics[0].lower() == marker_topic:
                        m = _marker(raw.get("data") or "0x")
                        if m is not None:
                            markers.append({"seq": s_log, "phase": phase, "kind": m[0], "variant": m[1],
                                            "kept": kept[i], "root": n.get("parent") is None})
                    elif topics and topics[0].lower() == bytes_topic:
                        m = _wrote_marker(raw.get("data") or "0x")
                        if m is not None:
                            markers.append({"seq": s_log, "phase": phase, "kind": "wrote", "account": m[0], "slot": m[1],
                                            "root": m[2], "chain": [list(x) for x in m[3]], "kept": kept[i]})
            if phase in FIXTURE_PHASES and kind != "STATICCALL" and to != CHEATCODE and p_node is not None:
                frames_ns.append(s)       # a frame that may write state between a load and a store
            frm = (t.get("caller") or "").lower()
            if to == CHEATCODE:
                # any frame kind: a view cheatcode (vm.load) is traced as a STATICCALL
                sig = cheats.get(sel)
                if sig is None and sel in dprank:
                    w_ = _word(data[8:], dprank[sel].count(",")) if len(data) >= 8 else ""
                    cheat_rows.append({"seq": s, "phase": phase, "cheat": dprank[sel].split("(")[0], "sig": dprank[sel],
                                       "target": "0x" + _word(data[8:], 0)[24:] if len(_word(data[8:], 0)) == 64 else None,
                                       "delegate": w_.lstrip("0") != "" if len(w_) == 64 else True})
                    continue
                if sig is None and sel not in harmless:
                    unknown.append({"seq": s, "phase": phase, "sel": sel})
                if sel in meter_sels:
                    gas_metering.append(s)
                if sig:
                    target, data4 = _cheat_args(sig, data[8:])
                    row = {"seq": s, "phase": phase, "cheat": sig.split("(")[0], "sig": sig, "target": target}
                    if sig in MOCK_CHEATS and MOCK_CHEATS[sig] is not None:
                        row["data4"] = data4
                    if sig.startswith("etch("):
                        # the etched code's digest: etching back the code the address was created
                        # with changes nothing
                        try:
                            off = int(_word(data[8:], 1), 16) * 2
                            n_ = int(data[8:][off:off + 64], 16)
                            code = bytes.fromhex(data[8:][off + 64:off + 64 + 2 * n_])
                            row["code_sha"] = hashlib.sha256(code).hexdigest()[:32]
                        except ValueError:
                            pass
                    if sig in SNAPSHOT_CHEATS and len(out) >= 64:
                        row["id"] = int(out[:64], 16)
                    if (sig in ROLLBACK_CHEATS or sig in DELETE_CHEATS) and len(data) >= 72:
                        row["id"] = int(data[8:72], 16)
                    if sig in ("store(address,bytes32,bytes32)", "coolSlot(address,bytes32)", *LOAD_CHEATS) \
                            and len(_word(data[8:], 1)) == 64:
                        row["slot"] = "0x" + _word(data[8:], 1)
                    if sig == "store(address,bytes32,bytes32)" and len(_word(data[8:], 2)) == 64:
                        row["value"] = "0x" + _word(data[8:], 2)
                    if sig in LOAD_CHEATS and len(out) >= 64:
                        row["value"] = "0x" + out[:64]
                    cheat_rows.append(row)
                continue
            if kind != "CALL":
                continue
            if to not in by_addr and frm not in by_addr and sel != req:
                continue
            # outer: no protocol frame encloses the call (a player's, the test's or a helper's own
            # call, whatever caller a prank gives it)
            row = {"seq": s, "end": base + ends[i], "parent": par, "outer": p_node is None or not prot[p_node],
                   "phase": phase, "depth": t.get("depth"), "to": to,
                   "keys": sorted(by_addr.get(to, [])), "from": frm, "from_keys": sorted(by_addr.get(frm, [])),
                   "sel": sel, "ok": bool(t.get("success")), "kept": kept[i],
                   "revert": None if t.get("success") else ("0x" + out[:8] if len(out) >= 8 else "0x"),
                   # what a caller chooses for the call: its gas limit and calldata
                   "gas": t.get("gas_limit"),
                   "data_sha": hashlib.sha256(bytes.fromhex(data[:len(data) // 2 * 2])).hexdigest()[:16]}
            if t.get("steps"):
                row["sstores"] = [f"0x{x:064x}" for x in ss]
            if sel == req and t.get("success") and len(out) >= 64:
                row["request_id"] = int(out[:64], 16)
            if sel == ful and len(data) >= 8 + 64 * 4:
                row["request_id"] = int(_word(data[8:], 0), 16)
                w = _word(data[8:], 3)
                row["word"] = "0x" + w if len(w) == 64 else None
            calls.append(row)
    ev = {"calls": calls, "events": events, "cheats": cheat_rows, "created": sorted(set(created)), "code_sha": code_sha,
          "workers": workers, "markers": markers}
    ev["sstores"] = sstores
    ev["unknown_cheats"] = unknown
    ev["gas_metering"] = gas_metering
    ev["frames_ns"] = frames_ns
    ev["seeded"] = seeded_rows(ev, {a: sorted(ks) for a, ks in by_addr.items()})
    return ev


HIST_CHEATS = {s.split("(")[0] for s in SNAPSHOT_CHEATS + ROLLBACK_CHEATS + DELETE_CHEATS}


def _replay(items, cheats, until=None):
    """Replay rows that live in the state history (items, each with "seq") through the test's
    snapshots and rollbacks: a snapshot keeps the history as it stands (its content, so a rollback
    to a snapshot taken in another branch restores that branch); a rollback ends the current
    history and continues from the snapshot's (from nothing when the snapshot is unknown or
    deleted). Returns (ended histories, the current history), each a list in seq order; with
    `until`, only rows and cheats before that seq count."""
    order = sorted([(x["seq"], 0, x) for x in cheats if x.get("cheat") in HIST_CHEATS]
                   + [(x["seq"], 1, x) for x in items], key=lambda t: (t[0], t[1]))
    hist, snaps, ended = None, {}, []

    def mat(h):
        out = []
        while h is not None:
            out.append(h[0])
            h = h[1]
        return out[::-1]
    for s, k, x in order:
        if until is not None and s >= until:
            break
        if k == 1:
            hist = (x, hist)
            continue
        c = x["cheat"]
        if c in ("snapshot", "snapshotState"):
            snaps[x.get("id")] = hist
        elif c.startswith("revertTo"):
            ended.append(hist)
            hist = snaps.get(x.get("id"))
            if c.endswith("AndDelete"):
                snaps.pop(x.get("id"), None)
        elif c in ("deleteSnapshot", "deleteStateSnapshot"):
            snaps.pop(x.get("id"), None)
        elif c in ("deleteSnapshots", "deleteStateSnapshots"):
            snaps.clear()
    return [mat(h) for h in ended], mat(hist)


def _protocol(ev: dict) -> set:
    return {str(a).lower() for a in (ev.get("addresses") or {}).values()}


# trace phases of the deploy fixture and the test's own setUp
FIXTURE_PHASES = ("Deployment", "Setup")


def fixture_end(ev: dict):
    """The seq of the first kept `rng-fixture-end` marker the test contract emitted in a fixture
    phase (Deployment, Setup), or None. It marks where the shared deploy fixture (DeployProtocol
    and its kin) ends: that fixture's own seeding of RNG machinery (its seeded day's request day
    and header) is the reviewed starting state."""
    return min((m["seq"] for m in ev.get("markers") or [] if m.get("kind") == "fixture-end" and m.get("kept")
                and m.get("phase") in FIXTURE_PHASES), default=None)


def _seeder_etches(ev: dict) -> dict:
    """{seq of a foreign etch: seq of the etch restoring the address's own created code} for the
    "etch a seeder, seed, etch back" pattern: the foreign etch, every call to that address while
    it holds the seeder, and the restoring etch all run in the fixture phases (so the test body
    never runs the seeder)."""
    code_sha = ev.get("code_sha") or {}
    etches = sorted((x for x in ev.get("cheats") or [] if str(x.get("sig", "")).startswith("etch(")),
                    key=lambda x: x["seq"])
    out = {}
    for i, x in enumerate(etches):
        tgt = (x.get("target") or "").lower()
        own = code_sha.get(tgt)
        if x.get("phase") not in FIXTURE_PHASES or (own and x.get("code_sha") == own):
            continue
        y = next((e for e in etches[i + 1:] if (e.get("target") or "").lower() == tgt), None)
        if y is None or y.get("phase") not in FIXTURE_PHASES or not own or y.get("code_sha") != own:
            continue
        if all(c.get("phase") in FIXTURE_PHASES for c in ev.get("calls") or []
               if c["to"] == tgt and x["seq"] < c["seq"] < y["seq"]):
            out[x["seq"]] = y["seq"]
    return out


def seeded_rows(ev: dict, by_addr: dict) -> list:
    """The setUp seeding of protocol accounts (by_addr: {address: [keys]}), one row per state cheat
    a fixture phase makes on a protocol address (or on every account), and per slot a seeder etch
    wrote (the seeder calls' SSTOREs when Foundry recorded them; else one row with slot None:
    unattributed): {"seq", "phase", "cheat", "target", "keys", "slot", "value", "old"}. `old` is
    the word a `vm.load` of the same slot returned right before the store (no call and no other
    store between), when there is one."""
    cheats = sorted(ev.get("cheats") or [], key=lambda x: x["seq"])
    calls = ev.get("calls") or []
    out = []
    for i, x in enumerate(cheats):
        sig = x.get("sig") or ""
        tgt = (x.get("target") or "").lower()
        if sig in DELEGATE_PRANKS and x.get("delegate") is not False and tgt in by_addr \
                and x.get("phase") in FIXTURE_PHASES:
            # foreign code run on the account's storage: what it wrote is unknown
            out.append({"seq": x["seq"], "phase": x.get("phase"), "cheat": x["cheat"], "target": x.get("target"),
                        "keys": by_addr.get(tgt, []), "slot": None, "value": None, "old": None})
            continue
        if sig not in STATE_CHEATS or x.get("phase") not in FIXTURE_PHASES:
            continue
        if STATE_CHEATS[sig] is not None and tgt not in by_addr:
            continue
        row = {"seq": x["seq"], "phase": x.get("phase"), "cheat": x["cheat"], "target": x.get("target"),
               "keys": by_addr.get(tgt, []), "slot": x.get("slot"), "value": x.get("value"), "old": None}
        if sig.startswith("store(") and x.get("slot"):
            ns = ev.get("frames_ns")
            for j in range(i - 1, -1, -1):
                y = cheats[j]
                if (y.get("target") or "").lower() != tgt or y.get("slot") != x["slot"]:
                    continue
                # paired only when nothing between the load and the store can change state: no
                # call, no other cheat but loads (a rollback, a state cheat, a prank), and no
                # non-static frame (evidence without frames_ns pairs nothing)
                if y.get("sig") in LOAD_CHEATS and isinstance(ns, list) \
                        and not any(y["seq"] < c["seq"] < x["seq"] for c in calls) \
                        and not any(z.get("sig") not in LOAD_CHEATS for z in cheats[j + 1:i]) \
                        and not any(y["seq"] < f_ < x["seq"] for f_ in ns):
                    row["old"] = y.get("value")
                break
        out.append(row)
    for xs, ys in _seeder_etches(ev).items():
        x = next(c for c in cheats if c["seq"] == xs)
        tgt = (x.get("target") or "").lower()
        inside = [c for c in calls if c["to"] == tgt and xs < c["seq"] < ys]
        slots = sorted({s_ for c in inside for s_ in (c.get("sstores") or [])})
        known = inside and all(isinstance(c.get("sstores"), list) for c in inside)
        for s_ in (slots if known else [None]):
            out.append({"seq": xs, "phase": x.get("phase"), "cheat": "etch-seeder", "target": x.get("target"),
                        "keys": by_addr.get(tgt, []), "slot": s_, "value": None, "old": None})
    return sorted(out, key=lambda r: r["seq"])


def _state_edit(x: dict, prot: set, code_sha: dict, seeders=frozenset()) -> bool:
    """A cheat row that edits a protocol account so the rest of the test no longer runs the
    protocol as deployed: code substitution in any phase (an etch of a protocol address with code
    other than its own created code, unless it is a seeder etch restored within the fixture
    phases: `seeders`), or a state cheat the test body (not a fixture phase) makes on a protocol
    address or on every account. setUp state cheats are seeding (seeded_rows), judged by
    rng_seeding_problem; mocks are judged by _mocks."""
    sig = x.get("sig") or ""
    tgt = (x.get("target") or "").lower()
    if sig in ALWAYS_EDIT_CHEATS and tgt in prot:
        return True                    # the account's code and whole state replaced, in any phase
    if sig in DELEGATE_PRANKS:
        return x.get("delegate") is not False and tgt in prot
    if sig in STATE_CHEATS:
        return (STATE_CHEATS[sig] is None or tgt in prot) and x.get("phase") not in FIXTURE_PHASES
    if sig.startswith("etch(") and tgt in prot:
        own = code_sha.get(tgt)
        return not (x.get("code_sha") and own and x["code_sha"] == own) and x["seq"] not in seeders
    return False


def _pranked_calls(ev: dict) -> list:
    """Pseudo edit rows for the test body acting as a protocol contract: an outer kept call (no
    protocol frame above it) whose caller is a deployed protocol address (a prank) runs protocol code
    with a caller the protocol never had there, e.g. vm.prank(GAME) then COINFLIP.creditFlip_g317;
    the VRF coordinator's own fulfilment callback is the one such call the protocol expects. Fixture
    phases are seeding, judged by rng_seeding_problem."""
    ful, req = selector(FULFIL_SIG), selector(REQUEST_SIG)
    calls = ev.get("calls") or []
    asked = {c.get("request_id") for c in calls if c.get("sel") == req and c.get("kept") and "request_id" in c}
    seen_ids, out = set(), []
    for c in sorted(calls, key=lambda x: x["seq"]):
        if not (c.get("outer") and c.get("kept") and c.get("from_keys") and c.get("phase") not in FIXTURE_PHASES):
            continue
        # the coordinator's callback into the Game, answering a request the Game made, once per id
        rid = c.get("request_id")
        if c.get("sel") == ful and "VRF_COORDINATOR" in c["from_keys"] and "GAME" in (c.get("keys") or []) \
                and rid in asked and rid not in seen_ids:
            seen_ids.add(rid)
            continue
        out.append({"seq": c["seq"], "cheat": "prank-call", "sig": "prank-call", "target": c.get("to")})
    return out


# the shared fixture's own pranked calls into RNG machinery accounts during setUp (DeployProtocol):
# (caller key, target key, selector). _quietCrapsTable runs the Craps maintenance the crank runs, as the
# Game; _giveWalletId registers a wallet through the Affiliate's hook. Any other setUp call made as a
# protocol address into a machinery account refuses (rng_seeding_problem)
FIXTURE_PRANK_CALLS = frozenset({
    ("GAME", "CRAPS", "runCrapsMaintenance_g10712(uint256)"),
    ("AFFILIATE", "GAME", "registerWallet_g9539(address,bool)"),
})


def _fixture_prank_problem(ev: dict):
    """The first fixture-phase outer kept call made as a protocol address into an RNG machinery
    account other than FIXTURE_PRANK_CALLS (e.g. prank(GAME) then COINFLIP.creditFlip_g317, or
    prank(VRF_COORDINATOR) then GAME.rawFulfillRandomWords with a chosen word), or None."""
    ok_ = {(f_, t_, selector(sig_)) for f_, t_, sig_ in FIXTURE_PRANK_CALLS}
    for c in ev.get("calls") or []:
        if not (c.get("outer") and c.get("kept") and c.get("from_keys") and c.get("phase") in FIXTURE_PHASES):
            continue
        hits = [k for k in c.get("keys") or [] if k in RNG_MACHINERY]
        if hits and not any((f_, t_, c.get("sel")) in ok_ for f_ in c["from_keys"] for t_ in hits):
            return (f"setUp calls {hits[0]} ({c.get('sel')}) as the protocol address {c['from_keys'][0]}: "
                    "protocol code ran on the RNG machinery with a caller it never has there")
    return None


def _mocks(cheats, prot: set, hi):
    """The first mock of a protocol address set before seq hi, in any phase (code substitution:
    a cleared mock still ran in its place), or None."""
    return next((x for x in cheats if x["seq"] < hi and x.get("sig") in MOCK_CHEATS and x.get("cheat") != "etch"
                 and (x.get("target") or "").lower() in prot), None)


# the RNG machinery a setUp may never seed (rng_seeding_problem): per deployment key, the storage
# layout (scripts/layout/golden/<contract>.json) and the variables named. Fixed arrays cover
# their slots; a dynamic array (or a fixed array of them) also its data slots keccak(slot) + i.
RNG_MACHINERY = {
    "GAME": ("DegenerusGame", ("rngRequestTime", "rngLockedFlag", "rngFlagsAndNudges", "rngWordCurrent",
                               "rngRequestDay", "lastDailyRequestWallDay", "lastVrfProcessedTimestamp", "vrfRequestId",
                               "vrfReissuedAt", "lootboxRngPacked", "rngDayTags", "degenesisWord", "rngWordByDay",
                               # stored word-derived results
                               "dailyFoilDraw", "playerClaimWord",
                               # traits and entries the word's draws pick from
                               "traitBucketLive", "traitBucketStale", "lvlTraitEntry", "deadTraitCount",
                               "decBattleEntries", "decBattleHeap", "protocolBoonEntries")),
    "CRAPS": ("CrapsBattle", ("_rngSlotCursor", "_rngSlots")),
    # rule: stored word-derived results and the draw tables a word picks from are
    # machinery; player-created queues and ledgers (ticketQueue, boxQueue, foilQueue,
    # degeneretteQueue, ticketPending, bafPlayer) are not
    "COINFLIP": ("Coinflip", ("coinflipDayResultPacked", "bafDrawHeader", "bafDrawEntry", "bafDrawDay")),
    "PARIMUTUEL": ("DegenerusParimutuel", ("growthOutcomeWords",)),
    "WWXRP": ("WWXRP", ("_drawHeader", "_drawEntry", "_incinEntry", "_incinHeader")),
    "GNRUS": ("GNRUS", ("_voterWord",)),
    # the BAF head award picks from the frozen board: its banks, their owning levels and lengths
    "JACKPOTS": ("DegenerusJackpots", ("bafTop", "bafTopLevels", "bafLevel")),
}
# mapping entries of the machinery are matched by key: keys below MAP_KEYS (days, wallet ids,
# entry indexes a test seeds); a mapping entry with a larger key is not attributed
MAP_KEYS = 1 << 16
ARRAY_SPAN = 1 << 32
_RNG_LAYOUT: dict = {}


_GOLDEN: dict = {}
OTHER_MAP_KEYS = 1 << 12          # keys tried for mappings outside the machinery (ids, days)
MAX_STRUCT_WORDS = 8
MAX_VALUE_WORDS = 64          # the widest mapping value a seeded or marked slot is matched within


def analysis_profile_text(root) -> str:
    """The analysed deployment profile's section (ANALYSIS_PROFILE) of
    scripts/lib/deploymentProfiles.js: what the credited witness run deploys (another profile's
    aliases, e.g. Coinflip hosting QUESTS, never name a layout here); '' when not found."""
    pf = Path(root) / "scripts/lib/deploymentProfiles.js"
    text = pf.read_text() if pf.is_file() else ""
    m_ = re.search(r'\n  "' + re.escape(ANALYSIS_PROFILE) + r'":\s*\[', text)
    if not m_:
        return ""
    nxt = re.search(r'\n  "\w+":\s*\[', text[m_.end():])
    return text[m_.end():m_.end() + nxt.start()] if nxt else text[m_.end():]


def namespace_binding(root, src, const):
    """(root constant as int or None, sha256 of the source's struct definitions) of an ERC-7201
    namespace: what scripts/layout/gen-namespaced-layouts.py recorded with solc's layout."""
    p = Path(root) / src
    if not p.is_file():
        return None, None
    text = strip_comments_strings(p.read_text())
    m_ = re.search(r"\bconstant\s+" + re.escape(const) + r"\s*=\s*(0x[0-9a-fA-F]{1,64})\s*;", text)
    structs = "\n".join(re.sub(r"\s+", " ", x.group(0)) for x in re.finditer(r"\bstruct\s+\w+\s*\{[^}]*\}", text))
    return (int(m_.group(1), 16) if m_ else None), hashlib.sha256(structs.encode()).hexdigest()


_NS: dict = {}
_EXTRA: dict = {}


def layout_rows_sha(rows) -> str:
    """sha256 of a layout file's rows (canonical JSON): the generators record it, the gate re-checks it
    (rows edited with the binding fields intact do not pass); CI regenerates with --check."""
    return hashlib.sha256(json.dumps(rows, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def extra_layout_rows(root, contract):
    """Golden-form rows of a contract with no golden layout from scripts/layout/extra/<contract>.json
    (solc's storageLayout, written by scripts/layout/gen-extra-layouts.py), only while every source
    file it pins (sha256 of the contract's import closure) is unchanged; None otherwise (fails closed).
    Kept out of scripts/layout/golden/ so the analysis facts' digest is not touched."""
    k_ = (str(Path(root).resolve()), contract)
    if k_ not in _EXTRA:
        out = None
        p = Path(root) / "scripts" / "layout" / "extra" / f"{contract}.json"
        try:
            doc = json.loads(p.read_text())
            pins = doc["sources_sha256"]
            if isinstance(pins, dict) and doc.get("source") in pins \
                    and doc.get("rows_sha256") == layout_rows_sha(doc["rows"]) and all(
                    hashlib.sha256((Path(root) / f).read_bytes()).hexdigest() == h for f, h in pins.items()):
                out = [r for r in doc["rows"] if isinstance(r, dict)]
        except (OSError, ValueError, KeyError, TypeError):
            out = None
        _EXTRA[k_] = out
    return _EXTRA[k_]


def namespaced_rows(root, key) -> list:
    """Golden-form rows (absolute slots) of the ERC-7201 namespace deployed at key, from
    scripts/layout/namespaced/<key>.json (solc's own layout of the namespace struct, written by
    scripts/layout/gen-namespaced-layouts.py), only while the source still declares the recorded
    root constant and struct definitions; [] otherwise (fails closed: regenerate after a change)."""
    k_ = (str(Path(root).resolve()), key)
    if k_ not in _NS:
        out = []
        p = Path(root) / "scripts" / "layout" / "namespaced" / f"{key}.json"
        try:
            doc = json.loads(p.read_text())
            base, sha = namespace_binding(root, doc["source"], doc["constant"])
            if base is not None and base == int(doc["root"], 16) and sha == doc["structs_sha256"] \
                    and doc.get("rows_sha256") == layout_rows_sha(doc["rows"]):
                out = [r for r in doc["rows"] if isinstance(r, dict)
                       and str(r.get("label", "")).startswith(doc["constant"] + ".")]
        except (OSError, ValueError, KeyError, TypeError):
            out = []
        _NS[k_] = out
    return _NS[k_]


def golden_rows(root, key):
    """The golden storage layout rows of the contract a deployment profile deploys at key
    (scripts/lib/deploymentProfiles.js; else a layout named like the key), or None."""
    k_ = (str(Path(root).resolve()), key)
    if k_ not in _GOLDEN:
        text = analysis_profile_text(root)
        names = sorted({m_.group(2) for m_ in re.finditer(r'"key":\s*"(\w+)",\s*"contract":\s*"(\w+)",\s*"aliases":\s*\[([^\]]*)\]', text)
                        if key == m_.group(1) or f'"{key}"' in m_.group(3)}) or [key]
        rows = None
        for c in names:
            p = Path(root) / "scripts" / "layout" / "golden" / f"{c}.json"
            try:
                rows = json.loads(p.read_text())
                break
            except (OSError, ValueError):
                rows = extra_layout_rows(root, c)
                if rows is not None:
                    break
        ns = namespaced_rows(root, key)
        _GOLDEN[k_] = (rows if isinstance(rows, list) else []) + ns if isinstance(rows, list) or ns else None
    return _GOLDEN[k_]


_ELEM_BYTES = {"address": 20, "bool": 1}


def _value_words(type_label: str) -> int:
    """The largest offset (in words) a mapping chain may add after the last key of a mapping of
    this type: within a struct value up to MAX_STRUCT_WORDS - 1; within a fixed-size array of
    elementary values the array's own last word (uint256[13]: 12; smaller elements packed per
    innermost array); a dynamic array or an elementary value: 0; a fixed array of structs or
    of an unknown element: 0 (fails closed past its first word)."""
    last = type_label.rsplit("=>", 1)[-1].strip()
    while last.endswith(")") and last.count(")") > last.count("("):
        last = last[:-1].strip()
    if last.startswith("struct") and "[" not in last:
        return MAX_STRUCT_WORDS - 1
    m_ = re.fullmatch(r"(\w+)((?:\[\d*\])+)", last)
    if not m_:
        return 0
    dims = re.findall(r"\[(\d*)\]", m_.group(2))
    if not dims or any(d == "" for d in dims):
        return 0
    base = m_.group(1)
    size = 32 if re.fullmatch(r"u?int256|bytes32", base) else \
        int(base[4:] or 256) // 8 if re.fullmatch(r"uint\d*", base) else \
        int(base[3:] or 256) // 8 if re.fullmatch(r"int\d*", base) else \
        int(base[5:]) if re.fullmatch(r"bytes\d+", base) else _ELEM_BYTES.get(base)
    if size is None:
        return 0
    inner = int(dims[0])                    # Solidity: T[a][b] is b arrays of T[a]
    per = -(-inner // (32 // size)) if size < 32 else inner      # elements share a slot when they fit
    outer = 1
    for d in dims[1:]:
        outer *= int(d)
    return max(0, per * outer - 1)


def rng_layout(root: Path) -> dict:
    """{key: {"plain": {slot: [(var, byte offset, bytes)]}, "arrays": [(data base, var)],
    "all": [var]}} of RNG_MACHINERY from the tree's golden layouts; a key whose layout or a named
    variable is missing maps to None (every seeding of it is unattributable)."""
    k_ = str(Path(root).resolve())
    if k_ in _RNG_LAYOUT:
        return _RNG_LAYOUT[k_]
    out = {}
    for key, (contract, names) in RNG_MACHINERY.items():
        p = Path(root) / "scripts" / "layout" / "golden" / f"{contract}.json"
        try:
            rows = {r["label"]: r for r in json.loads(p.read_text())}
        except (OSError, ValueError, TypeError, KeyError):
            out[key] = None
            continue
        if any(n not in rows for n in names):
            out[key] = None
            continue
        plain, arrays, maps = defaultdict(list), [], {}
        for n in names:
            r = rows[n]
            if r.get("encoding") == "mapping":
                b_ = int(r["slot"]).to_bytes(32, "big")
                for k_i in range(MAP_KEYS):
                    maps[int.from_bytes(keccak(k_i.to_bytes(32, "big") + b_), "big")] = n
                plain[int(r["slot"])].append((n, 0, 32))       # the declared slot itself
                continue
            slot, off, size = int(r["slot"]), int(r.get("offset", 0)), int(r.get("bytes", 32))
            span = max(1, -(-size // 32)) if size > 32 or r.get("encoding") != "inplace" else 1
            for s_ in range(slot, slot + span):
                plain[s_].append((n, off if span == 1 else 0, size if span == 1 else 32))
                if "[]" in str(r.get("typeLabel", "")) or r.get("encoding") == "dynamic_array":
                    arrays.append((int.from_bytes(keccak(s_.to_bytes(32, "big")), "big"), n))
        # every other variable of the account, so a write outside the machinery is attributed exactly
        # (a write no variable explains refuses): plain slots, array data, small-key mapping entries
        known, karrays, kmaps = set(), [], {}
        for r in rows.values():
            try:
                base, size, enc = int(r["slot"]), int(r.get("bytes", 32)), r.get("encoding", "inplace")
            except (KeyError, TypeError, ValueError):
                continue
            span = max(1, -(-size // 32)) if enc == "inplace" else 1
            known.update(range(base, base + span))
            if enc == "dynamic_array" or "[]" in str(r.get("typeLabel", "")):
                karrays += [int.from_bytes(keccak(b_.to_bytes(32, "big")), "big") for b_ in range(base, base + span)]
            if enc == "mapping" and r["label"] not in names and str(r.get("typeLabel", "")).count("mapping(") == 1:
                b_ = base.to_bytes(32, "big")
                w_ = _value_words(str(r.get("typeLabel", "")))
                for k_i in range(OTHER_MAP_KEYS):
                    kmaps[int.from_bytes(keccak(k_i.to_bytes(32, "big") + b_), "big")] = w_
        out[key] = {"plain": dict(plain), "arrays": arrays, "maps": maps, "all": list(names), "known": known,
                    "karrays": karrays, "kmaps": kmaps}
    _RNG_LAYOUT[k_] = out
    return out


def rng_hits(row: dict, layout: dict) -> list:
    """The RNG machinery variables a seeded row writes ("?" when that cannot be told)."""
    keys = [k for k in row.get("keys") or [] if k in RNG_MACHINERY]
    if row.get("cheat") == "loadAllocs":
        return ["?"]
    if not keys:
        return []
    hits = []
    for k in keys:
        lay = layout.get(k)
        if lay is None:
            return ["?"]
        c = row.get("cheat")
        if c in ("deal", "setNonce", "setNonceUnsafe", "resetNonce"):
            continue
        if c in ("copyStorage", "setArbitraryStorage", "cool", "cloneAccount"):
            hits += lay["all"]                     # every slot of the account
            continue
        if row.get("slot") is None:
            return ["?"]
        s_ = int(row["slot"], 16)
        vars_ = lay["plain"].get(s_, [])
        if vars_ and c == "store" and row.get("old") and row.get("value"):
            changed = int(row["old"], 16) ^ int(row["value"], 16)
            vars_ = [v for v in vars_ if changed >> (8 * v[1]) & ((1 << (8 * v[2])) - 1)]
        hits += [v[0] for v in vars_]
        hits += [n for base, n in lay["arrays"] if 0 <= s_ - base < ARRAY_SPAN]
        # a mapping entry, or a member slot of a struct entry (up to MAX_VALUE_WORDS words)
        hits += [lay["maps"][s_ - j] for j in range(MAX_VALUE_WORDS) if s_ - j in lay.get("maps", {})]
        # fail closed: a slot no variable of the account explains exactly (a large or nested key)
        if not vars_ and not hits and s_ not in lay.get("known", ()) \
                and not any(0 <= s_ - b_ < ARRAY_SPAN for b_ in lay.get("karrays", ())) \
                and not any(s_ - j in lay.get("kmaps", {}) and j <= lay["kmaps"][s_ - j] for j in range(MAX_VALUE_WORDS)):
            return ["?"]
    return sorted(set(hits))


# the shared deploy fixture's own seeding (DeployProtocol._seedLogicalFixtureDay and the Craps
# cursor seed), by (key, slot, byte mask of what it may change): the only setUp writes exempt
# from the RNG check, and only before the single `rng-fixture-end` marker
FIXTURE_SEEDING = {
    ("GAME", 4): (0xff << 24) | (0xffffff << 216),        # dailyComplete flag, lastDailyRequestWallDay
    ("GAME", 0): 0xffffff << 24,                          # the header's dailyIdx
    ("GAME", 12): 0xffffffffffff << 128,                  # lastDailyCompletedAt
    ("GAME", 39): 0xffffff << 216,                        # the afking endpoint day
    ("CRAPS", 11): (1 << 64) - 1,                         # the Craps cursor (_minerSlot)
}


def _fixture_row(r: dict) -> bool:
    """A seeded row the shared fixture makes: a store into an allowlisted (key, slot) whose changed
    bytes (from the vm.load right before it) stay inside the allowlisted mask."""
    if r.get("cheat") != "store" or not r.get("slot") or r.get("old") is None or r.get("value") is None:
        return False
    s_ = int(r["slot"], 16)
    changed = int(r["old"], 16) ^ int(r["value"], 16)
    return any((k, s_) in FIXTURE_SEEDING and changed & ~FIXTURE_SEEDING[(k, s_)] == 0 for k in r.get("keys") or [])


def rng_seeding_problem(ev: dict, root) -> str | None:
    """None unless a setUp seeding row (seeded_rows) after the shared fixture's end (the
    `rng-fixture-end` marker; with no marker, every one) writes the RNG machinery (RNG_MACHINERY:
    VRF words, the request day and time, the request id, the lootbox RNG word and buffer flags,
    the Craps RNG slots), or cannot be attributed. Such a witness proves nothing about RNG timing:
    every row credited to it is refused."""
    marks = [m for m in ev.get("markers") or [] if m.get("kind") == "fixture-end" and m.get("kept")]
    if len(marks) > 1:
        return "the test emits rng-fixture-end more than once (only the shared fixture emits it, once)"
    if marks and not (marks[0].get("phase") == "Setup" and marks[0].get("root") is True):
        return "rng-fixture-end is emitted outside the setUp frame of the test contract (DeployProtocol's position)"
    why = _fixture_prank_problem(ev)
    if why:
        return why
    fx = fixture_end(ev)
    rows = ev.get("seeded")
    if not isinstance(rows, list):
        return "the evidence records no setUp seeding (seeded) to check for RNG machinery"
    layout = rng_layout(root) if root is not None else {k: None for k in RNG_MACHINERY}
    for r in rows:
        if fx is not None and r["seq"] < fx and _fixture_row(r):
            continue
        hits = rng_hits(r, layout)
        if hits:
            return (f"setUp seeds the RNG machinery: {r['cheat']} on {r.get('keys') or r.get('target')} "
                    f"slot {r.get('slot')} writes {hits[:4]}" + (" (unattributable)" if hits == ["?"] else ""))
    return None


def _call_stop(inner_w, inner_c, game_sels):
    """Where a crank call stopped, from the miner frame's own dispatches: the miner frame is the
    outermost GAME_MINER_MODULE frame inside the call (or, with the miner inlined in the Game, the
    outermost GAME crank frame); its dispatches are the worker frames it calls directly (a frame a
    worker calls itself, or swallows, is not one). The stop is the last dispatch; it broke when
    that frame failed, and it left its worker unfinished when it broke or returned done false.
    `mined`: the miner frame ran the mining loop (mineRun, not the minerAction() view).
    `bounty_paid`: the miner frame itself made a kept call to the Coinflip credit (its bounty arm
    ran to the payment)."""
    miners = [w for w in inner_w if "GAME_MINER_MODULE" in w["keys"]]
    m = min(miners, key=lambda w: w["seq"]) if miners else \
        min((x for x in inner_c if "GAME" in x["keys"] and x["sel"] in game_sels), key=lambda x: x["seq"], default=None)
    direct = sorted((w for w in inner_w if m is not None and w.get("parent") == m["seq"]), key=lambda w: w["seq"])
    stop = direct[-1] if direct else None
    broke = stop is not None and not stop["ok"]
    # the miner frame paid its bounty: a kept call it made itself to the Coinflip credit
    paid = m is not None and any(x["kept"] and x.get("parent") == m["seq"] and x["sel"] == selector(BOUNTY_CREDIT_SIG)
                                 and "COINFLIP" in x["keys"] for x in inner_c)
    return {"direct": direct, "stop_w": stop, "stop": "-" if stop is None else stop["sel"], "broke": broke,
            "unfinished": broke or (stop is not None and stop.get("done") is False),
            "ran": [w["sel"] for w in direct if w["kept"] and w.get("progressed") is not False],
            "mined": m is not None and m["sel"] != selector("minerAction()"), "bounty_paid": paid}


def chunk_variants(ev: dict, crank, root=None) -> list:
    """The crank's stop points per marked variant of a test's evidence: [{"variant": k, "matched":
    bool, "stopped_at": "<stop>|<stop>|..", "stops": [...], "failed_calls": n, "calls": [{"stop":
    <worker selector or ->, "broke", "unfinished", "left_work", "mined", "bounty_paid", "seg", "ran": [..],
    "resumed": [..]}]}].

    A variant runs from its marker (`log_named_uint(MARKER_KEY, k)` by the test contract) to the
    next marker or to the first rollback to a snapshot taken before its marker (or unknown),
    whichever comes first. Its calls are the outermost kept crank calls (crank: [(key, selector)])
    of the state history that stands at that end (_replay): a probe rolled back inside the variant,
    and a call a later rollback discarded, are not in it, and every listed call ran on the state
    the earlier listed calls left. Per call (_call_stop): `stop` is the selector of the miner's
    last dispatch, `broke` whether it failed, `unfinished` whether it broke or returned done false;
    `ran` every kept dispatch that did not return progressed false; `resumed` every kept dispatch
    that progressed in a worker an earlier call of the history left unfinished; `mined` that the
    call ran the miner's loop (mineRun, not minerAction()); `seg` the call's quiet segment (it
    grows at each outside call into a deployed address, by any caller, or clock move between two
    calls of the history: calls with one `seg` ran with nothing but crank calls between them);
    `left_work` that the call stopped after a finished dispatch and the next call of the history,
    in the same `seg`, progressed in a worker this call did not report done (the stop was the
    miner's own: work was left). `wrote`: [[deployment keys, root slot, changed-byte mask]] of the
    variant's counted `rng-chunk-wrote` markers (WROTE_KEY); the mask (hex) is the OR of old ^ new
    over the corroborating SSTOREs of a slot named without a mapping chain, "-" for a chained slot
    or when a change was not recorded. The calls and write markers end at the first matched marker.
    `matched`: the test contract emitted `log_named_uint(MATCHED_KEY,
    k)` after the marker (before the next marker of the same k), no edit of a protocol account
    stands in the replayed history from the test's start to the variant's end (_state_edit, the
    window check's rule) and no mock of a protocol address is live inside the variant. A stop token is
    `KEY.selector` with `!` when it broke and `~` when it left its worker unfinished. Empty when
    the test marks no variant or did not pass."""
    if not ev.get("passed"):
        return []
    mk = sorted((m for m in ev.get("markers") or [] if m.get("kept")), key=lambda m: m["seq"])
    marks = [m for m in mk if m.get("kind", "variant") == "variant"]
    oks = [m for m in mk if m.get("kind") == "matched"]
    if not marks:
        return []
    import bisect
    calls = sorted(ev.get("calls") or [], key=lambda x: x["seq"])
    workers = sorted(ev.get("workers") or [], key=lambda x: x["seq"])
    cheats = sorted(ev.get("cheats") or [], key=lambda x: x["seq"])
    prot, code_sha = _protocol(ev), ev.get("code_sha") or {}
    game_sels = {s_ for k, s_ in crank if k == "GAME"}
    cr = [c for c in calls if any(k in c["keys"] and c["sel"] == sel_ for k, sel_ in crank)]
    # outermost crank calls: frames nest, so a sweep in seq order keeps the open outer frame
    outer, top_end = [], -1
    for c in cr:
        if c["seq"] > top_end:
            outer.append(c)
            top_end = c["end"]
    o_seq = [o["seq"] for o in outer]

    def in_outer(sq):
        i = bisect.bisect_right(o_seq, sq) - 1
        return i >= 0 and outer[i]["seq"] <= sq <= outer[i]["end"]
    # inputs between crank calls: a kept call into a deployed address with no protocol frame above
    # it, whatever its caller (a pranked caller included), other than a crank call; evidence
    # without the `outer` flag counts every such call
    o_set = set(o_seq)
    inputs = [c for c in calls if c["kept"] and c["keys"] and c.get("outer", True) and c["seq"] not in o_set
              and not in_outer(c["seq"])]
    seeders = _seeder_etches(ev)
    edits = [x for x in cheats if _state_edit(x, prot, code_sha, seeders)] + _pranked_calls(ev)
    refused = rng_seeding_problem(ev, root)
    clocks = [x["seq"] for x in cheats if x.get("sig") in CLOCK_CHEATS]
    w_seq, c_seq = [w["seq"] for w in workers], [x["seq"] for x in calls]
    info = {}
    for c in outer:
        iw = workers[bisect.bisect_right(w_seq, c["seq"]):bisect.bisect_right(w_seq, c["end"])]
        ic = calls[bisect.bisect_left(c_seq, c["seq"]):bisect.bisect_right(c_seq, c["end"])]
        info[c["seq"]] = _call_stop(iw, ic, game_sels)
    out = []
    for j, m in enumerate(marks):
        lo = m["seq"]
        hi = marks[j + 1]["seq"] if j + 1 < len(marks) else float("inf")
        snap_at = {}
        for x in cheats:
            if x["seq"] >= hi:
                break
            if x["cheat"] in ("snapshot", "snapshotState"):
                snap_at[x.get("id")] = x["seq"]
            elif x["cheat"].startswith("revertTo") and x["seq"] > lo and snap_at.get(x.get("id"), -1) < lo:
                hi = x["seq"]          # the variant's state is rolled back to before its marker
                break
        same_k = [x["seq"] for x in marks if x["seq"] > lo and x["variant"] == m["variant"]]
        nxt = same_k[0] if same_k else float("inf")
        # the matched marker vouches only for what precedes it: the variant's calls and write
        # markers end at its first matched marker (a crank call after it is not in the variant)
        ok_seq = min((x["seq"] for x in oks if x["variant"] == m["variant"] and lo < x["seq"] < nxt), default=None)
        hi_c = hi if ok_seq is None else min(hi, ok_seq)
        matched = ok_seq is not None
        _ended, hist = _replay([c for c in outer if c["kept"]] + inputs, cheats, hi_c)
        chain = [x for x in hist if lo < x["seq"] < hi_c]
        cranks = [x for x in chain if x["seq"] in info]
        failed = sum(1 for c in outer if lo < c["seq"] < hi_c and not c["kept"])
        # the window check's rules over the state the variant ran on: any edit of a protocol
        # account in the history from the test's start to the variant's end, or a mock of one live
        # inside the variant
        touched = bool(_replay(edits, cheats, hi)[1]) or _mocks(cheats, prot, hi) is not None or refused is not None \
            or cheat_problem(ev) is not None or not isinstance(ev.get("gas_metering"), list) or bool(ev["gas_metering"])
        stops, rows, unfinished = [], [], {}
        between = sorted([x["seq"] for x in chain if x["seq"] not in info] + clocks)

        def quiet(a, b):
            # no outside protocol call of the history and no clock move strictly between a and b
            i_ = bisect.bisect_right(between, a)
            return i_ >= len(between) or between[i_] >= b
        seg = 0
        for i, c in enumerate(cranks):
            if i and not quiet(cranks[i - 1]["end"], c["seq"]):
                seg += 1           # an input or a clock move lies between this call and the last
            st = info[c["seq"]]
            resumed = [w["sel"] for w in st["direct"] if w["kept"] and w.get("progressed") is True
                       and unfinished.get(w["sel"])]
            for w in st["direct"]:
                if w["kept"] and w.get("done") is True:
                    unfinished[w["sel"]] = False
            if st["stop_w"] is not None:
                unfinished[st["stop"]] = st["unfinished"]
            nx = cranks[i + 1] if i + 1 < len(cranks) else None
            # work the next call did in a worker this call reported done is no work this call left
            done_here = {w["sel"] for w in st["direct"] if w["kept"] and w.get("done") is True}
            left = bool(nx is not None and st["stop_w"] is not None and not st["unfinished"]
                        and set(info[nx["seq"]]["ran"]) - done_here and quiet(c["end"], nx["seq"]))
            w = st["stop_w"]
            stops.append("-" if w is None else f"{w['keys'][0]}.{w['sel']}" + ("!" if st["broke"] else "")
                         + ("~" if st["unfinished"] else ""))
            rows.append({"stop": st["stop"], "broke": st["broke"], "unfinished": st["unfinished"], "left_work": left,
                         "ran": st["ran"], "resumed": resumed, "mined": st["mined"], "bounty_paid": st["bounty_paid"],
                         "seg": seg})
        by_ad = defaultdict(list)
        for k, a in (ev.get("addresses") or {}).items():
            by_ad[str(a).lower()].append(k)
        # a write marker counts only after the variant's last crank call, in a variant with at least
        # one kept mined crank call, when its chain reaches its slot and a traced SSTORE of a kept
        # frame inside one of the variant's mined crank calls wrote that slot of that account
        mined_c = [c for c in cranks if info[c["seq"]]["mined"]]
        last_end = max((c["end"] for c in cranks), default=None)
        # traced SSTOREs of kept frames inside a mined crank call with no frame outside the
        # protocol between them and the call (a player entry re-entered from a hook is not the
        # crank's); per (account, slot) the bytes they changed (None: a change not recorded)
        done_ = {}
        for c in mined_c:
            for r_ in ev.get("sstores") or []:
                if not (c["seq"] <= r_["seq"] <= c["end"] and r_.get("kept")) \
                        or not isinstance(r_.get("np"), int) or r_["np"] >= c["seq"]:
                    continue
                ch_ = {}
                for k_, a_, b_ in r_.get("changes") or []:
                    if a_ is None or b_ is None or ch_.get(int(k_, 16), 0) is None:
                        ch_[int(k_, 16)] = None
                    else:
                        ch_[int(k_, 16)] = ch_.get(int(k_, 16), 0) | (int(a_, 16) ^ int(b_, 16))
                for x in r_["slots"]:
                    k2 = (r_["account"], int(x, 16))
                    prev, new = done_.get(k2, 0), ch_.get(int(x, 16))
                    done_[k2] = None if prev is None or new is None else prev | new
        wrote = sorted({(tuple(sorted(by_ad.get(x["account"], []))), x.get("root") or x["slot"],
                         "-" if done_[(x["account"], int(x["slot"], 16))] is None
                         else hex(done_[(x["account"], int(x["slot"], 16))]) if not x.get("chain") else "-")
                        for x in mk
                        if x.get("kind") == "wrote" and lo < x["seq"] < hi_c and mined_c and x["seq"] > last_end
                        and x.get("root") is not None
                        and chain_ok(root, by_ad.get(x["account"], []), x["root"], x.get("chain") or [])
                        and chain_slot(int(x["root"], 16), x.get("chain") or []) == int(x["slot"], 16)
                        and (x["account"], int(x["slot"], 16)) in done_})
        out.append({"variant": m["variant"], "matched": matched and not touched, "refused": refused,
                    "wrote": [[list(k_), s_, mk_] for k_, s_, mk_ in wrote],
                    "stopped_at": "|".join(stops),
                    "stops": stops, "failed_calls": failed, "calls": rows,
                    # the caller's choices per crank call (caller, gas limit, calldata): a variant that
                    # varies gas, multiplier, miner or entry differs here from the reference
                    "choices": [[c.get("from"), c.get("gas"), c.get("data_sha"), c.get("to"), c.get("sel")]
                                for c in cranks]})
    return out


def window_problem(ev: dict, key: str, sel: str, crank, mode: str = "call", revert: str | None = None,
                   window: str = "consume", root=None) -> str | None:
    """None when the evidence shows the writer `key`/`sel` executing inside a request window.

    A request is a kept call with the coordinator request selector made by a deployed contract
    (its returned id); its fulfilment the first kept call back to that contract with the
    fulfilment selector and that id; its consumption the first kept crank call (crank: [(key,
    selector)]) after the fulfilment inside which a deployed contract emits a word-application
    event carrying the fulfilled word. A writer call goes to the writer's deployed address (CREATEd
    by the test) with its selector (`0x`, empty calldata, for `receive()`), from outside the deployed
    contracts. Windows are judged inside one state history (_replay: a rollback to a snapshot
    starts another). mode "call": the call and every frame around it succeed, it starts after a
    request and ends before that request's consumption starts (window "pre-fulfil": before its
    fulfilment) in the same history. mode "refused": the call itself reverts with the selector
    `revert`, after a request and ending before its consumption (if any). Either way nothing
    edits a protocol account in that history before the window ends (_state_edit: a state cheat
    the test body makes, or code substitution in any phase: an etch with other code than the
    account was created with, unless a seeder etch restored within setUp, on any deployed
    address: the writer, a module it delegatecalls, anything the window runs), no deployed
    address is mocked before the window's end (in any phase, cleared or not), and no setUp
    seeding writes the RNG machinery (rng_seeding_problem; setUp state cheats are otherwise
    allowed and recorded in `seeded`). The test must have passed."""
    if not ev.get("passed"):
        return "the witness test did not pass in the evidence run"
    addr = (ev.get("addresses") or {}).get(key)
    if not addr:
        return f"the evidence maps no deployed address to {key}"
    addr = addr.lower()
    if addr not in set(ev.get("created") or []):
        return f"the test never deployed {key} at {addr}"
    all_calls = ev.get("calls") or []
    cheats = sorted(ev.get("cheats") or [], key=lambda x: x["seq"])
    req, ful = selector(REQUEST_SIG), selector(FULFIL_SIG)
    if not any(c["sel"] == req and c["kept"] and c["from_keys"] and "request_id" in c for c in all_calls):
        return "no coordinator request runs in the test"
    prot, code_sha = _protocol(ev), ev.get("code_sha") or {}
    why = cheat_problem(ev) or rng_seeding_problem(ev, root)
    if why:
        return why
    is_crank = lambda c: any(k in c["keys"] and c["sel"] == s_ for k, s_ in crank)  # noqa: E731
    is_writer = lambda c: addr == c["to"] and c["sel"] == sel and not c["from_keys"]  # noqa: E731
    rel = [c for c in all_calls if c["sel"] in (req, ful) or is_crank(c) or is_writer(c)]
    edits = [x for x in cheats if _state_edit(x, prot, code_sha, _seeder_etches(ev))] + _pranked_calls(ev)
    evs = list(ev.get("events") or [])
    ended, cur = _replay(rel + evs + edits, cheats)
    stats = Counter()
    for hist in ended + [cur]:
        calls = [x for x in hist if "sel" in x and "kept" in x and "keys" in x]
        events = [x for x in hist if "event" in x and x.get("kept") and x.get("emitter_keys")]
        hedits = [x for x in hist if "cheat" in x]
        reqs = [c for c in calls if c["sel"] == req and c["kept"] and c["from_keys"] and "request_id" in c]
        crank_calls = [c for c in calls if c["kept"] and is_crank(c)]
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

        def clean(upto):
            # nothing edited a protocol account in this history before the window's end, and no
            # protocol address was mocked before it
            return not any(x["seq"] < upto for x in hedits) and _mocks(cheats, prot, upto) is None
        for c in calls:
            if not is_writer(c):
                continue
            stats["writer calls"] += 1
            if mode == "refused":
                if c["ok"] or (c.get("revert") or "").lower() != (revert or "").lower():
                    continue
                for r, _f, cons in wins:
                    if r["seq"] < c["seq"] and (cons is None or c["end"] < cons["seq"]):
                        if clean(cons["end"] if cons is not None else c["end"]):
                            return None
                        stats["edited"] += 1
                continue
            if not c["kept"]:
                continue
            stats["kept"] += 1
            for r, f, cons in wins:
                end = f if window == "pre-fulfil" else cons
                if end is not None and r["seq"] < c["seq"] and c["end"] < end["seq"]:
                    if clean(end["seq"] if window == "pre-fulfil" else end["end"]):
                        return None
                    stats["edited"] += 1
    seen_ = ", ".join(f"{stats[k]} {k}" for k in ("branches", "requests", "fulfilled", "applied", "writer calls",
                                                   "kept", "edited"))
    if not stats["writer calls"]:
        return f"no call to {key} {sel} from outside the protocol runs in the test ({seen_})"
    if mode == "refused":
        return f"no call to {key} {sel} reverts with {revert} inside a request window ({seen_})"
    return (f"no kept call to {key} {sel}, with no mock or state edit of a protocol address, lies after a coordinator "
            "request and ends before " + ("its fulfilment" if window == "pre-fulfil" else "a crank call that applies its word")
            + f" ({seen_})")


# ---- synthetic traces (self-tests) ---------------------------------------------------------------
TEST_CONTRACT = "0x7fa9385be102ac3eac297483dd6233d62b3e1496"


def synth_address(key: str) -> str:
    return "0x" + hashlib.sha256(key.encode()).hexdigest()[:40]


def calldata(sig: str, *words: int) -> str:
    """Hex calldata: a signature's selector (or raw `0x` hex) and 32-byte words."""
    head = sig if sig.startswith("0x") else selector(sig)
    return head + "".join(f"{x:064x}" for x in words)


def synth_traces(addresses: dict, frames: list, created=None, setup=()) -> list:
    """Foundry-shaped trace arenas ([[phase, {"arena": [...]}]]) for self-tests: a Setup phase that
    CREATEs `created` (default every address) and an Execution phase whose test call makes
    `frames` (`setup`: frames the Setup phase runs after its CREATEs). A frame: {"to": key or
    address, "data": hex, "ok": bool, "out": hex, "kind": "CALL",
    "frm": key or None (the test contract), "logs": [(event signature, [words])], "sub": [frames]}."""
    def addr(x):
        return addresses.get(x, x) if x else TEST_CONTRACT

    def arena_of(top_kind, top_frames):
        arena = []

        def add(f, parent, depth, caller):
            i = len(arena)
            node = {"parent": parent, "children": [], "idx": i,
                    "trace": {"depth": depth, "success": f.get("ok", True),
                              "caller": addr(f["frm"]) if f.get("frm") else caller, "gas_limit": f.get("gas"),
                              "address": addr(f.get("to")), "kind": f.get("kind", "CALL"), "data": f.get("data", "0x"),
                              "output": f.get("out", "0x"), "steps": f.get("steps", [])},
                    "logs": [{"raw_log": {"topics": ["0x" + keccak(e.encode()).hex()],
                                          "data": ws if isinstance(ws, str) else "0x" + "".join(f"{x:064x}" for x in ws)}}
                             for e, ws in f.get("logs", [])], "ordering": []}
            node["ordering"] = [{"Log": j} for j in range(len(node["logs"]))]
            arena.append(node)
            if parent is not None:
                arena[parent]["children"].append(i)
                arena[parent]["ordering"].append({"Call": len(arena[parent]["children"]) - 1})
            for sub in f.get("sub", []):
                if sub.get("inline"):
                    # the frame emits these logs itself, at this point among its calls
                    for e, ws in sub.get("logs", []):
                        node["logs"].append({"raw_log": {"topics": ["0x" + keccak(e.encode()).hex()], "data": ws}})
                        node["ordering"].append({"Log": len(node["logs"]) - 1})
                    continue
                add(sub, i, depth + 1, addr(f.get("to")) if f.get("kind", "CALL") != "DELEGATECALL" else caller)
            return i
        add({"to": TEST_CONTRACT, "data": "0x0a9254e4" if top_kind == "Setup" else "0x2b483bc0",
             "sub": top_frames}, None, 0, "0x1804c8ab1f12e6bbf3894d4083f33e07309d1f38")
        return {"arena": arena}
    made = [{"to": a, "kind": "CREATE", "data": "0x60806040"} for a in (created if created is not None
                                                                         else sorted(set(addresses.values())))]
    return [["Setup", arena_of("Setup", made + list(setup))], ["Execution", arena_of("Execution", frames)]]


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
                    "run_config": synth_run_config(root), "addresses": addresses, **ev}
    return out


def marker_frame(k: int, key: str = MARKER_KEY, to: str = TEST_CONTRACT) -> dict:
    """A self-test frame: the test contract (a self-call; `to` another emitter) emitting the
    variant marker `k` (key MATCHED_KEY: the matched marker)."""
    kb = key.encode()
    data = f"{64:064x}{k:064x}{len(kb):064x}" + kb.hex() + "00" * ((32 - len(kb) % 32) % 32)
    return {"to": to, "data": calldata("0x55555555"), "logs": [(MARKER_SIG, "0x" + data)]}


def fixture_end_frame() -> dict:
    """A self-test frame: the setUp frame itself emitting `rng-fixture-end` (DeployProtocol's
    emit, inline in setUp, not a call)."""
    return dict(marker_frame(0, FIXTURE_KEY), inline=True)


def matched_frame(k: int) -> dict:
    return marker_frame(k, MATCHED_KEY)


def synth_run_config(root: Path) -> dict:
    """A run_config the gate credits for root (self-tests)."""
    pin = toolchain_pin(root) or "0"
    return run_config({"PROFILE": ANALYSIS_PROFILE}, f"forge Version: 1.6.0-nightly\nCommit SHA: {pin}\n", _FORGE_CONFIG.get(str(Path(root).resolve())),
                      "0" * 64)


def cheat_problem(ev: dict):
    """None when every cheatcode the test called is tracked or reviewed harmless (HARMLESS_CHEATS);
    evidence from a reader that did not check (no unknown_cheats) fails closed."""
    u = ev.get("unknown_cheats")
    if not isinstance(u, list):
        return "the evidence does not record unreviewed cheatcodes (unknown_cheats): an older reader"
    if u:
        return (f"the test calls cheatcodes outside the reviewed set ({sorted({x.get('sel') for x in u})[:4]}): "
                "they may change protocol state unseen")
    return None


def evidence_problem(ev, root: Path):
    """None when a test's evidence may be credited for the tree at root: it passed, comes from this
    tree's sources (sources_digest) and from the pinned run environment (run_config_problem), and
    calls no unreviewed cheatcode (cheat_problem)."""
    if not isinstance(ev, dict):
        return "no execution evidence"
    why = cheat_problem(ev)
    if why:
        return why
    if ev.get("sources_sha256") != sources_digest(root):
        return "the execution evidence comes from other sources (stale)"
    why = run_config_problem(ev, root)
    if why:
        return why
    if not ev.get("passed"):
        return "the witness test did not pass in the evidence run"
    return None


def chunk_evidence(evs: dict, root: Path, crank_writers, enums=frozenset()) -> dict:
    """{path::test: {"variants": chunk_variants(..), "sources_sha256": ..}} for the evidence that
    evidence_problem credits for root and that marks variants; crank_writers are the crank entries
    (`KEY.name(types)`)."""
    crank = [(k, selector(sg)) for k, sg in (abi_signature(w, enums) for w in crank_writers)]
    out = {}
    for ref, ev in evs.items():
        if evidence_problem(ev, root):
            continue
        v = chunk_variants(ev, crank, root)
        if v:
            out[ref] = {"variants": v, "sources_sha256": ev["sources_sha256"]}
    return out
