// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";

/// @dev Amount of the first AfkingSpent `emitter` logged in `logs` for wallet `id` (0 when none).
function afkingSpentAmount(Vm.Log[] memory logs, address emitter, uint32 id) pure returns (uint256) {
    bytes32 sig = keccak256("AfkingSpent(uint32,uint256)");
    for (uint256 i; i < logs.length; i++) {
        if (logs[i].emitter != emitter || logs[i].topics.length < 2) continue;
        if (logs[i].topics[0] != sig) continue;
        if (logs[i].topics[1] != bytes32(uint256(id))) continue;
        return abi.decode(logs[i].data, (uint256));
    }
    return 0;
}
