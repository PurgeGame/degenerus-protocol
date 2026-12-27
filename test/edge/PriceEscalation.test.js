import { expect } from "chai";
import hre from "hardhat";
import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import {
  deployFullProtocol,
  restoreAddresses,
} from "../helpers/deployFixture.js";
import {
  eth,
  ZERO_BYTES32,
  errorAbi,
} from "../helpers/testUtils.js";
import { buyFullTickets } from "../helpers/jackpotDrive.js";

const MintPaymentKind = { DirectEth: 0, Claimable: 1, Combined: 2 };

/**
 * PriceEscalation edge-case tests.
 *
 * Verifies the tiered pricing system from PriceLookupLib.
 *
 * Ticket pricing formula:
 *   costWei = (priceWei * ticketQuantity) / (4 * TICKET_SCALE)
 *   TICKET_SCALE = 100
 *
 * So to spend exactly `priceWei` (one "full ticket"):
 *   ticketQuantity = 400   (400 / (4 * 100) = 1x multiplier)
 *
 * purchaseInfo_g1027() returns: (lvl, inJackpotPhase, lastPurchaseDay_, rngLocked_, priceWei)
 */
describe("PriceEscalation", function () {
  after(function () {
    restoreAddresses();
  });

  // =========================================================================
  // 1. Initial price at level 0
  // =========================================================================

  describe("initial price at level 0", function () {
    it("purchase 1 full ticket for 0.01 ETH succeeds", async function () {
      const { game, alice } = await loadFixture(deployFullProtocol);

      const tx = await buyFullTickets(game, alice, 1, 0.01);
      expect((await tx.wait()).status).to.equal(1);
      // Overpayment is accepted and credited to the payer's afking, so success alone
      // proves only price <= value; no spill proves the price is exactly the value.
      expect(await game.afkingFundingOf(alice.address)).to.equal(0n, "charged exactly the quoted price");
    });

    it("underpaying for 1 full ticket reverts", async function () {
      const { game, alice } = await loadFixture(deployFullProtocol);

      // 1 full ticket = quantity 400, costs 0.01 ETH, underpay with 0.009
      await expect(buyFullTickets(game, alice, 1, 0.009)).to.be.revertedWithCustomError(errorAbi("Insolvent()"), "Insolvent");
    });
  });

  // =========================================================================
  // 2. Multi-ticket purchase pricing
  // =========================================================================

  describe("multi-ticket purchases at level 0", function () {
    it("5 full tickets cost 0.05 ETH", async function () {
      const { game, alice } = await loadFixture(deployFullProtocol);

      const tx = await buyFullTickets(game, alice, 5, 0.05);
      expect((await tx.wait()).status).to.equal(1);
      expect(await game.afkingFundingOf(alice.address)).to.equal(0n, "charged exactly the quoted price");
    });

    it("100 full tickets cost 1.0 ETH", async function () {
      const { game, alice } = await loadFixture(deployFullProtocol);

      const tx = await buyFullTickets(game, alice, 100, 1);
      expect((await tx.wait()).status).to.equal(1);
      expect(await game.afkingFundingOf(alice.address)).to.equal(0n, "charged exactly the quoted price");
    });
  });

  // =========================================================================
  // 3. Fractional ticket pricing
  // =========================================================================

  describe("fractional ticket pricing", function () {
    it("quarter ticket (qty=100) costs 0.0025 ETH at level 0", async function () {
      const { game, alice } = await loadFixture(deployFullProtocol);

      // qty=100 → costWei = (0.01 * 100) / 400 = 0.0025 ETH
      const tx = await game
        .connect(alice)
        .purchaseOrderFor(0, 100n, 0n, ZERO_BYTES32, MintPaymentKind.DirectEth,false,  {
          value: eth(0.0025),
        });
      expect((await tx.wait()).status).to.equal(1);
      expect(await game.afkingFundingOf(alice.address)).to.equal(0n, "charged exactly the quoted price");
    });

    it("zero quantity with zero ETH reverts (totalCost == 0)", async function () {
      const { game, alice } = await loadFixture(deployFullProtocol);

      // totalCost = ticketCost(0) + lootBoxAmount(0) = 0 → revert E()
      await expect(
        game
          .connect(alice)
          .purchaseOrderFor(0, 0n, 0n, ZERO_BYTES32, MintPaymentKind.DirectEth,false,  {
            value: 0n,
          })
      ).to.be.revertedWithCustomError(errorAbi("E()"), "E");
    });
  });
});
