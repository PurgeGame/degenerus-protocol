import { ownerAction } from "../helpers/deployFixture.js";
import { expect } from "chai";
import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import {
  deployFullProtocol,
  restoreAddresses,
} from "../helpers/deployFixture.js";
import {
  eth,
  advanceTime,
  advanceToNextDay,
  getLastVRFRequestId,
  errorAbi,
} from "../helpers/testUtils.js";

/**
 * RngStall edge-case tests.
 *
 * Covers the 20-hour VRF timeout retry mechanism (single-use per daily
 * commitment), spent-retry stall behavior, stale request fulfillment,
 * RNG-locked operation blocking, in-window fulfillment, state consistency
 * after a full retry cycle, and the coordinator-only callback.
 *
 * Custom errors from the miner and RNG modules bubble through the Game's
 * delegatecall facade; the Admin route owns the retry authorization check.
 * Hardhat's revertedWithCustomError() must be given the module contract as
 * the source of truth for the ABI so the error selector is resolved
 * correctly.
 */

// ---------------------------------------------------------------------------
// Helpers shared across suites
// ---------------------------------------------------------------------------

/**
 * Finish the complete committed consumer cycle after a test's fulfillment.
 * A late word can finish its original day and let the same mining call request
 * a catch-up word. Fulfill only those subsequent requests while draining; the
 * original stalled request and its retry are always fulfilled by the test.
 */
async function drainCommittedWork(game, caller, mockVRF) {
  const originalId = await getLastVRFRequestId(mockVRF);
  for (let i = 0; i < 256; i++) {
    if ((await game.rngComplete()) && !(await game.rngLocked())) return;
    const id = await getLastVRFRequestId(mockVRF);
    if (id > 0n) {
      const request = await mockVRF.pendingRequests(id);
      if (!request.fulfilled) {
        expect(id).to.be.gt(originalId, "the test must fulfill its own original request");
        await (await mockVRF.fulfillRandomWords(id, 5n)).wait();
      }
    }
    await (await game.connect(caller).mineRun(0, { gasLimit: 15_000_000 })).wait();
  }
  throw new Error("committed RNG consumer cycle did not complete");
}

/**
 * Process prerequisite checkpoints until the next daily VRF request is waiting.
 * Assumes a new day has already elapsed or the caller is on day 0.
 */
async function issueFirstRequest(game, caller) {
  for (let i = 0; i < 256; i++) {
    const tx = await game.connect(caller).mineRun(0, { gasLimit: 15_000_000 });
    await tx.wait();
    expect(await game.gameOver()).to.equal(false, "request fixture must stay live");
    if ((await game.rngLocked()) && !(await game.isRngFulfilled())) return tx;
  }
  throw new Error("daily request prerequisites did not complete");
}

/**
 * Seal the genesis day and every consumer before beginning a new stalled cycle.
 * The deployment fixture pins its actual deployment-day boundary.
 */
async function sealGenesisDay(game, caller, mockVRF) {
  await advanceToNextDay();
  await issueFirstRequest(game, caller);
  const id = await getLastVRFRequestId(mockVRF);
  expect(id).to.be.gt(0n);
  await (await mockVRF.fulfillRandomWords(id, 5n)).wait();
  await drainCommittedWork(game, caller, mockVRF);
}

// ---------------------------------------------------------------------------

describe("RngStall", function () {
  after(() => restoreAddresses());

  // =========================================================================
  // 1. 20-Hour Timeout and Retry
  // =========================================================================

  describe("20-hour timeout and retry", function () {
    it("Admin retry after the 20h timeout issues a new higher requestId", async function () {
      const { game, deployer, mockVRF, admin, rngModule } = await loadFixture(deployFullProtocol);

      // Seal the genesis day so the request/retry runs on a normal day.
      await sealGenesisDay(game, deployer, mockVRF);

      // New day, issue first request.
      await advanceToNextDay();
      await issueFirstRequest(game, deployer);

      const firstRequestId = await getLastVRFRequestId(mockVRF);
      expect(await game.rngLocked()).to.equal(true);

      // Stall past the 20h daily VRF retry timeout to trigger a retry.
      await advanceTime(20 * 3600 + 60);

      // Retry call — should succeed and emit a new VRF request.
      const tx = await ownerAction(admin.connect(deployer), "retryGameRng", []);
      const receipt = await tx.wait();
      expect(receipt.status).to.equal(1);

      const secondRequestId = await getLastVRFRequestId(mockVRF);
      expect(secondRequestId).to.be.gt(
        firstRequestId,
        "Retry must issue a new, higher requestId"
      );
    });
  });

  // =========================================================================
  // 2. Before 20-Hour Timeout Reverts
  // =========================================================================

  describe("mineFlip before 20-hour timeout reverts", function () {
    it("calling mineFlip at 1h elapsed reverts with RngNotReady", async function () {
      const { game, deployer, advanceModule } = await loadFixture(
        deployFullProtocol
      );

      await advanceToNextDay();
      await issueFirstRequest(game, deployer);

      await advanceTime(3600); // 1 hour — well under the 20h threshold.

      await expect(
        game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 })
      ).to.be.revertedWithCustomError(advanceModule, "RngNotReady");
    });

    it("a non-owner never fires the retry, even past 20h", async function () {
      const { game, alice, mockVRF, advanceModule, admin, rngModule } = await loadFixture(
        deployFullProtocol
      );

      await advanceToNextDay();
      await issueFirstRequest(game, alice);
      const stalledId = await getLastVRFRequestId(mockVRF);

      // The retry is the vault owner's alone (the last resort before a governance swap).
      await advanceTime(20 * 3600 + 60);

      await expect(
        admin.connect(alice).retryGameRng()
      ).to.be.revertedWithCustomError(admin, "NotOwner");
      expect(await getLastVRFRequestId(mockVRF)).to.equal(stalledId);
    });

    it("the vault owner cannot retry before 20h (no head start)", async function () {
      const { game, deployer, advanceModule, admin, rngModule } = await loadFixture(
        deployFullProtocol
      );

      await advanceToNextDay();
      await issueFirstRequest(game, deployer);

      await advanceTime(19 * 3600 + 59 * 60);

      await expect(
        ownerAction(admin.connect(deployer), "retryGameRng", [])
      ).to.be.revertedWithCustomError(rngModule, "RngNotReady");
    });

    it("calling Admin at 20h+ triggers retry (no revert)", async function () {
      const { game, deployer, mockVRF, admin, rngModule } = await loadFixture(
        deployFullProtocol
      );

      await sealGenesisDay(game, deployer, mockVRF);

      await advanceToNextDay();
      await issueFirstRequest(game, deployer);

      // At 20h+, the retry should trigger (no revert).
      await advanceTime(20 * 3600 + 1);

      // Should not revert — retries the VRF request
      const tx = await ownerAction(admin.connect(deployer), "retryGameRng", []);
      const receipt = await tx.wait();
      expect(receipt.status).to.equal(1);
    });
  });

  // =========================================================================
  // 3. Consecutive Timeouts and the Single-Use Retry
  // =========================================================================

  describe("consecutive timeouts and the single-use retry", function () {
    it("fulfilling the retried request after the retry is spent recovers the game", async function () {
      const { game, deployer, mockVRF, admin, rngModule } = await loadFixture(deployFullProtocol);

      await sealGenesisDay(game, deployer, mockVRF);

      await advanceToNextDay();
      await issueFirstRequest(game, deployer);

      // Spend the single retry (same-day stall past 20h).
      await advanceTime(20 * 3600 + 60);
      await ownerAction(admin.connect(deployer), "retryGameRng", []);

      // Further stall: no more retries; the retried request's own late
      // fulfillment is the recovery path.
      await advanceTime(20 * 3600 + 60);
      const finalId = await getLastVRFRequestId(mockVRF);
      await mockVRF.fulfillRandomWords(finalId, 1234567890n);

      // Word must be accepted by the game.
      expect(await game.isRngFulfilled()).to.equal(true);

      // Drain the original word and any subsequent catch-up commitment.
      await drainCommittedWork(game, deployer, mockVRF);
    });

    it("game state remains sane while a spent-retry stall persists", async function () {
      const { game, deployer, mockVRF, advanceModule, admin, rngModule } = await loadFixture(
        deployFullProtocol,
      );

      await sealGenesisDay(game, deployer, mockVRF);

      await advanceToNextDay();
      await issueFirstRequest(game, deployer);

      // Spend the single retry, then hold the stall across three more 20h
      // windows — each Admin retry is refused.
      await advanceTime(20 * 3600 + 60);
      await ownerAction(admin.connect(deployer), "retryGameRng", []);
      for (let i = 0; i < 3; i++) {
        await advanceTime(20 * 3600 + 60);
        await expect(
          ownerAction(admin.connect(deployer), "retryGameRng", []),
        ).to.be.revertedWithCustomError(rngModule, "RngNotReady");
      }

      expect(await game.rngLocked()).to.equal(true);
      expect(await game.gameOver()).to.equal(false);

      const finalId = await getLastVRFRequestId(mockVRF);
      await mockVRF.fulfillRandomWords(finalId, 42n);
      await drainCommittedWork(game, deployer, mockVRF);

      expect(await game.rngLocked()).to.equal(false);
    });
  });

  // =========================================================================
  // 4. Fulfilling a Stale (Old) RequestId After Retry
  // =========================================================================

  describe("fulfilling a stale requestId after timeout retry", function () {
    it("fulfilling the old requestId is silently ignored by the game", async function () {
      const { game, deployer, mockVRF, admin, rngModule } = await loadFixture(deployFullProtocol);

      await sealGenesisDay(game, deployer, mockVRF);

      await advanceToNextDay();
      await issueFirstRequest(game, deployer);
      const oldRequestId = await getLastVRFRequestId(mockVRF);

      // Trigger timeout and get a new requestId (same-day stall past 20h).
      await advanceTime(20 * 3600 + 60);
      await ownerAction(admin.connect(deployer), "retryGameRng", []);
      const newRequestId = await getLastVRFRequestId(mockVRF);

      expect(newRequestId).to.be.gt(oldRequestId);

      // Fulfill the old (stale) requestId using the raw helper that bypasses
      // the mock's fulfilled-flag check.
      const gameAddr = await game.getAddress();
      await mockVRF.fulfillRandomWordsRaw(oldRequestId, gameAddr, 1111n);

      // The game should not have consumed the stale word; it should still be
      // waiting for the new request to be fulfilled.
      expect(await game.rngLocked()).to.equal(true);
      expect(await game.isRngFulfilled()).to.equal(false);
    });

    it("fulfilling the new requestId after ignoring the stale one works", async function () {
      const { game, deployer, mockVRF, admin, rngModule } = await loadFixture(deployFullProtocol);

      await sealGenesisDay(game, deployer, mockVRF);

      await advanceToNextDay();
      await issueFirstRequest(game, deployer);
      const oldRequestId = await getLastVRFRequestId(mockVRF);

      await advanceTime(20 * 3600 + 60);
      await ownerAction(admin.connect(deployer), "retryGameRng", []);
      const newRequestId = await getLastVRFRequestId(mockVRF);

      // First try with stale id (raw, silently ignored).
      const gameAddr = await game.getAddress();
      await mockVRF.fulfillRandomWordsRaw(oldRequestId, gameAddr, 9999n);

      // Still locked; not yet fulfilled.
      expect(await game.isRngFulfilled()).to.equal(false);

      // Now fulfill the correct new requestId.
      await mockVRF.fulfillRandomWords(newRequestId, 5555n);
      expect(await game.isRngFulfilled()).to.equal(true);

      await drainCommittedWork(game, deployer, mockVRF);
      expect(await game.rngLocked()).to.equal(false);
    });
  });

  // =========================================================================
  // 5. RNG Locked Blocks Operations
  // =========================================================================

  describe("rngLocked blocks reverseFlip", function () {
    it("reverseFlip reverts with RngLocked while VRF is pending", async function () {
      const { game, deployer, advanceModule } = await loadFixture(
        deployFullProtocol
      );

      await advanceToNextDay();
      await issueFirstRequest(game, deployer);

      expect(await game.rngLocked()).to.equal(true);

      await expect(
        game.connect(deployer).reverseFlip(eth("100"))
      ).to.be.revertedWithCustomError(advanceModule, "RngLocked");
    });
  });

  // =========================================================================
  // 6. Normal Fulfillment Within Timeout Window
  // =========================================================================

  describe("normal fulfillment within the 20-hour window", function () {
    it("fulfilling VRF within the 20h window succeeds without retry", async function () {
      const { game, deployer, mockVRF } = await loadFixture(deployFullProtocol);

      await advanceToNextDay();
      await issueFirstRequest(game, deployer);

      const requestId = await getLastVRFRequestId(mockVRF);

      // Fulfill after only 1 hour (well within the 20-hour window).
      await advanceTime(3600);
      await mockVRF.fulfillRandomWords(requestId, 87654321n);

      expect(await game.isRngFulfilled()).to.equal(true);
      expect(await game.rngLocked()).to.equal(true); // Still locked until processing.
    });

    it("processing after in-window fulfillment unlocks RNG", async function () {
      const { game, deployer, mockVRF } = await loadFixture(deployFullProtocol);

      await advanceToNextDay();
      await issueFirstRequest(game, deployer);

      const requestId = await getLastVRFRequestId(mockVRF);
      await advanceTime(3600);
      await mockVRF.fulfillRandomWords(requestId, 11111n);

      // Word accepted before processing.
      expect(await game.isRngFulfilled()).to.equal(true);

      await drainCommittedWork(game, deployer, mockVRF);
    });
  });

  // =========================================================================
  // 7. State Consistency After Full Retry Cycle
  // =========================================================================

  describe("RNG state consistency after timeout-retry-fulfill-process cycle", function () {
    it("rngLocked is false and isRngFulfilled is false after complete cycle", async function () {
      const { game, deployer, mockVRF, admin, rngModule } = await loadFixture(deployFullProtocol);

      // Cycle 1: normal day advance.
      await advanceToNextDay();
      await issueFirstRequest(game, deployer);
      const id1 = await getLastVRFRequestId(mockVRF);
      await mockVRF.fulfillRandomWords(id1, 111n);
      await drainCommittedWork(game, deployer, mockVRF);

      // Cycle 2: trigger timeout and retry.
      await advanceToNextDay();
      await issueFirstRequest(game, deployer); // new request.
      await advanceToNextDay();
      await advanceTime(20 * 3600 + 60);
      await ownerAction(admin.connect(deployer), "retryGameRng", []); // retry.

      const retryId = await getLastVRFRequestId(mockVRF);
      await mockVRF.fulfillRandomWords(retryId, 222n);
      await drainCommittedWork(game, deployer, mockVRF);

      expect(await game.rngLocked()).to.equal(false);
      expect(await game.isRngFulfilled()).to.equal(false);
    });

    it("game is not in gameover and not in jackpot phase after retry cycle", async function () {
      const { game, deployer, mockVRF, admin, rngModule } = await loadFixture(deployFullProtocol);

      await sealGenesisDay(game, deployer, mockVRF);

      await advanceToNextDay();
      await issueFirstRequest(game, deployer);

      await advanceTime(20 * 3600 + 60);
      await ownerAction(admin.connect(deployer), "retryGameRng", []);

      const retryId = await getLastVRFRequestId(mockVRF);
      await mockVRF.fulfillRandomWords(retryId, 333n);
      await drainCommittedWork(game, deployer, mockVRF);

      expect(await game.gameOver()).to.equal(false);
      expect(await game.jackpotPhase()).to.equal(false);
    });

    it("can proceed to the next day's advance after a retry cycle completes", async function () {
      const { game, deployer, mockVRF, admin, rngModule } = await loadFixture(deployFullProtocol);

      // Day 1: seal genesis, then first request, timeout, retry, fulfill, drain.
      await sealGenesisDay(game, deployer, mockVRF);
      await advanceToNextDay();
      await issueFirstRequest(game, deployer);
      await advanceTime(20 * 3600 + 60);
      await ownerAction(admin.connect(deployer), "retryGameRng", []);
      const retryId = await getLastVRFRequestId(mockVRF);
      await mockVRF.fulfillRandomWords(retryId, 444n);
      await drainCommittedWork(game, deployer, mockVRF);

      // Day 2: fresh normal advance must succeed without errors (no brick).
      await advanceToNextDay();
      const tx = await game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 });
      const receipt = await tx.wait();
      expect(receipt.status).to.equal(1);

      // A new VRF request is issued for the new day's cycle. The first new-day
      // advance clears the daily ticket-drain gate (perpetual vault/DGNRS tickets
      // queued at construction), so the fresh request lands on a subsequent
      // advance; drive until it appears (proving the game resumes a normal cycle).
      let newId = await getLastVRFRequestId(mockVRF);
      for (let i = 0; i < 10 && newId <= retryId; i++) {
        await game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 });
        newId = await getLastVRFRequestId(mockVRF);
      }
      expect(newId).to.be.gt(retryId);
    });
  });

  // =========================================================================
  // 8. Access Control for rawFulfillRandomWords
  // =========================================================================

  describe("rawFulfillRandomWords access control during stall scenario", function () {
    it("direct call from alice reverts (not VRF coordinator)", async function () {
      const { game, deployer, alice } = await loadFixture(deployFullProtocol);

      await advanceToNextDay();
      await issueFirstRequest(game, deployer);

      await expect(
        game.connect(alice).rawFulfillRandomWords(1n, [999n])
      ).to.be.revertedWithCustomError(errorAbi("OnlyCoordinator()"), "OnlyCoordinator");
    });

    it("direct call from deployer reverts (not VRF coordinator)", async function () {
      const { game, deployer } = await loadFixture(deployFullProtocol);

      await advanceToNextDay();
      await issueFirstRequest(game, deployer);

      await expect(
        game.connect(deployer).rawFulfillRandomWords(1n, [999n])
      ).to.be.revertedWithCustomError(errorAbi("OnlyCoordinator()"), "OnlyCoordinator");
    });
  });
});
