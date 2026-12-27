import hre from "hardhat";

import { driveDailyCycle } from "./dailyCycle.js";
import { eth, advanceToNextDay, ZERO_BYTES32 } from "./testUtils.js";

const DIRECT_ETH = 0; // MintPaymentKind.DirectEth

/** Buy N full tickets with direct ETH. 1 full ticket = qty 400 = costs priceWei. */
export async function buyFullTickets(game, buyer, n, totalEth, affiliateCode = ZERO_BYTES32) {
  return game.connect(buyer).purchaseOrderFor(
    0,
    BigInt(n) * 400n,
    0n,
    affiliateCode,
    DIRECT_ETH,
    false,
    { value: eth(totalEth) }
  );
}

/**
 * Fill the prize pool well above the 50 ETH bootstrap target.
 * Each buyer: whale bundle (2.4 ETH) + 500 full tickets (5 ETH) = 7.4 ETH.
 */
export async function heavyPurchases(game, buyers) {
  for (const buyer of buyers) {
    try {
      await game
        .connect(buyer)
        .purchaseWhalePass(0, 1, hre.ethers.ZeroHash, { value: eth(2.4) });
    } catch {
      // The whale pass may be unavailable to some buyers.
    }
    await buyFullTickets(game, buyer, 500, 5);
  }
}

/** Advance to the next wall day and drive it until the engine is idle. */
export async function driveOneCycle(game, deployer, mockVRF, advanceModule, word) {
  await advanceToNextDay();
  return driveDailyCycle(game, deployer, mockVRF, advanceModule, word);
}

/**
 * Spend one day on a small purchase so purchaseDays > 1 on the next cycle, which keeps
 * turbo (1 day) from firing when the target is met on the following day.
 */
export async function warmUpDay(game, deployer, mockVRF, advanceModule, buyer) {
  await buyFullTickets(game, buyer, 10, 0.1);
  await driveOneCycle(game, deployer, mockVRF, advanceModule, 7n);
}

/**
 * Drive daily cycles until the game is in jackpot phase. Returns true if reached.
 * A turbo jackpot completes within a single cycle, so this cannot observe one.
 */
export async function driveToJackpotPhase(game, deployer, mockVRF, advanceModule) {
  for (let cycle = 0; cycle < 30; cycle++) {
    await driveOneCycle(game, deployer, mockVRF, advanceModule, BigInt(cycle * 1000 + 42));
    if (await game.jackpotPhase()) return true;
  }
  return false;
}
