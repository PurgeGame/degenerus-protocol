import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import { expect } from "chai";
import hre from "hardhat";
import {
  deployFullProtocol,
  restoreAddresses,
  ownerExecutor,
  ownerAction,
} from "../helpers/deployFixture.js";
import {
  advanceTime,
  getLastVRFRequestId,
  getEvents,
  getEvent,
  ZERO_ADDRESS,
  ZERO_BYTES32,
  errorAbi,
} from "../helpers/testUtils.js";
import { giveSDGNRS } from "../helpers/charityFixture.js";

describe("VRF Governance", function () {
  after(() => restoreAddresses());

  const ONE_DAY = 86400;

  async function createStall(hours) {
    await hre.ethers.provider.send("evm_increaseTime", [hours * 3600 + 1]);
    await hre.ethers.provider.send("evm_mine");
  }

  // Helper: drive the game through a full VRF day so lastVrfProcessed catches
  // up to ~now (VRF "recovery"), dropping the measured stall below threshold.
  // Mirrors GovernanceGating's advanceGameOneDay; deployer holds DGVE majority
  // so it clears the mint gate.
  async function recoverVrf(game, caller, mockVRF) {
    const before = await game.lastVrfProcessed();
    const previousRequest = await getLastVRFRequestId(mockVRF);
    let delivered = false;
    for (let i = 0; i < 128; i++) {
      const reqId = await getLastVRFRequestId(mockVRF);
      if (reqId > previousRequest) {
        const pending = await mockVRF.pendingRequests(reqId);
        if (!pending.fulfilled) {
          await mockVRF.fulfillRandomWords(reqId, 123456789n);
          delivered = true;
        }
      }
      if (delivered && await game.lastVrfProcessed() > before && !(await game.rngLocked())) return;
      await game.connect(caller).mineRun(0, { gasLimit: 12_000_000 });
    }
    throw new Error("VRF recovery did not request, deliver and apply a new daily word");
  }

  describe("propose", function () {
    it("admin path: DGVE holder can propose after 44h stall", async function () {
      const { admin, game, mockVRF, deployer } = await loadFixture(deployFullProtocol);
      const vrfAddr = await mockVRF.getAddress();
      const keyHash = hre.ethers.id("new-key");

      await createStall(45);

      const tx = await ownerAction(admin.connect(deployer), "propose", [vrfAddr, keyHash, 300000]);
      const ev = await getEvent(tx, admin, "ProposalCreated");
      expect(ev.args.proposalId).to.equal(1n);
      expect(ev.args.proposer).to.equal(1n);
      expect(ev.args.coordinator).to.equal(vrfAddr);
      expect(ev.args.callbackGasLimit).to.equal(300000n);
      expect(ev.args.keyHash).to.equal(keyHash);
      expect(ev.args.path).to.equal(0); // Admin path

      expect(await admin.proposalCount()).to.equal(1n);
    });

    it("reverts with NotStalled if VRF stall < 44h for admin", async function () {
      const { admin, game, mockVRF, deployer } = await loadFixture(deployFullProtocol);
      const vrfAddr = await mockVRF.getAddress();
      const keyHash = hre.ethers.id("new-key");

      await createStall(43);

      await expect(
        ownerAction(admin.connect(deployer), "propose", [vrfAddr, keyHash, 300000])
      ).to.be.revertedWithCustomError(admin, "NotStalled");
    });

    it("community path: reverts with NotStalled before 7d", async function () {
      const { admin, mockVRF, alice } = await loadFixture(deployFullProtocol);
      const vrfAddr = await mockVRF.getAddress();
      const keyHash = hre.ethers.id("new-key");

      // Even after 45h (past the admin threshold), non-DGVE holder needs 7d stall
      await createStall(45);

      await expect(
        admin.connect(alice).propose(vrfAddr, keyHash, 300000)
      ).to.be.revertedWithCustomError(admin, "NotStalled");
    });

    it("community path: reverts with InsufficientStake without sDGNRS", async function () {
      const { admin, mockVRF, alice } = await loadFixture(deployFullProtocol);
      const vrfAddr = await mockVRF.getAddress();
      const keyHash = hre.ethers.id("new-key");

      await createStall(7 * 24); // 7 days

      await expect(
        admin.connect(alice).propose(vrfAddr, keyHash, 300000)
      ).to.be.revertedWithCustomError(admin, "InsufficientStake");
    });

    it("reverts with ZeroAddress for zero coordinator", async function () {
      const { admin, deployer } = await loadFixture(deployFullProtocol);
      await expect(
        ownerAction(admin.connect(deployer), "propose", [ZERO_ADDRESS, hre.ethers.id("key"), 300000])
      ).to.be.revertedWithCustomError(admin, "ZeroAddress");
    });

    it("reverts with ZeroAddress for zero keyHash", async function () {
      const { admin, game, mockVRF, deployer } = await loadFixture(deployFullProtocol);
      await expect(
        ownerAction(admin.connect(deployer), "propose", [await mockVRF.getAddress(), ZERO_BYTES32, 300000])
      ).to.be.revertedWithCustomError(admin, "ZeroAddress");
    });

    it("reverts with ZeroAddress for zero callback gas limit", async function () {
      const { admin, mockVRF, deployer } = await loadFixture(deployFullProtocol);
      await expect(
        ownerAction(admin.connect(deployer), "propose", [await mockVRF.getAddress(), hre.ethers.id("key"), 0])
      ).to.be.revertedWithCustomError(admin, "ZeroAddress");
    });
  });

  describe("vote", function () {
    it("reverts with ProposalNotActive for non-existent proposal", async function () {
      const { admin, deployer } = await loadFixture(deployFullProtocol);

      await createStall(45);

      await expect(
        admin.connect(deployer).vote(999, true)
      ).to.be.revertedWithCustomError(admin, "ProposalNotActive");
    });

    it("zero-weight vote succeeds as poke but emits no VoteCast", async function () {
      const { admin, mockVRF, deployer, alice } = await loadFixture(deployFullProtocol);
      const vrfAddr = await mockVRF.getAddress();

      await createStall(45);
      await ownerAction(admin.connect(deployer), "propose", [vrfAddr, hre.ethers.id("key"), 300000]);

      // alice has no sDGNRS — vote succeeds as a poke (checks execute/kill) but no VoteCast
      const tx = await admin.connect(alice).vote(1, true);
      const events = await getEvents(tx, admin, "VoteCast");
      expect(events.length).to.equal(0, "No VoteCast event for zero-weight poke");
    });

    it("sub-token sDGNRS has zero VRF governance voting weight", async function () {
      const { admin, mockVRF, sdgnrs, game, deployer, alice, bob } =
        await loadFixture(deployFullProtocol);
      const vrfAddr = await mockVRF.getAddress();

      // Keep a nonzero whole-token snapshot so a dust vote cannot resolve by
      // virtue of a zero denominator.
      await giveSDGNRS(sdgnrs, game.target, bob.address, hre.ethers.parseUnits("1", 12));
      await giveSDGNRS(sdgnrs, game.target, alice.address, 1n);

      await createStall(45);
      await ownerAction(admin.connect(deployer), "propose", [vrfAddr, hre.ethers.id("key"), 300000]);

      const tx = await admin.connect(alice).vote(1, true);
      expect((await getEvents(tx, admin, "VoteCast")).length).to.equal(0);
      expect(await admin.voteWeight(1, alice.address)).to.equal(0n);
      expect((await admin.proposals(1))[7]).to.equal(0n);
    });
  });

  describe("threshold decay", function () {
    // [whole days since creation, threshold in bps]; 0 means expired.
    const ladder = [
      [0, 5000],
      [1, 5000],
      [2, 4000],
      [3, 3000],
      [4, 2000],
      [5, 1000],
      [6, 500],
      [7, 0],
    ];
    for (const [days, bps] of ladder) {
      it(`is ${bps} bps after ${days} days`, async function () {
        const { admin, mockVRF, deployer } = await loadFixture(deployFullProtocol);
        const vrfAddr = await mockVRF.getAddress();

        await createStall(45);
        await ownerAction(admin.connect(deployer), "propose", [vrfAddr, hre.ethers.id("key"), 300000]);

        if (days !== 0) await advanceTime(days * ONE_DAY);
        expect(await admin.threshold(1)).to.equal(bps);
      });
    }
  });

  describe("proposal expiry", function () {
    it("voting on an expired proposal reverts ProposalExpired", async function () {
      const { admin, game, mockVRF, deployer, sdgnrs } = await loadFixture(deployFullProtocol);
      const vrfAddr = await mockVRF.getAddress();

      await createStall(45);
      await ownerAction(admin.connect(deployer), "propose", [vrfAddr, hre.ethers.id("key"), 300000]);

      // Advance past 168h lifetime
      await advanceTime(7 * ONE_DAY + 1);

      await expect(
        admin.connect(deployer).vote(1, true)
      ).to.be.revertedWithCustomError(errorAbi("ProposalExpired()"), "ProposalExpired");
    });
  });

  describe("canExecute", function () {
    it("returns false for non-existent proposal", async function () {
      const { admin } = await loadFixture(deployFullProtocol);
      expect(await admin.canExecute(1)).to.equal(false);
    });
  });

  describe("votingSupply", function () {
    it("leaves out vault and GNRUS holdings", async function () {
      const { sdgnrs, game, vault, gnrus, alice } = await loadFixture(deployFullProtocol);
      const amount = hre.ethers.parseUnits("1000", 12);
      await giveSDGNRS(sdgnrs, game.target, alice.address, amount);
      expect(await sdgnrs.votingSupply()).to.equal(amount);

      for (const holder of [vault.target, gnrus.target]) {
        await giveSDGNRS(sdgnrs, game.target, holder, amount);
        expect(await sdgnrs.balanceOf(holder)).to.equal(amount);
      }
      expect(await sdgnrs.votingSupply()).to.equal(amount);
    });
  });

  describe("VRF recovery invalidation", function () {
    it("anyone can poke a recovered proposal into Killed", async function () {
      const { admin, mockVRF, game, deployer, alice } = await loadFixture(deployFullProtocol);
      const vrfAddr = await mockVRF.getAddress();

      await createStall(45);
      await ownerAction(admin.connect(deployer), "propose", [vrfAddr, hre.ethers.id("key"), 300000]);

      // VRF recovers.
      await recoverVrf(game, deployer, mockVRF);

      // The stall re-check precedes vote recording, so any caller (here alice, not
      // the proposer) auto-cancels the now-invalid proposal by killing it.
      const tx = await admin.connect(alice).vote(1, true);
      const ev = await getEvent(tx, admin, "ProposalKilled");
      expect(ev.args.proposalId).to.equal(1n);
      const [, , , , state] = await admin.proposals(1);
      expect(state).to.equal(2, "proposal 1 should be Killed");
    });
  });

  describe("lastVrfProcessed", function () {
    it("is close to current block timestamp after deployment", async function () {
      const { game } = await loadFixture(deployFullProtocol);
      const ts = await game.lastVrfProcessed();
      const block = await hre.ethers.provider.getBlock("latest");
      // Should be within a few seconds of current time
      expect(Number(ts)).to.be.closeTo(block.timestamp, 60);
    });
  });

  describe("1-per-address active proposal limit", function () {
    it("reverts with AlreadyHasActiveProposal when same address proposes twice", async function () {
      const { admin, game, mockVRF, deployer } = await loadFixture(deployFullProtocol);
      const vrfAddr = await mockVRF.getAddress();

      await createStall(45);

      await ownerAction(admin.connect(deployer), "propose", [vrfAddr, hre.ethers.id("key1"), 300000]);

      await expect(
        ownerAction(admin.connect(deployer), "propose", [vrfAddr, hre.ethers.id("key2"), 300000])
      ).to.be.revertedWithCustomError(admin, "AlreadyHasActiveProposal");
    });

    it("sets activeProposalId after propose", async function () {
      const { admin, game, mockVRF, deployer } = await loadFixture(deployFullProtocol);
      const vrfAddr = await mockVRF.getAddress();

      expect(await admin.activeProposalId(await ownerExecutor(admin))).to.equal(0n);

      await createStall(45);
      await ownerAction(admin.connect(deployer), "propose", [vrfAddr, hre.ethers.id("key1"), 300000]);

      expect(await admin.activeProposalId(await ownerExecutor(admin))).to.equal(1n);
    });

    it("allows new proposal after previous is Killed", async function () {
      const { admin, mockVRF, deployer, sdgnrs, game } = await loadFixture(deployFullProtocol);
      const vrfAddr = await mockVRF.getAddress();

      await giveSDGNRS(sdgnrs, game.target, deployer.address, hre.ethers.parseUnits("1000", 12));
      await createStall(45);

      await ownerAction(admin.connect(deployer), "propose", [vrfAddr, hre.ethers.id("key1"), 300000]);

      // Kill proposal 1 via reject vote
      await admin.connect(deployer).vote(1, false);
      const [, , , , state] = await admin.proposals(1);
      expect(state).to.equal(2, "Proposal 1 should be Killed");

      // Deployer can now propose again
      await ownerAction(admin.connect(deployer), "propose", [vrfAddr, hre.ethers.id("key2"), 300000]);
      expect(await admin.proposalCount()).to.equal(2n);
      expect(await admin.activeProposalId(await ownerExecutor(admin))).to.equal(2n);
    });

    it("allows new proposal after previous is Executed", async function () {
      const { admin, mockVRF, deployer, sdgnrs, game } = await loadFixture(deployFullProtocol);
      const vrfAddr = await mockVRF.getAddress();

      await giveSDGNRS(sdgnrs, game.target, deployer.address, hre.ethers.parseUnits("1000", 12));
      await createStall(45);

      await ownerAction(admin.connect(deployer), "propose", [vrfAddr, hre.ethers.id("key1"), 300000]);

      // Execute proposal 1 via approve vote
      await admin.connect(deployer).vote(1, true);
      const [, , , , state] = await admin.proposals(1);
      expect(state).to.equal(1, "Proposal 1 should be Executed");

      // Deployer can now propose again (VRF still stalled after swap)
      await ownerAction(admin.connect(deployer), "propose", [vrfAddr, hre.ethers.id("key2"), 300000]);
      expect(await admin.proposalCount()).to.equal(2n);
    });

    it("allows new proposal after previous expires (lazy expiry)", async function () {
      const { admin, game, mockVRF, deployer } = await loadFixture(deployFullProtocol);
      const vrfAddr = await mockVRF.getAddress();

      await createStall(45);

      await ownerAction(admin.connect(deployer), "propose", [vrfAddr, hre.ethers.id("key1"), 300000]);

      // Advance past PROPOSAL_LIFETIME (168h)
      await advanceTime(7 * ONE_DAY + 1);

      // Deployer can propose again — lazy expiry check passes
      await ownerAction(admin.connect(deployer), "propose", [vrfAddr, hre.ethers.id("key2"), 300000]);
      expect(await admin.proposalCount()).to.equal(2n);
      expect(await admin.activeProposalId(await ownerExecutor(admin))).to.equal(2n);
    });
  });

  describe("epoch-cutoff invalidation on execute", function () {
    it("executing one proposal invalidates all others via epoch cutoff (no loop, no kill events)", async function () {
      const { admin, mockVRF, deployer, alice, bob, sdgnrs, game } =
        await loadFixture(deployFullProtocol);
      const vrfAddr = await mockVRF.getAddress();

      // Give deployer majority sDGNRS (over the 50% threshold), alice and bob for community proposals
      await giveSDGNRS(sdgnrs, game.target, deployer.address, hre.ethers.parseUnits("5000", 12));
      await giveSDGNRS(sdgnrs, game.target, alice.address, hre.ethers.parseUnits("100", 12));
      await giveSDGNRS(sdgnrs, game.target, bob.address, hre.ethers.parseUnits("100", 12));

      // 7-day stall for community path
      await createStall(7 * 24);

      await ownerAction(admin.connect(deployer), "propose", [vrfAddr, hre.ethers.id("key1"), 300000]);
      await admin.connect(alice).propose(vrfAddr, hre.ethers.id("key2"), 300000);
      await admin.connect(bob).propose(vrfAddr, hre.ethers.id("key3"), 300000);

      expect(await admin.proposalCount()).to.equal(3n);

      // Vote approve on proposal 2 — deployer has enough weight to trigger execution.
      // The epoch cutoff advances past every existing id in O(1) (no void loop).
      const tx = await admin.connect(deployer).vote(2, true);

      const [, , , , state2] = await admin.proposals(2);
      expect(state2).to.equal(1, "Proposal 2 should be Executed");

      // Competitors 1 and 3 keep state == Active in storage (no loop rewrites them) but are inert:
      // canExecute returns false and any vote reverts. No ProposalKilled events fire on execution.
      expect(await admin.canExecute(1)).to.equal(false);
      expect(await admin.canExecute(3)).to.equal(false);
      await expect(
        admin.connect(alice).vote(1, true)
      ).to.be.revertedWithCustomError(admin, "ProposalNotActive");
      await expect(
        admin.connect(bob).vote(3, true)
      ).to.be.revertedWithCustomError(admin, "ProposalNotActive");
      expect((await getEvents(tx, admin, "ProposalKilled")).length).to.equal(0);

      const execEvent = await getEvent(tx, admin, "ProposalExecuted");
      expect(execEvent.args.proposalId).to.equal(2n);
    });

    it("a reject-killed proposal stays Killed; executing another invalidates the rest via cutoff", async function () {
      const { admin, mockVRF, deployer, alice, bob, sdgnrs, game } =
        await loadFixture(deployFullProtocol);
      const vrfAddr = await mockVRF.getAddress();

      // Give deployer majority sDGNRS (over the 50% threshold)
      await giveSDGNRS(sdgnrs, game.target, deployer.address, hre.ethers.parseUnits("5000", 12));
      await giveSDGNRS(sdgnrs, game.target, alice.address, hre.ethers.parseUnits("100", 12));
      await giveSDGNRS(sdgnrs, game.target, bob.address, hre.ethers.parseUnits("100", 12));

      await createStall(7 * 24);

      await ownerAction(admin.connect(deployer), "propose", [vrfAddr, hre.ethers.id("key1"), 300000]);
      await admin.connect(alice).propose(vrfAddr, hre.ethers.id("key2"), 300000);
      await admin.connect(bob).propose(vrfAddr, hre.ethers.id("key3"), 300000);

      // Kill proposal 1 by voting reject with enough weight
      await admin.connect(deployer).vote(1, false);
      const [, , , , state1Before] = await admin.proposals(1);
      expect(state1Before).to.equal(2, "Proposal 1 should be Killed after reject vote");

      // Execute proposal 2 — cutoff advances; no loop touches proposal 1.
      const tx = await admin.connect(deployer).vote(2, true);

      const [, , , , state2] = await admin.proposals(2);
      expect(state2).to.equal(1, "Proposal 2 should be Executed");

      // Proposal 1: still Killed (unchanged)
      const [, , , , state1After] = await admin.proposals(1);
      expect(state1After).to.equal(2, "Proposal 1 should still be Killed");

      // Proposal 3: Active in storage but inert via cutoff
      const [, , , , state3] = await admin.proposals(3);
      expect(state3).to.equal(0, "Proposal 3 still Active in storage");
      expect(await admin.canExecute(3)).to.equal(false);
      await expect(
        admin.connect(bob).vote(3, true)
      ).to.be.revertedWithCustomError(admin, "ProposalNotActive");

      // Execution emits no kill events (cutoff is silent)
      expect((await getEvents(tx, admin, "ProposalKilled")).length).to.equal(0);
    });

    it("after a swap, superseded proposals stay inert and fresh proposals (id >= cutoff) execute", async function () {
      const { admin, mockVRF, deployer, alice, sdgnrs, game } =
        await loadFixture(deployFullProtocol);
      const vrfAddr = await mockVRF.getAddress();

      // Give deployer and alice sDGNRS
      await giveSDGNRS(sdgnrs, game.target, deployer.address, hre.ethers.parseUnits("1000", 12));
      await giveSDGNRS(sdgnrs, game.target, alice.address, hre.ethers.parseUnits("500", 12));

      // First stall episode: create and execute a proposal
      await createStall(7 * 24);

      await ownerAction(admin.connect(deployer), "propose", [vrfAddr, hre.ethers.id("key1"), 300000]);
      await admin.connect(alice).propose(vrfAddr, hre.ethers.id("key2"), 300000);
      expect(await admin.proposalCount()).to.equal(2n);

      // Execute proposal 1 — cutoff advances to 3; proposal 2 is superseded.
      await admin.connect(deployer).vote(1, true);

      const [, , , , s1] = await admin.proposals(1);
      expect(s1).to.equal(1, "Proposal 1 Executed");
      const [, , , , s2] = await admin.proposals(2);
      expect(s2).to.equal(0, "Proposal 2 still Active in storage");
      expect(await admin.canExecute(2)).to.equal(false);
      await expect(
        admin.connect(alice).vote(2, true)
      ).to.be.revertedWithCustomError(admin, "ProposalNotActive");

      // Second stall episode: the new coordinator is also stalled (mock). Fresh proposals
      // (id >= cutoff) are executable; the superseded proposers' active slots are freed.
      await ownerAction(admin.connect(deployer), "propose", [vrfAddr, hre.ethers.id("key3"), 300000]);
      await admin.connect(alice).propose(vrfAddr, hre.ethers.id("key4"), 300000);
      expect(await admin.proposalCount()).to.equal(4n);

      // Execute proposal 3 — O(1), no loop over prior history.
      const tx = await admin.connect(deployer).vote(3, true);

      const [, , , , s3] = await admin.proposals(3);
      expect(s3).to.equal(1, "Proposal 3 Executed");
      expect(await admin.canExecute(4)).to.equal(false); // 4 now superseded
      expect((await getEvents(tx, admin, "ProposalKilled")).length).to.equal(0);
    });
  });

  describe("kill condition", function () {
    it("reject votes exceeding threshold kill the proposal", async function () {
      const { admin, mockVRF, deployer, sdgnrs, game } =
        await loadFixture(deployFullProtocol);
      const vrfAddr = await mockVRF.getAddress();

      await giveSDGNRS(sdgnrs, game.target, deployer.address, hre.ethers.parseUnits("1000", 12));

      await createStall(45);

      await ownerAction(admin.connect(deployer), "propose", [vrfAddr, hre.ethers.id("key"), 300000]);

      const tx = await admin.connect(deployer).vote(1, false);

      const [, , , , state] = await admin.proposals(1);
      expect(state).to.equal(2, "Proposal should be Killed");

      const ev = await getEvent(tx, admin, "ProposalKilled");
      expect(ev.args.proposalId).to.equal(1n);
    });

    it("reject vote below threshold does not kill the proposal", async function () {
      const { admin, mockVRF, deployer, alice, sdgnrs, game } =
        await loadFixture(deployFullProtocol);
      const vrfAddr = await mockVRF.getAddress();

      // Give deployer a large amount and alice a tiny amount
      await giveSDGNRS(sdgnrs, game.target, deployer.address, hre.ethers.parseUnits("1000", 12));
      await giveSDGNRS(sdgnrs, game.target, alice.address, hre.ethers.parseUnits("1", 12));

      await createStall(45);

      // Deployer creates proposal (circ includes both deployer + alice amounts)
      await ownerAction(admin.connect(deployer), "propose", [vrfAddr, hre.ethers.id("key"), 300000]);

      // Alice casts a tiny reject vote -- not enough to meet the 50% threshold
      await admin.connect(alice).vote(1, false);

      const [, , , , state] = await admin.proposals(1);
      expect(state).to.equal(0, "Proposal should still be Active");
    });
  });

  describe("execute with approve weight", function () {
    it("approve votes exceeding threshold execute the proposal", async function () {
      const { admin, mockVRF, deployer, sdgnrs, game } =
        await loadFixture(deployFullProtocol);
      const vrfAddr = await mockVRF.getAddress();

      await giveSDGNRS(sdgnrs, game.target, deployer.address, hre.ethers.parseUnits("1000", 12));

      await createStall(45);

      await ownerAction(admin.connect(deployer), "propose", [vrfAddr, hre.ethers.id("key"), 450000]);

      const tx = await admin.connect(deployer).vote(1, true);
      // vrfCoordinator shares Game storage slot 21 with vrfCallbackGasLimit (bits 160..191).
      const vrfWord = BigInt(await hre.ethers.provider.getStorage(await game.getAddress(), 21));
      expect((vrfWord >> 160n) & 0xffffffffn).to.equal(450000n, "Game stores the voted callback gas limit");

      const [, , , , state] = await admin.proposals(1);
      expect(state).to.equal(1, "Proposal should be Executed");

      const ev = await getEvent(tx, admin, "ProposalExecuted");
      expect(ev.args.proposalId).to.equal(1n);
      expect(ev.args.coordinator).to.equal(vrfAddr);
    });
  });

  describe("tie condition", function () {
    it("equal approve and reject weights leave proposal Active (neither execute nor kill)", async function () {
      const { admin, game, mockVRF, deployer, alice, bob, carol, sdgnrs, vault } =
        await loadFixture(deployFullProtocol);
      const vrfAddr = await mockVRF.getAddress();
      const subId = await admin.subscriptionId();
      // Three equal eligible holders: either first vote is below the initial 50%.
      // The third holder abstains; the first two form an exact, nonzero tie.
      for (const owner of [deployer, alice, bob]) {
        await giveSDGNRS(sdgnrs, game.target, owner.address, hre.ethers.parseUnits("1000", 12));
        expect(await sdgnrs.balanceOf(owner.address)).to.equal(hre.ethers.parseUnits("1000", 12));
      }
      expect(await sdgnrs.votingSupply()).to.equal(hre.ethers.parseUnits("3000", 12));
      expect(await sdgnrs.balanceOf(carol.address)).to.equal(0n);
      await createStall(45);
      await ownerAction(admin.connect(deployer), "propose", [vrfAddr, hre.ethers.id("tie-key"), 300000]);
      const id = await admin.proposalCount();
      expect((await admin.proposals(id))[2]).to.equal(3000n);
      expect(await admin.threshold(id)).to.equal(5000n);

      const firstVote = await admin.connect(deployer).vote(id, true);
      await expect(firstVote)
        .to.emit(admin, "VoteCast").withArgs(id, await game.walletIdOf_g3120(deployer.address), true, hre.ethers.parseUnits("1000", 12));
      const first = await admin.proposals(id);
      expect(first[4], "first vote must leave room for the opposing vote").to.equal(0n);
      expect(first[7]).to.equal(1000n);
      expect(first[8]).to.equal(0n);
      const opposingVote = await admin.connect(alice).vote(id, false);
      const opposingEvent = await getEvent(opposingVote, admin, "VoteCast");
      expect(opposingEvent.args.voter).to.equal(await game.walletIdOf_g3120(alice.address));
      expect(opposingEvent.args.approve).to.equal(false);
      expect(opposingEvent.args.weight).to.equal(hre.ethers.parseUnits("1000", 12));
      expect(await admin.voteWeight(id, deployer.address)).to.equal(1000n);
      expect(await admin.voteWeight(id, alice.address)).to.equal(1000n);
      expect(await admin.votes(id, deployer.address)).to.equal(1n);
      expect(await admin.votes(id, alice.address)).to.equal(2n);
      expect((await admin.proposals(id))[4]).to.equal(0n);

      // Decay below either side's weight, then actually poke resolution. Equality,
      // rather than insufficient quorum, must keep both execute and kill closed.
      await advanceTime(3 * ONE_DAY);
      expect(await admin.threshold(id)).to.equal(3000n);
      await admin.connect(carol).vote(id, true);
      const tied = await admin.proposals(id);
      expect(tied[7]).to.equal(1000n);
      expect(tied[8]).to.equal(1000n);
      expect(tied[4], "nonzero tie remains Active even after both sides clear quorum").to.equal(0n);
      expect(await admin.canExecute(id)).to.equal(false);
      expect(await admin.subscriptionId()).to.equal(subId);
      expect(await admin.coordinator()).to.equal(vrfAddr);
    });
  });

  describe("proposal storage", function () {
    it("stores correct proposal data", async function () {
      const { admin, mockVRF, deployer } = await loadFixture(deployFullProtocol);
      const vrfAddr = await mockVRF.getAddress();
      const keyHash = hre.ethers.id("test-key");

      await createStall(45);
      await ownerAction(admin.connect(deployer), "propose", [vrfAddr, keyHash, 300000]);

      const [proposer, createdAt, , path, state, callbackGasLimit,
             coordinator, approveWeight, rejectWeight, storedKeyHash]
        = await admin.proposals(1);

      expect(proposer).to.equal(1n);
      expect(createdAt).to.be.gt(0n);
      expect(path).to.equal(0); // Admin
      expect(callbackGasLimit).to.equal(300000n);
      expect(state).to.equal(0); // Active
      expect(coordinator).to.equal(vrfAddr);
      expect(approveWeight).to.equal(0n);
      expect(rejectWeight).to.equal(0n);
      expect(storedKeyHash).to.equal(keyHash);
    });
  });

  // =========================================================================
  // Recovery-spanning kill
  //
  // A proposal exists only to swap a DEAD coordinator. If a VRF word is
  // processed at or after the proposal was created (lastVrfProcessed >= createdAt),
  // a recovery occurred — the proposal must die even if the protocol LATER
  // re-stalls past the 44h threshold. Otherwise a stale proposal could resume
  // voting on a re-stall at a further-decayed (age-keyed) threshold and execute
  // a swap of a coordinator that is no longer dead. vote()/poke + canExecute()
  // both check lastVrfProcessed >= createdAt, independent of the live-stall check.
  // =========================================================================
  describe("recovery-spanning kill", function () {
    it("a proposal that spans a VRF recovery cannot execute on a later re-stall", async function () {
      const { admin, mockVRF, game, deployer, alice, sdgnrs } =
        await loadFixture(deployFullProtocol);
      const vrfAddr = await mockVRF.getAddress();

      // Voting weight: deployer below the initial 50% threshold (stays Active on
      // approve) but enough to clear the DECAYED threshold later.
      await giveSDGNRS(sdgnrs, game.target, deployer.address, hre.ethers.parseUnits("4000", 12));
      await giveSDGNRS(sdgnrs, game.target, alice.address, hre.ethers.parseUnits("4500", 12));

      // 1) Open a proposal during a genuine >=44h stall and record approval weight.
      await createStall(45);
      await ownerAction(admin.connect(deployer), "propose", [vrfAddr, hre.ethers.id("recovery-span"), 300000]);
      await admin.connect(deployer).vote(1, true); // sub-threshold approve -> stays Active
      let p = await admin.proposals(1);
      const createdAt = p[1];
      expect(p[4]).to.equal(0, "Active after sub-threshold approve");
      expect(p[7]).to.be.gt(0n, "approval weight recorded");

      // 2) Drive a VRF recovery WITHOUT poking the proposal: lastVrfProcessed
      //    advances PAST the proposal's createdAt.
      await recoverVrf(game, deployer, mockVRF);
      const lastVrf = await game.lastVrfProcessed();
      expect(lastVrf).to.be.gt(
        createdAt,
        "recovery must advance lastVrfProcessed past createdAt"
      );

      // 3) Re-stall well past 44h AND past the 72h decay step. The live-stall
      //    kill branch (stall < 44h) therefore does NOT apply — only the
      //    recovery-spanning branch (lastVrf >= createdAt) can kill here.
      await createStall(73);
      const blk = await hre.ethers.provider.getBlock("latest");
      expect(Number(blk.timestamp) - Number(lastVrf)).to.be.gte(
        44 * 3600,
        "re-stall must exceed the 44h admin threshold (isolates the recovery branch)"
      );

      // 4) The recorded approval weight clears the now-decayed threshold, so only
      //    the recovery span keeps the proposal from executing.
      //    (approve*BPS >= threshold*snapshot && approve > reject)
      p = await admin.proposals(1);
      const snapshot = p[2];
      const approveWeight = p[7];
      const rejectWeight = p[8];
      const t = await admin.threshold(1);
      expect(t).to.be.lt(5000, "threshold has decayed below the initial 50%");
      expect(approveWeight * 10000n).to.be.gte(
        BigInt(t) * snapshot,
        "recorded approval would clear the decayed threshold (vector is live)"
      );
      expect(approveWeight).to.be.gt(rejectWeight);

      // 5) canExecute returns false purely due to the recovery span.
      expect(await admin.canExecute(1)).to.equal(false);

      // 6) A poke kills the now-invalid proposal (Killed), not executes it.
      const tx = await admin.connect(deployer).vote(1, true);
      const ev = await getEvent(tx, admin, "ProposalKilled");
      expect(ev.args.proposalId).to.equal(1n);
      p = await admin.proposals(1);
      expect(p[4]).to.equal(2, "Killed after recovery-spanning re-stall");
    });
  });
});
