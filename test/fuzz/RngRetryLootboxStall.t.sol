// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {OwnerTargetCall} from "../helpers/OwnerTargetCall.sol";

import {LastPurchaseDayDrive} from "./helpers/LastPurchaseDayDrive.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";

/// @title RngRetryLootboxStall — a retried mid-day lootbox request leaves the level transition intact.
/// @notice A mid-day lootbox VRF request and the daily VRF request share one
///         (vrfRequestId, rngRequestTime, rngWordCurrent) slot-set, distinguished only by
///         rngLockedFlag, and the engine waits on an unanswered request before it sends another.
///         A mid-day request left unanswered is replaced by Admin's retry after 20h; once the
///         replacement is answered, a last-purchase-day → jackpot transition fires its daily RNG
///         request, which must run the `isTicketJackpotDay` block of `prepareRequestBoundary`:
///         the sole `level = lvl` increment, `_rewardTopAffiliate`, the decimator-window open/close
///         and `pickCharity`.
///
/// @dev Two tests:
///   - testControl_NormalTransition_LevelIncrements: same drive, every request answered →
///     the transition increments the level (proves the harness + transition work).
///   - test_RetriedMiddayRequest_TransitionIncrementsLevel: withhold a mid-day request, retry it,
///     answer the replacement → the level still increments.
contract RngRetryLootboxStallTest is LastPurchaseDayDrive {
    address private attacker;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);

        buyer = makeAddr("rngretry_buyer");
        attacker = makeAddr("rngretry_attacker");
        vm.deal(buyer, 1_000_000 ether);
        vm.deal(attacker, 1_000 ether);
        vm.deal(address(game), 5_000 ether);

        // Fund the VRF subscription so the mid-day request passes its native floor.
        // Admin's constructor created subscription id 1 on the mock.
        mockVRF.fundSubscription(1, 1_000 ether);
    }

    function testControl_NormalTransition_LevelIncrements() public {
        uint24 L = _driveToLastPurchaseDay();
        emit log_named_uint("[control] level at last-purchase-day window", L);

        // No stalled lootbox: drive the transition fulfilling every VRF request.
        uint24 after_ = _driveThroughTransition(0, L);
        emit log_named_uint("[control] level after transition", after_);

        assertEq(after_, L + 1, "control: a normal last-purchase-day transition must increment the level");
    }

    function test_RetriedMiddayRequest_TransitionIncrementsLevel() public {
        uint24 L = _driveToLastPurchaseDay();
        emit log_named_uint("[retry] level at last-purchase-day window", L);

        // --- Send a mid-day lootbox VRF request and withhold its answer ---
        // 1) create lootbox pending (>= 1 ETH threshold) via a real purchase.
        vm.prank(attacker);
        game.purchaseOrderFor{value: 3 ether}(0, 0, BoxOrderLib.boCustomFloor(3 ether), bytes32(0), MintPaymentKind.DirectEth, false);

        // 2) fire the mid-day lootbox RNG request through mineFlip, its only door (leaves
        //    rngLockedFlag = false).
        uint256 priorReqId = mockVRF.lastRequestId();
        vm.prank(attacker);
        game.mineRun(0);
        uint256 lootboxReqId = mockVRF.lastRequestId();
        assertGt(lootboxReqId, priorReqId, "mineFlip issued the mid-day request");
        assertFalse(game.rngLocked(), "the request is a mid-day one");

        // 3) confirm it is genuinely in flight (the drive never fulfills this request ID).
        (, , bool fulfilled) = mockVRF.pendingRequests(lootboxReqId);
        assertTrue(!fulfilled, "lootbox VRF request should be pending (stalled)");

        // Admin retries the midday session after 20h; the drive answers the replacement and every
        // later request, so a fresh daily request transitions.
        uint24 after_ = _driveThroughTransition(lootboxReqId, L);
        emit log_named_uint("[retry] level after transition", after_);

        assertEq(after_, L + 1, "the transition after a retried mid-day request must increment the level");
    }

    // ==================== Helpers ====================

    /// @notice Advance through the pending transition, fulfilling every VRF request except
    ///         `skipReqId` (use 0 to fulfill all). Returns the level once it changes (or after
    ///         the loop budget). Warps forward so any stalled request crosses the 20h timeout.
    function _driveThroughTransition(uint256 skipReqId, uint24 L0) internal returns (uint24) {
        uint256 simTime = block.timestamp + 1 days + 1; // new day; the withheld request is now past 20h
        vm.warp(simTime);
        if (skipReqId != 0) {
            OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retryGameRng, ()), 0);
            assertGt(mockVRF.lastRequestId(), skipReqId, "Admin replaced the withheld midday request");
            assertFalse(game.rngLocked(), "transport retry preserves midday mode before fresh daily work");
            assertEq(game.currentLvl(), L0, "retry alone does not promote the level");
        }

        for (uint256 j = 0; j < 200; j++) {
            if (mockVRF.lastRequestId() != skipReqId) _fulfillVrfIfPending();

            if (game.currentLvl() != L0) return game.currentLvl();

            (bool ok, ) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) {
                // Need a fresh wall-clock day (e.g. NotTimeYet / death-clock pacing).
                simTime += 1 days + 1;
                vm.warp(simTime);
            }
        }
        return game.currentLvl();
    }
}
