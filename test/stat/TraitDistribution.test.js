// SPDX-License-Identifier: AGPL-3.0-only
// Color-tier boundary cross-validation: at every threshold edge of
// DegenerusTraitUtils.weightedColorBucket, the production tester and a JS replica
// of the thresholds both give the expected tier.

import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import { expect } from "chai";
import hre from "hardhat";
import { deployContract } from "../../scripts/lib/deployHelpers.js";
import { weightedColorBucket as jsWeightedColorBucket } from "../helpers/ticketTraitsRef.mjs";

async function deployTester() {
  return { tester: await deployContract(hre, "TraitUtilsTester") };
}

// Reverse-map a `scaled` value (0..255) to a `rnd` uint32 such that
//   uint32((uint64(rnd) * 256) >> 32) === scaled
// The clean inverse is `rnd = scaled << 24` because
//   (scaled * 2^24 * 256) >> 32 = (scaled * 2^32) >> 32 = scaled.
function rndForScaled(scaled) {
  return BigInt(scaled) << 24n;
}

// ===========================================================================
// Boundary cross-validation: JS-replica vs production tester.
// One `it` per threshold edge.
// ===========================================================================

describe("boundary cross-validation: JS-replica vs production tester", function () {
  const BOUNDARIES = [
    [0, 0], [63, 0], [64, 1], [127, 1], [128, 2], [191, 2],
    [192, 3], [223, 3], [224, 4], [239, 4], [240, 5], [247, 5],
    [248, 6], [253, 6], [254, 7], [255, 7],
  ];

  for (const [scaled, expectedColor] of BOUNDARIES) {
    it(`scaled=${scaled} → JS replica == production tester == ${expectedColor}`, async function () {
      const { tester } = await loadFixture(deployTester);
      const rnd = rndForScaled(scaled);
      const onChain = await tester.weightedColorBucket(rnd);
      const js = jsWeightedColorBucket(rnd);
      expect(Number(onChain)).to.equal(expectedColor);
      expect(js).to.equal(expectedColor);
    });
  }
});
