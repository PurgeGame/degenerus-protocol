// SPDX-License-Identifier: AGPL-3.0-only
// Gas regression for weightedColorBucket and _pickSoloQuadrant.
//
// weightedColorBucket: estimateGas on the worst-case input (falls through all seven comparisons)
// must stay within the tolerance of the pinned reference. Re-pin only after a code change explains
// the delta.
//
// _pickSoloQuadrant: the worst case is four gold quadrants. Its body cost is measured as
// estimateGas(pickSoloQuadrant) - estimateGas(noOp), where noOp takes the same arguments and
// returns 0 without reading them.

const WEIGHTED_COLOR_BUCKET_GAS_REF       = 21510;
const WEIGHTED_COLOR_BUCKET_TOLERANCE     = 100;  // ±100 gas

// The paired delta includes argument decode, internal dispatch and return overhead on top of the
// loop body, so the bound sits well above the body's own opcode cost.
const PICK_SOLO_QUADRANT_HARD_BOUND       = 1500;

import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import { expect } from "chai";
import hre from "hardhat";
import { jackpotSoloFixture, traitsByColors } from "../helpers/jackpotSoloFixture.js";
import { restoreAddresses } from "../helpers/deployFixture.js";
import { deployContract } from "../../scripts/lib/deployHelpers.js";

async function deployTraitTester() {
  return { tester: await deployContract(hre, "TraitUtilsTester") };
}

async function deployJackpotTester() {
  const { tester: t } = await jackpotSoloFixture();
  const companion = await deployContract(hre, "JackpotSoloNoOp");
  return { tester: t, companion };
}

describe("gas regression", function () {
  this.timeout(600000);
  after(function () { restoreAddresses(); });

  describe("weightedColorBucket(uint32) — measured gas vs HEAD reference within ±100 gas", function () {
    it("worst-case input (rnd ≥ 254) gas measurement matches pinned reference", async function () {
      const { tester } = await loadFixture(deployTraitTester);
      // worst-case rnd: scaled = 254 → return 7 (falls through all 7 comparators).
      // rndForScaled(254) = 254n << 24n = 0xFE000000.
      const rnd = 0xFE000000n;
      const gas = Number(await tester.weightedColorBucket.estimateGas(rnd));
      console.log(`  [REF-CHECK] WEIGHTED_COLOR_BUCKET measured=${gas} ref=${WEIGHTED_COLOR_BUCKET_GAS_REF}`);
      expect(Math.abs(gas - WEIGHTED_COLOR_BUCKET_GAS_REF), `measured ${gas} vs ref ${WEIGHTED_COLOR_BUCKET_GAS_REF}`).to.be.lessThanOrEqual(WEIGHTED_COLOR_BUCKET_TOLERANCE);
    });
  });

  describe("_pickSoloQuadrant — body-cost (paired-empty-wrapper delta) ≤ PICK_SOLO_QUADRANT_HARD_BOUND", function () {
    it("4-gold worst-case body delta ≤ 1500 (callFrame minus noOp companion)", async function () {
      const { tester, companion } = await loadFixture(deployJackpotTester);
      const traits = traitsByColors([7, 7, 7, 7]); // 4 gold quadrants — worst case
      const entropy = 0xDEADBEEFn; // arbitrary non-zero — bits 4+ drive the modulo

      const callFrameGas = Number(await tester.pickSoloQuadrant.estimateGas(traits, entropy));
      const overheadGas  = Number(await companion.noOp.estimateGas(traits, entropy));
      const bodyGas      = callFrameGas - overheadGas;

      console.log(`  [REF-CHECK] _pickSoloQuadrant call-frame=${callFrameGas} noOp=${overheadGas} body-delta=${bodyGas}`);
      // Sanity: body delta must be positive (calldata-shape-matched paired call → delta is the helper body plus inherent wrapper-pair overhead).
      expect(bodyGas, `bodyGas ${bodyGas} is non-positive — paired-call shape mismatch`).to.be.greaterThan(0);
      // Bound (paired-empty-wrapper delta, including ~900 gas inherent
      // dispatch/decode/encode overhead on top of the pure body cost):
      expect(bodyGas, `4-gold body delta ${bodyGas} exceeds PICK_SOLO_QUADRANT_HARD_BOUND ${PICK_SOLO_QUADRANT_HARD_BOUND}`).to.be.lessThanOrEqual(PICK_SOLO_QUADRANT_HARD_BOUND);
    });
  });
});
