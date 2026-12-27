import { requestLogicalDay } from "../helpers/logicalDayFixture.js";
// SPDX-License-Identifier: AGPL-3.0-only
// Weighted hero selection: statistical oracle checks, frozen-day retention and
// production DailyWinningTraits replays. Only quadrants 0–2 are eligible.

import { expect } from "chai";
import hre from "hardhat";
import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import { compiledStorageSlot as deriveDailyHeroWagersBaseSlot } from "../helpers/storageLayout.js";
import {
  deployFullProtocol,
  restoreAddresses,
} from "../helpers/deployFixture.js";
import {
  advanceToNextDay,
  ZERO_BYTES32,
} from "../helpers/testUtils.js";
import { wilsonHilfertyZ } from "../helpers/statUtils.js";
import {
  rollHeroSymbolRef,
  packDailyHeroWagers,
  ROLL_HERO_SYMBOL_CONSTANTS,
} from "../helpers/rollHeroSymbolRef.mjs";

// -----------------------------------------------------------------------------
// Module-level constants
// -----------------------------------------------------------------------------

// chi² critical values at α=0.05, keyed by degrees of freedom.
const CHI2_CRIT_05 = Object.freeze({
  1: 3.841,
  2: 5.991,
  3: 7.815,
  4: 9.488,
  5: 11.070,
  6: 12.592,
  7: 14.067,
});

const N_CHI2 = 10000;        // chi² and leader-bonus iteration count
const N_EDGE = 100;          // edge-case entropy-variation count
const N_CROSS = 16;          // small-N cross-attestation iterations

// chi² seed — 4 non-zero slots at quadrant 0, symbols 0..3.
// Bonus-adjusted expectation: leader at idx 0 effective weight 600
// (= 400 + 200 leaderBonus); effectiveTotal = 1000 + 200 = 1200; per-bucket
// rates [600/1200, 300/1200, 200/1200, 100/1200] = [0.5, 0.25, 0.1667, 0.0833].
const TST_HRROLL_01_SEED = Object.freeze([400, 300, 200, 100]);

// Leader-bonus seed — quadrant 0,
// symbols 0..3; total=1000, leaderBonus=250, effectiveTotal=1250, leader
// effective weight=750; expected leader pick-rate exactly 0.60 = 750/1250.
const TST_HRROLL_02_SEED = Object.freeze([500, 200, 200, 100]);
const TST_HRROLL_02_EXPECTED_LEADER_RATE = 750 / 1250; // 0.60 exactly

// Currency tag for ETH bets per the GameDegeneretteBet constants
// (CURRENCY_ETH = 0; see GameDegeneretteBet.sol).
const CURRENCY_ETH = 0;

// MIN_BET_ETH in GameDegeneretteBet.sol — 5 ether / 1000 =
// 0.005 ETH. Bets at or above this value flow through the wager-tracking
// path that writes to dailyHeroWagers[dailyIdx][q].
const MIN_BET_ETH_VALUE = hre.ethers.parseEther("0.005");

// Slot 0 packs purchaseStartDay uint24 (bytes 0..2), dailyIdx uint24
// (bytes 3..5), rngRequestTime uint48 (bytes 6..11), level uint24 (bytes
// 12..14), etc. — authoritative forge inspect storageLayout. dailyIdx is read
// as (word >> 24) & 0xFFFFFF where `word` is the big-endian uint256 storage word.
const SLOT0_TIMING_FSM = "0x" + (0).toString(16).padStart(64, "0");
const DAILY_IDX_BIT_SHIFT = 24n;
const UINT32_MASK = 0xffffffn;



// -----------------------------------------------------------------------------
// Module-level helpers
// -----------------------------------------------------------------------------

// Per-bucket chi² accumulation. observed[k] and expected[k] are bucket
// counts across the same length array; expected[k] must be non-zero for
// every k. Returns the chi² statistic as a Number.
function computeChi2Multinomial(observed, expected) {
  if (observed.length !== expected.length) {
    throw new Error(
      `computeChi2Multinomial: length mismatch observed=${observed.length} expected=${expected.length}`
    );
  }
  let chi2 = 0;
  for (let k = 0; k < observed.length; k++) {
    const e = expected[k];
    if (e === 0) {
      throw new Error(
        `computeChi2Multinomial: expected[${k}] is zero (chi² undefined)`
      );
    }
    const diff = observed[k] - e;
    chi2 += (diff * diff) / e;
  }
  return chi2;
}

// Two fixed buffers, each containing three packed quadrant words.
function derivedailyHeroWagersSlot(buffer, q, baseSlot) {
  return hre.ethers.toBeHex(BigInt(baseSlot) + BigInt(buffer) * 3n + BigInt(q), 32);
}

async function readDailyHeroWagersSlots(addr, D, baseSlot) {
  const metaSlot = await deriveDailyHeroWagersBaseSlot("lootboxRngPacked");
  const meta = BigInt(await hre.ethers.provider.getStorage(addr, metaSlot));
  const game = await hre.ethers.getContractAt("DegenerusGame", addr);
  const day = BigInt(D);
  let key = (meta >> 38n) & 1n;
  const out = [0n, 0n, 0n, 0n];
  if (day + 1n === (meta & 0xffffffn)) key ^= 1n;
  else if (day !== await game.currentDayView_g542950()) return out;
  for (let q = 0; q < 3; ++q) {
    if ((meta & (1n << (24n + key * 3n + BigInt(q)))) !== 0n) {
      out[q] = BigInt(await hre.ethers.provider.getStorage(addr, derivedailyHeroWagersSlot(key, q, baseSlot)));
    }
  }
  return out;
}

// Read dailyIdx from slot 0's three-byte lane at byte offset 3.
async function readDailyIdx(gameAddr) {
  const word = BigInt(
    await hre.ethers.provider.getStorage(gameAddr, SLOT0_TIMING_FSM)
  );
  return Number((word >> DAILY_IDX_BIT_SHIFT) & UINT32_MASK);
}

// Place one ETH-currency degenerette bet (MIN_BET_ETH, 1 spin) for `signer`.
// betDegenerette's `symbol` argument is quadrant * 8 + symbol index.
async function placeEthBet(game, signer, quadrant, symbol) {
  return game.connect(signer).betDegenerette(0, CURRENCY_ETH, MIN_BET_ETH_VALUE, 1, quadrant * 8 + symbol, { value: MIN_BET_ETH_VALUE });
}

// Decode the selected quadrant's byte. Hero selection replaces only that byte's
// low three symbol bits, preserving its color and quadrant.
function unpackHeroFromTraitsPacked(mainTraitsPacked, heroQuadrant) {
  const byte = Number(
    (BigInt(mainTraitsPacked) >> BigInt(heroQuadrant * 8)) & 0xffn
  );
  return {
    quadrant: (byte >> 6) & 3,
    color: (byte >> 3) & 7,
    symbol: byte & 7,
  };
}

// Seed the current accumulating pool; the real daily request seals it.
async function seedDailyHeroWagersDirect(addr, D, baseSlot, rawAmounts) {
  const day = BigInt(D);
  const packed = packDailyHeroWagers(rawAmounts);
  const metaSlot = await deriveDailyHeroWagersBaseSlot("lootboxRngPacked");
  const meta = BigInt(await hre.ethers.provider.getStorage(addr, metaSlot));
  const game = await hre.ethers.getContractAt("DegenerusGame", addr);
  expect(await game.currentDayView_g542950(), "seed belongs to the accumulating logical day").to.equal(day);
  const key = (meta >> 38n) & 1n;
  for (let q = 0; q < 3; ++q) {
    await hre.network.provider.send("hardhat_setStorageAt", [
      addr, derivedailyHeroWagersSlot(key, q, baseSlot), hre.ethers.toBeHex(packed[q], 32),
    ]);
  }
  const updated = meta | (7n << (24n + key * 3n));
  await hre.network.provider.send("hardhat_setStorageAt", [
    addr, hre.ethers.toBeHex(metaSlot, 32), hre.ethers.toBeHex(updated, 32),
  ]);
}

// -----------------------------------------------------------------------------
// Top-level describe block
// -----------------------------------------------------------------------------

describe("HeroOverrideWeightedRoll — hero symbol weighted-roll regression fixture", function () {
  this.timeout(900_000);

  after(() => restoreAddresses());

  // ---------------------------------------------------------------------------
  // Setup + sanity: the JS-replay oracle and packing helper wiring.
  // ---------------------------------------------------------------------------
  describe("setup-and-sanity — JS-replay oracle wiring", function () {
    it("the JS-replay oracle returns (false, 0, 0) on a zero-wager input (early-bail)", function () {
      const out = rollHeroSymbolRef({
        entropy: 0n,
        dailyHeroWagers: [0n, 0n, 0n, 0n],
      });
      expect(out.hasWinner).to.equal(false);
      expect(out.winQuadrant).to.equal(0);
      expect(out.winSymbol).to.equal(0);
    });

    it("packDailyHeroWagers round-trips a single-bettor raw-amount array into a 4-element BigInt array with the expected slot byte layout", function () {
      const raw = new Array(32).fill(0);
      raw[0] = 1000;
      const packed = packDailyHeroWagers(raw);
      expect(packed.length).to.equal(4);
      expect(Number(packed[0] & ROLL_HERO_SYMBOL_CONSTANTS.U32_MASK)).to.equal(
        1000
      );
      for (let q = 1; q < 4; ++q) {
        expect(packed[q]).to.equal(0n);
      }
    });
  });

  // ---------------------------------------------------------------------------
  // Weighted-distribution chi² uniformity at N=10000
  // ---------------------------------------------------------------------------
  describe(
    "weighted-distribution chi² uniformity at N=" +
      N_CHI2 +
      " under seed " +
      JSON.stringify(TST_HRROLL_01_SEED) +
      " (df=3, crit=" +
      CHI2_CRIT_05[3] +
      ")",
    function () {
      it(
        "chi² statistic over " +
          N_CHI2 +
          " JS-oracle iterations is < " +
          CHI2_CRIT_05[3] +
          " against bonus-adjusted expected rates",
        function () {
          // Place the seed at quadrant 0, symbols 0..3. The leader is at flat
          // idx 0 (strict-> first-seen tie-break), so the leaderBonus add
          // applies at idx 0 in the cursor walk.
          const raw = new Array(32).fill(0);
          raw[0] = TST_HRROLL_01_SEED[0]; // 400
          raw[1] = TST_HRROLL_01_SEED[1]; // 300
          raw[2] = TST_HRROLL_01_SEED[2]; // 200
          raw[3] = TST_HRROLL_01_SEED[3]; // 100

          // Bonus-adjusted expectation:
          //   total = 400 + 300 + 200 + 100 = 1000
          //   maxAmount = 400; leaderBonus = 400 / 2 = 200
          //   effectiveTotal = 1000 + 200 = 1200
          //   per-bucket effective weights: [400+200, 300, 200, 100] = [600, 300, 200, 100]
          //   expected pick rates: [600/1200, 300/1200, 200/1200, 100/1200]
          //                      = [0.5, 0.25, 0.1667, 0.0833]
          const total = 1000;
          const maxAmount = TST_HRROLL_01_SEED[0];
          const leaderBonus = maxAmount / 2; // 200
          const effectiveTotal = total + leaderBonus; // 1200

          const packed = packDailyHeroWagers(raw);
          const day = 1;

          // observed[k] = bucket counts for flat idx 0..3 only (the seeded
          // slots). The 28 zero-amount buckets MUST have count 0 — enforced
          // by the per-iteration throw on flatIdx >= 4 below.
          const observed = [0, 0, 0, 0];

          for (let i = 0; i < N_CHI2; ++i) {
            // Deterministic-but-distinct entropy across iterations. Spread
            // the iteration counter `i` across 4 disjoint 64-bit lanes of
            // the uint256 input so the keccak-hashed pick varies maximally.
            const entropy =
              (BigInt(i) << 192n) |
              (BigInt(i + 1) << 128n) |
              (BigInt(i + 2) << 64n) |
              BigInt(i + 3);
            const out = rollHeroSymbolRef({
              day,
              entropy,
              dailyHeroWagers: packed,
            });
            if (!out.hasWinner) {
              throw new Error(
                "hasWinner=false at i=" + i + " on non-zero seed"
              );
            }
            const flatIdx = (out.winQuadrant << 3) | out.winSymbol;
            if (flatIdx >= 4) {
              throw new Error(
                "oracle returned non-seeded slot at i=" +
                  i +
                  " flatIdx=" +
                  flatIdx +
                  " (q=" +
                  out.winQuadrant +
                  ", s=" +
                  out.winSymbol +
                  ")"
              );
            }
            observed[flatIdx]++;
          }

          // Bonus-adjusted expectation (NOT raw-weight expectation):
          const expected = [
            N_CHI2 * (600 / effectiveTotal), // 5000
            N_CHI2 * (300 / effectiveTotal), // 2500
            N_CHI2 * (200 / effectiveTotal), // 1666.67
            N_CHI2 * (100 / effectiveTotal), // 833.33
          ];

          const chi2 = computeChi2Multinomial(observed, expected);
          const crit = CHI2_CRIT_05[3]; // 7.815, df = 4 buckets - 1

          const observedStr = observed.join(",");
          const expectedStr = expected.map((e) => e.toFixed(1)).join(",");
          const z = wilsonHilfertyZ(chi2, 3);

          console.log(
            `      [hero roll] chi² = ${chi2.toFixed(3)} < ${crit} (df=3); observed=[${observedStr}]; expected=[${expectedStr}]; N=${N_CHI2}; Wilson-Hilferty Z=${z.toFixed(3)}`
          );

          expect(
            chi2,
            `chi² = ${chi2.toFixed(3)} >= ${crit} (df=3); observed=[${observedStr}], expected=[${expectedStr}]`
          ).to.be.lt(crit);
        }
      );
    }
  );

  // ---------------------------------------------------------------------------
  // ×1.5 leader-bonus binomial at N=10000 under a fixed seed
  // [500, 200, 200, 100]; expected leader pick-rate exactly 0.60 = 750/1250.
  // ---------------------------------------------------------------------------
  describe(
    "×1.5 leader-bonus binomial sanity at N=" +
      N_CHI2 +
      " under LOCKED seed " +
      JSON.stringify(TST_HRROLL_02_SEED) +
      " (df=1, crit=" +
      CHI2_CRIT_05[1] +
      ")",
    function () {
      it(
        "leader pick-rate matches expected 0.60 = 750/1250 (= (maxAmount + leaderBonus) / effectiveTotal) within chi² df=1 tolerance",
        function () {
          // Fixed seed at quadrant 0, symbols 0..3; leader at flat idx 0 by
          // strict-> first-seen tie-break.
          //
          // Leader-bonus mechanic:
          //   total           = 500 + 200 + 200 + 100 = 1000
          //   maxAmount       = 500 (leader at flat idx 0; strict-> first-seen)
          //   leaderBonus     = maxAmount / 2 = 250
          //   effectiveTotal  = total + leaderBonus = 1250
          //   leader weight   = maxAmount + leaderBonus = 750
          //   pick-rate(leader) = 750 / 1250 = 0.60 exactly
          //
          // Seed note: [500, 200, 200, 100] is uniquely-up-to-permutation the 4-slot
          // vector satisfying L = 0.5 * T, which is the algebraic constraint
          // for `(L + L/2) / (T + L/2) = 0.60` with T = 1000, L = 500. The seed
          // [500, 100, 100, 100] would yield 750/1050 ≈ 71.4% under the actual
          // contract arithmetic, so it is not used.

          const raw = new Array(32).fill(0);
          raw[0] = TST_HRROLL_02_SEED[0]; // 500
          raw[1] = TST_HRROLL_02_SEED[1]; // 200
          raw[2] = TST_HRROLL_02_SEED[2]; // 200
          raw[3] = TST_HRROLL_02_SEED[3]; // 100

          const packed = packDailyHeroWagers(raw);
          const day = 2; // distinct from the chi² test's day=1 for trace clarity

          let leaderHits = 0;
          let otherHits = 0;

          for (let i = 0; i < N_CHI2; ++i) {
            // Offset the entropy construction by 0xDEADBEEF to make the
            // distribution independent of the chi² sample stream.
            const entropy =
              ((BigInt(i) + 0xDEADBEEFn) << 192n) |
              (BigInt(i + 1) << 128n) |
              (BigInt(i + 2) << 64n) |
              BigInt(i + 3);
            const out = rollHeroSymbolRef({
              day,
              entropy,
              dailyHeroWagers: packed,
            });
            if (!out.hasWinner) {
              throw new Error(
                "hasWinner=false at i=" + i + " on non-zero LOCKED seed"
              );
            }
            const flatIdx = (out.winQuadrant << 3) | out.winSymbol;
            if (flatIdx >= 4) {
              throw new Error(
                "oracle returned non-seeded slot at i=" +
                  i +
                  " flatIdx=" +
                  flatIdx
              );
            }
            if (flatIdx === 0) {
              leaderHits++;
            } else {
              otherHits++;
            }
          }

          const empiricalLeaderRate = leaderHits / N_CHI2;

          // Binomial chi² (collapsed to "leader vs others", df=1).
          const expectedLeader = N_CHI2 * TST_HRROLL_02_EXPECTED_LEADER_RATE; // 6000
          const expectedOther =
            N_CHI2 * (1 - TST_HRROLL_02_EXPECTED_LEADER_RATE); // 4000

          const chi2 = computeChi2Multinomial(
            [leaderHits, otherHits],
            [expectedLeader, expectedOther]
          );
          const crit = CHI2_CRIT_05[1]; // 3.841

          const z = wilsonHilfertyZ(chi2, 1);
          console.log(
            `      [hero roll] empirical leader pick-rate = ${empiricalLeaderRate.toFixed(
              4
            )} (target = ${TST_HRROLL_02_EXPECTED_LEADER_RATE} = 750/1250); leaderHits=${leaderHits}, otherHits=${otherHits}, N=${N_CHI2}`
          );
          console.log(
            `      [hero roll] chi² = ${chi2.toFixed(3)} < ${crit} (df=1, binomial); Wilson-Hilferty Z=${z.toFixed(3)}`
          );

          expect(
            chi2,
            `chi² = ${chi2.toFixed(3)} >= ${crit} (df=1); leaderHits=${leaderHits}, otherHits=${otherHits}`
          ).to.be.lt(crit);
        }
      );
    }
  );

  // ---------------------------------------------------------------------------
  // RNG commitment-window proof: dailyHeroWagers[D][q] slot bytes are
  // byte-identical across the day-D→D+1 advance. The dailyIdx single-writer
  // invariant is preserved.
  // ---------------------------------------------------------------------------
  describe(
    "RNG commitment-window proof: dailyHeroWagers[D][q] frozen across day-D→D+1 advance",
    function () {
      it(
        "captures dailyHeroWagers[D][0..3] slot bytes pre-advance, advances day, asserts post-advance bytes are byte-identical",
        async function () {
          const fixture = await loadFixture(deployFullProtocol);
          const { game, alice } = fixture;
          const gameAddr = await game.getAddress();

          const baseSlot = await deriveDailyHeroWagersBaseSlot("dailyHeroWagers");

          // Day D is the current logical index, packed at slot 0 bytes 3..5.
          const dayD = await readDailyIdx(gameAddr);

          // Production wagers accumulate under logical day D; the next
          // request seals this pool for round D+1.
          await placeEthBet(game, alice, 0, 3); // quadrant 0, symbol 3
          await placeEthBet(game, alice, 2, 5); // quadrant 2, symbol 5

          // Pre-advance storage capture.
          const slotsBeforeAdvance = await readDailyHeroWagersSlots(
            gameAddr,
            dayD,
            baseSlot
          );

          // Sanity: at least one non-zero slot proves the bets landed at the
          // slots being read.
          const anyNonZero = slotsBeforeAdvance.some((s) => s !== 0n);
          expect(
            anyNonZero,
            `at least one of dailyHeroWagers[${dayD}][0..3] must be non-zero after bet placement; got [${slotsBeforeAdvance
              .map((s) => "0x" + s.toString(16))
              .join(", ")}]`
          ).to.equal(true);

          // The real daily request freezes the accumulated pool before its VRF result.
          await advanceToNextDay();
          for (let i = 0; i < 12 && !(await game.rngLocked()); ++i) await game.mineRun(0, { gasLimit: 16_777_216 });
          expect(await game.rngLocked(), "daily request seals the hero pool").to.equal(true);
          const requestedDayAfter = Number(await game.currentDayView_g542950());
          expect(
            requestedDayAfter,
            `requested logical day must advance from D=${dayD} to D+1=${dayD + 1}`
          ).to.equal(dayD + 1);

          // Post-advance storage capture.
          const slotsAfterAdvance = await readDailyHeroWagersSlots(
            gameAddr,
            dayD,
            baseSlot
          );

          // Byte-identity assertion across all 4 quadrants of slot[D].
          for (let q = 0; q < 4; ++q) {
            expect(
              slotsAfterAdvance[q],
              `dailyHeroWagers[${dayD}][${q}] mutated across day advance (pre=0x${slotsBeforeAdvance[
                q
              ].toString(16)} post=0x${slotsAfterAdvance[q].toString(16)})`
            ).to.equal(slotsBeforeAdvance[q]);
          }

          // Only the fresh request advances the logical day; publication has not occurred yet.
          const dailyIdxAfter = await readDailyIdx(gameAddr);
          expect(dailyIdxAfter).to.equal(dayD + 1);

          console.log(
            `      [hero roll] dayD=${dayD}; slots=[${slotsBeforeAdvance
              .map((s) => "0x" + s.toString(16))
              .join(", ")}]; dailyIdx advanced once at the request boundary`
          );
        }
      );
    }
  );

  // ---------------------------------------------------------------------------
  // Single-bettor edge case: deterministic (q, s) return
  // with probability 1.0 across N_EDGE entropy variations. Exercises 2
  // distinct leader-idx positions (flat idx 0 and flat idx 17 — quadrant 2,
  // symbol 1) to cover both early-cursor-position and mid-cursor-position
  // leader-bonus add at pass-2.
  // ---------------------------------------------------------------------------
  describe(
    "single-bettor edge case: deterministic (q, s) return with probability 1.0 across " +
      N_EDGE +
      " entropy variations",
    function () {
      it(
        "seed[flatIdx=0] = 1000; assert rollHeroSymbolRef returns (true, 0, 0) for all " +
          N_EDGE +
          " distinct entropy values",
        function () {
          const raw = new Array(32).fill(0);
          raw[0] = 1000;
          const packed = packDailyHeroWagers(raw);
          const day = 3;

          for (let i = 0; i < N_EDGE; ++i) {
            const entropy =
              (BigInt(i) << 200n) ^
              (BigInt(i * 0x12345678) << 64n) ^
              BigInt(i + 0xcafebabe);
            const out = rollHeroSymbolRef({
              day,
              entropy,
              dailyHeroWagers: packed,
            });
            expect(out.hasWinner, "i=" + i + " hasWinner should be true").to.equal(
              true
            );
            expect(
              out.winQuadrant,
              "i=" + i + " winQuadrant should be 0"
            ).to.equal(0);
            expect(
              out.winSymbol,
              "i=" + i + " winSymbol should be 0"
            ).to.equal(0);
          }

          console.log(
            "      [hero roll idx=0] single-bettor probability 1.0 confirmed across " +
              N_EDGE +
              " distinct entropy values (single-bettor disposition; leader at flat idx 0)"
          );
        }
      );

      it(
        "seed[flatIdx=17] = 1000 (quadrant 2, symbol 1); assert rollHeroSymbolRef returns (true, 2, 1) for all " +
          N_EDGE +
          " distinct entropy values (mid-cursor leader-idx coverage)",
        function () {
          const raw = new Array(32).fill(0);
          raw[17] = 1000; // flat idx 17 = (q=2, s=1)
          const packed = packDailyHeroWagers(raw);
          const day = 3;

          for (let i = 0; i < N_EDGE; ++i) {
            const entropy =
              (BigInt(i) << 208n) ^
              (BigInt(i * 0x9abcdef0) << 96n) ^
              BigInt(i + 0xfeedface);
            const out = rollHeroSymbolRef({
              day,
              entropy,
              dailyHeroWagers: packed,
            });
            expect(out.hasWinner, "i=" + i + " hasWinner should be true").to.equal(
              true
            );
            expect(
              out.winQuadrant,
              "i=" + i + " winQuadrant should be 2"
            ).to.equal(2);
            expect(
              out.winSymbol,
              "i=" + i + " winSymbol should be 1"
            ).to.equal(1);
          }

          console.log(
            "      [hero roll idx=17] single-bettor probability 1.0 confirmed across " +
              N_EDGE +
              " distinct entropy values (leader at flat idx 17 = q=2 s=1; mid-cursor leader-bonus add)"
          );
        }
      );
    }
  );

  // ---------------------------------------------------------------------------
  // Zero-wager edge case: the early bail returns
  // (false, 0, 0) across N_EDGE entropy variations. Exercises the
  // `total == 0` branch in _rollHeroSymbol.
  // ---------------------------------------------------------------------------
  describe(
    "zero-wager edge case: early-bail returns (false, 0, 0) across " +
      N_EDGE +
      " entropy variations",
    function () {
      it(
        "all-zero dailyHeroWagers slots; assert rollHeroSymbolRef returns (false, 0, 0) for all " +
          N_EDGE +
          " distinct entropy values",
        function () {
          const packed = [0n, 0n, 0n, 0n];
          const day = 4;

          for (let i = 0; i < N_EDGE; ++i) {
            const entropy =
              (BigInt(i) << 200n) ^
              (BigInt(i * 0x87654321) << 64n) ^
              BigInt(i + 0xdeadbeef);
            const out = rollHeroSymbolRef({
              day,
              entropy,
              dailyHeroWagers: packed,
            });
            expect(
              out.hasWinner,
              "i=" + i + " hasWinner should be false (early-bail at total == 0)"
            ).to.equal(false);
            expect(
              out.winQuadrant,
              "i=" + i + " winQuadrant should be 0"
            ).to.equal(0);
            expect(
              out.winSymbol,
              "i=" + i + " winSymbol should be 0"
            ).to.equal(0);
          }

          console.log(
            "      [hero roll] zero-wager (false, 0, 0) confirmed across " +
              N_EDGE +
              " distinct entropy values (early-bail at total == 0)"
          );
        }
      );
    }
  );

  // ---------------------------------------------------------------------------
  // Cross-attestation: `_rollHeroSymbol` is private, so no harness can reach it.
  // N_CROSS production-path replays check the JS oracle
  // (test/helpers/rollHeroSymbolRef.mjs) against the hero quadrant's byte in the
  // DailyWinningTraits mainTraitsPacked. The override changes only that
  // quadrant's symbol bits.
  // ---------------------------------------------------------------------------
  describe(
    "cross-attestation — small-N production-path replay matches JS oracle output via DailyWinningTraits event decode",
    function () {
      it(
        "for " +
          N_CROSS +
          " distinct (dailyHeroWagers, randWord) pairs, the on-chain DailyWinningTraits hero (q, s) matches rollHeroSymbolRef output exactly",
        async function () {
          this.timeout(900_000); // 16 fresh fixtures = 16 full deploys

          // Resolve the JackpotModule interface ONCE for DailyWinningTraits
          // event parsing. The event is declared on JackpotModule but
          // emitted via delegatecall from the GAME contract.
          const jackpotIface = (
            await hre.ethers.getContractAt(
              "DegenerusGameJackpotModule",
              hre.ethers.ZeroAddress // any address; we only need the ABI
            )
          ).interface;

          for (let i = 0; i < N_CROSS; ++i) {
            const fixture = await loadFixture(deployFullProtocol);
            const { game, deployer, mockVRF, alice } = fixture;
            const gameAddr = await game.getAddress();
            const baseSlot = await deriveDailyHeroWagersBaseSlot("dailyHeroWagers");

            // Per-iteration distinct seed pattern. Place ≥ 3 non-zero
            // amounts at varying flat-idx positions so the leader is at
            // different positions across iterations (not always idx 0).
            // The amounts cap at uint32 max via the packDailyHeroWagers
            // saturation guard.
            const raw = new Array(32).fill(0);
            raw[i % 32] = 1000 + i * 100;
            raw[(i + 7) % 32] = 500 + i * 50;
            raw[(i + 13) % 32] = 200 + i * 25;

            // Per-iteration distinct VRF entropy. Cap at uint256 (the
            // 33-byte literal is masked by rollHeroSymbolRef's U256_MASK on
            // the JS side and by the Solidity uint256 type on the on-chain
            // side, so the two byte layouts match exactly).
            const entropy =
              (BigInt(0xc0de0000 + i) << 192n) |
              (BigInt(0xcafe0000 + i) << 128n) |
              (BigInt(0xbeef0000 + i) << 64n) |
              BigInt(0xdead0000 + i);

            // Purchase enough tickets to drive the drain chain into
            // _emitDailyWinningTraits.
            await game.connect(alice).purchaseOrderFor(
              0,
              200n,
              0n,
              ZERO_BYTES32,
              0, // MintPaymentKind.DirectEth
              false, // foil
              { value: hre.ethers.parseEther("2") }
            );

            // Seed before commitment, then bind the preceding logical pool to the
            // accepted request. The oracle uses those exact pre-request bytes.
            const committedHeroDay = await readDailyIdx(gameAddr);
            await seedDailyHeroWagersDirect(gameAddr, committedHeroDay, baseSlot, raw);
            const capturedSlots = await readDailyHeroWagersSlots(gameAddr, committedHeroDay, baseSlot);
            await requestLogicalDay(game, deployer, mockVRF, entropy);
            expect(await game.currentDayView_g542950(), "request advances beyond its sealed hero pool")
              .to.equal(BigInt(committedHeroDay + 1));
            expect(await readDailyHeroWagersSlots(gameAddr, committedHeroDay, baseSlot),
              "request preserves the committed hero weights").to.deep.equal(capturedSlots);

            const MAX_DRAIN_ITERS = 30;
            let finalReceipt = null;
            for (let iter = 0; iter < MAX_DRAIN_ITERS; ++iter) {
              let tx;
              try {
                tx = await game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 });
              } catch {
                break;
              }
              const receipt = await tx.wait();

              let dailyWinningTraitsFired = false;
              for (const log of receipt.logs) {
                try {
                  const parsed = jackpotIface.parseLog(log);
                  if (parsed && parsed.name === "DailyWinningTraits") {
                    dailyWinningTraitsFired = true;
                    break;
                  }
                } catch {
                  /* not from jackpot interface; skip */
                }
              }
              if (dailyWinningTraitsFired) {
                finalReceipt = receipt;
                break;
              }
            }

            if (finalReceipt === null) {
              throw new Error(
                `cross-attestation i=${i}: mineFlip drain never reached _emitDailyWinningTraits within ${MAX_DRAIN_ITERS} iters`
              );
            }

            // Parse mainTraitsPacked from the DailyWinningTraits log.
            let mainTraitsPacked = null;
            let questDay = null;
            for (const log of finalReceipt.logs) {
              try {
                const parsed = jackpotIface.parseLog(log);
                if (parsed && parsed.name === "DailyWinningTraits") {
                  mainTraitsPacked = parsed.args.mainTraitsPacked;
                  questDay = parsed.args.day;
                  break;
                }
              } catch {
                /* skip */
              }
            }
            if (mainTraitsPacked === null) {
              throw new Error(
                `cross-attestation i=${i}: failed to parse DailyWinningTraits log from receipt`
              );
            }

            // Run the oracle on the captured state. mainTraitsPacked is the MAIN
            // board, rolled from the unsalted word with no banned quadrant (the
            // fixture never arms a golden ticket). The hero pool is request day
            // minus one; the event names the requested round.
            const U256_MASK_LOCAL = (1n << 256n) - 1n;
            const randWord = entropy & U256_MASK_LOCAL;
            const oracleOut = rollHeroSymbolRef({
              entropy: randWord,
              dailyHeroWagers: capturedSlots,
            });

            // Assert hasWinner=true (seed has 3 non-zero amounts, so total
            // != 0 and the early-bail in _rollHeroSymbol does
            // not fire).
            expect(
              oracleOut.hasWinner,
              `i=${i} oracleOut.hasWinner must be true on non-zero seed (raw[${i % 32}]=${raw[i % 32]}, raw[${(i + 7) % 32}]=${raw[(i + 7) % 32]}, raw[${(i + 13) % 32}]=${raw[(i + 13) % 32]})`
            ).to.equal(true);

            // Read the byte at the oracle's quadrant: only the hero quadrant's
            // symbol bits are overridden.
            const decoded = unpackHeroFromTraitsPacked(
              mainTraitsPacked,
              oracleOut.winQuadrant
            );
            const onChainSymbolAtOracleQuadrant = decoded.symbol;

            // Every byte carries its own position in its quadrant bits.
            expect(
              decoded.quadrant,
              `i=${i} byte-at-position-${oracleOut.winQuadrant} quadrant-bits invariant broke: byte=0x${(
                (BigInt(mainTraitsPacked) >> BigInt(oracleOut.winQuadrant * 8)) &
                0xffn
              ).toString(16)}, expected quadrant_bits=${oracleOut.winQuadrant}`
            ).to.equal(oracleOut.winQuadrant);

            // The on-chain symbol in that quadrant must be the oracle's pick.
            expect(
              onChainSymbolAtOracleQuadrant,
              `i=${i} symbol mismatch at oracle's predicted hero quadrant ${oracleOut.winQuadrant}: oracle.winSymbol=${oracleOut.winSymbol}, onChain symbol at byte ${oracleOut.winQuadrant}=${onChainSymbolAtOracleQuadrant}; mainTraitsPacked=0x${BigInt(mainTraitsPacked).toString(16)}; capturedSlots=[${capturedSlots.map((s) => "0x" + s.toString(16)).join(",")}]; entropy=0x${entropy.toString(16)}; questDay=${questDay}; committedHeroDay=${committedHeroDay}`
            ).to.equal(oracleOut.winSymbol);
          }
        }
      );
    }
  );
});
