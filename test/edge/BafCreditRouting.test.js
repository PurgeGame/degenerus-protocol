import { completeLogicalDay, setPackedField } from "../helpers/logicalDayFixture.js";
import { expect } from "chai";
import hre from "hardhat";
import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import {
  deployFullProtocol,
  restoreAddresses,
} from "../helpers/deployFixture.js";
import { flip, getEvents } from "../helpers/testUtils.js";

/**
 * BafCreditRouting — verifies BAF credit routing in the Coinflip claim path (CoinflipCore):
 *   - cursor >= bafResolvedDay (INCLUSIVE by design: a flip that resolved ON
 *           the BAF day — staked the day before — seeds the NEXT bracket via
 *           claim-time routing; no flip day is score-dead)
 *   - the bracket keys off storage `level`, which prepareRequestBoundary raises together
 *           with rngLockedFlag and the resolution day (beginBafOn): a claim after the x10
 *           request needs no lock, scores only wins from that day on, and records them to
 *           the next bracket
 *   - in the jackpot phase after a BAF draw, credit routes to the bracket of level + 1
 *           on x10 eras (day-D wins claimed during the jackpot phase do not land in the
 *           bracket that just resolved)
 *   - deposits carry no level-based lock
 *
 * STRATEGY:
 *   The routing is what stops players from
 *   writing into bafTotals[N] between the daily RNG request and the bracket's resolution (the
 *   consolidation and the award stage that draws from the frozen bracket
 *   through bafPairWinners / bafHeadWinner until finalizeBaf). We verify it
 *   directly: drive the game one day cycle organically so alice has a winning claimable
 *   flip + claimableStored, then overwrite `level` in the game's packed state and
 *   assert the claim records to the next bracket (level=10) or the usual one (level=0, 7).
 *
 *   We do NOT drive organically to level 10 because that costs hundreds of mineFlip
 *   iterations per test; the Foundry fuzz BafRebuyReconciliation.t.sol uses the same
 *   pattern (`vm.store`) for the same reason.
 */
describe("BafCreditRouting", function () {
  this.timeout(180_000);

  const BOB_ID = 500n;

  after(function () {
    restoreAddresses();
  });

  async function mintFlipToAlice(coin, coinflip, alice, amount = flip(10000)) {
    const minterAddr = await coinflip.getAddress();
    await hre.ethers.provider.send("hardhat_setBalance", [
      minterAddr,
      "0x1000000000000000000",
    ]);
    await hre.ethers.provider.send("hardhat_impersonateAccount", [minterAddr]);
    const minterSigner = await hre.ethers.getSigner(minterAddr);
    await coin.connect(minterSigner).mintForGame_g152734(alice.address, amount);
    await hre.ethers.provider.send("hardhat_stopImpersonatingAccount", [
      minterAddr,
    ]);
  }

  /**
   * Set up alice with a winning claimable flip:
   *   - mint FLIP to alice
   *   - alice deposits coinflip stake during day N
   *   - mineFlip + fulfill VRF with odd word → day N+1 resolves as a win
   *   - drive cycle to completion (RNG unlocked)
   * Returns the day index of the winning flip.
   */
  async function setupAliceWinningFlip(fixture) {
    const { game, coin, coinflip, deployer, mockVRF, alice, vault } = fixture;

    await mintFlipToAlice(coin, coinflip, alice);

    // alice places a coinflip stake (deposit). This routes the FLIP into the
    // coinflipBalance[nextDay][alice] mapping.
    await coinflip
      .connect(alice)
      .playCoinflip(0, flip(100));

    // Drive day cycle with winning flip word (bit 0 = 1).
    await completeLogicalDay(game, deployer, mockVRF, 0xdeadbeefn);

    expect(await game.rngLocked()).to.equal(false);

    // Scan resolved days for the winning flip — coinflipDayResult only has win=true
    // for days where the daily VRF word's bit 0 was 1.
    const currentDay = Number(await game.currentDayView_g542950());
    for (let d = currentDay; d >= 1; d--) {
      const res = await coinflip.getCoinflipDayResult(d);
      if (res.win) return d;
    }
    throw new Error("No winning coinflip day found in setup");
  }

  /** Claim alice's resolved flips and return the BafFlipRecorded events for her wallet id. */
  async function claimAliceBafEvents({ game, coinflip, jackpots, alice }) {
    const tx = await coinflip.connect(alice).claimCoinflips(0, flip(10000));
    const events = await getEvents(tx, jackpots, "BafFlipRecorded");
    const aliceId = await game.walletIdOf_g3120(alice.address);
    return events.filter((e) => e.args.id === aliceId);
  }

  // =========================================================================
  // Claims and deposits inside the x10 RNG window
  // =========================================================================
  describe("x10 RNG window", function () {
    it("[03a] claim FLOWS between the x10 request and its word, and an older win scores NO bracket", async function () {
      // The request raises the level, takes the lock and stamps its own day as the
      // resolution day in one call. A claim in this window is paid in full, but every
      // win it settles is from an earlier day: the closing bracket is state the pending
      // draw reads, and the next bracket counts only from the stamped day on.
      const fixture = await loadFixture(deployFullProtocol);
      const { game, coin, alice, jackpots } = fixture;

      const winningDay = await setupAliceWinningFlip(fixture);

      // Simulate the era-10 RNG-wait window: level was bumped to 10 in
      // prepareRequestBoundary atomically with rngLockedFlag, and the request's day,
      // the one after alice's win, was stamped. jackpotPhaseFlag stays false.
      await setPackedField(jackpots, "lastBafResolvedDay", Number(winningDay) + 1, "DegenerusJackpots");
      await setPackedField(game, "level", 10);
      await setPackedField(game, "lastPurchaseDay", true);
      await setPackedField(game, "rngLockedFlag", true);
      await setPackedField(game, "jackpotPhaseFlag", false);

      // Confirm the external view returns the window state.
      const info = await game.purchaseInfo_g1027();
      expect(info.inJackpotPhase).to.equal(false);
      expect(info.lastPurchaseDay_).to.equal(true);
      expect(info.rngLocked_).to.equal(true);
      expect(info.lvl).to.equal(10n); // the game level itself, not level + 1
      expect(await game.currentLvl()).to.equal(10n);

      const balBefore = await coin.balanceOf(alice.address);
      const aliceEvents = await claimAliceBafEvents(fixture);
      expect(await coin.balanceOf(alice.address)).to.be.gt(balBefore);
      expect(aliceEvents.length).to.equal(0);
    });

    it("[03a2] the BAF day's own win, claimed before consolidation, records to the NEXT bracket", async function () {
      // Once the word is applied the request day's flip is claimable, still under level 10,
      // the lock and lastPurchaseDay. It is the first day the next bracket counts.
      const fixture = await loadFixture(deployFullProtocol);
      const { game, coin, alice, jackpots } = fixture;

      const winningDay = await setupAliceWinningFlip(fixture);
      await setPackedField(jackpots, "lastBafResolvedDay", winningDay, "DegenerusJackpots");
      await setPackedField(game, "level", 10);
      await setPackedField(game, "lastPurchaseDay", true);
      await setPackedField(game, "rngLockedFlag", true);
      await setPackedField(game, "jackpotPhaseFlag", false);

      const balBefore = await coin.balanceOf(alice.address);
      const aliceEvents = await claimAliceBafEvents(fixture);
      expect(await coin.balanceOf(alice.address)).to.be.gt(balBefore);
      expect(aliceEvents.length).to.be.gte(1);
      expect(aliceEvents[0].args.lvl).to.equal(20n); // level 10 window -> bracket 20
    });

    it("[03b] deposit FLOWS under the same state (no deposit-level lock)", async function () {
      // A deposit on day N writes board[N+1], read by a word not requested until
      // day N+1 — so deposits are freeze-safe through every RNG lock. A claim flows
      // too ([03a]).
      const fixture = await loadFixture(deployFullProtocol);
      const { game, coinflip, coin, alice, vault } = fixture;

      await mintFlipToAlice(coin, coinflip, alice);

      await setPackedField(game, "level", 10);
      await setPackedField(game, "lastPurchaseDay", true);
      await setPackedField(game, "rngLockedFlag", true);
      await setPackedField(game, "jackpotPhaseFlag", false);

      await expect(
        coinflip
          .connect(alice)
          .playCoinflip(0, flip(100))
      ).to.not.be.reverted;
    });
  });

  // =========================================================================
  // Normal sub-x10 claim emits BafFlipRecorded for the right bracket
  // =========================================================================
  describe("routing in normal purchase phase", function () {
    it("[01] level=0 purchase claim credits bracket 10 (_bafBracketLevel(1)=10)", async function () {
      const fixture = await loadFixture(deployFullProtocol);
      await setupAliceWinningFlip(fixture);

      // Default state from setupAliceWinningFlip: level=0, !jackpotPhase.
      // _bafBracketLevel(level + 1 = 1) = 10.
      const aliceEvents = await claimAliceBafEvents(fixture);

      // Expect at least one BafFlipRecorded for alice into bracket 10.
      expect(aliceEvents.length).to.be.gte(1);
      expect(aliceEvents[0].args.lvl).to.equal(10n);
      expect(aliceEvents[0].args.amount).to.be.gt(0n);
    });
  });

  // =========================================================================
  // Mid-bracket jackpot phase
  // =========================================================================
  describe("non-x10 jackpot-phase routing", function () {
    it("[07] claim at level=7 + jackpotPhase + rngLocked credits bracket 10", async function () {
      const fixture = await loadFixture(deployFullProtocol);
      const { game } = fixture;

      await setupAliceWinningFlip(fixture);

      // Era-7 jackpot phase under the daily lock (no BAF resolves at era 7 — only x10 eras have BAF).
      // _bafBracketLevel(level + 1 = 8) = 10 (the still-open bracket).
      await setPackedField(game, "level", 7);
      await setPackedField(game, "jackpotPhaseFlag", true);
      await setPackedField(game, "lastPurchaseDay", false);
      await setPackedField(game, "rngLockedFlag", true);

      const aliceEvents = await claimAliceBafEvents(fixture);
      expect(aliceEvents.length).to.be.gte(1);
      expect(aliceEvents[0].args.lvl).to.equal(10n);
    });
  });

  // =========================================================================
  // markBafSkippedAt path routes identically to the beginBafOn path
  // =========================================================================
  describe("markBafSkippedAt routing equivalence", function () {
    it("[08] markBafSkippedAt bumps lastBafResolvedDay; day-D claims seed bracket 20, like the beginBafOn path", async function () {
      const fixture = await loadFixture(deployFullProtocol);
      const { game, jackpots } = fixture;

      const winningDay = await setupAliceWinningFlip(fixture);
      const gameAddr = await game.getAddress();

      // Impersonate the game contract to call markBafSkippedAt (onlyGame modifier).
      await hre.ethers.provider.send("hardhat_setBalance", [
        gameAddr,
        "0x1000000000000000000",
      ]);
      await hre.ethers.provider.send("hardhat_impersonateAccount", [gameAddr]);
      const gameSigner = await hre.ethers.getSigner(gameAddr);

      const dayBefore = await jackpots.getLastBafResolvedDay();
      const skipTx = await jackpots.connect(gameSigner).markBafSkippedAt(10, await game.currentDayView_g542950());
      await skipTx.wait();

      await hre.ethers.provider.send("hardhat_stopImpersonatingAccount", [
        gameAddr,
      ]);

      // BafSkipped event should have fired for bracket 10.
      const skipEvents = await getEvents(skipTx, jackpots, "BafSkipped");
      expect(skipEvents.length).to.equal(1);
      expect(skipEvents[0].args.lvl).to.equal(10n);

      // lastBafResolvedDay must have advanced to "today" (currentDayView_g542950).
      const dayAfter = await jackpots.getLastBafResolvedDay();
      expect(dayAfter).to.be.gte(dayBefore);
      const currentDay = await game.currentDayView_g542950();
      expect(dayAfter).to.equal(currentDay);

      // Day-D claim post-skip: the skip bumped lastBafResolvedDay to the same
      // boundary the resolved path uses, and the inclusive filter treats both
      // branches identically — a flip that resolved ON the (skipped) BAF day
      // seeds the next bracket.
      expect(currentDay).to.equal(BigInt(winningDay));
      await setPackedField(game, "level", 10);
      await setPackedField(game, "jackpotPhaseFlag", true); // post-skip phase
      await setPackedField(game, "lastPurchaseDay", false);
      await setPackedField(game, "rngLockedFlag", false);

      const aliceEvents = await claimAliceBafEvents(fixture);
      // Identical boundary rule to the resolved path: credited to bracket 20.
      expect(aliceEvents.length).to.be.gte(1);
      expect(aliceEvents[0].args.lvl).to.equal(20n);
    });
  });

  // =========================================================================
  // Claims during the BAF award stage leave the resolving bracket frozen
  // =========================================================================
  describe("award-stage claims", function () {
    it("[09] claim during the award stage (level=10 + jackpotPhase + rngLocked) records to bracket 20; bracket 10's draw is unchanged", async function () {
      const fixture = await loadFixture(deployFullProtocol);
      const { game, coinflip, jackpots } = fixture;

      const winningDay = await setupAliceWinningFlip(fixture);

      // Bracket 10 holds a scored bettor (bob) when its award stage opens.
      const coinflipAddr = await coinflip.getAddress();
      await hre.ethers.provider.send("hardhat_setBalance", [coinflipAddr, "0x1000000000000000000"]);
      await hre.ethers.provider.send("hardhat_impersonateAccount", [coinflipAddr]);
      const coinflipSigner = await hre.ethers.getSigner(coinflipAddr);
      await jackpots.connect(coinflipSigner).recordBafFlip(BOB_ID, 10, flip(500));
      await hre.ethers.provider.send("hardhat_stopImpersonatingAccount", [coinflipAddr]);

      // The award stage runs after consolidation, inside the jackpot phase, under the
      // daily lock: level=10, jackpotPhase=true, lastPurchaseDay=false, rngLocked=true.
      // The bracket resolved the day before alice's win, so her win still counts.
      await setPackedField(jackpots, "lastBafResolvedDay", winningDay - 1, "DegenerusJackpots");
      await setPackedField(game, "level", 10);
      await setPackedField(game, "jackpotPhaseFlag", true);
      await setPackedField(game, "lastPurchaseDay", false);
      await setPackedField(game, "rngLockedFlag", true);

      const word = 42n;
      const headBefore = await jackpots.bafHeadWinner(10, word, 0);
      const roundsBefore = [];
      for (let p = 0; p < 24; p++) roundsBefore.push((await jackpots.bafPairWinners(10, word, p, 48, [0, 64, 128]))[0]);
      expect(headBefore).to.equal(BOB_ID);

      const aliceEvents = await claimAliceBafEvents(fixture);
      expect(aliceEvents.length).to.be.gte(1);
      expect(aliceEvents[0].args.lvl).to.equal(20n);

      // Every bracket-10 slot the remaining award groups draw reads as before the claim.
      expect(await jackpots.bafHeadWinner(10, word, 0)).to.equal(headBefore);
      for (let p = 0; p < 24; p++) {
        const [pair] = await jackpots.bafPairWinners(10, word, p, 48, [0, 64, 128]);
        for (let i = 0; i < 4; i++) expect(pair[i]).to.equal(roundsBefore[p][i]);
      }
    });
  });
});
