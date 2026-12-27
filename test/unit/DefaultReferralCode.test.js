import { expect } from "chai";
import hre from "hardhat";
import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import {
  deployFullProtocol,
  restoreAddresses,
} from "../helpers/deployFixture.js";
import { flip, ZERO_ADDRESS, ZERO_BYTES32 } from "../helpers/testUtils.js";
import {
  toBytes32,
  payAffiliateAsGame,
  payAffiliateAsGameStatic,
} from "../helpers/affiliateCalls.js";

/*
 * Default Referral Code Tests
 * ===========================
 * Every address has an implicit affiliate code: bytes32(uint256(uint160(addr))).
 * No createAffiliateCode tx required. Custom codes still work as before.
 */

/** Compute the default affiliate code for an address (mirrors contract logic). */
function defaultCodeFor(address) {
  return hre.ethers.zeroPadValue(address, 32);
}

describe("Default Referral Codes", function () {
  after(() => restoreAddresses());

  describe("defaultCode view", function () {
    it("returns bytes32(uint256(uint160(addr))) for any address", async function () {
      const { affiliate, alice } = await loadFixture(deployFullProtocol);
      const expected = defaultCodeFor(alice.address);
      expect(await affiliate.defaultCode(alice.address)).to.equal(expected);
    });

    it("returns zero bytes32 for address(0)", async function () {
      const { affiliate } = await loadFixture(deployFullProtocol);
      expect(await affiliate.defaultCode(ZERO_ADDRESS)).to.equal(ZERO_BYTES32);
    });
  });

  describe("createAffiliateCode collision guard", function () {
    it("rejects a code in the address-derived range", async function () {
      const { affiliate, alice } = await loadFixture(deployFullProtocol);
      const addrCode = defaultCodeFor(alice.address);
      await expect(
        affiliate.connect(alice).createAffiliateCode(addrCode, 0)
      ).to.be.revertedWithCustomError(affiliate, "InvalidCode");
    });

    it("rejects any code where top 12 bytes are zero", async function () {
      const { affiliate, alice } = await loadFixture(deployFullProtocol);
      // Arbitrary value within uint160 range (not an actual address)
      const lowCode = "0x" + "0".repeat(24) + "ff".repeat(20);
      await expect(
        affiliate.connect(alice).createAffiliateCode(lowCode, 0)
      ).to.be.revertedWithCustomError(affiliate, "InvalidCode");
    });
  });

  describe("referPlayer with default codes", function () {
    it("reverts on default code for address(0)", async function () {
      const { affiliate, alice } = await loadFixture(deployFullProtocol);
      // defaultCodeFor(address(0)) == ZERO_BYTES32 => resolves to address(0) => invalid
      await expect(
        affiliate.connect(alice).referPlayer(ZERO_BYTES32)
      ).to.be.revertedWithCustomError(affiliate, "UnknownCode");
    });

    it("locks referral — cannot change after setting via default code", async function () {
      const { affiliate, alice, bob, carol } = await loadFixture(deployFullProtocol);
      const codeAlice = defaultCodeFor(alice.address);
      const codeCarol = defaultCodeFor(carol.address);
      await affiliate.connect(bob).referPlayer(codeAlice);
      await expect(
        affiliate.connect(bob).referPlayer(codeCarol)
      ).to.be.revertedWithCustomError(affiliate, "AlreadyReferred");
    });
  });

  describe("payAffiliate with default codes", function () {
    it("resolves default code on first purchase and stores it", async function () {
      const { affiliate, game, coin, alice, bob } = await loadFixture(deployFullProtocol);
      const code = defaultCodeFor(alice.address);

      // First purchase by bob with alice's default code
      await payAffiliateAsGame(
        game, affiliate, flip(1000), code, bob.address, 1, true
      );

      // Bob's referrer should now be alice
      expect(await affiliate.getReferrer(bob.address)).to.equal(alice.address);
    });

    it("subsequent purchases recall the stored default code", async function () {
      const { affiliate, game, coin, alice, bob } = await loadFixture(deployFullProtocol);
      const code = defaultCodeFor(alice.address);

      // First purchase stores the code
      await payAffiliateAsGame(
        game, affiliate, flip(1000), code, bob.address, 1, true
      );

      // Second purchase with no code — should still use alice's default code
      await payAffiliateAsGame(
        game, affiliate, flip(1000), ZERO_BYTES32, bob.address, 1, true
      );

      // Both purchases book to alice: 25% of 1000 each
      const score = await affiliate.affiliateScore(1, await game.walletIdOf_g3120(alice.address));
      expect(score).to.equal(flip(500));
    });

    it("tracks affiliate score for default code affiliates", async function () {
      const { affiliate, game, coin, alice, bob } = await loadFixture(deployFullProtocol);
      const code = defaultCodeFor(alice.address);

      await payAffiliateAsGame(
        game, affiliate, flip(1000), code, bob.address, 1, true
      );

      // Fresh ETH L1 => 25% => 250 whole FLIP
      expect(await affiliate.affiliateScore(1, await game.walletIdOf_g3120(alice.address))).to.equal(flip(250));
    });

    it("self-referral via default code locks to VAULT", async function () {
      const { affiliate, game, coin, alice, vault } = await loadFixture(deployFullProtocol);
      const selfCode = defaultCodeFor(alice.address);

      // Alice tries to use her own default code
      await payAffiliateAsGame(
        game, affiliate, flip(1000), selfCode, alice.address, 1, true
      );

      // Should be locked to VAULT
      expect(await affiliate.getReferrer(alice.address)).to.equal(
        await vault.getAddress()
      );
    });
  });

  describe("Upline chains with default codes", function () {
    it("default code affiliate has upline from their own referral", async function () {
      const { affiliate, alice, bob, carol } = await loadFixture(deployFullProtocol);

      // Set up chain: carol referred by alice (custom code), bob referred by carol (default code)
      const aliceCustom = toBytes32("ACHAIN");
      await affiliate.connect(alice).createAffiliateCode(aliceCustom, 0);
      await affiliate.connect(carol).referPlayer(aliceCustom);

      const carolDefault = defaultCodeFor(carol.address);
      await affiliate.connect(bob).referPlayer(carolDefault);

      // Verify chain: bob -> carol -> alice
      expect(await affiliate.getReferrer(bob.address)).to.equal(carol.address);
      expect(await affiliate.getReferrer(carol.address)).to.equal(alice.address);
    });
  });

  describe("Custom and default code coexistence", function () {
    it("default code gives 0 kickback vs custom code with kickback", async function () {
      const { affiliate, game, coin, alice, bob, carol } = await loadFixture(deployFullProtocol);

      // Custom code with 25% kickback
      const customCode = toBytes32("KICK25");
      await affiliate.connect(alice).createAffiliateCode(customCode, 25);

      const defaultCode = defaultCodeFor(alice.address);

      // Bob uses custom code
      const customKickback = await payAffiliateAsGameStatic(
        game, affiliate, flip(1000), customCode, bob.address, 1, true
      );

      // Carol uses default code
      const defaultKickback = await payAffiliateAsGameStatic(
        game, affiliate, flip(1000), defaultCode, carol.address, 1, true
      );

      expect(customKickback).to.be.gt(0n);
      expect(defaultKickback).to.equal(0n);
    });
  });

  describe("Edge cases", function () {
    it("bytes32(1) is rejected by referPlayer and locks the buyer to the vault on the purchase path", async function () {
      // The supplied code 1 is invalid and address(1) is never registered.
      const { affiliate, game, alice, bob, vault } = await loadFixture(deployFullProtocol);
      const code = "0x0000000000000000000000000000000000000000000000000000000000000001";
      await expect(affiliate.connect(alice).referPlayer(code))
        .to.be.revertedWithCustomError(affiliate, "UnknownCode");
      expect(await affiliate.getReferrer(alice.address)).to.equal(await vault.getAddress());

      await payAffiliateAsGame(
        game, affiliate, flip(1000), code, bob.address, 1, true
      );
      expect(await affiliate.getReferrer(bob.address)).to.equal(await vault.getAddress());
      expect(await game.walletIdOf_g3120("0x0000000000000000000000000000000000000001")).to.equal(0n);
    });

    it("payAffiliate with unregistered high-byte code locks to VAULT", async function () {
      const { affiliate, game, coin, alice, vault } = await loadFixture(deployFullProtocol);
      const fakeCode = toBytes32("BOGUS");

      await payAffiliateAsGame(
        game, affiliate, flip(1000), fakeCode, alice.address, 1, true
      );

      expect(await affiliate.getReferrer(alice.address)).to.equal(
        await vault.getAddress()
      );
    });
  });
});
