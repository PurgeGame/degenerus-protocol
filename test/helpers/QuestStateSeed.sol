// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {QuestProbe} from "./QuestProbe.sol";

/// @notice Seeds and reads a player's single-slot PlayerQuestState.
abstract contract QuestStateSeed is QuestProbe {
    /// @dev PlayerQuestState: the three day fields [0:72], streak [72:88], baseStreak [88:104],
    ///      century high-water [104:112], shields [200:208]. All three day fields are set to
    ///      `day` and both streaks to `streak`.
    function _seedQuestState(uint32 id, uint24 day, uint16 streak, uint8 highWater, uint8 shields) internal {
        uint256 w = uint256(day) | (uint256(day) << 24) | (uint256(day) << 48)
            | (uint256(streak) << 72) | (uint256(streak) << 88)
            | (uint256(highWater) << 104) | (uint256(shields) << 200);
        vm.store(address(quests), _stateSlot(id), bytes32(w));
    }

    function _shields(uint32 id) internal view returns (uint256) { return _field(id, 25, 8); }
    function _highWater(uint32 id) internal view returns (uint256) { return _field(id, 13, 8); }
    function _streak(uint32 id) internal view returns (uint256) { return _field(id, 9, 16); }
}
