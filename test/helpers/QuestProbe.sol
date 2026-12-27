// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {QaSlots} from "./QaSlots.sol";
import {Vm} from "forge-std/Vm.sol";

/// @notice Deployed DegenerusQuests probes: raw quest-state reads, published quest days and
///         calls as a gated caller.
abstract contract QuestProbe is DeployProtocol {
    // DegenerusQuests namespaced roots (scripts/layout/namespaced/QUESTS.json).
    uint256 internal constant ACTIVE_ROOT = QaSlots.ACTIVE;
    uint256 internal constant STATE_ROOT = QaSlots.STATE;
    uint256 internal constant LEVEL_ROOT = QaSlots.LEVEL;

    function _stateSlot(uint32 id) internal pure returns (bytes32) {
        return keccak256(abi.encode(uint256(id), STATE_ROOT));
    }

    function _qs(uint32 id) internal view returns (uint256) {
        return uint256(vm.load(address(quests), _stateSlot(id)));
    }

    function _field(uint32 id, uint256 offset, uint256 width) internal view returns (uint256) {
        return (_qs(id) >> (offset * 8)) & ((uint256(1) << width) - 1);
    }

    function _active() internal view returns (uint256) {
        return uint256(vm.load(address(quests), bytes32(ACTIVE_ROOT)));
    }

    function _questDay() internal view returns (uint24) {
        return uint24(_active());
    }

    /// @dev Quests logs with topic 0 `t0`; each one's indexed subject must be `id`.
    function _countTopic(Vm.Log[] memory logs, bytes32 t0, uint32 id) internal view returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory l = logs[i];
            if (l.emitter != address(quests) || l.topics.length < 2 || l.topics[0] != t0) continue;
            assertEq(uint256(l.topics[1]), uint256(id), "event subject is the wallet ID");
            ++n;
        }
    }

    /// @dev Call Quests as `caller`, bubbling any revert.
    function _as(address caller, bytes memory data) internal returns (bytes memory ret) {
        vm.prank(caller);
        bool ok;
        (ok, ret) = address(quests).call(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 32), mload(ret))
            }
        }
    }
}
