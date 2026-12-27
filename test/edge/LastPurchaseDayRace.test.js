import { expect } from "chai";
import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import {
  deployFullProtocol,
  restoreAddresses,
} from "../helpers/deployFixture.js";
import {
  advanceToNextDay,
  getLastVRFRequestId,
} from "../helpers/testUtils.js";
import {
  buyFullTickets,
  heavyPurchases,
} from "../helpers/jackpotDrive.js";

// Active random-sequence and turbo regression checks. Current delayed-VRF,
// gap-credit and cross-midnight assertions are in BackfillIdempotency.test.js.

describe("LastPurchaseDayRace (stress + turbo)", function () {
  this.timeout(900_000);

  after(() => restoreAddresses());

  describe("stress (no panic ever)", function () {
    it("survives 30 randomised advance/mint/skip cycles without panic", async function () {
      const { game, deployer, mockVRF, alice, bob, carol, dan, eve, others } =
        await loadFixture(deployFullProtocol);

      const allBuyers = [alice, bob, carol, dan, eve, ...others.slice(0, 14)];
      let panicked = false;
      let panicLog = "";

      // Pre-seed pool with some mints so we exercise both pre- and
      // post-target paths during the stress loop.
      for (const b of allBuyers.slice(0, 5)) {
        await buyFullTickets(game, b, 50, 0.5);
      }

      // Use a deterministic PRNG so failures are reproducible.
      let seed = 0xdeadbeef;
      const rand = () => {
        seed = (seed * 1664525 + 1013904223) >>> 0;
        return seed;
      };
      // The low bits of a power-of-two-modulus LCG cycle with a very short
      // period, so bounded choices come from the high bits.
      const pick = (n) => (rand() >>> 16) % n;
      const isPanic = (e) => {
        const msg = (e && (e.shortMessage || e.message)) || "";
        return msg.includes("0x11") || msg.toLowerCase().includes("panic");
      };

      for (let cycle = 0; cycle < 30; cycle++) {
        const action = pick(4);
        try {
          if (action === 0) {
            // Mint by a random buyer.
            const buyer = allBuyers[pick(allBuyers.length)];
            const ethAmt = 0.1 + pick(50) / 10;
            await buyFullTickets(game, buyer, 50, ethAmt);
          } else if (action === 1) {
            // Skip 1-5 days (gap accumulation).
            const days = 1 + pick(5);
            for (let d = 0; d < days; d++) await advanceToNextDay();
          } else if (action === 2) {
            // mineFlip (fulfil VRF first if pending).
            const reqId = await getLastVRFRequestId(mockVRF);
            if (reqId > 0n) {
              try {
                await mockVRF.fulfillRandomWords(reqId, BigInt(rand()) || 1n);
              } catch (e) {
                if (isPanic(e)) throw e;
              }
            }
            const caller = allBuyers[pick(allBuyers.length)];
            try {
              await game.connect(caller).mineRun(0, { gasLimit: 16_777_216 });
            } catch (e) {
              const msg = (e && (e.shortMessage || e.message)) || "";
              if (isPanic(e)) {
                panicked = true;
                panicLog = `cycle=${cycle} action=advance ${msg.slice(0, 80)}`;
                break;
              }
              // RngNotReady, NotTimeYet, mint gate etc are fine.
            }
          } else {
            // Heavy purchase burst.
            const subset = allBuyers.slice(0, 3 + pick(5));
            for (const b of subset) {
              try {
                await buyFullTickets(game, b, 200, 2);
              } catch (e) {
                if (isPanic(e)) throw e;
              }
            }
          }
        } catch (e) {
          const msg = (e && (e.shortMessage || e.message)) || "";
          if (isPanic(e)) {
            panicked = true;
            panicLog = `cycle=${cycle} setup ${msg.slice(0, 80)}`;
            break;
          }
        }
      }

      expect(panicked).to.equal(false, `Stress test panicked: ${panicLog}`);
    });
  });

  // ===========================================================================
  // Sanity: normal turbo path still works (regression check).
  // ===========================================================================
  describe("regression: normal turbo path still works", function () {
    it("turbo (tier=2) fires when target met before any advance and no VRF in flight", async function () {
      const { game, deployer, alice, bob, carol, dan, eve, others } =
        await loadFixture(deployFullProtocol);

      const buyers = [alice, bob, carol, dan, eve, ...others.slice(0, 14)];
      await heavyPurchases(game, buyers);

      await advanceToNextDay();
      await game.connect(alice).mineRun(0, { gasLimit: 16_777_216 });

      expect(await game.jackpotDuration()).to.equal(
        1n,
        "Normal turbo (tier 2) must still activate when no VRF is in flight"
      );
      expect(await game.currentLvl()).to.equal(
        1n,
        "Turbo must pre-increment level via _finalizeRngRequest"
      );
      expect(await game.rngLocked()).to.equal(true);
    });
  });
});
