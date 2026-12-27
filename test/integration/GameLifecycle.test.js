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
  ZERO_BYTES32,
  getLastVRFRequestId,
} from "../helpers/testUtils.js";
import { boCustom } from "../helpers/boxOrder.js";

/**
 * GameLifecycle integration tests.
 *
 * Tests the full purchase → advance → VRF → advance cycle for a game level.
 *
 * Key state machine facts (from DegenerusGame.sol and advance module):
 *  - jackpotPhaseFlag == false  => PURCHASE phase
 *  - jackpotPhaseFlag == true   => JACKPOT phase
 *  - level starts at 0 (purchase phase for level 1)
 *  - Initial price = 0.01 ETH
 *  - Bootstrap prize pool target = 50 ETH
 *  - TICKET_SCALE = 100 (ticketQuantity=100 = 1 entry; 400 = 1 full ticket of 4 entries)
 *
 * mineRun(gasMultiplierBps):
 *  - Runs the pending miner steps.
 *
 * Advance event is emitted by DegenerusGameAdvanceModule (via delegatecall),
 * so it must be parsed with advanceModule.interface, not game.interface.
 *
 * Advance stages referred to below:
 *  STAGE_RNG_REQUESTED          = 1   (VRF request sent)
 *  STAGE_PURCHASE_DAILY         = 6   (daily purchase-phase jackpot processed)
 *  STAGE_PURCHASE_DAILY_TICKETS = 15  (the daily's ticket leg paid)
 *  STAGE_PURCHASE_BATTLE        = 17  (a funded day's jackpot battle)
 *
 * VRF flow for first day cycle:
 *  1. mineRun() → requests VRF → stage=1 (rngLocked=true).
 *  2. mockVRF.fulfillRandomWords(id, word) → isRngFulfilled=true.
 *  3. mineRun() until the word, the queued tickets and the daily phase are done → rngLocked=false.
 *
 * initProtocolDeity queues one ticket per level 1-100 for the vault and for sDGNRS at deploy,
 * so the first advance day has queued tickets to process.
 */
describe("GameLifecycle", function () {
  after(function () {
    restoreAddresses();
  });

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  /**
   * Parse Advance events from a transaction, using the advanceModule's ABI
   * since the event is emitted in delegatecall context.
   */
  async function getAdvanceEvents(tx, advanceModule) {
    return getEvents(tx, advanceModule, "Advance");
  }

  /**
   * Purchase tickets for a player at the current level (price = 0.01 ETH initially).
   * ticketQuantity=100 = TICKET_SCALE = 1 entry, a quarter of a ticket.
   */
  async function purchaseTickets(
    game,
    player,
    quantity = 100,
    value = eth("0.01")
  ) {
    return game.connect(player).purchaseOrderFor(
      0,  // buyer
      quantity,        // ticketQuantity (100 = 1 entry; 400 = 1 full ticket)
      0,               // lootBoxAmount (0 = skip)
      ZERO_BYTES32,    // affiliateCode
      0,               // MintPaymentKind.DirectEth
      false,           // foil
      { value }
    );
  }

  /**
   * Drive the game through a complete VRF cycle:
   *  1. mineFlip() → triggers VRF request.
   *  2. Fulfill VRF.
   *  3. Call mineFlip() repeatedly until RNG is unlocked.
   *
   * Returns the last Advance event emitted.
   */
  async function driveFullVRFCycle(game, mockVRF, advanceModule, caller) {

    // Step 1: run the miner's steps until the daily VRF request engages. Earlier mid-day
    // requests that still wait for a word are answered first; maintenance and subscription
    // steps may come before the request itself.
    for (let i = 0; i < 50 && !(await game.rngLocked()); i++) {
      if ((await game.nextMinerAction()) === 2n) {
        await mockVRF.fulfillRandomWords(await getLastVRFRequestId(mockVRF), 987654321n);
        continue;
      }
      await game.connect(caller).mineRun(0, { gasLimit: 16_777_216 });
    }
    expect(await game.rngLocked()).to.equal(
      true,
      "Expected rngLocked=true after VRF request"
    );

    // Step 2: fulfill VRF.
    const requestId = await getLastVRFRequestId(mockVRF);
    await mockVRF.fulfillRandomWords(requestId, 12345678901234567890n);

    // Step 3: drive advances until RNG unlocks (may need multiple calls for ticket batches).
    let lastAdvanceEvent = null;
    for (let i = 0; i < 30; i++) {
      const locked = await game.rngLocked();
      if (!locked) break;
      const tx = await game.connect(caller).mineRun(0, { gasLimit: 16_777_216 });
      const events = await getAdvanceEvents(tx, advanceModule);
      if (events.length > 0) lastAdvanceEvent = events[0];
    }

    return lastAdvanceEvent;
  }

  // ---------------------------------------------------------------------------
  // Basic purchase tests
  // ---------------------------------------------------------------------------

  describe("ticket purchase", function () {
    it("alice can purchase a ticket at level 0 with DirectEth payment", async function () {
      const { game, alice } = await loadFixture(deployFullProtocol);

      const tx = await purchaseTickets(game, alice);
      const receipt = await tx.wait();
      expect(receipt.status).to.equal(1);
    });

    it("multiple players can each purchase tickets", async function () {
      const { game, alice, bob, carol } = await loadFixture(deployFullProtocol);

      await purchaseTickets(game, alice);
      await purchaseTickets(game, bob);
      await purchaseTickets(game, carol);

      // purchaseInfo_g1027 reflects purchase phase and the actual game level.
      const info = await game.purchaseInfo_g1027();
      expect(info.inJackpotPhase).to.equal(false);
      expect(info.lvl).to.equal(0); // actual level; buys route to level+1 via priceWei
    });

    it("purchase with lootBoxAmount allocates lootbox ETH", async function () {
      const { game, alice, mintModule } = await loadFixture(deployFullProtocol);

      // Send a quarter ticket (0.0025 ETH) + a 0.01 ETH lootbox inside 0.02 ETH total.
      const tx = await game.connect(alice).purchaseOrderFor(
        0,
        100,
        boCustom(eth("0.01")), // lootBoxAmount
        ZERO_BYTES32,
        0,false, 
        { value: eth("0.02") }
      );
      const receipt = await tx.wait();
      expect(receipt.status).to.equal(1);
      // The box joins the lootbox queue at the requested size, credited to alice.
      const boxes = await getEvents(tx, mintModule, "LootBoxBuy");
      expect(boxes.length).to.equal(1);
      expect(boxes[0].args.buyer).to.equal(await game.walletIdOf_g3120(alice.address));
      expect(boxes[0].args.amount).to.equal(eth("0.01"));
    });

    it("purchasing tickets sends ETH to the game contract", async function () {
      const { game, alice } = await loadFixture(deployFullProtocol);

      const gameAddr = await game.getAddress();
      const balBefore = await hre.ethers.provider.getBalance(gameAddr);

      await purchaseTickets(game, alice, 100, eth("0.01"));

      const balAfter = await hre.ethers.provider.getBalance(gameAddr);
      expect(balAfter - balBefore).to.equal(eth("0.01"));
    });
  });

  // ---------------------------------------------------------------------------
  // mineFlip – first call (triggers VRF request)
  // ---------------------------------------------------------------------------

  describe("mineFlip first call", function () {
    it("after advancing to next day, mineFlip() issues a VRF request", async function () {
      const { game, deployer, mockVRF } = await loadFixture(deployFullProtocol);

      await advanceToNextDay();
      await game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 });

      expect(await game.rngLocked()).to.equal(true);
      const lastId = await getLastVRFRequestId(mockVRF);
      expect(lastId).to.be.gt(0);
    });

    it("mineFlip emits Advance(stage=1) on VRF request (parsed from module ABI)", async function () {
      const { game, deployer, advanceModule } = await loadFixture(deployFullProtocol);

      await advanceToNextDay();
      const tx = await game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 });
      const events = await getAdvanceEvents(tx, advanceModule);

      expect(events.length).to.be.gt(0);
      // STAGE_RNG_REQUESTED = 1
      expect(events[0].args.stage).to.equal(1);
    });
  });

  // ---------------------------------------------------------------------------
  // VRF fulfillment
  // ---------------------------------------------------------------------------

  describe("VRF fulfillment", function () {
    it("fulfilling VRF sets isRngFulfilled to true while rngLocked remains true", async function () {
      const { game, deployer, mockVRF } = await loadFixture(deployFullProtocol);

      await advanceToNextDay();
      await game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 });

      expect(await game.rngLocked()).to.equal(true);
      expect(await game.isRngFulfilled()).to.equal(false);

      const requestId = await getLastVRFRequestId(mockVRF);
      await mockVRF.fulfillRandomWords(requestId, 99999n);

      // Word stored; RNG still locked until mineFlip processes it.
      expect(await game.isRngFulfilled()).to.equal(true);
      expect(await game.rngLocked()).to.equal(true);
    });

    it("subsequent mineFlip calls after fulfillment eventually unlock RNG", async function () {
      const { game, deployer, mockVRF, advanceModule } = await loadFixture(deployFullProtocol);

      await advanceToNextDay();
      await game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 });

      const requestId = await getLastVRFRequestId(mockVRF);
      await mockVRF.fulfillRandomWords(requestId, 42n);

      // Process tickets and unlock – may take multiple calls.
      let unlocked = false;
      for (let i = 0; i < 30; i++) {
        if (!await game.rngLocked()) { unlocked = true; break; }
        await game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 });
      }

      expect(unlocked).to.equal(true);
      expect(await game.rngLocked()).to.equal(false);
      expect(await game.isRngFulfilled()).to.equal(false);
    });

    it("after unlock, stage=6 (STAGE_PURCHASE_DAILY) is emitted", async function () {
      const { game, deployer, mockVRF, advanceModule } = await loadFixture(deployFullProtocol);

      await advanceToNextDay();
      await game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 });

      const requestId = await getLastVRFRequestId(mockVRF);
      await mockVRF.fulfillRandomWords(requestId, 777n);

      let finalStage = null;
      for (let i = 0; i < 30; i++) {
        if (!await game.rngLocked()) break;
        const tx = await game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 });
        const events = await getAdvanceEvents(tx, advanceModule);
        // One crank can apply the word and run the daily phase; the last stage is the one that unlocks.
        if (events.length > 0) finalStage = Number(events[events.length - 1].args.stage);
      }

      // STAGE_PURCHASE_DAILY = 6 is emitted when the daily jackpot is processed; a funded day's
      // jackpot battle follows at STAGE_PURCHASE_BATTLE = 17, and when the daily priced a ticket
      // leg, STAGE_PURCHASE_DAILY_TICKETS = 15 pays it and unlocks RNG.
      expect([6, 15, 17]).to.include(finalStage);
    });
  });

  // ---------------------------------------------------------------------------
  // Full day cycle
  // ---------------------------------------------------------------------------

  describe("full day advance cycle", function () {
    it("three consecutive daily cycles all complete without revert", async function () {
      const { game, deployer, mockVRF, advanceModule } = await loadFixture(deployFullProtocol);

      for (let day = 1; day <= 3; day++) {
        await advanceToNextDay();
        await driveFullVRFCycle(game, mockVRF, advanceModule, deployer);
        expect(await game.rngLocked()).to.equal(
          false,
          `Day ${day}: expected RNG unlocked after full cycle`
        );
      }

      // Without 50 ETH in the prize pool the game is still in the level-0 purchase phase.
      expect(await game.jackpotPhase()).to.equal(false);
      expect(await game.currentLvl()).to.equal(0);
      expect(await game.gameOver()).to.equal(false);
    });
  });

  // ---------------------------------------------------------------------------
  // Prize pool accumulation
  // ---------------------------------------------------------------------------

  describe("prize pool accumulation", function () {
    it("futurePrizePoolView returns non-zero after tickets are purchased", async function () {
      const { game, alice } = await loadFixture(deployFullProtocol);

      await purchaseTickets(game, alice, 100, eth("0.01"));

      // futurePrizePool receives 10% (PURCHASE_TO_FUTURE_BPS=1000) of prize contribution.
      const future = await game.futurePrizePoolView();
      expect(future).to.be.gt(0n);
    });

    it("multiple purchases accumulate in the future prize pool", async function () {
      const { game, alice, bob } = await loadFixture(deployFullProtocol);

      await purchaseTickets(game, alice, 100, eth("0.01"));
      const futureAfterAlice = await game.futurePrizePoolView();

      await purchaseTickets(game, bob, 100, eth("0.01"));
      const futureAfterBob = await game.futurePrizePoolView();

      expect(futureAfterBob).to.be.gt(futureAfterAlice);
    });
  });

  // ---------------------------------------------------------------------------
  // purchaseInfo_g1027 consistency
  // ---------------------------------------------------------------------------

  describe("purchaseInfo_g1027 view", function () {
    it("rngLocked_ is true in purchaseInfo_g1027 while VRF is pending", async function () {
      const { game, deployer } = await loadFixture(deployFullProtocol);

      await advanceToNextDay();
      await game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 });

      const info = await game.purchaseInfo_g1027();
      expect(info.rngLocked_).to.equal(true);
    });

    it("rngLocked_ is false in purchaseInfo_g1027 after VRF cycle completes", async function () {
      const { game, deployer, mockVRF, advanceModule } = await loadFixture(deployFullProtocol);

      await advanceToNextDay();
      await driveFullVRFCycle(game, mockVRF, advanceModule, deployer);

      const info = await game.purchaseInfo_g1027();
      expect(info.rngLocked_).to.equal(false);
    });
  });

  // ---------------------------------------------------------------------------
  // Coinflip deposits during the RNG lock
  // ---------------------------------------------------------------------------

  describe("coinflip deposits during the RNG lock", function () {
    it("coinflip deposit succeeds while RNG is locked", async function () {
      const { game, coinflip, coin, deployer, alice } =
        await loadFixture(deployFullProtocol);

      // Give alice FLIP for coinflip deposit
      const minterAddr = await coinflip.getAddress();
      await hre.ethers.provider.send("hardhat_setBalance", [
        minterAddr,
        "0x1000000000000000000",
      ]);
      await hre.ethers.provider.send("hardhat_impersonateAccount", [minterAddr]);
      const minterSigner = await hre.ethers.getSigner(minterAddr);
      await coin.connect(minterSigner).mintForGame_g152734(alice.address, flip(1000));
      await hre.ethers.provider.send("hardhat_stopImpersonatingAccount", [
        minterAddr,
      ]);

      // Trigger the RNG lock
      await advanceToNextDay();
      await game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 });
      expect(await game.rngLocked()).to.equal(true);

      // Coinflip deposits flow during RNG locks (no deposit-level lock exists).
      await expect(
        coinflip
          .connect(alice)
          .playCoinflip(0, flip(100))
      ).to.not.be.reverted;
    });
  });
});
