// Current source-structure guards.
// Runtime RNG properties live in the Foundry suites.
import { expect } from "chai";
import { bodyOf } from "../helpers/sourceBody.js";

const JACKPOT_MODULE_PATH = "contracts/modules/DegenerusGameJackpotModule.sol";

describe("Current shared RNG structure", function () {
  it("hero color path does NOT route through weightedColorBucket (colour bits preserved)", function () {
    // The PROPERTY is load-bearing: the hero override must never derive a
    // colour through `weightedColorBucket`, whose /256 ladder is heavy-tailed
    // and would bias hero colours.
    //
    // `_rollMainTraits` delegates to `_rollBoard`, which rolls the base board
    // off `JackpotBucketLib.getRandomTraits`, rolls the hero via
    // `_rollHeroSymbol`, and applies it inline:
    //     traits[heroQuadrant] = (traits[heroQuadrant] & 0xF8) | heroSymbol;
    // i.e. it PRESERVES the existing colour bits outright and replaces only the
    // low 3 symbol bits — no colour is derived on this path at all.
    //
    // So the negation is asserted over the whole hero call chain, and the
    // positive evidence is the 0xF8 colour-preserving mask in `_rollBoard`.
    const body = bodyOf(JACKPOT_MODULE_PATH, "function _rollBoard(");

    // Negation, over the whole hero call chain: neither function that makes up
    // the hero override may reach weightedColorBucket.
    for (const fn of [
      "function _rollBoard(",
      "function _rollHeroSymbol(",
    ]) {
      expect(
        bodyOf(JACKPOT_MODULE_PATH, fn),
        `${fn} must not route the hero colour through weightedColorBucket`,
      ).to.not.include("weightedColorBucket");
    }

    // Positive evidence: the override preserves the existing colour bits and
    // replaces only the low 3 symbol bits. If this mask ever widens past 0xF8 the
    // hero path starts writing colour, and this gate must fail.
    expect(
      /traits\[heroQuadrant\]\s*=\s*\(\s*traits\[heroQuadrant\]\s*&\s*0xF8\s*\)\s*\|\s*heroSymbol\s*;/.test(
        body,
      ),
      "_rollBoard must preserve the colour bits via the 0xF8 mask and write only the symbol",
    ).to.equal(true);

    // `_rollMainTraits` must still delegate to `_rollBoard`, the sole function
    // that applies the hero override onto the base board.
    expect(bodyOf(JACKPOT_MODULE_PATH, "function _rollMainTraits(")).to.include("_rollBoard(");
  });
});
