import { expect } from "chai";
import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import {
  deployFullProtocol,
  restoreAddresses,
} from "../helpers/deployFixture.js";
import {
  advanceToNextDay,
  getLastVRFRequestId,
  errorAbi,
} from "../helpers/testUtils.js";

/**
 * VRFIntegration tests.
 *
 * Tests the Chainlink VRF request/fulfillment cycle as exercised through the
 * DegenerusGame contract and its advance module.
 *
 * Key behaviors under test:
 *  1. Request cycle: mineFlip issues a VRF request → rngLocked = true.
 *  2. Processing: after fulfillment, mineFlip() calls consume the word, process tickets and
 *     unlock RNG, for small and maximal words and across consecutive days.
 *  3. State: a second mineFlip() while VRF is pending reverts with RngNotReady.
 *  4. Nudges: reverseFlip() charges FLIP, so a caller holding none reverts.
 */
describe("VRFIntegration", function () {
  after(function () {
    restoreAddresses();
  });

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  /**
   * Drive all advance calls needed to completely unlock RNG after VRF fulfillment.
   */
  async function drainTickets(game, caller) {
    for (let i = 0; i < 30; i++) {
      if (!await game.rngLocked()) break;
      await game.connect(caller).mineRun(0, { gasLimit: 16_777_216 });
    }
  }

  // Craps windows request mid-day words at any native subscription balance, so the call that
  // unlocks a day can issue a scheduled request. Answer and publish those before the next day.
  async function settleMidday(game, caller, mockVRF) {
    for (let i = 0; i < 64; i++) {
      if (await game.rngLocked()) return;
      const id = await getLastVRFRequestId(mockVRF);
      if (id > 0n && !(await mockVRF.pendingRequests(id)).fulfilled) {
        await (await mockVRF.fulfillRandomWords(id, 5n)).wait();
      } else if (await game.rngComplete()) {
        return;
      }
      try {
        await (await game.connect(caller).mineRun(0, { gasLimit: 16_777_216 })).wait();
      } catch (error) {
        if (await game.rngComplete()) return;
        throw error;
      }
    }
    throw new Error("scheduled mid-day requests did not settle");
  }

  // ---------------------------------------------------------------------------
  // VRF request lifecycle
  // ---------------------------------------------------------------------------

  describe("VRF request issuance", function () {
    it("a second mineFlip call during pending VRF (before timeout) reverts", async function () {
      const { game, deployer } = await loadFixture(deployFullProtocol);

      await advanceToNextDay();
      await game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 }); // issues VRF request

      // Before fulfillment and inside the 20h retry window, a second call reverts
      // with RngNotReady.
      await expect(
        game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 })
      ).to.be.revertedWithCustomError(errorAbi("RngNotReady()"), "RngNotReady");
    });
  });

  // ---------------------------------------------------------------------------
  // VRF fulfillment
  // ---------------------------------------------------------------------------

  describe("VRF fulfillment via mock coordinator", function () {
    it("fulfillment with word=2 (small non-zero value) produces valid results", async function () {
      const { game, deployer, mockVRF } = await loadFixture(deployFullProtocol);

      // word=1 causes win=true (odd) which triggers bonus payout handling;
      // use word=2 (even, loss) to test a clean path.
      await advanceToNextDay();
      await game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 });
      const requestId = await getLastVRFRequestId(mockVRF);
      await mockVRF.fulfillRandomWords(requestId, 2n);
      await drainTickets(game, deployer);

      expect(await game.rngLocked()).to.equal(false);
    });

    it("fulfillment with word=max uint256 produces valid results", async function () {
      const { game, deployer, mockVRF } = await loadFixture(deployFullProtocol);
      const MAX_UINT256 = (1n << 256n) - 1n;

      await advanceToNextDay();
      await game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 });
      const requestId = await getLastVRFRequestId(mockVRF);
      await mockVRF.fulfillRandomWords(requestId, MAX_UINT256);
      await drainTickets(game, deployer);

      expect(await game.rngLocked()).to.equal(false);
    });
  });

  // ---------------------------------------------------------------------------
  // Nudge payment
  // ---------------------------------------------------------------------------

  describe("nudge payment", function () {
    it("reverseFlip reverts on the FLIP burn when the caller holds none", async function () {
      const { game, coin, alice } = await loadFixture(deployFullProtocol);

      expect(await game.rngLocked()).to.equal(false);

      // 100 FLIP is the live price of the first nudge, so the call reaches the burn.
      await expect(
        game.connect(alice).reverseFlip(100n)
      ).to.be.revertedWithCustomError(coin, "Insufficient");
    });
  });

  // ---------------------------------------------------------------------------
  // Multi-day VRF cycle
  // ---------------------------------------------------------------------------

  describe("multi-day VRF cycle", function () {
    it("three consecutive day cycles each issue and resolve their own VRF request", async function () {
      const { game, deployer, mockVRF } = await loadFixture(deployFullProtocol);

      for (let day = 1; day <= 3; day++) {
        await advanceToNextDay();

        // Issue VRF request.
        await game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 });
        expect(await game.rngLocked()).to.equal(
          true,
          `Day ${day}: expected rngLocked after request`
        );

        const requestId = await getLastVRFRequestId(mockVRF);
        expect(requestId).to.be.gt(0);

        // Fulfill.
        await mockVRF.fulfillRandomWords(requestId, BigInt(day) * 11111n);

        // Process.
        await drainTickets(game, deployer);
        await settleMidday(game, deployer, mockVRF);
        expect(await game.rngLocked()).to.equal(
          false,
          `Day ${day}: expected rngLocked cleared after process`
        );
        expect(await game.isRngFulfilled()).to.equal(
          false,
          `Day ${day}: expected rngWordCurrent cleared`
        );
      }
    });
  });
});
