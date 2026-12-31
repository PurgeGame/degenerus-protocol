import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import { expect } from "chai";
import hre from "hardhat";
import {
  deployFullProtocol,
  restoreAddresses,
  giveWalletId,
} from "../helpers/deployFixture.js";
import {
  eth,
  advanceTime,
  getLastVRFRequestId,
  errorAbi,
} from "../helpers/testUtils.js";

// Time constants (seconds)
const DAY = 86400;
// Far past the 30 days without a completed daily round that end the game (_VRF_DEAD_TIMEOUT).
const IDLE_WARP_DAYS = 250;

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/**
 * Trigger game over at level 0 via the idle-timeout liveness path.
 * The drain is multi-tx (entropy round, then a ticket-drain pass, then the
 * terminal gameOver drain), so loop mineFlip — fulfilling any VRF request —
 * until gameOver latches.
 */
async function triggerGameOverAtLevel0(game, caller, mockVRF) {
  for (let i = 0; i < 12; i++) {
    const reqBefore = await getLastVRFRequestId(mockVRF);
    try {
      await game.connect(caller).mineRun(0, { gasLimit: 16_777_216 });
    } catch {
      /* may revert mid-sequence; keep driving */
    }
    const reqAfter = await getLastVRFRequestId(mockVRF);
    if (reqAfter > reqBefore) {
      try {
        await mockVRF.fulfillRandomWords(reqAfter, 42n);
      } catch {}
    }
    if (await game.gameOver()) return;
  }
}

// ===========================================================================
// TEST SUITE
// ===========================================================================

describe("SecurityEconHardening", function () {
  after(() => restoreAddresses());

  // =========================================================================
  // Whale bundle purchase reverts after gameOver
  // =========================================================================
  describe("Whale bundle blocked after gameOver", function () {
    it("purchaseWhalePass reverts after gameOver at level 0", async function () {
      const { game, deployer, alice, mockVRF } =
        await loadFixture(deployFullProtocol);

      // Idle past the 30-day stall limit
      await advanceTime(IDLE_WARP_DAYS * DAY + DAY);
      await triggerGameOverAtLevel0(game, deployer, mockVRF);
      expect(await game.gameOver()).to.equal(true);

      // Whale bundle at level 0 costs 2.4 ETH
      await expect(
        game
          .connect(alice)
          .purchaseWhalePass(0, 1, hre.ethers.ZeroHash, { value: eth(2.4) })
      ).to.be.revertedWithCustomError(errorAbi("GameOver()"), "GameOver");
    });
  });

  // =========================================================================
  // Lazy pass purchase reverts after gameOver
  // =========================================================================
  describe("Lazy pass blocked after gameOver", function () {
    it("purchaseLazyPass reverts after gameOver at level 0", async function () {
      const { game, deployer, alice, mockVRF } =
        await loadFixture(deployFullProtocol);

      await advanceTime(IDLE_WARP_DAYS * DAY + DAY);
      await triggerGameOverAtLevel0(game, deployer, mockVRF);
      expect(await game.gameOver()).to.equal(true);

      // Lazy pass at level 0 costs 0.24 ETH
      await expect(
        game
          .connect(alice)
          .purchaseLazyPass(0, hre.ethers.ZeroHash, { value: eth(0.24) })
      ).to.be.revertedWithCustomError(errorAbi("GameOver()"), "GameOver");
    });
  });

  // =========================================================================
  // receive() reverts after gameOver (plain ETH transfers blocked)
  // =========================================================================
  describe("receive() blocked after gameOver", function () {
    it("plain ETH transfer to game reverts after gameOver", async function () {
      const { game, deployer, alice, mockVRF } =
        await loadFixture(deployFullProtocol);

      await giveWalletId(game, alice.address);
      // Verify receive() works before gameOver
      const gameAddr = await game.getAddress();
      await expect(
        alice.sendTransaction({ to: gameAddr, value: eth(1) })
      ).to.not.be.reverted;

      await advanceTime(IDLE_WARP_DAYS * DAY + DAY);
      await triggerGameOverAtLevel0(game, deployer, mockVRF);
      expect(await game.gameOver()).to.equal(true);

      // Now receive() should revert
      await expect(
        alice.sendTransaction({ to: gameAddr, value: eth(1) })
      ).to.be.revertedWithCustomError(errorAbi("GameOver()"), "GameOver");
    });
  });

  // =========================================================================
  // Deity pass purchase mints the NFT
  // =========================================================================
  describe("Deity pass purchase", function () {
    it("a deity pass NFT is minted on purchase", async function () {
      const { game, deityPass, alice } = await loadFixture(deployFullProtocol);

      // Before purchase, the buyer holds no deity pass NFT.
      expect(
        await deityPass.balanceOf(alice.address)
      ).to.equal(0);

      // Purchase deity pass (symbol 0, base price 24 ETH)
      await game
        .connect(alice)
        .purchaseDeityPass(0, 4, hre.ethers.ZeroHash, { value: eth(24) });

      // After purchase, the buyer holds exactly one deity pass NFT (the
      // HAS_DEITY_PASS gate blocks a second; deityPassPricePaid records the price).
      expect(
        await deityPass.balanceOf(alice.address)
      ).to.equal(1);
    });
  });

  // =========================================================================
  // The game-over drain pays once
  // =========================================================================
  describe("GameOver drain", function () {
    it("gameOverFinalJackpotPaid prevents double-drain", async function () {
      const { game, deployer, alice, mockVRF } =
        await loadFixture(deployFullProtocol);

      await game
        .connect(alice)
        .purchaseDeityPass(0, 4, hre.ethers.ZeroHash, { value: eth(24) });

      await advanceTime(IDLE_WARP_DAYS * DAY + DAY);
      await triggerGameOverAtLevel0(game, deployer, mockVRF);
      expect(await game.gameOver()).to.equal(true);

      const claimAfterFirst = await game.claimableWinningsOf(alice.address);

      // Calling mineFlip again should not increase claimable (drain already done)
      try {
        await game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 });
      } catch {
        // May revert or be a no-op
      }

      const claimAfterSecond = await game.claimableWinningsOf(alice.address);
      expect(claimAfterSecond).to.equal(claimAfterFirst);
    });
  });

  // =========================================================================
  // subscriptionId stored as uint256, large IDs handled
  // =========================================================================
  describe("uint256 subscriptionId", function () {


    it("subscriptionId exposes uint256 in the ABI", async function () {
      const { admin } = await loadFixture(deployFullProtocol);

      // The storage slot is uint256. Verify the ABI encodes it as uint256
      // by checking the function fragment
      const frag = admin.interface.getFunction("subscriptionId");
      expect(frag.outputs[0].type).to.equal("uint256");
    });
  });

  // =========================================================================
  // 1 wei sentinel preserved in claimable winnings
  // =========================================================================
  describe("1 wei sentinel in claimable winnings", function () {
    it("claimWinnings reverts if balance is only 1 wei (sentinel)", async function () {
      const { game, deployer, alice, mockVRF } =
        await loadFixture(deployFullProtocol);

      await game
        .connect(alice)
        .purchaseDeityPass(0, 4, hre.ethers.ZeroHash, { value: eth(24) });

      await advanceTime(IDLE_WARP_DAYS * DAY + DAY);
      await triggerGameOverAtLevel0(game, deployer, mockVRF);

      // First claim succeeds
      await game.connect(alice)["claimClaimable(uint32)"](0);
      expect(await game.claimableWinningsOf(alice.address)).to.equal(1n);

      // Second claim should revert (only 1 wei = sentinel, nothing to claim)
      await expect(
        game.connect(alice)["claimClaimable(uint32)"](0)
      ).to.be.revertedWithCustomError(errorAbi("NothingToClaim()"), "NothingToClaim");
    });
  });

  // =========================================================================
  // Multi-level scatter targeting (terminal jackpot)
  // =========================================================================
  describe("Multi-level scatter targeting", function () {
    it("terminal jackpot worker takes an explicit target level (runTerminalJackpotWork)", async function () {
      // The game-over drain pays the final ticket cohort through
      // runTerminalJackpotWork(poolWei, targetLvl, rngWord, allowance): the GameOver
      // module passes the phase-correct terminal level, so the trait-bucket scatter
      // samples that level's ticketholders rather than an implied current level.
      //
      // Structural test: the live worker on the jackpot module exposes the target level.
      const { jackpotModule } = await loadFixture(deployFullProtocol);
      const frag = jackpotModule.interface.getFunction("runTerminalJackpotWork");
      expect(frag).to.not.be.null;
      expect(frag.inputs.map((i) => `${i.type} ${i.name}`)).to.deep.equal([
        "uint256 poolWei",
        "uint24 targetLvl",
        "uint256 rngWord",
        "uint256 allowance",
      ]);
    });
  });
});
