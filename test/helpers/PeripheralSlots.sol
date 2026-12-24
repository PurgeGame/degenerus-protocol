// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {QaSlots} from "./QaSlots.sol";

/// @dev Compiler pins checked by scripts/layout/check_peripheral_layouts.py.
library PeripheralSlots {
    uint256 internal constant SD_BATCHES = 10;
    uint256 internal constant SD_BATCH_PLAYERS = 8;
    uint256 internal constant SD_BATCH_COUNTS = 6;
    uint256 internal constant AFF_LEVEL_SCORE = QaSlots.SCORE;
    uint256 internal constant CR_DAY_TICKETS = 15;
    uint256 internal constant CR_DAY_STAKED = 79;
    uint256 internal constant CR_BOOST_BUDGET = 143;
    uint256 internal constant CR_DAY_SEATED = 2833;
    uint256 internal constant GNR_APPROVE_WEIGHT = 45;
    uint256 internal constant WW_DRAW_HEADER = 9;
    uint256 internal constant WW_DRAW_ENTRY = 3;
    uint256 internal constant WW_INCIN_HEADER = 39;
    uint256 internal constant WW_INCIN_ENTRY = 5;
    uint256 internal constant WW_DAY_CLAIMED = 4;
    uint256 internal constant WW_CLAIMABLE = 8;
    uint256 internal constant SD_OPEN_BATCH = 0;
    uint256 internal constant SD_BALANCE_OF = 1;
    uint256 internal constant SD_ESCROWED_SUPPLY = 6;
    uint256 internal constant SD_CENTURY_CHECKPOINT = 7;
    uint256 internal constant CF_RECORD_DAY_FLIP = 4;
    uint256 internal constant CF_FLIPS_CLAIMABLE_DAY = 4;
    uint256 internal constant CF_FLIPS_CLAIMABLE_DAY_OFFSET = 0;
    uint256 internal constant PM_GROWTH_SETTLEMENT = 4;
    uint256 internal constant GNR_BALANCE_OF = 1;
    uint256 internal constant GNR_CURRENT_LEVEL = 2;
    uint256 internal constant GNR_CURRENT_SLATE = 4;
    uint256 internal constant GNR_SWEPT_AT = 2;
    uint256 internal constant STETH_SHARES_OF = 0;
    uint256 internal constant JP_LAST_BAF_RESOLVED_DAY = 2;
    uint256 internal constant DGN_TOTAL_SUPPLY = 0;
    uint256 internal constant DP_OWNERS = 0;
    uint256 internal constant DP_BALANCES = 1;
    uint256 internal constant SD_POOL_BALANCES = 2;
    uint256 internal constant CF_STAKE_RING = 0;
    uint256 internal constant CF_DAY_RESULTS = 1;
    uint256 internal constant CF_PLAYER_STATE = 2;
    bytes32 internal constant QUESTS_ROOT = 0x04343aaa474371a66bb47cad27e6432f6ed56b02c7b23c6e11e4d1818f7af200;
    uint256 internal constant JP_BAF_TOP = 3;
    uint256 internal constant JP_BAF_LEVEL = 1;
    uint256 internal constant JP_BAF_BANK_LEVELS = 2;
    uint256 internal constant CENSUS_DIRECT_END = 2849;
}
