// SPDX-License-Identifier: AGPL-3.0-only
// Source checks on the cold-bust consolation gate and WWXRP stake.
// Protocol settlement/ID credit execution is covered by LootboxOpenGoldens and BoxResolutionIds.

import { expect } from "chai";
import fs from "node:fs";
import path from "node:path";

const MODULE_SOURCE_PATH = path.resolve(
  process.cwd(),
  "contracts/modules/DegenerusGameLootboxModule.sol"
);

describe("LootboxConsolation", function () {
  this.timeout(120_000);

  describe("cold-bust trigger predicate", function () {
    it("[02b] ticket award is a single unconditional `_queueEntries` call (flushed once per entry); the consolation accumulation is `payColdBustConsolation`-gated in the per-roll settle function", function () {
      const source = fs.readFileSync(MODULE_SOURCE_PATH, "utf8");
      // `_flushBoxAcc` queues the accumulated per-level tallies once per entry, for
      // every caller. It walks only the levels `_addBoxTickets` marked as touched, and
      // that helper skips `whole == 0`, so an all-cold-bust entry queues nothing.
      const callLine =
        "_queueEntries(id, currentLevel + uint24(offset), wholeTicketsToEntries(whole), false)";
      const firstIdx = source.indexOf(callLine);
      const secondIdx = source.indexOf(callLine, firstIdx + 1);
      expect(firstIdx, "`_queueEntries(id, currentLevel + uint24(offset), wholeTicketsToEntries(whole), false)` callsite not found").to.be.greaterThan(-1);
      expect(
        secondIdx,
        "`_queueEntries(id, currentLevel + uint24(offset), wholeTicketsToEntries(whole), false)` must appear at exactly one source site (sentinel-branch duplication retired)"
      ).to.equal(-1);
      expect(
        source.indexOf("function _flushBoxAcc("),
        "`_flushBoxAcc` must exist"
      ).to.be.greaterThan(-1);
      // Separately: the consolation ACCUMULATION (not the flush) is
      // `payColdBustConsolation`-gated inside `_settleLootboxRoll` — a caller that
      // passes false never adds a consolation to `acc.wwxrp`.
      const accLine = "acc.wwxrp += _boxWwxrpStake(rollAmount);";
      const accIdx = source.indexOf(accLine);
      expect(accIdx, "`acc.wwxrp += _boxWwxrpStake(rollAmount);` callsite not found").to.be.greaterThan(-1);
      const gateWindow = source.slice(Math.max(0, accIdx - 600), accIdx);
      expect(
        gateWindow.includes("if (payColdBustConsolation && whole == 0)"),
        "consolation gate `if (payColdBustConsolation && whole == 0)` must precede the accumulation"
      ).to.equal(true);
      const flushLine = "if (acc.wwxrp != 0) wwxrp.creditPrize(id, acc.wwxrp);";
      expect(
        source.includes(flushLine),
        "the per-entry WWXRP flush site must exist"
      ).to.equal(true);
    });

    it("[02c] ticket-path-not-selected case: when `scaledWholeTickets == 0` the outer `if (scaledWholeTickets != 0)` guard skips the Bernoulli collapse + ticket accumulation + consolation accumulation", function () {
      const source = fs.readFileSync(MODULE_SOURCE_PATH, "utf8");
      // The outer `if (scaledWholeTickets != 0)` guard in `_settleLootboxRoll` wraps
      // the Bernoulli collapse, the per-level ticket accumulation (`acc.tickets[...]`)
      // and the consolation accumulation (`acc.wwxrp += ...`). The `_queueEntries`
      // flush is in `_flushBoxAcc`, which walks only touched levels; a zero scaled
      // count never reaches `_addBoxTickets`, so it marks none.
      const outerGuard = source.indexOf("if (scaledWholeTickets != 0)");
      expect(outerGuard).to.be.greaterThan(-1);
      const guardWindow = source.slice(outerGuard, outerGuard + 3000);
      const consolationGate = guardWindow.indexOf("if (payColdBustConsolation && whole == 0)");
      expect(
        consolationGate,
        "consolation gate must sit inside the outer `scaledWholeTickets != 0` guard"
      ).to.be.greaterThan(-1);
      const accLine = guardWindow.indexOf(
        "acc.wwxrp += _boxWwxrpStake(rollAmount);",
        consolationGate
      );
      expect(
        accLine,
        "consolation accumulation must sit inside the outer guard, after its own gate"
      ).to.be.greaterThan(consolationGate);
      // The `_flushBoxAcc` queue call must exist, but is intentionally NOT
      // inside this guard — it lives in a different function, driven by the
      // touched-level mask.
      expect(
        source.includes("_queueEntries(id, currentLevel + uint24(offset), wholeTicketsToEntries(whole), false)"),
        "the per-entry `_queueEntries` flush callsite must exist"
      ).to.equal(true);
    });

    it("[02d] WWXRP spins retain fractional stake; cold-bust consolation uses the whole-token helper", function () {
      const source = fs.readFileSync(MODULE_SOURCE_PATH, "utf8");
      // Both WWXRP magnitudes derive from the same helper, so they are equal by
      // construction at equal roll value. The spin sits in `_resolveLootboxRoll`
      // (param `amount`); the consolation sits in `_settleLootboxRoll` (param
      // `rollAmount`) — each passes the roll amount its own frame carries.
      expect(
        /_callWwxrpSpin\(\s*id,\s*_boxWwxrpSpinStake\(amount\)/.test(source),
        "the standard WWXRP win must stake `_boxWwxrpStake(amount)` via `_callWwxrpSpin`"
      ).to.equal(true);
      expect(
        source.includes("acc.wwxrp += _boxWwxrpStake(rollAmount);"),
        "the cold-bust consolation must accumulate `_boxWwxrpStake(rollAmount)`"
      ).to.equal(true);
      // Neither site may re-introduce a flat magnitude that ignores box size.
      expect(
        /_callWwxrpSpin\(\s*id,\s*LOOTBOX_WWXRP_PRIZE\b/.test(source),
        "the WWXRP spin must not stake a flat constant"
      ).to.equal(false);
    });

    it("[02e] of the three `_resolveLootboxCommon` callers, only `resolveLootboxDirect` passes `payColdBustConsolation = false`", function () {
      const source = fs.readFileSync(MODULE_SOURCE_PATH, "utf8");
      // The flag is the argument after `seed`; the lookbehind skips the declaration.
      const flags = [
        ...source.matchAll(/(?<!function )_resolveLootboxCommon\([\s\S]*?\bseed,\s*(\w+)/g),
      ].map((m) => m[1]);
      // Source order: `_rollBoxes`, the direct open, the AFKing box.
      expect(flags).to.deep.equal(["true", "false", "true"]);
      expect(
        /_resolveLootboxCommon\(\s*id,\s*0,[^;]*\bseed,\s*false,/.test(
          source.slice(
            source.indexOf("function _localboxResolveLootboxDirect("),
            source.indexOf("function resolveRedemptionLootbox(")
          )
        ),
        "the direct open must be the silent caller"
      ).to.equal(true);
    });
  });

  describe("magnitude assertion (`_boxWwxrpStake`: 500 WWXRP per ETH, floored at one whole token)", function () {
    it("[03c] production module declares the ratio and the floor, and the helper applies both", function () {
      const source = fs.readFileSync(MODULE_SOURCE_PATH, "utf8");
      expect(
        source.match(/uint256 private constant LOOTBOX_WWXRP_PRIZE\s*=\s*1;/),
        "LOOTBOX_WWXRP_PRIZE = 1 declaration missing"
      ).to.not.be.null;
      expect(
        source.match(/uint256 private constant LOOTBOX_WWXRP_PER_ETH\s*=\s*500;/),
        "LOOTBOX_WWXRP_PER_ETH = 500 declaration missing"
      ).to.not.be.null;
      expect(source.includes("return _boxWwxrpSpinStake(amount) / TOKEN_MATH_SCALE;")).to.equal(true);
      // The helper must both scale and floor — dropping either half is the drift
      // this catches (an unfloored stake changes the smallest boxes' token payouts).
      expect(
        source.includes("stake = amount * LOOTBOX_WWXRP_PER_ETH;"),
        "`_boxWwxrpStake` must scale by LOOTBOX_WWXRP_PER_ETH"
      ).to.equal(true);
      expect(
        source.includes("if (stake < LOOTBOX_WWXRP_PRIZE * TOKEN_MATH_SCALE) stake = LOOTBOX_WWXRP_PRIZE * TOKEN_MATH_SCALE;"),
        "`_boxWwxrpStake` must floor at LOOTBOX_WWXRP_PRIZE"
      ).to.equal(true);
    });
  });
});
