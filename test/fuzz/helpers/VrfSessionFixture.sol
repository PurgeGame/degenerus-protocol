// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "./DeployProtocol.sol";
import {OwnerTargetCall} from "../../helpers/OwnerTargetCall.sol";
import {RecyclingState} from "../../helpers/RecyclingState.sol";
import {GameSlotKeys} from "../../helpers/GameSlots.sol";
import {MockVRFCoordinator} from "../../../contracts/mocks/MockVRFCoordinator.sol";
import {DegenerusGameStorage} from "../../../contracts/storage/DegenerusGameStorage.sol";

/// @dev Shared setUp, VRF state readers, coordinator swap and mid-day settlement for the VRF suites.
abstract contract VrfSessionFixture is DeployProtocol {
    /// @dev The last request ID the suite answered.
    uint256 internal _lastFulfilledReqId;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
    }

    /// @dev Read vrfRequestId directly from the coordinator's slot.
    function _readVrfRequestId() internal view returns (uint256) {
        return GameSlotKeys.vrfRequestId(address(game));
    }

    /// @dev Read rngWordCurrent directly from storage.
    function _readRngWordCurrent() internal view returns (uint256) {
        return RecyclingState.currentWord(address(game));
    }

    /// @dev Deploy a new MockVRFCoordinator and wire it up via admin prank.
    ///      Resets _lastFulfilledReqId since the new mock has its own request counter.
    function _doCoordinatorSwap() internal returns (MockVRFCoordinator newVRF) {
        newVRF = _rotateCoordinator(0);
        _lastFulfilledReqId = 0;
    }

    /// @dev Craps windows request mid-day words at any native balance. Hold every mid-day
    ///      request back with the basefee ceiling (Craps refuses above 4x it), so only daily
    ///      requests move the buffer, as the unfunded subscription did before native billing.
    function _holdMiddayRequests() internal {
        OwnerTargetCall.call(address(game), abi.encodeCall(game.setMiddayMaxBasefee, (1)), 0);
        vm.fee(5 gwei);
    }

    /// @dev Answer and publish every mid-day request the miner issues for closed Craps windows
    ///      until it has no work left today. Publishing one window's word can arm the next closed
    ///      window and request its word in the same call, so this loops to quiescence.
    function _settleMiddayRequests() internal {
        for (uint256 i = 0; i < 64; i++) {
            uint8 action = game.minerAction();
            if (action == 0) return; // Idle
            assertFalse(game.rngLocked(), "only mid-day work is settled here");
            assertTrue(action != uint8(DegenerusGameStorage.MinerAction.RequestDaily),
                "settling mid-day work must not reach a daily request");
            if (action == 2) {
                // Wait: the live mid-day request is unanswered.
                uint256 rid = _readVrfRequestId();
                assertEq(rid, mockVRF.lastRequestId(), "live request is the coordinator's latest");
                assertEq(_readRngWordCurrent(), 0, "waiting request has no word yet");
                mockVRF.fulfillRandomWords(rid, uint256(keccak256(abi.encode("midday", rid))));
                _lastFulfilledReqId = rid;
            } else {
                game.mineRun(0);
            }
        }
        fail("mid-day requests did not settle");
    }
}
