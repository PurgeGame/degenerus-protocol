import { compiledStorageLayout } from "../helpers/storageLayout.js";
import { ownerAction } from "../helpers/deployFixture.js";
import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import { expect } from "chai";
import hre from "hardhat";
import {
  deployFullProtocol,
  restoreAddresses,
  giveWalletId,
} from "../helpers/deployFixture.js";
import {
  eth,
  seedDailyWord,
  getEvent,
  ZERO_ADDRESS,
} from "../helpers/testUtils.js";
import {
  impersonate,
  stopImpersonating,
  giveSDGNRS as giveRewardSDGNRS,
} from "../helpers/charityFixture.js";
import { triggerGameOver } from "../helpers/dailyCycle.js";

const dgnrsUnits = (value) => hre.ethers.parseUnits(value, 12);

const INITIAL_SUPPLY = 1_000_000_000_000n * dgnrsUnits("1");
const CREATOR_BPS = 2000n;
const BPS_DENOM = 10_000n;
const CREATOR_INITIAL = 50_000_000_000n * dgnrsUnits("1");

/**
 * Fixture: full protocol deployed with gameOver already set to true.
 * Used by any test that calls dgnrs.burn(), which requires gameOver.
 */
async function deployWithGameOver() {
  const ctx = await deployFullProtocol();
  await triggerGameOver(ctx.game, ctx.deployer, ctx.mockVRF);
  return ctx;
}

// The vault holds the deploy-time DGNRS. The ERC20-behavior tests need an ordinary holder, so the
// vault owner sweeps the whole balance to the deployer through the vault's own door.
async function fundDeployerFromVault(ctx) {
  const { vault, dgnrs, deployer } = ctx;
  await ownerAction(vault.connect(deployer), "sweepToken", [await dgnrs.getAddress(), deployer.address, 0n]);
  return ctx;
}
async function deployFundedFullProtocol() {
  return fundDeployerFromVault(await deployFullProtocol());
}
async function deployFundedWithGameOver() {
  return fundDeployerFromVault(await deployWithGameOver());
}

// Helper: give a player sDGNRS from the Reward pool
async function giveSDGNRS(sdgnrs, game, recipient, amount) {
  await giveWalletId(game, recipient);
  await giveRewardSDGNRS(sdgnrs, await game.getAddress(), recipient, amount);
  // Admit a gambling burn using the authenticated current-day parity word.
  await seedDailyWord(game, await game.currentDayView_g542950(), BigInt("0x" + "de".repeat(32)));
}

// Helper: deposit ETH into sDGNRS via game impersonation
async function depositETH(sdgnrs, game, amount) {
  const gameAddr = await game.getAddress();
  const sdgnrsAddr = await sdgnrs.getAddress();
  await hre.network.provider.request({ method: "hardhat_impersonateAccount", params: [gameAddr] });
  // Set balance high enough to cover deposit + gas
  await hre.ethers.provider.send("hardhat_setBalance", [gameAddr, "0x3635C9ADC5DEA00000"]);
  const gameSigner = await hre.ethers.getSigner(gameAddr);
  await gameSigner.sendTransaction({ to: sdgnrsAddr, value: amount });
  await hre.network.provider.request({ method: "hardhat_stopImpersonatingAccount", params: [gameAddr] });
}

// Live gambling burns use Game-held ordinary claimable backing.
async function fundGameBacking(sdgnrs, game, amount) {
  const layout = await compiledStorageLayout();
  const balanceRoot = layout.storage.find((entry) => entry.label === "balancesPacked");
  const pool = layout.storage.find((entry) => entry.label === "claimablePool");
  const gameAddr = await game.getAddress();
  const id = await game.walletIdOf_g3120(await sdgnrs.getAddress());
  const balanceSlot = hre.ethers.keccak256(hre.ethers.AbiCoder.defaultAbiCoder()
    .encode(["uint256", "uint256"], [id, BigInt(balanceRoot.slot)]));
  const poolSlot = hre.ethers.toBeHex(BigInt(pool.slot), 32);
  const balanceWord = BigInt(await hre.ethers.provider.getStorage(gameAddr, balanceSlot));
  const poolWord = BigInt(await hre.ethers.provider.getStorage(gameAddr, poolSlot));
  await hre.network.provider.send("hardhat_setStorageAt", [gameAddr, balanceSlot,
    hre.ethers.toBeHex(balanceWord + amount, 32)]);
  await hre.network.provider.send("hardhat_setStorageAt", [gameAddr, poolSlot,
    hre.ethers.toBeHex(poolWord + (amount << (BigInt(pool.offset) * 8n)), 32)]);
  await hre.network.provider.send("hardhat_setBalance", [gameAddr,
    hre.ethers.toBeHex((await hre.ethers.provider.getBalance(gameAddr)) + amount)]);
}

describe("DGNRS (DGNRS Liquid Token)", function () {
  after(() => restoreAddresses());

  describe("Constructor", function () {
    it("name is 'Degenerus Protocol Revenue Token'", async function () {
      const { dgnrs } = await loadFixture(deployFundedFullProtocol);
      expect(await dgnrs.name()).to.equal("Degenerus Protocol Revenue Token");
    });

    it("symbol is 'DGNRS'", async function () {
      const { dgnrs } = await loadFixture(deployFundedFullProtocol);
      expect(await dgnrs.symbol()).to.equal("DGNRS");
    });

    it("decimals is 12", async function () {
      const { dgnrs } = await loadFixture(deployFundedFullProtocol);
      expect(await dgnrs.decimals()).to.equal(12n);
    });

    it("totalSupply equals 20% of sDGNRS supply", async function () {
      const { dgnrs } = await loadFixture(deployFundedFullProtocol);
      const expected = (INITIAL_SUPPLY * CREATOR_BPS) / BPS_DENOM;
      expect(await dgnrs.totalSupply()).to.equal(expected);
    });

    it("the vault receives 25% of DGNRS at deployment (vesting)", async function () {
      const { dgnrs, vault, deployer } = await loadFixture(deployFullProtocol);
      expect(await dgnrs.balanceOf(await vault.getAddress())).to.equal(CREATOR_INITIAL);
      expect(await dgnrs.balanceOf(deployer.address)).to.equal(0n);
    });
  });

  describe("ERC20", function () {
    it("transfer moves tokens", async function () {
      const { dgnrs, deployer, alice } = await loadFixture(deployFundedFullProtocol);
      const amount = dgnrsUnits("1000");
      await dgnrs.connect(deployer).transfer(alice.address, amount);
      expect(await dgnrs.balanceOf(alice.address)).to.equal(amount);
    });

    it("transfer emits Transfer event", async function () {
      const { dgnrs, deployer, alice } = await loadFixture(deployFundedFullProtocol);
      const amount = dgnrsUnits("1000");
      const tx = await dgnrs.connect(deployer).transfer(alice.address, amount);
      const ev = await getEvent(tx, dgnrs, "Transfer");
      expect(ev.args.from).to.equal(deployer.address);
      expect(ev.args.to).to.equal(alice.address);
      expect(ev.args.amount).to.equal(amount);
    });

    it("transfer reverts to zero address", async function () {
      const { dgnrs, deployer } = await loadFixture(deployFundedFullProtocol);
      await expect(
        dgnrs.connect(deployer).transfer(ZERO_ADDRESS, dgnrsUnits("1"))
      ).to.be.revertedWithCustomError(dgnrs, "ZeroAddress");
    });

    it("transfer reverts on insufficient balance", async function () {
      const { dgnrs, alice, bob } = await loadFixture(deployFundedFullProtocol);
      await expect(
        dgnrs.connect(alice).transfer(bob.address, dgnrsUnits("1"))
      ).to.be.revertedWithCustomError(dgnrs, "Insufficient");
    });

    it("anyone can transfer DGNRS (not soulbound)", async function () {
      const { dgnrs, deployer, alice, bob } = await loadFixture(deployFundedFullProtocol);
      await dgnrs.connect(deployer).transfer(alice.address, dgnrsUnits("1000"));
      // Alice can freely transfer to Bob
      await dgnrs.connect(alice).transfer(bob.address, dgnrsUnits("500"));
      expect(await dgnrs.balanceOf(bob.address)).to.equal(dgnrsUnits("500"));
    });

    it("approve + transferFrom works", async function () {
      const { dgnrs, deployer, alice, bob } = await loadFixture(deployFundedFullProtocol);
      const amount = dgnrsUnits("1000");
      await dgnrs.connect(deployer).approve(alice.address, amount);
      expect(await dgnrs.allowance(deployer.address, alice.address)).to.equal(amount);

      await dgnrs.connect(alice).transferFrom(deployer.address, bob.address, amount);
      expect(await dgnrs.balanceOf(bob.address)).to.equal(amount);
      expect(await dgnrs.allowance(deployer.address, alice.address)).to.equal(0n);
    });

    it("transferFrom with max approval does not decrease allowance", async function () {
      const { dgnrs, deployer, alice, bob } = await loadFixture(deployFundedFullProtocol);
      const MAX = hre.ethers.MaxUint256;
      await dgnrs.connect(deployer).approve(alice.address, MAX);

      await dgnrs.connect(alice).transferFrom(deployer.address, bob.address, dgnrsUnits("100"));
      expect(await dgnrs.allowance(deployer.address, alice.address)).to.equal(MAX);
    });

    it("transferFrom reverts when exceeding allowance", async function () {
      const { dgnrs, deployer, alice, bob } = await loadFixture(deployFundedFullProtocol);
      await dgnrs.connect(deployer).approve(alice.address, dgnrsUnits("100"));
      await expect(
        dgnrs.connect(alice).transferFrom(deployer.address, bob.address, dgnrsUnits("200"))
      ).to.be.revertedWithCustomError(dgnrs, "Insufficient");
    });

    it("Approval event emitted", async function () {
      const { dgnrs, deployer, alice } = await loadFixture(deployFundedFullProtocol);
      const tx = await dgnrs.connect(deployer).approve(alice.address, dgnrsUnits("500"));
      const ev = await getEvent(tx, dgnrs, "Approval");
      expect(ev.args.owner).to.equal(deployer.address);
      expect(ev.args.spender).to.equal(alice.address);
      expect(ev.args.amount).to.equal(dgnrsUnits("500"));
    });

    it("transfer to self does not change balance", async function () {
      const { dgnrs, deployer } = await loadFixture(deployFundedFullProtocol);
      const balBefore = await dgnrs.balanceOf(deployer.address);
      const amount = dgnrsUnits("1000");

      const tx = await dgnrs.connect(deployer).transfer(deployer.address, amount);
      // Balance unchanged — tokens debited then credited to same address
      expect(await dgnrs.balanceOf(deployer.address)).to.equal(balBefore);
      // Transfer event still emitted
      const ev = await getEvent(tx, dgnrs, "Transfer");
      expect(ev.args.from).to.equal(deployer.address);
      expect(ev.args.to).to.equal(deployer.address);
      expect(ev.args.amount).to.equal(amount);
    });

    it("transferFrom to self does not change balance", async function () {
      const { dgnrs, deployer, alice } = await loadFixture(deployFundedFullProtocol);
      const balBefore = await dgnrs.balanceOf(deployer.address);
      const amount = dgnrsUnits("500");
      await dgnrs.connect(deployer).approve(alice.address, amount);

      await dgnrs.connect(alice).transferFrom(deployer.address, deployer.address, amount);
      expect(await dgnrs.balanceOf(deployer.address)).to.equal(balBefore);
    });
  });

  // ===========================================================================
  // No way back to voting sDGNRS
  // ===========================================================================
  describe("no unwrap", function () {
    it("neither DGNRS, the vault nor sDGNRS has a call that turns DGNRS into sDGNRS", async function () {
      const { dgnrs, sdgnrs, vault } = await loadFixture(deployFullProtocol);
      expect(dgnrs.unwrapTo).to.be.undefined;
      expect(vault.dgnrsUnwrapTo).to.be.undefined;
      expect(sdgnrs.wrapperTransferTo).to.be.undefined;
    });
  });

  describe("burn", function () {
    it("reverts on zero amount", async function () {
      const { dgnrs, deployer } = await loadFixture(deployFundedFullProtocol);
      await expect(
        dgnrs.connect(deployer).burn(0n)
      ).to.be.revertedWithCustomError(dgnrs, "Insufficient");
    });

    it("reverts when amount exceeds balance", async function () {
      const { dgnrs, alice } = await loadFixture(deployFundedFullProtocol);
      await expect(
        dgnrs.connect(alice).burn(dgnrsUnits("1"))
      ).to.be.revertedWithCustomError(dgnrs, "Insufficient");
    });

    it("burns DGNRS and forwards ETH from sDGNRS backing", async function () {
      const { dgnrs, sdgnrs, game, deployer, alice } = await loadFixture(deployFundedWithGameOver);

      // Give alice some DGNRS
      const amount = dgnrsUnits("100000");
      await dgnrs.connect(deployer).transfer(alice.address, amount);

      // Add ETH backing to sDGNRS
      await depositETH(sdgnrs, game, eth("10"));

      // Burn
      const balBefore = await hre.ethers.provider.getBalance(alice.address);
      const tx = await dgnrs.connect(alice).burn(amount);
      const receipt = await tx.wait();
      const gasUsed = receipt.gasUsed * receipt.gasPrice;
      const balAfter = await hre.ethers.provider.getBalance(alice.address);

      // Should have received ETH
      const ev = await getEvent(tx, dgnrs, "BurnThrough");
      expect(ev.args.from).to.equal(alice.address);
      expect(ev.args.amount).to.equal(amount);
      expect(ev.args.ethOut).to.be.gt(0n);
      expect(balAfter + gasUsed - balBefore).to.equal(ev.args.ethOut);
    });

    it("sDGNRS totalSupply also decreases (underlying burned)", async function () {
      const { dgnrs, sdgnrs, deployer } = await loadFixture(deployFundedWithGameOver);
      const sSupplyBefore = await sdgnrs.totalSupply();
      const amount = dgnrsUnits("1000");
      await dgnrs.connect(deployer).burn(amount);
      expect(await sdgnrs.totalSupply()).to.equal(sSupplyBefore - amount);
    });

    it("burn with stETH backing forwards stETH proportionally", async function () {
      const { dgnrs, sdgnrs, game, mockStETH, deployer, alice } = await loadFixture(deployFundedWithGameOver);
      const amount = dgnrsUnits("100000");
      await dgnrs.connect(deployer).transfer(alice.address, amount);

      // Deposit stETH into sDGNRS via game
      const gameAddr = await game.getAddress();
      const sdgnrsAddr = await sdgnrs.getAddress();
      await mockStETH.connect(deployer).mint(gameAddr, eth("10"));
      const gameSigner = await impersonate(gameAddr);
      await mockStETH.connect(gameSigner).approve(sdgnrsAddr, eth("10"));
      await sdgnrs.connect(gameSigner).depositSteth(eth("10"));
      await stopImpersonating(gameAddr);

      // Preview should reflect the stETH backing in the combined value
      const [valuePreview] = await dgnrs.previewBurnValue(amount);
      expect(valuePreview).to.be.gt(0n);

      // Burn and verify stETH forwarded
      const stethBefore = await mockStETH.balanceOf(alice.address);
      const tx = await dgnrs.connect(alice).burn(amount);
      const ev = await getEvent(tx, dgnrs, "BurnThrough");
      expect(ev.args.stethOut).to.be.gt(0n);
      const stethAfter = await mockStETH.balanceOf(alice.address);
      expect(stethAfter - stethBefore).to.equal(ev.args.stethOut);
    });
  });

  describe("previewBurnValue", function () {
    it("delegates to sDGNRS previewBurnValue", async function () {
      const { dgnrs, sdgnrs, game } = await loadFixture(deployFundedFullProtocol);
      await depositETH(sdgnrs, game, eth("100"));

      const amount = dgnrsUnits("1000");
      const [ethD, flipD] = await dgnrs.previewBurnValue(amount);
      const [ethS, flipS] = await sdgnrs.previewBurnValue(amount);

      expect(ethD).to.equal(ethS);
      expect(flipD).to.equal(flipS);
    });
  });

  describe("sDGNRS soulbound enforcement", function () {
    it("sDGNRS has no transfer function", async function () {
      const { sdgnrs } = await loadFixture(deployFundedFullProtocol);
      expect(sdgnrs.transfer).to.be.undefined;
    });

    it("sDGNRS burn(uint256) burns from msg.sender only", async function () {
      const { sdgnrs, game, alice } = await loadFixture(deployFundedFullProtocol);
      const amount = INITIAL_SUPPLY / 100n;
      await giveSDGNRS(sdgnrs, game, alice.address, amount);
      await fundGameBacking(sdgnrs, game, eth("10"));
      expect((await sdgnrs.previewBurnValue(amount))[0]).to.be.gte(eth("0.01"));

      const supplyBefore = await sdgnrs.totalSupply();
      await sdgnrs.connect(alice).burn(amount);
      expect(await sdgnrs.balanceOf(alice.address)).to.equal(0n);
      expect(await sdgnrs.totalSupply()).to.equal(supplyBefore - amount);
    });
  });

  describe("sDGNRS new features", function () {
    it("burnAtGameOver: game can burn all pool tokens and the unvested DGNRS", async function () {
      const { sdgnrs, dgnrs, game } = await loadFixture(deployFundedFullProtocol);
      const gameAddr = await game.getAddress();
      const sdgnrsAddr = await sdgnrs.getAddress();

      const gameSigner = await impersonate(gameAddr);

      const poolBal = await sdgnrs.balanceOf(sdgnrsAddr);
      expect(poolBal).to.be.gt(0n);
      const supplyBefore = await sdgnrs.totalSupply();
      const dgnrsAddr = await dgnrs.getAddress();
      const unvested = await dgnrs.balanceOf(dgnrsAddr);
      expect(unvested).to.be.gt(0n);

      await sdgnrs.connect(gameSigner).burnAtGameOver();
      expect(await sdgnrs.balanceOf(sdgnrsAddr)).to.equal(0n);
      expect(await dgnrs.balanceOf(dgnrsAddr)).to.equal(0n);
      expect(await sdgnrs.totalSupply()).to.equal(supplyBefore - poolBal - unvested);
      expect(await sdgnrs.balanceOf(dgnrsAddr)).to.equal(await dgnrs.totalSupply());

      await stopImpersonating(gameAddr);
    });

    it("sDGNRS's whale pass is claimable by anyone (no auth gate; reverts only because nothing is pending)", async function () {
      const { sdgnrs, alice, game } = await loadFixture(deployFundedFullProtocol);
      // game.claimWhalePass is permissionless and settles to the address passed in, so alice
      // (a non-owner) can settle sDGNRS's claim directly — no sDGNRS-side wrapper needed.
      // She reaches the claim logic and reverts with NothingToClaim (empty claim), not an
      // authorization error.
      await expect(game.connect(alice).claimWhalePass(await game.walletIdOf_g3120(sdgnrs.target)))
        .to.be.revertedWithCustomError(game, "NothingToClaim");
    });
  });

  describe("Supply accounting", function () {
    it("DGNRS supply + sDGNRS wrapper balance stay in sync", async function () {
      const { dgnrs, sdgnrs, vault, deployer } = await loadFixture(deployWithGameOver);
      const dgnrsAddr = await dgnrs.getAddress();
      // The vault holds the DGNRS: hand the deployer a burnable balance through the vault's door.
      await ownerAction(vault.connect(deployer), "sweepToken", [dgnrsAddr, deployer.address, dgnrsUnits("1000")]);

      // Initial state
      const dgnrsSupply0 = await dgnrs.totalSupply();
      const wrapperBal0 = await sdgnrs.balanceOf(dgnrsAddr);
      expect(dgnrsSupply0).to.equal(wrapperBal0);

      // After burn — both decrease by same amount
      const burnAmt = dgnrsUnits("1000");
      await dgnrs.connect(deployer).burn(burnAmt);
      const dgnrsSupply1 = await dgnrs.totalSupply();
      const wrapperBal1 = await sdgnrs.balanceOf(dgnrsAddr);
      expect(dgnrsSupply1).to.equal(wrapperBal1);
      expect(dgnrsSupply1).to.equal(dgnrsSupply0 - burnAmt);
    });

    it("sDGNRS totalSupply reflects all holders correctly", async function () {
      const { dgnrs, sdgnrs, game, deployer, alice } = await loadFixture(deployFundedFullProtocol);

      // Get initial supply
      const supply0 = await sdgnrs.totalSupply();
      expect(supply0).to.equal(INITIAL_SUPPLY);

      // Give alice sDGNRS from pool, then burn — supply decreases
      const granted = supply0 / 100n;
      const burned = granted / 2n;
      await giveSDGNRS(sdgnrs, game, alice.address, granted);
      await fundGameBacking(sdgnrs, game, eth("10"));
      expect((await sdgnrs.previewBurnValue(burned))[0]).to.be.gte(eth("0.01"));
      await sdgnrs.connect(alice).burn(burned);
      expect(await sdgnrs.totalSupply()).to.equal(supply0 - burned);
      expect(await sdgnrs.balanceOf(alice.address)).to.equal(granted - burned);
    });
  });

});
