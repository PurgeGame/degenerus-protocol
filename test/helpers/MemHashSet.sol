// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

// Memory hash set of (account, slot) keys. The table length is a power of two and larger than
// the number of keys inserted; zero marks an empty bucket.

function _hash(address account, bytes32 slot) pure returns (bytes32 h) {
    h = keccak256(abi.encode(account, slot));
    if (h == bytes32(0)) h = bytes32(uint256(1));
}

/// @return added True when `h` was not yet in the table.
function _insert(bytes32[] memory table, bytes32 h) pure returns (bool added) {
    uint256 mask = table.length - 1;
    for (uint256 i = uint256(h) & mask; ; i = (i + 1) & mask) {
        if (table[i] == h) return false;
        if (table[i] == bytes32(0)) {
            table[i] = h;
            return true;
        }
    }
}

function _contains(bytes32[] memory table, bytes32 h) pure returns (bool) {
    uint256 mask = table.length - 1;
    for (uint256 i = uint256(h) & mask; ; i = (i + 1) & mask) {
        if (table[i] == h) return true;
        if (table[i] == bytes32(0)) return false;
    }
}
