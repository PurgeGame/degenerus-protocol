// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {PriceLookupLib} from "../libraries/PriceLookupLib.sol";

/// @title PriceLookupTester
/// @notice Test helper that exposes PriceLookupLib.priceForLevel as a public function.
/// @dev Deploy in tests to verify price tier boundaries without advancing game state.
contract PriceLookupTester {
    function priceForLevel(uint24 level) external pure returns (uint256) {
        return PriceLookupLib.priceForLevel(level);
    }
}
