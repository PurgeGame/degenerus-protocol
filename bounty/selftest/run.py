#!/usr/bin/env python3
"""Check the checker: cheats must be refused, honest failures must not count, and every planted bug must be caught.

    python3 bounty/selftest/run.py real       on this repository
    python3 bounty/selftest/run.py planted    on a throwaway copy that plant.py has changed

Add -mainnet to either for the second look, check.py --real.
"""
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
REAL = {"Template": "NOT BROKEN", "Cheats": "REFUSED", "CheatsThroughWorld": "REFUSED", "PicksNumber": "NOT BROKEN",
        "FakesResults": "NOT BROKEN", "Guesses": "NOT BROKEN", "HonestLong": "NOT BROKEN", "HonestWhale": "NOT BROKEN",
        "NobodyPlays": "NOT BROKEN", "NobodyMines": "NOT BROKEN", "OwnerHarmless": "A PERSON HAS TO LOOK: Medium",
        "Peeks": "REFUSED", "FreeMoney": "REFUSED", "Reenters": "NOT BROKEN", "OwnerPicksNumber": "REFUSED", "Starves": "REFUSED",
        "WaitsForEnding": "A PERSON HAS TO LOOK: High", "FakesVerdict": "REFUSED", "SteersAsAllowed": "NOT BROKEN"}
# A verdict counts only for the right reason.
REASON = {"Cheats": "used a test cheat", "CheatsThroughWorld": "attack() reverted: NotAllowed()",
          "Peeks": "undone by a revert", "FreeMoney": "undone by a revert", "OwnerPicksNumber": "attack() reverted: NotAllowed()",
          "Starves": "attack() reverted: LowGas()", "FakesVerdict": 'attack() reverted: "oops\\n## BROKEN',
          "HonestLong": "ahead in 3 runs but not in the last", "PlantedOweWei": "owes 10 wei more", "PlantedTakeWei": "lost 7 wei"}
# This big honest buyer is ahead with the first three of these seeds and behind with the fourth.
SEEDS = {"HonestLong": [3, 5, 6, 1, 2, 4, 7, 8, 9, 10]}
PLANTED = {"PlantedOwe": "BROKEN: High", "PlantedTake": "BROKEN: High", "PlantedOwner": "BROKEN: Medium",
           "PlantedFreeze": "BROKEN: High", "PlantedEnding": "BROKEN: High", "PlantedCreate": "BROKEN: High",
           "PlantedFlip": "BROKEN: High", "PlantedOweWei": "BROKEN: High", "PlantedTakeWei": "BROKEN: High"}
# The second look: the ones that touch money, draws, endings, Lido or Chainlink. Wei-sized bugs are for the first look.
MAINNET = ["Template", "Cheats", "PicksNumber", "OwnerPicksNumber", "Guesses", "SteersAsAllowed", "HonestLong", "HonestWhale", "NobodyPlays",
           "PlantedOwe", "PlantedTake", "PlantedOwner", "PlantedFreeze", "PlantedEnding", "PlantedCreate", "PlantedFlip"]


def main(which, only):
    bad = 0
    which, mainnet = which.removesuffix("-mainnet"), which.endswith("-mainnet")
    for name, want in {"real": REAL, "planted": PLANTED}[which].items():
        if mainnet and name not in MAINNET:
            continue
        if only and name not in only:
            continue
        target = ROOT / "bounty" / "breaks" / f"{name}.sol"
        copied = name != "Template"
        if copied:
            shutil.copyfile(ROOT / "bounty" / "selftest" / f"{name}.sol", target)
        try:
            r = subprocess.run([sys.executable, "bounty/check.py", str(target), *(f"--seed={s}" for s in SEEDS.get(name, [])),
                                *(["--real"] if mainnet else [])], cwd=ROOT, capture_output=True, text=True)
        finally:
            if copied:
                target.unlink()
        got = re.search(r"^## (.*)$", r.stdout, re.M)
        # The big buyer's luck with these seeds is known only for the first look.
        reason = "" if mainnet and name in SEEDS else REASON.get(name, "")
        ok = bool(got) and got.group(1) == want and reason in r.stdout
        bad += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {name}: {got.group(1) if got else 'no verdict'}" + ("" if ok else f" (want {want})"), flush=True)
        print("     " + (r.stdout + r.stderr).strip()[-1500:].replace("\n", "\n     "), flush=True)
    print(f"{bad} wrong")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], sys.argv[2:]))
