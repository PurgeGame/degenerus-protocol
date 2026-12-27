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
  advanceToNextDay,
  getEvent,
  ZERO_ADDRESS,
} from "../helpers/testUtils.js";
import {
  impersonate,
  stopImpersonating,
  giveSDGNRS as giveRewardSDGNRS,
} from "../helpers/charityFixture.js";

// Pool enum mapping (from DGNRS.sol)
const dgnrsUnits = (value) => hre.ethers.parseUnits(value, 12);

const Pool = { Whale: 0, Affiliate: 1, Lootbox: 2, Reward: 3, Degenesis: 4 };

// Distribution constants from contract
const INITIAL_SUPPLY = 1_000_000_000_000n * dgnrsUnits("1"); // 1 trillion

// Helper: give a player sDGNRS from the Reward pool
async function giveSDGNRS(sdgnrs, game, recipient, amount) {
  // Redemptions are keyed by wallet ID, so a burning holder must be registered.
  await giveWalletId(game, recipient);
  await giveRewardSDGNRS(sdgnrs, await game.getAddress(), recipient, amount);
  // Admit a gambling burn using the authenticated current-day parity word.
  await seedDailyWord(game, await game.currentDayView_g542950(), BigInt("0x" + "de".repeat(32)));
}

// Fund sDGNRS's Game claimable (wallet ID 2) in tandem with claimablePool and the Game's ETH.
// Live redemption legs draw only from the Game, so no ETH is sent through sDGNRS.
const BALANCES_PACKED_SLOT = 6n;
const CLAIMABLE_POOL_SLOT = 1n;
async function fundGameClaimableForSdgnrs(gameAddr, _sdgnrsAddr, amount) {
  const word = (v) => hre.ethers.toBeHex(v, 32);
  const balanceSlot = hre.ethers.keccak256(
    hre.ethers.AbiCoder.defaultAbiCoder().encode(["uint256", "uint256"], [2n, BALANCES_PACKED_SLOT])
  );
  const packed = BigInt(await hre.ethers.provider.getStorage(gameAddr, balanceSlot));
  await hre.network.provider.send("hardhat_setStorageAt", [gameAddr, balanceSlot, word(packed + amount)]);
  const poolWord = BigInt(await hre.ethers.provider.getStorage(gameAddr, hre.ethers.toBeHex(CLAIMABLE_POOL_SLOT, 32)));
  await hre.network.provider.send("hardhat_setStorageAt", [
    gameAddr,
    hre.ethers.toBeHex(CLAIMABLE_POOL_SLOT, 32),
    word(poolWord + (amount << 128n)),
  ]);
  const balance = await hre.ethers.provider.getBalance(gameAddr);
  await hre.ethers.provider.send("hardhat_setBalance", [gameAddr, hre.ethers.toBeHex(balance + amount)]);
}

async function assertBurnAdmitted(sdgnrs, amount) {
  const [value] = await sdgnrs.previewBurnValue(amount);
  expect(value, "fixture must clear the production redemption minimum").to.be.gte(eth("0.01"));
}

describe("DGNRS", function () {
  after(() => restoreAddresses());

  // ---------------------------------------------------------------------------
  // 1. Constructor / Initial State
  // ---------------------------------------------------------------------------
  describe("Initial state", function () {
    it("token name is 'Degenerus Protocol Revenue and Governance Token'", async function () {
      const { sdgnrs } = await loadFixture(deployFullProtocol);
      expect(await sdgnrs.name()).to.equal("Degenerus Protocol Revenue and Governance Token");
    });

    it("token symbol is 'sDGNRS'", async function () {
      const { sdgnrs } = await loadFixture(deployFullProtocol);
      expect(await sdgnrs.symbol()).to.equal("sDGNRS");
    });

    it("token decimals is 12", async function () {
      const { sdgnrs } = await loadFixture(deployFullProtocol);
      expect(await sdgnrs.decimals()).to.equal(12n);
    });
  });

  // ---------------------------------------------------------------------------
  // 2. transferFromPool_g106128 (game-only)
  // ---------------------------------------------------------------------------
  describe("transferFromPool_g106128", function () {
    it("reverts when called by non-game address", async function () {
      const { sdgnrs, alice } = await loadFixture(deployFullProtocol);
      await expect(
        sdgnrs
          .connect(alice)
          .transferFromPool_g106128(Pool.Reward, alice.address, dgnrsUnits("100"))
      ).to.be.revertedWithCustomError(sdgnrs, "Unauthorized");
    });

    it("game contract can transfer from pool to recipient", async function () {
      const { sdgnrs, game, alice } = await loadFixture(deployFullProtocol);
      const gameAddr = await game.getAddress();

      const gameSigner = await impersonate(gameAddr);

      const poolBefore = await sdgnrs.poolBalance(Pool.Reward);
      const amount = dgnrsUnits("100");
      const tx = await sdgnrs
        .connect(gameSigner)
        .transferFromPool_g106128(Pool.Reward, alice.address, amount);

      const ev = await getEvent(tx, sdgnrs, "PoolTransfer");
      expect(ev.args.pool).to.equal(BigInt(Pool.Reward));
      expect(ev.args.to).to.equal(alice.address);
      expect(ev.args.amount).to.equal(amount);

      const poolAfter = await sdgnrs.poolBalance(Pool.Reward);
      expect(poolAfter).to.equal(poolBefore - amount);
      expect(await sdgnrs.balanceOf(alice.address)).to.equal(amount);

      await stopImpersonating(gameAddr);
    });

    it("transfers only available amount when requested exceeds pool", async function () {
      const { sdgnrs, game, alice } = await loadFixture(deployFullProtocol);
      const gameAddr = await game.getAddress();
      const gameSigner = await impersonate(gameAddr);

      const poolBal = await sdgnrs.poolBalance(Pool.Reward);
      // Request more than available
      const tx = await sdgnrs
        .connect(gameSigner)
        .transferFromPool_g106128(Pool.Reward, alice.address, poolBal * 2n);
      const ev = await getEvent(tx, sdgnrs, "PoolTransfer");
      // Should transfer only the available amount
      expect(ev.args.amount).to.equal(poolBal);

      await stopImpersonating(gameAddr);
    });

    it("returns 0 when amount is 0", async function () {
      const { sdgnrs, game, alice } = await loadFixture(deployFullProtocol);
      const gameAddr = await game.getAddress();
      const gameSigner = await impersonate(gameAddr);

      const transferred = await sdgnrs
        .connect(gameSigner)
        .transferFromPool_g106128.staticCall(Pool.Reward, alice.address, 0n);
      expect(transferred).to.equal(0n);

      await stopImpersonating(gameAddr);
    });

    it("reverts when recipient is zero address", async function () {
      const { sdgnrs, game } = await loadFixture(deployFullProtocol);
      const gameAddr = await game.getAddress();
      const gameSigner = await impersonate(gameAddr);

      await expect(
        sdgnrs
          .connect(gameSigner)
          .transferFromPool_g106128(Pool.Whale, ZERO_ADDRESS, dgnrsUnits("100"))
      ).to.be.revertedWithCustomError(sdgnrs, "ZeroAddress");

      await stopImpersonating(gameAddr);
    });
  });

  // ---------------------------------------------------------------------------
  // 7. burnAtGameOver (game-only, game over)
  // ---------------------------------------------------------------------------

  describe("burnAtGameOver", function () {
    it("reverts when called by non-game address", async function () {
      const { sdgnrs, alice } = await loadFixture(deployFullProtocol);
      await expect(
        sdgnrs.connect(alice).burnAtGameOver()
      ).to.be.revertedWithCustomError(sdgnrs, "Unauthorized");
    });

    it("game can burn remaining pool tokens and the unvested DGNRS", async function () {
      const { sdgnrs, dgnrs, game } = await loadFixture(deployFullProtocol);
      const gameAddr = await game.getAddress();
      const gameSigner = await impersonate(gameAddr);

      const sdgnrsAddr = await sdgnrs.getAddress();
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
  });

  // ---------------------------------------------------------------------------
  // 8. depositSteth (game-only)
  // ---------------------------------------------------------------------------
  describe("depositSteth", function () {
    it("reverts when called by non-game address", async function () {
      const { sdgnrs, alice } = await loadFixture(deployFullProtocol);
      await expect(
        sdgnrs.connect(alice).depositSteth(eth("1"))
      ).to.be.revertedWithCustomError(sdgnrs, "Unauthorized");
    });

    it("game can deposit stETH", async function () {
      const { sdgnrs, game, mockStETH, deployer } = await loadFixture(
        deployFullProtocol
      );
      const gameAddr = await game.getAddress();
      const sdgnrsAddr = await sdgnrs.getAddress();

      // Mint stETH to game
      await mockStETH.connect(deployer).mint(gameAddr, eth("5"));

      const gameSigner = await impersonate(gameAddr);

      // Approve sdgnrs to pull stETH
      await mockStETH.connect(gameSigner).approve(sdgnrsAddr, eth("5"));

      const tx = await sdgnrs.connect(gameSigner).depositSteth(eth("5"));
      const ev = await getEvent(tx, sdgnrs, "Deposit");
      expect(ev.args.stethAmount).to.equal(eth("5"));

      await stopImpersonating(gameAddr);
    });

    it("depositSteth with zero amount succeeds as no-op", async function () {
      const { sdgnrs, game, mockStETH, deployer } = await loadFixture(
        deployFullProtocol
      );
      const gameAddr = await game.getAddress();
      const sdgnrsAddr = await sdgnrs.getAddress();

      const gameSigner = await impersonate(gameAddr);

      // Approve 0 stETH (mockStETH.transferFrom(game, sdgnrs, 0) should succeed)
      await mockStETH.connect(gameSigner).approve(sdgnrsAddr, 0n);

      const tx = await sdgnrs.connect(gameSigner).depositSteth(0n);
      const ev = await getEvent(tx, sdgnrs, "Deposit");
      // Zero amount emitted — no-op deposit
      expect(ev.args.stethAmount).to.equal(0n);

      await stopImpersonating(gameAddr);
    });
  });

  // ---------------------------------------------------------------------------
  // 9. ETH receive (game-only)
  // ---------------------------------------------------------------------------
  describe("receive (ETH deposit)", function () {
    it("reverts when ETH sent by non-game address", async function () {
      const { sdgnrs, alice } = await loadFixture(deployFullProtocol);
      const sdgnrsAddr = await sdgnrs.getAddress();
      await expect(
        alice.sendTransaction({ to: sdgnrsAddr, value: eth("1") })
      ).to.be.revertedWithCustomError(sdgnrs, "Unauthorized");
    });

    it("game can send ETH to sdgnrs contract", async function () {
      const { sdgnrs, game } = await loadFixture(deployFullProtocol);
      const gameAddr = await game.getAddress();
      const sdgnrsAddr = await sdgnrs.getAddress();

      const gameSigner = await impersonate(gameAddr);

      const tx = await gameSigner.sendTransaction({
        to: sdgnrsAddr,
        value: eth("1"),
      });
      const ev = await getEvent(tx, sdgnrs, "Deposit");
      expect(ev.args.ethAmount).to.equal(eth("1"));

      await stopImpersonating(gameAddr);
    });
  });

  // ---------------------------------------------------------------------------
  // 10. burn (proportional claim)
  // ---------------------------------------------------------------------------
  describe("burn", function () {
    it("reverts when amount is zero", async function () {
      const { sdgnrs, alice } = await loadFixture(deployFullProtocol);
      await expect(
        sdgnrs.connect(alice).burn(0n)
      ).to.be.revertedWithCustomError(sdgnrs, "Insufficient");
    });

    it("reverts when amount exceeds balance", async function () {
      const { sdgnrs, alice } = await loadFixture(deployFullProtocol);
      // Alice has no tokens
      await expect(
        sdgnrs.connect(alice).burn(dgnrsUnits("1"))
      ).to.be.revertedWithCustomError(sdgnrs, "Insufficient");
    });

    it("burn with ETH backing records unpriced batch tokens", async function () {
      const { sdgnrs, game, alice } = await loadFixture(deployFullProtocol);
      const sdgnrsAmount = INITIAL_SUPPLY / 100n;
      await giveSDGNRS(sdgnrs, game, alice.address, sdgnrsAmount);

      const gameAddr = await game.getAddress();
      const sdgnrsAddr = await sdgnrs.getAddress();

      // Include Game claimable in the estimated backing; burning does not pull it.
      await fundGameClaimableForSdgnrs(gameAddr, sdgnrsAddr, eth("100"));

      // Burn — during active game this enters the gambling path (RedemptionSubmitted).
      // Tokens burn immediately; the next request fixes their proportional payout base.
      await assertBurnAdmitted(sdgnrs, sdgnrsAmount);
      const tx = await sdgnrs.connect(alice).burn(sdgnrsAmount);

      const ev = await getEvent(tx, sdgnrs, "RedemptionSubmitted");
      expect(ev.args.player).to.equal(await game.walletIdOf_g3120(alice.address));
      expect(ev.args.sdgnrsAmount).to.equal(sdgnrsAmount);
      // Pricing and reservation happen when the next live request closes this batch.
      expect(ev.args.batchId).to.equal((await sdgnrs.redemptionBatchState()).openBatch);
      const pending = await sdgnrs.pendingRedemptions(await game.walletIdOf_g3120(alice.address), ev.args.batchId);
      expect(pending.tokens).to.equal(sdgnrsAmount);
      expect(await sdgnrs.pendingRedemptionEthValue()).to.equal(0n);
    });

    it("burn with stETH backing records unpriced batch tokens", async function () {
      const { sdgnrs, game, mockStETH, deployer, alice } = await loadFixture(deployFullProtocol);
      const sdgnrsAmount = INITIAL_SUPPLY / 100n;
      await giveSDGNRS(sdgnrs, game, alice.address, sdgnrsAmount);

      // Deposit stETH into sDGNRS via game
      const gameAddr = await game.getAddress();
      const sdgnrsAddr = await sdgnrs.getAddress();
      await mockStETH.connect(deployer).mint(gameAddr, eth("10"));
      const gameSigner = await impersonate(gameAddr);
      await mockStETH.connect(gameSigner).approve(sdgnrsAddr, eth("10"));
      await sdgnrs.connect(gameSigner).depositSteth(eth("10"));
      await stopImpersonating(gameAddr);

      // Live redemption legs pay only ETH and the Game reserve, so the live price leaves
      // stETH custody out until game over: with Game backing still unfunded it is zero.
      const [unfundedPreview] = await sdgnrs.previewBurnValue(sdgnrsAmount);
      expect(unfundedPreview).to.equal(0n);

      await fundGameClaimableForSdgnrs(gameAddr, sdgnrsAddr, eth("100"));
      const [valuePreview] = await sdgnrs.previewBurnValue(sdgnrsAmount);
      expect(valuePreview).to.be.gt(0n);

      // A live burn records raw tokens; stETH stays in custody until settlement.
      const stethBefore = await mockStETH.balanceOf(alice.address);
      await assertBurnAdmitted(sdgnrs, sdgnrsAmount);
      const tx = await sdgnrs.connect(alice).burn(sdgnrsAmount);
      const ev = await getEvent(tx, sdgnrs, "RedemptionSubmitted");
      expect(ev.args.player).to.equal(await game.walletIdOf_g3120(alice.address));
      expect(ev.args.sdgnrsAmount).to.equal(sdgnrsAmount);
      // The burn retains its holder share until request close.
      expect(ev.args.batchId).to.equal((await sdgnrs.redemptionBatchState()).openBatch);
      const pending = await sdgnrs.pendingRedemptions(await game.walletIdOf_g3120(alice.address), ev.args.batchId);
      expect(pending.tokens).to.equal(sdgnrsAmount);
      expect(await sdgnrs.pendingRedemptionEthValue()).to.equal(0n);
      // No immediate stETH transfer on the gambling path
      const stethAfter = await mockStETH.balanceOf(alice.address);
      expect(stethAfter).to.equal(stethBefore);
    });

    // FLIP burn path not testable without fixture modification — fixture does not
    // deposit FLIP into sDGNRS. FLIP backing arrives via manual transfers or
    // coinflip claimables which require game state the unit test fixture does not set up.
  });

  // ---------------------------------------------------------------------------
  // 11. previewBurnValue
  // ---------------------------------------------------------------------------
  describe("previewBurnValue", function () {
    it("returns zeros when amount is 0", async function () {
      const { sdgnrs } = await loadFixture(deployFullProtocol);
      const [ethOut, flipOut] = await sdgnrs.previewBurnValue(0n);
      expect(ethOut).to.equal(0n);
      expect(flipOut).to.equal(0n);
    });

    it("returns zeros when amount exceeds total supply", async function () {
      const { sdgnrs } = await loadFixture(deployFullProtocol);
      const [ethOut, flipOut] = await sdgnrs.previewBurnValue(
        INITIAL_SUPPLY * 2n
      );
      expect(ethOut).to.equal(0n);
      expect(flipOut).to.equal(0n);
    });

    it("proportional preview prices Game claimable and ignores custody ETH", async function () {
      const { sdgnrs, game, deployer } = await loadFixture(deployFullProtocol);
      const gameAddr = await game.getAddress();
      const sdgnrsAddr = await sdgnrs.getAddress();
      await hre.network.provider.request({
        method: "hardhat_impersonateAccount",
        params: [gameAddr],
      });
      // Set 1000 ETH balance to cover 100 ETH transfer + gas
      await hre.ethers.provider.send("hardhat_setBalance", [
        gameAddr,
        "0x3635C9ADC5DEA00000",
      ]);
      const gameSigner = await hre.ethers.getSigner(gameAddr);
      await gameSigner.sendTransaction({ to: sdgnrsAddr, value: eth("100") });
      await stopImpersonating(gameAddr);

      // Live pricing leaves sDGNRS's own ETH out until game over.
      const onePercent = INITIAL_SUPPLY / 100n;
      const [custodyOut] = await sdgnrs.previewBurnValue(onePercent);
      expect(custodyOut).to.equal(0n);

      // Preview for 1% of supply against 100 ETH of Game claimable
      await fundGameClaimableForSdgnrs(gameAddr, sdgnrsAddr, eth("100"));
      const [ethOut] = await sdgnrs.previewBurnValue(onePercent);
      // 1% of 100 ETH = 1 ETH
      expect(ethOut).to.be.closeTo(eth("1"), eth("0.01"));
    });
  });

  // ---------------------------------------------------------------------------
  // 12. flipReserve
  // ---------------------------------------------------------------------------
  describe("flipReserve", function () {
    it("returns 0 initially when no FLIP deposited", async function () {
      const { sdgnrs } = await loadFixture(deployFullProtocol);
      const reserve = await sdgnrs.flipReserve();
      expect(reserve).to.equal(0n);
    });
  });

  // ---------------------------------------------------------------------------
  // 11. gameAdvance (permissionless)
  // ---------------------------------------------------------------------------
  describe("gameAdvance", function () {
    it("anyone can call gameAdvance", async function () {
      const { sdgnrs, alice } = await loadFixture(deployFullProtocol);
      await advanceToNextDay();
      await expect(sdgnrs.connect(alice).gameAdvance(0)).to.not.be.reverted;
    });
  });

});
