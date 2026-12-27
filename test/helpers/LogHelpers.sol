// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";

/// @dev Logs in `logs` whose first topic is `sig`.
function _countSig(Vm.Log[] memory logs, bytes32 sig) pure returns (uint256 n) {
    for (uint256 i; i < logs.length; ++i) {
        if (logs[i].topics.length != 0 && logs[i].topics[0] == sig) ++n;
    }
}

/// @dev `a` followed by `b`.
function _concat(Vm.Log[] memory a, Vm.Log[] memory b) pure returns (Vm.Log[] memory c) {
    c = new Vm.Log[](a.length + b.length);
    for (uint256 i; i < a.length; ++i) c[i] = a[i];
    for (uint256 i; i < b.length; ++i) c[a.length + i] = b[i];
}
