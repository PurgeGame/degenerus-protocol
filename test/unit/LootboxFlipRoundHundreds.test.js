// SPDX-License-Identifier: AGPL-3.0-only
//
// LootboxFlipRoundHundreds.test.js — threshold-gated 100-FLIP collapse on both lootbox
// FLIP award sites: `_settleLootboxRoll` (LootboxModule) and the FLIP branch of
// `_degenesisOutcome` (DegenesisModule).
//
// Source-level checks of two properties:
//   - the `> FLIP_ROUND_THRESHOLD` gate is present at both sites: a minimum box pays about
//     18 FLIP, which an ungated 100-FLIP granule would round to nothing;
//   - the rounding entropy is a domain-separated hash of the roll's own committed seed, not
//     a bit-slice of an allocated window.
//
// The EV-neutrality of the primitive is covered by test/stat/FlipRoundHundredsEv.test.js
// against `FlipRoundBernoulliTester`.

import { expect } from "chai";
import fs from "node:fs";
import path from "node:path";
import { bodyOf } from "../helpers/sourceBody.js";

const MODULE_SOURCE_PATH = path.resolve(
  process.cwd(),
  "contracts/modules/DegenerusGameLootboxModule.sol"
);
const DEGENESIS_SOURCE_PATH = path.resolve(
  process.cwd(),
  "contracts/modules/DegenerusGameDegenesisModule.sol"
);

// Every structural pattern below is `\s*`-tolerant between tokens, so a formatter
// breaking a ternary across lines does not invalidate the proof.
const loadBody = (signature, file = MODULE_SOURCE_PATH) => bodyOf(file, signature);

describe("LootboxFlipRoundHundreds — threshold-gated 100-FLIP collapse (§3c)", function () {
  this.timeout(30_000);

  describe("SITE 5 — `_settleLootboxRoll` collapses this roll's `flipOut` into `flipAmount`", function () {
    const SIG = "function _settleLootboxRoll(";

    it("[01a] `flipAmount` is the threshold-gated collapse of `flipOut`, keyed on this roll's own seed", function () {
      const body = loadBody(SIG);
      expect(
        /uint256\s+flipAmount\s*=\s*flipOut\s*>\s*FlipRoundLib\.FLIP_ROUND_THRESHOLD/.test(
          body
        ),
        "`flipAmount` must be gated on `flipOut > FlipRoundLib.FLIP_ROUND_THRESHOLD`"
      ).to.equal(true);
      expect(
        /FlipRoundLib\.roundFlipToHundreds\(\s*flipOut\s*,\s*EntropyLib\.hash2\(\s*RngTags\.BOX_ROUND\s*,\s*rollSeed\s*\)\s*\)/.test(
          body
        ),
        "the collapse must key on `EntropyLib.hash2(RngTags.BOX_ROUND, rollSeed)` — a domain-separated hash, not a bit-slice"
      ).to.equal(true);
      expect(
        /:\s*flipOut\s*;/.test(body),
        "at or below the threshold `flipOut` must pass through unrounded (FLIP has 0 decimals)"
      ).to.equal(true);
    });



    it("[01c] index-ordering: the collapse precedes the per-roll accumulation; the `!= 0` guard + `creditFlip_g317` flush once per entry", function () {
      // `_settleLootboxRoll` accumulates `acc.flip += flipAmount;` unconditionally;
      // `_flushBoxAcc` holds the `!= 0` guard and the `coinflip.creditFlip_g317` call,
      // so the entry's total is credited once.
      const body = loadBody(SIG);
      const collapseIdx = body.search(/uint256\s+flipAmount\s*=\s*flipOut\s*>/);
      const accIdx = body.indexOf("acc.flip += flipAmount;");

      expect(collapseIdx, "`flipAmount` collapse not found").to.be.greaterThan(
        -1
      );
      expect(
        accIdx,
        "`acc.flip += flipAmount;` accumulation not found"
      ).to.be.greaterThan(-1);
      expect(
        collapseIdx,
        "the collapse must precede the per-roll accumulation"
      ).to.be.lessThan(accIdx);

      const source = fs.readFileSync(MODULE_SOURCE_PATH, "utf8");
      const flushLine = "if (acc.flip != 0) coinflip.creditFlip_g317(id, acc.flip);";
      expect(
        source.includes(flushLine),
        "the per-entry `if (acc.flip != 0) coinflip.creditFlip_g317(id, acc.flip);` flush not found"
      ).to.equal(true);
    });

    it("[01d] the collapse is derived ONCE from this roll's raw `flipOut` — per-roll, no cross-roll accumulator", function () {
      const body = loadBody(SIG);
      const assignments = (
        body.match(/uint256\s+flipAmount\s*=/g) || []
      ).length;
      expect(
        assignments,
        "`flipAmount` must be assigned exactly once, from this roll's own `flipOut`"
      ).to.equal(1);
      const collapses = (
        body.match(/FlipRoundLib\.roundFlipToHundreds\(/g) || []
      ).length;
      expect(
        collapses,
        "the collapse must be applied exactly once per roll"
      ).to.equal(1);
    });

    it("[01e] `LootBoxOpened` carries the post-collapse `flipAmount` as its 6th positional arg", function () {
      const body = loadBody(SIG);
      const emitMatch = body.match(/emit LootBoxOpened\(([\s\S]*?)\);/);
      expect(emitMatch, "`LootBoxOpened` emit not found").to.not.equal(null);
      const args = emitMatch[1].split(",").map((a) => a.trim());
      expect(args[5]).to.equal(
        "flipAmount",
        "the 6th `LootBoxOpened` arg must be the post-collapse `flipAmount` — the figure the player receives"
      );
      // No pre-collapse snapshot may be smuggled in alongside it.
      expect(
        /uint256\s+flipPre\b|uint256\s+rawFlip\b/.test(body),
        "no pre-collapse `flip*` snapshot may be introduced between the collapse and the emit"
      ).to.equal(false);
    });
  });

  describe("SITE 4 — `_degenesisOutcome` collapses the Degenesis FLIP branch", function () {
    const SIG = "function _degenesisOutcome(";
    const load = () => loadBody(SIG, DEGENESIS_SOURCE_PATH);

    it("[02a] the FLIP branch applies the same threshold-gated collapse, keyed on the order `seed`", function () {
      const body = load();
      expect(
        /flipOut\s*=\s*flipOut\s*>\s*FlipRoundLib\.FLIP_ROUND_THRESHOLD/.test(
          body
        ),
        "the Degenesis FLIP branch must gate on `flipOut > FlipRoundLib.FLIP_ROUND_THRESHOLD`"
      ).to.equal(true);
      expect(
        /\?\s*FlipRoundLib\.roundFlipToHundreds\(\s*flipOut\s*,\s*EntropyLib\.hash2\(\s*RngTags\.DEGENESIS_ROUND\s*,\s*seed\s*\)\s*\)/.test(
          body
        ),
        "the collapse must key on `EntropyLib.hash2(RngTags.DEGENESIS_ROUND, seed)` — the order's own committed seed"
      ).to.equal(true);
      expect(
        /:\s*flipOut\s*;/.test(body),
        "at or below the threshold `flipOut` must pass through unrounded (FLIP has 0 decimals)"
      ).to.equal(true);
    });

    it("[02c] index-ordering: the collapse precedes the zero-award WWXRP fallback, the pass denomination and the `o.flip` assignment", function () {
      const body = load();
      const collapseIdx = body.search(
        /flipOut\s*=\s*flipOut\s*>\s*FlipRoundLib\.FLIP_ROUND_THRESHOLD/
      );
      const zeroIdx = body.search(/if\s*\(\s*flipOut\s*==\s*0\s*\)/);
      const passIdx = body.indexOf("passCount");
      const assignIdx = body.search(/o\.flip\s*=\s*flipOut\s*;/);

      expect(collapseIdx, "the Degenesis collapse not found").to.be.greaterThan(-1);
      expect(zeroIdx, "`if (flipOut == 0)` fallback not found").to.be.greaterThan(-1);
      expect(passIdx, "pass denomination not found").to.be.greaterThan(-1);
      expect(assignIdx, "`o.flip = flipOut` not found").to.be.greaterThan(-1);

      expect(
        collapseIdx,
        "the collapse must precede the zero-award fallback"
      ).to.be.lessThan(zeroIdx);
      expect(
        zeroIdx,
        "the zero-award fallback must precede the pass denomination"
      ).to.be.lessThan(passIdx);
      expect(
        passIdx,
        "the pass denomination must precede the recorded `o.flip` award"
      ).to.be.lessThan(assignIdx);
    });
  });
});
