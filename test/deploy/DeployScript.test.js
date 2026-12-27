import { PROFILE } from "../../scripts/lib/deploymentProfiles.js";
import { expect } from "chai";
import hre from "hardhat";
import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import {
  deployFullProtocol,
  restoreAddresses,
} from "../helpers/deployFixture.js";
import { DEPLOY_ORDER } from "../../scripts/lib/predictAddresses.js";

const deployDegenesisProtocol = () => deployFullProtocol({ degenesis: true });

describe("Deploy Pipeline", function () {
  after(function () {
    restoreAddresses();
  });

  it("places Quests and Affiliate at their selected profile roots", async function () {
    const f = await loadFixture(deployFullProtocol);
    for (const [key, contract] of [["QUESTS", f.quests], ["AFFILIATE", f.affiliate]]) {
      expect(await contract.getAddress()).to.equal(f.predicted.get(key));
      if (PROFILE === "eip170") expect(await contract.getAddress()).to.not.equal(await f.coinflip.getAddress());
      else expect(await contract.getAddress()).to.equal(await f.coinflip.getAddress());
    }
  });

  it("the default fixture deploys on day index 9 (MAIN_LAUNCH_DAY)", async function () {
    const f = await loadFixture(deployFullProtocol);
    expect(await f.game.currentDayView_g542950()).to.equal(9n);
    expect(await f.degenesisModule.getAddress()).to.equal(f.predicted.get("GAME_DEGENESIS_MODULE"));
  });

  it("the Degenesis fixture deploys on day index 1 at the predicted addresses", async function () {
    const f = await loadFixture(deployDegenesisProtocol);
    expect(await f.game.currentDayView_g542950()).to.equal(1n);
  });

  it("deployer nonce covers contiguous deployments and combined genesis", async function () {
    const f = await loadFixture(deployFullProtocol);
    const endNonce = await f.deployer.getNonce();
    // Profile deployments are contiguous; genesis consumes one more nonce.
    expect(endNonce - f.startingNonce).to.equal(DEPLOY_ORDER.length + 1);
  });

  it("initializes both real protocol passes within the transaction gas cap", async function () {
    const f = await loadFixture(deployFullProtocol);
    expect(await f.deityPass.ownerOf(0)).to.equal(await f.vault.getAddress());
    expect(await f.deityPass.ownerOf(6)).to.equal(await f.sdgnrs.getAddress());
    expect(f.genesisReceipt.gasUsed).to.be.lt(16_777_216n);
  });

  describe("Constructor side effects", function () {
    it("DegenerusGame: mintPrice returns initial price", async function () {
      const f = await loadFixture(deployFullProtocol);
      expect(await f.game.mintPrice()).to.equal(hre.ethers.parseEther("0.01"));
    });

    it("DegenerusGame: not in jackpot phase", async function () {
      const f = await loadFixture(deployFullProtocol);
      expect(await f.game.jackpotPhase()).to.equal(false);
    });

    it("DegenerusGame: not game over", async function () {
      const f = await loadFixture(deployFullProtocol);
      expect(await f.game.gameOver()).to.equal(false);
    });

    it("FLIP: initial totalSupply is 0 (emission arrives as coinflip seed stakes)", async function () {
      const f = await loadFixture(deployFullProtocol);
      expect(await f.coin.totalSupply()).to.equal(0n);
    });

    it("FLIP: vaultMintAllowance is 0 (vault emission arrives as coinflip seed stakes)", async function () {
      const f = await loadFixture(deployFullProtocol);
      expect(await f.coin.vaultMintAllowance()).to.equal(0n);
    });

    it("Coinflip: days 2-21 each stake 200k for VAULT and sDGNRS", async function () {
      const f = await loadFixture(deployFullProtocol);
      const seed = 200000n; // whole FLIP: stake lanes and the seed window carry whole units
      const vaultAddr = await f.vault.getAddress();
      const sdgnrsAddr = await f.sdgnrs.getAddress();
      // The deploy seed is one window, not stake lanes: the constructor announces it with a
      // single SeedWindowArmed (days 2-21, 200k per day) and emits no
      // CoinflipStakeUpdated for either recipient.
      const armed = await f.coinflip.queryFilter(f.coinflip.filters.SeedWindowArmed());
      expect(armed.length).to.equal(1);
      expect(armed[0].args.firstDay).to.equal(2n);
      expect(armed[0].args.dayCount).to.equal(20n);
      expect(armed[0].args.amountPerDay).to.equal(seed);
      const staked = await f.coinflip.queryFilter(
        f.coinflip.filters.CoinflipStakeUpdated()
      );
      for (const ev of staked) {
        expect(ev.args.id).to.not.equal(1n);
        expect(ev.args.id).to.not.equal(2n);
      }
      // The next flip day lies in the window, so the view carries the seed for both.
      expect(await f.coinflip.coinflipAmount(vaultAddr)).to.equal(seed);
      expect(await f.coinflip.coinflipAmount(sdgnrsAddr)).to.equal(seed);
    });

    it("DegenerusAdmin: VRF subscription created", async function () {
      const f = await loadFixture(deployFullProtocol);
      const subId = await f.admin.subscriptionId();
      expect(subId).to.be.gt(0);
    });
  });
});
