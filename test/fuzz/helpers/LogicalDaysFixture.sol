// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {Vm} from "forge-std/Vm.sol";
import {DegenesisDeployProtocol} from "./DeployProtocol.sol";
import {ContractAddresses} from "../../../contracts/ContractAddresses.sol";

abstract contract LogicalDaysFixture is DegenesisDeployProtocol {
    function setUp() public virtual {
        _deployProtocol();
        mockVRF.fundSubscription(1, 1_000 ether);
    }
    function _requestLogical() internal returns (uint256 id) {
        for (uint256 i; i < 200; ++i) {
            if (game.rngLocked()) return mockVRF.lastRequestId();
            uint256 pending = mockVRF.lastRequestId();
            if (pending != 0) {
                (,,bool delivered) = mockVRF.pendingRequests(pending);
                if (!delivered) mockVRF.fulfillRandomWords(pending, 777);
            }
            game.mineRun(0);
        }
        revert("daily request did not commit");
    }
    function _finishLogical() internal {
        uint24 requested = game.currentDayView_g542950();
        for (uint256 i; i < 500; ++i) {
            (bool complete,,) = game.dailySessionState();
            if (complete || game.currentDayView_g542950() > requested) return;
            game.mineRun(0);
        }
        revert("daily certificate not reached");
    }
    /// @dev Finish the day and return the Craps periods it opened, one bit per period.
    function _finishLogicalOpenings() internal returns (uint256 seen) {
        vm.recordLogs();
        _finishLogical();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256("CrapsBonusOpened(bytes32,uint48,uint256,uint128,uint128,uint256,uint256)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(crapsBattle) || logs[i].topics[0] != topic) continue;
            seen |= 1 << (uint256(logs[i].topics[2]) % crapsBattle.BONUS_SLOTS_PER_DAY());
        }
    }
    function _nextLogical(uint256 word) internal {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        mockVRF.fulfillRandomWords(_requestLogical(), word);
        _finishLogical();
    }
    function _nextRequestAfter(uint256 oldId) internal {
        for (uint256 i; i < 500 && mockVRF.lastRequestId() == oldId; ++i) game.mineRun(0);
        assertGt(mockVRF.lastRequestId(), oldId);
    }
}
