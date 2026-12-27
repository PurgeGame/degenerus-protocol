import { ownerAction } from "../helpers/deployFixture.js";
import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import { expect } from "chai";
import hre from "hardhat";
import {
  deployFullProtocol,
  restoreAddresses,
} from "../helpers/deployFixture.js";
import {
  eth,
  ZERO_BYTES32,
} from "../helpers/testUtils.js";

describe("DegenerusAdmin", function () {
  after(() => restoreAddresses());

  describe("Initial state", function () {
    it("coordinator is set to VRF coordinator address", async function () {
      const { admin, mockVRF } = await loadFixture(deployFullProtocol);
      const vrfAddr = await mockVRF.getAddress();
      expect(await admin.coordinator()).to.equal(vrfAddr);
    });

    it("vrfKeyHash is set (non-zero)", async function () {
      const { admin } = await loadFixture(deployFullProtocol);
      const hash = await admin.vrfKeyHash();
      expect(hash).to.not.equal(ZERO_BYTES32);
    });
  });

  describe("VRF Governance", function () {
    it("vote reverts ProposalNotActive when the proposal does not exist (active-proposal precondition runs before any stall logic)", async function () {
      const { admin, deployer } = await loadFixture(deployFullProtocol);
      await expect(
        admin.connect(deployer).vote(1, true)
      ).to.be.revertedWithCustomError(admin, "ProposalNotActive");
    });

    it("votingSupply excludes the undistributed pools and wrapper allocation at genesis", async function () {
      const { sdgnrs } = await loadFixture(deployFullProtocol);
      const supply = await sdgnrs.votingSupply();
      expect(supply).to.equal(0n);
    });

    it("threshold returns zero for a non-existent proposal", async function () {
      const { admin } = await loadFixture(deployFullProtocol);
      // Threshold for non-existent proposal: createdAt=0, elapsed=block.timestamp (huge) → 0
      // This is expected — expired proposals have 0 threshold
      expect(await admin.threshold(0)).to.equal(0);
    });

    it("proposalCount starts at 0", async function () {
      const { admin } = await loadFixture(deployFullProtocol);
      expect(await admin.proposalCount()).to.equal(0n);
    });

  });

  describe("swapGameEthForStEth", function () {
    it("rejects zero and the governance executor as recipients", async function () {
      const { admin, deployer, ownerGovernance } = await loadFixture(deployFullProtocol);
      for (const recipient of [hre.ethers.ZeroAddress, await ownerGovernance.getAddress()]) {
        await expect(ownerAction(admin.connect(deployer), "swapGameEthForStEth", [recipient], {value: eth("1")}))
          .to.be.revertedWithCustomError(admin, "InvalidRecipient");
      }
    });
    it("reverts when called by non-owner", async function () {
      const { admin, alice } = await loadFixture(deployFullProtocol);
      await expect(
        admin.connect(alice).swapGameEthForStEth(await (admin.connect(alice)).runner.getAddress(), { value: eth("1") })
      ).to.be.revertedWithCustomError(admin, "NotOwner");
    });

    it("reverts when msg.value is zero", async function () {
      const { admin, deployer } = await loadFixture(deployFullProtocol);
      await expect(
        ownerAction(admin.connect(deployer), "swapGameEthForStEth", [await (admin.connect(deployer)).runner.getAddress()], { value: 0n })
      ).to.be.revertedWithCustomError(admin, "InvalidAmount");
    });
  });
});
