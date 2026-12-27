// SPDX-License-Identifier: AGPL-3.0-only
// Verify jackpot event entries match their queue values, and exercise the human
// box path through VRF settlement with nonzero ticket awards and unchanged remainder.
import { readEntriesOwed } from "../helpers/bucketSeed.js";

import { expect } from "chai";
import hre from "hardhat";
import fs from "node:fs";
import path from "node:path";
import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import { restoreAddresses } from "../helpers/deployFixture.js";
import {
  eth,
  ZERO_BYTES32,
} from "../helpers/testUtils.js";
import { readyDailyFixture, mineAll, requestMiddayRng } from "../helpers/readyDailyFixture.js";
import { boCustom } from "../helpers/boxOrder.js";

// ---------------------------------------------------------------------------
// A wallet's stable ID is the position of its element in the `wallets` table.
// Near owed balances share one `ticketPending[id]` word (read/write lanes per level
// parity, each parity tagged with its level); far-future balances are 32-bit lanes of
// `farFutureOwed[id]`. The helper decodes the selected queue lane from the layout oracle;
// the public accessor independently attests owed totals.
async function readTicketsOwedSlot(gameAddress, wk, buyer) {
  const word = await readEntriesOwed(gameAddress, wk, buyer);
  // The value is uint80, but owed (bits [8..39]) and rem (bits [0..7]) both sit
  // in the low 40 bits; masking there isolates them below the bit-40 snap-done
  // marker, mirroring the contract's `uint32(packed >> 8)` owed read.
  const packed = word & ((1n << 40n) - 1n);
  const rem = Number(packed & 0xffn); // low 8 bits
  const owed = packed >> 8n; // owed-entries count
  return { owed, rem };
}

const JACKPOT_SOURCE_PATH = path.resolve(
  process.cwd(),
  "contracts/modules/DegenerusGameJackpotModule.sol"
);
const JACKPOT_DRAW_SOURCE_PATH = path.resolve(
  process.cwd(),
  "contracts/modules/DegenerusGameJackpotDrawModule.sol"
);
const TICKET_MODULE_SOURCE_PATH = path.resolve(
  process.cwd(),
  "contracts/modules/DegenerusGameTicketModule.sol"
);
// The two emit sites live in the ticket and jackpot-draw modules. The scan covers those and
// the jackpot module, ticket module first: [03b] expects that order.
function jackpotAwardSource() {
  return fs.readFileSync(TICKET_MODULE_SOURCE_PATH, "utf8") + "\n" +
    fs.readFileSync(JACKPOT_SOURCE_PATH, "utf8") + "\n" +
    fs.readFileSync(JACKPOT_DRAW_SOURCE_PATH, "utf8");
}

// Paren-match emit/call arg-list extractor (mirrors EventSurfaceUnification.test.js).
function extractCallArgs(source, prefix) {
  const idx = source.indexOf(prefix);
  if (idx < 0) return null;
  const open = idx + prefix.length - 1; // `prefix` includes the trailing `(`
  if (source[open] !== "(") return null;
  let depth = 0;
  for (let i = open; i < source.length; i++) {
    if (source[i] === "(") depth++;
    else if (source[i] === ")") {
      depth--;
      if (depth === 0) return source.slice(open, i + 1);
    }
  }
  return null;
}

// Split a parenthesised arg list (inclusive of outer parens) into top-level
// args, respecting nested parens so `uint32(entriesEach)` stays one arg.
function splitTopLevelArgs(parenList) {
  const inner = parenList.slice(1, -1);
  const args = [];
  let depth = 0;
  let cur = "";
  for (const ch of inner) {
    if (ch === "(") depth++;
    if (ch === ")") depth--;
    if (ch === "," && depth === 0) {
      args.push(cur.trim());
      cur = "";
    } else {
      cur += ch;
    }
  }
  if (cur.trim().length > 0) args.push(cur.trim());
  return args;
}

describe("Cross-surface ticket events and remainder preservation", function () {
  this.timeout(600_000);

  after(function () {
    restoreAddresses();
  });

  describe("`JackpotTicketWin` entries-basis emit regression", function () {
    it("[03b] the 2 emit sites emit the resumed-plan and whole-ticket entries counts", function () {
      const src = jackpotAwardSource();
      const emitMatches = [...src.matchAll(/emit JackpotTicketWin\(/g)];
      const fourthArgs = emitMatches.map((m) => {
        const argList = extractCallArgs(
          src.slice(m.index),
          "emit JackpotTicketWin("
        );
        return splitTopLevelArgs(argList)[3];
      });
      // Site 1 (the ticket-jackpot leg): `uint32(entriesEach)`, a whole-ticket
      // multiple identical for every winner in the draw —
      // `_budgetToEntries` already returns entries. Site 2 (the BAF
      // `_jackpotTicketRoll`): the post-Bernoulli whole count routed through the
      // canonical `wholeTicketsToEntries`. Each matches the entries value passed
      // to the adjacent `_queueEntries` call.
      expect(fourthArgs).to.deep.equal([
        "uint32(plan.entriesEach)",
        "wholeTicketsToEntries(whole)",
      ]);
    });

    it("[03c] each emit site's 4th arg matches the entries value passed to its adjacent `_queueEntries` call (emit value == storage-write value)", function () {
      const src = jackpotAwardSource();
      // For each emit site, the nearest preceding `_queueEntries(` call must
      // pass the SAME entries expression as the emit's 4th arg.
      const emitMatches = [...src.matchAll(/emit JackpotTicketWin\(/g)];
      for (const m of emitMatches) {
        const emitArgs = splitTopLevelArgs(
          extractCallArgs(src.slice(m.index), "emit JackpotTicketWin(")
        );
        const preamble = src.slice(0, m.index);
        const queueName = preamble.lastIndexOf("_queueJackpotEntries(") > preamble.lastIndexOf("_queueEntries(")
          ? "_queueJackpotEntries(" : "_queueEntries(";
        const queueIdx = preamble.lastIndexOf(queueName);
        expect(
          queueIdx,
          "every JackpotTicketWin emit must be preceded by a _queueEntries call"
        ).to.be.greaterThan(-1);
        const queueArgs = splitTopLevelArgs(
          extractCallArgs(src.slice(queueIdx), queueName)
        );
        // _queueEntries(winner, level, <entries>, rngBypass) — 3rd arg is the
        // entries count; JackpotTicketWin's 4th arg (`ticketCount`) carries the
        // same entries value (emit == queue on the entries basis).
        const queuedEntries = queueArgs[queueName === "_queueJackpotEntries(" ? 3 : 2];
        expect(
          emitArgs[3],
          `JackpotTicketWin 4th arg \`${emitArgs[3]}\` must equal the entries value \`${queueArgs[2]}\` passed to the adjacent _queueEntries call`
        ).to.equal(queuedEntries);
      }
    });


  });

  describe("cross-surface `rem`-byte regression (live-state owed-record read)", function () {
    // -----------------------------------------------------------------------
    // PRIMARY ASSERTION: a live-state raw
    // `provider.getStorage` read of the buyer's owed record, driven full-stack
    // through mineFlip, the only box-opening door (purchase -> mid-day request
    // stage -> VRF fulfill -> human-box stage). The lootbox ticket path routes through
    // `_queueEntries` (entries, via `wholeTicketsToEntries(whole)`), which carries
    // the record's `rem` byte UNTOUCHED — so `rem` must stay 0 across
    // every open. Only `_queueEntriesScaled` (the mint-boost path) ever writes a
    // non-zero `rem`.
    //
    async function reachOpenableLootbox(fixture) {
      const { game, deployer, mockVRF, alice } = fixture;
      await game.connect(alice).purchaseOrderFor(0, 0n, boCustom(eth(1)), ZERO_BYTES32, 0, false, { value: eth(1) });
      // 1 ETH of pending box value meets the mid-day threshold: an ordinary mineFlip requests.
      const request = await requestMiddayRng(game, deployer, mockVRF);
      const aliceId = await game.walletIdOf_g3120(alice.address);
      const artifact = await hre.artifacts.readArtifact("DegenerusGameLootboxModule");
      const iface = new hre.ethers.Interface(artifact.abi);
      // Choose a ticket-paying outcome, reverting each trial. The regression must
      // exercise a nonzero award, not pass because this box rolled another reward.
      for (let word = 2n; word <= 64n; word++) {
        const snapshot = await hre.ethers.provider.send("evm_snapshot", []);
        await mockVRF.fulfillRandomWords(request, word);
        // Publication is a keeper step; the callback only stores the final word.
        await game.connect(deployer).mineRun(0, { gasLimit: 1_000_000 });
        expect(await game.rngConsumerStage_g379(), "publication checkpoint leaves human boxes ready").to.equal(3n);
        const receipts = await mineAll(game, deployer);
        const ticketAward = receipts.flatMap((receipt) => receipt.logs).some((log) => {
          try {
            const ev = iface.parseLog(log);
            return ev?.name === "LootBoxOpened" && ev.args.id === aliceId && ev.args.futureTickets > 0n;
          } catch { return false; }
        });
        await hre.ethers.provider.send("evm_revert", [snapshot]);
        if (ticketAward) {
          await mockVRF.fulfillRandomWords(request, word);
          await game.connect(deployer).mineRun(0, { gasLimit: 1_000_000 });
          expect(await game.rngConsumerStage_g379(), "selected trial remains unopened").to.equal(3n);
          return;
        }
      }
      throw new Error("fixture did not find a nonzero ordinary-box ticket award");
    }

    // Read `player`'s owed record at `lvl` by probing the four candidate queue keys
    // (`lvl`, with TICKET_SLOT_BIT for the double buffer, with the far-future bit, and
    // with both) and selecting the first whose `owed` equals the public
    // `entriesOwedView(lvl, player)` total. This checks the slot derivation against the
    // view without needing the internal write-slot flag; it throws when none matches.
    async function resolveLiveTicketsOwed(game, gameAddress, lvl, player) {
      const TICKET_SLOT_BIT = 1n << 23n;
      const FAR_FUTURE_BIT = 1n << 22n;
      const viewWhole = BigInt(
        await game.entriesOwedView(lvl, player.address)
      );
      const candidateKeys = [
        BigInt(lvl),
        BigInt(lvl) | TICKET_SLOT_BIT,
        BigInt(lvl) | FAR_FUTURE_BIT,
        BigInt(lvl) | TICKET_SLOT_BIT | FAR_FUTURE_BIT,
      ];
      for (const wk of candidateKeys) {
        const read = await readTicketsOwedSlot(gameAddress, wk, player.address);
        if (read.owed === viewWhole) {
          return read;
        }
      }
      throw new Error(`no queue key at level ${lvl} matches entriesOwedView (${viewWhole})`);
    }

    it("live-state: opening the box full-stack through mineFlip leaves the owed record's `rem` byte at 0 (whole-ticket path never writes rem)", async function () {
      const fixture = await loadFixture(readyDailyFixture);
      const { game, alice } = fixture;
      const gameAddress = await game.getAddress();
      await reachOpenableLootbox(fixture);

      // Snapshot the owed record BEFORE the open across the plausible target
      // levels (the lootbox roll picks a target level >= currentLevel).
      const baseLevel = BigInt(await game.currentLvl()) + 1n;
      const levelsToWatch = [];
      for (let l = baseLevel; l <= baseLevel + 55n; l++) {
        levelsToWatch.push(l);
      }
      for (const lvl of levelsToWatch) {
        const before = await resolveLiveTicketsOwed(
          game,
          gameAddress,
          lvl,
          alice
        );
        expect(
          before.rem,
          `pre-open: owed-record rem byte for level ${lvl} must be 0`
        ).to.equal(0);
      }

      // Drive the lootbox-open path full-stack: mineFlip's human-box stage opens the
      // ready entries. Alice is the fixture's sole queued entry, so running the engine
      // to rest opens exactly her box.
      const opened = await mineAll(game, alice);
      expect(opened.length, "mineFlip opened the ready box").to.be.gt(0);

      // Re-snapshot every watched level: the whole-ticket `_queueEntries` path
      // carries the rem byte untouched, so rem must STILL be 0 everywhere —
      // regardless of which target level the lootbox roll landed on.
      let sawWholeTicketAward = false;
      for (const lvl of levelsToWatch) {
        const after = await resolveLiveTicketsOwed(
          game,
          gameAddress,
          lvl,
          alice
        );
        expect(
          after.rem,
          `post-open: owed-record rem byte for level ${lvl} must STILL be 0 ` +
            `— the human lootbox open routes through _queueEntries (whole), which ` +
            `never writes the rem byte`
        ).to.equal(0);
        if (after.owed > 0n) sawWholeTicketAward = true;
      }
      expect(sawWholeTicketAward, "ordinary box must award nonzero tickets").to.be.true;
    });





    it("live-state: opening the box full-stack through mineFlip delivers owed-entries == the entries basis (4 per whole ticket) at the roll level", async function () {
      const fixture = await loadFixture(readyDailyFixture);
      const { game, alice } = fixture;
      const gameAddress = await game.getAddress();
      await reachOpenableLootbox(fixture);

      // Fresh fixture: alice has 0 owed-entries everywhere.
      // Pin before == 0 across the plausible target-level band so the post-open owed
      // at whichever level the roll lands on IS the full delta.
      const baseLevel = BigInt(await game.currentLvl()) + 1n;
      for (let l = baseLevel; l <= baseLevel + 55n; l++) {
        const before = await resolveLiveTicketsOwed(game, gameAddress, l, alice);
        expect(
          before.owed,
          `pre-open: alice's owed-entries at level ${l} must be 0 on a fresh fixture`
        ).to.equal(0n);
      }

      // Drive the lootbox-open path full-stack and capture LootBoxOpened: mineFlip's
      // human-box stage opens the ready entries, and alice is the fixture's sole queued
      // entry, so running the engine to rest opens exactly her box.
      const receipts = await mineAll(game, alice);

      const lbArtifact = await hre.artifacts.readArtifact(
        "DegenerusGameLootboxModule"
      );
      const lbIface = new hre.ethers.Interface(lbArtifact.abi);
      let opened = null;
      const aliceId = await game.walletIdOf_g3120(alice.address);
      for (const log of receipts.flatMap((receipt) => receipt.logs)) {
        try {
          const parsed = lbIface.parseLog(log);
          if (parsed && parsed.name === "LootBoxOpened" && parsed.args.id === aliceId) {
            opened = parsed;
            break;
          }
        } catch (_) {
          // not a LootBoxOpened log — skip
        }
      }
      expect(opened, "ticket-paying fixture must emit LootBoxOpened").to.not.equal(null);
      expect(opened.args.futureTickets, "ticket award must be nonzero").to.be.gt(0n);

      const rollLevel = BigInt(opened.args.futureLevel);
      const scaledTickets = BigInt(opened.args.futureTickets);
      const roundedUp = Boolean(opened.args.roundedUp);

      // Owed-entries delta at the roll level == the queued entries. before == 0 on a
      // fresh fixture (asserted across the band above), so the post-open owed IS the
      // delta. resolveLiveTicketsOwed cross-validates the slot against entriesOwedView.
      const after = await resolveLiveTicketsOwed(
        game,
        gameAddress,
        rollLevel,
        alice
      );
      const delta = after.owed;

      // The lootbox leg queues `wholeTicketsToEntries(whole)` where
      // whole = scaledTickets/100 (+1 iff the Bernoulli sub-roll fired), so the
      // delivered entries are exactly the entries basis: `whole << 2`.
      const wholeFloor = scaledTickets / 100n;
      const lo = wholeFloor << 2n; // no round-up branch
      const hi = (wholeFloor + 1n) << 2n; // Bernoulli round-up branch
      const expectedEntries = roundedUp ? hi : lo;

      expect(
        delta,
        `lootbox owed-entries delta must equal wholeTicketsToEntries(whole) = ` +
          `${expectedEntries} (roundedUp=${roundedUp}, scaledTickets=${scaledTickets})`
      ).to.equal(expectedEntries);


    });
  });
});
