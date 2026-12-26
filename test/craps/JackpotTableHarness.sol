// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {CrapsViews} from "./CrapsViews.sol";

/// @dev The production table plus day and seat writers for the jackpot battle suites.
contract JackpotTableHarness is CrapsViews {
    function clearDayBodies(uint24 day) external {
        uint256 d = uint256(day) * 8;
        _storeDayTickets(d, 0);
        _storeDaySeat(d, 2, 0);
        _storeDaySeat(d, 1, 0);
    }
    function jackpotTerms(uint64 slot) external view returns (Window memory) { return _slotWindow(slot); }
    /// @dev Unopen a day, so the next lock detaches its battle to remainder seven of that day.
    function clearBoostBudget(uint24 day) external { _storeBudget(day, 0); }
    /// @dev Set a battle's paid-seat count (the low 32 bits of its packed word).
    function setPaidSeats(uint64 slot, uint32 paid) external {
        bytes32 key = bytes32(uint256(slot));
        _storeBattle(key, (_loadBattle(key) & ~uint256(type(uint32).max)) | paid);
    }
}
