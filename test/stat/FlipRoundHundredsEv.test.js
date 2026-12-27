// SPDX-License-Identifier: AGPL-3.0-only
//
// FlipRoundHundredsEv.test.js — statistical validation of the 100-FLIP award collapse.
//
// `FlipRoundLib.roundFlipToHundreds` is a Bernoulli collapse of FLIP amounts to a
// 100-FLIP granule (modeled on the ticket Bernoulli collapse): the
// 0..99 whole-FLIP remainder rounds up with probability rem/100 against a uint32 window
// of a committed-VRF-derived word. This file asserts the properties that make that
// collapse safe at the small-award sites:
//
//   - EV-neutrality: mean(rounded) tracks the raw award. FLIP is counted in whole units,
//     so there is no sub-token remainder to lose.
//   - Granularity: every output is an exact multiple of 100 FLIP.
//   - Round-up frequency: fires at rate rem/100, per remainder.
//   - The collapse alone can round an award under 100 FLIP to zero, which is why the
//     call sites gate it on `> 1,000 FLIP` (the sites are pinned in
//     FlipHundredsInvariant.test.js).

import { expect } from "chai";
import hre from "hardhat";
import { deployContract } from "../../scripts/lib/deployHelpers.js";
import { makeRng } from "../helpers/statUtils.js";

const ONE_FLIP = 1n;
const UNIT = 100n * ONE_FLIP; // FLIP_ROUND_UNIT
const THRESHOLD = 1_000n * ONE_FLIP; // FLIP_ROUND_THRESHOLD

// JS replica of the collapse. Drift vs the deployed library is caught by the
// js-vs-chain spot check below.
function jsRoundFlipToHundreds(amount, entropy) {
  let hundreds = amount / UNIT;
  const remFlip = (amount % UNIT) / ONE_FLIP;
  if (remFlip !== 0n) {
    const slice = (entropy & 0xffffffffn) % 100n;
    if (slice < remFlip) hundreds += 1n;
  }
  return hundreds * UNIT;
}

// Representative remainders: no remainder, the smallest, an odd interior value, the
// maximum-variance midpoint, and the largest.
const REMAINDERS_FLIP = [0n, 1n, 37n, 50n, 99n];

describe("FlipRoundHundredsEv (stat-suite) — 100-FLIP award collapse", function () {
  this.timeout(300_000);

  let tester;
  before(async function () {
    tester = await deployContract(hre, "FlipRoundBernoulliTester");
  });

  describe("EV-neutrality at N=10K per remainder", function () {
    const N = 10_000;

    // Base award of 47 whole units (4,700 FLIP) — comfortably above the threshold so
    // the gate is not what is under test here.
    const BASE_UNITS = 47n;

    for (const rem of REMAINDERS_FLIP) {
      it(`remainder ${rem} FLIP: mean(rounded) tracks the raw award within 4 sigma (N=${N})`, async function () {
        const amount = BASE_UNITS * UNIT + rem * ONE_FLIP;
        const rng = makeRng(hre.ethers.id(`flip-round-ev-${rem}`));

        let sum = 0n;
        let upCount = 0;
        for (let i = 0; i < N; i++) {
          const rounded = jsRoundFlipToHundreds(amount, rng());
          sum += rounded;
          if (rounded > BASE_UNITS * UNIT) upCount++;
        }

        const target = amount;
        const mean = sum / BigInt(N);

        // sd(mean) in FLIP = 100 * sqrt(p(1-p)/N), maximised at p=0.5 → 0.5 FLIP at
        // N=10K. 4 sigma is 2 FLIP; use that as the band for every remainder.
        const band = 2n * ONE_FLIP;
        const delta = mean > target ? mean - target : target - mean;
        expect(delta <= band).to.equal(
          true,
          `mean ${mean} deviates from ${target} by ${delta} FLIP (band ${band})`
        );

        // Round-up frequency tracks rem/100 on the same 4-sigma logic.
        const expectedUps = (Number(rem) / 100) * N;
        const sigmaUps = Math.sqrt(
          (Number(rem) / 100) * (1 - Number(rem) / 100) * N
        );
        expect(Math.abs(upCount - expectedUps)).to.be.at.most(
          4 * sigmaUps + 1,
          `round-up count ${upCount} vs expected ${expectedUps}`
        );
      });
    }
  });

  describe("js-vs-chain parity — the JS replica reproduces the deployed library", function () {
    it("agrees across a sweep of amounts and entropies", async function () {
      const rng = makeRng(hre.ethers.id("flip-round-parity"));
      for (const rem of REMAINDERS_FLIP) {
        for (const units of [0n, 1n, 9n, 47n, 1234n]) {
          for (let k = 0; k < 8; k++) {
            const entropy = rng();
            const amount = units * UNIT + rem * ONE_FLIP;
            const onChain = await tester.roundFlipToHundreds(amount, entropy);
            expect(onChain).to.equal(
              jsRoundFlipToHundreds(amount, entropy),
              `parity break at units=${units} rem=${rem}`
            );
          }
        }
      }
    });
  });

  describe("Library constants", function () {
    it("the tester's threshold constants match the library", async function () {
      expect(await tester.FLIP_ROUND_UNIT()).to.equal(UNIT);
      expect(await tester.FLIP_ROUND_THRESHOLD()).to.equal(THRESHOLD);
    });
  });

  describe("Threshold gate", function () {
    it("an award under 100 FLIP with a zero draw floors to zero, and the threshold gate is what keeps that off the live sites", async function () {
      // Ungated, a 99-FLIP award rounds to 0 whenever the draw lands at or above 99.
      // Every production call site gates on `> 1,000 FLIP`, so this state is
      // unreachable in the shipped paths — asserted here so the gate's purpose is
      // pinned by a test rather than only by a comment.
      const rng = makeRng(hre.ethers.id("flip-round-sub-unit"));
      let sawZero = false;
      for (let k = 0; k < 256 && !sawZero; k++) {
        const entropy = rng();
        if ((await tester.roundFlipToHundreds(99n * ONE_FLIP, entropy)) === 0n) {
          sawZero = true;
        }
        expect(await tester.roundGated(99n * ONE_FLIP, entropy)).to.equal(
          99n * ONE_FLIP
        );
      }
      expect(sawZero).to.equal(
        true,
        "ungated, a sub-100-FLIP award must be able to round to zero"
      );
    });
  });
});
