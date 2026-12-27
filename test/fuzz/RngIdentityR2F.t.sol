// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {LevelRequestDrive} from "./helpers/VrfDayDrive.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {sDGNRS} from "../../contracts/sDGNRS.sol";

/// @title RngIdentityR2F -- charity governance resolves inside the daily request.
/// @notice The level-ending daily request resolves the charity vote for the finished level in its
///         own transaction and advances the governance level before any word is delivered. A
///         ballot cast after that request is tagged with the next level and cannot move the
///         recipient, the payout or the previous-winner block of the level just resolved.
contract RngIdentityR2F is LevelRequestDrive {
    bytes32 private constant RESOLVED_SIG = keccak256("LevelResolved(uint24,uint8,address,uint256)");
    bytes32 private constant SKIPPED_SIG = keccak256("LevelSkipped(uint24)");
    uint8 private constant SLOT_A = 3;
    uint8 private constant SLOT_B = 4;

    address private constant RECIPIENT_A = address(0xC4A1);
    address private constant RECIPIENT_B = address(0xC4A2);

    address private voterA = address(0xA0A0);
    address private voterB = address(0xB0B0);
    address private voterC = address(0xC0C0);

    // Voting weight is the sDGNRS balance in units of 1e12.
    uint256 private constant WEIGHT_A = 9;
    uint256 private constant WEIGHT_B = 4;
    uint256 private constant WEIGHT_C = 100;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        buyer = address(0xB4B4);
        vm.deal(buyer, 50_000 ether);
        vm.deal(address(game), 100_000 ether);
        vm.startPrank(ContractAddresses.OWNER_GOVERNANCE);
        gnrus.setCharity(SLOT_A, RECIPIENT_A);
        gnrus.setCharity(SLOT_B, RECIPIENT_B);
        vm.stopPrank();
        _fund(voterA, WEIGHT_A);
        _fund(voterB, WEIGHT_B);
        _fund(voterC, WEIGHT_C);
    }

    /// Ballots cast between the level-ending request and its word are tagged with the next level.
    /// The recipient, the payout and the previous-winner block of the resolved level are the same
    /// with and without them, through the rest of the day.
    function test_ballotAfterRequestDoesNotMoveResolvedCharity() public {
        uint24 level = gnrus.currentLevel();
        assertEq(level, 0, "fixture: governance starts at level 0");

        vm.prank(voterA);
        gnrus.castBallot(SLOT_A);
        vm.prank(voterB);
        gnrus.castBallot(SLOT_B);
        assertEq(gnrus.slotApproveWeight(level, SLOT_A), WEIGHT_A, "fixture: A leads with the larger weight");
        assertEq(gnrus.slotApproveWeight(level, SLOT_B), WEIGHT_B, "fixture: B trails");
        uint256 poolBefore = gnrus.balanceOf(address(gnrus));

        // Drive to the daily request that ends level 0 and stop before its word.
        vm.recordLogs();
        _driveToTheLevelRequest();
        assertEq(game.currentLvl(), 1, "the request moved the game level");
        assertTrue(game.rngLocked(), "the daily lock is held");
        (,, bool delivered) = mockVRF.pendingRequests(mockVRF.lastRequestId());
        assertFalse(delivered, "the request's word is not delivered");

        // The request resolved the vote in its own transaction.
        (uint256 resolved, uint256 skipped, address recipient, uint8 slot, uint256 paid) = _readResolution(level);
        assertEq(resolved, 1, "exactly one LevelResolved for the level, emitted by the request");
        assertEq(skipped, 0, "the level was not skipped");
        assertEq(recipient, RECIPIENT_A, "the heavier ballot won");
        assertEq(slot, SLOT_A, "slot of the winner");
        assertGt(paid, 0, "the resolution paid out");
        assertEq(gnrus.currentLevel(), level + 1, "governance moved to the next level inside the request");
        assertEq(gnrus.balanceOf(RECIPIENT_A), paid, "recipient holds the payout");
        assertEq(gnrus.balanceOf(address(gnrus)), poolBefore - paid, "pool paid the payout");
        assertEq(gnrus.lastWinningRecipient(), RECIPIENT_A, "previous-winner block names the winner");

        uint256 clean = vm.snapshotState();

        // Twin A: no ballot after the request; the day completes.
        vm.recordLogs();
        _finishTheDay();
        (uint256 resolvedA, uint256 skippedA,,,) = _readResolution(level);
        uint256 recipientA = gnrus.balanceOf(RECIPIENT_A);
        uint256 poolA = gnrus.balanceOf(address(gnrus));
        address lastA = gnrus.lastWinningRecipient();
        uint24 levelA = gnrus.currentLevel();
        uint256 nextWeightA = gnrus.slotApproveWeight(level + 1, SLOT_B);

        // Twin B: ballots between the request and its word, from a lighter voter that already voted
        // and from a new voter far heavier than the winner, then the same day.
        assertTrue(vm.revertToState(clean));
        vm.prank(voterB);
        gnrus.castBallot(SLOT_B);
        vm.prank(voterC);
        gnrus.castBallot(SLOT_B);
        vm.prank(voterA);
        vm.expectRevert(abi.encodeWithSignature("PreviousWinnerNotVotable()"));
        gnrus.castBallot(SLOT_A);

        // The late ballots reached the vote tally of the next level and left the resolved level alone.
        assertEq(gnrus.slotApproveWeight(level + 1, SLOT_B), WEIGHT_B + WEIGHT_C, "late ballots count for the next level");
        assertEq(gnrus.slotApproveWeight(level, SLOT_A), WEIGHT_A, "the resolved level keeps the winner's tally");
        assertTrue(gnrus.hasVoted(level + 1, voterB, SLOT_B), "the late ballot carries the next level");
        assertTrue(gnrus.hasVoted(level + 1, voterC, SLOT_B), "the new voter's ballot carries the next level");
        assertEq(gnrus.balanceOf(RECIPIENT_A), paid, "ballots leave the payout alone");
        assertEq(gnrus.balanceOf(RECIPIENT_B), 0, "the heavier late ballot pays nothing to its slot");

        vm.recordLogs();
        _finishTheDay();
        (uint256 resolvedB, uint256 skippedB,,,) = _readResolution(level);
        assertEq(resolvedB, resolvedA, "no further resolution of the level");
        assertEq(skippedB, skippedA, "no skip of the level");
        assertEq(resolvedB, 0, "the resolution happened in the request, not after it");
        assertEq(gnrus.balanceOf(RECIPIENT_A), recipientA, "recipient balance matches the no-ballot day");
        assertEq(gnrus.balanceOf(address(gnrus)), poolA, "pool matches the no-ballot day");
        assertEq(gnrus.lastWinningRecipient(), lastA, "previous-winner block matches the no-ballot day");
        assertEq(gnrus.currentLevel(), levelA, "governance level matches the no-ballot day");
        assertEq(gnrus.currentLevel(), level + 1, "governance sits on the next level");
        assertEq(gnrus.slotApproveWeight(level + 1, SLOT_B), nextWeightA + WEIGHT_B + WEIGHT_C,
            "the late tally is carried by the next level only");
    }

    function _fund(address voter, uint256 weight) private {
        vm.prank(ContractAddresses.GAME);
        sdgnrs.transferFromPool_g106128(sDGNRS.Pool.Reward, voter, weight * 1e12);
        assertEq(sdgnrs.balanceOf(voter) / 1e12, weight, "fixture: voting weight");
    }

    /// @dev Resolution events of `lvl` among the recorded logs (the log buffer is drained).
    function _readResolution(uint24 lvl)
        private
        returns (uint256 resolved, uint256 skipped, address recipient, uint8 slot, uint256 paid)
    {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(gnrus) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == RESOLVED_SIG && uint256(logs[i].topics[1]) == lvl) {
                slot = uint8(uint256(logs[i].topics[2]));
                (recipient, paid) = abi.decode(logs[i].data, (address, uint256));
                ++resolved;
            } else if (logs[i].topics[0] == SKIPPED_SIG && uint256(logs[i].topics[1]) == lvl) {
                ++skipped;
            }
        }
    }
}
