// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";

/// @dev Ticket-worker harness mixin: publish a cohort word and commit the cohort it drains.
abstract contract TicketCohortCommit is DegenerusGameStorage {
    function commit(uint256 word, bool future) external {
        rngWordCurrent = word < 2 ? 2 : word;
        _setRngSessionPublished(true);
        rngLockedFlag = true;
        if (future) {
            earlyTicketLevel = level + 2;
            _lrWrite(LR_MID_DAY_SHIFT, LR_MID_DAY_MASK, MID_DAY_FUTURE_POOL);
        } else {
            // The daily request swaps both cohorts; foil keys follow foilWriteSlot.
            ticketWriteSlot = !ticketWriteSlot;
            foilWriteSlot = !foilWriteSlot;
            (foilWriteCount, foilReadCount) = (foilReadCount, foilWriteCount);
        }
    }
}
