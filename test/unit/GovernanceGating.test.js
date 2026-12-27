import { ownerAction } from "../helpers/deployFixture.js";
import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import { expect } from "chai";
import hre from "hardhat";
import {
  deployFullProtocol,
  restoreAddresses,
} from "../helpers/deployFixture.js";
import {
  eth,
  advanceTime,
  advanceToNextDay,
  getLastVRFRequestId,
  ZERO_ADDRESS,
} from "../helpers/testUtils.js";
import { impersonate, stopImpersonating } from "../helpers/charityFixture.js";

// Initial DGVE supply: 1 trillion tokens (18 decimals)
const INITIAL_SUPPLY = 1_000_000_000_000n * 10n ** 18n;

// Game day resets at 22:57 UTC = 82620 seconds from midnight
const JACKPOT_RESET_TIME = 82620;
const DAY_SECONDS = 86400;

/**
 * Get a contract instance for the DGVE (ethShare) ERC20 token.
 */
async function getDgveToken(vault) {
  return hre.ethers.getContractAt("DegenerusVaultShare", await vault.dgve());
}

/**
 * Jump to the next game day boundary plus an offset.
 * Game days reset at JACKPOT_RESET_TIME (22:57 UTC).
 * @param {number} offsetSeconds - Seconds after the boundary (default: 5)
 */
async function jumpToNextGameDayBoundary(offsetSeconds = 5) {
  const block = await hre.ethers.provider.getBlock("latest");
  const currentBoundaryIdx = Math.floor(
    (block.timestamp - JACKPOT_RESET_TIME) / DAY_SECONDS
  );
  const nextBoundaryTs =
    (currentBoundaryIdx + 1) * DAY_SECONDS + JACKPOT_RESET_TIME;
  await hre.ethers.provider.send("evm_setNextBlockTimestamp", [
    nextBoundaryTs + offsetSeconds,
  ]);
  await hre.ethers.provider.send("evm_mine");
}

/**
 * Advance the game through one full day cycle.
 * Run the real miner chain until the target day seals and its read work finishes.
 * Prior read consumers may run before a new daily request; the retained request ID
 * alone does not mean there is a new request to fulfill.
 */
async function advanceGameOneDay(game, caller, mockVRF) {
  const targetDay = BigInt(await game.currentDayView_g542950());
  const address = await game.getAddress();
  for (let i = 0; i < 128; ++i) {
    const state = BigInt(await hre.ethers.provider.getStorage(address, 0));
    const sealedDay = (state >> 24n) & 0xffffffn;
    if (sealedDay >= targetDay && !await game.rngLocked() && (state & (1n << 248n)) !== 0n) return;
    const reqId = await getLastVRFRequestId(mockVRF);
    if (reqId > 0n) {
      const request = await mockVRF.pendingRequests(reqId);
      if (!request.fulfilled) {
        await mockVRF.fulfillRandomWords(reqId, BigInt(hre.ethers.keccak256(hre.ethers.toBeHex(reqId, 32))));
      }
    }
    await game.connect(caller).mineRun(0, { gasLimit: 16_777_216 });
  }
  throw new Error("miner chain did not seal the target day and finish its read consumers");
}

describe("Governance & Gating", function () {
  after(() => restoreAddresses());

  // ===========================================================================
  // A DGVE majority runs owner-gated calls through governance
  // ===========================================================================
  describe("DGVE majority governs owner-gated calls", function () {
    it("alice runs an owner-gated call after receiving 51% DGVE", async function () {
      const { game, vault, deployer, alice } =
        await loadFixture(deployFullProtocol);

      const dgve = await getDgveToken(vault);
      const amount = (INITIAL_SUPPLY * 51n) / 100n;
      await dgve.connect(deployer).transfer(alice.address, amount);

      await expect(
        ownerAction(game.connect(alice), "setLootboxRngThreshold", [eth("1")])
      ).to.not.be.reverted;
    });
  });

  // ===========================================================================
  // shutdownVrf() reverts for non-GAME callers
  // ===========================================================================
  describe("shutdownVrf() only callable by GAME", function () {
    it("reverts with NotAuthorized when called by deployer", async function () {
      const { admin, deployer } = await loadFixture(deployFullProtocol);
      await expect(
        admin.connect(deployer).shutdownVrf()
      ).to.be.revertedWithCustomError(admin, "NotAuthorized");
    });

    it("reverts with NotAuthorized when called by alice", async function () {
      const { admin, alice } = await loadFixture(deployFullProtocol);
      await expect(
        admin.connect(alice).shutdownVrf()
      ).to.be.revertedWithCustomError(admin, "NotAuthorized");
    });

    it("reverts with NotAuthorized when called by vault", async function () {
      const { admin, vault } = await loadFixture(deployFullProtocol);
      const vaultAddr = await vault.getAddress();
      const vaultSigner = await impersonate(vaultAddr);

      await expect(
        admin.connect(vaultSigner).shutdownVrf()
      ).to.be.revertedWithCustomError(admin, "NotAuthorized");

      await stopImpersonating(vaultAddr);
    });
  });

  // ===========================================================================
  // shutdownVrf() silently succeeds when subscriptionId is already 0
  // ===========================================================================
  describe("shutdownVrf() no-op when subscriptionId is 0", function () {
    it("does not emit any events when subscriptionId is already 0", async function () {
      const { admin, game } = await loadFixture(deployFullProtocol);
      const gameAddr = await game.getAddress();
      const gameSigner = await impersonate(gameAddr);

      await admin.connect(gameSigner).shutdownVrf();
      expect(await admin.subscriptionId()).to.equal(0n);

      const tx = await admin.connect(gameSigner).shutdownVrf();
      const receipt = await tx.wait();
      expect(receipt.logs.length).to.equal(0);

      await stopImpersonating(gameAddr);
    });
  });

  // Mining participation is open. This compatibility view says nothing about whether
  // one call performs enough successful work to cross the measured-gas reward floor.
  describe("Mining participation is independent of role and day windows", function () {
    it("all addresses pass before and after the former time windows", async function () {
      const { game, deployer, alice, bob, carol } = await loadFixture(deployFullProtocol);
      await jumpToNextGameDayBoundary(5);
      for (const account of [ZERO_ADDRESS, deployer.address, alice.address, bob.address, carol.address]) {
        expect(await game.bountyEligible(account)).to.equal(true);
      }
      await advanceTime(16 * 60);
      expect(await game.bountyEligible(alice.address)).to.equal(true);
      await advanceTime(15 * 60);
      expect(await game.bountyEligible(alice.address)).to.equal(true);
    });

    it("a fresh non-minter can run due work immediately after the reset", async function () {
      const { game, deployer, alice, mockVRF } = await loadFixture(deployFullProtocol);
      await advanceToNextDay();
      await advanceGameOneDay(game, deployer, mockVRF);
      await jumpToNextGameDayBoundary(5);
      expect(await game.bountyEligible(alice.address)).to.equal(true);
      await expect(game.connect(alice).mineRun(0, { gasLimit: 16_777_216 })).to.not.be.reverted;
      expect(await game.rngLocked()).to.equal(true);
    });
  });

  // ===========================================================================
  // Cross-cutting: DGVE ownership transfer changes governance control
  // ===========================================================================
  describe("Cross-cutting: DGVE transfer changes who controls governance", function () {
    it("ownership transfers from deployer to alice via DGVE transfer", async function () {
      const { admin, game, vault, deployer, alice } =
        await loadFixture(deployFullProtocol);

      const dgve = await getDgveToken(vault);

      const amount = (INITIAL_SUPPLY * 52n) / 100n;
      await dgve.connect(deployer).transfer(alice.address, amount);

      await expect(
        ownerAction(game.connect(alice), "setLootboxRngThreshold", [eth("1")])
      ).to.not.be.reverted;

      await expect(
        game.connect(deployer).setLootboxRngThreshold(eth("1"))
      ).to.be.revertedWithCustomError(game, "OnlyVault");
    });
  });
});
