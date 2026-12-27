import hre from "hardhat";
import { giveWalletId } from "./deployFixture.js";
import { impersonate, stopImpersonating } from "./charityFixture.js";

/** A bytes32 affiliate code from a short ASCII string. */
export function toBytes32(str) {
  return hre.ethers.encodeBytes32String(str);
}

/**
 * Run `call(gameSigner, senderId)` while impersonating the Game, giving `sender` a wallet ID.
 */
export async function asGame(game, sender, call) {
  const gameAddr = await game.getAddress();
  const gameSigner = await impersonate(gameAddr);
  try {
    return await call(gameSigner, await giveWalletId(game, sender));
  } finally {
    await stopImpersonating(gameAddr);
  }
}

/**
 * Call payAffiliate as the Game. Returns the transaction response.
 */
export function payAffiliateAsGame(
  game,
  affiliate,
  amount,
  code,
  sender,
  lvl,
  isFreshEth,
  lootboxActivityScore = 0
) {
  return asGame(game, sender, (gameSigner, senderId) =>
    affiliate
      .connect(gameSigner)
      .payAffiliate(amount, code, senderId, lvl, isFreshEth, lootboxActivityScore)
  );
}

/**
 * staticCall payAffiliate as the Game: the return value without mutating state.
 */
export function payAffiliateAsGameStatic(
  game,
  affiliate,
  amount,
  code,
  sender,
  lvl,
  isFreshEth,
  lootboxActivityScore = 0
) {
  return asGame(game, sender, (gameSigner, senderId) =>
    affiliate
      .connect(gameSigner)
      .payAffiliate.staticCall(amount, code, senderId, lvl, isFreshEth, lootboxActivityScore)
  );
}
