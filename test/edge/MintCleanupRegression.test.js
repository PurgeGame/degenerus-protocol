// SPDX-License-Identifier: AGPL-3.0-only
// Ticket checkpoint event and queued-storage regression. The event ABI is
// TraitsGenerated(uint32,uint256,uint32); its versioned key carries an
// immutable stream identity and an absolute low32 offset.

import { readEntriesOwed, entryOwnerRecordSlot } from "../helpers/bucketSeed.js";

import { expect } from "chai";
import hre from "hardhat";
import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import { compiledStorageLayout } from "../helpers/storageLayout.js";
import {
  deployFullProtocol,
  restoreAddresses,
} from "../helpers/deployFixture.js";
import {
  eth,
  advanceToNextDay,
  getLastVRFRequestId,
} from "../helpers/testUtils.js";
import { buyFullTickets } from "../helpers/jackpotDrive.js";
import {
  checkpointIdentity,
  decodeCheckpointKey,
} from "../helpers/ticketTraitsRef.mjs";

const DAILY_ENTROPY =
  0x2f02_3456_789a_bcde_f012_3456_789a_bcde_f012_3456_789a_bcde_f012_3456_789a_bcden;
const TRAITS_GENERATED_V42_TOPIC_HASH =
  "0xa13481a10df7aec5a107e35b3082a573c68cba49e6a82fcbff07da79e55a1059";
const TICKET_SLOT_BIT = 0x800000n;
const TICKET_FAR_FUTURE_BIT = 0x400000n;

function parseTraitsGeneratedEvents(receipt, storage) {
  const events = [];
  for (const log of receipt.logs) {
    let parsed = null;
    try {
      parsed = storage.interface.parseLog(log);
    } catch {
      parsed = null;
    }
    if (parsed && parsed.name === "TraitsGenerated") {
      const baseKey = BigInt(parsed.args.baseKey);
      const lvl = Number((baseKey >> 224n) & 0xFFFFFFn);
      const queueIdx = Number((baseKey >> 192n) & 0xFFFFFFFFn);
      const decoded = decodeCheckpointKey(baseKey);
      const walletIdFromBase = (baseKey >> 32n) & 0xFFFFFFFFn;
      if (BigInt(parsed.args.walletId) !== walletIdFromBase) {
        throw new Error(
          `TraitsGenerated decode mismatch: indexed walletId ${parsed.args.walletId} != baseKey bits 63..32 ${walletIdFromBase}`
        );
      }
      events.push({
        walletId: Number(parsed.args.walletId),
        baseKey,
        take: Number(parsed.args.take),
        lvl,
        queueIdx,
        startIndex: decoded.startIndex,
        domain: decoded.domain,
        rawLog: log,
      });
    }
  }
  return events;
}

async function readTicketWriteSlot(addr) {
  const s0 = await hre.ethers.provider.getStorage(addr, 0);
  // ticketWriteSlot is at slot 0 byte 25 (bit 200).
  return ((BigInt(s0) >> 200n) & 0xFFn) !== 0n;
}

function computeRk(lvl, path, ticketWriteSlot) {
  const v = BigInt(lvl);
  // Path B (current-level) keys `entriesOwedPacked` by `_tqWriteKey(lvl)` in the
  // queued state. `_tqFarFutureKey(lvl)` (TICKET_FAR_FUTURE_BIT-marked) applies
  // when `targetLevel > _mintCeiling()` at queue time (normally `level + 1`).
  // At the whale-bundle scenario's deploy-state `level = 0` (lastPurchaseDay
  // unset, so `_mintCeiling() = 1`), only lvl=1 (path B) lands on `_tqWriteKey`;
  // lvl=2..5 (path A, the whale pass's far-future span) land on
  // `_tqFarFutureKey`, same as an explicit `FAR_FUTURE` tag.
  if (path === "B") {
    return ticketWriteSlot ? v | TICKET_SLOT_BIT : v;
  }
  if (path === "A" || path === "FAR_FUTURE") return v | TICKET_FAR_FUTURE_BIT;
  throw new Error("computeRk: unknown path " + path);
}

async function pinDailyEntropy(game, deployer, mockVRF, word) {
  await advanceToNextDay();
  const previous = await getLastVRFRequestId(mockVRF);
  let request = previous;
  for (let i = 0; i < 100 && request === previous; ++i) {
    await game.connect(deployer).mineRun(0, { gasLimit: 12_000_000 });
    request = await getLastVRFRequestId(mockVRF);
  }
  expect(request).not.to.equal(previous);
  await mockVRF.fulfillRandomWords(request, word);
}

// MinerAction ordinals (DegenerusGameStorage.MinerAction): mineFlip reverts NoWork() on
// Idle and RngNotReady() on Wait, so the drain stops on those instead of calling into them.
const MINER_IDLE = 0n;
const MINER_WAIT = 2n;

async function drainViaAdvanceGame(game, caller, storage, maxIters = 300) {
  const events = [];
  for (let i = 0; i < maxIters; ++i) {
    const action = await game.nextMinerAction();
    if (action === MINER_IDLE || action === MINER_WAIT) {
      // The pinned daily cycle must be fully sealed before the drain is allowed to stop.
      expect(await game.rngLocked(), "drain stopped with the daily lock still held").to.equal(false);
      break;
    }
    const receipt = await (await game.connect(caller).mineRun(0, { gasLimit: 12_000_000 })).wait();
    const newEvents = parseTraitsGeneratedEvents(receipt, storage);
    events.push(...newEvents);
    if (!(await game.rngLocked()) && newEvents.length === 0 && i > 10) break;
  }
  return events;
}

describe("MintCleanupRegression — regression fixture", function () {
  this.timeout(900_000);
  after(() => restoreAddresses());

  describe("end-to-end whale-bundle multi-call drain via mineFlip()", function () {
    async function setupWhaleBundleAndDrain() {
      const fixture = await loadFixture(deployFullProtocol);
      const { game, deployer, mockVRF, alice } = fixture;

      await buyFullTickets(game, alice, 2000, 30);
      await game
        .connect(alice)
        .purchaseWhalePass(0, 10, hre.ethers.ZeroHash, { value: eth(24) });
      await pinDailyEntropy(game, deployer, mockVRF, DAILY_ENTROPY);

      const storage = await hre.ethers.getContractAt(
        "DegenerusGameStorage",
        await game.getAddress()
      );

      const events = await drainViaAdvanceGame(game, deployer, storage, 300);

      const aliceId = Number(await game.walletIdOf_g3120(alice.address));
      const aliceEvents = events.filter((e) => e.walletId === aliceId);

      return { storage, aliceEvents };
    }

    it("anchor — whale-bundle drain emits TraitsGenerated at lvl=1 (Path B, inside the minted window) and does NOT emit at lvl>=2 (Path A, the whale pass's far-future span, frozen until its own level's last-purchase-day seal)", async function () {
      const { aliceEvents } = await setupWhaleBundleAndDrain();

      expect(aliceEvents.length).to.be.gte(
        2,
        "whale-bundle drain must produce >= 2 TraitsGenerated emissions"
      );

      const byLevel = new Map();
      for (const e of aliceEvents) {
        if (!byLevel.has(e.lvl)) byLevel.set(e.lvl, 0);
        byLevel.set(e.lvl, byLevel.get(e.lvl) + 1);
      }

      const levelsSeen = Array.from(byLevel.keys()).sort((a, b) => a - b);
      const pathBLevels = levelsSeen.filter((l) => l === 1);
      const pathALevels = levelsSeen.filter((l) => l >= 2);

      console.log(
        `[B2-coverage] levels emitted: ${levelsSeen
          .map((l) => `lvl=${l}:${byLevel.get(l)} (path-accumulator=${l === 1 ? "B" : "A"})`)
          .join(", ")}`
      );

      expect(pathBLevels.length).to.be.gte(
        1,
        "Path B must emit at lvl=1 (current-level _processOneTicketEntry, inside the minted window)"
      );
      // The whale pass's lvl>=2 span exceeds _mintCeiling() (level=0 + 1) at
      // purchase time, so it queues into the far-future key space and is NOT
      // minted by this single-day drain — it only mints once its own level's
      // last-purchase-day seal lets runTicketWork_g1150 take the far-future
      // queue. This whale-bundle fixture never reaches that seal,
      // so Path A must emit nothing here (see the storage-layout
      // regression test below for the frozen-queue-key proof).
      expect(pathALevels.length).to.equal(
        0,
        "Path A (lvl>=2) must NOT emit within the whale-bundle's own drain — those entries are frozen in the far-future key space until their level's own last-purchase-day seal"
      );
    });

    it("each emission decodes to (walletId, baseKey, take) 3-tuple with baseKey low-32 = absolute offset + upper bits = (version/domain, lvl, queueIdx, walletId); event topic-hash matches the expected literal", async function () {
      const { storage, aliceEvents } = await setupWhaleBundleAndDrain();

      const evtFragment = storage.interface.getEvent("TraitsGenerated");
      expect(evtFragment.inputs.length).to.equal(
        3,
        "TraitsGenerated must have exactly 3 ABI inputs"
      );
      const fieldNames = evtFragment.inputs.map((i) => i.name).sort();
      expect(fieldNames).to.deep.equal(
        ["baseKey", "take", "walletId"],
        "TraitsGenerated field names must be exactly {walletId, baseKey, take}"
      );

      let topicMatchCount = 0;
      for (const e of aliceEvents) {
        const expectedBaseKey =
          checkpointIdentity({ level: e.lvl, queueIndex: e.queueIdx, walletId: e.walletId, domain: e.domain }) | BigInt(e.startIndex) | (e.baseKey & (1n << 255n));
        expect(e.baseKey).to.equal(
          expectedBaseKey,
          `baseKey for emission lvl=${e.lvl} queueIdx=${e.queueIdx} owed=${e.startIndex} must match the (domain, lvl, queueIdx, walletId, offset) encoding`
        );
        if (e.rawLog.topics[0] === TRAITS_GENERATED_V42_TOPIC_HASH) {
          topicMatchCount++;
        }
      }
      expect(topicMatchCount).to.be.gte(
        1,
        `at least one raw log must carry the TraitsGenerated topic-hash ${TRAITS_GENERATED_V42_TOPIC_HASH}`
      );
      expect(new Set(aliceEvents.map((e) => e.baseKey)).size).to.equal(
        aliceEvents.length,
        "baseKey values must be pairwise distinct across the drain's emissions"
      );
    });
  });

  describe("storage-layout regression at runtime", function () {
    this.timeout(900_000);

    async function setupQueuedState() {
      // Storage-layout slot reads target the QUEUED state — after purchase +
      // whale-bundle but BEFORE draining. Post-drain the contract zeros the
      // packed slot (owed=0, rem=0 → packed=0) which would silently pass a
      // wrong-rk derivation against a default-zero read. Reading the queued
      // state forces every (lvl, path) rk derivation to land on a slot the
      // contract actively wrote to, with a recoverable owed > 0.
      const fixture = await loadFixture(deployFullProtocol);
      const { game, alice } = fixture;
      await buyFullTickets(game, alice, 2000, 30);
      await game
        .connect(alice)
        .purchaseWhalePass(0, 10, hre.ethers.ZeroHash, { value: eth(24) });
      const gameAddr = await game.getAddress();
      const ticketWriteSlot = await readTicketWriteSlot(gameAddr);
      return { fixture, gameAddr, ticketWriteSlot };
    }

    it("entriesOwedPacked[rk][player] slot reads decode to the expected (rem | (owed<<8) | owner<<48) 80-bit packed form on the queued state — Path A (lvl=2..5 far-future) AND Path B (lvl=1 current-level) outer-mapping keys both resolve to non-zero packed values with owed > 0", async function () {
      const layout = await compiledStorageLayout();
      const mint = layout.storage.find((entry) => entry.label === "mintPacked_");
      const wallets = layout.storage.find((entry) => entry.label === "wallets");
      const pending = layout.storage.find((entry) => entry.label === "ticketPending");
      expect(mint.slot).to.equal("7");
      expect(wallets.slot).to.equal("10");
      expect(pending.slot).to.equal("54");
      expect(layout.types[mint.type].label).to.equal("mapping(uint32 => uint256)");
      expect(layout.types[wallets.type].label).to.equal("uint256[]");
      expect(layout.types[pending.type].label).to.equal("mapping(uint32 => uint256)");

      const { fixture, gameAddr, ticketWriteSlot } = await setupQueuedState();
      const { game, alice } = fixture;

      // The whale-bundle scenario queues alice at lvl=1 (Path B) via the
      // 2000-ticket purchase + at lvl=2..5 (Path A) via purchaseWhalePass.
      const pairs = [
        { lvl: 1, path: "B" },
        { lvl: 2, path: "A" },
        { lvl: 3, path: "A" },
        { lvl: 4, path: "A" },
        { lvl: 5, path: "A" },
      ];

      const abi = hre.ethers.AbiCoder.defaultAbiCoder();
      for (const { lvl, path } of pairs) {
        const rk = computeRk(lvl, path, ticketWriteSlot);
        const slot = await entryOwnerRecordSlot(gameAddr, rk, alice.address);
        const packed = await readEntriesOwed(gameAddr, rk, alice.address);
        const rem = Number(packed & 0xFFn);
        const owed = Number((packed >> 8n) & 0xFFFFFFFFn);

        console.log(
          `[storage-slot lvl=${lvl} path=${path} rk=0x${rk.toString(16)} slot=${slot} packed=0x${packed.toString(16)} rem=${rem} owed=${owed}]`
        );

        expect(owed).to.be.gt(
          0,
          `lvl=${lvl} path=${path}: no entries owed in the slot — likely wrong rk derivation; expected rk=0x${rk.toString(16)}`
        );
        expect(packed).to.be.lessThan(
          1n << 80n,
          `lvl=${lvl} path=${path}: packed value must fit in 80 bits (rem | owed<<8 | snap bit 40 | wallet ID << 48)`
        );
        // Bits 41..47 are unused; the wallet ID sits in
        // bits 48..79 for a player-paid entry.
        expect((packed >> 41n) & 0x7fn, `lvl=${lvl} path=${path}: bits 41..47 must be zero`).to.equal(0n);

        if (path === "B" && lvl === 1) {
          const viewOwed = Number(await game.entriesOwedView(1, alice.address));
          expect(owed).to.equal(
            viewOwed,
            `lvl=1 Path B: direct slot owed=${owed} must equal entriesOwedView(1, alice)=${viewOwed} — independent on-chain cross-check`
          );
        }
      }
    });
  });
});
