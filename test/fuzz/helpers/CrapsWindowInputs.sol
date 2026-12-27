// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {CrapsViews} from "../../craps/CrapsViews.sol";
import {Craps} from "../../../contracts/Craps.sol";

/// @dev Scheduled-window clock and board generator shared by the craps handlers.
abstract contract CrapsWindowInputs {
    CrapsViews public craps;
    uint256 internal constant PERIODS = 7;
    uint256 internal constant SLOTS_PER_DAY = 8;

    function _dayStart() internal view returns (uint256) {
        return block.timestamp - ((block.timestamp - 82_620) % 1 days);
    }

    function _closeOf(uint256 period) internal view returns (uint256) {
        if (period + 1 == PERIODS) return 1 days - craps.EVENT_LEAD();
        uint256 base = period == 0 ? craps.BONUS_EVENT_CLOSE() : period * craps.BONUS_PERIOD();
        return base + craps.BONUS_CLOCK_ALIGN();
    }

    function _windowSlot(uint24 day, uint256 period) internal pure returns (uint64) {
        return uint64(uint256(day) * SLOTS_PER_DAY + period + 1);
    }

    /// @dev A board of zero to seven chips in one of five shapes.
    function _board(uint256 seed) internal pure returns (Craps.Bets memory b) {
        uint24 count = uint24(seed % 8);
        uint24 first = count > 3 ? 3 : count;
        uint24 rest = count - first;
        uint24 second = rest > 3 ? 3 : rest;
        uint24 third = rest - second;
        uint256 shape = (seed >> 3) % 5;
        if (shape == 0) {
            b.place4 = first;
            b.place10 = second;
            b.place5 = third;
        } else if (shape == 1) {
            b.passLine = first;
            b.place4 = second;
            b.place10 = third;
        } else if (shape == 2) {
            b.dontPass = first;
            b.place4 = second;
            b.place10 = third;
        } else if (shape == 4) {
            b.dontPass = count > 5 ? 5 : count;
            b.place6 = count - b.dontPass;
        } else {
            b.place6 = first;
            b.hard8 = second;
            b.place8 = third;
        }
    }
}
