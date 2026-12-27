// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

/// @dev Test-side models of jackpot winner sizing, independent of JackpotBucketLib.
abstract contract JackpotReference {
    /// @dev Independent doubling reference: 1, doubled at 40, 160, 640, ... ETH, at most `max`.
    function _mult(uint256 value, uint256 max) internal pure returns (uint256 m) {
        m = 1;
        uint256 step = 40 ether;
        while (m < max && value >= step) {
            m *= 2;
            step *= 4;
        }
    }

    /// @dev Independent model of the ticket winner cap: 96, 192 from 40 ETH, 384 from 160 ETH.
    function _ticketCap(uint256 value) internal pure returns (uint256) {
        return 96 * _mult(value, 4);
    }
}
