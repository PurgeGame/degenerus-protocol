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
  advanceTime,
  advanceToNextDay,
  getEvent,
  getLastVRFRequestId,
  ZERO_ADDRESS,
} from "../helpers/testUtils.js";

const dgnrsUnits = (value) => hre.ethers.parseUnits(value, 12);

const Pool = { Whale: 0, Affiliate: 1, Lootbox: 2, Reward: 3, Earlybird: 4 };
const INITIAL_SUPPLY = 1_000_000_000_000n * dgnrsUnits("1");
const CREATOR_BPS = 2000n;
const BPS_DENOM = 10_000n;
const CREATOR_TOTAL = 200_000_000_000n * dgnrsUnits("1");
const CREATOR_INITIAL = 50_000_000_000n * dgnrsUnits("1");
const VEST_PER_LEVEL = 5_000_000_000n * dgnrsUnits("1");

// 912-day level-0 idle timeout triggers the game-over liveness path
const SECONDS_912_DAYS = 912 * 86400;

/**
 * Drive the level-0 idle-timeout game-over flow. The terminal drain is multi-tx
 * (entropy round, ticket drain, then the terminal drain), so loop mineFlip —
 * fulfilling any VRF request — until gameOver latches.
 */
async function triggerGameOver(game, caller, mockVRF) {
  await advanceTime(SECONDS_912_DAYS + 1);
  for (let i = 0; i < 12; i++) {
    const reqBefore = await getLastVRFRequestId(mockVRF);
    try {
      await game.connect(caller).mineRun(0, { gasLimit: 16_777_216 });
    } catch {
      /* may revert mid-sequence; keep driving */
    }
    const reqAfter = await getLastVRFRequestId(mockVRF);
    if (reqAfter > reqBefore) {
      try {
        await mockVRF.fulfillRandomWords(reqAfter, 42n);
      } catch {}
    }
    if (await game.gameOver()) return;
  }
}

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

// Helper: impersonate game contract and transfer sDGNRS from pool to recipient
async function giveSDGNRS(sdgnrs, game, recipient, amount) {
  await giveWalletId(game, recipient);
  const gameAddr = await game.getAddress();
  await hre.network.provider.request({ method: "hardhat_impersonateAccount", params: [gameAddr] });
  await hre.ethers.provider.send("hardhat_setBalance", [gameAddr, "0xDE0B6B3A7640000"]);
  const gameSigner = await hre.ethers.getSigner(gameAddr);
  await sdgnrs.connect(gameSigner).transferFromPool_g106128(Pool.Reward, recipient, amount);
  await hre.network.provider.request({ method: "hardhat_stopImpersonatingAccount", params: [gameAddr] });
  // Admit a gambling burn using the authenticated current-day parity word.
  await seedDailyWord(game, await game.currentDayView_g542950(), BigInt("0x" + "de".repeat(32)));
}

// Helper: set game level via storage slot 0 (level is at offset 18, 3 bytes)
async function setGameLevel(game, level) {
  const gameAddr = await game.getAddress();
  const slot0 = await hre.ethers.provider.getStorage(gameAddr, 0);
  const slot0Bn = BigInt(slot0);
  // Clear bytes [18..20] (level field) and write new value
  const mask = ~(0xFFFFFFn << 144n); // 18 bytes * 8 = 144 bits
  const newSlot0 = (slot0Bn & mask) | (BigInt(level) << 144n);
  await hre.ethers.provider.send("hardhat_setStorageAt", [
    gameAddr,
    "0x0",
    "0x" + newSlot0.toString(16).padStart(64, "0"),
  ]);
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

  // ===========================================================================
  // 1. Constructor / Initial State
  // ===========================================================================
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

    it("sDGNRS contract holds matching sDGNRS balance", async function () {
      const { dgnrs, sdgnrs } = await loadFixture(deployFundedFullProtocol);
      const dgnrsAddr = await dgnrs.getAddress();
      const dgnrsSupply = await dgnrs.totalSupply();
      expect(await sdgnrs.balanceOf(dgnrsAddr)).to.equal(dgnrsSupply);
    });
  });

  // ===========================================================================
  // 2. ERC20 Functions
  // ===========================================================================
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

    // Coverage gap: transfer to self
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
  // 3. unwrapTo (Vault Only)
  // ===========================================================================
  describe("unwrapTo", function () {
    it("the vault unwraps its DGNRS to soulbound sDGNRS for a recipient, through its owner", async function () {
      const { dgnrs, sdgnrs, vault, deployer, alice } = await loadFixture(deployFullProtocol);
      const amount = dgnrsUnits("1000");
      const vaultAddr = await vault.getAddress();

      const vaultBefore = await dgnrs.balanceOf(vaultAddr);
      const supplyBefore = await dgnrs.totalSupply();
      await ownerAction(vault.connect(deployer), "dgnrsUnwrapTo", [alice.address, amount]);

      // The vault's DGNRS decreased
      expect(await dgnrs.balanceOf(vaultAddr)).to.equal(vaultBefore - amount);
      // DGNRS totalSupply decreased (burned)
      expect(await dgnrs.totalSupply()).to.equal(supplyBefore - amount);
      // Alice received soulbound sDGNRS
      expect(await sdgnrs.balanceOf(alice.address)).to.equal(amount);
    });

    it("emits UnwrapTo event", async function () {
      const { dgnrs, vault, deployer, alice } = await loadFixture(deployFullProtocol);
      const amount = dgnrsUnits("1000");
      const tx = await ownerAction(vault.connect(deployer), "dgnrsUnwrapTo", [alice.address, amount]);
      const ev = await getEvent(tx, dgnrs, "UnwrapTo");
      expect(ev.args.recipient).to.equal(alice.address);
      expect(ev.args.amount).to.equal(amount);
    });

    it("reverts when called by anything but the vault, even the vault owner's own account", async function () {
      const { dgnrs, deployer, alice } = await loadFixture(deployFundedFullProtocol);
      await expect(
        dgnrs.connect(alice).unwrapTo(alice.address, dgnrsUnits("100"))
      ).to.be.revertedWithCustomError(dgnrs, "Unauthorized");
      await expect(
        dgnrs.connect(deployer).unwrapTo(deployer.address, dgnrsUnits("100"))
      ).to.be.revertedWithCustomError(dgnrs, "Unauthorized");
    });

    it("the vault refuses a caller that is not the vault owner", async function () {
      const { vault, alice } = await loadFixture(deployFullProtocol);
      await expect(
        vault.connect(alice).dgnrsUnwrapTo(alice.address, dgnrsUnits("100"))
      ).to.be.revertedWithCustomError(vault, "NotVaultOwner");
    });

    it("reverts on zero address recipient", async function () {
      const { dgnrs, vault, deployer } = await loadFixture(deployFullProtocol);
      await expect(
        ownerAction(vault.connect(deployer), "dgnrsUnwrapTo", [ZERO_ADDRESS, dgnrsUnits("100")])
      ).to.be.revertedWithCustomError(dgnrs, "ZeroAddress");
    });

    it("reverts when amount exceeds balance", async function () {
      const { dgnrs, vault, deployer, alice } = await loadFixture(deployFullProtocol);
      // Hold less than the 40B lifetime cap, so the balance check is the one that fires.
      await ownerAction(vault.connect(deployer), "sweepToken", [await dgnrs.getAddress(), alice.address, 20_000_000_000n * dgnrsUnits("1")]);
      const bal = await dgnrs.balanceOf(await vault.getAddress());
      await expect(
        ownerAction(vault.connect(deployer), "dgnrsUnwrapTo", [deployer.address, bal + 1n])
      ).to.be.revertedWithCustomError(dgnrs, "Insufficient");
    });

    it("reverts past the 40B lifetime cap and reports the running total", async function () {
      const { dgnrs, vault, deployer, alice } = await loadFixture(deployFullProtocol);
      const cap = CREATOR_TOTAL / 5n;
      await ownerAction(vault.connect(deployer), "dgnrsUnwrapTo", [alice.address, cap]);
      expect(await dgnrs.totalUnwrapped()).to.equal(cap);
      await expect(
        ownerAction(vault.connect(deployer), "dgnrsUnwrapTo", [alice.address, dgnrsUnits("1")])
      ).to.be.revertedWithCustomError(dgnrs, "UnwrapCapExceeded");
    });

    it("reverts on zero amount", async function () {
      const { dgnrs, vault, deployer, alice } = await loadFixture(deployFullProtocol);
      await expect(
        ownerAction(vault.connect(deployer), "dgnrsUnwrapTo", [alice.address, 0n])
      ).to.be.revertedWithCustomError(dgnrs, "UnwrapTooSmall");
    });

    it("reverts when unwrap amount is below one whole token", async function () {
      const { dgnrs, vault, deployer, alice } = await loadFixture(deployFullProtocol);
      await expect(
        ownerAction(vault.connect(deployer), "dgnrsUnwrapTo", [alice.address, dgnrsUnits("1") - 1n])
      ).to.be.revertedWithCustomError(dgnrs, "UnwrapTooSmall");
    });

    it("allows exactly one whole token to be unwrapped", async function () {
      const { sdgnrs, vault, deployer, alice } = await loadFixture(deployFullProtocol);
      await ownerAction(vault.connect(deployer), "dgnrsUnwrapTo", [alice.address, dgnrsUnits("1")]);
      expect(await sdgnrs.balanceOf(alice.address)).to.equal(dgnrsUnits("1"));
    });
  });

  // ===========================================================================
  // 4. Burn (through to sDGNRS)
  // ===========================================================================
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

    it("DGNRS totalSupply decreases after burn", async function () {
      const { dgnrs, deployer } = await loadFixture(deployFundedWithGameOver);
      const supplyBefore = await dgnrs.totalSupply();
      const amount = dgnrsUnits("1000");
      await dgnrs.connect(deployer).burn(amount);
      expect(await dgnrs.totalSupply()).to.equal(supplyBefore - amount);
    });

    it("sDGNRS totalSupply also decreases (underlying burned)", async function () {
      const { dgnrs, sdgnrs, deployer } = await loadFixture(deployFundedWithGameOver);
      const sSupplyBefore = await sdgnrs.totalSupply();
      const amount = dgnrsUnits("1000");
      await dgnrs.connect(deployer).burn(amount);
      expect(await sdgnrs.totalSupply()).to.equal(sSupplyBefore - amount);
    });

    it("emits BurnThrough event", async function () {
      const { dgnrs, deployer } = await loadFixture(deployFundedWithGameOver);
      const tx = await dgnrs.connect(deployer).burn(dgnrsUnits("1000"));
      const ev = await getEvent(tx, dgnrs, "BurnThrough");
      expect(ev.args.from).to.equal(deployer.address);
      expect(ev.args.amount).to.equal(dgnrsUnits("1000"));
    });

    it("burn with stETH backing forwards stETH proportionally", async function () {
      const { dgnrs, sdgnrs, game, mockStETH, deployer, alice } = await loadFixture(deployFundedWithGameOver);
      const amount = dgnrsUnits("100000");
      await dgnrs.connect(deployer).transfer(alice.address, amount);

      // Deposit stETH into sDGNRS via game
      const gameAddr = await game.getAddress();
      const sdgnrsAddr = await sdgnrs.getAddress();
      await mockStETH.connect(deployer).mint(gameAddr, eth("10"));
      await hre.network.provider.request({ method: "hardhat_impersonateAccount", params: [gameAddr] });
      await hre.ethers.provider.send("hardhat_setBalance", [gameAddr, "0xDE0B6B3A7640000"]);
      const gameSigner = await hre.ethers.getSigner(gameAddr);
      await mockStETH.connect(gameSigner).approve(sdgnrsAddr, eth("10"));
      await sdgnrs.connect(gameSigner).depositSteth(eth("10"));
      await hre.network.provider.request({ method: "hardhat_stopImpersonatingAccount", params: [gameAddr] });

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

    // FLIP burn path not testable without fixture modification — fixture deploys
    // FLIP (COIN contract) but no FLIP is deposited/transferred to sDGNRS.
    // FLIP backing arrives via manual transfers or coinflip claimables which
    // require game state that the unit test fixture does not set up.
  });

  // ===========================================================================
  // 5. previewBurnValue
  // ===========================================================================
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

  // ===========================================================================
  // 6. sDGNRS soulbound enforcement
  // ===========================================================================
  describe("sDGNRS soulbound enforcement", function () {
    it("sDGNRS has no transfer function", async function () {
      const { sdgnrs } = await loadFixture(deployFundedFullProtocol);
      // sDGNRS should not have a transfer function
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

    it("wrapperTransferTo reverts when called by non-DGNRS contract", async function () {
      const { sdgnrs, alice } = await loadFixture(deployFundedFullProtocol);
      await expect(
        sdgnrs.connect(alice).wrapperTransferTo(alice.address, dgnrsUnits("1"))
      ).to.be.revertedWithCustomError(sdgnrs, "Unauthorized");
    });
  });

  // ===========================================================================
  // 7. sDGNRS new features
  // ===========================================================================
  describe("sDGNRS new features", function () {
    it("burnAtGameOver: reverts for non-game caller", async function () {
      const { sdgnrs, alice } = await loadFixture(deployFundedFullProtocol);
      await expect(
        sdgnrs.connect(alice).burnAtGameOver()
      ).to.be.revertedWithCustomError(sdgnrs, "Unauthorized");
    });

    it("burnAtGameOver: game can burn all pool tokens and the unvested DGNRS", async function () {
      const { sdgnrs, dgnrs, game } = await loadFixture(deployFundedFullProtocol);
      const gameAddr = await game.getAddress();
      const sdgnrsAddr = await sdgnrs.getAddress();

      await hre.network.provider.request({ method: "hardhat_impersonateAccount", params: [gameAddr] });
      await hre.ethers.provider.send("hardhat_setBalance", [gameAddr, "0xDE0B6B3A7640000"]);
      const gameSigner = await hre.ethers.getSigner(gameAddr);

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

      await hre.network.provider.request({ method: "hardhat_stopImpersonatingAccount", params: [gameAddr] });
    });

    it("gameAdvance is permissionless", async function () {
      const { sdgnrs, alice } = await loadFixture(deployFundedFullProtocol);
      await advanceToNextDay();
      // Alice has no sDGNRS — should still work
      await expect(sdgnrs.connect(alice).gameAdvance(0)).to.not.be.reverted;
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

    // resolveCoinflips removed — sDGNRS flips now resolve daily in processCoinflipPayouts
  });

  // ===========================================================================
  // 8. Supply accounting
  // ===========================================================================
  describe("Supply accounting", function () {
    it("DGNRS supply + sDGNRS wrapper balance stay in sync", async function () {
      const { dgnrs, sdgnrs, vault, deployer, alice } = await loadFixture(deployWithGameOver);
      const dgnrsAddr = await dgnrs.getAddress();
      // The vault holds the DGNRS: hand the deployer a burnable balance through the vault's door.
      await ownerAction(vault.connect(deployer), "sweepToken", [dgnrsAddr, deployer.address, dgnrsUnits("1000")]);

      // Initial state
      const dgnrsSupply0 = await dgnrs.totalSupply();
      const wrapperBal0 = await sdgnrs.balanceOf(dgnrsAddr);
      expect(dgnrsSupply0).to.equal(wrapperBal0);

      // After unwrapTo — both decrease by same amount
      const unwrapAmt = dgnrsUnits("5000");
      await ownerAction(vault.connect(deployer), "dgnrsUnwrapTo", [alice.address, unwrapAmt]);
      const dgnrsSupply1 = await dgnrs.totalSupply();
      const wrapperBal1 = await sdgnrs.balanceOf(dgnrsAddr);
      expect(dgnrsSupply1).to.equal(wrapperBal1);
      expect(dgnrsSupply1).to.equal(dgnrsSupply0 - unwrapAmt);

      // After burn — both decrease by same amount
      const burnAmt = dgnrsUnits("1000");
      await dgnrs.connect(deployer).burn(burnAmt);
      const dgnrsSupply2 = await dgnrs.totalSupply();
      const wrapperBal2 = await sdgnrs.balanceOf(dgnrsAddr);
      expect(dgnrsSupply2).to.equal(wrapperBal2);
      expect(dgnrsSupply2).to.equal(dgnrsSupply1 - burnAmt);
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
