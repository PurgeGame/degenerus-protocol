// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Coinflip} from "../../contracts/Coinflip.sol";
import {CoinflipStorage} from "./CoinflipStorage.sol";

/// @dev Test-only fixture writer for one day's packed stake lane (the ledger is keyed by wallet ID).
abstract contract CoinflipStakeSetter is Coinflip {
    constructor() Coinflip(new address[](0), new bytes32[](0), new uint8[](0), new address[](0), new bytes32[](0)) {}
    uint256 private constant _STAKE_LANE_MAX = type(uint32).max;

    /// @dev Arbitrary-order fixture writes preserve both pages on a ring collision. This
    ///      deliberately does not recycle history; production credit/reuse has separate tests.
    function _setFlipStake(uint24 day, uint32 id, uint256 amount) internal returns (uint256 stored) {
        stored = amount > _STAKE_LANE_MAX ? _STAKE_LANE_MAX : amount;
        CoinflipStorage.set(address(this), id, day, stored);
    }
}
