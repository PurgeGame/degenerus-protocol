"""Seeded-bug campaign for the randomness completeness gates.

Each mutant copies the contracts tree into a work directory, applies one source edit that makes a
selection depend on a player-writable input after the request, builds it, runs the analysis and
checks the real manifests against the mutant's facts. Every mutant must turn a gate red. The real
contracts/ tree is never edited.

  scripts/check-rng-inputs.py --mutants <workdir> [--only M1,M2]

Heavy: one via-IR forge build and one Slither load per mutant (about twenty minutes and
10 GB each).
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

QUESTS_HOOK = """
    function mutantPeek(uint256 n) external returns (uint256 s) {
        s = _questsStorage().levelQuestPlayerState[uint32(n % 50)];
        if (s != 0) _questsStorage().levelQuestPlayerState[uint32(n % 50)] = s + 1;
    }
"""

MUTANTS = [
    ("M1", "winner index from a live queue length",
     [("contracts/modules/DegenerusGameJackpotDrawModule.sol",
       "walk.position = (entropy >> 128) % len;",
       "walk.position = (entropy >> 128) % (len + _ticketQueueLength(level + 1));")]),
    ("M2", "trait roll keyed by a live balance",
     [("contracts/modules/DegenerusGameTicketModule.sol",
       "uint8 trait = DegenerusTraitUtils.traitFromWord(uint64(seed >> (64 * q))) | uint8(q << 6);",
       "uint8 trait = DegenerusTraitUtils.traitFromWord(uint64((seed ^ balancesPacked[1]) >> (64 * q))) | uint8(q << 6);")]),
    ("M3", "box outcome mixing the player's live activity record",
     [("contracts/modules/DegenerusGameLootboxModule.sol",
       "uint256 roll = uint16(seed >> 40) % 20;",
       "uint256 roll = uint16((seed ^ mintPacked_[id]) >> 40) % 20;")]),
    ("M4", "coinflip result reading a live stake",
     [("contracts/modules/CoinflipCore.sol",
       "bool win = (rngWord & 1) == 1;",
       "bool win = ((rngWord ^ coinflipStakeRing[1][0]) & 1) == 1;")]),
    ("M5", "selection through a raw assembly slot read",
     [("contracts/modules/DegenerusGameJackpotDrawModule.sol",
       "walk.position = (entropy >> 128) % len;",
       "uint256 rawLive; assembly (\"memory-safe\") { rawLive := sload(1) } "
       "walk.position = ((entropy ^ rawLive) >> 128) % len;")]),
    ("M6", "word passed through a cross-contract call under a neutral name",
     [("contracts/modules/CoinflipCore.sol",
       "bool win = (rngWord & 1) == 1;",
       "bool win = (rngWord & 1) == 1; IMutantPeek(ContractAddresses.QUESTS).mutantPeek(rngWord);"),
      ("contracts/modules/CoinflipCore.sol",
       "abstract contract CoinflipCore {",
       "interface IMutantPeek { function mutantPeek(uint256 n) external returns (uint256); }\n"
       "abstract contract CoinflipCore {"),
      ("contracts/DegenerusQuests.sol",
       "    function awardQuestStreakShield(uint32 id, uint16 amount) external questsContext onlyGame {",
       QUESTS_HOOK + "    function awardQuestStreakShield(uint32 id, uint16 amount) external questsContext onlyGame {")]),
    ("M7", "word stored under a neutral name and consumed in a later call",
     [("contracts/modules/CoinflipCore.sol",
       "bool win = (rngWord & 1) == 1;",
       "bool win = (rngWord & 1) == 1; mutantMemo = rngWord;"),
      ("contracts/modules/CoinflipCore.sol",
       "    function processCoinflipPayouts(",
       "    uint256 internal mutantMemo;\n"
       "    function mutantLater(uint32 id) external {\n"
       "        if ((mutantMemo ^ coinflipStakeRing[id][0]) % 3 == 0) recordPool += 1;\n"
       "    }\n"
       "    function processCoinflipPayouts(")]),
    ("M8", "lock guard removed from a FROZEN-LOCK writer (purchaseDeityPass)",
     [("contracts/modules/DegenerusGameWhaleModule.sol",
       "        if (address(this) != ContractAddresses.GAME) revert OnlyDelegatecall();\n"
       "        if (rngLockedFlag) revert RngLocked();\n"
       "        if (_livenessTriggered()) revert GameOver();\n"
       "        if (symbolId >= 32) revert InvalidSymbol();",
       "        if (address(this) != ContractAddresses.GAME) revert OnlyDelegatecall();\n"
       "        if (_livenessTriggered()) revert GameOver();\n"
       "        if (symbolId >= 32) revert InvalidSymbol();")]),
]

COPY = ["contracts", "deployments", "foundry.toml", "remappings.txt", "scope.txt", "scripts/layout/golden"]
LINK = ["lib", "node_modules"]


def heavy(cmd, **kw):
    """Run a heavy job after free memory allows it, under the shared lock when RNG_HEAVY_LOCK
    names one (a directory created while the job runs)."""
    import time
    lock = os.environ.get("RNG_HEAVY_LOCK")
    while True:
        avail = 0
        for line in Path("/proc/meminfo").read_text().splitlines():
            if line.startswith("MemAvailable:"):
                avail = int(line.split()[1]) // 1024
        if avail > 16000:
            if not lock:
                break
            try:
                os.mkdir(lock)
                break
            except FileExistsError:
                pass
        time.sleep(20)
    try:
        return subprocess.run(cmd, **kw)
    finally:
        if lock:
            os.rmdir(lock)


def prepare(work: Path, mid: str, edits):
    tree = work / mid / "tree"
    if tree.exists():
        shutil.rmtree(tree)
    tree.mkdir(parents=True)
    for rel in COPY:
        src = ROOT / rel
        dst = tree / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        if src.is_dir():
            shutil.copytree(src, dst)
        else:
            shutil.copy2(src, dst)
    for rel in LINK:
        os.symlink(ROOT / rel, tree / rel)
    for rel, old, new in edits:
        p = tree / rel
        text = p.read_text()
        if text.count(old) != 1:
            raise SystemExit(f"{mid}: anchor not found exactly once in {rel}: {old[:60]}")
        p.write_text(text.replace(old, new))
    return tree


def build(tree: Path, mid: str) -> Path:
    out = tree.parent / "out"
    env = dict(os.environ, FOUNDRY_PROFILE="default")
    cmd = ["systemd-run", "--user", "--scope", "-q", f"--unit=rngflow-mut-{mid}-build", "-p", "MemoryMax=14G",
           "forge", "build", "--skip", "test", "--build-info", "--force", "--out", str(out),
           "--cache-path", str(tree.parent / "cache")]
    log = tree.parent / "build.log"
    with log.open("w") as fh:
        r = heavy(cmd, cwd=tree, env=env, stdout=fh, stderr=subprocess.STDOUT)
    if r.returncode != 0:
        raise SystemExit(f"{mid}: build failed (see {log})")
    return out


def analyse(tree: Path, out: Path, mid: str) -> Path:
    facts = tree.parent / "facts.json"
    code = ("import sys; sys.path.insert(0, %r); import rng_flow; from pathlib import Path; "
            "rng_flow.compute_facts(Path(%r), Path(%r), cache=Path(%r))"
            % (str(ROOT / "scripts" / "lib"), str(out), str(tree), str(facts)))
    cmd = ["systemd-run", "--user", "--scope", "-q", f"--unit=rngflow-mut-{mid}-slither", "-p", "MemoryMax=14G",
           sys.executable, "-c", code]
    log = tree.parent / "analysis.log"
    with log.open("w") as fh:
        r = heavy(cmd, cwd=tree, stdout=fh, stderr=subprocess.STDOUT)
    if r.returncode != 0 or not facts.is_file():
        raise SystemExit(f"{mid}: analysis failed (see {log})")
    return facts


def gates(facts: Path):
    res = {}
    for gate in ("check-rng-entries.py", "check-rng-inputs.py"):
        r = subprocess.run([sys.executable, str(ROOT / "scripts" / gate), "--facts", str(facts)],
                           cwd=ROOT, capture_output=True, text=True)
        lines = [ln for ln in r.stdout.splitlines() if "FAIL" in ln]
        res[gate] = {"exit": r.returncode, "fails": lines[:12]}
    return res


def run(work: Path, only=None):
    work.mkdir(parents=True, exist_ok=True)
    only = set(os.environ.get("RNG_MUTANTS", "").split(",")) - {""} or only
    summary = {}
    for mid, label, edits in MUTANTS:
        if only and mid not in only:
            continue
        tree = prepare(work, mid, edits)
        out = build(tree, mid)
        facts = analyse(tree, out, mid)
        res = gates(facts)
        red = any(v["exit"] != 0 for v in res.values())
        summary[mid] = {"label": label, "red": red, **res}
        (work / "summary.json").write_text(json.dumps(summary, indent=1))
        print(f"{mid} {'RED' if red else 'GREEN (mutant survived)'}: {label}", flush=True)
        for g, v in res.items():
            for ln in v["fails"][:4]:
                print(f"   {g}: {ln}", flush=True)
        shutil.rmtree(tree / "contracts", ignore_errors=True)
        shutil.rmtree(out, ignore_errors=True)
    return 0 if summary and all(v["red"] for v in summary.values()) else 1
