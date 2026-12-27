import { ownerAction } from "../helpers/deployFixture.js";
/**
 * @file EthInvariant.test.js
 * @description ETH solvency invariant tests for Degenerus protocol.
 *
 * Tests the solvency invariant:
 *   game.balance + steth.balanceOf(game) >= currentPool + nextPool + futurePool + claimablePool
 *
 * across 6 state sequences:
 *   1. Fresh deploy
 *   2. After purchase
 *   3. After mineFlip (VRF request)
 *   4. After VRF fulfillment + processing
 *   5. After adminStakeEthForStEth
 *   6. Game-over terminal state
 *
 * Every claimable credit is expected to be matched by a pool or sink debit.
 */

import { expect } from "chai";
import hre from "hardhat";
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
  ZERO_BYTES32,
} from "../helpers/testUtils.js";
import {
  assertSolvencyInvariant,
  assertClaimablePoolConsistency,
} from "../helpers/invariantUtils.js";

const MintPaymentKind = { DirectEth: 0, Claimable: 1, Combined: 2 };

// 912 days in seconds: far past the purchase timeout, so it ends a level-0 game
const SECONDS_912_DAYS = 912 * 86400;

async function buyTicket(game, player) {
  const priceWei = await game.mintPrice(); // 0.01 ETH
  await game.connect(player).purchaseOrderFor(
    0, // buyer = msg.sender
    400n,         // 4 scaled tickets = 1 full ticket
    0n,           // no lootbox
    ZERO_BYTES32, // no affiliate
    MintPaymentKind.DirectEth,
    false,
    { value: priceWei }
  );
}

describe("EthInvariant", function () {
  after(function () {
    restoreAddresses();
  });

  // ===========================================================================
  // Checkpoint 1: Fresh deploy
  // ===========================================================================
  it("1. Fresh deploy — solvency invariant holds", async function () {
    const { game, mockStETH } = await loadFixture(deployFullProtocol);
    await assertSolvencyInvariant(game, mockStETH);
  });

  // ===========================================================================
  // Checkpoint 2: After purchase
  // ===========================================================================
  it("2. After purchase — solvency invariant holds", async function () {
    const { game, mockStETH, alice } = await loadFixture(deployFullProtocol);

    await buyTicket(game, alice);

    await assertSolvencyInvariant(game, mockStETH);
  });

  // ===========================================================================
  // Checkpoint 3: After mineFlip (VRF request issued)
  // ===========================================================================
  it("3. After mineFlip (VRF request) — solvency invariant holds", async function () {
    const { game, mockStETH, deployer } = await loadFixture(deployFullProtocol);

    // Advance to next day and call mineFlip — this issues a VRF request
    await advanceToNextDay();
    await game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 });

    await assertSolvencyInvariant(game, mockStETH);
  });

  // ===========================================================================
  // Checkpoint 4: After VRF fulfillment + processing
  // ===========================================================================
  it("4. After VRF fulfillment — solvency invariant holds", async function () {
    const { game, mockStETH, deployer, mockVRF } = await loadFixture(
      deployFullProtocol
    );

    // Advance and trigger VRF
    await advanceToNextDay();
    await game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 });

    for (let i = 0; i < 15 && (await getLastVRFRequestId(mockVRF)) === 0n; i++) {
      await game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 });
    }
    const requestId = await getLastVRFRequestId(mockVRF);
    expect(requestId).to.be.gt(0n);
    await mockVRF.fulfillRandomWords(requestId, 123456n);

    // Process the fulfilled word (may take multiple mineFlip calls)
    for (let i = 0; i < 15; i++) {
      if (!(await game.rngLocked())) break;
      await game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 });
    }

    await assertSolvencyInvariant(game, mockStETH);
  });

  // ===========================================================================
  // Checkpoint 5: After adminStakeEthForStEth
  // ===========================================================================
  it("5. After adminStakeEthForStEth — solvency invariant holds (ETH→stETH conversion)", async function () {
    const { game, mockStETH, deployer, alice } = await loadFixture(
      deployFullProtocol
    );

    // Purchase to put ETH into the game contract
    await buyTicket(game, alice);

    // Staking is limited to ETH above the claimable pool plus the native VRF funding target, so
    // give the game untracked ETH (yield) well past both and stake a slice of it.
    const gameAddr = await game.getAddress();
    await hre.network.provider.send("hardhat_setBalance", [gameAddr, "0x" + eth("10").toString(16)]);
    const stBefore = await mockStETH.balanceOf(gameAddr);
    // deployer is vault owner (holds 100% DGVE); calls game.adminStakeEthForStEth directly
    await ownerAction(game.connect(deployer), "adminStakeEthForStEth", [eth("1")]);
    expect(await mockStETH.balanceOf(gameAddr)).to.be.gt(stBefore);

    // After staking, ETH decreases but stETH increases — invariant still holds
    await assertSolvencyInvariant(game, mockStETH);
  });

  // ===========================================================================
  // Checkpoint 6: Game-over terminal state
  // ===========================================================================
  it("6. Game-over terminal state — solvency invariant holds", async function () {
    const { game, mockStETH, deployer, mockVRF, alice } = await loadFixture(
      deployFullProtocol
    );

    // Purchase some tickets first to fund the pools
    await buyTicket(game, alice);

    // Trigger game-over by warping far past the purchase timeout (level 0).
    // The terminal drain is multi-tx (entropy round → ticket-drain pass →
    // gameOver drain), so loop mineFlip — fulfilling any VRF request it
    // issues — until gameOver latches (established pattern from GameOver.test.js).
    await advanceTime(SECONDS_912_DAYS + 86400);

    for (let i = 0; i < 12; i++) {
      const reqBefore = await getLastVRFRequestId(mockVRF);
      try {
        await game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 });
      } catch {
        /* may revert mid-sequence; keep driving */
      }
      const reqAfter = await getLastVRFRequestId(mockVRF);
      if (reqAfter > reqBefore) {
        try {
          await mockVRF.fulfillRandomWords(reqAfter, 42n);
        } catch {}
      }
      if (await game.gameOver()) break;
    }

    // Verify game is over
    expect(await game.gameOver()).to.equal(
      true,
      "Game should be over after the purchase timeout"
    );

    // Solvency invariant holds in game-over terminal state
    await assertSolvencyInvariant(game, mockStETH);

    // Also verify per-player consistency for alice (may have no winnings at level 0)
    await assertClaimablePoolConsistency(game, [alice.address, deployer.address]);
  });
});
