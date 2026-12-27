// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";

/// @title GameStateSeeds — starting states shared by the harnesses etched over the Game
/// @dev Test-only setup writes; adds no storage. Each harness adds its own balances, queues and
///      buckets around the state it takes from here.
abstract contract GameStateSeeds is DegenerusGameStorage {
    /// @dev The first jackpot day of level 4, funded, with yesterday sealed and nothing requested.
    function _seedFirstJackpotDay() internal {
        uint24 day = _wallDay();
        level = 4;
        purchaseStartDay = day - 3;
        dailyIdx = day - 1;
        dailyComplete = true;
        lastDailyCompletedAt = uint48(block.timestamp - 1 days);
        lastDailyRequestWallDay = _wallDay() - 1;
        jackpotPhaseFlag = true;
        jackpotCounter = 0;
        jackpotFlags = 0;
        lastPurchaseDay = false;
        phaseTransitionActive = false;
        gameOver = false;
        ticketsFullyProcessed = true;
        subsFullyProcessed = true;
        _afkingResetDay = day;
        rngLockedFlag = false;
        rngRequestTime = 0;
        rngWordCurrent = RNG_WORD_WAITING;
        vrfRequestId = 0;
        dailyTicketBudgetsPacked = 0;
        dailyJackpotCoinTicketsPending = false;
        goldenTicket = 0;
        _setPrizePools(30 ether, 100 ether);
        currentPrizePool = 80 ether;
        claimablePool = 0;
        yieldAccumulator = 0;
        _recordDailyRng(day - 1, 123_456);
        rngFlagsAndNudges |= uint16(1) << 12;
    }

    /// @dev A level-1 purchase phase `age` days in, sealed yesterday, target unmet.
    function _seedLivePurchase(uint24 age) internal {
        uint24 day = _wallDay();
        level = 1;
        purchaseStartDay = day - age;
        dailyIdx = day - 1;
        dailyComplete = true;
        lastDailyCompletedAt = uint48(block.timestamp - 1 days);
        lastDailyRequestWallDay = _wallDay() - 1;
        _setLevelPrizePool(1, 10 ether);
        _setPrizePools(9 ether, 0);
        currentPrizePool = 0;
        ticketsFullyProcessed = true;
        subsFullyProcessed = true;
        _afkingResetDay = day;
    }

    /// @dev A purchase phase at stored level `lvl`, `age` days in, with today sealed and an empty,
    ///      complete prior cohort. The target for lvl + 1 is 50 ETH.
    function _seedSealedPurchaseDay(uint24 lvl, uint24 age, uint128 nextPool, bool writeSlot) internal {
        uint24 day = _wallDay();
        level = lvl;
        purchaseStartDay = day - age;
        dailyIdx = day;
        dailyComplete = true;
        lastDailyCompletedAt = uint48(block.timestamp);
        lastDailyRequestWallDay = _wallDay();
        lastVrfProcessedTimestamp = uint48(block.timestamp);
        _recordDailyRng(day, 0xDA11);
        rngRequestTime = 0;
        vrfRequestId = 0;
        rngLockedFlag = false;
        jackpotPhaseFlag = false;
        lastPurchaseDay = false;
        jackpotFlags = 0;
        phaseTransitionActive = false;
        dailyJackpotCoinTicketsPending = false;
        ticketsFullyProcessed = true;
        subsFullyProcessed = true;
        prizePoolFrozen = false;
        ticketWriteSlot = writeSlot;
        _afkingResetDay = day;
        _setLevelPrizePool(lvl, 50 ether);
        _setPrizePools(nextPool, 20 ether);
        currentPrizePool = 0;
        _lrWrite(LR_PENDING_ETH_SHIFT, LR_PENDING_ETH_MASK, 0);
        _lrWrite(LR_PENDING_FLIP_SHIFT, LR_PENDING_FLIP_MASK, 0);
        _lrWrite(LR_MID_DAY_SHIFT, LR_MID_DAY_MASK, 0);
        rngFlagsAndNudges = (rngFlagsAndNudges & ~(uint16(1) << 12)) | (uint16((uint48(41) + 1) & 1) << 12);
        rngWordCurrent = 0x01D; _setRngSessionPublished(true); _setRngComplete(true);
        // Synthetic empty prior cohort: delivered word, no boxes/bets/fields.
        humanReadComplete = true;
    }

    /// @dev The last purchase day before stored level `lvl`, with yesterday sealed and the two
    ///      prior level pools at 80% and 90% of `nextPool`.
    function _seedLastPurchaseDay(uint24 lvl, uint128 nextPool, uint128 futurePool) internal {
        uint24 day = _wallDay();
        level = lvl - 1;
        purchaseStartDay = day - 8;
        dailyIdx = day - 1;
        dailyComplete = true;
        lastDailyCompletedAt = uint48(block.timestamp - 1 days);
        lastDailyRequestWallDay = _wallDay() - 1;
        lastPurchaseDay = true;
        ticketsFullyProcessed = true;
        subsFullyProcessed = true;
        _afkingResetDay = day;
        currentPrizePool = 0;
        _setPrizePools(nextPool, futurePool);
        _setLevelPrizePool(lvl - 2, (uint256(nextPool) * 8) / 10);
        _setLevelPrizePool(lvl - 1, (uint256(nextPool) * 9) / 10);
    }

    /// @dev A published word `entropy` over a sealed, unopened human box read buffer at stored level
    ///      99, with `player` registered. The caller writes the entries into the returned buffer.
    function _seedSealedBoxRead(address player, uint256 entropy) internal returns (uint48 idx) {
        _registerWallet(player, type(uint256).max);
        level = 99;
        dailyIdx = _wallDay();
        purchaseStartDay = dailyIdx;
        _afkingResetDay = dailyIdx;
        subsFullyProcessed = true;
        _clearRngRequest();
        _setRngComplete(false);
        _setRngSessionPublished(true);
        rngLockedFlag = false;
        rngWordCurrent = entropy;
        ticketsFullyProcessed = true;
        humanReadComplete = false;
        _pendingBoxCount = 0;
        _lrWrite(LR_PENDING_ETH_SHIFT, LR_PENDING_ETH_MASK, 0);
        _lrWrite(LR_PENDING_FLIP_SHIFT, LR_PENDING_FLIP_MASK, 0);
        _lrWrite(LR_MID_DAY_SHIFT, LR_MID_DAY_MASK, 0);
        idx = _rngReadBuffer();
    }
}
