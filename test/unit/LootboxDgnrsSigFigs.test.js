// SPDX-License-Identifier: AGPL-3.0-only
//
// LootboxDgnrsSigFigs.test.js — three-significant-figure floor on the lootbox DGNRS leg
// (`_lootboxDgnrsReward`, via contracts/libraries/SigFigLib.sol).
//
// Source-level checks:
//   - the primitive is a pure truncate that takes no entropy;
//   - the floor runs BEFORE the `dgnrsAmount > poolBalance` clamp, since flooring the
//     clamped figure would leave dust unpayable at the bottom of the pool;
//   - the AdvanceModule affiliate-pool DGNRS reward is not floored.

import { expect } from "chai";
import fs from "node:fs";
import path from "node:path";
import { bodyOf, stripLineComments } from "../helpers/sourceBody.js";

const SRC = (rel) => path.resolve(process.cwd(), rel);
const LOOTBOX = SRC("contracts/modules/DegenerusGameLootboxModule.sol");
const ADVANCE = SRC("contracts/modules/DegenerusGameAdvanceModule.sol");
const LIB = SRC("contracts/libraries/SigFigLib.sol");

describe("LootboxDgnrsSigFigs — 3-significant-figure collapse on the lootbox DGNRS leg", function () {
  this.timeout(30_000);

  describe("The primitive", function () {
    it("[00a] `SigFigLib.floorToThreeSigFigs` is a pure floor with no entropy parameter", function () {
      const source = fs.readFileSync(LIB, "utf8");
      const declStart = source.indexOf("function floorToThreeSigFigs");
      expect(declStart, "`floorToThreeSigFigs` not found").to.be.greaterThan(-1);
      const decl = source.slice(declStart, source.indexOf("{", declStart));
      expect(
        /\bpure\b/.test(decl),
        "the primitive must be `pure`"
      ).to.equal(true);
      expect(
        /entropy|seed|random/i.test(decl),
        "the collapse must take NO entropy — it is a deterministic truncate"
      ).to.equal(false);
      expect(
        /\(\s*uint256\s+amount\s*\)/.test(decl),
        "the primitive must take exactly one argument"
      ).to.equal(true);
    });
  });

  describe("Site structure", function () {
    it("[01b] site B `_lootboxDgnrsReward` collapses BEFORE the pool clamp", function () {
      const body = bodyOf(LOOTBOX, "function _lootboxDgnrsReward(");
      const collapseIdx = body.indexOf("SigFigLib.floorToThreeSigFigs(");
      const clampIdx = body.search(
        /if\s*\(\s*dgnrsAmount\s*>\s*poolBalance\s*\)/
      );
      expect(collapseIdx, "the collapse not found").to.be.greaterThan(-1);
      expect(clampIdx, "the `> poolBalance` clamp not found").to.be.greaterThan(
        -1
      );
      expect(
        collapseIdx,
        "the collapse must precede the pool clamp — collapsing the CLAMPED figure would truncate the pool balance itself and strand dust at the bottom of the pool forever"
      ).to.be.lessThan(clampIdx);
    });
  });

  describe("Negative gate: the affiliate DGNRS path stays ragged (owner-ruled out of scope)", function () {
    it("[03a] the AdvanceModule affiliate-pool DGNRS reward is NOT collapsed", function () {
      const source = stripLineComments(fs.readFileSync(ADVANCE, "utf8"));
      expect(
        /dgnrsReward\s*=\s*\(\s*poolBalance\s*\*\s*AFFILIATE_POOL_REWARD_BPS\s*\)/.test(
          source
        ),
        "the affiliate DGNRS reward derivation must still be present (positive pin to the right site)"
      ).to.equal(true);
      expect(
        /SigFigLib/.test(source),
        "AdvanceModule must not import or apply the collapse — every affiliate path is out of scope"
      ).to.equal(false);
    });
  });
});
