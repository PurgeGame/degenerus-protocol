// SPDX-License-Identifier: AGPL-3.0-only
//
// LootboxWholeTicket.test.js — whole-ticket Bernoulli collapse in the lootbox ticket-queue path
//
// `_settleLootboxRoll` collapses a roll's scaled ticket count to whole tickets:
// `whole = scaled / 100`, plus one when
// `uint32(rollSeed >> 224) % uint32(QTY_SCALE) < scaled % 100`. Every box path reads that
// slice, `resolveLootboxDirect` included; `payColdBustConsolation` gates only the WWXRP
// consolation paid on `whole == 0`. Whole tickets accumulate per level and
// `_flushBoxAcc` queues them once per level. `LootBoxOpened` carries the scaled
// pre-collapse count.
//
// This file makes source-level structural checks on the module; real box opens are pinned
// in test/fuzz/LootboxOpenGoldens.t.sol.

import { expect } from "chai";
import fs from "node:fs";
import path from "node:path";
import { extractBody } from "../helpers/sourceBody.js";

const MODULE_SOURCE_PATH = path.resolve(
  process.cwd(),
  "contracts/modules/DegenerusGameLootboxModule.sol"
);

// `_settleLootboxRoll` holds the per-roll ticket, FLIP, emit and consolation logic.
function extractSettleBody(source) {
  return extractBody(source, "function _settleLootboxRoll(");
}

describe("LootboxWholeTicket", function () {
  this.timeout(180_000);

  describe("production source contains the canonical Bernoulli instruction sequence", function () {
    it("contracts/modules/DegenerusGameLootboxModule.sol contains the exact uint32(rollSeed >> 224) % uint32(QTY_SCALE) Bernoulli pattern", function () {
      const source = fs.readFileSync(MODULE_SOURCE_PATH, "utf8");

      // Ticket-queue-path Bernoulli gate.
      const bernoulliPattern =
        /\(uint32\(rollSeed >> 224\)\s*%\s*uint32\(QTY_SCALE\)\)\s*<\s*frac/;
      expect(
        source.match(bernoulliPattern),
        "the Bernoulli round-up gate changed"
      ).to.not.be.null;

      // The scaled count is read straight from this roll's `scaledWholeTickets` local
      // into the `whole` local — `scaledWholeTickets` itself is never reassigned by
      // the collapse, so it stays the scaled value for the `LootBoxOpened` emit.
      expect(
        /uint32 whole = scaledWholeTickets \/ uint32\(QTY_SCALE\);/.test(source),
        "`whole = scaledWholeTickets / uint32(QTY_SCALE)` derivation missing"
      ).to.equal(true);
      expect(
        /uint32 frac = scaledWholeTickets % uint32\(QTY_SCALE\);/.test(source),
        "`frac = scaledWholeTickets % uint32(QTY_SCALE)` derivation missing"
      ).to.equal(true);

      // Structural invariants:
      //   (a) `rollSeed >> 224` appears exactly once (one source site, run once per roll).
      //   (b) The Bernoulli slice sits inside the outer `if (scaledWholeTickets != 0)`
      //       guard, so a zero scaled count consumes no slice.
      const sliceMatches = [...source.matchAll(/uint32\(rollSeed >> 224\)/g)];
      expect(
        sliceMatches.length,
        "Bernoulli slice must appear exactly once (single source site, no duplication)"
      ).to.equal(1);
      const sliceLineIdx = sliceMatches[0].index;
      const preamble = source.slice(0, sliceLineIdx);
      // Outer-guard ancestor: `if (scaledWholeTickets != 0)` precedes the slice.
      const outerGuardIdx = preamble.lastIndexOf("if (scaledWholeTickets != 0)");
      expect(
        outerGuardIdx,
        "Bernoulli slice not gated by outer `if (futureTickets != 0)` guard"
      ).to.be.greaterThan(-1);
    });
  });

  describe("bits[224..255] single consumer and collapse ordering", function () {
    it("[03-static] the per-roll ticket-queue path consumes `rollSeed >> 224` at one source site, before the ticket accumulation", function () {
      const source = fs.readFileSync(MODULE_SOURCE_PATH, "utf8");
      // The slice itself appears at exactly one source site.
      const sliceMatches = (source.match(/rollSeed >> 224/g) || []).length;
      expect(
        sliceMatches,
        "bits[224..255] must appear at exactly one source site"
      ).to.equal(1);
      // This roll's ticket accumulation (through `_addBoxTickets`, which the
      // touched-lane flush reads) sits after the slice within `_settleLootboxRoll`:
      // collapse precedes accumulation.
      const accLine = "_addBoxTickets(acc, rollLevel - currentLevel, whole)";
      const accIdx = source.indexOf(accLine);
      const sliceIdx = source.indexOf("rollSeed >> 224");
      expect(accIdx, "ticket accumulation site not found").to.be.greaterThan(-1);
      expect(
        accIdx,
        "the ticket accumulation must come after the Bernoulli slice"
      ).to.be.greaterThan(sliceIdx);
    });
  });

  describe("`EntriesQueued` (not `EntriesQueuedScaled`) on the unified ticket-queue path", function () {
    it("`_queueEntriesScaled` does not appear in LootboxModule", function () {
      const source = fs.readFileSync(MODULE_SOURCE_PATH, "utf8");
      expect(
        source.includes("_queueEntriesScaled"),
        "`_queueEntriesScaled` must not appear in LootboxModule"
      ).to.equal(false);
    });
  });

  describe("`LootBoxOpened.futureTickets` scaled-preservation", function () {
    it("[05b] the Bernoulli collapse never reassigns this roll's `scaledWholeTickets` — it stays the scaled value the `LootBoxOpened` emit consumes", function () {
      const source = fs.readFileSync(MODULE_SOURCE_PATH, "utf8");
      const body = extractSettleBody(source);
      expect(body, "_settleLootboxRoll body not found").to.not.equal(null);
      // Within `_settleLootboxRoll`, `scaledWholeTickets` is sourced by the
      // `_resolveLootboxRoll` destructure (`uint32 scaledWholeTickets`) and then
      // reassigned at most once by the distress-mode bonus (a saturating cap of
      // `scaledWholeTickets + bonus` at the uint32 ceiling), still a scaled value,
      // applied BEFORE the Bernoulli collapse. The collapse derives the separate
      // `whole` local and must NEVER write back to `scaledWholeTickets`.
      const assignMatches = [...body.matchAll(/scaledWholeTickets\s*=[^=]/g)];
      expect(
        assignMatches.length,
        `_settleLootboxRoll assigns scaledWholeTickets ${assignMatches.length} times (expected 1: the scaled distress bonus; the initial value comes from the destructure)`
      ).to.equal(1);
      // The scaled count is produced by the `_resolveLootboxRoll` destructure.
      expect(
        /\(\s*uint256 flipOut\s*,\s*uint32 scaledWholeTickets\s*,/.test(body),
        "scaledWholeTickets must be the scaled roll result from the `_resolveLootboxRoll` destructure"
      ).to.equal(true);
      // The distress-bonus reassignment stays a scaled value — a saturating cap of
      // `scaledWholeTickets + bonus` at the uint32 ceiling (not a modular wrap).
      expect(
        body.includes("uint256 boosted = uint256(scaledWholeTickets) + bonus;") &&
          body.includes(
            "scaledWholeTickets = boosted > type(uint32).max ? type(uint32).max : uint32(boosted);"
          ),
        "the scaledWholeTickets distress-bonus reassignment must stay a scaled value (saturating cap of scaledWholeTickets + bonus)"
      ).to.equal(true);
      // The collapse writes only `whole` — never `scaledWholeTickets`.
      const collapseIdx = body.indexOf(
        "uint32 whole = scaledWholeTickets / uint32(QTY_SCALE);"
      );
      expect(collapseIdx, "Bernoulli collapse not found").to.be.greaterThan(-1);
      const collapseRegion = body.slice(collapseIdx);
      expect(
        /scaledWholeTickets\s*=[^=]/.test(collapseRegion),
        "the Bernoulli collapse must not reassign this roll's `scaledWholeTickets`"
      ).to.equal(false);
    });
  });

  describe("field-consistency invariants for the unified ticket-queue path", function () {
    it("[07b] the `LootBoxOpened` emit threads the `index` parameter into the `lootboxIndex` slot", function () {
      const source = fs.readFileSync(MODULE_SOURCE_PATH, "utf8");
      // The per-roll 7-arg emit signature is
      // `(player, index, fullAmount, rollLevel, scaledWholeTickets, flipAmount,
      //   roundedUp)` (the `day` arg was dropped in 4cb9ccbf).
      expect(
        /emit LootBoxOpened\(\s*id,\s*index,\s*fullAmount,\s*rollLevel,\s*scaledWholeTickets,\s*flipAmount,\s*roundedUp\s*\)/.test(
          source
        ),
        "LootBoxOpened emit must thread (player, index, fullAmount, rollLevel, scaledWholeTickets, flipAmount, roundedUp)"
      ).to.equal(true);

      // `_resolveLootboxCommon` signature still carries `uint48 index` (it
      // threads index through to `_settleLootboxRoll`), and the helper that
      // emits (`_settleLootboxRoll`) also carries `uint48 index`.
      const commonSig = /function _resolveLootboxCommon\([\s\S]*?uint48 index/;
      expect(
        source.match(commonSig),
        "_resolveLootboxCommon signature missing `uint48 index` parameter"
      ).to.not.be.null;
      const settleSig = /function _settleLootboxRoll\([\s\S]*?uint48 index/;
      expect(
        source.match(settleSig),
        "_settleLootboxRoll signature missing `uint48 index` parameter"
      ).to.not.be.null;
    });

    it("[07d] the consolation accumulation is the single accrual site inside the `payColdBustConsolation` gate, flushed at one site", function () {
      const source = fs.readFileSync(MODULE_SOURCE_PATH, "utf8");
      const mintPrizeCount = (source.match(
        /acc\.wwxrp \+= _boxWwxrpStake\(rollAmount\);/g
      ) || []).length;
      expect(
        mintPrizeCount,
        "the cold-bust WWXRP accumulation must be single-site"
      ).to.equal(1);
      const gateIdx = source.indexOf("if (payColdBustConsolation && whole == 0)");
      const mintPrizeIdx = source.indexOf(
        "acc.wwxrp += _boxWwxrpStake(rollAmount);"
      );
      expect(gateIdx).to.be.greaterThan(-1);
      expect(mintPrizeIdx).to.be.greaterThan(gateIdx);
      const flushCount = (source.match(
        /if \(acc\.wwxrp != 0\) wwxrp\.creditPrize\(id, acc\.wwxrp\);/g
      ) || []).length;
      expect(flushCount, "the per-entry WWXRP flush must be single-site").to.equal(1);
    });
  });
});
