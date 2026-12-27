// SPDX-License-Identifier: AGPL-3.0-only
// Gold coverage (100% on >=1-gold draws), with production bytes invoked per sample.
// Heavy MC — runs ONLY under `npm run test:stat`.
//
// Draws heavy-tail color bytes for each of the 4 quadrants, resampling the whole array until at
// least one is gold (color==7), then asserts pickSoloQuadrant returns a gold quadrant.

import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import { jackpotSoloFixture as deployTester, traitsByColors } from "../helpers/jackpotSoloFixture.js";
import { makeRng } from "../helpers/statUtils.js";
import { weightedColorBucket as jsWeightedColorBucket } from "../helpers/ticketTraitsRef.mjs";

// ===========================================================================
// Gold coverage — 100% on >=1-gold draws.
// Over 100K random colors[4] arrays (heavy-tail sampled, conditioned on
// >=1 gold) and random entropies, pickSoloQuadrant always returns a
// quadrant whose trait carries color==7.
// ===========================================================================

describe("100% gold coverage on >=1-gold draws", function () {
  this.timeout(300000); // 5 min budget — 100K tester calls

  it("over 100K random >=1-gold trait arrays + random entropies, pickSoloQuadrant always returns a gold (color==7) quadrant", async function () {
    const { tester } = await loadFixture(deployTester);
    const SAMPLES = 100_000;
    // Distinct per-test seed (reproducibility). Hex literal 0xC010_0004.
    const rng = makeRng(0xC010_0004);

    let goldCountHistogram = [0, 0, 0, 0, 0]; // index = goldCount ∈ {1,2,3,4}; slot 0 unused

    for (let i = 0; i < SAMPLES; i++) {
      // One rng() call yields the entropy; 4 fresh rng() calls yield colors.
      // Bits used are non-overlapping across the same 256-bit word for color
      // and entropy (we pull separate words), so there is no cross-coupling.
      const entropy = rng();

      // Sample 4 colors via heavy-tail. Resample the whole array if zero gold —
      // the coverage claim conditions on >=1 gold, not on a Bernoulli(1/128)
      // marginal hit per quadrant, so resampling preserves the conditional
      // distribution unbiased.
      let colors;
      while (true) {
        const w = rng();
        colors = [
          jsWeightedColorBucket(w & 0xFFFFFFFFn),
          jsWeightedColorBucket((w >> 32n) & 0xFFFFFFFFn),
          jsWeightedColorBucket((w >> 64n) & 0xFFFFFFFFn),
          jsWeightedColorBucket((w >> 96n) & 0xFFFFFFFFn),
        ];
        if (colors.includes(7)) break;
      }
      const goldCount = colors.filter((c) => c === 7).length;
      goldCountHistogram[goldCount]++;

      const traits = traitsByColors(colors);
      const result = await tester.pickSoloQuadrant(traits, entropy);
      const chosenQuadrant = Number(result);
      const chosenColor = Number((traits[chosenQuadrant] >> 3n) & 7n);

      if (chosenColor !== 7) {
        throw new Error(
          `failure at i=${i}: colors=[${colors.join(",")}] ` +
          `entropy=0x${entropy.toString(16)} chosenQuadrant=${chosenQuadrant} ` +
          `chosenColor=${chosenColor}`
        );
      }
    }

    // The loop throws on the first non-gold pick.
    console.log(
      `  ${SAMPLES} >=1-gold draws, gold-quadrant hit rate 100% ` +
      `(goldCount histogram: 1→${goldCountHistogram[1]} 2→${goldCountHistogram[2]} ` +
      `3→${goldCountHistogram[3]} 4→${goldCountHistogram[4]})`
    );
  });
});
