import { expect } from "chai";
import hre from "hardhat";
import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import {
  deployFullProtocol,
  restoreAddresses,
} from "../helpers/deployFixture.js";
import {
  flip,
  ZERO_ADDRESS,
} from "../helpers/testUtils.js";
import {
  impersonate,
  stopImpersonating as stopImpersonate,
} from "../helpers/charityFixture.js";

/*
 * FLIP Unit Tests
 *
 * Contract: contracts/FLIP.sol
 *
 * Architecture summary:
 *   - ERC20 "Degenerus Gambling Token" (FLIP) with 0 decimals
 *   - totalSupply and vaultAllowance both start at 0
 *   - Mints and transfers to ContractAddresses.VAULT add to vaultAllowance (no circulating
 *     balance); the vault mints from it with vaultMintTo()
 *   - GAME and COINFLIP mint; COINFLIP, GAME, PARIMUTUEL and CRAPS burn
 *
 * In the test fixture the deployer IS the ContractAddresses.CREATOR.
 * The GAME contract is f.game, VAULT is f.vault, AFFILIATE is f.affiliate,
 * COINFLIP is f.coinflip.
 */

describe("FLIP", function () {
  after(function () {
    restoreAddresses();
  });

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  async function getFixture() {
    return loadFixture(deployFullProtocol);
  }

  async function mintAsGame(coin, game, to, amount = flip(1000)) {
    const gameAddr = await game.getAddress();
    const gameSigner = await impersonate(gameAddr);
    await coin.connect(gameSigner).mintForGame_g152734(to, amount);
    await stopImpersonate(gameAddr);
  }

  // ---------------------------------------------------------------------------
  // Initial state / constructor side effects
  // ---------------------------------------------------------------------------

  describe("initial state", function () {
    it("name is 'Degenerus Gambling Token'", async function () {
      const { coin } = await getFixture();
      expect(await coin.name()).to.equal("Degenerus Gambling Token");
    });

    it("symbol is 'FLIP'", async function () {
      const { coin } = await getFixture();
      expect(await coin.symbol()).to.equal("FLIP");
    });

    it("decimals is 0", async function () {
      const { coin } = await getFixture();
      expect(await coin.decimals()).to.equal(0);
    });

    it("all user balances start at zero", async function () {
      const { coin, alice, bob, carol } = await getFixture();
      for (const user of [alice, bob, carol]) {
        expect(await coin.balanceOf(user.address)).to.equal(0n);
      }
    });

    it("all allowances start at zero", async function () {
      const { coin, alice, bob } = await getFixture();
      expect(await coin.allowance(alice.address, bob.address)).to.equal(0n);
    });
  });

  // ---------------------------------------------------------------------------
  // ERC20 — approve / allowance
  // ---------------------------------------------------------------------------

  describe("approve()", function () {
    it("sets allowance and emits Approval event", async function () {
      const { coin, alice, bob } = await getFixture();
      const tx = await coin.connect(alice).approve(bob.address, flip(500));
      await expect(tx)
        .to.emit(coin, "Approval")
        .withArgs(alice.address, bob.address, flip(500));
      expect(await coin.allowance(alice.address, bob.address)).to.equal(
        flip(500)
      );
    });

    it("can set allowance to type(uint256).max (infinite approval)", async function () {
      const { coin, alice, bob } = await getFixture();
      const max = hre.ethers.MaxUint256;
      await coin.connect(alice).approve(bob.address, max);
      expect(await coin.allowance(alice.address, bob.address)).to.equal(max);
    });

    it("can reduce allowance by calling approve again", async function () {
      const { coin, alice, bob } = await getFixture();
      await coin.connect(alice).approve(bob.address, flip(100));
      await coin.connect(alice).approve(bob.address, flip(50));
      expect(await coin.allowance(alice.address, bob.address)).to.equal(
        flip(50)
      );
    });

    it("can set allowance to 0 (effectively revoke)", async function () {
      const { coin, alice, bob } = await getFixture();
      await coin.connect(alice).approve(bob.address, flip(100));
      await coin.connect(alice).approve(bob.address, 0);
      expect(await coin.allowance(alice.address, bob.address)).to.equal(0n);
    });

    it("emits Approval even when the amount equals the current allowance", async function () {
      const { coin, alice, bob } = await getFixture();
      await coin.connect(alice).approve(bob.address, flip(100));
      // Setting the same value skips the storage write but still emits.
      const tx = await coin.connect(alice).approve(bob.address, flip(100));
      await expect(tx)
        .to.emit(coin, "Approval")
        .withArgs(alice.address, bob.address, flip(100));
    });
  });

  // ---------------------------------------------------------------------------
  // ERC20 — transfer (requires balance, so we need mintForGame_g152734 first)
  // ---------------------------------------------------------------------------

  describe("transfer()", function () {
    it("transfers tokens between two accounts and emits Transfer", async function () {
      const { coin, game, alice, bob } = await getFixture();
      await mintAsGame(coin, game, alice.address);

      const tx = await coin.connect(alice).transfer(bob.address, flip(200));
      await expect(tx)
        .to.emit(coin, "Transfer")
        .withArgs(alice.address, bob.address, flip(200));

      expect(await coin.balanceOf(alice.address)).to.equal(flip(800));
      expect(await coin.balanceOf(bob.address)).to.equal(flip(200));
    });

    it("reverts with InsufficientBalance when balance is insufficient", async function () {
      const { coin, alice, bob } = await getFixture();
      // alice has no balance
      await expect(
        coin.connect(alice).transfer(bob.address, flip(1))
      ).to.be.revertedWithCustomError(coin, "InsufficientBalance");
    });

    it("allows transferring entire balance", async function () {
      const { coin, game, alice, bob } = await getFixture();
      await mintAsGame(coin, game, alice.address);
      await coin.connect(alice).transfer(bob.address, flip(1000));
      expect(await coin.balanceOf(alice.address)).to.equal(0n);
      expect(await coin.balanceOf(bob.address)).to.equal(flip(1000));
    });

    it("transfer of zero amount is a no-op (balance unchanged)", async function () {
      const { coin, game, alice, bob } = await getFixture();
      await mintAsGame(coin, game, alice.address);
      const aliceBefore = await coin.balanceOf(alice.address);
      await coin.connect(alice).transfer(bob.address, 0);
      expect(await coin.balanceOf(alice.address)).to.equal(aliceBefore);
    });

    it("sending to VAULT increases vaultAllowance (not recipient balance)", async function () {
      const { coin, game, alice, vault } = await getFixture();
      await mintAsGame(coin, game, alice.address);
      const vaultAddr = await vault.getAddress();
      const vaultAllowBefore = await coin.vaultMintAllowance();
      const totalBefore = await coin.totalSupply();

      await coin.connect(alice).transfer(vaultAddr, flip(100));

      // totalSupply decreases (tokens burned from circulation)
      expect(await coin.totalSupply()).to.equal(totalBefore - flip(100));
      // vaultAllowance increases
      expect(await coin.vaultMintAllowance()).to.equal(
        vaultAllowBefore + flip(100)
      );
      // VAULT receives no ERC20 balance
      expect(await coin.balanceOf(vaultAddr)).to.equal(0n);
    });

    it("transfer to VAULT emits VaultEscrowRecorded event", async function () {
      const { coin, game, alice, vault } = await getFixture();
      await mintAsGame(coin, game, alice.address);
      const vaultAddr = await vault.getAddress();
      const tx = await coin.connect(alice).transfer(vaultAddr, flip(50));
      await expect(tx)
        .to.emit(coin, "VaultEscrowRecorded")
        .withArgs(alice.address, flip(50));
    });
  });

  // ---------------------------------------------------------------------------
  // ERC20 — transferFrom
  // ---------------------------------------------------------------------------

  describe("transferFrom()", function () {
    async function setup(coin, game, alice, bob) {
      await mintAsGame(coin, game, alice.address, flip(1000));
      await coin.connect(alice).approve(bob.address, flip(500));
    }

    it("transfers within allowance and decrements allowance", async function () {
      const { coin, game, alice, bob, carol } = await getFixture();
      await setup(coin, game, alice, bob);

      await coin.connect(bob).transferFrom(alice.address, carol.address, flip(200));
      expect(await coin.balanceOf(carol.address)).to.equal(flip(200));
      expect(await coin.allowance(alice.address, bob.address)).to.equal(flip(300));
    });

    it("reverts when allowance is insufficient", async function () {
      const { coin, game, alice, bob, carol } = await getFixture();
      await setup(coin, game, alice, bob);

      await expect(
        coin.connect(bob).transferFrom(alice.address, carol.address, flip(600))
      ).to.be.revertedWithCustomError(coin, "InsufficientAllowance");
    });

    it("does not decrement infinite (max uint256) allowance", async function () {
      const { coin, game, alice, bob, carol } = await getFixture();
      await mintAsGame(coin, game, alice.address, flip(1000));
      await coin.connect(alice).approve(bob.address, hre.ethers.MaxUint256);

      await coin
        .connect(bob)
        .transferFrom(alice.address, carol.address, flip(100));
      expect(await coin.allowance(alice.address, bob.address)).to.equal(
        hre.ethers.MaxUint256
      );
    });

    it("GAME contract needs an allowance like any other caller", async function () {
      const { coin, game, alice, bob } = await getFixture();
      const gameAddr = await game.getAddress();
      const gameSigner = await impersonate(gameAddr);
      await coin.connect(gameSigner).mintForGame_g152734(alice.address, flip(500));
      await expect(
        coin.connect(gameSigner).transferFrom(alice.address, bob.address, flip(100))
      ).to.be.revertedWithCustomError(coin, "InsufficientAllowance");
      await stopImpersonate(gameAddr);
    });

    it("emits Approval event when allowance is decremented", async function () {
      const { coin, game, alice, bob, carol } = await getFixture();
      await setup(coin, game, alice, bob);

      const tx = await coin
        .connect(bob)
        .transferFrom(alice.address, carol.address, flip(100));
      await expect(tx)
        .to.emit(coin, "Approval")
        .withArgs(alice.address, bob.address, flip(400));
    });
  });

  // ---------------------------------------------------------------------------
  // mintForGame_g152734() — privileged mint
  // ---------------------------------------------------------------------------

  describe("mintForGame_g152734()", function () {
    it("mints FLIP to recipient and emits Transfer from zero address", async function () {
      const { coin, game, alice } = await getFixture();
      const gameAddr = await game.getAddress();
      const gameSigner = await impersonate(gameAddr);

      const tx = await coin
        .connect(gameSigner)
        .mintForGame_g152734(alice.address, flip(1000));
      await expect(tx)
        .to.emit(coin, "Transfer")
        .withArgs(ZERO_ADDRESS, alice.address, flip(1000));

      await stopImpersonate(gameAddr);
      expect(await coin.balanceOf(alice.address)).to.equal(flip(1000));
      expect(await coin.totalSupply()).to.equal(flip(1000));
    });

    it("reverts with OnlyGame when called by non-GAME address", async function () {
      const { coin, alice, bob } = await getFixture();
      await expect(
        coin.connect(alice).mintForGame_g152734(bob.address, flip(100))
      ).to.be.revertedWithCustomError(coin, "OnlyGame");
    });

    it("zero amount is a silent no-op (no revert, no Transfer event)", async function () {
      const { coin, game, alice } = await getFixture();
      const gameAddr = await game.getAddress();
      const gameSigner = await impersonate(gameAddr);

      const tx = await coin
        .connect(gameSigner)
        .mintForGame_g152734(alice.address, 0);
      // No Transfer event
      const receipt = await tx.wait();
      const transferEvents = receipt.logs.filter(
        (l) =>
          l.topics[0] ===
          coin.interface.getEvent("Transfer").topicHash
      );
      expect(transferEvents.length).to.equal(0);
      await stopImpersonate(gameAddr);
    });
  });

  // ---------------------------------------------------------------------------
  // burnForCoinflip()
  // ---------------------------------------------------------------------------

  describe("burnForCoinflip()", function () {
    it("burnForCoinflip reverts with OnlyGame when called by non-COINFLIP address", async function () {
      const { coin, alice, bob } = await getFixture();
      await expect(
        coin.connect(alice).burnForCoinflip(bob.address, flip(1))
      ).to.be.revertedWithCustomError(coin, "OnlyGame");
    });

    it("burnForCoinflip burns from user when called by COINFLIP", async function () {
      const { coin, game, coinflip, alice } = await getFixture();
      // Mint first via game
      await mintAsGame(coin, game, alice.address, flip(5000));

      const coinflipAddr = await coinflip.getAddress();
      const coinflipSigner = await impersonate(coinflipAddr);
      await coin
        .connect(coinflipSigner)
        .burnForCoinflip(alice.address, flip(1000));
      await stopImpersonate(coinflipAddr);

      expect(await coin.balanceOf(alice.address)).to.equal(flip(4000));
    });
  });

  // ---------------------------------------------------------------------------
  // Mint to VAULT — escrows into the vault allowance
  // ---------------------------------------------------------------------------

  describe("mint to VAULT (escrow)", function () {
    it("increases vaultAllowance without increasing totalSupply", async function () {
      const { coin, game, vault } = await getFixture();
      const gameAddr = await game.getAddress();
      const gameSigner = await impersonate(gameAddr);
      const allowBefore = await coin.vaultMintAllowance();
      const supplyBefore = await coin.totalSupply();

      await coin.connect(gameSigner).mintForGame_g152734(await vault.getAddress(), flip(500));
      await stopImpersonate(gameAddr);

      expect(await coin.vaultMintAllowance()).to.equal(allowBefore + flip(500));
      expect(await coin.totalSupply()).to.equal(supplyBefore);
    });

    it("emits VaultEscrowRecorded with a zero sender", async function () {
      const { coin, game, vault } = await getFixture();
      const gameAddr = await game.getAddress();
      const gameSigner = await impersonate(gameAddr);

      const tx = await coin.connect(gameSigner).mintForGame_g152734(await vault.getAddress(), flip(100));
      await expect(tx)
        .to.emit(coin, "VaultEscrowRecorded")
        .withArgs(ZERO_ADDRESS, flip(100));
      await stopImpersonate(gameAddr);
    });
  });

  // ---------------------------------------------------------------------------
  // vaultMintTo() — only VAULT
  // ---------------------------------------------------------------------------

  describe("vaultMintTo()", function () {
    it("reverts with OnlyVault when called by a non-VAULT address", async function () {
      const { coin, alice, bob } = await getFixture();
      await expect(
        coin.connect(alice).vaultMintTo(bob.address, flip(100))
      ).to.be.revertedWithCustomError(coin, "OnlyVault");
    });

    it("mints from vault allowance to recipient and reduces allowance", async function () {
      const { coin, vault, game, alice } = await getFixture();
      // Seed an allowance to mint from (starts at 0 — emission arrives as coinflip seed stakes).
      await mintAsGame(coin, game, await vault.getAddress(), flip(1000));
      const vaultAddr = await vault.getAddress();
      const vaultSigner = await impersonate(vaultAddr);
      const allowBefore = await coin.vaultMintAllowance();

      await coin.connect(vaultSigner).vaultMintTo(alice.address, flip(100));
      await stopImpersonate(vaultAddr);

      expect(await coin.balanceOf(alice.address)).to.equal(flip(100));
      expect(await coin.vaultMintAllowance()).to.equal(
        allowBefore - flip(100)
      );
    });

    it("emits VaultAllowanceSpent and Transfer events", async function () {
      const { coin, vault, game, alice } = await getFixture();
      // Seed an allowance to mint from (starts at 0 — emission arrives as coinflip seed stakes).
      await mintAsGame(coin, game, await vault.getAddress(), flip(1000));
      const vaultAddr = await vault.getAddress();
      const vaultSigner = await impersonate(vaultAddr);

      const tx = await coin
        .connect(vaultSigner)
        .vaultMintTo(alice.address, flip(50));
      await expect(tx)
        .to.emit(coin, "Transfer")
        .withArgs(ZERO_ADDRESS, alice.address, flip(50));
      await expect(tx).to.emit(coin, "VaultAllowanceSpent");
      await stopImpersonate(vaultAddr);
    });

    it("reverts with Insufficient when amount exceeds vault allowance", async function () {
      const { coin, vault, alice } = await getFixture();
      const vaultAddr = await vault.getAddress();
      const vaultSigner = await impersonate(vaultAddr);
      const allow = await coin.vaultMintAllowance();

      await expect(
        coin.connect(vaultSigner).vaultMintTo(alice.address, allow + flip(1))
      ).to.be.revertedWithCustomError(coin, "Insufficient");
      await stopImpersonate(vaultAddr);
    });

    it("reverts with ZeroAddress when recipient is address(0)", async function () {
      const { coin, vault } = await getFixture();
      const vaultAddr = await vault.getAddress();
      const vaultSigner = await impersonate(vaultAddr);

      await expect(
        coin.connect(vaultSigner).vaultMintTo(ZERO_ADDRESS, flip(1))
      ).to.be.revertedWithCustomError(coin, "ZeroAddress");
      await stopImpersonate(vaultAddr);
    });

    it("supplyIncUncirculated remains constant after vaultMintTo (supply up, allowance down)", async function () {
      const { coin, vault, game, alice } = await getFixture();
      // Seed an allowance to mint from (starts at 0 — emission arrives as coinflip seed stakes).
      await mintAsGame(coin, game, await vault.getAddress(), flip(1000));
      const vaultAddr = await vault.getAddress();
      const vaultSigner = await impersonate(vaultAddr);
      const before = await coin.supplyIncUncirculated();

      await coin.connect(vaultSigner).vaultMintTo(alice.address, flip(300));
      await stopImpersonate(vaultAddr);

      expect(await coin.supplyIncUncirculated()).to.equal(before);
    });
  });

  // ---------------------------------------------------------------------------
  // burnCoin() — only GAME
  // ---------------------------------------------------------------------------

  describe("burnCoin()", function () {
    it("reverts with OnlyGame when called by an unauthorized address", async function () {
      const { coin, alice, bob } = await getFixture();
      await expect(
        coin.connect(alice).burnCoin_g27673(bob.address, flip(1))
      ).to.be.revertedWithCustomError(coin, "OnlyGame");
    });

    it("burns from target when called by GAME", async function () {
      const { coin, game, alice } = await getFixture();
      const gameAddr = await game.getAddress();
      const gameSigner = await impersonate(gameAddr);
      await coin.connect(gameSigner).mintForGame_g152734(alice.address, flip(1000));

      await coin.connect(gameSigner).burnCoin_g27673(alice.address, flip(300));
      await stopImpersonate(gameAddr);

      expect(await coin.balanceOf(alice.address)).to.equal(flip(700));
    });

    it("reverts with OnlyGame when called by AFFILIATE", async function () {
      const { coin, game, affiliate, alice } = await getFixture();
      await mintAsGame(coin, game, alice.address, flip(500));

      const affiliateAddr = await affiliate.getAddress();
      const affiliateSigner = await impersonate(affiliateAddr);
      await expect(
        coin.connect(affiliateSigner).burnCoin_g27673(alice.address, flip(100))
      ).to.be.revertedWithCustomError(coin, "OnlyGame");
      await stopImpersonate(affiliateAddr);
    });

    it("decreases totalSupply after burn", async function () {
      const { coin, game, alice } = await getFixture();
      const gameAddr = await game.getAddress();
      const gameSigner = await impersonate(gameAddr);
      await coin.connect(gameSigner).mintForGame_g152734(alice.address, flip(1000));
      const totalBefore = await coin.totalSupply();

      await coin.connect(gameSigner).burnCoin_g27673(alice.address, flip(400));
      await stopImpersonate(gameAddr);

      expect(await coin.totalSupply()).to.equal(totalBefore - flip(400));
    });
  });

  // ---------------------------------------------------------------------------
  // View helpers — balanceOfWithClaimable
  // ---------------------------------------------------------------------------

  describe("view helpers", function () {
    it("balanceOfWithClaimable equals the balance with nothing to claim", async function () {
      const { coin, game, alice } = await getFixture();
      await mintAsGame(coin, game, alice.address, flip(500));

      const spendable = await coin.balanceOfWithClaimable(alice.address);
      const onChain = await coin.balanceOf(alice.address);
      expect(spendable).to.equal(onChain);
    });

    it("balanceOfWithClaimable for VAULT includes vaultAllowance", async function () {
      const { coin, game, vault } = await getFixture();
      const vaultAddr = await vault.getAddress();
      await mintAsGame(coin, game, vaultAddr, flip(500));
      expect(await coin.vaultMintAllowance()).to.equal(flip(500));
      expect(await coin.balanceOfWithClaimable(vaultAddr)).to.equal(flip(500));
    });
  });

  // ---------------------------------------------------------------------------
  // Supply invariants
  // ---------------------------------------------------------------------------

  describe("supply invariants", function () {
    it("supplyIncUncirculated = totalSupply + vaultAllowance at all times", async function () {
      const { coin, game, vault, alice, bob } = await getFixture();
      const gameAddr = await game.getAddress();
      const vaultAddr = await vault.getAddress();
      const gameSigner = await impersonate(gameAddr);
      const vaultSigner = await impersonate(vaultAddr);

      // Mint some
      await coin.connect(gameSigner).mintForGame_g152734(alice.address, flip(500));
      // Escrow some (a mint to VAULT lands in its allowance)
      await coin.connect(gameSigner).mintForGame_g152734(vaultAddr, flip(200));
      // MintTo some from vault
      await coin.connect(vaultSigner).vaultMintTo(bob.address, flip(100));

      await stopImpersonate(gameAddr);
      await stopImpersonate(vaultAddr);

      const total = await coin.totalSupply();
      const allowance = await coin.vaultMintAllowance();
      const incUncirculated = await coin.supplyIncUncirculated();
      expect(incUncirculated).to.equal(total + allowance);
    });
  });

  // ---------------------------------------------------------------------------
  // ZeroAddress guard on _transfer
  // ---------------------------------------------------------------------------

  describe("ZeroAddress guards", function () {
    it("transfer to zero address reverts with ZeroAddress", async function () {
      const { coin, game, alice } = await getFixture();
      await mintAsGame(coin, game, alice.address, flip(100));

      await expect(
        coin.connect(alice).transfer(ZERO_ADDRESS, flip(1))
      ).to.be.revertedWithCustomError(coin, "ZeroAddress");
    });
  });
});
