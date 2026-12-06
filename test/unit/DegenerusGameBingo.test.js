import { expect } from "chai";
import hre from "hardhat";
import * as bucketSeed from "../helpers/bucketSeed.js";
import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import { compiledStorageSlot as deriveStorageSlot } from "../helpers/storageLayout.js";
import {
  deployFullProtocol,
  giveWalletId,
  restoreAddresses,
} from "../helpers/deployFixture.js";

const REWARD_POOL = 3;
const BINGO_DGNRS_BPS = 5n;
const BPS_DENOMINATOR = 10_000n;
const BINGO_FLIP = 1000n;
const ZERO_SLOTS = Array(8).fill(0);
// Slot 0: gameOver is byte 21; rngFlagsAndNudges is bytes 30..31 and its bit 13 is the terminal latch.
const GAME_OVER_MASK = 1n << (21n * 8n);
const TERMINAL_LATCH_MASK = 1n << (30n * 8n + 13n);

let lvlTraitEntrySlot;
let playerClaimWordSlot;



function wordHex(value) {
  return `0x${BigInt(value).toString(16).padStart(64, "0")}`;
}

function traitBucketSlot(level, trait, baseSlot) {
  return BigInt(baseSlot) + (BigInt(level) & 1n) * 256n + BigInt(trait);
}

function arrayElementSlot(lengthSlot, index) {
  return BigInt(hre.ethers.keccak256(wordHex(lengthSlot))) + BigInt(index);
}

async function setStorage(gameAddress, slot, value) {
  await hre.network.provider.send("hardhat_setStorageAt", [
    gameAddress,
    wordHex(slot),
    wordHex(value),
  ]);
}

async function setLevel(gameAddress, newLevel) {
  const header = BigInt(
    await hre.ethers.provider.getStorage(gameAddress, wordHex(0n))
  );
  const levelShift = 12n * 8n;
  const levelMask = 0xffffffn << levelShift;
  await setStorage(
    gameAddress,
    0n,
    (header & ~levelMask) | (BigInt(newLevel) << levelShift)
  );
}

async function seedTraitBucket(gameAddress, level, trait, holders) {
  await bucketSeed.seedTraitBucket(gameAddress, level, trait, holders, {
    traitSlot: lvlTraitEntrySlot,
  });
}

async function seedBingo(gameAddress, level, symbol, holders) {
  const quadrant = symbol >> 3;
  const symbolInQuadrant = symbol & 7;
  const traitBase = (quadrant << 6) | symbolInQuadrant;

  for (let color = 0; color < 8; color++) {
    await seedTraitBucket(
      gameAddress,
      level,
      traitBase | (color << 3),
      holders
    );
  }
}

function bingoClaimLeaf(_level, playerId) {
  return BigInt(hre.ethers.keccak256(
    hre.ethers.AbiCoder.defaultAbiCoder().encode(
      ["uint32", "uint256"], [playerId, playerClaimWordSlot]
    )
  ));
}

async function bingoAtGame(game) {
  return game;
}

function bingoEvents(receipt, bingo) {
  const events = [];
  for (const log of receipt.logs) {
    try {
      const parsed = bingo.interface.parseLog(log);
      if (parsed?.name === "BingoClaimed") events.push(parsed.args);
    } catch {
      // Ignore logs from sDGNRS and Coinflip interactions.
    }
  }
  return events;
}

describe("DegenerusGame simple bingo", function () {
  before(async function () {
    lvlTraitEntrySlot = await deriveStorageSlot("lvlTraitEntry");
    playerClaimWordSlot = await deriveStorageSlot("playerClaimWord");
  });

  after(function () {
    restoreAddresses();
  });

  it("pays the normal 5 bps + 1,000 FLIP reward and stores its parity stamp", async function () {
    const { game, sdgnrs, coinflip, alice } = await loadFixture(
      deployFullProtocol
    );
    const gameAddress = await game.getAddress();
    const bingo = await bingoAtGame(game);
    expect(
      bingo.interface.fragments.some(
        (fragment) =>
          fragment.type === "event" &&
          (fragment.name === "FirstSymbolBingo" ||
            fragment.name === "FirstQuadrantBingo")
      )
    ).to.equal(false);
    const level = 11;
    const symbol = 5;
    await seedBingo(gameAddress, level, symbol, [alice.address]);

    const poolBefore = await sdgnrs.poolBalance(REWARD_POOL);
    const dgnrsBefore = await sdgnrs.balanceOf(alice.address);
    const flipBefore = await coinflip.coinflipAmount(alice.address);
    const expectedDgnrs = (poolBefore * BINGO_DGNRS_BPS) / BPS_DENOMINATOR;

    const receipt = await (
      await bingo
        .connect(alice)
        .claimBingo(0, level, symbol, ZERO_SLOTS)
    ).wait();

    expect(await sdgnrs.balanceOf(alice.address)).to.equal(
      dgnrsBefore + expectedDgnrs
    );
    expect(await sdgnrs.poolBalance(REWARD_POOL)).to.equal(
      poolBefore - expectedDgnrs
    );
    expect(await coinflip.coinflipAmount(alice.address)).to.equal(
      flipBefore + BINGO_FLIP
    );
    expect(
      BigInt(
        await hre.ethers.provider.getStorage(
          gameAddress,
          wordHex(bingoClaimLeaf(level, await game.walletIdOf_g3120(alice.address)))
        )
      )
    ).to.equal(BigInt(level + 1) << (BigInt(level & 1) * 25n));

    const events = bingoEvents(receipt, bingo);
    expect(events).to.have.length(1);
    const [event] = events;
    expect(event.player).to.equal(await game.walletIdOf_g3120(alice.address));
    expect(event.level).to.equal(BigInt(level));
    expect(event.symbol).to.equal(BigInt(symbol));
    expect(event.flipReward).to.equal(BINGO_FLIP);
    expect(event.dgnrsPaid).to.equal(expectedDgnrs);
  });

  it("rejects every second claim on the same level, across symbols and quadrants", async function () {
    const { game, sdgnrs, coinflip, alice } = await loadFixture(
      deployFullProtocol
    );
    const gameAddress = await game.getAddress();
    const bingo = await bingoAtGame(game);
    const level = 12;

    await seedBingo(gameAddress, level, 0, [alice.address]);
    await seedBingo(gameAddress, level, 1, [alice.address]);
    await seedBingo(gameAddress, level, 8, [alice.address]);
    await bingo.connect(alice).claimBingo(0, level, 0, ZERO_SLOTS);
    const dgnrsAfterFirst = await sdgnrs.balanceOf(alice.address);
    const flipAfterFirst = await coinflip.coinflipAmount(alice.address);

    await expect(
      bingo.connect(alice).claimBingo(0, level, 1, ZERO_SLOTS)
    ).to.be.revertedWithCustomError(bingo, "AlreadyClaimed");
    await expect(
      bingo.connect(alice).claimBingo(0, level, 8, ZERO_SLOTS)
    ).to.be.revertedWithCustomError(bingo, "AlreadyClaimed");
    expect(await sdgnrs.balanceOf(alice.address)).to.equal(dgnrsAfterFirst);
    expect(await coinflip.coinflipAmount(alice.address)).to.equal(
      flipAfterFirst
    );
  });

  it("resets eligibility independently for the next level", async function () {
    const { game, coinflip, alice } = await loadFixture(deployFullProtocol);
    const gameAddress = await game.getAddress();
    const bingo = await bingoAtGame(game);
    const flipBefore = await coinflip.coinflipAmount(alice.address);

    await seedBingo(gameAddress, 20, 2, [alice.address]);
    await seedBingo(gameAddress, 21, 17, [alice.address]);
    await bingo.connect(alice).claimBingo(0, 20, 2, ZERO_SLOTS);
    await bingo.connect(alice).claimBingo(0, 21, 17, ZERO_SLOTS);

    expect(await coinflip.coinflipAmount(alice.address)).to.equal(
      flipBefore + BINGO_FLIP * 2n
    );
  });

  it("lets multiple players claim the same level and symbol with no first bonus", async function () {
    const { game, sdgnrs, coinflip, alice, bob } = await loadFixture(
      deployFullProtocol
    );
    const gameAddress = await game.getAddress();
    const bingo = await bingoAtGame(game);
    const level = 30;
    const symbol = 24;
    const holders = [alice.address, bob.address];
    await seedBingo(gameAddress, level, symbol, holders);

    const pool0 = await sdgnrs.poolBalance(REWARD_POOL);
    const aliceExpected = (pool0 * BINGO_DGNRS_BPS) / BPS_DENOMINATOR;
    await bingo
      .connect(alice)
      .claimBingo(0, level, symbol, Array(8).fill(0));

    const pool1 = await sdgnrs.poolBalance(REWARD_POOL);
    const bobExpected = (pool1 * BINGO_DGNRS_BPS) / BPS_DENOMINATOR;
    await bingo
      .connect(bob)
      .claimBingo(0, level, symbol, Array(8).fill(1));

    expect(await sdgnrs.balanceOf(alice.address)).to.equal(aliceExpected);
    expect(await sdgnrs.balanceOf(bob.address)).to.equal(bobExpected);
    expect(await coinflip.coinflipAmount(alice.address)).to.equal(BINGO_FLIP);
    expect(await coinflip.coinflipAmount(bob.address)).to.equal(BINGO_FLIP);
  });

  it("allows permissionless settlement but pays only the bingo owner", async function () {
    const { game, sdgnrs, coinflip, alice, carol } = await loadFixture(
      deployFullProtocol
    );
    const gameAddress = await game.getAddress();
    const bingo = await bingoAtGame(game);
    const level = 40;
    await seedBingo(gameAddress, level, 3, [alice.address]);

    const ownerDgnrsBefore = await sdgnrs.balanceOf(alice.address);
    const callerDgnrsBefore = await sdgnrs.balanceOf(carol.address);
    const callerFlipBefore = await coinflip.coinflipAmount(carol.address);
    await bingo
      .connect(carol)
      .claimBingo(await giveWalletId(game, alice.address), level, 3, ZERO_SLOTS);

    expect(await sdgnrs.balanceOf(alice.address)).to.be.gt(ownerDgnrsBefore);
    expect(await sdgnrs.balanceOf(carol.address)).to.equal(callerDgnrsBefore);
    expect(await coinflip.coinflipAmount(alice.address)).to.equal(BINGO_FLIP);
    expect(await coinflip.coinflipAmount(carol.address)).to.equal(
      callerFlipBefore
    );
  });

  it("treats ID 0 as the caller", async function () {
    const { game, coinflip, alice } = await loadFixture(deployFullProtocol);
    const gameAddress = await game.getAddress();
    const bingo = await bingoAtGame(game);
    const level = 41;
    await seedBingo(gameAddress, level, 4, [alice.address]);

    await bingo
      .connect(alice)
      .claimBingo(0, level, 4, ZERO_SLOTS);

    expect(await coinflip.coinflipAmount(alice.address)).to.equal(BINGO_FLIP);
  });

  it("preserves both parity claims, retires old stamps, and supports level zero", async function () {
    const { game, coinflip, alice } = await loadFixture(deployFullProtocol);
    const gameAddress = await game.getAddress();
    const bingo = await bingoAtGame(game);
    for (const level of [0, 1]) await seedBingo(gameAddress, level, 4, [alice.address]);
    for (const level of [1, 0]) {
      await bingo.connect(alice).claimBingo(0, level, 4, ZERO_SLOTS);
    }
    for (const level of [0, 1]) {
      await expect(bingo.connect(alice).claimBingo(0, level, 4, ZERO_SLOTS))
        .to.be.revertedWithCustomError(bingo, "AlreadyClaimed");
    }
    await seedBingo(gameAddress, 2, 4, [alice.address]);
    await bingo.connect(alice).claimBingo(0, 2, 4, ZERO_SLOTS);
    await expect(bingo.connect(alice).claimBingo(0, 0, 4, ZERO_SLOTS))
      .to.be.revertedWithCustomError(bingo, "BingoExpired");
    await expect(bingo.connect(alice).claimBingo(0, 1, 4, ZERO_SLOTS))
      .to.be.revertedWithCustomError(bingo, "AlreadyClaimed");
    expect(await coinflip.coinflipAmount(alice.address)).to.equal(3n * BINGO_FLIP);
  });

  it("rejects invalid symbols and ownership proofs without consuming the claim", async function () {
    const { game, coinflip, alice, bob } = await loadFixture(
      deployFullProtocol
    );
    const gameAddress = await game.getAddress();
    const bingo = await bingoAtGame(game);
    const level = 50;
    await seedBingo(gameAddress, level, 7, [alice.address]);

    await expect(
      bingo.connect(alice).claimBingo(0, level, 32, ZERO_SLOTS)
    ).to.be.revertedWithCustomError(bingo, "InvalidSymbol");
    await giveWalletId(game, bob.address);
    await expect(
      bingo
        .connect(bob)
        .claimBingo(0, level, 7, ZERO_SLOTS)
    ).to.be.revertedWithCustomError(bingo, "NotSlotOwner");
    await expect(
      bingo
        .connect(alice)
        .claimBingo(0, level, 7, [0, 0, 0, 0, 0, 0, 0, 1])
    ).to.be.revertedWithCustomError(bingo, "NotSlotOwner");

    const missingColorTrait = 7 | (7 << 3);
    await setStorage(
      gameAddress,
      traitBucketSlot(level, missingColorTrait, lvlTraitEntrySlot),
      0
    );
    await expect(
      bingo.connect(alice).claimBingo(0, level, 7, ZERO_SLOTS)
    ).to.be.revertedWithCustomError(bingo, "NotSlotOwner");
    await seedTraitBucket(gameAddress, level, missingColorTrait, [
      alice.address,
    ]);

    await bingo.connect(alice).claimBingo(0, level, 7, ZERO_SLOTS);
    expect(await coinflip.coinflipAmount(alice.address)).to.equal(BINGO_FLIP);
  });

  it("honors the game-over cutoff without consuming the claim", async function () {
    const { game, coinflip, alice } = await loadFixture(deployFullProtocol);
    const gameAddress = await game.getAddress();
    const bingo = await bingoAtGame(game);
    const level = 60;
    await seedBingo(gameAddress, level, 9, [alice.address]);

    const originalHeader = BigInt(
      await hre.ethers.provider.getStorage(gameAddress, wordHex(0n))
    );
    // Game over is only ever reached after the ending's terminal latch, which stays set.
    await setStorage(
      gameAddress,
      0n,
      originalHeader | GAME_OVER_MASK | TERMINAL_LATCH_MASK
    );

    await expect(
      bingo.connect(alice).claimBingo(0, level, 9, ZERO_SLOTS)
    ).to.be.revertedWithCustomError(bingo, "GameOver");

    await setStorage(gameAddress, 0n, originalHeader);
    await bingo.connect(alice).claimBingo(0, level, 9, ZERO_SLOTS);
    expect(await coinflip.coinflipAmount(alice.address)).to.equal(BINGO_FLIP);
  });

  it("closes when the ending starts, before game over, without consuming the claim", async function () {
    const { game, coinflip, alice } = await loadFixture(deployFullProtocol);
    const gameAddress = await game.getAddress();
    const bingo = await bingoAtGame(game);
    const level = 60;
    await seedBingo(gameAddress, level, 9, [alice.address]);

    const originalHeader = BigInt(
      await hre.ethers.provider.getStorage(gameAddress, wordHex(0n))
    );
    await setStorage(gameAddress, 0n, originalHeader | TERMINAL_LATCH_MASK);
    expect(await game.gameOver()).to.equal(false);

    await expect(
      bingo.connect(alice).claimBingo(0, level, 9, ZERO_SLOTS)
    ).to.be.revertedWithCustomError(bingo, "GameOver");
    expect(await coinflip.coinflipAmount(alice.address)).to.equal(0n);

    await setStorage(gameAddress, 0n, originalHeader);
    await bingo.connect(alice).claimBingo(0, level, 9, ZERO_SLOTS);
    expect(await coinflip.coinflipAmount(alice.address)).to.equal(BINGO_FLIP);
  });

  it("stays open in normal play: no terminal latch, no game over", async function () {
    const { game, coinflip, alice } = await loadFixture(deployFullProtocol);
    const gameAddress = await game.getAddress();
    const bingo = await bingoAtGame(game);
    const level = 60;
    await seedBingo(gameAddress, level, 9, [alice.address]);

    const header = BigInt(
      await hre.ethers.provider.getStorage(gameAddress, wordHex(0n))
    );
    expect(header & TERMINAL_LATCH_MASK).to.equal(0n);
    expect(await game.gameOver()).to.equal(false);

    await bingo.connect(alice).claimBingo(0, level, 9, ZERO_SLOTS);
    expect(await coinflip.coinflipAmount(alice.address)).to.equal(BINGO_FLIP);
  });

  it("still credits FLIP and consumes the claim when Pool.Reward is empty", async function () {
    const { game, sdgnrs, coinflip, deployer, alice } = await loadFixture(
      deployFullProtocol
    );
    const gameAddress = await game.getAddress();
    const bingo = await bingoAtGame(game);
    const level = 70;
    const symbol = 31;
    await seedBingo(gameAddress, level, symbol, [alice.address]);

    await hre.network.provider.send("hardhat_impersonateAccount", [gameAddress]);
    await hre.network.provider.send("hardhat_setBalance", [
      gameAddress,
      wordHex(hre.ethers.parseEther("1")),
    ]);
    const gameSigner = await hre.ethers.getSigner(gameAddress);
    const poolBalance = await sdgnrs.poolBalance(REWARD_POOL);
    await sdgnrs
      .connect(gameSigner)
      .transferFromPool_g106128(REWARD_POOL, deployer.address, poolBalance);
    await hre.network.provider.send("hardhat_stopImpersonatingAccount", [
      gameAddress,
    ]);

    const receipt = await (
      await bingo
        .connect(alice)
        .claimBingo(0, level, symbol, ZERO_SLOTS)
    ).wait();

    expect(await sdgnrs.balanceOf(alice.address)).to.equal(0n);
    expect(await coinflip.coinflipAmount(alice.address)).to.equal(BINGO_FLIP);
    const [event] = bingoEvents(receipt, bingo);
    expect(event.dgnrsPaid).to.equal(0n);

    await expect(
      bingo
        .connect(alice)
        .claimBingo(0, level, symbol, ZERO_SLOTS)
    ).to.be.revertedWithCustomError(bingo, "AlreadyClaimed");
  });

  it("claims successfully while the game is still on the claimed level", async function () {
    const { game, coinflip, alice } = await loadFixture(deployFullProtocol);
    const gameAddress = await game.getAddress();
    const bingo = await bingoAtGame(game);
    const level = 80;
    const symbol = 6;
    await seedBingo(gameAddress, level, symbol, [alice.address]);
    await setLevel(gameAddress, level);

    await bingo
      .connect(alice)
      .claimBingo(0, level, symbol, ZERO_SLOTS);

    expect(await coinflip.coinflipAmount(alice.address)).to.equal(BINGO_FLIP);
  });

  it("retains a completed level's bingo until its buffer is actually reassigned", async function () {
    const { game, coinflip, alice } = await loadFixture(deployFullProtocol);
    const gameAddress = await game.getAddress();
    const bingo = await bingoAtGame(game);
    await seedBingo(gameAddress, 90, 10, [alice.address]);
    await setLevel(gameAddress, 91);
    await bingo.connect(alice).claimBingo(0, 90, 10, ZERO_SLOTS);
    expect(await coinflip.coinflipAmount(alice.address)).to.equal(BINGO_FLIP);
  });

  it("expires an unclaimed bingo only after its buffer is reassigned, while the other parity still claims", async function () {
    const { game, coinflip, alice } = await loadFixture(deployFullProtocol);
    const gameAddress = await game.getAddress();
    const bingo = await bingoAtGame(game);
    const expiredLevel = 90;
    const currentLevel = 91;
    const symbol = 10;
    await seedBingo(gameAddress, expiredLevel, symbol, [alice.address]);
    await seedBingo(gameAddress, currentLevel, symbol, [alice.address]);
    await setLevel(gameAddress, currentLevel);
    await seedBingo(gameAddress, expiredLevel + 2, symbol, []);

    await expect(
      bingo
        .connect(alice)
        .claimBingo(0, expiredLevel, symbol, ZERO_SLOTS)
    ).to.be.revertedWithCustomError(bingo, "BingoExpired");
    expect(
      BigInt(
        await hre.ethers.provider.getStorage(
          gameAddress,
          wordHex(bingoClaimLeaf(expiredLevel, await game.walletIdOf_g3120(alice.address)))
        )
      )
    ).to.equal(0n);
    expect(await coinflip.coinflipAmount(alice.address)).to.equal(0n);

    await bingo
      .connect(alice)
      .claimBingo(0, currentLevel, symbol, ZERO_SLOTS);
    expect(await coinflip.coinflipAmount(alice.address)).to.equal(BINGO_FLIP);
  });
});
