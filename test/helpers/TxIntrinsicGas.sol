// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

/// @dev Transaction intrinsic gas of a call carrying `data` (no access list).
function txIntrinsicGas(bytes memory data) pure returns (uint256 g) {
    g = 21_000;
    for (uint256 i; i < data.length; ++i) g += data[i] == 0 ? 4 : 16;
}
