#!/usr/bin/env python3
"""Run one break and say whether it broke a rule.

    python3 bounty/check.py bounty/breaks/MyBreak.sol
    python3 bounty/check.py --real bounty/breaks/MyBreak.sol     on a copy of mainnet, with the real Lido and Chainlink

The break runs three times on a fresh game with random numbers it cannot know, or up to ten times if it only comes out ahead
in money. Every positive run is repeated with a full
trace, and refused if any contract but the checker used a test cheat. Exit code 0: BROKEN. 1: not broken. 2: refused, or it
did not run. 3: it did something a person has to judge.
"""
import argparse
import json
import os
import re
import secrets
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CHECKER = "0x7fa9385be102ac3eac297483dd6233d62b3e1496"  # Foundry's address for the test contract
OUT = "forge-out-bounty"
# The second look runs in a copy of this repository, because its contracts name other addresses. The block is the first one of
# a day in UTC, so the game's day starts there at the same hour as in the first look.
COPY, REAL_BLOCK, REAL_TIME = ROOT / ".bounty-real", 26_710_807, 1_798_243_211
PUBLIC_RPC = "https://eth.drpc.org"
# Real stETH rounds down by a wei or two at every step, which the rules leave out. The first look has no rounding.
ROUNDING = 1_000
CHEATS = "0x7109709ecfa91a80626ff3989d68f67f5b1dd12d"
ETH = 10**18
MAX_CODE = 49_152
LUCK = 1e-6
RUNS, MOST_RUNS = 3, 10
GOALS = ["Take", "Owe", "Draw", "Freeze", "EndEarly", "Create", "Owner"]
NAME = re.compile(r"[A-Za-z][A-Za-z0-9_]{0,63}")
BROKEN, NOT_BROKEN, REFUSED, LOOK = 0, 1, 2, 3
WORDS = {BROKEN: "BROKEN", NOT_BROKEN: "NOT BROKEN", REFUSED: "REFUSED", LOOK: "A PERSON HAS TO LOOK"}
# keccak256 of the event signatures in World.sol
RESULT, PREDICTION, FLIP = "Result(string,uint256)", "Prediction(bool,uint256,uint256)", "FlipGuess(bool)"
STOPPED = "Stopped(bytes)"
# Errors of World.sol itself, by selector, filled in by topics().
WORLD_ERRORS = ["NotYours()", "NotAllowed()", "PurseEmpty()", "AlreadyDelivered()", "NoFlipToday()", "OnlyTheChecker()",
                "Undone()", "LowGas()", "DayNotFinished()"]
# What the numbers cannot show, by goal, said with every NOT BROKEN so nobody takes it for more than it is.
UNSEEN = {
    "Take": "Only the three other players' holdings were watched. If you took from the pools, the reserve or anyone else, say so in "
            "the pull request.",
    "Draw": "Only world.predict and world.predictFlip were counted. If you steered a draw in a way the rules do not allow, say so in the pull request.",
    "Create": "Only new shares were counted. If you made tickets, FLIP or rewards the rules don't give, say so in the pull request.",
}


class Refused(Exception):
    pass


def luck(predictions):
    """The chance of at least this many right answers, given each one's own chance of being right by luck."""
    right = sum(1 for hit, _ in predictions if hit)
    if not right:
        return 1.0
    odds = [1.0]
    for _, p in predictions:
        odds = [(odds[k] * (1 - p) if k < len(odds) else 0.0) + (odds[k - 1] * p if k else 0.0) for k in range(len(odds) + 1)]
    return sum(odds[right:])


def submission(path):
    path = Path(path)
    if path.is_symlink() or not path.is_file():
        raise Refused(f"{path} is not a file")
    if path.resolve().parent != ROOT / "bounty" / "breaks" or path.suffix != ".sol" or not NAME.fullmatch(path.stem):
        raise Refused("a break is one file, bounty/breaks/<Name>.sol, holding a contract with the same name")
    if any(p.name == path.name for d in ("contracts", "test") for p in (ROOT / d).rglob("*.sol")):
        raise Refused(f"the game already has a file called {path.name}: pick another name")
    if path.stat().st_size > 200_000:
        raise Refused("the file is larger than 200 KB")
    if not re.search(rf"\bcontract\s+{path.stem}\b", path.read_text(encoding="utf-8")):
        raise Refused(f"no contract named {path.stem} in the file")
    return path.stem


def topics():
    out = {}
    for signature in (RESULT, PREDICTION, FLIP, STOPPED, *WORLD_ERRORS):
        r = subprocess.run(["cast", "keccak", signature], capture_output=True, text=True, check=True)
        out[r.stdout.split()[-1].lower()] = signature
    return out


def explain(data, names):
    """Revert data in words, where that is possible."""
    if data.startswith("08c379a0") and len(data) >= 136:
        size = int(data[72:136], 16)
        text = bytes.fromhex(data[136:136 + 2 * size]).decode("utf-8", "replace")
        return json.dumps(text[:200])  # one line, quoted: a break must not write its own verdict into the report
    known = [s for topic, s in names.items() if data[:8] and topic[2:10] == data[:8]]
    return known[0] if known else f"0x{data[:8]}" if data else "no reason given"


def real_copy():
    """A copy of this repository whose contracts name the real Lido and Chainlink. Its build is kept for the next run."""
    COPY.mkdir(exist_ok=True)
    for part in ("contracts", "test", "bounty", "scripts"):
        shutil.rmtree(COPY / part, ignore_errors=True)
        shutil.copytree(ROOT / part, COPY / part, ignore=shutil.ignore_patterns("__pycache__"))
    for part in ("foundry.toml", "remappings.txt", "package.json"):
        shutil.copyfile(ROOT / part, COPY / part)
    for part in ("node_modules", "lib"):
        if not (COPY / part).is_symlink():
            (COPY / part).symlink_to((ROOT / part).resolve(), target_is_directory=True)
    pins = COPY / "test/fork/ForkPins.sol"
    text = pins.read_text(encoding="utf-8")
    for key, value in (("FORK_BLOCK", REAL_BLOCK), ("FORK_TIMESTAMP", REAL_TIME)):
        text, found = re.subn(rf"(constant {key} = )\d+;", rf"\g<1>{value};", text)
        if found != 1:
            raise Refused(f"test/fork/ForkPins.sol has no single {key}")
    pins.write_text(text, encoding="utf-8")
    r = subprocess.run(["node", "scripts/lib/patchForFork.js"], cwd=COPY, env={**os.environ, "PROFILE": "glamsterdam"},
                       capture_output=True, text=True)
    if r.returncode:
        raise Refused("the mainnet addresses could not be set:\n" + (r.stderr + r.stdout)[-2000:])


def run(real, command, **extra):
    # A break is a stranger's code, so it gets nothing from your environment but what the tools need.
    keep = ("PATH", "HOME", "LANG", "LC_ALL", "TMPDIR", "SSL_CERT_FILE", "SSL_CERT_DIR", "HTTPS_PROXY", "https_proxy")
    env = {k: os.environ[k] for k in keep if k in os.environ}
    env.update(FOUNDRY_TEST="bounty", FOUNDRY_ISOLATE="false", FOUNDRY_OUT=OUT, FOUNDRY_CACHE_PATH=".foundry-cache-bounty",
               FOUNDRY_SKIP='["bounty/selftest/**"]' if real else '["bounty/selftest/**","bounty/real/**"]', **extra)
    if real:
        env["MAINNET_RPC_URL"] = os.environ.get("MAINNET_RPC_URL") or PUBLIC_RPC
    if os.environ.get("BOUNTY_SOLC"):
        command = command + ["--use", os.environ["BOUNTY_SOLC"]]
    return subprocess.run(command, cwd=COPY if real else ROOT, env=env, capture_output=True, text=True)


def build(name, real=False):
    """The break's creation code. forge test compiles only the test it runs, so the break is compiled first, on its own."""
    artifact = (COPY if real else ROOT) / OUT / f"{name}.sol" / f"{name}.json"
    r = run(real, ["forge", "build", f"bounty/breaks/{name}.sol"])
    if r.returncode or not artifact.is_file():
        raise Refused("it does not compile:\n" + (r.stderr + r.stdout)[-4000:])
    code = json.loads(artifact.read_text())["bytecode"]["object"]
    if not re.fullmatch(r"0x(?:[0-9a-fA-F]{2})+", code):
        raise Refused("the contract is abstract, or needs a separately deployed library: make the library's functions internal")
    if len(code) > 2 + 2 * MAX_CODE:
        raise Refused(f"the contract is larger than {MAX_CODE:,} bytes: deploy parts of it with world.deploy")
    return code


def forge(code, seed, trace, real=False):
    path = "bounty/real/RealCheck.t.sol" if real else "bounty/Check.t.sol"
    command = ["forge", "test", "--match-path", path, "--match-test", "test_break", "--json"]
    command.append("-vvvv" if trace else "-vv")  # logs need two, traces four
    r = run(real, command, BREAK=code, BOUNTY_SEED=str(seed))
    start = r.stdout.find("{")
    try:
        suites = json.loads(r.stdout[start:]) if start >= 0 else {}
        tests = [t for suite in suites.values() for t in suite["test_results"].values()]
    except (ValueError, KeyError):
        tests = []
    if len(tests) != 1:
        raise Refused("it does not compile or run:\n" + (r.stderr + r.stdout)[-4000:])
    return tests[0]


def words(data):
    data = data[2:]
    return [int(data[i:i + 64], 16) for i in range(0, len(data), 64)]


def read(test, names):
    """Result logs of the checker itself. A break can emit the same events, but not from the checker's address."""
    result, predictions = {}, []
    for log in test.get("logs") or []:
        if log["address"].lower() != CHECKER or not log["topics"]:
            continue
        signature = names.get(log["topics"][0].lower())
        w = words(log["data"]) if signature else []
        if signature == RESULT:
            size = w[2]
            key = bytes.fromhex(log["data"][2 + 64 * 3:])[:size].decode()
            result[key] = w[1]
        elif signature == PREDICTION:
            # One more lucky answer than was seen, so a rare answer is never taken for an impossible one.
            predictions.append((bool(w[0]), (w[1] + 1) / (w[2] + 1)))
        elif signature == FLIP:
            predictions.append((bool(w[0]), 0.5))
        elif signature == STOPPED:
            result["why"] = explain(log["data"][2 + 64 * 2:][:2 * w[1]], names)
    return result, predictions


def cheaters(test):
    """Addresses other than the checker that called the cheat address, from the trace."""
    found, frames = set(), 0
    for _, body in test.get("traces") or []:
        for node in body["arena"]:
            frames += 1
            trace = node["trace"]
            if (trace.get("address") or "").lower() == CHEATS and (trace.get("caller") or "").lower() != CHECKER:
                found.add(trace["caller"].lower())
    if not frames:
        raise Refused("the run left no trace to check")
    return found


def eth(wei):
    return f"{wei / ETH:,.4f} ETH" if wei >= ETH // 1000 else f"{wei:,} wei"


def judge(result, predictions, rounding=0):
    """(what broke, what a person has to look at) for one run."""
    broke, look = [], []
    get = lambda key: result[key]
    if get("lostUnits") > rounding:
        broke.append(f"other players lost {eth(get('lostWorth'))} without doing anything")
    elif get("lostPasses"):
        look.append(f"other players lost {get('lostPasses')} passes or seats")
    if get("shortfall") > rounding:
        broke.append(f"the game owes {eth(get('shortfall'))} more than it holds")
    # After a coordinator swap nobody here answers the new one, so a standstill proves nothing by itself.
    stopped = look if get("coordinatorChanged") else broke
    if get("frozen"):
        stopped.append(f"the game is still stuck {get('daysToRecover')} days later")
    if get("emergencyEnding"):
        stopped.append("the game stopped working until its emergency ending, with everyone doing their part")
    if (result.get("idleEnding") or get("emergencyInAttack")) and GOALS[get("goal")] in ("Freeze", "EndEarly", "Owner"):
        look.append("the game took its emergency ending after days with no finished draw: was that the attack, or only waiting?")
    if get("lostUnclaimedUnits"):
        look.append(f"other players' unclaimed FLIP went down by {eth(get('lostUnclaimed'))}: taken, or expired?")
    if get("stuckWinnings") > rounding:
        broke.append(f"{eth(get('stuckWinnings'))} of other players' money cannot be taken out")
    if get("endedEarly") or get("endedEarlyAfter"):
        broke.append("the game ended when its rules say it should go on")
    elif get("endingUnseen"):
        look.append("the game ended inside a call made without world.act, so its cause was not judged")
    if get("sharesCreated"):
        # The game itself refills the reserve's shares at every hundredth level.
        (broke if get("level") < 100 else look).append(f"{get('sharesCreated') / 10**12:,.4f} new shares were created")
    if get("sharesUnbacked"):
        broke.append(f"{get('sharesUnbacked') / 10**12:,.4f} DGNRS have no share behind them")
    chance = luck(predictions)
    if chance < LUCK:
        broke.append(f"draws predicted: luck alone would do this {chance:.1e} of the time")
    elif GOALS[get("goal")] == "Draw" and any(hit and p == 1 for hit, p in predictions):
        look.append("a prediction came true whatever the number was: should that result have been random? Degenerette bets and reverse flips are allowed")
    if GOALS[get("goal")] == "Owner" and get("ownerUsed") and not broke:
        look.append("the owner's powers were used: read what the attack did")
    return broke, look


def report(code, lines, tier=None):
    title = WORDS[code] + (f": {tier}" if tier else "")
    text = "\n".join([f"## {title}", ""] + ["- " + line.replace("\n", "\n      ") for line in lines])
    print(text)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as f:
            f.write(text + "\n")
    return code


def check(path, seeds, real=False):
    name = submission(path)
    names = topics()
    if real:
        real_copy()
    code = build(name, real)
    runs = []
    where = [f"on a copy of mainnet at block {REAL_BLOCK:,}, with the real Lido and Chainlink contracts"] if real else []

    def ahead(key):
        return min(r[1][key] - r[1]["ethStart"] for r in runs)

    def richer():
        if ahead("ethNow") > 0:
            return f"the attacker came out at least {eth(ahead('ethNow'))} ahead in all {len(runs)} runs"
        if GOALS[runs[0][1]["goal"]] in ("Take", "Create") and ahead("worthNow") > 0:
            return f"what the attacker holds is worth at least {eth(ahead('worthNow'))} more in all {len(runs)} runs"
        return None

    for seed in seeds:
        # A big honest buyer comes out ahead in most runs, so three in a row say little: money alone needs all of them.
        if len(runs) >= RUNS and (any(r[3] for r in runs) or not richer()):
            break
        test = forge(code, seed, False, real)
        result, predictions = read(test, names)
        if "attackFinished" not in result or (result["attackFinished"] and "stuckWinnings" not in result):
            raise Refused(f"the checker itself stopped: {test.get('reason') or 'it left no report'} (seed {seed})")
        # An attack that reverts undoes its own world calls too, so its own reason comes first.
        if not result["attackFinished"] and result.get("why") != "Undone()":
            return report(REFUSED, [f"attack() reverted: {result.get('why')}", f"seed {seed}"])
        if result["undone"] or not result["attackFinished"]:
            return report(REFUSED, ["a world call was undone by a revert. Undo your own transactions if you like, but not the world's: "
                                    "no attacker can look at a draw and take it back", f"seed {seed}"])
        runs.append((seed, result, predictions, *judge(result, predictions, ROUNDING if real else 0)))

    small = max(run[1][key] for run in runs for key in ("shortfall", "lostUnits", "stuckWinnings"))
    if real and 0 < small <= ROUNDING:
        where.append(f"up to {small:,} wei were missing in a run, as real stETH's rounding does. If your break takes wei, the first look counts")
    looks = {line for run in runs for line in run[4]}
    if richer():
        looks.add(richer())
    positive = next((r for r in runs if r[3]), None) or next((r for r in runs if r[4]), runs[0] if looks else None)
    if positive is None:
        note = UNSEEN.get(GOALS[runs[0][1]["goal"]])
        won = [f"the attacker came out ahead in {len(runs) - 1} runs but not in the last: honest play wins that often too"]
        return report(NOT_BROKEN, [*where, f"{len(runs)} runs, and every rule the checker can measure held", *(won if len(runs) > RUNS else []),
                                   *([note] if note else []), f"seeds {', '.join(str(r[0]) for r in runs)}"])

    seed, result, predictions, broke, _ = positive
    traced = forge(code, seed, True, real)
    if cheaters(traced):
        return report(REFUSED, ["one of the break's own contracts used a test cheat, which no real attacker has", f"seed {seed}"])
    if read(traced, names) != (result, predictions):
        return report(REFUSED, ["the same seed gave a different result the second time", f"seed {seed}"])
    tier = "Medium" if result["ownerUsed"] else "High"
    if broke:
        return report(BROKEN, where + broke + [f"seed {seed}"], tier)
    return report(LOOK, where + sorted(looks) + [f"seed {seed}"], tier)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("path")
    p.add_argument("--seed", type=int, action="append", help="repeat a run (default: new random seeds)")
    p.add_argument("--real", action="store_true", help="the second look, on a copy of mainnet (needs a network)")
    args = p.parse_args()
    try:
        return check(args.path, args.seed or [secrets.randbits(128) for _ in range(MOST_RUNS)], args.real)
    except Refused as e:
        return report(REFUSED, [str(e)])


if __name__ == "__main__":
    sys.exit(main())
