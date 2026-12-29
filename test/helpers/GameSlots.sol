// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {BitPackingLib} from "../../contracts/libraries/BitPackingLib.sol";

/// @title GameSlots
/// @notice DegenerusGame storage roots for tests that address Game storage by slot number
///         (`vm.load` / `vm.store` / raw `sload`). One constant per declared variable, named after
///         it; `*_OFFSET` is the byte offset of a variable packed into a shared slot.
/// @dev `test/fuzz/StorageSlotPins.t.sol` asserts every constant here against the compiled
///      `.slot` / `.offset` of its variable. When the layout moves, update the numbers here and
///      that test tells you which ones are wrong. Never derive a slot by arithmetic on another.
library GameSlots {
    uint256 internal constant PURCHASE_START_DAY = 0;
    uint256 internal constant DAILY_IDX = 0;
    uint256 internal constant DAILY_IDX_OFFSET = 3;
    uint256 internal constant RNG_REQUEST_TIME = 0;
    uint256 internal constant RNG_REQUEST_TIME_OFFSET = 6;
    uint256 internal constant LEVEL = 0;
    uint256 internal constant LEVEL_OFFSET = 12;
    uint256 internal constant JACKPOT_PHASE_FLAG = 0;
    uint256 internal constant JACKPOT_PHASE_FLAG_OFFSET = 15;
    uint256 internal constant JACKPOT_COUNTER = 0;
    uint256 internal constant JACKPOT_COUNTER_OFFSET = 16;
    uint256 internal constant LAST_PURCHASE_DAY = 0;
    uint256 internal constant LAST_PURCHASE_DAY_OFFSET = 17;
    uint256 internal constant DECIMATOR_FLAGS = 0;
    uint256 internal constant DECIMATOR_FLAGS_OFFSET = 18;
    uint256 internal constant RNG_LOCKED_FLAG = 0;
    uint256 internal constant RNG_LOCKED_FLAG_OFFSET = 19;
    uint256 internal constant PHASE_TRANSITION_ACTIVE = 0;
    uint256 internal constant PHASE_TRANSITION_ACTIVE_OFFSET = 20;
    uint256 internal constant GAME_OVER = 0;
    uint256 internal constant GAME_OVER_OFFSET = 21;
    uint256 internal constant DAILY_JACKPOT_COIN_TICKETS_PENDING = 0;
    uint256 internal constant DAILY_JACKPOT_COIN_TICKETS_PENDING_OFFSET = 22;
    uint256 internal constant JACKPOT_FLAGS = 0;
    uint256 internal constant JACKPOT_FLAGS_OFFSET = 23;
    uint256 internal constant TICKETS_FULLY_PROCESSED = 0;
    uint256 internal constant TICKETS_FULLY_PROCESSED_OFFSET = 24;
    uint256 internal constant TICKET_WRITE_SLOT = 0;
    uint256 internal constant TICKET_WRITE_SLOT_OFFSET = 25;
    uint256 internal constant PRIZE_POOL_FROZEN = 0;
    uint256 internal constant PRIZE_POOL_FROZEN_OFFSET = 26;
    uint256 internal constant DEGENESIS_CLOSED = 0;
    uint256 internal constant DEGENESIS_CLOSED_OFFSET = 27;
    uint256 internal constant SUBS_FULLY_PROCESSED = 0;
    uint256 internal constant SUBS_FULLY_PROCESSED_OFFSET = 28;
    uint256 internal constant HUMAN_READ_COMPLETE = 0;
    uint256 internal constant HUMAN_READ_COMPLETE_OFFSET = 29;
    uint256 internal constant RNG_FLAGS_AND_NUDGES = 0;
    uint256 internal constant RNG_FLAGS_AND_NUDGES_OFFSET = 30;
    uint256 internal constant CURRENT_PRIZE_POOL = 1;
    uint256 internal constant CLAIMABLE_POOL = 1;
    uint256 internal constant CLAIMABLE_POOL_OFFSET = 16;
    uint256 internal constant PRIZE_POOLS_PACKED = 2;
    uint256 internal constant RNG_WORD_CURRENT = 3;
    uint256 internal constant RNG_REQUEST_DAY = 4;
    uint256 internal constant DAILY_COMPLETE = 4;
    uint256 internal constant DAILY_COMPLETE_OFFSET = 3;
    uint256 internal constant LAST_DAILY_REQUEST_WALL_DAY = 4;
    uint256 internal constant LAST_DAILY_REQUEST_WALL_DAY_OFFSET = 27;
    uint256 internal constant LAST_DAILY_COMPLETED_AT = 12;
    uint256 internal constant LAST_DAILY_COMPLETED_AT_OFFSET = 16;
    uint256 internal constant LAST_VRF_PROCESSED_TIMESTAMP = 4;
    uint256 internal constant LAST_VRF_PROCESSED_TIMESTAMP_OFFSET = 4;
    uint256 internal constant TICKET_BUFFER_LEVELS = 4;
    uint256 internal constant TICKET_BUFFER_LEVELS_OFFSET = 10;
    uint256 internal constant LOAN_SEIZE_CURSOR = 4;
    uint256 internal constant LOAN_SEIZE_CURSOR_OFFSET = 16;
    uint256 internal constant TRAIT_BUCKET_STALE = 4;
    uint256 internal constant TRAIT_BUCKET_STALE_OFFSET = 23;
    uint256 internal constant DEC_ENTRIES_LEVEL = 4;
    uint256 internal constant DEC_ENTRIES_LEVEL_OFFSET = 24;
    uint256 internal constant FOIL_SLOT_RETAINED = 41;
    uint256 internal constant FOIL_SLOT_RETAINED_OFFSET = 19;
    uint256 internal constant LOANS = 62;
    uint256 internal constant LOANS_DUE = 63;
    uint256 internal constant LOANS_DUE_COUNT = 64;
    uint256 internal constant DAILY_TICKET_BUDGETS_PACKED = 5;
    uint256 internal constant BALANCES_PACKED = 6;
    uint256 internal constant LVL_TRAIT_ENTRY = 69;
    uint256 internal constant MINT_PACKED = 7;
    uint256 internal constant WALLET_IDS = 61;
    uint256 internal constant RNG_WORD_BY_DAY = 587;
    uint256 internal constant PRIZE_POOL_PENDING_PACKED = 8;
    uint256 internal constant TICKET_QUEUE = 9;
    uint256 internal constant WALLETS = 10;
    uint256 internal constant TICKET_CURSOR = 11;
    uint256 internal constant TICKET_LEVEL = 11;
    uint256 internal constant TICKET_LEVEL_OFFSET = 4;
    uint256 internal constant SNAP_SHIFT = 11;
    uint256 internal constant SNAP_SHIFT_OFFSET = 7;
    uint256 internal constant SNAP_LEVEL = 11;
    uint256 internal constant SNAP_LEVEL_OFFSET = 8;
    uint256 internal constant SNAP_PENDING_SHIFT = 11;
    uint256 internal constant SNAP_PENDING_SHIFT_OFFSET = 11;
    uint256 internal constant TICKET_ROUND = 11;
    uint256 internal constant TICKET_ROUND_OFFSET = 12;
    uint256 internal constant TICKET_SOLO_OFFSET = 11;
    uint256 internal constant TICKET_SOLO_OFFSET_OFFSET = 16;
    uint256 internal constant DEGENERETTE_CURSOR = 11;
    uint256 internal constant DEGENERETTE_CURSOR_OFFSET = 20;
    uint256 internal constant DEGENERETTE_READ_COUNT = 11;
    uint256 internal constant DEGENERETTE_READ_COUNT_OFFSET = 24;
    uint256 internal constant DEGENERETTE_ROUND_LEFT = 11;
    uint256 internal constant DEGENERETTE_ROUND_LEFT_OFFSET = 28;
    uint256 internal constant DEGENESIS_VAULT_BUDGET = 12;
    uint256 internal constant DEGENESIS_CREDIT = 13;
    uint256 internal constant GAME_OVER_STATE_PACKED = 14;
    uint256 internal constant DEGENERETTE_QUEUE = 843;
    uint256 internal constant OPERATOR_APPROVALS = 15;
    uint256 internal constant LEVEL_PRIZE_POOL = 589;
    uint256 internal constant PLAYER_CLAIM_WORD = 16;
    uint256 internal constant LEVEL_DGNRS_PACKED = 17;
    uint256 internal constant DEITY_PASS_PRICE_PAID = 18;
    uint256 internal constant DEITY_PASS_IDS = 19;
    uint256 internal constant DEITY_BY_SYMBOL = 595;
    uint256 internal constant DEGENESIS_ACTIVE = 20;
    uint256 internal constant VRF_COORDINATOR = 21;
    uint256 internal constant VRF_CALLBACK_GAS_LIMIT = 21;
    uint256 internal constant VRF_CALLBACK_GAS_LIMIT_OFFSET = 20;
    /// @dev ticketQueue key bit of the far-future key space (TICKET_FAR_FUTURE_BIT).
    uint256 internal constant TICKET_FAR_FUTURE_KEY_BIT = 1 << 22;
    uint256 internal constant VRF_REQUEST_ID = 21;
    uint256 internal constant VRF_REQUEST_ID_OFFSET = 24;
    uint256 internal constant VRF_KEY_HASH = 22;
    uint256 internal constant VRF_SUBSCRIPTION_ID = 23;
    uint256 internal constant LOOTBOX_RNG_PACKED = 24;
    uint256 internal constant RNG_DAY_TAGS = 25;
    uint256 internal constant DEITY_BOON_PACKED = 26;
    uint256 internal constant DEGENERETTE_RECORD_BOUNTY = 27;
    uint256 internal constant EARLY_TICKET_LEVEL = 28;
    uint256 internal constant VRF_REISSUED_AT = 28;
    uint256 internal constant VRF_REISSUED_AT_OFFSET = 3;
    uint256 internal constant LOOTBOX_EV_CAP_PACKED = 29;
    uint256 internal constant DEC_BATTLE_ENTRIES = 30;
    uint256 internal constant DEC_BATTLE_ROUNDS = 31;
    uint256 internal constant DEC_BATTLE_HEAP = 627;
    uint256 internal constant DEC_BATTLE_PLAYERS = 32;
    uint256 internal constant DAILY_HERO_WAGERS = 581;
    uint256 internal constant YIELD_ACCUMULATOR = 33;
    uint256 internal constant CENTURY_BONUS_USED = 34;
    uint256 internal constant DEITY_PASS_SALES = 35;
    uint256 internal constant PROTOCOL_BOON_POOLS = 831;
    uint256 internal constant PROTOCOL_BOON_ENTRIES = 835;
    uint256 internal constant BOON_PACKED = 36;
    uint256 internal constant SUB_META = 37;
    uint256 internal constant SUBSCRIBERS = 38;
    uint256 internal constant SUB_CURSOR = 39;
    uint256 internal constant SUB_OPEN_CURSOR = 39;
    uint256 internal constant SUB_OPEN_CURSOR_OFFSET = 2;
    uint256 internal constant AFKING_RESET_DAY = 39;
    uint256 internal constant AFKING_RESET_DAY_OFFSET = 4;
    uint256 internal constant BOX_CURSOR = 39;
    uint256 internal constant BOX_CURSOR_OFFSET = 7;
    uint256 internal constant BOX_READ_COUNT = 39;
    uint256 internal constant BOX_READ_COUNT_OFFSET = 13;
    uint256 internal constant SDGNRS_BONUS_LEVEL = 39;
    uint256 internal constant SDGNRS_BONUS_LEVEL_OFFSET = 17;
    uint256 internal constant PENDING_BOX_COUNT = 39;
    uint256 internal constant PENDING_BOX_COUNT_OFFSET = 20;
    uint256 internal constant SUB_BOX_COUNT = 39;
    uint256 internal constant SUB_BOX_COUNT_OFFSET = 22;
    uint256 internal constant AFKING_COHORT_PRICE_MILLI = 39;
    uint256 internal constant AFKING_COHORT_PRICE_MILLI_OFFSET = 24;
    uint256 internal constant AFKING_PROTOCOL_FLAGS = 39;
    uint256 internal constant AFKING_PROTOCOL_FLAGS_OFFSET = 26;
    uint256 internal constant AFKING_ENDPOINT_DAY = 39;
    uint256 internal constant AFKING_ENDPOINT_DAY_OFFSET = 27;
    uint256 internal constant BOX_QUEUE = 839;
    uint256 internal constant FOIL_RECORD = 827;
    uint256 internal constant FOIL_MATCH_CLAIMED = 40;
    uint256 internal constant DAILY_FOIL_DRAW = 593;
    uint256 internal constant FOIL_QUEUE = 841;
    uint256 internal constant FOIL_CURSOR = 41;
    uint256 internal constant FOIL_GENERATION_DAY = 41;
    uint256 internal constant FOIL_GENERATION_DAY_OFFSET = 4;
    uint256 internal constant FOIL_FIRST_DRAW_DAY = 41;
    uint256 internal constant FOIL_FIRST_DRAW_DAY_OFFSET = 7;
    uint256 internal constant FOIL_WRITE_SLOT = 41;
    uint256 internal constant FOIL_WRITE_SLOT_OFFSET = 10;
    uint256 internal constant FOIL_WRITE_COUNT = 41;
    uint256 internal constant FOIL_WRITE_COUNT_OFFSET = 11;
    uint256 internal constant FOIL_READ_COUNT = 41;
    uint256 internal constant FOIL_READ_COUNT_OFFSET = 15;
    uint256 internal constant DEITY_RECIPIENT_BOON_COUNT = 42;
    uint256 internal constant GOLDEN_TICKET = 43;
    uint256 internal constant MIDDAY_RNG_CREDIT = 44;
    uint256 internal constant CENTURY_PRIZE_POOLS = 45;
    uint256 internal constant TICKET_SEATS = 46;
    uint256 internal constant TICKET_GENERATION_START_BLOCK = 47;
    uint256 internal constant DEAD_TALLY_POS = 48;
    uint256 internal constant DEAD_TALLY_FOIL_DAY = 48;
    uint256 internal constant DEAD_TALLY_FOIL_DAY_OFFSET = 4;
    uint256 internal constant DEAD_TALLY_FOIL_IDX = 48;
    uint256 internal constant DEAD_TALLY_FOIL_IDX_OFFSET = 7;
    uint256 internal constant DEAD_TALLY_STAGE = 48;
    uint256 internal constant DEAD_TALLY_STAGE_OFFSET = 11;
    uint256 internal constant DEAD_TRAIT_COUNT = 48;
    uint256 internal constant DEAD_TRAIT_COUNT_OFFSET = 12;
    uint256 internal constant DEAD_UNCREATED = 48;
    uint256 internal constant DEAD_UNCREATED_OFFSET = 14;
    uint256 internal constant DEAD_CREATED = 48;
    uint256 internal constant DEAD_CREATED_OFFSET = 24;
    uint256 internal constant DEAD_POT = 49;
    uint256 internal constant DEAD_TOTAL = 49;
    uint256 internal constant DEAD_TOTAL_OFFSET = 12;
    uint256 internal constant DEAD_UNCREATED_LEFT = 49;
    uint256 internal constant DEAD_UNCREATED_LEFT_OFFSET = 22;
    uint256 internal constant DEAD_CLAIMED = 50;
    uint256 internal constant DEC_BATTLE_QUEUE = 51;
    uint256 internal constant TRAIT_BUCKET_LIVE = 52;
    uint256 internal constant TICKET_PENDING = 54;
    uint256 internal constant JACKPOT_WORK = 55;
    uint256 internal constant FAR_FUTURE_OWED = 57;
    uint256 internal constant DEC_PREVIOUS_STACK = 58;
    uint256 internal constant DEC_PREVIOUS_COUNT = 58;
    uint256 internal constant DEC_PREVIOUS_COUNT_OFFSET = 8;
    uint256 internal constant DEC_JACKPOT_PLANS = 59;
    uint256 internal constant DEC_GENERATED_OWNERS = 60;
    uint256 internal constant DEGENESIS_WORD = 65;
    uint256 internal constant DEGENESIS_DAYS = 66;
    uint256 internal constant DEGENESIS_ORDERS = 67;
    uint256 internal constant REDEMPTION_RESERVE_STORED = 68;
}

/// @title CrapsSlots
/// @notice CrapsBattle storage roots tests address by slot number. Pinned by
///         `test/fuzz/StorageSlotPins.t.sol` against a `CrapsBattleStorage` harness.
library CrapsSlots {
    uint256 internal constant DAY_STAKED = 79;
    uint256 internal constant HIGH_FIELD = 7;

    uint256 internal constant PASS_CREDITS_BY_ID = 9;
    uint256 internal constant FIRST_WINDOW_DAY = 11;
    uint256 internal constant FIRST_WINDOW_DAY_OFFSET = 16;
    uint256 internal constant HIGH_ROLLER_RESERVE = 12;
}

/// @title GameSlotKeys
/// @notice Derived storage keys and field access for Game state, for tests on a deployed Game.
library GameSlotKeys {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @dev The game's stored `dailyIdx`, the logical day.
    function dailyIdx(address game) internal view returns (uint24) {
        return uint24(uint256(vm.load(game, bytes32(GameSlots.DAILY_IDX))) >> (8 * GameSlots.DAILY_IDX_OFFSET));
    }

    /// @dev The game's stored `level`.
    function level(address game) internal view returns (uint24) {
        return uint24(uint256(vm.load(game, bytes32(GameSlots.LEVEL))) >> (8 * GameSlots.LEVEL_OFFSET));
    }

    /// @dev The game's stored `jackpotFlags`.
    function jackpotFlags(address game) internal view returns (uint8) {
        return uint8(uint256(vm.load(game, bytes32(GameSlots.JACKPOT_FLAGS))) >> (8 * GameSlots.JACKPOT_FLAGS_OFFSET));
    }

    /// @dev The game's stored `rngRequestTime`.
    function rngRequestTime(address game) internal view returns (uint48) {
        return uint48(uint256(vm.load(game, bytes32(GameSlots.RNG_REQUEST_TIME))) >> (8 * GameSlots.RNG_REQUEST_TIME_OFFSET));
    }

    /// @dev AFKing boxes stamped by preparation and not yet opened.
    function pendingBoxCount(address game) internal view returns (uint256) {
        return uint16(uint256(vm.load(game, bytes32(GameSlots.PENDING_BOX_COUNT))) >> (8 * GameSlots.PENDING_BOX_COUNT_OFFSET));
    }

    /// @dev The day the current AFKing cohort's boxes are stamped for (`_afkingResetDay`).
    function afkingResetDay(address game) internal view returns (uint24) {
        return uint24(uint256(vm.load(game, bytes32(GameSlots.AFKING_RESET_DAY))) >> (8 * GameSlots.AFKING_RESET_DAY_OFFSET));
    }

    /// @dev The game's stored `vrfRequestId`.
    function vrfRequestId(address game) internal view returns (uint64) {
        return uint64(uint256(vm.load(game, bytes32(GameSlots.VRF_REQUEST_ID))) >> (8 * GameSlots.VRF_REQUEST_ID_OFFSET));
    }

    /// @dev Wallet-table element `id` (key 0-159, owner lane 160-191, half passes 192-255).
    function walletElement(uint32 id) internal pure returns (bytes32) {
        return bytes32(uint256(keccak256(abi.encode(GameSlots.WALLETS))) + id);
    }

    function walletId(address player) internal pure returns (bytes32) {
        return keccak256(abi.encode(player, GameSlots.WALLET_IDS));
    }

    /// @dev Read the forward registry directly, without an extra Game call in call-count fixtures.
    function mintPacked(address player) internal view returns (bytes32) {
        uint32 id = uint32(uint256(vm.load(ContractAddresses.GAME, walletId(player))));
        return mintPacked(id);
    }

    function mintPacked(uint32 id) internal pure returns (bytes32) {
        return keccak256(abi.encode(id, GameSlots.MINT_PACKED));
    }

    /// @dev `balancesPacked[id]` (claimable low 128 | afking high 128).
    function balances(uint32 id) internal pure returns (bytes32) {
        return keccak256(abi.encode(uint256(id), GameSlots.BALANCES_PACKED));
    }

    /// @dev `id`'s 85-bit subscriber lane and set position + 1 (0 = not a member), read
    ///      straight from storage. Lane: id 0-31, quantity-1 32-34, tickets 35, score code
    ///      36-45, checkpoint day 46-67, removal pending 68, checkpoint streak 69-84.
    function subLane(address game, uint32 id) internal view returns (uint256 lane, uint256 position1) {
        uint256 meta = uint256(vm.load(game, keccak256(abi.encode(uint256(id >> 2), GameSlots.SUB_META))));
        position1 = uint64(meta >> ((id & 3) * 64)) & 0x3fff;
        if (position1 == 0) return (0, 0);
        uint256 position = position1 - 1;
        uint256 word = uint256(vm.load(game, bytes32(uint256(keccak256(abi.encode(GameSlots.SUBSCRIBERS))) + position / 3)));
        lane = (word >> ((position % 3) * 85)) & ((uint256(1) << 85) - 1);
    }

    /// @dev The live afking streak the score reads for `id`: the lane's checkpoint streak plus the
    ///      credited days past its checkpoint, 0 for a non-member.
    function liveAfkingStreak(address game, uint32 id) internal view returns (uint32) {
        (uint256 lane, uint256 position1) = subLane(game, id);
        if (position1 == 0) return 0;
        uint256 day = (lane >> 46) & 0x3fffff;
        uint256 endpoint = (uint256(vm.load(game, bytes32(GameSlots.AFKING_ENDPOINT_DAY)))
            >> (GameSlots.AFKING_ENDPOINT_DAY_OFFSET * 8)) & 0xffffff;
        return uint32(((lane >> 69) & 0xffff) + (endpoint > day ? endpoint - day : 0));
    }

    /// @dev Set the HAS_DEITY_PASS score bit in `id`'s mint word. No DeityPass token is minted.
    ///      The wallet must be registered first: an unregistered one reads as ID 0.
    function grantDeityBit(address game, uint32 id) internal {
        require(id != 0, "grantDeityBit: wallet has no ID");
        bytes32 slot = mintPacked(id);
        uint256 word = uint256(vm.load(game, slot)) | (uint256(1) << BitPackingLib.HAS_DEITY_PASS_SHIFT);
        vm.store(game, slot, bytes32(word));
    }

    /// @dev `id`'s daily quantity, 0 for a non-member.
    function subQuantity(address game, uint32 id) internal view returns (uint256) {
        (uint256 lane, uint256 position1) = subLane(game, id);
        return position1 == 0 ? 0 : ((lane >> 32) & 7) + 1;
    }

    /// @dev True while `id` holds an unopened AFKing box of the current cohort: the count is
    ///      nonzero, the sub sits in the box section, the opener cursor has not passed it, and a
    ///      protocol seat bought into the cohort.
    function afkingBoxPending(address game, uint32 id) internal view returns (bool) {
        (, uint256 position) = subLane(game, id);
        if (position == 0) return false;
        uint256 packed = uint256(vm.load(game, bytes32(GameSlots.PENDING_BOX_COUNT)));
        if (uint16(packed >> (8 * GameSlots.PENDING_BOX_COUNT_OFFSET)) == 0) return false;
        if (position > uint16(packed >> (8 * GameSlots.SUB_BOX_COUNT_OFFSET))) return false;
        uint8 flags = uint8(packed >> (8 * GameSlots.AFKING_PROTOCOL_FLAGS_OFFSET));
        if (id == 1 && flags & 1 == 0) return false;
        if (id == 2 && flags & 2 == 0) return false;
        return position - 1 >= uint16(packed >> (8 * GameSlots.SUB_OPEN_CURSOR_OFFSET));
    }

    /// @dev Day whose box `id` has opened: the cohort's stamp day, one earlier while its box is
    ///      pending; 0 for a non-member.
    function afkingOpenedDay(address game, uint32 id) internal view returns (uint32) {
        (, uint256 position) = subLane(game, id);
        if (position == 0) return 0;
        uint32 stamp = afkingResetDay(game);
        return afkingBoxPending(game, id) ? stamp - 1 : stamp;
    }

    /// @dev Root of any `mapping(uint32 => ...)` at `root`, keyed by wallet ID.
    function byId(uint32 id, uint256 root) internal pure returns (bytes32) {
        return keccak256(abi.encode(uint256(id), root));
    }
}
