// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {CrapsProgressiveActions} from "../../contracts/modules/CrapsProgressiveActions.sol";
import {JackpotBattle} from "../../contracts/JackpotBattle.sol";

/// @dev Test-only progressive award entry, guarded by the table's self-call.
abstract contract JackpotBattleViews is CrapsProgressiveActions {
    function payProgressive(
        Window calldata w,
        uint256 peak,
        uint256 score,
        uint256 winnerId,
        uint256 winnerWord
    ) external {
        if (msg.sender != address(this)) revert JackpotBattle.OnlyTableSelf();
        _jackpotPayProgressive(w, peak, score, winnerId, winnerWord);
    }
}
