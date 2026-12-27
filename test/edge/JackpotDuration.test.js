import { expect } from "chai";
import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import {
  deployFullProtocol,
  restoreAddresses,
} from "../helpers/deployFixture.js";
import { driveDailyCycle } from "../helpers/dailyCycle.js";
import {
  advanceToNextDay,
  ZERO_BYTES32,
} from "../helpers/testUtils.js";
import {
  buyFullTickets,
  heavyPurchases,
  driveOneCycle,
  warmUpDay,
  driveToJackpotPhase,
} from "../helpers/jackpotDrive.js";

/**
 * Jackpot Duration Tests (Standard / Turbo)
 *
 * jackpotDuration() returns 3 by default and 1 while turbo is selected:
 *
 *   Standard (3 physical days):
 *     Every non-turbo level, regardless of how long the purchase target takes.
 *     Counter 0→1→2→3: early-bird day, doubled middle day, final pool payout.
 *     Jackpot→purchase housekeeping folds into the last jackpot day.
 *
 *   Turbo (1 physical day):
 *     Target already met when purchaseDays ≤ 1 (checked at top of mineFlip).
 *     Counter 0→1 in one physical day.
 *     Entire jackpot completes via same-day advance cycles. BAF levels arm
 *     at purchase-day settlement to preserve their last-purchase window.
 *
 * purchaseStartDay is initialized to day 1 at deploy. The first advance on
 * day 2 can trigger turbo; later targets always select the three-day schedule.
 */
describe("JackpotDuration", function () {
  this.timeout(300_000);

  after(function () {
    restoreAddresses();
  });

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  /**
   * Count the number of daily jackpot cycles remaining in the current jackpot phase.
   * Returns the count when the phase ends (jackpotPhase() becomes false).
   *
   * Important: driveToJackpotPhase already processes jackpot day 1,
   * so this counts REMAINING days. Total physical jackpot days =
   * 1 (consumed by driveToJackpotPhase) + countJackpotPhaseDays().
   */
  async function countJackpotPhaseDays(game, deployer, mockVRF, advanceModule) {
    let dayCount = 0;
    for (let day = 0; day < 12; day++) {
      await driveOneCycle(
        game,
        deployer,
        mockVRF,
        advanceModule,
        BigInt(day * 2000 + 99)
      );
      dayCount++;
      if (!(await game.jackpotPhase())) return dayCount;
    }
    return dayCount; // Phase didn't end within 12 days (unexpected)
  }

  // ---------------------------------------------------------------------------
  // Initial state
  // ---------------------------------------------------------------------------

  describe("initial state", function () {
    it("jackpotDuration is 3 on deploy", async function () {
      const { game } = await loadFixture(deployFullProtocol);
      expect(await game.jackpotDuration()).to.equal(3);
    });
  });

  // ---------------------------------------------------------------------------
  // Standard schedule: the level advances once the three days complete
  // ---------------------------------------------------------------------------

  describe("standard mode via early target (3 days)", function () {
    it("level advances after standard jackpot completes", async function () {
      const { game, deployer, mockVRF, advanceModule, alice, bob, carol, dan, eve, others } =
        await loadFixture(deployFullProtocol);

      // Warm-up to avoid turbo
      await warmUpDay(game, deployer, mockVRF, advanceModule, alice);

      const buyers = [bob, carol, dan, eve, ...others.slice(0, 15)];
      await heavyPurchases(game, buyers);

      const levelBefore = await game.currentLvl();
      // Drive standard jackpot to completion
      const reached = await driveToJackpotPhase(game, deployer, mockVRF, advanceModule);
      expect(reached).to.equal(true, "Should reach jackpot phase");
      expect(await game.jackpotDuration()).to.equal(3);
      await countJackpotPhaseDays(game, deployer, mockVRF, advanceModule);
      const levelAfter = await game.currentLvl();

      expect(levelAfter).to.be.gt(levelBefore, "Level should advance after standard");
    });
  });

  // ---------------------------------------------------------------------------
  // Purchase duration never selects a five-day jackpot
  // ---------------------------------------------------------------------------

  describe("three-day schedule across purchase durations", function () {
    for (const purchaseDays of [2, 3, 4, 30]) {
      it(`target met on purchase day ${purchaseDays} still takes exactly 3 jackpot days`, async function () {
        const { game, deployer, mockVRF, advanceModule, alice, bob, carol, dan, eve, others } =
          await loadFixture(deployFullProtocol);

        // Keep the pool below target through the requested purchase duration.
        for (let day = 1; day < purchaseDays; day++) {
          await buyFullTickets(game, alice, 10, 0.1);
          await driveOneCycle(game, deployer, mockVRF, advanceModule, BigInt(day * 1000));
          expect(await game.jackpotPhase()).to.equal(false);
          expect(await game.currentLvl()).to.equal(0n);
        }
        await heavyPurchases(game, [bob, carol, dan, eve, ...others.slice(0, 15)]);

        // The target-met settlement must select the three-day schedule.
        await driveOneCycle(game, deployer, mockVRF, advanceModule, 41n);
        expect((await game.purchaseInfo_g1027()).lastPurchaseDay_).to.equal(true);
        expect(await game.jackpotDuration()).to.equal(3);

        const reached = await driveToJackpotPhase(game, deployer, mockVRF, advanceModule);
        expect(reached).to.equal(true);
        expect(await game.jackpotDuration()).to.equal(3);
        expect(await game.currentPrizePoolView()).to.be.gt(0n);

        // Entry already paid day one (counter 0→1); two days remain (1→2→3).
        const remainingDays = await countJackpotPhaseDays(game, deployer, mockVRF, advanceModule);
        expect(remainingDays).to.equal(2, "Exactly three physical jackpot days including entry");
        expect(await game.currentPrizePoolView()).to.equal(0n);
        expect(await game.jackpotPhase()).to.equal(false);
        expect(await game.jackpotDuration()).to.equal(3);
      });
    }
  });

  // ---------------------------------------------------------------------------
  // Turbo mode (1 day) — 1 day per level
  // ---------------------------------------------------------------------------

  describe("turbo mode (1 day)", function () {
    /**
     * Run same-day advance cycles until the game exits jackpot phase or level
     * advances. Does NOT call advanceToNextDay between cycles — every call
     * lands on the same physical day. Returns the number of same-day cycles
     * required to transition back to the next purchase phase.
     */
    async function drainTurboSameDay(game, deployer, mockVRF, advanceModule, word) {
      let cycles = 0;
      for (let i = 0; i < 40; i++) {
        await driveDailyCycle(game, deployer, mockVRF, advanceModule, word + BigInt(i));
        cycles++;
        if (!(await game.jackpotPhase())) return cycles;
      }
      return cycles;
    }

    it("turbo completes an entire level within a single physical day", async function () {
      const { game, deployer, mockVRF, advanceModule, alice, bob, carol, dan, eve, others } =
        await loadFixture(deployFullProtocol);

      const buyers = [alice, bob, carol, dan, eve, ...others.slice(0, 15)];
      await heavyPurchases(game, buyers);

      const levelBefore = await game.currentLvl();

      // Single advanceToNextDay → day 2, purchaseDays=1 → turbo path eligible.
      await advanceToNextDay();
      await drainTurboSameDay(game, deployer, mockVRF, advanceModule, 42n);

      // Level advanced, phase is back to purchase — all within one day. The
      // turbo flag survives phase end as the coinflip bonus-day latch (the
      // collapsed phase never spans a flip settlement, so the bonus shifts to
      // the next level's first purchase day).
      expect(await game.currentLvl()).to.equal(levelBefore + 1n, "Level should advance by 1");
      expect(await game.jackpotPhase()).to.equal(false, "Should be back in purchase phase");
      expect(await game.jackpotDuration()).to.equal(3);
      expect((BigInt(await game.extsload_g2807007(ZERO_BYTES32)) >> 184n) & 2n).to.equal(2n, "Turbo bonus remains owed");

      // The next (normal) purchase day's settlement consumes the latch.
      await advanceToNextDay();
      await driveDailyCycle(game, deployer, mockVRF, advanceModule, 4242n);
      expect(await game.jackpotDuration()).to.equal(3,
        "Latch consumed by the next purchase day's settlement");
    });

    it("two consecutive turbo levels complete in 2 physical days (1 day per level)", async function () {
      const { game, deployer, mockVRF, advanceModule, alice, bob, carol, dan, eve, others } =
        await loadFixture(deployFullProtocol);

      const buyers = [alice, bob, carol, dan, eve, ...others.slice(0, 15)];
      await heavyPurchases(game, buyers);

      const levelBefore = await game.currentLvl();

      // Level 1 turbo (day 2, purchaseDays=1)
      await advanceToNextDay();
      await drainTurboSameDay(game, deployer, mockVRF, advanceModule, 42n);
      expect(await game.currentLvl()).to.equal(levelBefore + 1n);
      // Bonus-day latch armed; the next day is itself a last-purchase (turbo)
      // day, so the latch defers rather than consuming.
      expect(await game.jackpotDuration()).to.equal(3);

      // Fund the next level's pool so the target is already met when the
      // next purchase phase's first advance runs.
      await heavyPurchases(game, buyers);

      // Level 2 turbo: next physical day, purchaseDays=1 again since
      // purchaseStartDay was set to the previous turbo day.
      await advanceToNextDay();
      await drainTurboSameDay(game, deployer, mockVRF, advanceModule, 777n);

      expect(await game.currentLvl()).to.equal(levelBefore + 2n, "Second level should also advance");
      expect(await game.jackpotPhase()).to.equal(false);
      // Chain latch still armed after the second collapse; the first normal
      // purchase day settles and consumes it.
      expect(await game.jackpotDuration()).to.equal(3);

      await advanceToNextDay();
      await driveDailyCycle(game, deployer, mockVRF, advanceModule, 7777n);
      expect(await game.jackpotDuration()).to.equal(3,
        "Deferred chain latch consumed on the first normal purchase day");
    });
  });
});
