import { expect } from "chai";
import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import {
  deployFullProtocol,
  restoreAddresses,
} from "../helpers/deployFixture.js";
import { flip, getEvents } from "../helpers/testUtils.js";
import {
  toBytes32,
  payAffiliateAsGame,
  payAffiliateAsGameStatic,
} from "../helpers/affiliateCalls.js";

/*
 * AffiliateHardening - score accrual and lootbox activity taper
 * =============================================================
 * Score accrual:
 *   - No per-sender commission cap: the full scaled amount is booked
 *   - Scores are kept per level and per affiliate
 *
 * Lootbox activity taper:
 *   - No taper below an activity score of 100 points
 *   - Linear taper from 100% to 25% between 100 and 255 points
 *   - Floor at 25% payout at 255 points and above
 *   - Leaderboard records the post-taper amount
 */

// ---------------------------------------------------------------------------
// Constants (mirror contract values)
// ---------------------------------------------------------------------------

const REWARD_SCALE_FRESH_L1_3_BPS = 2_500n; // 25%
const REWARD_SCALE_FRESH_L4P_BPS = 2_000n; // 20%
const REWARD_SCALE_RECYCLED_BPS = 500n; // 5%
const BPS_DENOMINATOR = 10_000n;
// Activity score is in whole points: taper starts
// at 100 points and floors at 255 points.
const LOOTBOX_TAPER_START_SCORE = 100;
const LOOTBOX_TAPER_END_SCORE = 255;
const LOOTBOX_TAPER_MIN_BPS = 2_500n;

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/**
 * Compute the expected scaledAmount from a raw amount at a given level,
 * for fresh or recycled ETH.
 */
function computeScaledAmount(amount, lvl, isFreshEth) {
  let bps;
  if (isFreshEth) {
    bps = lvl <= 3n ? REWARD_SCALE_FRESH_L1_3_BPS : REWARD_SCALE_FRESH_L4P_BPS;
  } else {
    bps = REWARD_SCALE_RECYCLED_BPS;
  }
  return (amount * bps) / BPS_DENOMINATOR;
}

/**
 * Compute the expected taper multiplier at a given activity score.
 * Returns the tapered amount from a base amount.
 */
function computeTaperedAmount(amt, score) {
  if (score < LOOTBOX_TAPER_START_SCORE) return amt;
  if (score >= LOOTBOX_TAPER_END_SCORE) {
    return (amt * LOOTBOX_TAPER_MIN_BPS) / BPS_DENOMINATOR;
  }
  const excess = BigInt(score - LOOTBOX_TAPER_START_SCORE);
  const range = BigInt(LOOTBOX_TAPER_END_SCORE - LOOTBOX_TAPER_START_SCORE);
  const reductionBps = ((BPS_DENOMINATOR - LOOTBOX_TAPER_MIN_BPS) * excess) / range;
  return (amt * (BPS_DENOMINATOR - reductionBps)) / BPS_DENOMINATOR;
}

/**
 * Deploy fixture + set up alice as affiliate with bob referred to her.
 * Returns all protocol contracts plus alice/bob setup for immediate testing.
 */
async function deployWithAffiliateSetup() {
  const protocol = await deployFullProtocol();
  const { affiliate, game, coin, alice, bob, carol, dan, eve } = protocol;

  // Alice creates affiliate code "ALICE" with 0% kickback
  const aliceCode = toBytes32("ALICE");
  await affiliate.connect(alice).createAffiliateCode(aliceCode, 0);

  // Bob refers to Alice
  await affiliate.connect(bob).referPlayer(aliceCode);

  return { ...protocol, aliceCode };
}

/**
 * Deploy fixture + set up two affiliates: alice ("ALICE") with bob referred, and
 * carol ("CAROL") with dan referred. Each sender has a single referrer.
 */
async function deployWithTwoAffiliates() {
  const protocol = await deployFullProtocol();
  const { affiliate, game, coin, alice, bob, carol, dan } = protocol;

  const aliceCode = toBytes32("ALICE");
  const carolCode = toBytes32("CAROL");

  await affiliate.connect(alice).createAffiliateCode(aliceCode, 0);
  await affiliate.connect(carol).createAffiliateCode(carolCode, 0);

  // Bob refers to Alice
  await affiliate.connect(bob).referPlayer(aliceCode);
  // Dan refers to Carol
  await affiliate.connect(dan).referPlayer(carolCode);

  return { ...protocol, aliceCode, carolCode };
}

// ---------------------------------------------------------------------------
// Test Suite
// ---------------------------------------------------------------------------

describe("AffiliateHardening", function () {
  after(() => restoreAddresses());

  // =========================================================================
  // Score accrual
  // =========================================================================
  describe("Score accrual", function () {

    describe("Accrual across levels", function () {

      it("ignores zero and old score targets while still paying commissions", async function () {
        const { affiliate, game, coinflip, alice, bob, aliceCode } = await loadFixture(deployWithAffiliateSetup);
        await payAffiliateAsGame(game, affiliate, flip(4000000), aliceCode, bob.address, 1, true, 0);
        await payAffiliateAsGame(game, affiliate, flip(4000000), aliceCode, bob.address, 2, true, 0);
        const beforeL1 = await affiliate.totalAffiliateScore(1);
        const beforeL2 = await affiliate.totalAffiliateScore(2);
        for (const level of [0, 1]) {
          const tx = await payAffiliateAsGame(game, affiliate, flip(1000000), aliceCode,
            bob.address, level, true, 0);
          const credits = await getEvents(tx, coinflip, "CoinflipStakeUpdated");
          expect(credits.length).to.be.greaterThan(0);
          expect(credits.reduce((sum, event) => sum + event.args.amount, 0n)).to.be.gt(0n);
        }
        const id = await game.walletIdOf_g3120(alice.address);
        expect(await affiliate.affiliateScore(0, id)).to.equal(0n);
        expect(await affiliate.affiliateScore(1, id)).to.equal(flip(1000000));
        expect(await affiliate.affiliateScore(2, id)).to.equal(flip(1000000));
        expect(await affiliate.totalAffiliateScore(0)).to.equal(0n);
        expect(await affiliate.totalAffiliateScore(1)).to.equal(beforeL1);
        expect(await affiliate.totalAffiliateScore(2)).to.equal(beforeL2);
      });

      it("accrues at successive levels and retires history beyond the live lanes and level ring", async function () {
        const { affiliate, game, coin, alice, bob, aliceCode } =
          await loadFixture(deployWithAffiliateSetup);

        // Earn at levels 1, 2, and 5 (rate is 25% at lvl<=3, 20% at lvl>3)
        for (const lvl of [1, 2, 5]) {
          await payAffiliateAsGame(
            game, affiliate,
            flip(4000000), aliceCode, bob.address, lvl, true, 0
          );
        }

        // Level totals live in a four-bank ring tagged with the exact level: level 5 reuses
        // level 1's bank, so level 1 reads empty while level 2 keeps its total.
        for (const lvl of [1, 2, 5]) {
          const score = await affiliate.affiliateScore(lvl, await game.walletIdOf_g3120(alice.address));
          expect(score).to.equal(lvl == 5 ? computeScaledAmount(flip(4000000), BigInt(lvl), true) : 0n);
          expect(await affiliate.totalAffiliateScore(lvl)).to.equal(
            lvl == 1 ? 0n : computeScaledAmount(flip(4000000), BigInt(lvl), true));
        }
      });
    });

    describe("Independent scores per affiliate", function () {

      it("two affiliates each accrue independently from different senders", async function () {
        const { affiliate, game, coin, alice, bob, carol, dan, aliceCode, carolCode } =
          await loadFixture(deployWithTwoAffiliates);

        // Bob -> Alice
        await payAffiliateAsGame(
          game, affiliate,
          flip(4000000), aliceCode, bob.address, 1, true, 0
        );

        // Dan -> Carol
        await payAffiliateAsGame(
          game, affiliate,
          flip(4000000), carolCode, dan.address, 1, true, 0
        );

        const aliceScore = await affiliate.affiliateScore(1, await game.walletIdOf_g3120(alice.address));
        const carolScore = await affiliate.affiliateScore(1, await game.walletIdOf_g3120(carol.address));
        expect(aliceScore).to.equal(flip(1000000));
        expect(carolScore).to.equal(flip(1000000));
      });
    });
  });

  // =========================================================================
  // Lootbox Activity Taper
  // =========================================================================
  describe("Lootbox Activity Taper", function () {

    describe("Linear taper between 100 and 255 points", function () {

      it("score 177 (midpoint): partial linear taper between full and the 25% floor", async function () {
        const { affiliate, game, coin, alice, bob, aliceCode } =
          await loadFixture(deployWithAffiliateSetup);

        const amount = flip(100000);
        const lvl = 1;
        const midScore = 177; // ~halfway between 100 and 255

        // Compute expected taper (mirrors the contract math)
        const fullScaled = computeScaledAmount(amount, BigInt(lvl), true);
        const expectedTapered = computeTaperedAmount(fullScaled, midScore);

        // Mid-range: strictly below the full amount and strictly above the 25% floor
        expect(expectedTapered).to.be.lt(fullScaled);
        expect(expectedTapered).to.be.gt(
          (fullScaled * LOOTBOX_TAPER_MIN_BPS) / BPS_DENOMINATOR
        );

        await payAffiliateAsGame(
          game, affiliate,
          amount, aliceCode, bob.address, lvl, true, midScore
        );

        // Leaderboard records the post-taper amount
        const score = await affiliate.affiliateScore(lvl, await game.walletIdOf_g3120(alice.address));
        expect(score).to.equal(expectedTapered);
      });
    });

    describe("Floor at 25% for scores of 255 and above", function () {

      it("score 65535 (max uint16): still 25% floor", async function () {
        const { affiliate, game, coin, alice, bob, aliceCode } =
          await loadFixture(deployWithAffiliateSetup);

        const amount = flip(100000);
        const fullScaled = computeScaledAmount(amount, 1n, true);
        const tapered = computeTaperedAmount(fullScaled, 65535);
        const expected25pct = (fullScaled * LOOTBOX_TAPER_MIN_BPS) / BPS_DENOMINATOR;

        expect(tapered).to.equal(expected25pct);

        // Also execute on-chain to verify it does not revert
        await payAffiliateAsGame(
          game, affiliate,
          amount, aliceCode, bob.address, 1, true, 65535
        );

        const score = await affiliate.affiliateScore(1, await game.walletIdOf_g3120(alice.address));
        expect(score).to.equal(expected25pct);
      });
    });

    describe("Leaderboard uses post-taper amount", function () {

      it("top affiliate tracks post-taper cumulative across multiple tapered calls", async function () {
        const { affiliate, game, coin, alice, bob, aliceCode } =
          await loadFixture(deployWithAffiliateSetup);

        const amount = flip(100000);
        const lvl = 1;
        const fullScaled = computeScaledAmount(amount, BigInt(lvl), true);
        // score=200: mid-range taper (mirrors the contract math)
        const taperedOnce = computeTaperedAmount(fullScaled, 200);

        // 3 purchases each with the same taper
        for (let i = 0; i < 3; i++) {
          await payAffiliateAsGame(
            game, affiliate,
            amount, aliceCode, bob.address, lvl, true, 200
          );
        }

        const score = await affiliate.affiliateScore(lvl, await game.walletIdOf_g3120(alice.address));
        // Should be 3 x taperedOnce (post-taper accumulation)
        expect(score).to.equal(taperedOnce * 3n);
      });
    });

    describe("lootboxActivityScore parameter flow", function () {

      it("taper applies to the full scaled amount, accumulating with prior", async function () {
        const { affiliate, game, coin, alice, bob, aliceCode } =
          await loadFixture(deployWithAffiliateSetup);

        // First: 800,000 FLIP at 25% = 200,000 (no taper)
        await payAffiliateAsGame(
          game, affiliate,
          flip(800000), aliceCode, bob.address, 1, true, 0
        );

        // Second: 4,000,000 at 25% = 1,000,000 scaled; taper floor 25% -> 250,000
        await payAffiliateAsGame(
          game, affiliate,
          flip(4000000), aliceCode, bob.address, 1, true, LOOTBOX_TAPER_END_SCORE
        );

        const score = await affiliate.affiliateScore(1, await game.walletIdOf_g3120(alice.address));
        // 200,000 (untapered) + 250,000 (floored) = 450,000
        expect(score).to.equal(flip(450000));
      });
    });
  });

  // =========================================================================
  // Edge Cases & Combined Scenarios
  // =========================================================================
  describe("Edge Cases", function () {

    it("zero amount produces no commission and no revert", async function () {
      const { affiliate, game, coin, alice, bob, aliceCode } =
        await loadFixture(deployWithAffiliateSetup);

      await payAffiliateAsGame(
        game, affiliate,
        0n, aliceCode, bob.address, 1, true, 0
      );

      const score = await affiliate.affiliateScore(1, await game.walletIdOf_g3120(alice.address));
      expect(score).to.equal(0n);
    });

    it("very small amount (1 wei) does not revert", async function () {
      const { affiliate, game, coin, alice, bob, aliceCode } =
        await loadFixture(deployWithAffiliateSetup);

      // 1 wei * 2500 / 10000 = 0 (rounds to zero) -> returns early
      await payAffiliateAsGame(
        game, affiliate,
        1n, aliceCode, bob.address, 1, true, 0
      );

      const score = await affiliate.affiliateScore(1, await game.walletIdOf_g3120(alice.address));
      expect(score).to.equal(0n);
    });

    it("taper then kickback on the full scaled amount", async function () {
      const protocol = await loadFixture(deployFullProtocol);
      const { affiliate, game, coin, alice, bob } = protocol;

      // Create code with 10% kickback to observe payout differences
      const code = toBytes32("TEST10");
      await affiliate.connect(alice).createAffiliateCode(code, 10);
      await affiliate.connect(bob).referPlayer(code);

      // 4,000,000 FLIP at 25% = 1,000,000 scaled
      // Taper floor 25% -> 250,000, then 10% kickback = 25,000
      const kickback = await payAffiliateAsGameStatic(
        game, affiliate,
        flip(4000000), code, bob.address, 1, true, LOOTBOX_TAPER_END_SCORE
      );

      const expectedKickback = flip(25000);
      expect(kickback).to.equal(expectedKickback);
    });
  });
});
