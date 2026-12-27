import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import { expect } from "chai";
import { jackpotSoloFixture as deployTester, traitsByColors } from "../helpers/jackpotSoloFixture.js";

// ---------------------------------------------------------------------------
// Fixture: deploy the test-only JackpotSoloTester harness.
// The harness inherits DegenerusGameJackpotModule and exposes _pickSoloQuadrant
// as an external pure passthrough so Hardhat JS can invoke production bytes.
// ---------------------------------------------------------------------------

// Surviving gold six (Dice trait 253) takes priority; all other boards use the
// color tier for gold ties and the rotation fallback.

// Reference rotation index — must match JackpotBucketLib.soloBucketIndex(entropy):
//   uint8((uint256(3) - (entropy & 3)) & 3)
function rotationIndex(entropy) {
  return (3n - (entropy & 3n)) & 3n;
}

describe("DegenerusGameJackpotModule._pickSoloQuadrant", function () {

  // =======================================================================
  // Zero-gold rotation parity.
  // When no winning trait has color==7, the helper returns the existing
  // rotation index `(3 - (entropy & 3)) & 3` — same as
  // JackpotBucketLib.soloBucketIndex(entropy).
  // =======================================================================

  describe("(a) zero-gold rotation parity", function () {
    it("returns rotation index when traits contain zero gold (all colors 0-6)", async function () {
      const { tester } = await loadFixture(deployTester);
      // Cover every (entropy & 3) value to verify all 4 rotation outputs.
      // Use color values 0/1/2/3 — none of which are gold (7).
      const traitsZeroGold = traitsByColors([0, 1, 2, 3]);
      for (let lowBits = 0; lowBits < 4; lowBits++) {
        // Vary upper bits to confirm only bits 0-1 matter for the zero-gold path.
        for (const upperBits of [0n, 0xABCDEFn, 1n << 200n]) {
          const entropy = upperBits | BigInt(lowBits);
          const result = await tester.pickSoloQuadrant(traitsZeroGold, entropy);
          const expected = rotationIndex(entropy);
          expect(result).to.equal(expected);
        }
      }
    });

    it("returns rotation index when all traits are color 6 (next-to-gold, no gold)", async function () {
      const { tester } = await loadFixture(deployTester);
      // Color 6 is heavy-tail second-rarest but NOT gold — should still rotate.
      const traitsAllSix = traitsByColors([6, 6, 6, 6]);
      for (let lowBits = 0; lowBits < 4; lowBits++) {
        const entropy = BigInt(lowBits);
        const result = await tester.pickSoloQuadrant(traitsAllSix, entropy);
        expect(result).to.equal(rotationIndex(entropy));
      }
    });
  });

  // =======================================================================
  // One-gold deterministic return.
  // When exactly one winning trait has color==7, the helper returns that
  // quadrant index regardless of entropy bits 4+.
  // =======================================================================

  describe("(b) one-gold deterministic return", function () {
    for (let goldQuadrant = 0; goldQuadrant < 4; goldQuadrant++) {
      it(`returns quadrant ${goldQuadrant} when only that slot is gold (regardless of entropy)`, async function () {
        const { tester } = await loadFixture(deployTester);
        // Build a traits array where slot `goldQuadrant` is color 7, others are color 0.
        const colors = [0, 0, 0, 0];
        colors[goldQuadrant] = 7;
        const traits = traitsByColors(colors);
        // Sample a wide range of entropies — including bits 4+ varying — and
        // verify the helper always returns goldQuadrant.
        const entropies = [
          0n,
          0xFFFFFFFFn,
          1n << 4n,
          1n << 200n,
          (1n << 4n) | 3n,           // tie-break bit set + low bits set
          0xDEADBEEFn,
          (1n << 255n) - 1n,         // top bit not set, otherwise all ones
        ];
        for (const entropy of entropies) {
          const result = await tester.pickSoloQuadrant(traits, entropy);
          expect(result).to.equal(BigInt(goldQuadrant));
        }
      });
    }
  });

  // =======================================================================
  // Tie-break bit-disjointness from bucket-rotation low-2-bits.
  // The tie-break uses bits 4+ of `entropy` (formula `(entropy >> 4) % goldCount`
  // drops the `& 3` mask). Verify:
  //   1. Varying ONLY bits 0-1 of entropy does NOT change the tie-break output
  //      (bucket rotation reads bits 0-1; tie-break ignores them).
  //   2. Varying ONLY bits 4+ of entropy CAN change the tie-break output.
  //   3. Bits 2-3 are unused by either path (helper output unaffected).
  // =======================================================================

  describe("(d) tie-break bit-disjointness from bucket-rotation low-2-bits", function () {
    it("low-2-bits (entropy & 3) do NOT affect tie-break output for goldCount >= 2", async function () {
      const { tester } = await loadFixture(deployTester);
      // 2-gold fixture: golds at quadrants 0 and 2.
      const traits = traitsByColors([7, 0, 7, 0]);
      // Pick a base entropy where bits 4+ are fixed; sweep bits 0-1 across {0,1,2,3}.
      const baseEntropy = 0n; // bits 4+ all zero → tie-break index = 0 → goldQuads[0] = 0
      const baseline = await tester.pickSoloQuadrant(traits, baseEntropy);
      for (let lowBits = 0; lowBits < 4; lowBits++) {
        const entropy = baseEntropy | BigInt(lowBits);
        const result = await tester.pickSoloQuadrant(traits, entropy);
        expect(result, `lowBits=${lowBits}`).to.equal(baseline);
      }
      // Now flip bit 4 (tie-break bit): with goldCount=2 and `(entropy >> 4) % 2 == 1`
      // the helper returns goldQuads[1] = 2.
      const flipped = await tester.pickSoloQuadrant(traits, 1n << 4n);
      expect(flipped).to.equal(2n);
    });

    it("bits 2-3 are unused by either path (rotation or tie-break)", async function () {
      const { tester } = await loadFixture(deployTester);
      // Two-gold case — verify bits 2-3 of entropy do not change the output.
      const traits = traitsByColors([7, 0, 7, 0]);
      const entropies = [
        0n,
        1n << 2n,         // bit 2 only
        1n << 3n,         // bit 3 only
        (1n << 2n) | (1n << 3n), // bits 2 and 3
      ];
      const results = [];
      for (const e of entropies) {
        results.push(await tester.pickSoloQuadrant(traits, e));
      }
      // All outputs identical since neither bucket-rotation (bits 0-1) nor
      // tie-break (bits 4+) consumes bits 2-3.
      for (const r of results) {
        expect(r).to.equal(results[0]);
      }
    });

    it("bits 4+ of entropy can change tie-break output for goldCount=3", async function () {
      const { tester } = await loadFixture(deployTester);
      // Three golds at quadrants 0, 1, 3. tie-break = (entropy >> 4) % 3.
      const traits = traitsByColors([7, 7, 0, 7]);
      const goldQuads = [0n, 1n, 3n];
      // Verify the tie-break index can take all three values:
      //   entropy >> 4 == 0 → goldQuads[0] = 0
      //   entropy >> 4 == 1 → goldQuads[1] = 1
      //   entropy >> 4 == 2 → goldQuads[2] = 3
      expect(await tester.pickSoloQuadrant(traits, 0n)).to.equal(goldQuads[0]);
      expect(await tester.pickSoloQuadrant(traits, 1n << 4n)).to.equal(goldQuads[1]);
      expect(await tester.pickSoloQuadrant(traits, 2n << 4n)).to.equal(goldQuads[2]);
      // entropy >> 4 == 3 → 3 % 3 == 0 → goldQuads[0] = 0
      expect(await tester.pickSoloQuadrant(traits, 3n << 4n)).to.equal(goldQuads[0]);
    });
  });

});
