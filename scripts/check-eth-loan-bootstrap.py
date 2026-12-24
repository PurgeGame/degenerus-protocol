#!/usr/bin/env python3
"""Finite model of immediate borrowing against a newly bought whale-pass award.

This is NOT a model of the pass's bundled rewards or lifetime economic return.
It grants the strongest discount for free and ignores lender/eligibility limits,
so the modeled principal is an upper bound for this isolated ticket strategy.
Production helper parity is tested separately in EthLoanBootstrap.t.sol.
"""
import argparse
from fractions import Fraction
import hashlib
import json
from pathlib import Path

ETHER = 10**18
SOURCES = (
    "contracts/storage/DegenerusGameStorage.sol",
    "contracts/modules/DegenerusGameMintStreakUtils.sol",
    "contracts/modules/DegenerusGameWhaleModule.sol",
    "contracts/libraries/PriceLookupLib.sol",
)
# Current model inputs. The archived proof manifest retains its historical identity.
# Reviewed 2026-10-29: loan credit retains custody and LOAN_LATE_WINDOW only restricts
# eligibility; collateral rates, ticket awards and this principal upper bound are unchanged.
# Reviewed 2026-11-01: player-created child accounts removed (one-link ownership, no loan
# family field or child cap); loan quote, rates, prices and whale-pass awards are unchanged.
# Reviewed 2026-11-01: Storage and WhaleModule refund comment text only; the loan model is unaffected.
# Reviewed 2026-11-04: Storage VRF native funding minimum and WhaleModule empty-revert error only;
# the loan model is unaffected.
# Reviewed 2026-11-08: WhaleModule refuses a lazy pass over an active whale pass and Storage's
# lazy activation always records the lazy type; whale-pass awards, loan rates and prices are
# unchanged, so the loan model is unaffected.
# Reviewed 2026-11-20: MintStreakUtils clears a pass's fields once the game level has passed its
# last level instead of at the first ticket for a later level; whale-pass awards, loan rates and
# prices are unchanged, so the loan model is unaffected.
# Reviewed 2026-11-20: WhaleModule counts the prepaid AFKing draw of a whale or lazy pass purchase
# in the fresh-rate affiliate basis, and whale, lazy and deity pass purchases clear a curse; pass
# prices, whale-pass awards and loan rates are unchanged, so the loan model is unaffected.
# Reviewed 2026-11-20: Storage, MintStreakUtils and WhaleModule comment and NatSpec text only (the
# sources are token-identical once comments are stripped); the loan model is unaffected.
# Reviewed 2026-12-03: Storage's pass streak front-load continues a mint streak only while it is
# alive at the routed ticket level and no longer takes the start level (one WhaleModule call site
# follows); whale-pass awards, loan rates and prices are unchanged, so the loan model is unaffected.
# Reviewed 2026-12-04: Storage routes buys from the request that ends a purchase phase to the
# promoted level (active = pass start - 1, which the model already enumerates); MintStreakUtils
# NatSpec only. Loan rates, prices and whale-pass awards are unchanged, so the model is unaffected.
# Reviewed 2026-12-05: WhaleModule refuses a lazy pass at a century level from the request that
# promotes the level until its jackpots have ended (gate condition and NatSpec only); whale-pass
# awards, loan rates and prices are unchanged, so the loan model is unaffected.
# Reviewed 2026-12-05: Storage and WhaleModule comment and NatSpec text only (the sources are
# token-identical once comments are stripped); the loan model is unaffected.
# Reviewed 2026-12-06: Storage NatSpec only (_dailyRequestMayEndPhase); the loan model is unaffected.
# Reviewed 2026-12-06: Storage replaces the distress yes/no with `_distressNeed` (the ETH the level on sale
# still needs, read only by the direct lootbox purchase split) and rewords the box-entry distress bit; loan
# quote, rates, prices and whale-pass awards are unchanged, so the loan model is unaffected.
# Reviewed 2026-12-06: Storage's pass front-load counts each covered level once in the level count and
# mint streak (`_withPassFrontLoad`), and the whale purchase writes its pass stats through the shared
# `_applyWhalePassStats`; mintPacked_ statistics only, so loan quote, rates, prices and whale-pass
# awards are unchanged and the loan model is unaffected.
# Reviewed 2026-12-06 (second edit): Storage changes three comments only (the pass front-load's order
# wording, the far-future activation note and the early-ticket-level note); no code line differs, so
# the loan model is unaffected.
# Reviewed 2026-12-17: Storage's `_appendBoxEntry` appends nothing to a full box write buffer (count
# 2^32 - 1; a purchase order reverts, a pass cover box is skipped) and adds the BOX_QUEUE_FULL
# constant; loan quote, rates, prices and whale-pass awards are unchanged, so the loan model is
# unaffected.
# Reviewed 2026-12-22: Storage and MintStreakUtils comment and NatSpec text only (the sources are
# token-identical once comments are stripped); the loan model is unaffected.
# Reviewed 2026-12-23: WhaleModule changes only how a lazy pass's price is shared between the next and
# future pools (30/70 at level 0, 10/90 later); loan quote, rates, prices and whale-pass awards are
# unchanged, so the loan model is unaffected.
# Reviewed 2026-12-24: Storage's purchase timeout counts the pending credit of a frozen pool, like
# `_distressNeed` (shared helper `_nextPoolWithPending`); loan quote, rates, prices and whale-pass
# awards are unchanged, so the loan model is unaffected.
SOURCE_SHA256 = {
    "contracts/storage/DegenerusGameStorage.sol": "d473ef3190d372b2ef0f9b89c195d7f97d92d81d788be99f7f8c446488e49c44",
    "contracts/modules/DegenerusGameMintStreakUtils.sol": "e836d5b58d3b56abe434f039a4b253b99f45270cc06c481cd053008fdf1fdd22",
    "contracts/modules/DegenerusGameWhaleModule.sol": "cc3546ffaacf14fcd7614c85393a8712e8e2a0f37147fba2208ef55f43fbc3d3",
    "contracts/libraries/PriceLookupLib.sol": "cbec28472ed02519f3bce1e3ffc809eb9a4cab87311c37a016dc7390c92d9a46",
}


def price(level):
    if level < 5:
        return ETHER // 100
    if level < 10:
        return ETHER // 50
    r = level % 100
    cents = 24 if r == 0 else 4 if r < 30 else 8 if r < 60 else 12 if r < 90 else 16
    return ETHER * cents // 100


def rate(distance):
    assert 2 <= distance <= 100
    if distance <= 20:
        return 1000 - (distance - 2) * 500 // 18
    return 500 - (distance - 20) * 300 // 80


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--pins", type=Path)
    parser.add_argument("--json-output", type=Path)
    args = parser.parse_args()
    pins = json.loads(args.pins.read_text()) if args.pins else SOURCE_SHA256
    for name in SOURCES:
        actual = hashlib.sha256((args.root / name).read_bytes()).hexdigest()
        if pins.get(name) != actual:
            raise SystemExit(f"Source changed; review model before updating pins: {name}")

    best = Fraction(0)
    witness = None
    cases = 0
    # Starts 1..9 cover the intro. Starts 10..109 cover each repeating price
    # position once. A later due level only removes nonnegative collateral.
    # At the uint24 boundary an ordinary 100-level purchase reverts; excluding
    # truncated collateral could only reduce this upper bound.
    for start in range(1, 110):
        bonus = max(0, 10 - start)
        for active in (start, start - 1):
            early = base = odd = 0
            for target in range(start + 2, start + 100):
                value = price(target) * rate(target - active)
                # Makes the aggregate quantity decomposition exact despite floors.
                assert value % 10_000 == 0
                unit = value // 10_000
                if target < 10:
                    early += 5 * unit
                else:
                    base += unit
                    if (target - start - bonus) % 2 == 0:
                        odd += unit
            for quantity in range(1, 1001):
                award = quantity + quantity // 5
                principal = award * early + (award // 2) * base + (award % 2) * odd
                unit_cost = 24 * ETHER // 10 if start <= 4 else 4 * ETHER
                cost = unit_cost * (100 * quantity - 35) // 100
                ratio = Fraction(principal, cost)
                cases += 1
                assert principal < cost
                if ratio > best:
                    best = ratio
                    witness = dict(pass_level=start, active_level=active, quantity=quantity,
                                   awarded_quantity=award, principal_wei=principal, cost_wei=cost)
    assert cases == 218_000
    assert best == Fraction(8207, 62400)
    result = dict(status="PASS", cases=cases, max_ratio=str(best),
                  max_percent=float(best * 100), witness=witness,
                  scope="new whale-pass ticket award; immediate borrow; excludes bundled rewards and later outcomes",
                  source_hashes={name: pins[name] for name in SOURCES})
    output = json.dumps(result, indent=2) + "\n"
    if args.json_output:
        args.json_output.write_text(output)
    print(output, end="")


if __name__ == "__main__":
    main()
