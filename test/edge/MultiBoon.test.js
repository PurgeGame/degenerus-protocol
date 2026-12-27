import { completeLogicalDay } from "../helpers/logicalDayFixture.js";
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
  getEvents,
} from "../helpers/testUtils.js";

/**
 * Deity boons across categories.
 *
 * One deity gifts one recipient on successive days until the DeityBoonIssued
 * events cover two boon categories.
 *
 * Each deity has three daily slots and a lifetime cap of ten gifts per recipient.
 * Deity boons expire on day change.
 */
describe("Multi-category deity boon issuance", function () {
  this.timeout(600_000); // the issuance scan completes up to 60 real logical days

  after(function () {
    restoreAddresses();
  });

  // Boon type constants (from DeityBoonViewer / LootboxModule)
  const COINFLIP_TYPES = [1, 2, 3];
  const PURCHASE_TYPES = [7, 8, 9];
  const ACTIVITY_TYPES = [17, 18, 19];
  const LOOTBOX_TYPES = [5, 6, 22];

  function boonCategory(type) {
    const t = Number(type);
    if (COINFLIP_TYPES.includes(t)) return "coinflip";
    if (PURCHASE_TYPES.includes(t)) return "purchase";
    if ([13, 14, 15].includes(t)) return "decimator";
    if ([16, 23, 24].includes(t)) return "whale";
    if (ACTIVITY_TYPES.includes(t)) return "activity";
    if (LOOTBOX_TYPES.includes(t)) return "lootbox";
    if ([25, 26, 27].includes(t)) return "deitypass";
    if ([29, 30, 31].includes(t)) return "lazypass";
    if (t === 28) return "whalepass";
    return "other";
  }

  // =========================================================================
  // Tests
  // =========================================================================

  it("DeityBoonIssued events span at least 2 categories for same player", async function () {
    const { game, deployer, alice, bob, mockVRF } =
      await loadFixture(deployFullProtocol);

    await game
      .connect(alice)
      .purchaseDeityPass(0, 4, hre.ethers.ZeroHash, { value: eth(24) });

    const Viewer = await hre.ethers.getContractFactory("DeityBoonViewer");
    const viewer = await Viewer.deploy();

    const categories = new Set();

    // Issue deity boons across consecutive days, collecting categories
    for (
      let dayOffset = 0;
      dayOffset < 60 && categories.size < 2;
      dayOffset++
    ) {
      await completeLogicalDay(
        game,
        deployer,
        mockVRF,
        BigInt(10000 + dayOffset)
      );

      const [slots] = await viewer.deityBoonSlots(game.target, alice.address);
      for (let slot = 0; slot < 3; slot++) {
        const cat = boonCategory(slots[slot]);
        if (cat === "other" || cat === "whalepass") continue;
        const tx = await game
          .connect(alice)
          .giveBoon(await game.walletIdOf_g3120(alice.address), await giveWalletId(game, bob.address), slot);
        const events = await getEvents(tx, game, "DeityBoonIssued");
        expect(events.length).to.equal(1);
        categories.add(boonCategory(events[0].args.boonType));
        break;
      }
    }

    expect(categories.size).to.be.gte(
      2,
      `Expected 2+ categories, got: ${[...categories].join(", ")}`
    );
  });
});
