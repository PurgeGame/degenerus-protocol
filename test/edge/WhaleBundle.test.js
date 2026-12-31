import { completeLogicalDay, seedLogicalDay } from "../helpers/logicalDayFixture.js";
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
  advanceTime,
  getEvents,
  errorAbi,
} from "../helpers/testUtils.js";

/**
 * WhaleBundle edge-case tests.
 *
 * Covers 100-level whale bundles, 10-level lazy passes, and deity passes.
 */
describe("WhaleBundle", function () {
  after(function () {
    restoreAddresses();
  });

  const WHALE_BOON_10 = 16;
  const WHALE_BOON_20 = 23;
  const WHALE_BOON_35 = 24;

  function whaleDiscountBps(boonType) {
    const boon = Number(boonType);
    if (boon === WHALE_BOON_35) return 3500n;
    if (boon === WHALE_BOON_20) return 2000n;
    if (boon === WHALE_BOON_10) return 1000n;
    return 0n;
  }

  /**
   * Settle RNG each day and scan the deity's three slots for a boon that
   * `discountBpsOf` recognizes. Once found, issue it to `recipient` and
   * return the discount bps.
   *
   * IMPORTANT: deityBoonSlots on the lootbox module cannot be called
   * directly — it reads from the module's own (empty) storage, producing
   * a different RNG seed than the game proxy.  We use DeityBoonViewer,
   * which reads game.deityBoonData() for the correct daily seed.
   *
   * Each iteration settles one day of RNG so giveBoon can work
   * and the slot query returns the correct types.  After the boon is
   * issued, the caller should immediately make the purchase on the
   * same day (deity-sourced boons expire on day change).
   */
  async function issuePassBoonForRecipient(
    game,
    deity,
    recipient,
    deployer,
    mockVRF,
    discountBpsOf,
    seedBase
  ) {
    const Viewer = await hre.ethers.getContractFactory("DeityBoonViewer");
    const viewer = await Viewer.deploy();

    for (let dayOffset = 0; dayOffset < 180; dayOffset++) {
      await completeLogicalDay(game, deployer, mockVRF, BigInt(seedBase + dayOffset));

      const [slots] = await viewer.deityBoonSlots(game.target, deity.address);
      for (let slot = 0; slot < 3; slot++) {
        const discountBps = discountBpsOf(slots[slot]);
        if (discountBps == 0n) continue;
        await game
          .connect(deity)
          .giveBoon(await game.walletIdOf_g3120(deity.address), await giveWalletId(game, recipient.address), slot);
        return discountBps;
      }
    }
    throw new Error("No pass boon slot found in search window");
  }

  // =========================================================================
  // 1. 100-Level Whale Bundle
  // =========================================================================

  describe("100-level whale bundle", function () {
    it("purchase at level 0 with insufficient ETH reverts", async function () {
      const { game, alice } = await loadFixture(deployFullProtocol);

      await expect(
        game
          .connect(alice)
          .purchaseWhalePass(0, 1, hre.ethers.ZeroHash, { value: eth(2.3) })
      ).to.be.revertedWithCustomError(errorAbi("Insolvent()"), "Insolvent");
    });

    it("purchase multiple bundles (qty=3) costs 3 * 2.4 = 7.2 ETH", async function () {
      const { game, alice } = await loadFixture(deployFullProtocol);

      const tx = await game
        .connect(alice)
        .purchaseWhalePass(0, 3, hre.ethers.ZeroHash, { value: eth(7.2) });
      const receipt = await tx.wait();
      expect(receipt.status).to.equal(1);
      // Overpayment is accepted and credited to the payer's afking: no spill proves the
      // purchase charged exactly the value sent, not merely at most that.
      expect(await game.afkingFundingOf(alice.address)).to.equal(0n, "charged exactly the quoted price");
    });

    it("quantity = 0 reverts", async function () {
      const { game, alice } = await loadFixture(deployFullProtocol);

      await expect(
        game
          .connect(alice)
          .purchaseWhalePass(0, 0, hre.ethers.ZeroHash, { value: eth(0) })
      ).to.be.revertedWithCustomError(errorAbi("InvalidQuantity()"), "InvalidQuantity");
    });

    it("quantity > 1,000 reverts", async function () {
      const { game, alice } = await loadFixture(deployFullProtocol);

      await expect(
        game
          .connect(alice)
          .purchaseWhalePass(0, 1001, hre.ethers.ZeroHash, { value: eth(2402.4) })
      ).to.be.revertedWithCustomError(errorAbi("InvalidQuantity()"), "InvalidQuantity");
    });

    it("quantity = 100 at level 0 succeeds", async function () {
      const { game, alice } = await loadFixture(deployFullProtocol);

      const tx = await game
        .connect(alice)
        .purchaseWhalePass(0, 100, hre.ethers.ZeroHash, { value: eth(240) });
      const receipt = await tx.wait();
      expect(receipt.status).to.equal(1);
    });

    it("quantity = 1,000 at level 0 succeeds (max bundle, 100 boxes of 2.4 ETH)", async function () {
      const { game, alice, whaleModule } = await loadFixture(deployFullProtocol);

      const tx = await game
        .connect(alice)
        .purchaseWhalePass(0, 1000, hre.ethers.ZeroHash, { value: eth(2400) });
      const events = await getEvents(tx, whaleModule, "LootBoxBuy");
      expect(events.length).to.equal(2, "100 boxes are two entries of 50");
      expect(events[0].args.amount + events[1].args.amount).to.equal(eth(240), "the funded 10% is announced unfloored");
      expect(await game.afkingFundingOf(alice.address)).to.equal(0n, "charged exactly the quoted price");
    });

    it("overpay is accepted and the excess is credited to the payer's afking", async function () {
      const { game, alice } = await loadFixture(deployFullProtocol);

      // Overpay no longer reverts: msg.value above the price routes the excess to
      // the payer's afking funding (whale module: _creditAfkingValue(msg.sender,
      // msg.value - freshPaid)). Pass costs 2.4 ETH at level 0; pay 3 ETH.
      const before = await game.afkingFundingOf(alice.address);
      await expect(
        game
          .connect(alice)
          .purchaseWhalePass(0, 1, hre.ethers.ZeroHash, { value: eth(3) })
      ).to.not.be.reverted;
      const after_ = await game.afkingFundingOf(alice.address);
      expect(after_ - before).to.equal(eth(0.6));
    });

    it("purchase at level 0 with exact ETH emits LootBoxBuy", async function () {
      const { game, alice, whaleModule } = await loadFixture(
        deployFullProtocol
      );

      const tx = await game
        .connect(alice)
        .purchaseWhalePass(0, 1, hre.ethers.ZeroHash, { value: eth(2.4) });
      const events = await getEvents(tx, whaleModule, "LootBoxBuy");
      expect(events.length).to.be.gte(1);
      expect(events[0].args.buyer).to.equal(await game.walletIdOf_g3120(alice.address));
    });
  });

  // =========================================================================
  // 2. Whale boon expiry
  // =========================================================================

  describe("whale boon expiry", function () {
    it("whale boon expires after five logical-day advances", async function () {
      const { game, coinflip, deployer, alice, bob, mockVRF } =
        await loadFixture(deployFullProtocol);

      // Alice needs deity status to issue boons.
      await game
        .connect(alice)
        .purchaseDeityPass(0, 4, hre.ethers.ZeroHash, { value: eth(24) });

      // Settle RNG each day while scanning Alice's slots for a whale boon,
      // then issue it to Bob. A deity boon lasts only the day it is granted.
      const discountBps = await issuePassBoonForRecipient(
        game,
        alice,
        bob,
        deployer,
        mockVRF,
        whaleDiscountBps,
        2000
      );

      // Seed five additional completed logical days in this pricing unit fixture.
      await advanceTime(5 * 86400);
      await seedLogicalDay(game, (await game.currentDayView_g542950()) + 5n, coinflip);

      // The logical boon window has expired, so the FULL early price (2.4 ETH) is
      // required and no discount applies. Paying the would-be discounted early
      // price underpays; bob holds no claimable to settle the shortfall, so the
      // purchase reverts — proving the expired boon grants no discount.
      const discountedEarly = (eth(2.4) * (10_000n - discountBps)) / 10_000n;
      await expect(
        game
          .connect(bob)
          .purchaseWhalePass(0, 1, hre.ethers.ZeroHash, { value: discountedEarly })
      ).to.be.revertedWithCustomError(errorAbi("Insolvent()"), "Insolvent");
    });
  });

  // =========================================================================
  // 3. 10-Level Lazy Pass
  // =========================================================================

  describe("10-level lazy pass", function () {
    it("purchase at level 0 with wrong ETH reverts", async function () {
      const { game, alice } = await loadFixture(deployFullProtocol);

      await expect(
        game
          .connect(alice)
          .purchaseLazyPass(0, hre.ethers.ZeroHash, { value: eth(0.2) })
      ).to.be.revertedWithCustomError(errorAbi("Insolvent()"), "Insolvent");
    });

    it("lazy pass blocked if player has deity pass", async function () {
      const { game, alice } = await loadFixture(deployFullProtocol);

      // Buy deity pass first
      await game
        .connect(alice)
        .purchaseDeityPass(0, 4, hre.ethers.ZeroHash, { value: eth(24) });

      // Lazy pass should revert (deityPassCount != 0)
      await expect(
        game
          .connect(alice)
          .purchaseLazyPass(0, hre.ethers.ZeroHash, { value: eth(0.24) })
      ).to.be.revertedWithCustomError(errorAbi("DeityPassConflict()"), "DeityPassConflict");
    });

    it("lazy pass blocked with active freeze > currentLevel + 7", async function () {
      const { game, alice } = await loadFixture(deployFullProtocol);

      // Buy whale bundle first (extends freeze by 100 levels)
      await game
        .connect(alice)
        .purchaseWhalePass(0, 1, hre.ethers.ZeroHash, { value: eth(2.4) });

      // Now lazy pass should revert (frozenUntilLevel > level + 7)
      await expect(
        game
          .connect(alice)
          .purchaseLazyPass(0, hre.ethers.ZeroHash, { value: eth(0.24) })
      ).to.be.revertedWithCustomError(errorAbi("PassNotExpired()"), "PassNotExpired");
    });

    it("lazy pass emits LootBoxBuy", async function () {
      const { game, alice, whaleModule } = await loadFixture(
        deployFullProtocol
      );

      const tx = await game
        .connect(alice)
        .purchaseLazyPass(0, hre.ethers.ZeroHash, { value: eth(0.24) });
      const events = await getEvents(tx, whaleModule, "LootBoxBuy");
      expect(events.length).to.be.gte(1);
    });
  });

  // =========================================================================
  // 4. Deity Pass
  // =========================================================================

  describe("deity pass", function () {
    it("duplicate symbol reverts", async function () {
      const { game, alice, bob } = await loadFixture(deployFullProtocol);

      await game
        .connect(alice)
        .purchaseDeityPass(0, 4, hre.ethers.ZeroHash, { value: eth(24) });

      // Same symbol (4) should revert
      await expect(
        game.connect(bob).purchaseDeityPass(0, 4, hre.ethers.ZeroHash, { value: eth(25) })
      ).to.be.revertedWithCustomError(errorAbi("SymbolTaken()"), "SymbolTaken");
    });

    it("same buyer purchasing twice reverts", async function () {
      const { game, alice } = await loadFixture(deployFullProtocol);

      await game
        .connect(alice)
        .purchaseDeityPass(0, 4, hre.ethers.ZeroHash, { value: eth(24) });

      await expect(
        game
          .connect(alice)
          .purchaseDeityPass(0, 1, hre.ethers.ZeroHash, { value: eth(25) })
      ).to.be.revertedWithCustomError(errorAbi("AlreadyOwnsDeityPass()"), "AlreadyOwnsDeityPass");
    });

    it("invalid symbol (32+) reverts", async function () {
      const { game, alice } = await loadFixture(deployFullProtocol);

      await expect(
        game
          .connect(alice)
          .purchaseDeityPass(0, 32, hre.ethers.ZeroHash, { value: eth(24) })
      ).to.be.revertedWithCustomError(errorAbi("InvalidSymbol()"), "InvalidSymbol");
    });

    it("wrong ETH amount reverts", async function () {
      const { game, alice } = await loadFixture(deployFullProtocol);

      await expect(
        game
          .connect(alice)
          .purchaseDeityPass(0, 4, hre.ethers.ZeroHash, { value: eth(23) })
      ).to.be.revertedWithCustomError(errorAbi("Insolvent()"), "Insolvent");
    });

    it("symbol 23 can be bought", async function () {
      const { game, deployer, alice } = await loadFixture(deployFullProtocol);

      // Price for first pass = 24 ETH
      const tx = await game
        .connect(alice)
        .purchaseDeityPass(0, 23, hre.ethers.ZeroHash, { value: eth(24) });
      expect((await tx.wait()).status).to.equal(1);
    });
  });

  // =========================================================================
  // 4b. Deity pass affiliate code
  // =========================================================================

  describe("deity pass affiliate code", function () {
    function toBytes32(str) {
      return hre.ethers.encodeBytes32String(str);
    }

    it("binds a first-time buyer's referrer from the supplied code", async function () {
      const { game, affiliate, alice, bob } = await loadFixture(
        deployFullProtocol
      );
      const code = toBytes32("DEITYAFF1");
      await affiliate.connect(alice).createAffiliateCode(code, 0);

      // Bob has never bought anything, so his referrer is unset and getReferrer
      // falls back to the VAULT until the deity purchase binds the code.
      await game
        .connect(bob)
        .purchaseDeityPass(0, 4, code, { value: eth(24) });

      expect(await affiliate.getReferrer(bob.address)).to.equal(alice.address);
    });

    it("routes the conferred whale pass to the coded affiliate, not the VAULT", async function () {
      const { game, affiliate, vault, alice, bob } = await loadFixture(
        deployFullProtocol
      );
      const code = toBytes32("DEITYAFF2");
      await affiliate.connect(alice).createAffiliateCode(code, 0);

      const tx = await game
        .connect(bob)
        .purchaseDeityPass(0, 4, code, { value: eth(24) });

      // The deity purchase confers a 100-level whale pass on the buyer's affiliate;
      // _applyWhalePassStats emits PassActivated for whoever receives it.
      const activated = await getEvents(tx, game, "PassActivated");
      const recipients = activated.map((e) => e.args.player);
      expect(recipients).to.include(await game.walletIdOf_g3120(alice.address));
      expect(recipients).to.not.include(await game.walletIdOf_g3120(await vault.getAddress()));
    });

    it("pays NO affiliate commission — the code only binds the referrer", async function () {
      const { game, affiliate, alice, bob } = await loadFixture(
        deployFullProtocol
      );
      const code = toBytes32("DEITYAFF3");
      await affiliate.connect(alice).createAffiliateCode(code, 0);

      await game
        .connect(bob)
        .purchaseDeityPass(0, 4, code, { value: eth(24) });

      // The conferred whale pass is the affiliate's compensation on this path; the
      // pass must not also mint a FLIP commission, so nothing scores at level + 1.
      expect(await affiliate.totalAffiliateScore(1)).to.equal(0n);
    });

    it("falls back to the VAULT when no code is supplied and none is stored", async function () {
      const { game, affiliate, vault, bob } = await loadFixture(
        deployFullProtocol
      );

      await game
        .connect(bob)
        .purchaseDeityPass(0, 4, hre.ethers.ZeroHash, {
          value: eth(24),
        });

      expect(await affiliate.getReferrer(bob.address)).to.equal(
        await vault.getAddress()
      );
    });

    it("a blank code leaves the buyer free to bind a referrer later", async function () {
      const { game, affiliate, alice, bob } = await loadFixture(
        deployFullProtocol
      );
      const code = toBytes32("DEITYAFF4");
      await affiliate.connect(alice).createAffiliateCode(code, 0);

      // A blank code must not be forwarded to payAffiliate: that would store the
      // REF_CODE_LOCKED sentinel and strand the buyer on the VAULT permanently.
      await game
        .connect(bob)
        .purchaseDeityPass(0, 4, hre.ethers.ZeroHash, {
          value: eth(24),
        });

      await expect(affiliate.connect(bob).referPlayer(code)).to.not.be.reverted;
      expect(await affiliate.getReferrer(bob.address)).to.equal(alice.address);
    });
  });

  // =========================================================================
  // 5. Independent buyers
  // =========================================================================

  describe("independent buyers", function () {
    it("different players can each buy whale bundles independently", async function () {
      const { game, alice, bob, carol, whaleModule } = await loadFixture(
        deployFullProtocol
      );

      // Each purchase is priced and credited to its own buyer, whatever the others bought.
      for (const [buyer, quantity, value] of [
        [alice, 1n, eth(2.4)],
        [bob, 2n, eth(4.8)],
        [carol, 1n, eth(2.4)],
      ]) {
        const tx = await game
          .connect(buyer)
          .purchaseWhalePass(0, quantity, hre.ethers.ZeroHash, { value });
        const events = await getEvents(tx, whaleModule, "WhalePassPurchased");
        expect(events.length).to.equal(1);
        expect(events[0].args.buyer).to.equal(await game.walletIdOf_g3120(buyer.address));
        expect(events[0].args.quantity).to.equal(quantity);
        expect(events[0].args.weiIn).to.equal(value);
        expect(await game.afkingFundingOf(buyer.address)).to.equal(0n, "no overpayment");
      }
    });
  });

  // =========================================================================
  // 6. Whale + lazy pass interaction
  // =========================================================================

  describe("whale and lazy pass interaction", function () {
    it("can buy lazy pass first, then whale bundle", async function () {
      const { game, alice } = await loadFixture(deployFullProtocol);

      await game
        .connect(alice)
        .purchaseLazyPass(0, hre.ethers.ZeroHash, { value: eth(0.24) });

      // Whale bundle should still work
      const tx = await game
        .connect(alice)
        .purchaseWhalePass(0, 1, hre.ethers.ZeroHash, { value: eth(2.4) });
      expect((await tx.wait()).status).to.equal(1);
    });
  });

  // =========================================================================
  // 7. Lazy pass discount boons (tiered 10/25/50%)
  // =========================================================================

  const LAZY_BOON_10 = 29;
  const LAZY_BOON_25 = 30;
  const LAZY_BOON_50 = 31;

  function lazyDiscountBps(boonType) {
    const boon = Number(boonType);
    if (boon === LAZY_BOON_50) return 5000n;
    if (boon === LAZY_BOON_25) return 2500n;
    if (boon === LAZY_BOON_10) return 1000n;
    return 0n;
  }

  describe("lazy pass discount boons", function () {
    this.timeout(120_000);

    it("discounted lazy pass at level 0 costs less than 0.24 ETH", async function () {
      const { game, coinflip, deployer, alice, bob, mockVRF } =
        await loadFixture(deployFullProtocol);

      // Alice needs deity status to issue boons
      await game
        .connect(alice)
        .purchaseDeityPass(0, 4, hre.ethers.ZeroHash, { value: eth(24) });

      const discountBps = await issuePassBoonForRecipient(
        game,
        alice,
        bob,
        deployer,
        mockVRF,
        lazyDiscountBps,
        1000
      );

      // Discounted price = 0.24 ETH * (10000 - discountBps) / 10000
      const discountedPrice =
        (eth(0.24) * (10_000n - discountBps)) / 10_000n;

      const tx = await game
        .connect(bob)
        .purchaseLazyPass(0, hre.ethers.ZeroHash, { value: discountedPrice });
      expect((await tx.wait()).status).to.equal(1);
      expect(await game.afkingFundingOf(bob.address)).to.equal(0n, "charged exactly the quoted price");
    });

    it("full-price lazy pass with a discount boon active credits the excess to afking", async function () {
      const { game, coinflip, deployer, alice, bob, mockVRF } =
        await loadFixture(deployFullProtocol);

      await game
        .connect(alice)
        .purchaseDeityPass(0, 4, hre.ethers.ZeroHash, { value: eth(24) });

      await issuePassBoonForRecipient(
        game,
        alice,
        bob,
        deployer,
        mockVRF,
        lazyDiscountBps,
        1000
      );

      // With a discount boon active the price is below 0.24 ETH; paying the full
      // 0.24 overpays. Overpay no longer reverts — the excess is credited to the
      // payer's afking funding. (The boon is still consumed at the discounted
      // price; the surplus is the buyer's own afking balance, not an exploit.)
      const before = await game.afkingFundingOf(bob.address);
      await expect(
        game
          .connect(bob)
          .purchaseLazyPass(0, hre.ethers.ZeroHash, { value: eth(0.24) })
      ).to.not.be.reverted;
      const after_ = await game.afkingFundingOf(bob.address);
      expect(after_).to.be.gt(before, "lazy-pass overpay excess must credit afking");
    });

    it("expired boon requires full price", async function () {
      const { game, coinflip, deployer, alice, bob, mockVRF } =
        await loadFixture(deployFullProtocol);

      await game
        .connect(alice)
        .purchaseDeityPass(0, 4, hre.ethers.ZeroHash, { value: eth(24) });

      const discountBps = await issuePassBoonForRecipient(
        game,
        alice,
        bob,
        deployer,
        mockVRF,
        lazyDiscountBps,
        1000
      );

      // Advance past the boon's day
      await advanceTime(5 * 86400);
      await seedLogicalDay(game, (await game.currentDayView_g542950()) + 5n, coinflip);

      // Discounted price should revert (boon expired)
      const discountedPrice =
        (eth(0.24) * (10_000n - discountBps)) / 10_000n;
      await expect(
        game
          .connect(bob)
          .purchaseLazyPass(0, hre.ethers.ZeroHash, { value: discountedPrice })
      ).to.be.revertedWithCustomError(errorAbi("Insolvent()"), "Insolvent");

      // Full price should work
      const tx = await game
        .connect(bob)
        .purchaseLazyPass(0, hre.ethers.ZeroHash, { value: eth(0.24) });
      expect((await tx.wait()).status).to.equal(1);
    });
  });

  // =========================================================================
  // 8. Deity pass pricing formula verification
  // =========================================================================

  describe("deity pass pricing formula", function () {
    it("prices follow 24 + T(n) formula for n=0,1,2,3", async function () {
      const { game, alice, bob, carol, dan, whaleModule } = await loadFixture(
        deployFullProtocol
      );

      // Overpayment is accepted (the excess goes to the payer's afking), so a purchase that
      // succeeds does not by itself prove the price: read the charged price off the event.
      // n=0: 24 + 0 = 24, n=1: 24 + 1 = 25, n=2: 24 + 3 = 27, n=3: 24 + 6 = 30
      for (const [buyer, symbol, price] of [
        [alice, 4, eth(24)],
        [bob, 1, eth(25)],
        [carol, 2, eth(27)],
        [dan, 3, eth(30)],
      ]) {
        const tx = await game
          .connect(buyer)
          .purchaseDeityPass(0, symbol, hre.ethers.ZeroHash, { value: price });
        const events = await getEvents(tx, whaleModule, "DeityPassPurchased");
        expect(events.length).to.equal(1);
        expect(events[0].args.price).to.equal(price, `deity pass at symbol ${symbol}`);
        expect(await game.afkingFundingOf(buyer.address)).to.equal(0n, "no overpayment");
      }
    });
  });
});
