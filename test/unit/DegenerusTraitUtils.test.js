import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import { expect } from "chai";
import hre from "hardhat";
import { deployContract } from "../../scripts/lib/deployHelpers.js";

// ---------------------------------------------------------------------------
// Fixture: deploy the test-only TraitUtilsTester harness.
// The harness exposes weightedColorBucket / traitFromWord
// as external pure passthroughs to the internal-pure DegenerusTraitUtils library.
// ---------------------------------------------------------------------------

async function deployTester() {
  return { tester: await deployContract(hre, "TraitUtilsTester") };
}

// ---------------------------------------------------------------------------
// Helper: reverse-map a `scaled` value (0..255) to a `rnd` uint32 such that
//   uint32((uint64(rnd) * 256) >> 32) === scaled
// The clean inverse is `rnd = scaled << 24` because
//   (scaled * 2^24 * 256) >> 32 = (scaled * 2^32) >> 32 = scaled.
// ---------------------------------------------------------------------------

function rndForScaled(scaled) {
  return BigInt(scaled) << 24n;
}

describe("DegenerusTraitUtils", function () {

  describe("weightedColorBucket(uint32)", function () {
    const boundaries = [
      // [scaled,  expectedColor]
      [0,   0], [63,  0],
      [64,  1], [127, 1],
      [128, 2], [191, 2],
      [192, 3], [223, 3],
      [224, 4], [239, 4],
      [240, 5], [247, 5],
      [248, 6], [253, 6],
      [254, 7], [255, 7],
    ];

    for (const [scaled, expectedColor] of boundaries) {
      it(`maps scaled=${scaled} to color tier ${expectedColor}`, async function () {
        const { tester } = await loadFixture(deployTester);
        const rnd = rndForScaled(scaled);
        const result = await tester.weightedColorBucket(rnd);
        expect(result).to.equal(BigInt(expectedColor));
      });
    }
  });

  // Output format: (color << 3) | symbol.
  describe("traitFromWord(uint64)", function () {
    it("isolated low-32-bits drive color (high 32 bits zero → symbol = 0)", async function () {
      const { tester } = await loadFixture(deployTester);
      // For each color tier, pick the canonical scaled value at the LOW edge
      // of the tier's range and verify the trait result decomposes as
      // (color << 3) | 0.
      const cases = [
        [0,   0n],   // scaled = 0   → color 0
        [64,  1n],   // scaled = 64  → color 1
        [128, 2n],   // scaled = 128 → color 2
        [192, 3n],   // scaled = 192 → color 3
        [224, 4n],   // scaled = 224 → color 4
        [240, 5n],   // scaled = 240 → color 5
        [248, 6n],   // scaled = 248 → color 6
        [254, 7n],   // scaled = 254 → color 7 (gold)
      ];
      for (const [scaled, expectedColor] of cases) {
        const rndU64 = rndForScaled(scaled); // high 32 bits are zero
        const trait = await tester.traitFromWord(rndU64);
        expect(trait >> 3n).to.equal(expectedColor); // top 3 bits = color
        expect(trait & 7n).to.equal(0n);             // bottom 3 bits = symbol = 0
      }
    });

    it("isolated high-32-bits drive symbol (low 32 bits zero → color = 0)", async function () {
      const { tester } = await loadFixture(deployTester);
      // For each symbol value 0..7, set high 32 bits to that value and verify
      // bottom 3 bits of the result equal the symbol; color stays 0.
      for (let symbol = 0; symbol < 8; symbol++) {
        const high = BigInt(symbol) << 32n;
        const trait = await tester.traitFromWord(high);
        expect(trait & 7n).to.equal(BigInt(symbol)); // symbol passes through
        expect(trait >> 3n).to.equal(0n);            // color stays 0 (low 32 bits = 0)
      }
    });

    it("symbol uses (rnd >> 32) & 7 — only the low 3 bits of the high uint32 matter", async function () {
      const { tester } = await loadFixture(deployTester);
      // High uint32 = 0xFFFFFFFF — only the low 3 bits (= 7) should drive symbol.
      const rnd = (0xFFFFFFFFn << 32n); // low 32 bits = 0 → color = 0
      const trait = await tester.traitFromWord(rnd);
      expect(trait >> 3n).to.equal(0n);  // color from low 32 = 0
      expect(trait & 7n).to.equal(7n);   // symbol from high 32 low 3 bits = 7
    });

    it("composes (color << 3) | symbol when both halves are non-zero", async function () {
      const { tester } = await loadFixture(deployTester);
      // Color 7 (scaled = 254) in low 32 bits, symbol 5 in high 32 bits.
      const low = rndForScaled(254);             // → color 7
      const high = (5n & 7n) << 32n;             // → symbol 5
      const rnd = low | high;
      const trait = await tester.traitFromWord(rnd);
      expect(trait).to.equal((7n << 3n) | 5n);   // = 61
    });
  });
});
