import { setPackedField } from "../helpers/logicalDayFixture.js";
import { compiledStorageLayout } from "../helpers/storageLayout.js";
import { expect } from "chai";
import hre from "hardhat";
import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import {
  deployFullProtocol,
  restoreAddresses,
  giveWalletId,
} from "../helpers/deployFixture.js";
import {
  eth,
  flip,
  getEvents,
  getEvent,
} from "../helpers/testUtils.js";
import { impersonate, stopImpersonating } from "../helpers/charityFixture.js";

// ---------------------------------------------------------------------------
// Constants
// ---------------------------------------------------------------------------
const QUEST_TYPE_MINT_ETH = 1;
const QUEST_TYPE_MINT_FLIP = 9;
const QUEST_TYPE_FLIP = 2;
const QUEST_TYPE_AFFILIATE = 3;
const QUEST_SLOT0_REWARD = flip(100);
const QUEST_RANDOM_REWARD = flip(100);
const QUEST_FLIP_TARGET = flip(2000); // 2 * 1000 FLIP
const MINT_PRICE = eth("0.01");

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/**
 * Impersonate the game contract and call rollDailyQuest.
 * (rollDailyQuest is restricted to onlyGame)
 */
async function rollQuestAsGame(game, quests, day, entropy, forceMintFlip = false) {
  const gameAddr = await game.getAddress();
  const gameSigner = await impersonate(gameAddr);
  await setPackedField(game, "dailyIdx", day);
  await setPackedField(questCoinflip, "requestedDailyIdx", day, "Coinflip");
  const tx = await quests.connect(gameSigner).rollDailyQuest(day, entropy, forceMintFlip, false, false);
  await stopImpersonating(gameAddr);
  return { tx };
}

/**
 * Impersonate coin and call a handler function.
 * Returns { tx, result } where result is the staticCall return.
 */
// Handlers whose trusted caller supplies the Game day, keyed by their argument count without it.
// The purchase handler takes the day first; the others take it last.
const DAY_ARG = { handlePurchase_g23478: 6, handleFlip_g217: 2, handleDegenerette_g3: 4, handleAffiliate_g2566281: 2 };

async function callHandlerAsCoin(coin, quests, fnName, args) {
  if (DAY_ARG[fnName] === args.length) {
    const day = await questGame.currentDayView_g542950();
    args = fnName === "handlePurchase_g23478" ? [day, ...args] : [...args, day];
  }
  const coinAddr = await coin.getAddress();
  const coinSigner = await impersonate(coinAddr);
  const result = await quests.connect(coinSigner)[fnName].staticCall(...args);
  const tx = await quests.connect(coinSigner)[fnName](...args);
  await stopImpersonating(coinAddr);
  return { tx, result };
}

/**
 * Impersonate game and call a function.
 */
async function callAsGame(game, quests, fnName, args) {
  const gameAddr = await game.getAddress();
  const gameSigner = await impersonate(gameAddr);
  const tx = await quests.connect(gameSigner)[fnName](...args);
  await stopImpersonating(gameAddr);
  return tx;
}

/**
 * Roll a quest and set up a specific bonus quest type via entropy manipulation.
 * Slot 0 is always MINT_ETH. Slot 1 depends on entropy.
 * We brute-force an entropy that gives us a desired slot 1 type.
 *
 * Each rejected candidate is reverted so the write-once day guard cannot hide it.
 */
async function rollQuestWithBonusType(hreEthers, game, quests, day, targetBonusType) {
  const gameAddr = await game.getAddress();
  const gameSigner = await impersonate(gameAddr);
  try {
    for (let entropy = 0n; entropy < 256n; entropy++) {
      const snapshot = await hreEthers.provider.send("evm_snapshot", []);
      await setPackedField(game, "dailyIdx", day);
      await setPackedField(questCoinflip, "requestedDailyIdx", day, "Coinflip");
      await quests.connect(gameSigner).rollDailyQuest(day, entropy, false, false, false);
      const active = await quests.getActiveQuests();
      if (Number(active[1].questType) === targetBonusType) return;
      await hreEthers.provider.send("evm_revert", [snapshot]);
    }
    throw new Error(`No quest type ${targetBonusType} reached for day ${day}`);
  } finally {
    await stopImpersonating(gameAddr);
  }
}

/**
 * Advance the day until the rolled slot-1 type satisfies `wanted`, returning that day (0n if none).
 * rollDailyQuest returns nothing and early-returns once a day is stamped, so one day cannot be
 * re-rolled under different entropy.
 */
async function rollDailyUntil(game, quests, wanted) {
  const gameAddr = await game.getAddress();
  const gameSigner = await impersonate(gameAddr);
  let chosenDay = 0n;
  for (let d = 1n; d <= 300n; d++) {
    await setPackedField(game, "dailyIdx", d);
    await setPackedField(questCoinflip, "requestedDailyIdx", d, "Coinflip");
    await quests.connect(gameSigner).rollDailyQuest(d, d * 7919n, false, false, false);
    const active = await quests.getActiveQuests();
    if (wanted(Number(active[1].questType))) {
      chosenDay = d;
      break;
    }
  }
  await stopImpersonating(gameAddr);
  return chosenDay;
}

// ---------------------------------------------------------------------------
// Test Suite
// ---------------------------------------------------------------------------

// Wallet IDs of the two test players; the fixture registers both, and the snapshot keeps them.
let ALICE;
let BOB;
let questCoinflip;
let questGame;
async function questFixture() {
  const f = await deployFullProtocol();
  questCoinflip = f.coinflip;
  questGame = f.game;
  ALICE = await giveWalletId(f.game, f.alice.address);
  BOB = await giveWalletId(f.game, f.bob.address);
  return f;
}

describe("DegenerusQuests", function () {
  after(() => restoreAddresses());

  // =========================================================================
  // 2. rollDailyQuest - Happy Path
  // =========================================================================
  describe("rollDailyQuest - happy path", function () {
    it("slot 0 is always QUEST_TYPE_MINT_ETH (1)", async function () {
      const { quests, game } = await loadFixture(questFixture);
      // Try multiple entropy values; slot 0 should always be MINT_ETH
      for (const entropy of [0n, 1n, 99n, 12345n, 999999n]) {
        await rollQuestAsGame(game, quests, entropy + 1n, entropy);
        const active = await quests.getActiveQuests();
        expect(Number(active[0].questType)).to.equal(QUEST_TYPE_MINT_ETH);
      }
    });

    it("emits QuestSlotRolled for slot 0 and slot 1", async function () {
      const { quests, game } = await loadFixture(questFixture);
      // Day 2: the deploy day itself is pre-stamped by the constructor seed, so a
      // same-day roll is an idempotent no-op and emits nothing.
      const { tx } = await rollQuestAsGame(game, quests, 2n, 99n);
      const evs = await getEvents(tx, quests, "QuestSlotRolled");
      expect(evs.length).to.equal(2);
      expect(evs[0].args.slot).to.equal(0);
      expect(evs[1].args.slot).to.equal(1);
    });

    it("QuestSlotRolled day matches the rolled day", async function () {
      const { quests, game } = await loadFixture(questFixture);
      const { tx } = await rollQuestAsGame(game, quests, 42n, 99n);
      const evs = await getEvents(tx, quests, "QuestSlotRolled");
      expect(evs[0].args.day).to.equal(42n);
      expect(evs[1].args.day).to.equal(42n);
    });

    it("slot 0 questType in QuestSlotRolled is MINT_ETH", async function () {
      const { quests, game } = await loadFixture(questFixture);
      const { tx } = await rollQuestAsGame(game, quests, 5n, 77n);
      const evs = await getEvents(tx, quests, "QuestSlotRolled");
      expect(evs[0].args.questType).to.equal(QUEST_TYPE_MINT_ETH);
    });

    it("slot 1 is never MINT_ETH, and is MINT_FLIP only when forced", async function () {
      const { quests, game } = await loadFixture(questFixture);
      // forceMintFlip = true: slot 1 is MINT_FLIP (the lastPurchaseDay auto-quest).
      await rollQuestAsGame(game, quests, 200n, 12345n, true);
      let active = await quests.getActiveQuests();
      expect(Number(active[1].questType)).to.equal(QUEST_TYPE_MINT_FLIP);
      // forceMintFlip = false: the random pool excludes MINT_FLIP and the slot-0 type.
      for (let i = 1n; i <= 64n; i++) {
        await rollQuestAsGame(game, quests, 200n + i, i * 7919n, false);
        active = await quests.getActiveQuests();
        expect(Number(active[1].questType)).to.not.equal(QUEST_TYPE_MINT_FLIP);
        expect(Number(active[1].questType)).to.not.equal(QUEST_TYPE_MINT_ETH);
      }
    });
  });

  // =========================================================================
  // 4. awardQuestStreakBonus
  // =========================================================================
  describe("awardQuestStreakBonus", function () {
    it("adds streak bonus and emits QuestStreakBonusAwarded", async function () {
      const { quests, game, alice } = await loadFixture(questFixture);
      const tx = await callAsGame(
        game,
        quests,
        "awardQuestStreakBonus",
        [ALICE, 5, 1n]
      );
      const ev = await getEvent(tx, quests, "QuestStreakBonusAwarded");
      expect(ev.args.playerId).to.equal(ALICE);
      expect(ev.args.amount).to.equal(5);
      expect(ev.args.newStreak).to.equal(5);
    });

    it("silently returns for zero amount", async function () {
      const { quests, game } = await loadFixture(questFixture);
      const tx = await callAsGame(game, quests, "awardQuestStreakBonus", [ALICE, 0, 1n]);
      expect(await getEvents(tx, quests, "QuestStreakBonusAwarded")).to.have.length(0);
      const [streak] = await quests.playerQuestStates(ALICE);
      expect(streak).to.equal(0n);
    });

    it("silently returns for currentDay = 0", async function () {
      const { quests, game } = await loadFixture(questFixture);
      const tx = await callAsGame(game, quests, "awardQuestStreakBonus", [ALICE, 5, 0n]);
      expect(await getEvents(tx, quests, "QuestStreakBonusAwarded")).to.have.length(0);
      const [streak] = await quests.playerQuestStates(ALICE);
      expect(streak).to.equal(0n);
    });

    it("streak accumulates across multiple awardQuestStreakBonus calls", async function () {
      const { quests, game, alice } = await loadFixture(questFixture);
      // Award streak in 3 separate calls, each on a consecutive day
      await callAsGame(game, quests, "awardQuestStreakBonus", [
        ALICE,
        10,
        1n,
      ]);
      await callAsGame(game, quests, "awardQuestStreakBonus", [
        ALICE,
        20,
        2n,
      ]);
      await callAsGame(game, quests, "awardQuestStreakBonus", [
        ALICE,
        30,
        3n,
      ]);

      const [streak] = await quests.playerQuestStates(ALICE);
      // Total should be 10 + 20 + 30 = 60
      expect(streak).to.equal(60n);
    });
  });

  // =========================================================================
  // 6. handlePurchase_g23478 - Progress and Completion
  // =========================================================================
  describe("handlePurchase_g23478 - progress and completion", function () {
    it("returns (0, type, 0, false) when no active quest for player/type", async function () {
      const { quests, coin, game, alice } = await loadFixture(questFixture);
      // The constructor seeds MINT_ETH + FOIL for the deploy day, so a
      // FLIP-type action has no matching active quest and takes the early return.
      const { result } = await callHandlerAsCoin(
        coin,
        quests,
        "handleFlip_g217", [ALICE, flip(1000)]
      );
      const [reward, , , completed] = result;
      expect(completed).to.equal(false);
      expect(reward).to.equal(0n);
    });

    it("emits QuestProgressUpdated after a purchase on active quest", async function () {
      const { quests, coin, game, alice } = await loadFixture(questFixture);
      await rollQuestAsGame(game, quests, 1n, 99n);
      const { tx } = await callHandlerAsCoin(
        coin,
        quests,
        "handlePurchase_g23478", [ALICE, MINT_PRICE / 2n, 0, 0, MINT_PRICE, MINT_PRICE]
      );
      const evs = await getEvents(tx, quests, "QuestProgressUpdated");
      expect(evs.length).to.be.gte(1);
    });

    it("completing slot 0 sets streak to 1 and returns QUEST_SLOT0_REWARD", async function () {
      const { quests, coin, game, alice } = await loadFixture(questFixture);
      await rollQuestAsGame(game, quests, 1n, 99n);
      const { result } = await callHandlerAsCoin(
        coin,
        quests,
        "handlePurchase_g23478", [ALICE, MINT_PRICE, 0, 0, MINT_PRICE, MINT_PRICE]
      );
      const [reward, , streak, completed] = result;
      expect(completed, "slot 0 must complete").to.be.true;
      expect(reward).to.be.gte(QUEST_SLOT0_REWARD);
      expect(streak).to.equal(1n);
    });

    it("slot 0 stays open below the mint price and completes on reaching it", async function () {
      const { quests, coin, game } = await loadFixture(questFixture);
      await rollQuestAsGame(game, quests, 1n, 99n);
      const step = eth("0.001"); // one stored progress unit
      const short = await callHandlerAsCoin(coin, quests, "handlePurchase_g23478", [
        ALICE, MINT_PRICE - step, 0, 0, MINT_PRICE, MINT_PRICE,
      ]);
      expect(short.result[3]).to.equal(false);
      let [, , , completed] = await quests.playerQuestStates(ALICE);
      expect(completed[0]).to.equal(false);

      const rest = await callHandlerAsCoin(coin, quests, "handlePurchase_g23478", [
        ALICE, step, 0, 0, MINT_PRICE, MINT_PRICE,
      ]);
      expect(rest.result[3]).to.equal(true);
      [, , , completed] = await quests.playerQuestStates(ALICE);
      expect(completed[0]).to.equal(true);
    });

    it("handles zero quantity without revert", async function () {
      const { quests, coin, game, alice } = await loadFixture(questFixture);
      await rollQuestAsGame(game, quests, 1n, 99n);
      const { result } = await callHandlerAsCoin(
        coin,
        quests,
        "handlePurchase_g23478", [ALICE, 0, 0, 0, MINT_PRICE, MINT_PRICE]
      );
      const [, , , completed] = result;
      expect(completed).to.equal(false);
    });

    it("handles zero address player without revert", async function () {
      const { quests, coin, game } = await loadFixture(questFixture);
      await rollQuestAsGame(game, quests, 1n, 99n);
      await expect(
        callHandlerAsCoin(coin, quests, "handlePurchase_g23478", [0, MINT_PRICE, 0, 0, MINT_PRICE, MINT_PRICE])
      ).to.not.be.reverted;
    });

    it("playerQuestStates reflects completion after a successful purchase", async function () {
      const { quests, coin, game, alice } = await loadFixture(questFixture);
      await rollQuestAsGame(game, quests, 1n, 99n);
      await callHandlerAsCoin(coin, quests, "handlePurchase_g23478", [ALICE, MINT_PRICE, 0, 0, MINT_PRICE, MINT_PRICE]);
      const [, , , completed] = await quests.playerQuestStates(ALICE);
      // At least slot 0 should be completed
      expect(completed[0]).to.equal(true);
    });
  });

  // =========================================================================
  // 7. handleFlip_g217 - Progress
  // =========================================================================
  describe("handleFlip_g217 - progress", function () {
    it("returns false completed when no FLIP quest active", async function () {
      const { quests, coin, game, alice } = await loadFixture(questFixture);
      // Force MINT_FLIP in slot 1, so neither daily slot is a FLIP quest.
      await rollQuestAsGame(game, quests, 2n, 0n, true);
      const active = await quests.getActiveQuests();
      expect(Number(active[1].questType)).to.equal(QUEST_TYPE_MINT_FLIP);
      // We call handleFlip_g217; if FLIP is not in any slot, returns false
      const { result } = await callHandlerAsCoin(
        coin,
        quests,
        "handleFlip_g217",
        [ALICE, flip(1000)]
      );
      const [, , , completed] = result;
      expect(completed).to.be.false;
    });

    it("accumulates flip progress and emits QuestProgressUpdated", async function () {
      const { quests, coin, game, alice } = await loadFixture(questFixture);
      // Find entropy that gives FLIP as slot 1
      await rollQuestWithBonusType(
        hre.ethers,
        game,
        quests,
        5n,
        QUEST_TYPE_FLIP
      );

      const { tx } = await callHandlerAsCoin(
        coin,
        quests,
        "handleFlip_g217",
        [ALICE, flip(500)]
      );
      const evs = await getEvents(tx, quests, "QuestProgressUpdated");
      expect(evs.length).to.be.gte(1);
      expect(evs[0].args.questType).to.equal(QUEST_TYPE_FLIP);
    });

    it("completing FLIP quest after MINT_ETH earns QUEST_RANDOM_REWARD", async function () {
      const { quests, coin, game, alice } = await loadFixture(questFixture);
      await rollQuestWithBonusType(
        hre.ethers,
        game,
        quests,
        6n,
        QUEST_TYPE_FLIP
      );

      // First complete slot 0 (MINT_ETH)
      await callHandlerAsCoin(coin, quests, "handlePurchase_g23478", [ALICE, MINT_PRICE, 0, 0, MINT_PRICE, MINT_PRICE]);

      // Now complete slot 1 (FLIP) with enough volume
      const { result } = await callHandlerAsCoin(
        coin,
        quests,
        "handleFlip_g217",
        [ALICE, QUEST_FLIP_TARGET]
      );
      const [reward, , , completed] = result;
      expect(completed, "slot 1 must complete").to.be.true;
      expect(reward).to.equal(QUEST_RANDOM_REWARD);
    });

    it("slot 1 FLIP cannot complete before slot 0", async function () {
      const { quests, coin, game, alice } = await loadFixture(questFixture);
      await rollQuestWithBonusType(
        hre.ethers,
        game,
        quests,
        7n,
        QUEST_TYPE_FLIP
      );

      // Try to complete slot 1 without completing slot 0
      const { result } = await callHandlerAsCoin(
        coin,
        quests,
        "handleFlip_g217",
        [ALICE, QUEST_FLIP_TARGET]
      );
      const [, , , completed] = result;
      // Should NOT complete because slot 0 is not done
      expect(completed).to.equal(false);
    });
  });

  // =========================================================================
  // 8. handleDecimator
  // =========================================================================
  describe("handleDecimator", function () {
    it("returns false when no DECIMATOR quest active", async function () {
      const { quests, coin, game, alice } = await loadFixture(questFixture);
      await rollQuestAsGame(game, quests, 9n, 99n);
      const { result } = await callHandlerAsCoin(
        coin,
        quests,
        "handleDecimator",
        [ALICE, flip(2000)]
      );
      const [, , , completed] = result;
      expect(completed).to.equal(false);
    });
  });

  // =========================================================================
  // 9. handleAffiliate_g2566281
  // =========================================================================
  describe("handleAffiliate_g2566281", function () {
    it("coin can call handleAffiliate_g2566281 without revert", async function () {
      const { quests, coin, game, alice } = await loadFixture(questFixture);
      await rollQuestAsGame(game, quests, 10n, 99n);
      await expect(
        callHandlerAsCoin(coin, quests, "handleAffiliate_g2566281", [
          ALICE,
          flip(2000),
        ])
      ).to.not.be.reverted;
    });
  });

  // =========================================================================
  // 10. handleDegenerette_g3
  // =========================================================================
  describe("handleDegenerette_g3", function () {
    it("coin can call handleDegenerette_g3 (ETH) without revert", async function () {
      const { quests, coin, game, alice } = await loadFixture(questFixture);
      await rollQuestAsGame(game, quests, 12n, 99n);
      await expect(
        callHandlerAsCoin(coin, quests, "handleDegenerette_g3", [
          ALICE,
          eth("0.02"),
          true,
          0,
        ])
      ).to.not.be.reverted;
    });

    it("coin can call handleDegenerette_g3 (FLIP) without revert", async function () {
      const { quests, coin, game, alice } = await loadFixture(questFixture);
      await rollQuestAsGame(game, quests, 13n, 99n);
      await expect(
        callHandlerAsCoin(coin, quests, "handleDegenerette_g3", [
          ALICE,
          eth(2000),
          false,
          0,
        ])
      ).to.not.be.reverted;
    });
  });

  // =========================================================================
  // 12. Streak Mechanics
  // =========================================================================
  describe("Streak mechanics", function () {
    it("streak starts at 0 for new player", async function () {
      const { quests, alice } = await loadFixture(questFixture);
      const [streak] = await quests.playerQuestStates(ALICE);
      expect(streak).to.equal(0n);
    });

    it("streak does not increment twice for same day (STREAK_CREDITED)", async function () {
      const { quests, coin, game, alice } = await loadFixture(questFixture);
      await rollQuestAsGame(game, quests, 1n, 99n);
      // Complete slot 0 twice (second should be no-op for streak)
      await callHandlerAsCoin(coin, quests, "handlePurchase_g23478", [ALICE, MINT_PRICE, 0, 0, MINT_PRICE, MINT_PRICE]);
      await callHandlerAsCoin(coin, quests, "handlePurchase_g23478", [ALICE, MINT_PRICE, 0, 0, MINT_PRICE, MINT_PRICE]);
      const [streak] = await quests.playerQuestStates(ALICE);
      expect(streak).to.equal(1n);
    });

    it("QuestStreakReset emitted when day is missed", async function () {
      const { quests, coin, alice, game } = await loadFixture(questFixture);

      // Day 1: complete quest (streak = 1)
      await rollQuestAsGame(game, quests, 1n, 99n);
      await callHandlerAsCoin(coin, quests, "handlePurchase_g23478", [ALICE, MINT_PRICE, 0, 0, MINT_PRICE, MINT_PRICE]);

      // Day 2 rolls a quest alice never completes (a real rolled miss — an
      // unrolled day would be stall-forgiven instead), then day 3 rolls.
      await rollQuestAsGame(game, quests, 2n, 555n);
      await rollQuestAsGame(game, quests, 3n, 999n);

      // Trigger sync on day 3 with an action
      const { tx } = await callHandlerAsCoin(
        coin,
        quests,
        "handlePurchase_g23478", [ALICE, MINT_PRICE, 0, 0, MINT_PRICE, MINT_PRICE]
      );
      const evs = await getEvents(tx, quests, "QuestStreakReset");
      expect(evs.length).to.be.gte(1);
    });

    it("QuestStreakReset event is emitted with previousStreak after missed days", async function () {
      const { quests, coin, game, alice } = await loadFixture(questFixture);

      // Day 1: complete slot 0 (MINT_ETH, target = 1 ticket at current mintPrice)
      await rollQuestAsGame(game, quests, 1n, 99n);
      await callHandlerAsCoin(coin, quests, "handlePurchase_g23478", [ALICE, MINT_PRICE, 0, 0, MINT_PRICE, MINT_PRICE]);

      // Verify streak is 1 after completion
      let [streak] = await quests.playerQuestStates(ALICE);
      expect(streak).to.equal(1n);

      // Days 2-4 each roll a quest alice never completes (real rolled misses — unrolled
      // days would be stall-forgiven instead), then day 5 rolls.
      // QuestStreakReset fires during the next sync action (handlePurchase_g23478 triggers syncState).
      await rollQuestAsGame(game, quests, 2n, 22n);
      await rollQuestAsGame(game, quests, 3n, 33n);
      await rollQuestAsGame(game, quests, 4n, 44n);
      await rollQuestAsGame(game, quests, 5n, 88n);
      // Call handlePurchase_g23478 on day 5 - this triggers _questSyncState which fires QuestStreakReset
      // Note: slot 0 target is 1 * mintPrice, so 1 ticket completes it, resetting then re-incrementing streak
      const { tx } = await callHandlerAsCoin(coin, quests, "handlePurchase_g23478", [ALICE, MINT_PRICE, 0, 0, MINT_PRICE, MINT_PRICE]);

      // QuestStreakReset event confirms the reset happened with previousStreak = 1
      const evs = await getEvents(tx, quests, "QuestStreakReset");
      expect(evs.length).to.be.gte(1);
      expect(evs[0].args.playerId).to.equal(ALICE);
      expect(evs[0].args.previousStreak).to.equal(1n);

      // After reset + new day 5 completion: streak = 0 (reset) + 1 (new completion) = 1
      [streak] = await quests.playerQuestStates(ALICE);
      expect(streak).to.equal(1n);
    });
  });

  // =========================================================================
  // 13. Progress Versioning
  // =========================================================================
  describe("Progress versioning", function () {
    it("progress resets when quest is re-rolled (new version)", async function () {
      const { quests, coin, game, alice } = await loadFixture(questFixture);

      // Roll day 1
      await rollQuestAsGame(game, quests, 1n, 99n);
      // Partial progress on day 1
      const half = [ALICE, MINT_PRICE / 2n, 0, 0, MINT_PRICE, MINT_PRICE];
      await callHandlerAsCoin(coin, quests, "handlePurchase_g23478", half);
      let [, , progress] = await quests.playerQuestStates(ALICE);
      expect(progress[0]).to.equal(MINT_PRICE / 2n);

      // Re-roll day 2 (new day, new version)
      await rollQuestAsGame(game, quests, 2n, 88n);

      // Day 1's progress does not show on the new quest
      [, , progress] = await quests.playerQuestStates(ALICE);
      expect(progress[0]).to.equal(0n);

      // Nor does it add to the new day's spend
      const { result } = await callHandlerAsCoin(coin, quests, "handlePurchase_g23478", half);
      expect(result[3]).to.equal(false);
      [, , progress] = await quests.playerQuestStates(ALICE);
      expect(progress[0]).to.equal(MINT_PRICE / 2n);
    });
  });

  // =========================================================================
  // 14. View Functions
  // =========================================================================
  describe("View functions", function () {
    it("getActiveQuests returns both slots after rollDailyQuest", async function () {
      const { quests, game } = await loadFixture(questFixture);
      await rollQuestAsGame(game, quests, 20n, 12345n);
      const active = await quests.getActiveQuests();
      expect(active.length).to.equal(2);
      expect(active[0].day).to.equal(20n);
      expect(active[1].day).to.equal(20n);
    });

    it("getPlayerQuestView returns effectiveStreak=0 for player with no activity", async function () {
      const { quests, game, alice } = await loadFixture(questFixture);
      await rollQuestAsGame(game, quests, 1n, 99n);

      const view = await quests.getPlayerQuestView(ALICE);
      expect(view.baseStreak).to.equal(0n);
    });

    it("getPlayerQuestView reflects completed slots", async function () {
      const { quests, coin, game, alice } = await loadFixture(questFixture);
      await rollQuestAsGame(game, quests, 1n, 99n);
      await callHandlerAsCoin(coin, quests, "handlePurchase_g23478", [ALICE, MINT_PRICE, 0, 0, MINT_PRICE, MINT_PRICE]);

      const view = await quests.getPlayerQuestView(ALICE);
      // Slot 0 should be completed
      expect(view.completed[0]).to.equal(true);
    });

    it("playerQuestStates streak matches completed count", async function () {
      const { quests, coin, game, alice } = await loadFixture(questFixture);
      await rollQuestAsGame(game, quests, 1n, 99n);
      await callHandlerAsCoin(coin, quests, "handlePurchase_g23478", [ALICE, MINT_PRICE, 0, 0, MINT_PRICE, MINT_PRICE]);

      const [streak, lastCompletedDay] = await quests.playerQuestStates(
        ALICE
      );
      expect(streak).to.equal(1n);
      expect(lastCompletedDay).to.equal(1n);
    });

    it("playerQuestStates progress[0] is 0 before any purchase", async function () {
      const { quests, coin, game, alice } = await loadFixture(questFixture);
      await rollQuestAsGame(game, quests, 1n, 99n);
      const [, , progress] = await quests.playerQuestStates(ALICE);
      expect(progress[0]).to.equal(0n);
    });

    it("QuestCompleted event includes correct streak and reward", async function () {
      const { quests, coin, game, alice } = await loadFixture(questFixture);
      await rollQuestAsGame(game, quests, 1n, 99n);
      const { tx } = await callHandlerAsCoin(
        coin,
        quests,
        "handlePurchase_g23478", [ALICE, MINT_PRICE, 0, 0, MINT_PRICE, MINT_PRICE]
      );
      const evs = await getEvents(tx, quests, "QuestCompleted");
      expect(evs.length).to.be.gte(1);
      const slot0Ev = evs.find((e) => Number(e.args.slot) === 0);
      expect(slot0Ev, "slot 0 completion event must exist").to.not.be.undefined;
      expect(slot0Ev.args.playerId).to.equal(ALICE);
      expect(slot0Ev.args.streak).to.equal(1n);
      expect(slot0Ev.args.reward).to.equal(QUEST_SLOT0_REWARD);
    });
  });

  // =========================================================================
  // 15. Edge Cases
  // =========================================================================
  describe("Edge cases", function () {
    it("multiple players maintain independent quest state", async function () {
      const { quests, coin, game, alice, bob } = await loadFixture(questFixture);
      await rollQuestAsGame(game, quests, 1n, 99n);

      // Alice completes slot 0
      await callHandlerAsCoin(coin, quests, "handlePurchase_g23478", [ALICE, MINT_PRICE, 0, 0, MINT_PRICE, MINT_PRICE]);

      // Bob has no progress
      const [aliceStreak] = await quests.playerQuestStates(ALICE);
      const [bobStreak] = await quests.playerQuestStates(BOB);
      expect(aliceStreak).to.equal(1n);
      expect(bobStreak).to.equal(0n);
    });

    it("a second roll on the same day leaves both slots unchanged", async function () {
      const { quests, game } = await loadFixture(questFixture);
      await rollQuestAsGame(game, quests, 1n, 99n);
      const first = await quests.getActiveQuests();

      // A forced MINT_FLIP cannot come out of the random pool, so an overwrite would show in slot 1.
      expect(Number(first[1].questType)).to.not.equal(QUEST_TYPE_MINT_FLIP);
      const { tx } = await rollQuestAsGame(game, quests, 1n, 55555n, true);
      const second = await quests.getActiveQuests();

      expect(second[0].questType).to.equal(first[0].questType);
      expect(second[1].questType).to.equal(first[1].questType);
      expect(await getEvents(tx, quests, "QuestSlotRolled")).to.have.length(0);
    });

    it("all handlers return (0, type, 0, false) when no quest is current for the Game day", async function () {
      const { quests, coin, game, alice } = await loadFixture(questFixture);
      // Move the Game day past the stamped quest pair, so no quest is current.
      const day = (await game.currentDayView_g542950()) + 1n;
      await setPackedField(game, "dailyIdx", day);
      await setPackedField(questCoinflip, "requestedDailyIdx", day, "Coinflip");
      const handlers = [
        ["handleFlip_g217", [ALICE, flip(1000)]],
        ["handleDecimator", [ALICE, flip(1000)]],
        ["handleAffiliate_g2566281", [ALICE, flip(1000)]],
        ["handleDegenerette_g3", [ALICE, eth("0.01"), true, 0]],
      ];

      for (const [fn, args] of handlers) {
        const { result } = await callHandlerAsCoin(
          coin,
          quests,
          fn,
          args
        );
        expect(result[0], `${fn} reward`).to.equal(0n);
        // The early return reports slot 0's type, not the handler's own.
        expect(result[1], `${fn} quest type`).to.equal(QUEST_TYPE_MINT_ETH);
        expect(result[2], `${fn} streak`).to.equal(0n);
        expect(result[3], `${fn} completed`).to.equal(false);
      }
    });
  });

  // =========================================================================
  // 14. Level quest streak bonus — completing a per-level quest advances the
  //     quest streak by LEVEL_QUEST_STREAK_BONUS (5), not the daily +1.
  // =========================================================================
  describe("Level quest streak bonus (+5 on completion)", function () {
    // _isLevelQuestEligible reads these mintPacked_ fields:
    //   unitsLvl  = packed >> 96 (LEVEL_UNITS_LEVEL_SHIFT)  must == level + 1   (4+ units this level)
    //   units     = packed >> 208 (LEVEL_UNITS_SHIFT, 16 bits) must >= 4
    //   streak    = (packed >> 48) >= 5 (LEVEL_STREAK_SHIFT), live: (packed >> 148) + 1 >= level
    //   (an active pass alone also qualifies)
    // Poke exactly those bits so the player is eligible without a real mint.
    async function makeLevelQuestEligible(hreEthers, game, player) {
      const layout = await compiledStorageLayout();
      const mintRoot = BigInt(layout.storage.find((entry) => entry.label === "mintPacked_").slot);
      const lvl = await game.currentLvl();
      const packed =
        (5n << 48n) | ((BigInt(lvl) + 1n) << 96n) | ((BigInt(lvl) + 1n) << 148n) | (400n << 208n);
      const slot = hreEthers.keccak256(
        hreEthers.AbiCoder.defaultAbiCoder().encode(
          ["uint32", "uint256"],
          [await giveWalletId(game, player), mintRoot]
        )
      );
      await hreEthers.provider.send("hardhat_setStorageAt", [
        await game.getAddress(),
        slot,
        hreEthers.toBeHex(packed, 32),
      ]);
    }

    // Roll the level quest as GAME, brute-forcing entropy until the chosen type
    // lands (rollLevelQuest picks the type from entropy, like the daily bonus).
    async function rollLevelQuestOfType(game, quests, targetType) {
      const gameAddr = await game.getAddress();
      const gameSigner = await impersonate(gameAddr);
      let found = false;
      for (let i = 1n; i <= 300n; i++) {
        await quests.connect(gameSigner).rollLevelQuest(i);
        const view = await quests.getPlayerLevelQuestView(0);
        if (Number(view.questType) === targetType) {
          found = true;
          break;
        }
      }
      await stopImpersonating(gameAddr);
      return found;
    }

    // Stand up: a daily quest (currentDay != 0) whose slot 1 is NOT FLIP, plus a
    // FLIP level quest. handleFlip_g217 always credits FLIP *level* progress first and
    // skips the daily leg when no slot is FLIP — so the streak delta is isolated
    // to the level-quest completion (no daily +1 to conflate it).
    // Returns the chosen quest day so callers can sync state on the same day.
    async function setUpFlipLevelQuest(ctx) {
      const { game, quests, alice } = ctx;
      // Roll a daily whose slot 1 is NOT FLIP (slot 0 is always MINT_ETH) and thread
      // that day through. With no FLIP slot, handleFlip_g217's daily leg is skipped
      // and only the FLIP level-quest leg fires, isolating the streak delta.
      const chosenDay = await rollDailyUntil(game, quests, (t) => t !== QUEST_TYPE_FLIP);
      expect(chosenDay, "rolled a daily with a non-FLIP slot 1").to.not.equal(0n);

      const ok = await rollLevelQuestOfType(
        game,
        quests,
        QUEST_TYPE_FLIP
      );
      expect(ok, "rolled a FLIP level quest within the entropy budget").to.equal(
        true
      );
      await makeLevelQuestEligible(hre.ethers, game, alice.address);
      const view = await quests.getPlayerLevelQuestView(ALICE);
      expect(view.eligible, "alice eligible for the level quest").to.equal(true);
      expect(view.completed, "level quest not yet completed").to.equal(false);
      return chosenDay;
    }

    it("non-afking: completing a level quest advances the streak by 5 (not 1)", async function () {
      const ctx = await loadFixture(questFixture);
      const { quests, coin, alice } = ctx;
      await setUpFlipLevelQuest(ctx);

      const [streakBefore] = await quests.playerQuestStates(ALICE);
      expect(streakBefore, "fresh player starts at streak 0").to.equal(0n);

      // 20,000 FLIP clears the FLIP level-quest target in one shot.
      await callHandlerAsCoin(coin, quests, "handleFlip_g217", [
        ALICE,
        flip(20000),
      ]);

      const viewAfter = await quests.getPlayerLevelQuestView(ALICE);
      expect(viewAfter.completed, "level quest is now completed").to.equal(true);

      const [streakAfter] = await quests.playerQuestStates(ALICE);
      expect(
        streakAfter,
        "level-quest completion bumped the streak by LEVEL_QUEST_STREAK_BONUS (5)"
      ).to.equal(5n);
    });

    it("non-afking: a level quest from a non-zero streak adds exactly 5", async function () {
      const ctx = await loadFixture(questFixture);
      const { quests, game, coin, alice } = ctx;
      const chosenDay = await setUpFlipLevelQuest(ctx);

      // Seed the manual streak to 10 via the existing onlyGame bonus path, then
      // complete the level quest: the result must be exactly 10 + 5 = 15.
      await callAsGame(game, quests, "awardQuestStreakBonus", [
        ALICE,
        10,
        chosenDay,
      ]);
      const [seeded] = await quests.playerQuestStates(ALICE);
      expect(seeded).to.equal(10n);

      await callHandlerAsCoin(coin, quests, "handleFlip_g217", [
        ALICE,
        flip(20000),
      ]);

      const [streakAfter] = await quests.playerQuestStates(ALICE);
      expect(streakAfter, "10 + 5 = 15").to.equal(15n);
    });

    it("afking: a level quest routes to the afking sub (manual streak untouched, no +5)", async function () {
      const ctx = await loadFixture(questFixture);
      const { quests, game, coin, alice } = ctx;
      const chosenDay = await setUpFlipLevelQuest(ctx);

      // Flip alice into an afking run (GAME-only). The completion must take the
      // afking branch (recordAfkingSecondary_g3316) — a no-op here since alice has no
      // live Game-side sub — leaving the dormant manual streak at 0. The +5 on a
      // live sub's streak base is proven in the forge clamp test
      // (test_SecondaryBumpClampSaturatesAtUint16Max, amount = 5).
      await callAsGame(game, quests, "beginAfking", [
        ALICE,
        chosenDay,
      ]);

      await callHandlerAsCoin(coin, quests, "handleFlip_g217", [
        ALICE,
        flip(20000),
      ]);

      const viewAfter = await quests.getPlayerLevelQuestView(ALICE);
      expect(viewAfter.completed, "level quest still completes while afking").to.equal(
        true
      );
      const [streakAfter] = await quests.playerQuestStates(ALICE);
      expect(
        streakAfter,
        "afking branch leaves the dormant manual streak untouched (no manual +5)"
      ).to.equal(0n);
    });

    // AFFILIATE is the one FLIP-denominated type that does NOT share the 20,000
    // level target: its progress needs a referee to buy AND the 75/20/5 payout
    // roll to land on the affiliate, so it sits at 30% of the shared target.
    it("affiliate level quest targets 6,000 FLIP and completes exactly on the boundary", async function () {
      const ctx = await loadFixture(questFixture);
      const { quests, game, coin, alice } = ctx;

      // A daily must be rolled (handleAffiliate_g2566281 early-returns on currentDay == 0).
      // Pick one whose slot 1 is NOT affiliate so only the level leg accrues.
      const chosenDay = await rollDailyUntil(game, quests, (t) => t !== QUEST_TYPE_AFFILIATE);
      expect(chosenDay, "rolled a daily with a non-AFFILIATE slot 1").to.not.equal(0n);

      const ok = await rollLevelQuestOfType(
        game,
        quests,
        QUEST_TYPE_AFFILIATE
      );
      expect(ok, "affiliate level quest must be reached").to.be.true;
      await makeLevelQuestEligible(hre.ethers, game, alice.address);

      const view = await quests.getPlayerLevelQuestView(ALICE);
      expect(view.target, "affiliate level target is 6,000 FLIP").to.equal(flip(6000));

      // One FLIP short must not settle it.
      await callHandlerAsCoin(coin, quests, "handleAffiliate_g2566281", [
        ALICE,
        flip(6000) - 1n,
      ]);
      expect(
        (await quests.getPlayerLevelQuestView(ALICE)).completed,
        "6,000 FLIP less one wei leaves the level quest open"
      ).to.equal(false);

      // The boundary wei crosses it.
      await callHandlerAsCoin(coin, quests, "handleAffiliate_g2566281", [
        ALICE,
        1n,
      ]);
      expect(
        (await quests.getPlayerLevelQuestView(ALICE)).completed,
        "the boundary wei completes the affiliate level quest"
      ).to.equal(true);
    });
  });

  // =========================================================================
  // 15. Affiliate daily quest target — 600 FLIP, split out of QUEST_FLIP_TARGET.
  // =========================================================================
  describe("Affiliate daily quest target", function () {
    it("reports a 600 FLIP target on QuestProgressUpdated", async function () {
      const { quests, coin, game, alice } = await loadFixture(questFixture);
      const day = await rollDailyUntil(game, quests, (t) => t === QUEST_TYPE_AFFILIATE);
      expect(day, "rolled a daily whose slot 1 is AFFILIATE").to.not.equal(0n);

      const { tx } = await callHandlerAsCoin(
        coin,
        quests,
        "handleAffiliate_g2566281",
        [ALICE, flip(1)]
      );
      const evs = await getEvents(tx, quests, "QuestProgressUpdated");
      expect(evs.length).to.be.gte(1);
      expect(evs[0].args.questType).to.equal(QUEST_TYPE_AFFILIATE);
      expect(
        evs[0].args.target,
        "affiliate daily target is 600 FLIP, not the shared 2,000"
      ).to.equal(flip(600));
    });

    it("completes at 600 FLIP of credited commission, not before", async function () {
      const { quests, coin, game, alice } = await loadFixture(questFixture);
      const day = await rollDailyUntil(game, quests, (t) => t === QUEST_TYPE_AFFILIATE);
      expect(day, "rolled a daily whose slot 1 is AFFILIATE").to.not.equal(0n);

      // Slot 1 cannot settle before slot 0 (always MINT_ETH), so clear it first.
      await callHandlerAsCoin(coin, quests, "handlePurchase_g23478", [
        ALICE,
        eth(1),
        0,
        0,
        eth(1),
        0,
      ]);

      const short = await callHandlerAsCoin(
        coin,
        quests,
        "handleAffiliate_g2566281",
        [ALICE, flip(599)]
      );
      expect(short.result[3], "599 FLIP does not complete").to.equal(false);

      const boundary = await callHandlerAsCoin(
        coin,
        quests,
        "handleAffiliate_g2566281",
        [ALICE, flip(1)]
      );
      expect(boundary.result[3], "the 600th FLIP completes").to.equal(true);
      expect(boundary.result[1]).to.equal(QUEST_TYPE_AFFILIATE);
    });
  });
});
