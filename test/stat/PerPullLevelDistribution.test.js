// SPDX-License-Identifier: AGPL-3.0-only
// PerPullLevelDistribution.test.js -- level-1 trait-matched FLIP draw, cross-checked on chain.
//
// At fixed seeds, drive a real level-1 daily VRF cycle. Level 1's trait-matched
// FLIP draw pays COIN_DRAW_SHARES=50 equal shares from pull indexes 0..49, all
// at minted level 1. Assert their exact trait rotation and target level, and
// confirm the jackpot battle over the unminted future queues logs
// JackpotBattleEntry.
//
// Runs under `npm run test:stat`, not the default `npm test`.

import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import { expect } from "chai";
import hre from "hardhat";
import {
  deployFullProtocol,
  restoreAddresses,
} from "../helpers/deployFixture.js";
import {
  advanceToNextDay,
  getEvents,
  getLastVRFRequestId,
} from "../helpers/testUtils.js";

// ---------------------------------------------------------------------------
// JS replica of JackpotBucketLib.getRandomTraits + packWinningTraits +
// _rollMainTraits, used by the boundary harness to know which trait IDs the
// contract derived from a given `randomWord`.
//
// _rollMainTraits rolls the day's board from `randomWord` under the JACKPOT_BOARD
// tag (72).
// ---------------------------------------------------------------------------

// Mirrors JackpotBucketLib.getRandomTraits(uint256 rw):
//   w[0] = uint8(rw & 0x3F)              // 0..63
//   w[1] = 64 + uint8((rw >> 6) & 0x3F)  // 64..127
//   w[2] = 128 + uint8((rw >> 12) & 0x3F)// 128..191
//   w[3] = 192 + uint8((rw >> 18) & 0x3F)// 192..255
function jsGetRandomTraits(rw) {
  const r = BigInt(hre.ethers.keccak256(hre.ethers.AbiCoder.defaultAbiCoder().encode(
    ["uint256", "uint256"], [72n, rw]
  )));
  return [
    Number(r & 0x3Fn),
    64 + Number((r >> 6n) & 0x3Fn),
    128 + Number((r >> 12n) & 0x3Fn),
    192 + Number((r >> 18n) & 0x3Fn),
  ];
}

// ---------------------------------------------------------------------------
// Test fixtures
// ---------------------------------------------------------------------------

after(function () {
  restoreAddresses();
});

// ---------------------------------------------------------------------------
// Boundary harness drive helpers.
//
// The harness pins the contract-side `randomWord` flowing into
// _awardDailyCoinToTraitWinners to a known value by:
//   1. driving deployFullProtocol to advance one day (which issues a VRF
//      request),
//   2. fulfilling the VRF request with the named seed,
//   3. continuing mineFlip() until the daily flow processes — during which
//      _applyDailyRng emits DailyRngApplied(day, word, nudges) and the helper
//      consumes the recorded raw `word` as its `randomWord` argument,
//   4. harvesting the DailyRngApplied event to learn that word (nudges move
//      only the coinflip), which equals the seed.
//
// At purchaseLevel == 1, the advance runs one trait draw on minted level 1
// and one jackpot battle over the unminted future queues. The boundary harness
// checks both event surfaces from that real advance.
// ---------------------------------------------------------------------------

async function driveOneFullDay(game, deployer, mockVRF, seed) {
  // Step 1: advance one day so the day boundary lets mineFlip() proceed.
  await advanceToNextDay();

  // Step 2: request VRF.
  await game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 });
  expect(await game.rngLocked()).to.equal(true);

  // Step 3: fulfill VRF with the named seed.
  const requestId = await getLastVRFRequestId(mockVRF);
  await mockVRF.fulfillRandomWords(requestId, seed);

  // Step 4: continue advancing — collect every receipt + every event for
  // forensic visibility. Stop when rngLocked unlocks.
  const receipts = [];
  for (let i = 0; i < 100; i++) {
    if (!(await game.rngLocked())) break;
    const tx = await game.connect(deployer).mineRun(0, { gasLimit: 16_777_216 });
    const receipt = await tx.wait();
    receipts.push({ tx, receipt });
  }
  return receipts;
}

async function harvestDailyRngFinalWord(receipts, advanceModule) {
  // DailyRngApplied(uint24 day, uint256 word, uint256 nudges).
  // Returns the recorded raw word (= randomWord parameter flowing into the helper).
  for (const { tx } of receipts) {
    const events = await getEvents(tx, advanceModule, "DailyRngApplied");
    if (events.length > 0) {
      return BigInt(events[events.length - 1].args.word);
    }
  }
  return null;
}

function harvestJackpotFlipWins(receipts, jackpotInterface) {
  // Level and trait of every JackpotFlipWin, in emission order.
  const wins = [];
  for (const { receipt } of receipts) {
    for (const log of receipt.logs) {
      try {
        const parsed = jackpotInterface.parseLog({
          topics: log.topics,
          data: log.data,
        });
        if (parsed && parsed.name === "JackpotFlipWin") {
          wins.push({
            lvl: Number(parsed.args.level),
            traitId: Number(parsed.args.traitId),
          });
        }
      } catch {
        // Not a JackpotFlipWin event — skip.
      }
    }
  }
  return wins;
}

// ---------------------------------------------------------------------------
// Boundary harness -- current level-1 trait draw matches the JS trait rotation.
// ---------------------------------------------------------------------------

describe("current trait draw routes level 1 and rotates coin traits at fixed seeds", function () {
  this.timeout(900_000); // 15 min — heavy lifecycle drive across N seeds

  // Distinct deterministic seeds per harness call: at least 3 fixed seeds
  // (`0xC012_010[123]n`).
  const SEEDS = [
    0xC012_0101n,
    0xC012_0102n,
    0xC012_0103n,
  ];

  for (const seed of SEEDS) {
    it(`seed=0x${seed.toString(16)}: level-1 coin shares match the current trait rotation`, async function () {
      const fixture = await loadFixture(deployFullProtocol);
      const { game, deployer, mockVRF, advanceModule, jackpotDrawModule, others } =
        fixture;

      // Level 1's trait-matched FLIP draw uses the day's main board, rolled
      // from the daily word. The other purchase-day draw walks
      // unminted future queues from a separately-salted word.
      const traitIds = jsGetRandomTraits(seed);
      const fullSymIds = traitIds.map((t) => (t >> 6) * 8 + (t & 0x07));

      // Quadrant decomposition guarantees fullSymId in [0, 32) for every
      // quadrant — every trait_i in any quadrant consults the deity cache.
      // Register one deity per quadrant (4 distinct fullSymIds) so the
      // helper's deity-cache lookup populates each level-1 trait bucket: every
      // pull finds a deity-backed winner, so no pull is skipped and the
      // emitted events land in pull order starting at index 0.
      //
      // Each deity pass costs DEITY_PASS_BASE + k*(k+1)/2 ether (k = prior
      // owners count). Symbol IDs are user-chosen; we register the four
      // fullSymIds derived above. We use signers[6..9] from the `others`
      // array — distinct from the 5 named signers (deployer/alice/bob/carol/
      // dan/eve) to keep the buyer fingerprints separate.
      const deityBuyers = [others[0], others[1], others[2], others[3]];
      let paidSales = 0;
      for (let q = 0; q < 4; q++) {
        const symbolId = fullSymIds[q];
        if (symbolId === 0 || symbolId === 6) continue; // genesis owns these symbols
        const k = paidSales++;
        const basePrice = hre.ethers.parseEther(
          (24 + (k * (k + 1)) / 2).toString(),
        );
        await game
          .connect(deityBuyers[q])
          .purchaseDeityPass(0, symbolId, hre.ethers.ZeroHash, {
            value: basePrice,
          });
      }

      // Drive one full daily cycle with the seed.
      const receipts = await driveOneFullDay(game, deployer, mockVRF, seed);

      // Verify the actual `randomWord` flowed through _applyDailyRng matches
      // the seed (no totalFlipReversals nudge — this fixture has no coinflip
      // activity prior to fulfill).
      const finalWord = await harvestDailyRngFinalWord(receipts, advanceModule);
      if (finalWord === null) {
        throw new Error(
          `seed=0x${seed.toString(16)}: DailyRngApplied not emitted in the ` +
          `${receipts.length}-receipt drive cycle — fixture did not reach the ` +
          `daily-RNG branch. Investigate before relaxing the assertion.`,
        );
      }
      expect(
        finalWord,
        `finalWord=0x${finalWord.toString(16)} != seed=0x${seed.toString(16)} ` +
        `— totalFlipReversals nudge unexpected; check fixture state`,
      ).to.equal(seed);

      // The trait call is FLIP-only, COIN_DRAW_SHARES=50 equal shares over
      // pulls 0..49: the 50 ETH level-0 prize pool funds more than 50 whole
      // units. Its level range is [1, 1]; the future-queue fill draw emits a
      // different event, from a separately-salted word. Every pull is
      // deity-backed (no skips), so the emitted events land in pull order.
      const traitEvents = harvestJackpotFlipWins(receipts, jackpotDrawModule.interface);
      expect(
        traitEvents.length,
        "every pull should find its deity-backed bucket, capped at COIN_DRAW_SHARES=50",
      ).to.equal(50);
      expect(traitEvents.map((e) => e.lvl)).to.deep.equal(new Array(50).fill(1));
      expect(traitEvents.map((e) => e.traitId)).to.deep.equal(
        Array.from({ length: traitEvents.length }, (_, j) => traitIds[j % 4]),
      );

      // The jackpot battle's award draw appends its entries on the craps table, one event each.
      // This fixture starts at logical day 9, after the fixed first window day (3).
      // Both purchase-day draws therefore run the battle over future queues.
      const BATTLE_RUN_TOPIC = hre.ethers.id("JackpotBattleEntry(uint64,uint256,uint32,uint256,uint32)");
      const countBattleRuns = (rs) => {
        let runs = 0;
        for (const { receipt } of rs) {
          for (const log of receipt.logs) {
            if (log.topics[0] === BATTLE_RUN_TOPIC) runs++;
          }
        }
        return runs;
      };
      expect(countBattleRuns(receipts), "logical day 9 already has a battle window").to.be.greaterThan(0);
      const nextDayReceipts = await driveOneFullDay(game, deployer, mockVRF, seed + 1n);
      expect(
        countBattleRuns(nextDayReceipts),
        "the second purchase-day draw must use the future queue's battle"
      ).to.be.greaterThan(0);
    });
  }
});
