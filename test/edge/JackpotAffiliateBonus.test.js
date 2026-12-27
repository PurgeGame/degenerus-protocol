import { expect } from "chai";
import hre from "hardhat";
import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import {
  deployFullProtocol,
  restoreAddresses,
} from "../helpers/deployFixture.js";
import {
  driveDailyCycle,
  ACTION_IDLE,
  ACTION_REQUEST_MIDDAY,
  ACTION_TERMINAL,
  ACTION_WAIT,
} from "../helpers/dailyCycle.js";
import {
  advanceToNextDay,
  getEvents,
  getLastVRFRequestId,
} from "../helpers/testUtils.js";
import {
  buyFullTickets,
  heavyPurchases,
  driveOneCycle,
  warmUpDay,
  driveToJackpotPhase,
} from "../helpers/jackpotDrive.js";

const ZERO_ADDRESS = hre.ethers.ZeroAddress;

/**
 * Affiliate Bonus in Standard Jackpot Mode
 *
 * The MintModule inflates freshFlip by 7/5 (level 0-3) or 3/2 (level 4+)
 * on the physical day before the final jackpot draw. This bonus must fire
 * correctly for both jackpot schedules:
 *
 *   Standard: counter=2, the third draw is next → bonus
 *   Turbo:      excluded by outer guard → no bonus
 *
 * Tests use separate buyers for baseline vs bonus day so each measurement is
 * an independent single-purchase basis.
 */
describe("JackpotAffiliateBonus", function () {
  this.timeout(300_000);

  after(function () {
    restoreAddresses();
  });

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  function toBytes32(str) {
    return hre.ethers.encodeBytes32String(str);
  }

  /**
   * Get the affiliate's RUNNING per-level total after a purchase tx.
   * AffiliateEarningsRecorded carries only the running `newTotal`, so a single call's
   * scaled FLIP is its delta — callers subtract the prior total. Every buyer here uses
   * the same code, so the totals accumulate across txs. Since scaling is linear (×bps),
   * the baseline/bonus ratio of those deltas equals the ratio of the underlying
   * freshFlip, so the 7/5 inflation check is preserved.
   */
  async function getAffiliateRunningTotal(tx, affiliate) {
    const events = await getEvents(tx, affiliate, "AffiliateEarningsRecorded");
    return events.length > 0 ? (events[events.length - 1].args.packed >> 24n) : null;
  }

  /** The affiliate level the running total of a purchase tx is kept under (low 24 bits). */
  async function getAffiliateLevelKey(tx, affiliate) {
    const events = await getEvents(tx, affiliate, "AffiliateEarningsRecorded");
    return events.length > 0 ? (events[events.length - 1].args.packed & 0xffffffn) : null;
  }

  /**
   * Run the miner on the current wall day until the daily request is made, without delivering
   * its word. `rngLocked()` is then true, and on the final jackpot day new tickets route to the
   * next level.
   */
  async function driveToPendingDailyRequest(game, signer, mockVRF, { maxCalls = 400 } = {}) {
    for (let i = 0; i < maxCalls; i++) {
      if (await game.rngLocked()) return;
      const action = await game.nextMinerAction();
      if (action === ACTION_IDLE || action === ACTION_REQUEST_MIDDAY || action === ACTION_TERMINAL) {
        throw new Error(`driveToPendingDailyRequest: no daily request came due (action ${action})`);
      }
      if (action === ACTION_WAIT) {
        // With the daily lock clear, only a non-daily request can be waiting.
        const id = await getLastVRFRequestId(mockVRF);
        await mockVRF.fulfillRandomWords(id, 0x5eedn + id);
        continue;
      }
      await game.connect(signer).mineRun(0, { gasLimit: 16_777_216 });
    }
    throw new Error(`driveToPendingDailyRequest: no daily request within ${maxCalls} calls`);
  }

  // ---------------------------------------------------------------------------
  // Fixtures
  // ---------------------------------------------------------------------------

  async function deployStandardWithAffiliate() {
    const protocol = await deployFullProtocol();
    const { affiliate, game, deployer, mockVRF, advanceModule, alice, bob, carol, dan, eve, others } = protocol;

    const aliceCode = toBytes32("ALICE");
    await affiliate.connect(alice).createAffiliateCode(aliceCode, 0);

    // Reserve others[12] and others[13] as test buyers with fresh per-referrer caps
    const buyerBaseline = others[12];
    const buyerBonus = others[13];
    await affiliate.connect(buyerBaseline).referPlayer(aliceCode);
    await affiliate.connect(buyerBonus).referPlayer(aliceCode);

    // Warm-up: consume day 2 so purchaseDays > 1 on next advance (avoids turbo)
    await warmUpDay(game, deployer, mockVRF, advanceModule, bob);

    // Heavy purchases → target met quickly → standard on next driveToJackpotPhase
    // Use others[0..11] (not 12-13 which are reserved for test purchases)
    const buyers = [carol, dan, eve, ...others.slice(0, 12)];
    await heavyPurchases(game, buyers);

    return { ...protocol, aliceCode, buyerBaseline, buyerBonus };
  }

  // ---------------------------------------------------------------------------
  // Standard mode (3 days): bonus fires on penultimate day
  // ---------------------------------------------------------------------------

  describe("standard mode (3 days)", function () {
    it("affiliate bonus inflates earnings by 7/5 on penultimate physical day", async function () {
      const { game, deployer, mockVRF, advanceModule, affiliate, buyerBaseline, buyerBonus, aliceCode } =
        await loadFixture(deployStandardWithAffiliate);

      const reached = await driveToJackpotPhase(game, deployer, mockVRF, advanceModule);
      expect(reached).to.equal(true, "Should reach jackpot phase");
      expect(await game.jackpotDuration()).to.equal(3, "Should be standard");

      // Remaining day 1 (no bonus): buyerBaseline purchases
      const tx1 = await buyFullTickets(game, buyerBaseline, 10, 0.1, aliceCode);
      const total1 = await getAffiliateRunningTotal(tx1, affiliate);
      expect(total1).to.not.be.null;
      const baseline = total1;
      expect(baseline).to.be.gt(0n, "Baseline freshFlip should be non-zero");

      // Advance to penultimate day (bonus expected)
      await driveOneCycle(game, deployer, mockVRF, advanceModule, 5000n);
      expect(await game.jackpotPhase()).to.equal(true, "Should still be in jackpot phase");

      // buyerBonus purchases same amount on bonus day
      const tx2 = await buyFullTickets(game, buyerBonus, 10, 0.1, aliceCode);
      const total2 = await getAffiliateRunningTotal(tx2, affiliate);
      expect(total2).to.not.be.null;
      const bonus = total2 - total1;
      expect(bonus).to.be.gt(0n, "Bonus day freshFlip should be non-zero");

      // Bonus day freshFlip should be 7/5 of baseline (same ETH → same base FLIP, inflated)
      const ratio = (bonus * 10000n) / baseline;
      expect(ratio).to.be.gte(13900n, "Standard bonus should inflate by ~7/5");
      expect(ratio).to.be.lte(14100n, "Standard bonus should inflate by ~7/5");
    });
  });

  // ---------------------------------------------------------------------------
  // Final draw requested: tickets route to the next level and earn no bonus
  // ---------------------------------------------------------------------------

  describe("final draw requested (3 days)", function () {
    it("tickets bought after the final draw's request earn no affiliate bonus", async function () {
      const { game, deployer, mockVRF, advanceModule, affiliate, buyerBaseline, buyerBonus, aliceCode, others } =
        await loadFixture(deployStandardWithAffiliate);
      const buyerFinal = others[14];
      await affiliate.connect(buyerFinal).referPlayer(aliceCode);

      const reached = await driveToJackpotPhase(game, deployer, mockVRF, advanceModule);
      expect(reached).to.equal(true, "Should reach jackpot phase");
      expect(await game.jackpotDuration()).to.equal(3, "Should be standard");

      // First jackpot day (no bonus): the 1x basis.
      const tx1 = await buyFullTickets(game, buyerBaseline, 10, 0.1, aliceCode);
      const total1 = await getAffiliateRunningTotal(tx1, affiliate);
      expect(total1).to.not.be.null;
      const baseline = total1;
      expect(baseline).to.be.gt(0n);

      // Day before the final draw: 7/5 (precondition, as in the standard-mode case).
      await driveOneCycle(game, deployer, mockVRF, advanceModule, 5000n);
      expect(await game.jackpotPhase()).to.equal(true, "Should still be in jackpot phase");
      const tx2 = await buyFullTickets(game, buyerBonus, 10, 0.1, aliceCode);
      const total2 = await getAffiliateRunningTotal(tx2, affiliate);
      expect(total2).to.not.be.null;
      const bonusRatio = ((total2 - total1) * 10000n) / baseline;
      expect(bonusRatio).to.be.gte(13900n, "precondition: the day before the final draw pays 7/5");
      expect(bonusRatio).to.be.lte(14100n, "precondition: the day before the final draw pays 7/5");

      // The final draw is requested and its word is not delivered yet.
      await advanceToNextDay();
      await driveToPendingDailyRequest(game, deployer, mockVRF);
      expect(await game.rngLocked()).to.equal(true, "daily request pending");
      expect(await game.jackpotPhase()).to.equal(true, "still in the jackpot phase");

      const tx3 = await buyFullTickets(game, buyerFinal, 10, 0.1, aliceCode);
      const total3 = await getAffiliateRunningTotal(tx3, affiliate);
      expect(total3).to.not.be.null;
      expect(await getAffiliateLevelKey(tx3, affiliate)).to.equal(
        await getAffiliateLevelKey(tx2, affiliate),
        "same affiliate level, so the running totals subtract"
      );
      const finalRatio = ((total3 - total2) * 10000n) / baseline;
      expect(finalRatio).to.be.gte(9900n, "no bonus once the final draw is requested");
      expect(finalRatio).to.be.lte(10100n, "no bonus once the final draw is requested");

      // The pending request was the final draw's: delivering it ends the jackpot phase.
      await driveDailyCycle(game, deployer, mockVRF, advanceModule, 6000n);
      expect(await game.jackpotPhase()).to.equal(false, "the pending request was the final draw's");
    });
  });
});
