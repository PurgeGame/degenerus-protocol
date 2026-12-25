import { completeLogicalDay } from "../helpers/logicalDayFixture.js";
import { compiledStorageSlot } from "../helpers/storageLayout.js";
import { expect } from "chai";
import hre from "hardhat";
import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import {
  deployFullProtocol,
  restoreAddresses,
} from "../helpers/deployFixture.js";
import {
  eth,
  flip,
  advanceToNextDay,
  getEvents,
  getLastVRFRequestId,
  ZERO_BYTES32,
} from "../helpers/testUtils.js";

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
 *   flip + claimableStored, then overwrite the `level` byte in slot 0 of the game's
 *   packed state and assert the claim records to the next bracket (level=10) or the usual one (level=5).
 *
 *   We do NOT drive organically to level 10 because that costs hundreds of mineFlip
 *   iterations per test; the Foundry fuzz BafRebuyReconciliation.t.sol uses the same
 *   pattern (`vm.store`) for the same reason.
 *
 *   The cursor>=bafResolvedDay filter and the bafLevel override at jackpot phase are
 *   covered by separate `describe` blocks that seed lastBafResolvedDay directly.
 *
 * STORAGE LAYOUT REMINDERS (per DegenerusGameStorage.sol header):
 *   Slot 0 packing (bytes, LSB-first; authoritative forge inspect storageLayout):
 *     [0:3]   purchaseStartDay   uint24
 *     [3:6]   dailyIdx           uint24
 *     [6:12]  rngRequestTime     uint48
 *     [12:15] level              uint24   <-- we overwrite this
 *     [15]    jackpotPhaseFlag   bool
 *     [16]    jackpotCounter     uint8
 *     [17]    lastPurchaseDay    bool
 *     [18]    decWindowOpen      bool
 *     [19]    rngLockedFlag      bool
 *     ...
 *
 *   DegenerusJackpots layout (authoritative forge inspect storageLayout):
 *     slot 0: bafPlayer mapping
 *     slot 1: bafTop mapping
 *     slot 2: bafLevel mapping
 *     slot 3: lastBafResolvedDay (uint24, offset 0), bafTopLevels (uint96, offset 3)
 */
describe("BafCreditRouting", function () {
  this.timeout(180_000);

  const BOB_ID = 500n;

  after(function () {
    restoreAddresses();
  });

  const SLOT0 = "0x" + "0".repeat(64);


  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  /** Read packed slot 0 of the game and return it as a BigInt. */
  async function readSlot0(gameAddr) {
    const raw = await hre.ethers.provider.getStorage(gameAddr, SLOT0);
    return BigInt(raw);
  }

  /** Pack the level uint24 into bytes [12:15] of slot 0 and write it back. */
  async function setLevel(gameAddr, newLevel) {
    const current = await readSlot0(gameAddr);
    const LEVEL_MASK = ((1n << 24n) - 1n) << 96n;
    const cleared = current & ~LEVEL_MASK;
    const updated = cleared | ((BigInt(newLevel) & ((1n << 24n) - 1n)) << 96n);
    await hre.network.provider.send("hardhat_setStorageAt", [
      gameAddr,
      SLOT0,
      "0x" + updated.toString(16).padStart(64, "0"),
    ]);
  }

  /** Toggle a single-byte boolean in slot 0 at the given byte offset. */
  async function setSlot0Bool(gameAddr, byteOffset, value) {
    const current = await readSlot0(gameAddr);
    const BIT_OFFSET = BigInt(byteOffset * 8);
    const BYTE_MASK = 0xffn << BIT_OFFSET;
    const cleared = current & ~BYTE_MASK;
    const updated = cleared | (value ? 1n << BIT_OFFSET : 0n);
    await hre.network.provider.send("hardhat_setStorageAt", [
      gameAddr,
      SLOT0,
      "0x" + updated.toString(16).padStart(64, "0"),
    ]);
  }

  /** Set lastBafResolvedDay (uint24 at slot 3), preserving the packed board tags. */
  async function setLastBafResolvedDay(jackpotsAddr, day) {
    const LAST_BAF_RESOLVED_DAY_SLOT = hre.ethers.toBeHex(await compiledStorageSlot("lastBafResolvedDay", "DegenerusJackpots"), 32);
    const before = BigInt(await hre.ethers.provider.getStorage(jackpotsAddr, LAST_BAF_RESOLVED_DAY_SLOT));
    const mask = (1n << 24n) - 1n;
    const value = "0x" + ((before & ~mask) | (BigInt(day) & mask)).toString(16).padStart(64, "0");
    await hre.network.provider.send("hardhat_setStorageAt", [
      jackpotsAddr,
      LAST_BAF_RESOLVED_DAY_SLOT,
      value,
    ]);
  }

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

  /** Drive one full daily VRF cycle with a winning daily-flip word (bit 0 = 1). */
  async function driveDailyCycleWinningFlip(game, deployer, mockVRF, word) {
    if ((word & 1n) === 0n) {
      throw new Error("word must be odd for a winning daily flip");
    }
    await completeLogicalDay(game, deployer, mockVRF, word);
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
    await driveDailyCycleWinningFlip(game, deployer, mockVRF, 0xdeadbeefn);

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

  // =========================================================================
  // Lock predicate (the security-critical fix)
  // =========================================================================
  describe("lock predicate", function () {
    it("[03a] claim FLOWS between the x10 request and its word, and an older win scores NO bracket", async function () {
      // The request raises the level, takes the lock and stamps its own day as the
      // resolution day in one call. A claim in this window is paid in full, but every
      // win it settles is from an earlier day: the closing bracket is state the pending
      // draw reads, and the next bracket counts only from the stamped day on.
      const fixture = await loadFixture(deployFullProtocol);
      const { game, coinflip, coin, alice } = fixture;

      const winningDay = await setupAliceWinningFlip(fixture);
      const gameAddr = await game.getAddress();

      // Simulate the era-10 RNG-wait window: level was bumped to 10 in
      // prepareRequestBoundary atomically with rngLockedFlag, and the request's day,
      // the one after alice's win, was stamped. jackpotPhaseFlag stays false.
      await setLastBafResolvedDay(await fixture.jackpots.getAddress(), Number(winningDay) + 1);
      await setLevel(gameAddr, 10);
      await setSlot0Bool(gameAddr, 17, true); // lastPurchaseDay
      await setSlot0Bool(gameAddr, 19, true); // rngLockedFlag
      await setSlot0Bool(gameAddr, 15, false); // jackpotPhaseFlag = false

      // Confirm the external view returns the window state. With the OLD predicate
      // (purchaseLevel_ % 10 == 0) this would mis-fire: purchaseLevel_ = level + 1 = 11.
      // With the FIXED predicate (cachedLevel % 10 == 0) the lock fires correctly.
      const info = await game.purchaseInfo_g1027();
      expect(info.inJackpotPhase).to.equal(false);
      expect(info.lastPurchaseDay_).to.equal(true);
      expect(info.rngLocked_).to.equal(true);
      expect(info.lvl).to.equal(10n); // purchaseInfo_g1027.lvl now returns the actual game level (not level+1)
      expect(await game.currentLvl()).to.equal(10n);

      const balBefore = await coin.balanceOf(alice.address);
      const tx = await coinflip
        .connect(alice)
        .claimCoinflips(0, flip(10000));
      expect(await coin.balanceOf(alice.address)).to.be.gt(balBefore);
      const events = await getEvents(tx, fixture.jackpots, "BafFlipRecorded");
      const aliceId = await fixture.game.walletIdOf_g3120(alice.address);
      expect(events.filter((e) => e.args.id === aliceId).length).to.equal(0);
    });

    it("[03a2] the BAF day's own win, claimed before consolidation, records to the NEXT bracket", async function () {
      // Once the word is applied the request day's flip is claimable, still under level 10,
      // the lock and lastPurchaseDay. It is the first day the next bracket counts.
      const fixture = await loadFixture(deployFullProtocol);
      const { game, coinflip, coin, alice } = fixture;

      const winningDay = await setupAliceWinningFlip(fixture);
      const gameAddr = await game.getAddress();
      await setLastBafResolvedDay(await fixture.jackpots.getAddress(), Number(winningDay));
      await setLevel(gameAddr, 10);
      await setSlot0Bool(gameAddr, 17, true); // lastPurchaseDay
      await setSlot0Bool(gameAddr, 19, true); // rngLockedFlag
      await setSlot0Bool(gameAddr, 15, false); // jackpotPhaseFlag

      const balBefore = await coin.balanceOf(alice.address);
      const tx = await coinflip
        .connect(alice)
        .claimCoinflips(0, flip(10000));
      expect(await coin.balanceOf(alice.address)).to.be.gt(balBefore);
      const events = await getEvents(tx, fixture.jackpots, "BafFlipRecorded");
      const aliceId = await fixture.game.walletIdOf_g3120(alice.address);
      const aliceEvents = events.filter((e) => e.args.id === aliceId);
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
      const gameAddr = await game.getAddress();

      await setLevel(gameAddr, 10);
      await setSlot0Bool(gameAddr, 17, true);
      await setSlot0Bool(gameAddr, 19, true);
      await setSlot0Bool(gameAddr, 15, false);

      await expect(
        coinflip
          .connect(alice)
          .playCoinflip(0, flip(100))
      ).to.not.be.reverted;
    });

    it("[03c] claim does NOT revert when level is bumped but lastPurchaseDay is false", async function () {
      const fixture = await loadFixture(deployFullProtocol);
      const { game, coinflip, alice } = fixture;

      await setupAliceWinningFlip(fixture);
      const gameAddr = await game.getAddress();

      // Set level to 10 but DO NOT flip lastPurchaseDay. The lock requires all
      // four conditions to be true together — this proves the predicate is a
      // conjunction, not just a level check.
      await setLevel(gameAddr, 10);
      await setSlot0Bool(gameAddr, 17, false); // lastPurchaseDay
      await setSlot0Bool(gameAddr, 19, false); // rngLockedFlag
      await setSlot0Bool(gameAddr, 15, false); // jackpotPhaseFlag

      await expect(
        coinflip.connect(alice).claimCoinflips(0, flip(10000))
      ).to.not.be.reverted;
    });
  });

  // =========================================================================
  // Non-x10 RNG-wait window does NOT lock
  // =========================================================================
  describe("non-x10 wait window", function () {
    it("[04a] claim succeeds when level=5 + rngLocked + lastPurchaseDay (era 5 has no BAF)", async function () {
      const fixture = await loadFixture(deployFullProtocol);
      const { game, coinflip, alice } = fixture;

      await setupAliceWinningFlip(fixture);
      const gameAddr = await game.getAddress();

      await setLevel(gameAddr, 5);
      await setSlot0Bool(gameAddr, 17, true);
      await setSlot0Bool(gameAddr, 19, true);
      await setSlot0Bool(gameAddr, 15, false);

      // The predicate (level % 10 == 0) is false at level 5 — claim proceeds.
      await expect(
        coinflip.connect(alice).claimCoinflips(0, flip(10000))
      ).to.not.be.reverted;
    });

    it("[04b] deposit succeeds when level=5 + rngLocked + lastPurchaseDay", async function () {
      const fixture = await loadFixture(deployFullProtocol);
      const { game, coinflip, coin, alice, vault } = fixture;

      await mintFlipToAlice(coin, coinflip, alice);
      const gameAddr = await game.getAddress();

      await setLevel(gameAddr, 5);
      await setSlot0Bool(gameAddr, 17, true);
      await setSlot0Bool(gameAddr, 19, true);
      await setSlot0Bool(gameAddr, 15, false);

      await expect(
        coinflip
          .connect(alice)
          .playCoinflip(0, flip(100))
      ).to.not.be.reverted;
    });

    it("[04c] claim at level=10 with rngLocked=false does NOT revert (lock requires rngLocked)", async function () {
      const fixture = await loadFixture(deployFullProtocol);
      const { game, coinflip, alice } = fixture;

      await setupAliceWinningFlip(fixture);
      const gameAddr = await game.getAddress();

      await setLevel(gameAddr, 10);
      await setSlot0Bool(gameAddr, 17, true);
      await setSlot0Bool(gameAddr, 19, false); // rngLocked = false → lock skipped
      await setSlot0Bool(gameAddr, 15, false);

      await expect(
        coinflip.connect(alice).claimCoinflips(0, flip(10000))
      ).to.not.be.reverted;
    });
  });

  // =========================================================================
  // Normal sub-x10 claim emits BafFlipRecorded for the right bracket
  // =========================================================================
  describe("routing in normal purchase phase", function () {
    it("[01] level=0 purchase claim credits bracket 10 (_bafBracketLevel(1)=10)", async function () {
      const fixture = await loadFixture(deployFullProtocol);
      const { game, coinflip, jackpots, alice } = fixture;

      await setupAliceWinningFlip(fixture);

      // Default state from setupAliceWinningFlip: level=0, purchaseLevel_=1, !jackpotPhase.
      // bafLevel = purchaseLevel_ = 1 → _bafBracketLevel(1) = 10.
      const tx = await coinflip
        .connect(alice)
        .claimCoinflips(0, flip(10000));
      const events = await getEvents(tx, jackpots, "BafFlipRecorded");

      // Expect at least one BafFlipRecorded for alice into bracket 10.
      const aliceId = await fixture.game.walletIdOf_g3120(alice.address);
      const aliceEvents = events.filter(
        (e) => e.args.id === aliceId
      );
      expect(aliceEvents.length).to.be.gte(1);
      expect(aliceEvents[0].args.lvl).to.equal(10n);
      expect(aliceEvents[0].args.amount).to.be.gt(0n);
    });
  });

  // =========================================================================
  // Post-BAF jackpot-phase override (level=10 + jackpotPhase → bracket 20)
  // =========================================================================
  describe("post-BAF jackpot-phase override", function () {
    it("[05a] claim at level=10 + jackpotPhase routes credit to bracket 20 (override fires)", async function () {
      const fixture = await loadFixture(deployFullProtocol);
      const { game, coinflip, jackpots, alice } = fixture;

      const winningDay = await setupAliceWinningFlip(fixture);
      const gameAddr = await game.getAddress();
      const jackpotsAddr = await jackpots.getAddress();

      // Simulate: BAF for bracket 10 just resolved on day D = winningDay - 1
      // (so winningDay is the day AFTER resolution — the win still passes the
      // cursor >= bafResolvedDay filter).
      const bafResolvedDay = Number(winningDay) - 1;
      await setLastBafResolvedDay(jackpotsAddr, bafResolvedDay >= 0 ? bafResolvedDay : 0);
      await setLevel(gameAddr, 10);
      await setSlot0Bool(gameAddr, 15, true); // jackpotPhaseFlag = true
      await setSlot0Bool(gameAddr, 17, false); // lastPurchaseDay reset by phase transition
      await setSlot0Bool(gameAddr, 19, false); // rngLocked reset

      const tx = await coinflip
        .connect(alice)
        .claimCoinflips(0, flip(10000));
      const events = await getEvents(tx, jackpots, "BafFlipRecorded");

      const aliceId = await fixture.game.walletIdOf_g3120(alice.address);
      const aliceEvents = events.filter(
        (e) => e.args.id === aliceId
      );
      expect(aliceEvents.length).to.be.gte(1);
      // The override forces bafLevel = cachedLevel + 1 = 11 → _bafBracketLevel(11) = 20.
      expect(aliceEvents[0].args.lvl).to.equal(20n);
    });

    it("[05b] claim at level=15 + jackpotPhase (non-x10 era) does NOT override — credit stays in bracket 20", async function () {
      const fixture = await loadFixture(deployFullProtocol);
      const { game, coinflip, jackpots, alice } = fixture;

      await setupAliceWinningFlip(fixture);
      const gameAddr = await game.getAddress();

      // Override only fires at cachedLevel % 10 == 0. At level 15 inside a (synthetic)
      // jackpot phase, bafLevel = cachedLevel = 15, bafLvl = _bafBracketLevel(15) = 20.
      await setLevel(gameAddr, 15);
      await setSlot0Bool(gameAddr, 15, true);
      await setSlot0Bool(gameAddr, 17, false);
      await setSlot0Bool(gameAddr, 19, false);

      const tx = await coinflip
        .connect(alice)
        .claimCoinflips(0, flip(10000));
      const events = await getEvents(tx, jackpots, "BafFlipRecorded");
      const aliceId = await fixture.game.walletIdOf_g3120(alice.address);
      const aliceEvents = events.filter(
        (e) => e.args.id === aliceId
      );
      expect(aliceEvents.length).to.be.gte(1);
      expect(aliceEvents[0].args.lvl).to.equal(20n);
    });
  });

  // =========================================================================
  // cursor >= bafResolvedDay filter (inclusive by design)
  // =========================================================================
  describe("cursor >= bafResolvedDay (day-of-resolution seeds the next bracket)", function () {
    it("[02a] cursor == lastBafResolvedDay is INCLUDED (resolution-day flips seed the next bracket)", async function () {
      const fixture = await loadFixture(deployFullProtocol);
      const { game, coinflip, jackpots, alice } = fixture;

      const winningDay = await setupAliceWinningFlip(fixture);
      const jackpotsAddr = await jackpots.getAddress();

      // Pin lastBafResolvedDay = winningDay. cursor == winningDay.
      // A flip that resolved ON the BAF day (staked the day before) seeds the
      // NEXT bracket via claim-time routing — no flip day is score-dead.
      await setLastBafResolvedDay(jackpotsAddr, Number(winningDay));

      const tx = await coinflip
        .connect(alice)
        .claimCoinflips(0, flip(10000));
      const events = await getEvents(tx, jackpots, "BafFlipRecorded");
      const aliceId = await fixture.game.walletIdOf_g3120(alice.address);
      const aliceEvents = events.filter(
        (e) => e.args.id === aliceId
      );
      expect(
        aliceEvents.length,
        "day-of-resolution wins must be credited under the inclusive filter"
      ).to.be.gte(1);
    });

    it("[02b] cursor < lastBafResolvedDay is EXCLUDED (pre-resolution wins stay dropped)", async function () {
      const fixture = await loadFixture(deployFullProtocol);
      const { game, coinflip, jackpots, alice } = fixture;

      const winningDay = await setupAliceWinningFlip(fixture);
      const jackpotsAddr = await jackpots.getAddress();

      // Pin lastBafResolvedDay = winningDay + 1 (further in the future).
      // cursor = winningDay < lastBafResolvedDay → excluded. No BafFlipRecorded.
      await setLastBafResolvedDay(jackpotsAddr, Number(winningDay) + 1);

      const tx = await coinflip
        .connect(alice)
        .claimCoinflips(0, flip(10000));
      const events = await getEvents(tx, jackpots, "BafFlipRecorded");
      const aliceId = await fixture.game.walletIdOf_g3120(alice.address);
      const aliceEvents = events.filter(
        (e) => e.args.id === aliceId
      );
      expect(
        aliceEvents.length,
        "wins older than the latest BAF resolution must NOT be credited (no forward leak)"
      ).to.equal(0);
    });
  });

  // =========================================================================
  // Post-jackpot era-(N+1) purchase claim routes via purchaseLevel_
  // =========================================================================
  describe("post-jackpot purchase phase routing", function () {
    it("[06] claim at level=10 + !jackpotPhase + !lastPurchaseDay routes via purchaseLevel_=11 → bracket 20", async function () {
      const fixture = await loadFixture(deployFullProtocol);
      const { game, coinflip, jackpots, alice } = fixture;

      await setupAliceWinningFlip(fixture);
      const gameAddr = await game.getAddress();

      // Simulate era-11 purchase phase after the era-10 BAF resolved + jackpot phase closed:
      // level storage still = 10 (it bumps next at era-11's RNG request);
      // jackpotPhaseFlag = false; lastPurchaseDay = false. purchaseLevel_ = level + 1 = 11.
      // bafLevel = purchaseLevel_ = 11 → _bafBracketLevel(11) = 20.
      // This proves the !inJackpotPhase branch routes the same day-D credit to bracket 20
      // as the jackpot-phase override does, so the two paths converge.
      await setLevel(gameAddr, 10);
      await setSlot0Bool(gameAddr, 15, false); // jackpotPhaseFlag
      await setSlot0Bool(gameAddr, 17, false); // lastPurchaseDay
      await setSlot0Bool(gameAddr, 19, false); // rngLockedFlag

      const tx = await coinflip
        .connect(alice)
        .claimCoinflips(0, flip(10000));
      const events = await getEvents(tx, jackpots, "BafFlipRecorded");
      const aliceId = await fixture.game.walletIdOf_g3120(alice.address);
      const aliceEvents = events.filter(
        (e) => e.args.id === aliceId
      );
      expect(aliceEvents.length).to.be.gte(1);
      expect(aliceEvents[0].args.lvl).to.equal(20n);
    });
  });

  // =========================================================================
  // Mid-bracket jackpot phase, override does NOT fire
  // =========================================================================
  describe("non-x10 jackpot-phase routing", function () {
    it("[07] claim at level=7 + jackpotPhase credits bracket 10 (no override fires)", async function () {
      const fixture = await loadFixture(deployFullProtocol);
      const { game, coinflip, jackpots, alice } = fixture;

      await setupAliceWinningFlip(fixture);
      const gameAddr = await game.getAddress();

      // Era-7 jackpot phase (no BAF resolves at era 7 — only x10 eras have BAF).
      // cachedLevel = 7, cachedLevel % 10 != 0 → override does NOT fire.
      // bafLevel = cachedLevel = 7 → _bafBracketLevel(7) = 10 (the still-open bracket).
      await setLevel(gameAddr, 7);
      await setSlot0Bool(gameAddr, 15, true);
      await setSlot0Bool(gameAddr, 17, false);
      await setSlot0Bool(gameAddr, 19, false);

      const tx = await coinflip
        .connect(alice)
        .claimCoinflips(0, flip(10000));
      const events = await getEvents(tx, jackpots, "BafFlipRecorded");
      const aliceId = await fixture.game.walletIdOf_g3120(alice.address);
      const aliceEvents = events.filter(
        (e) => e.args.id === aliceId
      );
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
      const { game, coinflip, jackpots, alice } = fixture;

      const winningDay = await setupAliceWinningFlip(fixture);
      const gameAddr = await game.getAddress();
      const jackpotsAddr = await jackpots.getAddress();

      // Impersonate the game contract to call markBafSkippedAt (onlyGame modifier).
      await hre.ethers.provider.send("hardhat_setBalance", [
        gameAddr,
        "0x1000000000000000000",
      ]);
      await hre.ethers.provider.send("hardhat_impersonateAccount", [gameAddr]);
      const gameSigner = await hre.ethers.getSigner(gameAddr);

      const dayBefore = await jackpots.getLastBafResolvedDay();
      const skipTx = await jackpots.connect(gameSigner).markBafSkippedAt(10, await game.currentDayView_g542950());
      const skipReceipt = await skipTx.wait();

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
      await setLastBafResolvedDay(jackpotsAddr, Number(winningDay));
      await setLevel(gameAddr, 10);
      await setSlot0Bool(gameAddr, 15, true); // jackpotPhaseFlag = true (post-skip phase)
      await setSlot0Bool(gameAddr, 17, false);
      await setSlot0Bool(gameAddr, 19, false);

      const tx = await coinflip
        .connect(alice)
        .claimCoinflips(0, flip(10000));
      const events = await getEvents(tx, jackpots, "BafFlipRecorded");
      const aliceId = await fixture.game.walletIdOf_g3120(alice.address);
      const aliceEvents = events.filter(
        (e) => e.args.id === aliceId
      );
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
      const { game, coinflip, jackpots, alice, bob } = fixture;

      const winningDay = await setupAliceWinningFlip(fixture);
      const gameAddr = await game.getAddress();
      const jackpotsAddr = await jackpots.getAddress();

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
      const bafResolvedDay = Number(winningDay) - 1;
      await setLastBafResolvedDay(jackpotsAddr, bafResolvedDay >= 0 ? bafResolvedDay : 0);
      await setLevel(gameAddr, 10);
      await setSlot0Bool(gameAddr, 15, true); // jackpotPhaseFlag
      await setSlot0Bool(gameAddr, 17, false); // lastPurchaseDay
      await setSlot0Bool(gameAddr, 19, true); // rngLockedFlag

      const word = 42n;
      const headBefore = await jackpots.bafHeadWinner(10, word, 0);
      const roundsBefore = [];
      for (let p = 0; p < 24; p++) roundsBefore.push((await jackpots.bafPairWinners(10, word, p, 48, [0, 64, 128]))[0]);
      expect(headBefore).to.equal(BOB_ID);

      const tx = await coinflip
        .connect(alice)
        .claimCoinflips(0, flip(10000));
      const events = await getEvents(tx, jackpots, "BafFlipRecorded");
      const aliceId = await fixture.game.walletIdOf_g3120(alice.address);
      const aliceEvents = events.filter(
        (e) => e.args.id === aliceId
      );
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
