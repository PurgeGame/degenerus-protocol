// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {RngTags} from "./libraries/RngTags.sol";

/*
 * TERMS OF INTERACTION — submitting a transaction to this contract accepts them.
 *
 * THIS IS GAMBLING. Outcomes are decided by chance. You can lose everything you put in
 * simply by being unlucky. That is the software working exactly as intended. Do not
 * commit funds you are not prepared to lose entirely.
 *
 * The deployed bytecode is the entire agreement and the exclusive source of truth; any
 * comment, name, document or statement that disagrees with it is in error. It has been
 * audited but is not proven correct: it may contain defects the author did not find, and
 * by interacting with it you accept that risk in full.
 *
 * Any state transition the code permits is authorised — including one that exploits a
 * defect, and including sequences the author did not intend or foresee. A bug is not a
 * breach of these terms. There is no unwritten rule behind the code for a permitted
 * transaction to violate, and no unauthorised access to this contract.
 *
 * You bear all resulting loss, whether it follows from chance or from a defect. There is
 * no refund, no rollback and no privileged party able to restore a position.
 *
 * Provided AS IS, without warranty of any kind. Full text: TERMS.md
 */

import "./interfaces/IDegenerusQuests.sol";
import "./interfaces/IDegenerusGame.sol";
import {ICoinflip} from "./interfaces/ICoinflip.sol";
import {ContractAddresses} from "./ContractAddresses.sol";
import {BitPackingLib} from "./libraries/BitPackingLib.sol";
import {GameTimeLib} from "./libraries/GameTimeLib.sol";
import {PriceLookupLib} from "./libraries/PriceLookupLib.sol";
import {EntropyLib} from "./libraries/EntropyLib.sol";

/**
 * @title DegenerusQuests
 * @author Burnie Degenerus
 * @notice Tracks two rotating daily quests and validates player progress against Degenerus game actions.
 *
 * @dev Architecture Overview
 * -----------------------------------------------------------------------------
 * Deployed standalone (Eip170Quests) or inherited by the combined Coinflip shell
 * (GlamsterdamCoinflip). Its ERC-7201 namespace is independent of the host and
 * Affiliate storage. Guarded external entries serve Game, FLIP, Coinflip, Affiliate
 * and Parimutuel; trusted host actions use internal helpers. It manages:
 *   1. Daily quest rolling using VRF entropy
 *   2. Per-player progress tracking with day-gated resets, keyed by the uint32 Game wallet
 *      ID (callers pass the nonzero ID they hold; Quests has no player entry points)
 *   3. Streak accounting with fixed rewards/targets
 *
 * Security Model
 * -----------------------------------------------------------------------------
 * • Player-action handlers are `onlyCoin`-gated (COIN/COINFLIP/GAME/AFFILIATE);
 *   recordCrapsAction_g14623 admits COIN only and recordGrowthBet PARIMUTUEL only
 * • Rolling, afking, streak awards, and the foil handler are GAME-gated
 * • Game address is a compile-time constant
 * • External calls only to the trusted questGame (reads, including the mint word by ID at a
 *   level-quest completion, + recordAfkingSecondary_g3316/floorAfkingStreakBase) and coinflip.creditFlip
 * • No ETH handling or callbacks — reentrancy is not a concern
 *
 * Quest Lifecycle
 * -----------------------------------------------------------------------------
 * 1. GAME (AdvanceModule) calls `rollDailyQuest()` at each daily request with the last applied word
 * 2. Slot 0 is always the fixed MINT_ETH quest: ETH-denominated ticket/lootbox spend, fresh or recycled
 * 3. Slot 1 is a weighted-random quest from the remaining quest types
 * 4. Player actions trigger handle* functions (handlePurchase_g23478, handleFlip_g217, etc.)
 * 5. Progress accumulates until target is met; each completion (primary, secondary, level) credits streak
 *
 * Progress Freshness
 * -----------------------------------------------------------------------------
 * Player progress is tagged with the day it was recorded; when that day no longer
 * matches the active quest day, stale progress is reset via `_questSyncProgress`.
 * Because a slot is only ever re-seeded on a day change, the day tag alone is
 * sufficient — no per-player version copy is kept.
 *
 * Streak System
 * -----------------------------------------------------------------------------
 * • Primary, secondary, and level quests credit the streak independently. A daily
 *   completion adds 1; a level quest adds LEVEL_QUEST_STREAK_BONUS (5). While an
 *   afking run is active after its start day, or on a day an ended run delivered, a slot-0
 *   (primary) completion is streak-neutral locally: the run credits that day's primary
 * • The streak contributes floor(questStreak / 2) whole activity-score points
 *   (uint16-capped, and bounded again by the activity-score cap)
 * • The secondary is gated behind the primary, so the missed-day reset stays keyed
 *   to the primary; while afking the funded auto-buy stands in for the primary
 * • No tiers or difficulty variance; targets are fixed
 * • Missed logical days consume stacked streak shields before resetting the streak; a zero
 *   streak spends none. Calendar delays do not create logical days.
 */
contract DegenerusQuests is IDegenerusQuests {
    /// @custom:storage-location erc7201:degenerus.storage.quests.v1
    /// @dev activeQuestsPacked: two 64-bit daily quest records (day 24b | questType 8b; slot 0
    ///      in bits 0-63, slot 1 in bits 64-127), then the level quest type (bits 128-135) and
    ///      version (bits 136-159), so the daily handlers' warm word also carries the level quest.
    ///      questPlayerState: per-wallet daily progress, streak and shields, keyed by wallet ID.
    ///      levelQuestPlayerState: per-wallet level quest word, keyed by wallet ID: version
    ///      (bits 0-23) | progress (bits 24-151) | completed (bit 152) | growth-bet quest (bit 153).
    struct DegenerusQuestsStorage {
        uint256 activeQuestsPacked;
        mapping(uint32 => PlayerQuestState) questPlayerState;
        mapping(uint32 => uint256) levelQuestPlayerState;
    }

    bytes32 private constant QUESTS_STORAGE_ROOT = 0x04343aaa474371a66bb47cad27e6432f6ed56b02c7b23c6e11e4d1818f7af200;
    error DegenerusQuestsForeignContext();

    /// @dev This implementation has no delegatecall entry. A foreign account cannot
    ///      use its trusted callbacks with an unrelated storage layout.
    modifier questsContext() {
        if (address(this) != ContractAddresses.QUESTS) revert DegenerusQuestsForeignContext();
        _;
    }

    function _questsStorage() private pure returns (DegenerusQuestsStorage storage s) {
        bytes32 root = QUESTS_STORAGE_ROOT;
        assembly ("memory-safe") { s.slot := root }
    }

    // =========================================================================
    //                              CUSTOM ERRORS
    // =========================================================================

    /// @notice Thrown when caller is not an authorized contract (COIN, COINFLIP, GAME, or AFFILIATE).
    error OnlyCoin();

    /// @notice Thrown when caller is not the authorized GAME contract.
    error OnlyGame();

    error OnlyParimutuel();

    // =========================================================================
    //                                EVENTS
    // =========================================================================

    /// @notice Emitted when a quest slot is rolled for a new day.
    event QuestSlotRolled(
        uint24 indexed day,
        uint8 indexed slot,
        uint8 questType,
        uint8 flags,
        uint24 version
    );

    /// @notice Emitted when player quest progress is updated.
    event QuestProgressUpdated(
        uint32 indexed playerId,
        uint24 indexed day,
        uint8 indexed slot,
        uint8 questType,
        uint128 progress,
        uint256 target
    );

    /// @notice Emitted when a quest slot is completed.
    event QuestCompleted(
        uint32 indexed playerId,
        uint24 indexed day,
        uint8 indexed slot,
        uint8 questType,
        uint32 streak,
        uint256 reward
    );

    /// @notice Emitted when quest streak shields are consumed on missed days.
    event QuestStreakShieldUsed(
        uint32 indexed playerId,
        uint16 used,
        uint16 remaining,
        uint24 currentDay
    );

    /// @notice Emitted when quest streak shields are granted (a lootbox boon or a streak-century
    ///         milestone).
    event QuestStreakShieldGranted(
        uint32 indexed playerId,
        uint16 amount,
        uint8 newTotal
    );

    /// @notice Emitted once per level-quest roll (and once for the deploy-time seed) — the
    ///         stored row for the quest the entropy selected, so consumers never replay the
    ///         weighted roll.
    /// @param lvl The level the quest belongs to (current level + 1), the level
    ///        LevelQuestCompleted reports.
    /// @param version The level-quest version that invalidates older player progress.
    /// @param questType The rolled quest type.
    /// @param target Completion target (ETH types scale with that level's ticket price; FLIP
    ///        and count types are fixed).
    event LevelQuestRolled(
        uint24 indexed lvl,
        uint24 version,
        uint8 questType,
        uint256 target
    );

    /// @notice Emitted when the quest streak is set outside a quest completion (streak bonus,
    ///         foil floor, afking handback).
    event QuestStreakBonusAwarded(
        uint32 indexed playerId,
        uint16 amount,
        uint24 newStreak,
        uint24 currentDay
    );

    /// @notice Emitted when quest streak resets due to missed days.
    event QuestStreakReset(
        uint32 indexed playerId,
        uint24 previousStreak,
        uint24 currentDay
    );

    /// @notice Emitted when a player completes the level quest.
    event LevelQuestCompleted(
        uint32 indexed playerId,
        uint24 indexed level,
        uint8 questType,
        uint256 reward
    );

    /// @notice Emitted when a player completes the growth-bet participation quest.
    event GrowthBetQuestCompleted(
        uint32 indexed playerId,
        uint24 indexed level,
        uint256 reward
    );

    // =========================================================================
    //                              CONSTANTS
    // =========================================================================

    // -------------------------------------------------------------------------
    // Unit Conversions
    // -------------------------------------------------------------------------

    /// @dev FLIP per ticket price unit (1000 FLIP); scales the FLIP quest targets.
    uint256 private constant PRICE_COIN_UNIT = 1000;

    // -------------------------------------------------------------------------
    // Quest Type Constants
    // -------------------------------------------------------------------------

    /// @dev Number of concurrent quest slots per day.
    uint8 private constant QUEST_SLOT_COUNT = 2;

    /// @dev Fixed reward for the slot 0 quest.
    uint256 private constant QUEST_SLOT0_REWARD = 100;

    /// @dev Fixed reward for the random (slot 1) quest.
    uint256 private constant QUEST_RANDOM_REWARD = 100;

    /// @dev The highest protocol-seat wallet ID (Vault 1, sDGNRS 2): their runs never take the
    ///      start-day primary credit.
    uint32 private constant SDGNRS_WALLET_ID = 2;

    /// @dev Milestone streak-shield grant: +1 shield each time the quest streak reaches a
    ///      new multiple of this interval (100, 200, …). shieldCenturyHighWater is a uint8
    ///      so the milestones end at century 255 (streak 25,500); later centuries grant nothing.
    uint16 private constant CENTURY_SHIELD_INTERVAL = 100;

    /// @dev Held-balance cap for the century milestone grant: the milestone path never lifts a
    ///      player's streakShield above this. Other shield sources (lootbox/deity boons) are
    ///      unaffected and keep their own uint8-saturating semantics.
    uint8 private constant CENTURY_SHIELD_MAX_HELD = 10;

    /// @dev Streak bump granted on a LEVEL quest completion. A daily quest completion advances the
    ///      quest streak by 1; finishing the harder per-level quest advances it by this amount.
    ///      Applied identically off a run (manual `state.streak`, saturating at uint16 max) and
    ///      while afking (the Sub streak base, via recordAfkingSecondary_g3316).
    uint16 private constant LEVEL_QUEST_STREAK_BONUS = 5;

    /// @dev Quest type: mint tickets using ETH.
    uint8 private constant QUEST_TYPE_MINT_ETH = 1;

    /// @dev Quest type: stake FLIP in the coinflip mechanism.
    uint8 private constant QUEST_TYPE_FLIP = 2;

    /// @dev Quest type: earn affiliate commissions.
    uint8 private constant QUEST_TYPE_AFFILIATE = 3;

    /// @dev Quest type: buy a foil pack. Seeded into slot 1 on day 1, forced into slot 1 on
    ///      each level's final jackpot day (rollDailyQuest forceFoil) and excluded from the
    ///      random pool, so it only ever lands on those days.
    uint8 private constant QUEST_TYPE_FOIL = 4;

    /// @dev Quest type: participate in decimator burns.
    uint8 private constant QUEST_TYPE_DECIMATOR = 5;

    /// @dev Quest type: purchase loot boxes.
    uint8 private constant QUEST_TYPE_LOOTBOX = 6;

    /// @dev Quest type: place Degenerette bets using ETH.
    uint8 private constant QUEST_TYPE_DEGENERETTE_ETH = 7;

    /// @dev Quest type: place Degenerette bets using FLIP.
    uint8 private constant QUEST_TYPE_DEGENERETTE_FLIP = 8;

    /// @dev Quest type: mint tickets using FLIP tokens. Type 0 marks "no quest rolled".
    uint8 private constant QUEST_TYPE_MINT_FLIP = 9;

    /// @dev Quest type: join a paid craps battle. Random daily slot 1 only.
    uint8 private constant QUEST_TYPE_CRAPS_JOIN = 10;

    /// @dev Quest type: buy a craps full-day pass. Level quest only.
    uint8 private constant QUEST_TYPE_CRAPS_DAY_PASS = 11;

    /// @dev Iteration bound over the BASE types (0..9) — the ones carried in the weight array.
    ///      The two craps types sit outside it: each is offered as a context-specific weight-1
    ///      TAIL by whichever roll may produce it, so neither widens the array or the walk, and
    ///      neither can surface in the other's context.
    uint8 private constant QUEST_TYPE_BASE_COUNT = 10;

    /// @dev The level the deploy-time seeded quest belongs to. The game opens at `level == 0`
    ///      and its first purchase phase runs for `level + 1`, so that level is provably 1.
    uint24 private constant GENESIS_QUEST_LEVEL = 1;

    // -------------------------------------------------------------------------
    // Quest Targets (fixed)
    // -------------------------------------------------------------------------

    /// @dev Fixed mint target in whole tickets (1 ticket = 1000 FLIP).
    uint32 private constant QUEST_MINT_TARGET = 1;

    /// @dev Fixed foil-pack target in whole packs (buy one foil pack).
    uint32 private constant QUEST_FOIL_TARGET = 1;

    /// @dev Fixed craps target: one qualifying action. Both craps quests are pass/fail, counted
    ///      like FOIL rather than accumulated, so their stored unit is a raw count.
    uint32 private constant QUEST_CRAPS_TARGET = 1;

    /// @dev Fixed FLIP target for flip/decimator/degenerette-FLIP quests (2x price in FLIP).
    uint256 private constant QUEST_FLIP_TARGET = 2 * PRICE_COIN_UNIT;

    /// @dev Fixed FLIP target for the affiliate quest (0.6x price in FLIP). Lower than the
    ///      shared FLIP target because affiliate progress is mostly not self-served: it needs a
    ///      referee to buy AND the 75/20/5 payout roll to land on the affiliate, neither of
    ///      which the player controls. (A GNRUS ticket donation credits its donor's whole share
    ///      without the roll, against ETH the donor gives away.)
    uint256 private constant QUEST_AFFILIATE_TARGET = (6 * PRICE_COIN_UNIT) / 10;

    /// @dev Fixed ETH multiplier for lootbox quests (2x current mint price).
    uint256 private constant QUEST_LOOTBOX_TARGET_MULTIPLIER = 2;

    /// @dev Fixed ETH multiplier for deposit quest (1x current mint price).
    uint256 private constant QUEST_DEPOSIT_ETH_TARGET_MULTIPLIER = 1;

    /// @dev Hard cap for ETH quest requirements (safeguard).
    uint256 private constant QUEST_ETH_TARGET_CAP = 0.5 ether;

    /// @dev Level boundary for special decimator quest availability.
    uint24 private constant DECIMATOR_SPECIAL_LEVEL = 100;

    // =========================================================================
    //                           CONSTANT ADDRESSES
    // =========================================================================

    /// @dev Reference to the Degenerus game contract for state queries.
    IDegenerusGame internal constant questGame = IDegenerusGame(ContractAddresses.GAME);

    /// @dev Reference to the coinflip contract for crediting flip stakes.
    ICoinflip internal constant coinflip = ICoinflip(ContractAddresses.COINFLIP);

    // =========================================================================
    //                                 STRUCTS
    // =========================================================================

    /**
     * @notice Definition of a quest that is active for the current day.
     * @dev In-memory working shape; both active quests are persisted together in the
     *      single packed `activeQuestsPacked` slot (64 bits per quest record).
     *
     * Record layout (low to high bits):
     * +-------------+----------+
     * | day (24b)   | type(8b) |
     * +-------------+----------+
     */
    struct DailyQuest {
        uint24 day;       // Quest day identifier (derived by caller, not block timestamp)
        uint8 questType;  // One of the QUEST_TYPE_* constants
    }

    /**
     * @notice Progress and streak bookkeeping per player.
     * @dev Stored per-player in `questPlayerState` mapping.
     *
     * Streak Mechanics:
     * - `streak` increments on every completion (primary, secondary, level credit
     *   independently; each slot is deduped to once per day by `completionMask`)
     * - `baseStreak` snapshots streak at day start for consistent view rendering; an afking
     *   handback rewrites it
     * - `lastActiveDay` is the reset anchor: the last slot-0 (funded primary mint) completion, streak-bonus award, foil floor or delivered afking endpoint day
     * - Missing a logical day after lastActiveDay resets the streak unless shields cover it;
     *   while afking nothing is billed, the manual streak is dormant and finalizeAfking
     *   overwrites it
     *
     * Progress Freshness:
     * - `lastProgressDay{0,1}` must match the active quest day
     * - Mismatch triggers automatic progress reset via `_questSyncProgress`
     *
     * Completion Mask Layout:
     * +---------+---------+
     * | bit 1   | bit 0   |
     * | slot 1  | slot 0  |
     * +---------+---------+
     */
    // All fields pack into a single 32-byte slot (29 bytes used). The per-slot day and
    // progress markers are separate fields because a fixed array would take its own slot.
    // Daily progress is held in a compact per-family unit (see `_progressUnit`) so it
    // fits uint16.
    struct PlayerQuestState {
        uint24 lastCompletedDay;   // Last day the primary (slot 0) was credited: completed off a run, or delivered by a run that has since ended (a primary completed on that day is then streak-neutral and unpaid, and the day's secondary is not held behind it)
        uint24 lastActiveDay;      // Reset anchor: last primary (slot-0) completion, streak-bonus award, foil floor or delivered afking endpoint day
        uint24 lastSyncDay;        // Day we last reset progress/completionMask
        uint16 streak;             // Running quest-completion streak (primary + secondary + level); uint16-capped, bounded downstream by the activity-score hard cap
        uint16 baseStreak;         // Snapshot of streak at start of day, or the afking handback (for rewards)
        uint8 shieldCenturyHighWater; // Highest streak-century credited a milestone shield this run; re-arms down on a streak reset so a genuine re-climb re-earns, while preventing double-credit of a century already passed within the run
        uint24 lastProgressDay0;   // Slot 0: day when progress was recorded
        uint24 lastProgressDay1;   // Slot 1: day when progress was recorded
        uint16 progress0;          // Slot 0: accumulated progress in stored units (milli-ETH / whole-FLIP / ticket count)
        uint16 progress1;          // Slot 1: accumulated progress in stored units
        uint8 completionMask;      // Bits 0-1: per-slot completion (deduped once-per-day; each completion credits the streak, except a slot-0 completion on a later day of an active afking run or on a day an ended run already delivered); bit 2: SECONDARY_MET
        uint8 streakShield;        // Stackable quest-streak shields, consumed on missed days to preserve streak
        uint24 afkingSince;        // Logical day the current afking run began (GAME-only, subscribe→finalize); 0 = not afking (runs begin on day 1 or later). While set, slot-0 completions are streak-neutral and pay no immediate reward (the run credits its days) except on the start day, which the run does not credit (unless an earlier run already delivered that day); a secondary/level completion bumps the afking sub's streak base (recordAfkingSecondary_g3316) so the unified score reflects it
    }

    /// @dev completionMask bit 2: the secondary met its target while held behind the primary, which
    ///      completes it on the same day. A day whose primary is already credited holds nothing,
    ///      so it never sets this bit. The day reset clears it with the slot bits.
    uint8 private constant SECONDARY_MET = 4;

    /// @dev Level quest type/version positions in activeQuestsPacked.
    uint256 private constant LEVEL_QUEST_TYPE_SHIFT = 128;
    uint256 private constant LEVEL_QUEST_VERSION_SHIFT = 136;
    uint256 private constant LEVEL_QUEST_MASK = uint256(type(uint32).max) << LEVEL_QUEST_TYPE_SHIFT;
    /// @dev levelQuestPlayerState positions above the 24-bit version.
    uint256 private constant LQ_PROGRESS_SHIFT = 24;
    uint256 private constant LQ_COMPLETED_BIT = 152;

    constructor() {
        // Seed the level-1 quest at deploy so a level quest is always active: `rollLevelQuest`
        // fires only at the daily request that moves `level` and rolls for `level + 1`, so the
        // first roll is for level 2.
        //
        // The type is FIXED because no VRF word exists at deploy, and block data would put an
        // ambient value into quest selection. Genesis is the one point where every player has
        // identical (empty) state, so an announced quest confers no edge. MINT_ETH is the
        // action every level-1 player takes anyway, and it is ETH-funded (the FLIP types need
        // FLIP nobody has yet).
        //
        // Version starts at 1, not 0, so a player carrying the zero-initialized
        // `levelQuestPlayerState` takes the normal stale-progress reset path rather than
        // matching version 0. The first roll bumps it to 2 for level 2.
        _storeLevelQuest(QUEST_TYPE_MINT_ETH, 1);
        emit LevelQuestRolled(
            GENESIS_QUEST_LEVEL,
            1,
            QUEST_TYPE_MINT_ETH,
            _levelQuestTargetValue(
                QUEST_TYPE_MINT_ETH,
                PriceLookupLib.priceForLevel(GENESIS_QUEST_LEVEL)
            )
        );

        // Seed logical day 1's daily quest pair for the same reason: the first rollDailyQuest
        // fires at day 2's request. Types are fixed (no word exists): slot 0 is MINT_ETH and
        // slot 1 is FOIL, a foil pack being buyable from deploy.
        uint24 day0 = 1;
        DailyQuest[QUEST_SLOT_COUNT] memory seeded;
        _seedQuestType(seeded[0], day0, QUEST_TYPE_MINT_ETH);
        _seedQuestType(seeded[1], day0, QUEST_TYPE_FOIL);
        _storeActiveQuests(seeded);
        emit QuestSlotRolled(day0, 0, QUEST_TYPE_MINT_ETH, 0, day0);
        emit QuestSlotRolled(day0, 1, QUEST_TYPE_FOIL, 0, day0);

        // Register this contract's ENS reverse name (best-effort; skipped when the
        // registrar is unset — local/test/testnet builds). The setName(string)
        // selector is shared by the L1 ReverseRegistrar and Base's L2ReverseRegistrar.
        address ensReg = ContractAddresses.ENS_REVERSE_REGISTRAR;
        if (ensReg != address(0)) {
            (bool ok, ) = ensReg.call(
                // raw-selectors: justified — best-effort ENS reverse-name; setName(string) has no deploy-wide bound interface and must not revert deployment
                abi.encodeWithSignature("setName(string)", "quests.degenerus.eth")
            );
            ok;
        }
    }

    // =========================================================================
    //                       ACTIVE-QUEST PACK / UNPACK
    // =========================================================================

    /// @dev Materializes both active quests from the packed slot with a single SLOAD.
    function _loadActiveQuests() private view returns (DailyQuest[QUEST_SLOT_COUNT] memory quests) {
        uint256 packed = _questsStorage().activeQuestsPacked;
        quests[0] = _unpackQuestRecord(uint64(packed));
        quests[1] = _unpackQuestRecord(uint64(packed >> 64));
    }

    /// @dev Replace the daily pair while preserving the independent level quest epoch.
    function _storeActiveQuests(DailyQuest[QUEST_SLOT_COUNT] memory quests) private {
        _questsStorage().activeQuestsPacked =
            (_questsStorage().activeQuestsPacked & ~uint256(type(uint128).max)) |
            uint256(_packQuestRecord(quests[0])) |
            (uint256(_packQuestRecord(quests[1])) << 64);
    }

    /// @dev Replace only the level type/version; daily quest rolls and level rolls commute.
    function _storeLevelQuest(uint8 questType, uint24 version) private {
        _questsStorage().activeQuestsPacked = (_questsStorage().activeQuestsPacked & ~LEVEL_QUEST_MASK) |
            (uint256(questType) << LEVEL_QUEST_TYPE_SHIFT) |
            (uint256(version) << LEVEL_QUEST_VERSION_SHIFT);
    }

    /// @dev Decodes one 64-bit quest record: day (24b) | questType (8b).
    function _unpackQuestRecord(uint64 record) private pure returns (DailyQuest memory quest) {
        quest.day = uint24(record);
        quest.questType = uint8(record >> 24);
    }

    /// @dev Encodes one quest into its 64-bit record: day (24b) | questType (8b).
    function _packQuestRecord(DailyQuest memory quest) private pure returns (uint64) {
        return uint64(quest.day) | (uint64(quest.questType) << 24);
    }

    // =========================================================================
    //                              MODIFIERS
    // =========================================================================

    /// @dev Restricts access to authorized COIN, COINFLIP, GAME, or AFFILIATE contracts.
    modifier onlyCoin() {
        address sender = msg.sender;
        if (
            sender != ContractAddresses.COIN &&
            sender != ContractAddresses.COINFLIP &&
            sender != ContractAddresses.GAME &&
            sender != ContractAddresses.AFFILIATE
        ) revert OnlyCoin();
        _;
    }

    modifier onlyGame() {
        if (msg.sender != ContractAddresses.GAME) revert OnlyGame();
        _;
    }

    // =========================================================================
    //                            QUEST ROLLING
    // =========================================================================

    /// @notice Roll the daily quest set. Slot 0 is always MINT_ETH; slot 1 is random, except on a
    ///         decimator window's opening day (forced DECIMATOR), a level's final jackpot day
    ///         (forced FOIL), the first jackpot day (forced MINT_FLIP) and day 2 (LOOTBOX).
    /// @dev Idempotent per day. Called by AdvanceModule at each fresh daily request, so the day's
    ///      quests are live from that request.
    /// @param day The quest day being rolled.
    /// @param entropy The last applied daily word for the slot-1 roll; 0 only on day 2, which has
    ///        no prior word and takes LOOTBOX.
    /// @param forceMintFlip True on a standard level's first jackpot day: slot 1 is MINT_FLIP. FLIP
    ///        buys route to the jackpot level from that day's request until the next one, so FLIP
    ///        minting is open for the whole quest day. MINT_FLIP is never in the random pool, so it
    ///        lands only on such a day.
    /// @param forceFoil True on a level's final jackpot day: slot 1 is the buy-a-foil-pack quest.
    ///        Takes precedence over forceMintFlip.
    /// @param forceDecimator True on the day a decimator burn window arms: slot 1 is the
    ///        decimator quest, outranking both other forces so the window's opening day always
    ///        carries it. On an x4/x99 level this is that level's first jackpot day, so it
    ///        displaces forceMintFlip there; if that level also collapses its phase in one day
    ///        (turbo) it displaces forceFoil too.
    function rollDailyQuest(
        uint24 day,
        uint256 entropy,
        bool forceMintFlip,
        bool forceFoil,
        bool forceDecimator
    ) external questsContext onlyGame {
        DailyQuest[QUEST_SLOT_COUNT] memory quests = _loadActiveQuests();
        if (quests[0].day == day) return;

        // Slot 0: always MINT_ETH — just stamp the day
        _seedQuestType(quests[0], day, QUEST_TYPE_MINT_ETH);

        // Slot 1: DECIMATOR forced on the day a burn window arms, else FOIL on the day the
        // purchase phase opens, else MINT_FLIP on the first jackpot day (FLIP minting open all day),
        // else LOOTBOX on day 2, else a weighted random distinct from slot 0. Neither FOIL nor
        // MINT_FLIP is in the random pool (see _bonusQuestType), so FOIL lands only on its forced
        // day or day 1 and MINT_FLIP only on its forced day; DECIMATOR is additionally rollable at
        // random for the rest of a window.
        uint8 bonusType;
        if (forceDecimator) {
            bonusType = QUEST_TYPE_DECIMATOR;
        } else if (forceFoil) {
            bonusType = QUEST_TYPE_FOIL;
        } else if (forceMintFlip) {
            bonusType = QUEST_TYPE_MINT_FLIP;
        } else if (entropy == 0) {
            bonusType = QUEST_TYPE_LOOTBOX;
        } else {
            uint256 bonusEntropy = EntropyLib.hash2(RngTags.QUEST_DAILY, entropy);
            bonusType = _bonusQuestType(
                bonusEntropy,
                QUEST_TYPE_MINT_ETH,
                _canRollDecimatorQuest(),
                QUEST_TYPE_CRAPS_JOIN
            );
        }
        _seedQuestType(quests[1], day, bonusType);
        _storeActiveQuests(quests);

        // The version position carries the day tag — the freshness marker for the roll.
        emit QuestSlotRolled(day, 0, QUEST_TYPE_MINT_ETH, 0, day);
        emit QuestSlotRolled(day, 1, bonusType, 0, day);
    }

    /**
     * @notice Award quest streak bonus to a player.
     * @dev Access: GAME contract only.
     *      Syncs per-day bookkeeping before awarding the bonus.
     *      Silently returns if amount is zero or currentDay is zero.
     *      Clamps at uint16 max on overflow.
     * @param id Wallet ID of the player to receive the streak bonus.
     * @param amount Number of streak days to add.
     * @param currentDay The caller's current logical game day; the streak syncs on it.
     * @custom:reverts OnlyGame When caller is not the GAME contract.
     */
    function awardQuestStreakBonus(uint32 id, uint16 amount, uint24 currentDay) external questsContext {
        // The whole-day craps ticket's streak credit does NOT come through this door: it rides
        // the burn's flag byte into recordCrapsAction, which reaches the same private body.
        if (msg.sender != ContractAddresses.GAME) revert OnlyGame();
        _awardStreakBonus(id, amount, currentDay);
    }

    /// @dev The streak-bonus body, callable from inside this contract. `recordCrapsAction_g14623` reaches
    ///      it for the whole-day craps ticket so the period-0 purchase keeps its +1/+5 without a
    ///      second Craps->Quests call on top of the burn it already routes through FLIP.
    ///      `currentDay` is the Game's current logical day as the caller read it.
    function _awardStreakBonus(uint32 id, uint16 amount, uint24 currentDay) private {
        if (amount == 0 || currentDay == 0) return;

        PlayerQuestState storage state = _questsStorage().questPlayerState[id];
        _questSyncState(state, id, currentDay);

        // While afking the manual streak is dormant and finalizeAfking overwrites it; writing it
        // here would discard the bonus at finalize and orphan a century shield granted off the
        // soon-overwritten value (which the high-water re-arm then lets a later re-climb re-grant).
        // Route the bonus into the afking sub streak base, as the daily (+1) and level-quest
        // secondary completions do, so it is reconciled into the earned streak and the
        // century shield is granted once off the reconciled value at finalize.
        if (state.afkingSince != 0) {
            questGame.recordAfkingSecondary_g3316(id, amount);
            return;
        }

        uint16 prevStreak = state.streak;
        uint32 updated = uint32(prevStreak) + uint32(amount);
        uint16 newStreak = updated > type(uint16).max ? type(uint16).max : uint16(updated);
        state.streak = newStreak;
        _grantCenturyShield(id, state);

        if (state.lastActiveDay < currentDay) {
            state.lastActiveDay = currentDay;
        }
        emit QuestStreakBonusAwarded(id, amount, newStreak, currentDay);
    }

    /// @dev A foil purchase guarantees a quest streak of at least this floor, and the pack's
    ///      frozen activity score counts a streak of at least this floor.
    uint16 internal constant FOIL_STREAK_FLOOR = 12;

    /**
     * @notice Raise a player's quest streak to a floor of 12 as a foil-pack benefit.
     * @dev Called from handleFoilPurchase (GAME-gated) AFTER the buy's own primary + secondary
     *      quest completions, so it applies on top of them. Unconditional on quest state (a foil
     *      purchase boosts the streak even if no daily quest completed); never lowers an
     *      already-higher streak. The caller syncs
     *      the day-lapse state first, so a foil buy restores the streak floor even after a
     *      missed-day reset.
     *      For a mid-run afker, whose reward streak is the afking sub base plus funded delivered
     *      days (independent of state.streak), the same floor is applied to that base via the
     *      afking module — before the manual-streak early-return below, so it reaches the afker
     *      even when their manual streak is already at the floor.
     * @param id Wallet ID of the player who bought the foil pack.
     * @param currentDay The live quest day, which the caller synced.
     */
    function _foilStreakFloor(uint32 id, PlayerQuestState storage state, uint24 currentDay) private {
        if (currentDay == 0) return;
        // The caller already synced this day. Neither the purchase legs' credits nor the
        // afking callbacks can roll quests or reset lastSyncDay.
        if (state.afkingSince != 0) {
            questGame.floorAfkingStreakBase(id, FOIL_STREAK_FLOOR);
        }
        uint16 prev = state.streak;
        if (prev >= FOIL_STREAK_FLOOR) return;
        state.streak = FOIL_STREAK_FLOOR;
        if (state.lastActiveDay < currentDay) {
            state.lastActiveDay = currentDay;
        }
        emit QuestStreakBonusAwarded(id, FOIL_STREAK_FLOOR - prev, FOIL_STREAK_FLOOR, currentDay);
    }

    /**
     * @notice Grant quest streak shields to a player. Each shield absorbs one missed day,
     *         preserving the streak instead of resetting it (consumed in `_questSyncState`).
     * @dev Access: GAME contract only (the lootbox quest-shield boon routes through GAME).
     *      Silently returns on zero amount. The shield count is a uint8 and
     *      saturates at 255 — far above any reachable balance.
     * @param id Wallet ID of the player to receive shields.
     * @param amount Number of shields to add.
     * @custom:reverts OnlyGame When caller is not GAME contract.
     */
    function awardQuestStreakShield(uint32 id, uint16 amount) external questsContext onlyGame {
        if (amount == 0) return;
        PlayerQuestState storage state = _questsStorage().questPlayerState[id];
        uint256 updated = uint256(state.streakShield) + amount;
        uint8 newShield = updated > type(uint8).max ? type(uint8).max : uint8(updated);
        state.streakShield = newShield;
        emit QuestStreakShieldGranted(id, amount, newShield);
    }

    /// @dev Milestone streak-shield grant. Called after every write to `state.streak`: each
    ///      newly-reached streak-century (100, 200, …) grants +1 shield, but never lifts the held
    ///      balance above CENTURY_SHIELD_MAX_HELD — a player already at or above the cap gets
    ///      nothing. `shieldCenturyHighWater` tracks the highest century already credited and
    ///      re-arms DOWN when the streak drops below it (a reset/decay), so a player who loses the
    ///      streak and genuinely re-climbs earns each century marker again. `shieldCenturyHighWater`
    ///      is a uint8, so the milestones end at century 255 (streak 25,500): later centuries
    ///      grant nothing. Reuses streakShield consumed in `_questSyncState`.
    function _grantCenturyShield(uint32 id, PlayerQuestState storage state) private {
        uint256 century = uint256(state.streak) / CENTURY_SHIELD_INTERVAL;
        if (century > type(uint8).max) century = type(uint8).max;
        uint256 highWater = state.shieldCenturyHighWater;
        if (century < highWater) {
            state.shieldCenturyHighWater = uint8(century);
            return;
        }
        if (century == highWater) return;
        uint256 owed = century - highWater;
        state.shieldCenturyHighWater = uint8(century);
        uint256 held = state.streakShield;
        if (held >= CENTURY_SHIELD_MAX_HELD) return;
        uint256 granted = held + owed > CENTURY_SHIELD_MAX_HELD
            ? CENTURY_SHIELD_MAX_HELD - held
            : owed;
        uint8 newShield = uint8(held + granted);
        state.streakShield = newShield;
        emit QuestStreakShieldGranted(id, uint16(granted), newShield);
    }

    /**
     * @notice Begins an afking run for a subscriber: snapshots the (missed-day-synced) streak and
     *         records the run's start day so later slot-0 completions are streak-neutral.
     * @dev GAME-only. While afking, the Game-side run's derived streak owns the player's quest
     *      streak; the manual `state.streak` is dormant and is
     *      overwritten by `finalizeAfking` when the run ends. Returns the synced streak so the
     *      caller can base the run's snapshot on it.
     *
     *      Syncs day-reset state first (billing any missed days before the run) so the snapshot is
     *      honest, then sets `afkingSince` to `currentDay`. The run credits from the next day,
     *      so a primary completed on `currentDay` still credits like one off a run. Does not
     *      touch the slot-1 quest.
     * @param id Wallet ID of the subscriber starting an afking run.
     * @param currentDay The caller's current logical game day (1 or later); the streak syncs on
     *        it.
     * @return streak The player's synced streak at the start of the run.
     * @custom:reverts OnlyGame When caller is not GAME contract.
     */
    function beginAfking(uint32 id, uint24 currentDay)
        external questsContext
        onlyGame
        returns (uint24 streak)
    {
        PlayerQuestState storage state = _questsStorage().questPlayerState[id];
        if (currentDay != 0) _questSyncState(state, id, currentDay);
        // One read and one write of the packed word: `streak` (bits 72..87) out, `afkingSince`
        // (bits 208..231) in.
        uint256 word;
        assembly ("memory-safe") { word := sload(state.slot) }
        streak = uint16(word >> 72);
        word = (word & ~(uint256(type(uint24).max) << 208)) | (uint256(currentDay) << 208);
        assembly ("memory-safe") { sstore(state.slot, word) }
    }

    /**
     * @notice Ends an afking run: hands the afking-computed streak back to the manual quest
     *         system. Idempotent — a no-op unless the player is currently afking.
     * @dev GAME-only, called on every run-ending path (cancel, funding expiry, loan seizure)
     *      before the run leaves the subscriber set. Every day after the start day up to the reward
     *      endpoint is a delivered day of the run, so the run hands back its earned streak intact.
     *      An endpoint the run delivered (any day after its start day) anchors the manual system
     *      there, so the first sync after the run bills only the logical days after it, and is
     *      stamped as that day's credited primary: a manual primary completed later that day is
     *      streak-neutral and pays nothing, and the day's secondary is not held behind it. A manual
     *      primary completion during the run sets `lastActiveDay` to a day no later than the
     *      endpoint, so the endpoint is the later anchor. A run that ends on its start day
     *      delivered nothing: the anchor stays where the manual system put it, and `beginAfking`
     *      synced that day, so the next sync bills the start day unless a primary completed it.
     *      An account with no anchor that ends such a run holding a streak is anchored the day
     *      before the endpoint, so that streak can lapse (the level-quest credit's rule). No miss is
     *      billed while the run is open (`_questSyncState`), so nothing here restores or re-bills
     *      shields. The day's streak snapshot takes the handed-back streak, so the streak readers
     *      show it on a day the account already synced. A double-call is safe: the second finds
     *      `afkingSince` already 0 and returns.
     * @param id Wallet ID of the subscriber whose run is ending.
     * @param earnedStreak The run's live streak at the reward endpoint, Game-computed.
     * @param afkingCoveredDay The run's reward endpoint (its last delivered day).
     * @custom:reverts OnlyGame When caller is not GAME contract.
     */
    function finalizeAfking(
        uint32 id,
        uint24 earnedStreak,
        uint24 afkingCoveredDay
    ) external questsContext onlyGame {
        PlayerQuestState storage state = _questsStorage().questPlayerState[id];
        if (state.afkingSince == 0) return; // idempotent: already finalized / never afking
        uint16 handed = earnedStreak > type(uint16).max ? type(uint16).max : uint16(earnedStreak);
        state.streak = handed;
        state.baseStreak = handed;
        _grantCenturyShield(id, state);

        // A day the run delivered already carries its primary credit: anchor and stamp it, so a
        // manual primary completed later that day pays nothing more. A run ended on its start day
        // delivered nothing: that day stays open, billed like any day the manual system did not cover.
        if (afkingCoveredDay > state.afkingSince) {
            state.lastActiveDay = afkingCoveredDay;
            state.lastCompletedDay = afkingCoveredDay;
        } else if (handed != 0 && state.lastActiveDay == 0 && afkingCoveredDay > 1) {
            state.lastActiveDay = afkingCoveredDay - 1;
        }
        state.afkingSince = 0;
        emit QuestStreakBonusAwarded(id, 0, earnedStreak, afkingCoveredDay);
    }

    // =========================================================================
    //                      PROGRESS HANDLERS (COIN-ONLY)
    // =========================================================================
    // All handle* functions follow a common pattern:
    // 1. Early-exit if amount invalid or no active quest day
    // 2. Sync player state (reset streak if day missed, snapshot baseStreak)
    // 3. Find matching quest slot for the action type
    // 4. Sync slot progress (reset if day changed)
    // 5. Accumulate progress and check against fixed target
    // 6. On completion, credit rewards and check if other slot also completes
    //
    // Return values are consistent across all handlers:
    // - reward: FLIP to credit (whole FLIP)
    // - questType: The type of quest that was processed
    // - streak: Player's current streak after this action
    // - completed: True if a quest was completed by this action

    /**
     * @notice Handle flip-stake progress credited in whole FLIP.
     * @dev Access: COIN, COINFLIP, GAME, or AFFILIATE contract only (`onlyCoin`).
     *      Progress tracks cumulative flip volume for the day.
     * @param id Wallet ID of the deposit's funder (the player who staked FLIP or paid for the gift).
     * @param flipCredit Amount of FLIP staked (in base units).
     * @param day The Game's current logical day, as the caller holds it.
     * @return reward FLIP earned (whole FLIP).
     * @return questType The type of quest that was processed.
     * @return streak Player's current streak after this action.
     * @return completed True if a quest was completed by this action.
     * @custom:reverts OnlyCoin When caller is not COIN, COINFLIP, GAME, or AFFILIATE.
     */
    function handleFlip_g217(uint32 id, uint256 flipCredit, uint24 day) external questsContext onlyCoin
        returns (uint256 reward, uint8 questType, uint32 streak, bool completed)
    {
        return _handleFlip(id, flipCredit, day);
    }

    /// @dev Only the guarded wrapper or a trusted co-located action may enter.
    function _handleFlip(uint32 id, uint256 flipCredit, uint24 day) internal
        returns (uint256 reward, uint8 questType, uint32 streak, bool completed)
    {
        DailyQuest[QUEST_SLOT_COUNT] memory quests = _loadActiveQuests();
        uint24 currentDay = _currentQuestDay(quests, day);
        PlayerQuestState storage state = _questsStorage().questPlayerState[id];
        if (flipCredit == 0 || currentDay == 0) {
            return (0, quests[0].questType, state.streak, false);
        }
        _questSyncState(state, id, currentDay);
        _handleLevelQuestProgress(id, QUEST_TYPE_FLIP, flipCredit, 0, false);

        (DailyQuest memory quest, uint8 slotIndex) = _currentDayQuestOfType(quests, currentDay, QUEST_TYPE_FLIP);
        if (slotIndex == type(uint8).max) {
            return (0, QUEST_TYPE_FLIP, state.streak, false);
        }

        uint16 progressAfter = _clampedAddU16(
            _questSyncProgress(state, slotIndex, currentDay),
            _toStoredProgress(quest.questType, flipCredit)
        );
        _setProgressOf(state, slotIndex, progressAfter);
        uint256 target = _questTargetValue(quest, slotIndex, 0);
        emit QuestProgressUpdated(
            id,
            currentDay,
            slotIndex,
            quest.questType,
            uint128(_toNativeProgress(quest.questType, progressAfter)),
            _toNativeProgress(quest.questType, target)
        );
        if (progressAfter < target) {
            return (0, quest.questType, state.streak, false);
        }
        if (_holdMetSecondary(state, slotIndex, currentDay)) {
            return (0, quest.questType, state.streak, false);
        }

        return _questCompleteWithPair(id, state, quests, slotIndex, quest, currentDay);
    }

    /**
     * @notice Handle decimator burns counted in whole FLIP.
     * @dev Access: COIN, COINFLIP, GAME, or AFFILIATE contract only (`onlyCoin`).
     *      Decimator quests share the same FLIP target as flip quests (2000 FLIP).
     * @param id Wallet ID of the player who performed the decimator burn.
     * @param burnAmount Amount of FLIP burned (in base units).
     * @return reward FLIP earned (whole FLIP).
     * @return questType The type of quest that was processed.
     * @return streak Player's current streak after this action.
     * @return completed True if a quest was completed by this action.
     * @custom:reverts OnlyCoin When caller is not COIN, COINFLIP, GAME, or AFFILIATE.
     */
    function handleDecimator(
        uint32 id,
        uint256 burnAmount
    )
        external questsContext
        onlyCoin
        returns (uint256 reward, uint8 questType, uint32 streak, bool completed)
    {
        DailyQuest[QUEST_SLOT_COUNT] memory quests = _loadActiveQuests();
        uint24 currentDay = _currentQuestDay(quests);
        PlayerQuestState storage state = _questsStorage().questPlayerState[id];
        if (burnAmount == 0 || currentDay == 0) {
            return (0, quests[0].questType, state.streak, false);
        }
        _questSyncState(state, id, currentDay);
        _handleLevelQuestProgress(id, QUEST_TYPE_DECIMATOR, burnAmount, 0, false);

        (DailyQuest memory quest, uint8 slotIndex) = _currentDayQuestOfType(quests, currentDay, QUEST_TYPE_DECIMATOR);
        if (slotIndex == type(uint8).max) {
            return (0, QUEST_TYPE_DECIMATOR, state.streak, false);
        }
        uint16 progressAfter = _clampedAddU16(
            _questSyncProgress(state, slotIndex, currentDay),
            _toStoredProgress(quest.questType, burnAmount)
        );
        _setProgressOf(state, slotIndex, progressAfter);
        uint256 target = _questTargetValue(quest, slotIndex, 0);
        emit QuestProgressUpdated(
            id,
            currentDay,
            slotIndex,
            quest.questType,
            uint128(_toNativeProgress(quest.questType, progressAfter)),
            _toNativeProgress(quest.questType, target)
        );
        if (progressAfter < target) {
            return (0, quest.questType, state.streak, false);
        }
        if (_holdMetSecondary(state, slotIndex, currentDay)) {
            return (0, quest.questType, state.streak, false);
        }
        (reward, questType, streak, completed) = _questCompleteWithPair(id, state, quests, slotIndex, quest, currentDay);
        if (reward != 0) {
            _questCreditFlip(id, reward);
        }
    }

    /// @dev Craps action flags, packed into the low byte of the burn amount by `CrapsBattle` and
    ///      forwarded here by FLIP. One door, one burn, one handler call: the day lane buys all
    ///      six windows in a single burn, so a whole-day ticket reports its join exactly once.
    uint8 private constant CRAPS_FLAG_JOIN = 0x1;
    uint8 private constant CRAPS_FLAG_PASS = 0x2;
    uint8 private constant CRAPS_FLAG_STREAK_NORMAL = 0x4;
    uint8 private constant CRAPS_FLAG_STREAK_HIGH = 0x8;

    /// @dev Streak credit for keeping a whole craps day. A HIGH seat buys the same day at the
    ///      day's own multiple — the largest single commitment the table sells — so it counts for
    ///      five. Bounded to one credit per account per day by the table's own `_daySeated` latch.
    uint16 private constant CRAPS_DAY_STREAK = 1;
    uint16 private constant CRAPS_DAY_STREAK_HIGH = 5;

    /**
     * @notice Record a paid craps action: quest progress and the whole-day streak credit.
     * @dev Access: COIN (FLIP) only — the burn lane is the single reporter, so the quest surface
     *      never widens to CRAPS itself.
     *
     *      NO BOON VALUE PASSES THROUGH HERE. A craps boon boosts the slip's bankroll return when
     *      it settles; it is carried to the table as a one-hot mask on the bet word and never
     *      becomes entry-time coinflip credit. This handler owns quest rewards only.
     *
     *      Both craps quests are PASS/FAIL: one qualifying action completes them, counted the way
     *      FOIL is rather than accumulated.
     * @param id Wallet ID of the player who paid for the action.
     * @param actionFlags CRAPS_FLAG_* bits describing what the burn bought.
     * @custom:reverts OnlyCoin When caller is not the COIN contract.
     */
    function recordCrapsAction_g14623(uint32 id, uint8 actionFlags) external questsContext {
        if (msg.sender != ContractAddresses.COIN) revert OnlyCoin();
        if (actionFlags == 0) return;

        // Sync the day-lapse state ONCE, before either quest leg, on the Game's logical day.
        // `_handleLevelQuestProgress` credits the streak on completion and never syncs; the
        // streak and join legs re-enter the same sync idempotently. Without this a
        // `buyFutureCrapsDays` burn, whose level-quest leg runs before its join leg, would bump a
        // streak that a missed day should have reset.
        // One Game day read serves every leg of this call.
        uint24 gameDay = _questGameDay();
        if (gameDay != 0) _questSyncState(_questsStorage().questPlayerState[id], id, gameDay);

        // The whole-day ticket's streak credit. Reached through the private body so the period-0
        // purchase keeps its +1/+5 off the burn it already routes here.
        if (actionFlags & (CRAPS_FLAG_STREAK_NORMAL | CRAPS_FLAG_STREAK_HIGH) != 0) {
            _awardStreakBonus(
                id,
                actionFlags & CRAPS_FLAG_STREAK_HIGH != 0
                    ? CRAPS_DAY_STREAK_HIGH
                    : CRAPS_DAY_STREAK,
                gameDay
            );
        }

        if (actionFlags & CRAPS_FLAG_PASS != 0) {
            _handleLevelQuestProgress(id, QUEST_TYPE_CRAPS_DAY_PASS, QUEST_CRAPS_TARGET, 0, false);
        }

        if (actionFlags & CRAPS_FLAG_JOIN != 0) {
            uint256 reward = _crapsJoinQuest(id, gameDay);
            if (reward != 0) _questCreditFlip(id, reward);
        }
    }

    /// @dev The daily join quest's own leg, shaped exactly like `_handleFoilPackQuest`: pass/fail,
    ///      one action, no accumulation. Private: it returns the reward for `recordCrapsAction_g14623`
    ///      to credit.
    /// @return reward FLIP earned, for the caller to credit (0 when nothing completed).
    function _crapsJoinQuest(uint32 id, uint24 gameDay) private returns (uint256 reward) {
        DailyQuest[QUEST_SLOT_COUNT] memory quests = _loadActiveQuests();
        uint24 currentDay = _currentQuestDay(quests, gameDay);
        if (currentDay == 0) return 0;
        PlayerQuestState storage state = _questsStorage().questPlayerState[id];
        _questSyncState(state, id, currentDay);

        (DailyQuest memory quest, uint8 slotIndex) = _currentDayQuestOfType(
            quests,
            currentDay,
            QUEST_TYPE_CRAPS_JOIN
        );
        if (slotIndex == type(uint8).max) return 0;

        uint16 progressAfter = _clampedAddU16(
            _questSyncProgress(state, slotIndex, currentDay),
            _toStoredProgress(quest.questType, QUEST_CRAPS_TARGET)
        );
        _setProgressOf(state, slotIndex, progressAfter);
        uint256 target = _questTargetValue(quest, slotIndex, 0);
        emit QuestProgressUpdated(
            id,
            currentDay,
            slotIndex,
            quest.questType,
            uint128(_toNativeProgress(quest.questType, progressAfter)),
            _toNativeProgress(quest.questType, target)
        );
        if (progressAfter < target) return 0;
        if (_holdMetSecondary(state, slotIndex, currentDay)) return 0;

        // A completion that did not happen returns a zero reward.
        (reward, , , ) = _questCompleteWithPair(
            id,
            state,
            quests,
            slotIndex,
            quest,
            currentDay
        );
    }

    /// @dev Foil secondary-quest progression (see handleFoilPurchase). Private so the streak
    ///      floor runs unconditionally after it, across all of its early-return paths.
    function _handleFoilPackQuest(
        uint32 id,
        PlayerQuestState storage state,
        DailyQuest[QUEST_SLOT_COUNT] memory quests,
        uint24 currentDay,
        bool needsSync
    ) private {
        if (currentDay == 0) return;
        if (needsSync) _questSyncState(state, id, currentDay);

        (DailyQuest memory quest, uint8 slotIndex) = _currentDayQuestOfType(
            quests,
            currentDay,
            QUEST_TYPE_FOIL
        );
        if (slotIndex == type(uint8).max) return;
        uint16 progressAfter = _clampedAddU16(
            _questSyncProgress(state, slotIndex, currentDay),
            _toStoredProgress(quest.questType, 1)
        );
        _setProgressOf(state, slotIndex, progressAfter);
        uint256 target = _questTargetValue(quest, slotIndex, 0);
        emit QuestProgressUpdated(
            id,
            currentDay,
            slotIndex,
            quest.questType,
            uint128(_toNativeProgress(quest.questType, progressAfter)),
            _toNativeProgress(quest.questType, target)
        );
        if (progressAfter < target) return;
        if (_holdMetSecondary(state, slotIndex, currentDay)) return;
        (uint256 reward, , , ) = _questCompleteWithPair(
            id,
            state,
            quests,
            slotIndex,
            quest,
            currentDay
        );
        if (reward != 0) _questCreditFlip(id, reward);
    }

    /**
     * @notice Handle affiliate earnings credited in whole FLIP.
     * @dev Access: COIN, COINFLIP, GAME, or AFFILIATE contract only (`onlyCoin`).
     * @param id Wallet ID of the affiliate (code owner or upline) who earned commission.
     * @param amount FLIP earned from affiliate referrals (in base units).
     * @param day The Game's current logical day, or 0 to read it here.
     * @return reward FLIP earned (whole FLIP).
     * @return questType The type of quest that was processed.
     * @return streak Player's current streak after this action.
     * @return completed True if a quest was completed by this action.
     * @custom:reverts OnlyCoin When caller is not COIN, COINFLIP, GAME, or AFFILIATE.
     */
    function handleAffiliate_g2566281(uint32 id, uint256 amount, uint24 day) external questsContext onlyCoin
        returns (uint256 reward, uint8 questType, uint32 streak, bool completed)
    {
        return _handleAffiliate(id, amount, day);
    }

    /// @dev Only the guarded wrapper or a trusted co-located action may enter.
    function _handleAffiliate(uint32 id, uint256 amount, uint24 day) internal
        returns (uint256 reward, uint8 questType, uint32 streak, bool completed)
    {
        DailyQuest[QUEST_SLOT_COUNT] memory quests = _loadActiveQuests();
        uint24 currentDay = _currentQuestDay(quests, day == 0 ? _questGameDay() : day);
        PlayerQuestState storage state = _questsStorage().questPlayerState[id];
        if (amount == 0 || currentDay == 0) {
            return (0, quests[0].questType, state.streak, false);
        }
        _questSyncState(state, id, currentDay);
        _handleLevelQuestProgress(id, QUEST_TYPE_AFFILIATE, amount, 0, false);

        (DailyQuest memory quest, uint8 slotIndex) = _currentDayQuestOfType(quests, currentDay, QUEST_TYPE_AFFILIATE);
        if (slotIndex == type(uint8).max) {
            return (0, QUEST_TYPE_AFFILIATE, state.streak, false);
        }
        uint16 progressAfter = _clampedAddU16(
            _questSyncProgress(state, slotIndex, currentDay),
            _toStoredProgress(quest.questType, amount)
        );
        _setProgressOf(state, slotIndex, progressAfter);
        uint256 target = _questTargetValue(quest, slotIndex, 0);
        emit QuestProgressUpdated(
            id,
            currentDay,
            slotIndex,
            quest.questType,
            uint128(_toNativeProgress(quest.questType, progressAfter)),
            _toNativeProgress(quest.questType, target)
        );
        if (progressAfter < target) {
            return (0, quest.questType, state.streak, false);
        }
        if (_holdMetSecondary(state, slotIndex, currentDay)) {
            return (0, quest.questType, state.streak, false);
        }
        return _questCompleteWithPair(id, state, quests, slotIndex, quest, currentDay);
    }

    /**
     * @notice Handle combined purchase-path activity (mint tickets + lootbox) in a single call.
     * @dev Access: COIN, COINFLIP, GAME, or AFFILIATE contract only (`onlyCoin`).
     *      Combines the mint + lootbox quest legs for the purchase path.
     *      No reward is credited here; the ETH-mint, FLIP-mint, and lootbox rewards are summed
     *      and returned for the caller to credit exactly once. Returns streak for compute-once
     *      score forwarding.
     * @param day The Game's current logical day.
     * @param id Wallet ID of the player who purchased.
     * @param ethMintSpendWei Gross ETH-denominated spend on tickets + lootbox in wei
     *        (fresh + recycled), credited to the MINT_ETH quest (daily progress in milli-ETH after
     *        per-action truncation; level progress in wei).
     * @param flipMintQty FLIP-paid ticket-equivalent mint units.
     * @param lootBoxAmount ETH spent on lootbox in wei (full amount, fresh + recycled).
     * @param mintPrice Current ticket price in wei (purchaseLevel price for daily targets).
     * @param levelQuestPrice Price for level quest targets (level+1 price).
     * @return reward FLIP earned (whole FLIP).
     * @return questType The type of quest that was processed; MINT_ETH whenever the primary completed.
     * @return streak Player's current streak after this action.
     * @return completed True if a quest was completed by this action.
     * @return afking True while the buyer has an afking run; its live streak is held by Game.
     * @custom:reverts OnlyCoin When caller is not COIN, COINFLIP, GAME, or AFFILIATE.
     */
    function handlePurchase_g23478(
        uint24 day,
        uint32 id,
        uint256 ethMintSpendWei,
        uint32 flipMintQty,
        uint256 lootBoxAmount,
        uint256 mintPrice,
        uint256 levelQuestPrice
    )
        external questsContext
        onlyCoin
        returns (uint256 reward, uint8 questType, uint32 streak, bool completed, bool afking)
    {
        (reward, questType, streak, completed) = _handlePurchase(
            PurchaseQuestInputs(id, ethMintSpendWei, flipMintQty, lootBoxAmount, mintPrice, levelQuestPrice, day),
            _loadActiveQuests()
        );
        // This player word was already loaded by the handler. Forward its run flag so
        // score consumers need the Game-side Sub word only for an afking player.
        afking = _questsStorage().questPlayerState[id].afkingSince != 0;
    }

    /**
     * @notice Foil-pack purchase handler: the shared primary purchase legs, then the foil
     *         secondary quest and streak floor, in one GAME call.
     * @dev Access: GAME contract only (the foil module runs in GAME's context). Runs the
     *      shared primary purchase legs, snapshots the reward streak, then the foil secondary
     *      quest and streak floor. The returned streakSnapshot is the effective reward streak
     *      as the streak view reads it: the day's snapshot, which excludes completions made after
     *      it (this call's primary included) and is rewritten only by an afking handback, taken
     *      before the secondary quest and raised to FOIL_STREAK_FLOOR when below it — the basis
     *      the foil-EV boost freezes against. The pack's floor applies before the score is
     *      frozen for every buyer: here for a manual buyer, and through the floored run streak
     *      Game reads for a live afking run.
     *      The secondary self-credits its FLIP reward; only the primary leg's reward/type/
     *      completion are returned (the caller batches the primary reward).
     * @param id Wallet ID of the player who bought the foil pack.
     * @param ethMintSpendWei Gross ETH-denominated foil spend in wei, credited to MINT_ETH (daily
     *        progress in milli-ETH after per-action truncation; level progress in wei).
     * @param flipMintQty FLIP-paid ticket-equivalent mint units.
     * @param lootBoxAmount ETH spent on lootbox in wei.
     * @param mintPrice Current ticket price in wei (daily targets).
     * @param levelQuestPrice Price for level quest targets (level+1 price).
     * @return reward Primary-leg FLIP reward (0 if not completed).
     * @return questType The primary quest type processed.
     * @return completed True if the primary quest completed by this action.
     * @return streakSnapshot Reward streak for the foil-EV activity score, at least
     *         FOIL_STREAK_FLOOR.
     * @return afking True while the buyer has an afking run; its live streak is held by Game.
     * @custom:reverts OnlyGame When caller is not GAME contract.
     */
    function handleFoilPurchase(
        uint32 id,
        uint256 ethMintSpendWei,
        uint32 flipMintQty,
        uint256 lootBoxAmount,
        uint256 mintPrice,
        uint256 levelQuestPrice
    )
        external questsContext
        onlyGame
        returns (uint256 reward, uint8 questType, bool completed, uint32 streakSnapshot, bool afking)
    {
        // Load active quests once for the primary legs, streak snapshot and foil secondary.
        // Nothing in this call tree writes activeQuestsPacked: the afking callbacks only
        // update their Sub words, and Coinflip credits cannot roll quests.
        DailyQuest[QUEST_SLOT_COUNT] memory quests = _loadActiveQuests();
        uint24 gameDay = _questGameDay();
        (reward, questType, , completed) = _handlePurchase(
            PurchaseQuestInputs(id, ethMintSpendWei, flipMintQty, lootBoxAmount, mintPrice, levelQuestPrice, gameDay),
            quests
        );
        // Snapshot the effective reward streak (the streak view's value: the day's snapshot,
        // without completions made after it), captured before the secondary quest below
        // mutates the streak, then raised to the pack's floor: the foil-EV boost freezes
        // against a streak of at least FOIL_STREAK_FLOOR.
        PlayerQuestState storage state = _questsStorage().questPlayerState[id];
        uint24 currentDay = _currentQuestDay(quests, gameDay);
        streakSnapshot = _effectiveBaseStreak(state, gameDay);
        if (streakSnapshot < FOIL_STREAK_FLOOR) streakSnapshot = FOIL_STREAK_FLOOR;
        _handleFoilPackQuest(
            id, state, quests, currentDay,
            ethMintSpendWei == 0 && flipMintQty == 0 && lootBoxAmount == 0
        );
        _foilStreakFloor(id, state, currentDay);
        afking = state.afkingSince != 0;
    }

    struct PurchaseQuestResult {
        uint256 ethMintReward;
        uint256 flipMintReward;
        uint256 lootboxReward;
        bool anyCompleted;
        bool primaryCompleted;
        uint8 outQuestType;
    }

    struct PurchaseQuestInputs {
        uint32 id;
        uint256 ethMintSpendWei;
        uint32 flipMintQty;
        uint256 lootBoxAmount;
        uint256 mintPrice;
        uint256 levelQuestPrice;
        uint24 day;
    }

    /// @dev Shared purchase-path quest legs (mint ETH/FLIP + lootbox). Modifier-less core
    ///      behind handlePurchase_g23478 (COIN-gated) and handleFoilPurchase (GAME-gated).
    function _handlePurchase(PurchaseQuestInputs memory p, DailyQuest[QUEST_SLOT_COUNT] memory quests)
        private returns (uint256 reward, uint8 questType, uint32 streak, bool completed) {
        uint24 currentDay = _currentQuestDay(quests, p.day);
        PlayerQuestState storage state = _questsStorage().questPlayerState[p.id];
        if (currentDay == 0
            || (p.ethMintSpendWei == 0 && p.flipMintQty == 0 && p.lootBoxAmount == 0)) {
            return (0, quests[0].questType, state.streak, false);
        }

        _questSyncState(state, p.id, currentDay);

        // The Game records the level mint streak on a MINT_ETH completion; a secondary completing
        // in the same call must not mask it in the returned type.
        PurchaseQuestResult memory purchaseResult;

        // --- ETH mint quest progress ---
        // Gross ETH spend on tickets + lootboxes (fresh + recycled) is credited to the
        // MINT_ETH quest (daily progress accumulates in milli-ETH, level progress in wei).
        // Slot 0 is always the MINT_ETH quest, so only that slot can match.
        if (p.ethMintSpendWei != 0) {
            DailyQuest memory quest = quests[0];
            if (quest.day == currentDay && quest.questType == QUEST_TYPE_MINT_ETH) {
                purchaseResult.outQuestType = QUEST_TYPE_MINT_ETH;
                uint256 target = _questTargetValue(quest, 0, p.mintPrice);
                (uint256 r, uint8 qt, , bool c) = _questHandleProgressSlot(
                    p.id, state, quests, quest, 0,
                    p.ethMintSpendWei, target, currentDay,
                    p.levelQuestPrice
                );
                if (c) {
                    purchaseResult.ethMintReward += r;
                    purchaseResult.outQuestType = qt;
                    purchaseResult.anyCompleted = true;
                    purchaseResult.primaryCompleted = true;
                }
            } else {
                _handleLevelQuestProgress(p.id, QUEST_TYPE_MINT_ETH, p.ethMintSpendWei, p.levelQuestPrice, false);
            }
        }

        // --- FLIP mint quest progress ---
        // The slot-1 bonus roll excludes the primary MINT_ETH type, so MINT_FLIP
        // can only ever be the slot-1 quest.
        if (p.flipMintQty != 0) {
            DailyQuest memory quest = quests[1];
            if (quest.day == currentDay && quest.questType == QUEST_TYPE_MINT_FLIP) {
                purchaseResult.outQuestType = QUEST_TYPE_MINT_FLIP;
                uint256 target = _questTargetValue(quest, 1, 0);
                (uint256 r, uint8 qt, , bool c) = _questHandleProgressSlot(
                    p.id, state, quests, quest, 1,
                    p.flipMintQty, target, currentDay,
                    p.levelQuestPrice
                );
                // A slot-1 completion pairs nothing, so qt is MINT_FLIP here.
                if (c) {
                    purchaseResult.flipMintReward += r;
                    purchaseResult.outQuestType = qt;
                    purchaseResult.anyCompleted = true;
                }
            } else {
                _handleLevelQuestProgress(p.id, QUEST_TYPE_MINT_FLIP, p.flipMintQty, p.levelQuestPrice, false);
            }
        }

        // --- Lootbox quest progress ---
        if (p.lootBoxAmount != 0) {
            _handleLevelQuestProgress(
                p.id, QUEST_TYPE_LOOTBOX, p.lootBoxAmount, p.levelQuestPrice, purchaseResult.primaryCompleted
            );

            (DailyQuest memory quest, uint8 slotIndex) = _currentDayQuestOfType(quests, currentDay, QUEST_TYPE_LOOTBOX);
            if (slotIndex != type(uint8).max) {
                uint16 progressAfter = _clampedAddU16(
                    _questSyncProgress(state, slotIndex, currentDay),
                    _toStoredProgress(quest.questType, p.lootBoxAmount)
                );
                _setProgressOf(state, slotIndex, progressAfter);
                uint256 target = _questTargetValue(quest, slotIndex, p.mintPrice);
                emit QuestProgressUpdated(
                    p.id, currentDay, slotIndex, quest.questType,
                    uint128(_toNativeProgress(quest.questType, progressAfter)),
                    _toNativeProgress(quest.questType, target)
                );

                if (progressAfter >= target) {
                    bool canComplete = !_holdMetSecondary(state, slotIndex, currentDay);
                    if (canComplete) {
                        (uint256 r, uint8 qt, , bool c) = _questCompleteWithPair(
                            p.id, state, quests, slotIndex, quest, currentDay
                        );
                        if (c) {
                            purchaseResult.lootboxReward += r;
                            purchaseResult.outQuestType = qt;
                            purchaseResult.anyCompleted = true;
                            if (qt == QUEST_TYPE_MINT_ETH) purchaseResult.primaryCompleted = true;
                        }
                    }
                }
            }
        }

        // Reward routing: MINT_ETH, LOOTBOX and MINT_FLIP are quest TYPES, not
        // payout currencies — every quest reward is paid as a FLIP flip stake.
        // No reward is credited here; the full earned amount is returned for the
        // caller to credit exactly once.
        uint256 totalReturned = purchaseResult.ethMintReward + purchaseResult.lootboxReward + purchaseResult.flipMintReward;
        if (purchaseResult.anyCompleted) {
            return (totalReturned, purchaseResult.primaryCompleted ? QUEST_TYPE_MINT_ETH : purchaseResult.outQuestType, state.streak, true);
        }
        return (0, purchaseResult.outQuestType != 0 ? purchaseResult.outQuestType : quests[0].questType, state.streak, false);
    }

    /**
     * @notice Handle Degenerette bet progress for a player.
     * @dev Access: COIN, COINFLIP, GAME, or AFFILIATE contract only (`onlyCoin`).
     * @param id Wallet ID of the bet's funder.
     * @param amount The bet amount (wei for ETH, base units for FLIP).
     * @param paidWithEth True if bet was paid with ETH, false for FLIP.
     * @param mintPrice The next level's ticket price, priceForLevel(level + 1), in wei (0 for FLIP
     *        bets). It prices this bet's daily and level quest targets.
     * @param day The Game's current logical day.
     * @return reward FLIP earned (whole FLIP).
     * @return questType The type of quest that was processed.
     * @return streak Player's current streak after this action.
     * @return completed True if a quest was completed by this action.
     * @custom:reverts OnlyCoin When caller is not COIN, COINFLIP, GAME, or AFFILIATE.
     */
    function handleDegenerette_g3(
        uint32 id,
        uint256 amount,
        bool paidWithEth,
        uint256 mintPrice,
        uint24 day
    )
        external questsContext
        onlyCoin
        returns (uint256 reward, uint8 questType, uint32 streak, bool completed)
    {
        DailyQuest[QUEST_SLOT_COUNT] memory quests = _loadActiveQuests();
        uint24 currentDay = _currentQuestDay(quests, day);
        PlayerQuestState storage state = _questsStorage().questPlayerState[id];
        if (amount == 0 || currentDay == 0) {
            return (0, quests[0].questType, state.streak, false);
        }
        _questSyncState(state, id, currentDay);

        uint8 targetType = paidWithEth ? QUEST_TYPE_DEGENERETTE_ETH : QUEST_TYPE_DEGENERETTE_FLIP;
        (DailyQuest memory quest, uint8 slotIndex) = _currentDayQuestOfType(quests, currentDay, targetType);
        if (slotIndex == type(uint8).max) {
            _handleLevelQuestProgress(id, targetType, amount, mintPrice, false);
            return (0, targetType, state.streak, false);
        }

        uint256 target = _questTargetValue(quest, slotIndex, mintPrice);
        (reward, questType, streak, completed) = _questHandleProgressSlot(
            id,
            state,
            quests,
            quest,
            slotIndex,
            amount,
            target,
            currentDay,
            mintPrice
        );
        if (reward != 0) {
            _questCreditFlip(id, reward);
        }
    }

    // =========================================================================
    //                            VIEW FUNCTIONS
    // =========================================================================

    /**
     * @notice View helper for frontends; returns quest baselines.
     * @dev Frontends should use `getPlayerQuestView` for player-specific progress.
     *      Quest types are returned exactly as stored for the current day.
     * @return quests Array of QuestInfo structs with type, day, and requirements.
     */
    function getActiveQuests() external questsContext view returns (QuestInfo[2] memory quests) {
        DailyQuest[QUEST_SLOT_COUNT] memory local = _loadActiveQuests();
        uint24 currentDay = _currentQuestDay(local);
        PlayerQuestState memory emptyState;
        for (uint8 slot; slot < QUEST_SLOT_COUNT; ) {
            (quests[slot], , ) = _questViewData(local[slot], emptyState, slot, currentDay);
            unchecked {
                ++slot;
            }
        }
    }

    /**
     * @notice Returns raw player quest state for debugging/analytics.
     * @param id Wallet ID of the player to query.
     * @return streak Current streak count.
     * @return lastCompletedDay Last day the primary (slot 0) was credited: completed off a run, or delivered by a run that has since ended.
     * @return progress Per-slot progress values (only valid if the day matches).
     * @return completed Per-slot completion flags for current day.
     */
    function playerQuestStates(
        uint32 id
    )
        external questsContext
        view
        override
        returns (uint32 streak, uint24 lastCompletedDay, uint128[2] memory progress, bool[2] memory completed)
    {
        DailyQuest[QUEST_SLOT_COUNT] memory local = _loadActiveQuests();
        PlayerQuestState memory state = _questsStorage().questPlayerState[id];
        uint24 currentDay = _currentQuestDay(local);
        streak = state.streak;
        lastCompletedDay = state.lastCompletedDay;
        for (uint8 slot; slot < QUEST_SLOT_COUNT; ) {
            DailyQuest memory quest = local[slot];
            // Only return progress if it's valid for the current quest day
            progress[slot] = _questProgressValid(state, quest, slot, currentDay)
                ? uint128(_toNativeProgress(quest.questType, _progressOfMem(state, slot)))
                : 0;
            completed[slot] = _questCompleted(state, quest, slot);
            unchecked {
                ++slot;
            }
        }
    }

    /**
     * @notice Per-slot completion flags for the active quest day — the lean form of
     *         `playerQuestStates` for callers that need only the flags. Costs one
     *         packed quest-pair SLOAD plus one player-state SLOAD; no streak,
     *         progress-validity, or native-unit conversion work.
     * @param id Wallet ID of the player to query.
     * @return slot0 True if the player has completed quest slot 0 for its active day.
     * @return slot1 True if the player has completed quest slot 1 for its active day.
     */
    function questCompletionToday(uint32 id) external questsContext view returns (bool slot0, bool slot1) {
        DailyQuest[QUEST_SLOT_COUNT] memory local = _loadActiveQuests();
        PlayerQuestState memory state = _questsStorage().questPlayerState[id];
        slot0 = _questCompleted(state, local[0], 0);
        slot1 = _questCompleted(state, local[1], 1);
    }

    /**
     * @notice Player-specific view of quests with fixed requirements and progress.
     * @dev Handles streak decay preview: if the logical days strictly between the player's
     *      anchor and the Game's current day exceed their streak shields, the effective streak
     *      shown is 0, matching what the next action's sync would do.
     *      This is the recommended view function for frontends displaying quest UI.
     * @param id Wallet ID of the player to query.
     * @return viewData Comprehensive view including quests, progress, completion, and streak.
     */
    function getPlayerQuestView(uint32 id) external questsContext view returns (PlayerQuestView memory viewData) {
        DailyQuest[QUEST_SLOT_COUNT] memory local = _loadActiveQuests();
        uint24 gameDay = _questGameDay();
        uint24 currentDay = _currentQuestDay(local, gameDay);
        PlayerQuestState memory state = _questsStorage().questPlayerState[id];

        viewData.lastCompletedDay = state.lastCompletedDay;
        viewData.baseStreak = _effectiveBaseStreak(state, gameDay);

        for (uint8 slot; slot < QUEST_SLOT_COUNT; ) {
            (viewData.quests[slot], viewData.progress[slot], viewData.completed[slot]) = _questViewData(
                local[slot],
                state,
                slot,
                currentDay
            );
            unchecked {
                ++slot;
            }
        }
    }

    /// @notice The player's decay-aware effective reward streak — the value getPlayerQuestView
    ///         exposes as baseStreak, computed WITHOUT materializing the per-quest view structs
    ///         (a cheap read for reward scaling). A streak lapsed past its shields reads 0 against
    ///         the Game's logical day, so a stale-high raw streak (built then abandoned with no
    ///         quest sync) can't inflate downstream reward scaling — lootbox EV or sDGNRS claims.
    /// @param id Wallet ID of the player to query.
    /// @return The effective (decay-applied) reward streak.
    function effectiveBaseStreak(uint32 id) external questsContext view returns (uint32) {
        return _effectiveBaseStreak(_questsStorage().questPlayerState[id], _questGameDay());
    }

    /// @notice effectiveBaseStreak plus the player's afking-run flag, from the single quest-state
    ///         read, so a Game-side caller can skip its Sub-slot lookup for the common (non-afking)
    ///         player and only an afking player pays the extra Sub read.
    /// @param id Wallet ID of the player to query.
    /// @param day The Game's current logical day.
    /// @return streak The effective (decay-applied) reward streak.
    /// @return afking True while the player is mid afking-run.
    function effectiveBaseStreakAndAfking_g1521(uint32 id, uint24 day) external questsContext view returns (uint32 streak, bool afking) {
        PlayerQuestState memory state = _questsStorage().questPlayerState[id];
        streak = _effectiveBaseStreak(state, day);
        afking = state.afkingSince != 0;
    }

    /// @notice A player's held streak-shield stack and the highest streak-century
    ///         already credited a milestone shield this run. Each shield absorbs one
    ///         missed quest day before the streak drops; the century high-water
    ///         re-arms down on a streak reset.
    /// @param id Wallet ID of the player to query.
    /// @return shields Stackable quest-streak shields currently held.
    /// @return centuryHighWater Highest streak-century credited a milestone shield this run.
    function shieldsOf(uint32 id) external questsContext view returns (uint8 shields, uint8 centuryHighWater) {
        PlayerQuestState storage state = _questsStorage().questPlayerState[id];
        shields = state.streakShield;
        centuryHighWater = state.shieldCenturyHighWater;
    }

    // =========================================================================
    //                           INTERNAL HELPERS
    // =========================================================================

    /// @dev Logical days strictly between the anchor and the current day. Logical days are
    ///      contiguous and every one below the current day has rolled its quest, so each such
    ///      day is a missed quest day.
    function _missedQuestDays(uint24 anchorDay, uint24 currentDay)
        private pure returns (uint32 missed)
    {
        if (anchorDay == 0 || uint256(currentDay) <= uint256(anchorDay) + 1) return 0;
        missed = uint32(currentDay) - uint32(anchorDay) - 1;
    }

    /// @dev Single source of truth for the effective reward streak (getPlayerQuestView.baseStreak,
    ///      effectiveBaseStreak and the foil purchase's streak snapshot; an ordinary purchase
    ///      scores with the streak its handler returns: the live streak after everything that
    ///      purchase completed). `currentDay` is the Game's logical day,
    ///      which is also the live quest day: every earlier day has rolled, so the day count is
    ///      the same one the next sync bills. A streak lapsed past its shields reads 0; once
    ///      synced today the day's baseStreak snapshot is used: the start-of-day streak, or the
    ///      streak an afking handback wrote since. While an afking run is open
    ///      nothing is billed, as in `_questSyncState`.
    function _effectiveBaseStreak(
        PlayerQuestState memory state,
        uint24 currentDay
    ) private pure returns (uint32) {
        if (state.lastSyncDay == currentDay) return state.baseStreak;
        uint24 anchorDay = state.lastActiveDay;
        if (anchorDay != 0 && state.afkingSince == 0) {
            // Mirror _questSyncState: only count days not already adjudicated by a prior sync,
            // so the view agrees with the synced state instead of re-billing settled days.
            if (state.lastSyncDay != 0 && state.lastSyncDay - 1 > anchorDay) {
                anchorDay = state.lastSyncDay - 1;
            }
            if (_missedQuestDays(anchorDay, currentDay) > uint32(state.streakShield)) return 0;
        }
        return state.streak;
    }

    // -------------------------------------------------------------------------
    // View Data Assembly
    // -------------------------------------------------------------------------

    /**
     * @dev Shared helper for view functions to pack quest info/progress consistently.
     * @param quest The quest definition to pack.
     * @param state Player's quest state (can be empty for baseline views).
     * @param slot Slot index (0 or 1).
     * @param currentDay The active quest day.
     * @return info Packed QuestInfo struct.
     * @return progress Player's current progress (0 if invalid/stale).
     * @return completed True if player has completed this slot today.
     */
    function _questViewData(
        DailyQuest memory quest,
        PlayerQuestState memory state,
        uint8 slot,
        uint24 currentDay
    ) private view returns (QuestInfo memory info, uint128 progress, bool completed) {
        info = QuestInfo({
            day: quest.day,
            questType: quest.questType,
            highDifficulty: false,
            requirements: _questRequirements(quest, slot)
        });
        if (_questProgressValid(state, quest, slot, currentDay)) {
            progress = uint128(_toNativeProgress(quest.questType, _progressOfMem(state, slot)));
        }
        completed = _questCompleted(state, quest, slot);
    }

    /**
     * @dev Decode quest requirements (fixed targets, no tiers or difficulty variance).
     *      Different quest types use different requirement fields:
     *      - MINT_FLIP, FOIL, CRAPS_JOIN, CRAPS_DAY_PASS → req.mints (small integer count)
     *      - MINT_ETH, LOOTBOX, DEGENERETTE_ETH → req.tokenAmount (ETH wei)
     *      - FLIP, DECIMATOR, AFFILIATE, DEGENERETTE_FLIP → req.tokenAmount (FLIP base units)
     * @param quest The quest to calculate requirements for.
     * @param slot The quest's slot index (for MINT_ETH, slot 0 scales the target by the 1x
     *        deposit multiplier, any other slot by the 2x lootbox multiplier).
     * @return req Requirements struct with either mints count or tokenAmount.
     */
    function _questRequirements(DailyQuest memory quest, uint8 slot) private view returns (QuestRequirements memory req) {
        uint8 qType = quest.questType;
        if (
            qType == QUEST_TYPE_MINT_FLIP ||
            qType == QUEST_TYPE_FOIL ||
            qType >= QUEST_TYPE_CRAPS_JOIN
        ) {
            req.mints = uint32(_questTargetValue(quest, slot, 0));
        } else {
            uint256 currentPrice = 0;
            if (qType == QUEST_TYPE_DEGENERETTE_ETH) {
                // The bet measures this target at the next level's price (GameDegeneretteBet),
                // which differs from mintPrice while tickets route to the current level.
                currentPrice = PriceLookupLib.priceForLevel(questGame.currentLvl() + 1);
            } else if (qType == QUEST_TYPE_MINT_ETH || qType == QUEST_TYPE_LOOTBOX) {
                currentPrice = questGame.mintPrice();
            }
            req.tokenAmount = _toNativeProgress(qType, _questTargetValue(quest, slot, currentPrice));
        }
    }

    // -------------------------------------------------------------------------
    // Quest Lookup
    // -------------------------------------------------------------------------

    /**
     * @dev Returns the active quest of a given type for the current day, if present.
     * @param quests Memory array of active quests.
     * @param currentDay The current quest day.
     * @param questType The type to search for.
     * @return quest The matching quest (empty if not found).
     * @return slotIndex The slot index (type(uint8).max if not found).
     */
    function _currentDayQuestOfType(
        DailyQuest[QUEST_SLOT_COUNT] memory quests,
        uint24 currentDay,
        uint8 questType
    ) private pure returns (DailyQuest memory quest, uint8 slotIndex) {
        slotIndex = type(uint8).max; // Sentinel for "not found"
        for (uint8 slot; slot < QUEST_SLOT_COUNT; ) {
            DailyQuest memory candidate = quests[slot];
            if (candidate.day == currentDay && candidate.questType == questType) {
                quest = candidate;
                slotIndex = slot;
                return (quest, slotIndex);
            }
            unchecked {
                ++slot;
            }
        }
    }

    // -------------------------------------------------------------------------
    // Game State Queries
    // -------------------------------------------------------------------------

    /**
     * @dev Decimator quests are unlocked at specific level boundaries.
     *
     *      Availability Rules:
     *      1. decimatorActive() must be true (set by game during decimator windows)
     *      2. Resolution level 100, 200, 300... (multiples of DECIMATOR_SPECIAL_LEVEL)
     *      3. Resolution level 5, 15, 25, 35... ending in 5 (except 95, 195, etc.)
     *
     *      The rules are written against the RESOLUTION level -- the level burns key
     *      into, which is currentLvl() + 1 (the basis FLIP.decimatorBurn uses). While a
     *      window is open the stored level still reads the x4/x99 that opened it (the
     *      game opens at x4/x99 and closes at x5/x00, both keyed on the incremented
     *      level), so testing the stored level directly would never match.
     * @return True if decimator quests can be rolled.
     */
    function _canRollDecimatorQuest() private view returns (bool) {
        if (!questGame.decimatorActive()) return false;
        uint24 lvl;
        unchecked { lvl = questGame.currentLvl() + 1; }
        // Always available at 100-level milestones
        if ((lvl % DECIMATOR_SPECIAL_LEVEL) == 0) return true;
        // Available at X5 levels (5, 15, 25, 35...) except X95
        return (lvl % 10) == 5 && (lvl % 100) != 95;
    }

    // -------------------------------------------------------------------------
    // Arithmetic Utilities
    // -------------------------------------------------------------------------

    /**
     * @dev Adds delta to current, clamping at uint128 max to prevent overflow.
     *      Uses unchecked block for gas efficiency since we manually handle overflow.
     * @param current The current progress value.
     * @param delta The amount to add.
     * @return The sum, capped at type(uint128).max.
     */
    function _clampedAdd128(uint128 current, uint256 delta) private pure returns (uint128) {
        unchecked {
            uint256 sum = uint256(current) + delta;
            if (sum > type(uint128).max) {
                sum = type(uint128).max;
            }
            return uint128(sum);
        }
    }

    /**
     * @dev Adds delta to a uint16 daily-progress field, clamping at uint16 max.
     *      All daily targets are <= 2000 stored units, so the clamp never blocks completion.
     */
    function _clampedAddU16(uint16 current, uint256 delta) private pure returns (uint16) {
        unchecked {
            uint256 sum = uint256(current) + delta;
            if (sum > type(uint16).max) {
                sum = type(uint16).max;
            }
            return uint16(sum);
        }
    }

    // -------------------------------------------------------------------------
    // Progress Unit Conversion
    // -------------------------------------------------------------------------
    // Daily progress is stored in a compact per-family unit so it fits uint16:
    //   ETH-value quests  -> milli-ETH   (wei / 1e15; target <= 500)
    //   FLIP-value quests -> whole FLIP  (one raw unit per token; target <= 2000)
    //   count quests      -> raw count   (MINT_FLIP, FOIL, craps; target = 1)
    // Accumulation converts the native delta to stored units before adding, and the
    // stored target compares against it like-for-like. View/event surfaces convert
    // back so the external ABI keeps reporting native wei / counts.

    /// @dev Stored-unit divisor for a quest family: milli-ETH for the ETH types, 1 for the
    ///      whole-FLIP and count types.
    function _progressUnit(uint8 questType) private pure returns (uint256) {
        if (
            questType == QUEST_TYPE_MINT_ETH ||
            questType == QUEST_TYPE_LOOTBOX ||
            questType == QUEST_TYPE_DEGENERETTE_ETH
        ) {
            return 1e15; // milli-ETH
        }
        return 1;
    }

    /// @dev Native delta (wei / count) -> stored progress units. Truncates toward zero.
    function _toStoredProgress(uint8 questType, uint256 nativeDelta) private pure returns (uint256) {
        return nativeDelta / _progressUnit(questType);
    }

    /// @dev Stored progress units -> native (wei / count) for views and events.
    function _toNativeProgress(uint8 questType, uint256 storedAmount) private pure returns (uint256) {
        return storedAmount * _progressUnit(questType);
    }

    // -------------------------------------------------------------------------
    // Flattened Slot Accessors (progress / lastProgressDay, slot in {0,1})
    // -------------------------------------------------------------------------

    function _progressOf(PlayerQuestState storage s, uint8 slot) private view returns (uint16) {
        return slot == 0 ? s.progress0 : s.progress1;
    }

    function _setProgressOf(PlayerQuestState storage s, uint8 slot, uint16 v) private {
        if (slot == 0) {
            s.progress0 = v;
        } else {
            s.progress1 = v;
        }
    }

    function _progressOfMem(PlayerQuestState memory s, uint8 slot) private pure returns (uint16) {
        return slot == 0 ? s.progress0 : s.progress1;
    }

    function _lastProgressDayOf(PlayerQuestState storage s, uint8 slot) private view returns (uint24) {
        return slot == 0 ? s.lastProgressDay0 : s.lastProgressDay1;
    }

    function _setLastProgressDayOf(PlayerQuestState storage s, uint8 slot, uint24 v) private {
        if (slot == 0) {
            s.lastProgressDay0 = v;
        } else {
            s.lastProgressDay1 = v;
        }
    }

    function _lastProgressDayOfMem(PlayerQuestState memory s, uint8 slot) private pure returns (uint24) {
        return slot == 0 ? s.lastProgressDay0 : s.lastProgressDay1;
    }

    // -------------------------------------------------------------------------
    // Progress Handling
    // -------------------------------------------------------------------------

    /**
     * @dev Processes progress against a given quest slot, updating progress and returning rewards.
     * @param id Wallet ID for event emission.
     * @param state Storage reference to player's quest state.
     * @param quests Memory copy of active quests (for pair completion check).
     * @param quest The specific quest being processed.
     * @param slot The slot index (0 or 1).
     * @param delta Progress delta to add (units depend on quest type).
     * @param target Target to complete the quest (units depend on quest type).
     * @param currentDay Current quest day (for paired completion checks).
     * @param levelQuestPrice Price for level quest target (the level + 1 price).
     *        The level quest receives the same delta under the quest's own type.
     * @return reward FLIP tokens earned (in base units).
     * @return questType The completed quest type.
     * @return streak Player's streak after completion.
     * @return completed True if completion was successful.
     */
    function _questHandleProgressSlot(
        uint32 id,
        PlayerQuestState storage state,
        DailyQuest[QUEST_SLOT_COUNT] memory quests,
        DailyQuest memory quest,
        uint8 slot,
        uint256 delta,
        uint256 target,
        uint24 currentDay,
        uint256 levelQuestPrice
    ) private returns (uint256 reward, uint8 questType, uint32 streak, bool completed) {
        uint16 progressAfter = _clampedAddU16(
            _questSyncProgress(state, slot, quest.day),
            _toStoredProgress(quest.questType, delta)
        );
        _setProgressOf(state, slot, progressAfter);
        emit QuestProgressUpdated(
            id,
            quest.day,
            slot,
            quest.questType,
            uint128(_toNativeProgress(quest.questType, progressAfter)),
            _toNativeProgress(quest.questType, target)
        );
        {
            // Slot 0 is the purchase primary: meeting its target while still open completes it
            // below, and the Game then steps the level mint streak.
            bool primaryStep = slot == 0 && progressAfter >= target && (state.completionMask & 1) == 0;
            _handleLevelQuestProgress(id, quest.questType, delta, levelQuestPrice, primaryStep);
        }
        if (progressAfter >= target) {
            if (_holdMetSecondary(state, slot, currentDay)) {
                return (0, quest.questType, state.streak, false);
            }
            return _questCompleteWithPair(id, state, quests, slot, quest, currentDay);
        }
        return (0, quest.questType, state.streak, false);
    }

    // -------------------------------------------------------------------------
    // State Synchronization
    // -------------------------------------------------------------------------

    /**
     * @dev Resets per-day bookkeeping and streak if a day was missed. Runs its body at most
     *      once per quest day (`lastSyncDay` gate): the miss count cannot change within a
     *      day (rolls are once-per-day and the anchor only moves forward), so repeat actions
     *      skip the logical-day distance check and — critically — cannot re-consume shields for the same
     *      missed day.
     *
     *      Streak Reset Logic:
     *      - Anchors at lastActiveDay (primary completions, streak-bonus awards, the foil floor
     *        and afking finalize write it)
     *      - Each logical day strictly between the anchor and the current day is a miss; the
     *        streak resets unless shields cover every missed day, and a zero streak spends no
     *        shield
     *      - While an afking run is open nothing is billed: the run delivers those days, and
     *        finalize anchors the manual system at the run's endpoint when the run delivered it
     *      - On new day, resets completionMask and snapshots baseStreak
     *
     *      baseStreak Snapshot:
     *      - Captures streak at start of day for consistent view rendering
     * @param state Storage reference to player's quest state.
     * @param id Wallet ID for event emission.
     * @param currentDay The live quest day, which is the Game's logical day.
     */
    function _questSyncState(PlayerQuestState storage state, uint32 id, uint24 currentDay) private {
        if (state.lastSyncDay >= currentDay) return; // already synced this quest day
        uint24 anchorDay = state.lastActiveDay;
        if (anchorDay != 0 && state.afkingSince == 0) {
            // A prior sync on day L scanned (anchor, L) and billed its misses, so days <= L-1
            // are already adjudicated. Advance the floor past them; re-scanning from the raw
            // anchor re-charges already-billed days (double-consumes shields, resets early).
            // lastSyncDay-1 is the top of the previous scan window.
            if (state.lastSyncDay != 0 && state.lastSyncDay - 1 > anchorDay) {
                anchorDay = state.lastSyncDay - 1;
            }
            uint32 missedDays = _missedQuestDays(anchorDay, currentDay);
            if (missedDays != 0) {
                uint8 shields = state.streakShield;
                // A zero streak has nothing to preserve, so it spends no shield.
                if (shields != 0 && state.streak != 0) {
                    // used >= 1: both missedDays and shields are nonzero here.
                    uint8 left = missedDays > shields ? 0 : uint8(shields - missedDays);
                    state.streakShield = left;
                    emit QuestStreakShieldUsed(id, shields - left, left, currentDay);
                }
                if (missedDays > shields) {
                    // Missed more days than shields cover.
                    uint16 prevStreak = state.streak;
                    if (prevStreak != 0) {
                        state.streak = 0;
                        state.shieldCenturyHighWater = 0; // streak broke — re-arm so a genuine re-climb re-earns each century shield
                        emit QuestStreakReset(id, prevStreak, currentDay);
                    }
                }
            }
        }
        state.lastSyncDay = currentDay;
        state.completionMask = 0;
        state.baseStreak = state.streak; // Snapshot for consistent rewards
    }

    /**
     * @dev Syncs a slot's progress day-tag and returns the effective current progress.
     *      When the tracked day differs from the active day, stale progress is discarded:
     *      only the day tag is written here and 0 is returned — every caller
     *      unconditionally stores its updated progress right after, so the zero never
     *      needs its own store. A slot is only ever re-seeded on a day change
     *      (rollDailyQuest is idempotent per day), so the day tag alone invalidates
     *      stale progress — progress from a previous day cannot be applied to today's
     *      quest.
     * @param state Storage reference to player's quest state.
     * @param slot The slot index to sync.
     * @param currentDay The current quest day.
     * @return The effective progress base for the slot (0 when stale).
     */
    function _questSyncProgress(
        PlayerQuestState storage state,
        uint8 slot,
        uint24 currentDay
    ) private returns (uint16) {
        if (_lastProgressDayOf(state, slot) != currentDay) {
            _setLastProgressDayOf(state, slot, currentDay);
            return 0;
        }
        return _progressOf(state, slot);
    }

    /**
     * @dev Progress is only valid when it matches the active quest day.
     * @param state Player's quest state (memory copy for view functions).
     * @param quest The quest to validate against.
     * @param slot The slot index.
     * @param currentDay The current quest day.
     * @return True if progress is valid and should be displayed/used.
     */
    function _questProgressValid(
        PlayerQuestState memory state,
        DailyQuest memory quest,
        uint8 slot,
        uint24 currentDay
    ) private pure returns (bool) {
        if (quest.day == 0 || quest.day != currentDay) {
            return false;
        }
        return _lastProgressDayOfMem(state, slot) == quest.day;
    }

    /**
     * @dev Completion is bound to the quest day and per-slot completion mask.
     * @param state Player's quest state.
     * @param quest The quest to check.
     * @param slot The slot index.
     * @return True if this slot is marked complete for today.
     */
    function _questCompleted(
        PlayerQuestState memory state,
        DailyQuest memory quest,
        uint8 slot
    ) private pure returns (bool) {
        if (quest.day == 0) {
            return false;
        }
        return state.lastSyncDay == quest.day && (state.completionMask & uint8(1 << slot)) != 0;
    }

    /// @dev Called once a slot meets its target, after the caller synced `currentDay`, the live
    ///      quest day. The secondary (slot 1) requires the primary (slot 0) done that day. Three
    ///      things count as done: a primary completed today, an open afking run (its funded auto-buy
    ///      stands in for the primary), and a day whose primary is already credited
    ///      (`lastCompletedDay`, which an ended run stamps on the last day it delivered). A held
    ///      secondary records SECONDARY_MET: its own handler judged the target, and the primary's
    ///      completion pays it (`_maybeCompleteOther`).
    function _holdMetSecondary(PlayerQuestState storage state, uint8 slot, uint24 currentDay)
        private returns (bool held)
    {
        held = slot == 1 && (state.completionMask & 1) == 0 && state.afkingSince == 0
            && state.lastCompletedDay != currentDay;
        if (held) state.completionMask |= SECONDARY_MET;
    }

    // -------------------------------------------------------------------------
    // Target Calculations
    // -------------------------------------------------------------------------

    /**
     * @dev Fixed targets by quest type (no tiers or difficulty variance).
     * @param quest The quest definition.
     * @param slot The slot index (0 or 1).
     * @param mintPrice Cached mint price in wei (0 if not applicable).
     * @return Target value in the same units as progress for that quest type.
     */
    function _questTargetValue(
        DailyQuest memory quest,
        uint8 slot,
        uint256 mintPrice
    ) private pure returns (uint256) {
        uint8 qType = quest.questType;
        uint256 nativeTarget;
        if (qType == QUEST_TYPE_MINT_ETH) {
            uint256 mult = slot == 0
                ? QUEST_DEPOSIT_ETH_TARGET_MULTIPLIER
                : QUEST_LOOTBOX_TARGET_MULTIPLIER;
            nativeTarget = mintPrice * mult;
            if (nativeTarget > QUEST_ETH_TARGET_CAP) nativeTarget = QUEST_ETH_TARGET_CAP;
        } else if (qType == QUEST_TYPE_LOOTBOX || qType == QUEST_TYPE_DEGENERETTE_ETH) {
            nativeTarget = mintPrice * QUEST_LOOTBOX_TARGET_MULTIPLIER;
            if (nativeTarget > QUEST_ETH_TARGET_CAP) nativeTarget = QUEST_ETH_TARGET_CAP;
        } else if (qType == QUEST_TYPE_MINT_FLIP) {
            nativeTarget = QUEST_MINT_TARGET;
        } else if (qType == QUEST_TYPE_FOIL) {
            nativeTarget = QUEST_FOIL_TARGET;
        } else if (qType >= QUEST_TYPE_CRAPS_JOIN) {
            nativeTarget = QUEST_CRAPS_TARGET;
        } else if (qType == QUEST_TYPE_AFFILIATE) {
            nativeTarget = QUEST_AFFILIATE_TARGET;
        } else if (
            qType == QUEST_TYPE_FLIP ||
            qType == QUEST_TYPE_DECIMATOR ||
            qType == QUEST_TYPE_DEGENERETTE_FLIP
        ) {
            nativeTarget = QUEST_FLIP_TARGET;
        } else {
            return 0;
        }
        // Convert to the stored unit that daily progress accumulates in (milli-ETH /
        // whole-FLIP / ticket count) so `progress >= target` compares like-for-like.
        return nativeTarget / _progressUnit(qType);
    }

    // -------------------------------------------------------------------------
    // Quest Type Selection
    // -------------------------------------------------------------------------

    /**
     * @dev Select the bonus quest type (slot 1), distinct from primary.
     *
     *      Key Differences from Primary:
     *      - Excludes the primary type (no duplicate quests)
     *      - Base weight is 1 for all types (more uniform)
     *      - FLIP gets 4x weight
     *      - MINT_FLIP is never rolled here — it is auto-assigned as the slot-1 daily on the first
     *        jackpot day (rollDailyQuest) and excluded from the random pool everywhere else
     *      - DEGENERETTE_ETH and DEGENERETTE_FLIP use base weight (1x)
     *      - Decimator gets 4x weight when allowed
     *      - Lootbox gets 3x weight
     * @param entropy Tagged VRF-derived entropy.
     * @param primaryType The primary quest type to exclude (type(uint8).max for the level roll,
     *        which excludes none).
     * @param decAllowed True if decimator quests can be rolled.
     * @param tailType The caller's context-specific fallback type, weighted 1 outside the
     *        weighted array and returned when the weighted walk falls through.
     * @return The selected quest type.
     */
    function _bonusQuestType(
        uint256 entropy,
        uint8 primaryType,
        bool decAllowed,
        uint8 tailType
    ) private pure returns (uint8) {
        uint16[QUEST_TYPE_BASE_COUNT] memory weights;
        uint16 total;

        for (uint8 candidate; candidate < QUEST_TYPE_BASE_COUNT; ) {
            // Skip the primary type (no duplicates), the unrolled sentinel 0, FOIL and MINT_FLIP
            // (each only ever forced onto slot 1 on its own day, never rolled), and the
            // decimator outside its windows.
            if (
                candidate == primaryType ||
                candidate == 0 ||
                candidate == QUEST_TYPE_FOIL ||
                candidate == QUEST_TYPE_MINT_FLIP ||
                (!decAllowed && candidate == QUEST_TYPE_DECIMATOR)
            ) {
                unchecked {
                    ++candidate;
                }
                continue;
            }
            // Apply type-specific weights
            uint16 weight = 1;
            if (candidate == QUEST_TYPE_FLIP || candidate == QUEST_TYPE_DECIMATOR) {
                weight = 4;
            } else if (candidate == QUEST_TYPE_LOOTBOX) {
                weight = 3;
            }

            weights[candidate] = weight;
            total += weight;

            unchecked {
                ++candidate;
            }
        }

        // The caller's context-specific tail rides at weight 1, outside the array. It is answered
        // only after the walk falls through, so it costs one add and one compare rather than an
        // extra iteration, and a type offered by one roll can never surface in the other's.
        total += 1;

        // Weighted random selection
        uint256 roll = entropy % uint256(total);
        for (uint8 candidate; candidate < QUEST_TYPE_BASE_COUNT; ) {
            uint16 weight = weights[candidate];
            if (weight != 0) {
                if (roll < weight) {
                    return candidate;
                }
                roll -= weight;
            }
            unchecked {
                ++candidate;
            }
        }

        return tailType;
    }

    // -------------------------------------------------------------------------
    // Quest Completion & Rewards
    // -------------------------------------------------------------------------

    /**
     * @dev Completes a quest slot, credits the streak, and returns rewards.
     *
     *      Streak Logic:
     *      - Each slot completion adds +1 (slots are deduped to once per day by completionMask)
     *      - Off a run both slots credit `state.streak`; while afking slot 0 is streak-neutral
     *        and slot 1 bumps the afking sub's streak base via recordAfkingSecondary_g3316, as
     *        does slot 0 on the run's start day (protocol seats excepted)
     *      - Slot 0 on a day an ended run already delivered (`lastCompletedDay`) is
     *        streak-neutral, off a run and on a new run's start day alike
     *      - lastCompletedDay updates only on the primary (slot 0)
     *
     *      Reward Calculation:
     *      - Slot 0 (deposit ETH) pays a fixed 100 FLIP off a run and on a run's start day;
     *        on a run's later days, and on a day an ended run already delivered, it pays 0
     *        here (the run's per-day settlement pays that reward)
     *      - Slot 1 (random quest) pays a fixed 100 FLIP
     * @param id The completing wallet (event subject; streak and century-shield bookkeeping).
     * @param state Storage reference to player's quest state.
     * @param slot The slot index being completed.
     * @param quest The quest being completed.
     * @return reward FLIP tokens earned (in base units).
     * @return questType The completed quest type.
     * @return streak Player's streak after completion.
     * @return completed True if completion was successful.
     */
    function _questComplete(
        uint32 id,
        PlayerQuestState storage state,
        uint8 slot,
        DailyQuest memory quest
    )
        private
        returns (uint256 reward, uint8 questType, uint32 streak, bool completed)
    {
        uint8 mask = state.completionMask;
        uint8 slotMask = uint8(1 << slot);

        // Already completed this slot today
        if ((mask & slotMask) != 0) {
            return (0, quest.questType, state.streak, false);
        }

        // While afking, the Game-side run owns the streak, so a completion of EITHER slot is
        // streak-neutral here, and after the run's start day the slot-0 reward is part of the
        // run's per-day settlement (paying it here too would double-credit). The
        // slot-1 (manual) quest stays fully accessible and pays its reward normally.
        uint24 afkingSince = state.afkingSince;
        bool afking = afkingSince != 0;

        // Mark slot as complete
        mask |= slotMask;
        uint24 questDay24 = uint24(quest.day);
        // Of the two daily slots only the primary, a funded mint (slot 0 is always MINT_ETH),
        // advances `lastActiveDay`, the missed-day anchor — a slot-1 completion never does, so
        // a cheap slot-1 quest cannot hold a lapsed streak alive. Streak-bonus awards, the foil
        // floor and the afking handback write the anchor on their own paths. During an active
        // afking run with no manual mint, lastActiveDay stays put and the run's derived
        // Game-side streak carries it.
        if (slot == 0 && questDay24 > state.lastActiveDay) {
            state.lastActiveDay = questDay24;
        }
        // Persist the completion before the afking Sub-bump's external call (clean CEI; the
        // callback makes no re-entrant call into this contract).
        state.completionMask = mask;

        uint32 newStreak = uint32(state.streak);

        // Every quest completion adds to the streak; each slot completes at most once per day
        // (the completionMask check above dedups), so the primary and the secondary credit
        // independently. Off a run, both credit the manual `state.streak`. While afking the
        // Game-side run owns the streak: the PRIMARY rides the run's elapsed days (slot 0 stays
        // streak-neutral here) and a SECONDARY the player completes bumps the run's streak via
        // recordAfkingSecondary_g3316, so the run's unified score reflects it. The run's start day
        // is the exception for the primary: the run checkpoints on it and credits from the next
        // day, so a primary completed that day bumps the run's streak and pays like one off a run,
        // unless an earlier run already delivered that day. The protocol seats are excluded.
        // lastCompletedDay tracks only the primary.
        uint256 rewardShare = slot == 1 ? QUEST_RANDOM_REWARD : QUEST_SLOT0_REWARD;
        if (slot == 0 && state.lastCompletedDay == questDay24) {
            // An ended run delivered this day and its handback credited it: the primary
            // completes streak-neutral and unpaid, like one on a later day of an open run.
            rewardShare = 0;
        } else if (!afking) {
            if (newStreak < type(uint16).max) {
                newStreak += 1;
            }
            state.streak = uint16(newStreak);
            _grantCenturyShield(id, state);
            if (slot == 0) {
                state.lastCompletedDay = questDay24;
            }
        } else if (slot == 1 || (questDay24 == afkingSince && id > SDGNRS_WALLET_ID)) {
            questGame.recordAfkingSecondary_g3316(id, 1);
        } else {
            rewardShare = 0;
        }

        emit QuestCompleted(
            id,
            quest.day,
            slot,
            quest.questType,
            newStreak,
            rewardShare
        );
        return (rewardShare, quest.questType, newStreak, true);
    }

    /**
     * @dev Completes a quest and checks if the paired quest can also complete.
     *      This function enables "combo completion" where completing one quest
     *      can automatically complete the other if its progress already meets target.
     *      This is a UX optimization to avoid requiring separate transactions.
     * @param id The completing wallet, forwarded to `_questComplete` and the pair check.
     * @param state Storage reference to player's quest state.
     * @param quests Memory copy of active quests.
     * @param slot The slot being completed.
     * @param quest The quest being completed.
     * @param currentDay Current quest day for pair checks.
     * @return reward FLIP tokens earned (in base units).
     * @return questType The completed quest type.
     * @return streak Player's streak after completion.
     * @return completed True if completion was successful.
     */
    function _questCompleteWithPair(
        uint32 id,
        PlayerQuestState storage state,
        DailyQuest[QUEST_SLOT_COUNT] memory quests,
        uint8 slot,
        DailyQuest memory quest,
        uint24 currentDay
    )
        private
        returns (uint256 reward, uint8 questType, uint32 streak, bool completed)
    {
        (reward, questType, streak, completed) = _questComplete(
            id,
            state,
            slot,
            quest
        );
        if (!completed) {
            return (reward, questType, streak, false);
        }

        // A slot-1 completion is only reachable once slot 0 is already completed, while
        // afking (an active run's funded auto-buy stands in for the primary), or on a day
        // whose primary is already credited (`_holdMetSecondary`); in each case there is
        // no other slot to complete here.
        if (slot == 1) {
            return (reward, questType, streak, true);
        }

        // Check the other slot; if it already meets the target, complete it now
        uint8 otherSlot = slot ^ 1; // XOR to flip 0↔1
        (
            uint256 extraReward,
            uint8 extraType,
            uint32 extraStreak,
            bool extraCompleted
        ) = _maybeCompleteOther(id, state, quests, otherSlot, currentDay);

        // Aggregate rewards from paired completion
        if (extraCompleted) {
            reward += extraReward;
            questType = extraType;
            streak = extraStreak;
        }
        return (reward, questType, streak, true);
    }

    /**
     * @dev Completes the secondary the primary was holding back: SECONDARY_MET records that its own
     *      handler judged it complete earlier today, at that handler's target.
     * @param id The completing wallet, forwarded to `_questComplete`.
     * @param state Storage reference to player's quest state.
     * @param quests Memory copy of active quests.
     * @param slot The slot to complete (the secondary).
     * @param currentDay Current quest day for validation.
     * @return reward FLIP tokens earned (in base units).
     * @return questType The completed quest type.
     * @return streak Player's streak after completion.
     * @return completed True if completion was successful.
     */
    function _maybeCompleteOther(
        uint32 id,
        PlayerQuestState storage state,
        DailyQuest[QUEST_SLOT_COUNT] memory quests,
        uint8 slot,
        uint24 currentDay
    )
        private
        returns (uint256 reward, uint8 questType, uint32 streak, bool completed)
    {
        DailyQuest memory quest = quests[slot];
        if (quest.day == 0 || quest.day != currentDay || (state.completionMask & SECONDARY_MET) == 0) {
            return (0, quest.questType, state.streak, false);
        }
        return _questComplete(id, state, slot, quest);
    }

    // -------------------------------------------------------------------------
    // Quest Seeding
    // -------------------------------------------------------------------------

    /**
     * @dev Seeds a quest slot with a new quest definition (in memory; the caller
     *      persists the pair via `_storeActiveQuests`). The new day tag invalidates
     *      any stale player progress.
     * @param quest Memory reference to the quest slot being composed.
     * @param day The quest day identifier.
     * @param questType The quest type to seed.
     */
    function _seedQuestType(
        DailyQuest memory quest,
        uint24 day,
        uint8 questType
    ) private pure {
        quest.day = day;
        quest.questType = questType;
    }

    /**
     * @dev The active quest day (slot 0's day, else slot 1's) when it equals the Game's current
     *      logical day, else 0.
     * @param quests Memory array of active quests.
     */
    function _currentQuestDay(DailyQuest[QUEST_SLOT_COUNT] memory quests) private view returns (uint24) {
        return _currentQuestDay(quests, _questGameDay());
    }

    /// @dev `_currentQuestDay` against a Game day the caller already read.
    function _currentQuestDay(DailyQuest[QUEST_SLOT_COUNT] memory quests, uint24 gameDay) private pure returns (uint24) {
        uint24 day0 = quests[0].day;
        uint24 day = day0 != 0 ? day0 : quests[1].day;
        return day == gameDay ? day : 0;
    }

    /// @dev The Game's current logical day; the combined Coinflip shell overrides it with its
    ///      requested-day mirror.
    function _questGameDay() internal view virtual returns (uint24) {
        return GameTimeLib.gameDayIndex();
    }

    // =========================================================================
    //                         LEVEL QUESTS
    // =========================================================================

    /// @notice Roll the level quest for the current level.
    /// @dev Selects a quest type, bumps version to invalidate stale player progress.
    ///      Called at the daily request that moves `level`, after that write, so the version is
    ///      always `level + 1` and the quest is live for the whole level. Both the reported level
    ///      and the ETH-scaled target read `level + 1` — the same price every progress handler
    ///      scales its target with, so the announced target is the one enforced.
    /// @param entropy The last applied daily word (public before the roll; the type is a
    ///        selection, not a payout).
    function rollLevelQuest(uint256 entropy) external questsContext override onlyGame {
        bool decAllowed = _canRollDecimatorQuest();
        uint8 rolled = _bonusQuestType(
            EntropyLib.hash2(RngTags.QUEST_LEVEL, entropy),
            type(uint8).max, decAllowed, QUEST_TYPE_CRAPS_DAY_PASS
        );
        uint24 version;
        uint24 questLevel;
        unchecked {
            version = uint24(_questsStorage().activeQuestsPacked >> LEVEL_QUEST_VERSION_SHIFT) + 1;
            // The daily advance must never gain a revert; level is a uint24 the game
            // increments once per level, so the +1 cannot reach the boundary.
            questLevel = questGame.currentLvl() + 1;
        }
        _storeLevelQuest(rolled, version);
        emit LevelQuestRolled(
            questLevel,
            version,
            rolled,
            _levelQuestTargetValue(
                rolled,
                PriceLookupLib.priceForLevel(questLevel)
            )
        );
    }

    /// @dev Checks if a wallet is eligible for the level quest: one Game call returns the ID's
    ///      mint word, then the gates apply to it.
    /// @param id The wallet ID to check.
    /// @param lvl The current game level (fetched once by the caller).
    /// @param primaryStep True for a purchase that completes the day's primary: the gates read
    ///        the word with the level mint streak step the Game records after the purchase.
    /// @return True if the wallet holds an active pass or meets both gates.
    function _isLevelQuestEligible(uint32 id, uint24 lvl, bool primaryStep) internal view returns (bool) {
        uint256 packed = questGame.mintPackedOfId_g5372(id);
        return _levelQuestEligible(lvl, primaryStep ? _withPrimaryMintStreakStep(packed) : packed);
    }

    /// @dev `packed` with the level mint streak step of a purchase that completes the day's
    ///      primary. The Game records that step after the purchase's Quests call returns
    ///      (`_recordMintStreakForLevel` at the routed level), and every such purchase records its
    ///      own units at that level first, so the step's level is `LEVEL_UNITS_LEVEL`. The step
    ///      changes the gates' verdict in one case only: a stored streak of 4 whose last completed
    ///      level is the one before (nonzero) becomes 5.
    function _withPrimaryMintStreakStep(uint256 packed) private pure returns (uint256) {
        uint256 unitsLvl = (packed >> BitPackingLib.LEVEL_UNITS_LEVEL_SHIFT) & BitPackingLib.MASK_24;
        uint256 lastCompleted = (packed >> BitPackingLib.MINT_STREAK_LAST_COMPLETED_SHIFT) & BitPackingLib.MASK_24;
        if (
            lastCompleted != 0 && lastCompleted + 1 == unitsLvl
                && (packed >> BitPackingLib.LEVEL_STREAK_SHIFT) & BitPackingLib.MASK_24 == 4
        ) packed += uint256(1) << BitPackingLib.LEVEL_STREAK_SHIFT;
        return packed;
    }

    /// @dev The level-quest gates on a mint word: an active pass (deity, or a lazy/whale pass
    ///      whose window covers `lvl`, the activity score's test) alone, otherwise a whole
    ///      ticket's worth of units (400 = 4 entries x the 100x quantity scale) minted at the
    ///      current or next ticket level AND a live levelStreak >= 5. Liveness is the Game's
    ///      reader rule applied at the level those units were minted at (the routed level of the
    ///      purchase that recorded them), so a purchase that completes the quest is judged at its
    ///      own level; a later non-purchase completion is judged at that earlier level. An expired
    ///      pass counts for nothing beyond the streak it front-loaded, which lapses like any other.
    function _levelQuestEligible(uint24 lvl, uint256 packed) private pure returns (bool) {
        if ((packed >> BitPackingLib.HAS_DEITY_PASS_SHIFT) & 1 != 0) return true;
        uint8 passType = uint8((packed >> BitPackingLib.WHALE_PASS_TYPE_SHIFT) & 0x3);
        uint24 frozen = uint24((packed >> BitPackingLib.FROZEN_UNTIL_LEVEL_SHIFT) & BitPackingLib.MASK_24);
        if ((passType == 1 || passType == 3) && frozen >= lvl) return true;

        // Activity gate: one whole ticket minted for this level's window. Buys from the request
        // that ends the purchase phase through the jackpot days tag units with `lvl` (tickets
        // target the current level), other buys tag `lvl + 1` — either satisfies the quest.
        uint24 unitsLvl = uint24((packed >> BitPackingLib.LEVEL_UNITS_LEVEL_SHIFT) & BitPackingLib.MASK_24);
        if (unitsLvl != lvl + 1 && unitsLvl != lvl) return false;
        uint16 units = uint16((packed >> BitPackingLib.LEVEL_UNITS_SHIFT) & BitPackingLib.MASK_16);
        if (units < 400) return false;

        // A pass front-loads the stored streak and it outlives the pass, so only a live run
        // counts: dead once the units' level is beyond the level after its last completed level.
        uint256 lastCompleted = (packed >> BitPackingLib.MINT_STREAK_LAST_COMPLETED_SHIFT) & BitPackingLib.MASK_24;
        if (lastCompleted + 1 < unitsLvl) return false;
        return uint24((packed >> BitPackingLib.LEVEL_STREAK_SHIFT) & BitPackingLib.MASK_24) >= 5;
    }

    /// @dev Returns the 10x target for a level quest type.
    ///      MINT_ETH targets mintPrice * 10,
    ///      LOOTBOX and DEGENERETTE_ETH target mintPrice * 20,
    ///      FLIP-denominated types target 20,000 FLIP, and AFFILIATE 6,000 FLIP
    ///      (10x its own lower daily target). MINT_FLIP is never rolled as a level quest;
    ///      its branch returns 10 tickets.
    ///      No ETH cap applied (unlike daily quests).
    /// @param questType The level quest type (0 is the unrolled sentinel and targets 0).
    /// @param mintPrice Current mint price in wei.
    /// @return Target value in the same units as handler progress deltas.
    function _levelQuestTargetValue(uint8 questType, uint256 mintPrice) internal pure returns (uint256) {
        if (questType == QUEST_TYPE_CRAPS_DAY_PASS) return QUEST_CRAPS_TARGET;
        if (questType == QUEST_TYPE_MINT_FLIP) return 10;
        if (questType == QUEST_TYPE_MINT_ETH) return mintPrice * 10;
        if (questType == QUEST_TYPE_LOOTBOX || questType == QUEST_TYPE_DEGENERETTE_ETH) {
            return mintPrice * 20;
        }
        if (questType == QUEST_TYPE_AFFILIATE) return QUEST_AFFILIATE_TARGET * 10;
        if (
            questType == QUEST_TYPE_FLIP ||
            questType == QUEST_TYPE_DECIMATOR ||
            questType == QUEST_TYPE_DEGENERETTE_FLIP
        ) {
            return 20_000;
        }
        return 0;
    }

    /// @dev Shared level quest progress handler called by every progress handler.
    ///      Reads the level type and version from the already-warm activeQuestsPacked word and
    ///      short-circuits on a type mismatch before any player state read. Eligibility is
    ///      deferred to the completion boundary —
    ///      an ineligible player keeps accumulating progress and completes once they later qualify.
    /// @param id Wallet ID of the player earning progress.
    /// @param handlerQuestType The quest type this handler tracks.
    /// @param delta The progress delta (units match quest type).
    /// @param mintPrice Current mint price in wei (for ETH-based targets; 0 for FLIP types).
    /// @param primaryStep True when this call belongs to a purchase that completes the day's
    ///        primary, whose level mint streak step the Game records after the call returns: the
    ///        gate then reads the mint word with that step (`_withPrimaryMintStreakStep`).
    function _handleLevelQuestProgress(
        uint32 id,
        uint8 handlerQuestType,
        uint256 delta,
        uint256 mintPrice,
        bool primaryStep
    ) internal {
        uint256 active = _questsStorage().activeQuestsPacked;
        uint8 lqType = uint8(active >> LEVEL_QUEST_TYPE_SHIFT);

        // Type mismatch or no quest active — exit before any player SLOAD
        if (lqType != handlerQuestType) return;

        uint24 currentVersion = uint24(active >> LEVEL_QUEST_VERSION_SHIFT);
        uint256 packed = _questsStorage().levelQuestPlayerState[id];
        uint24 playerVersion = uint24(packed);

        // Version mismatch: reset stale progress from previous level's quest
        if (playerVersion != currentVersion) {
            packed = uint256(currentVersion);
        }

        // Already completed this level's quest
        if ((packed >> LQ_COMPLETED_BIT) & 1 == 1) return;

        uint128 progress = uint128(packed >> LQ_PROGRESS_SHIFT);
        progress = _clampedAdd128(progress, delta);

        uint256 target = _levelQuestTargetValue(lqType, mintPrice);
        // A zero target (an ETH type priced at 0) would complete off any delta.
        if (target == 0) return;
        if (uint256(progress) >= target) {
            // Gate eligibility only at completion; the level is fetched once and
            // shared with the completion event.
            uint24 lvl = questGame.currentLvl();
            if (!_isLevelQuestEligible(id, lvl, primaryStep)) {
                packed = uint256(currentVersion) | (uint256(progress) << LQ_PROGRESS_SHIFT);
                _questsStorage().levelQuestPlayerState[id] = packed;
                return;
            }
            packed = uint256(currentVersion)
                   | (uint256(progress) << LQ_PROGRESS_SHIFT)
                   | (uint256(1) << LQ_COMPLETED_BIT);
            _questsStorage().levelQuestPlayerState[id] = packed;

            // Level-quest completion advances the quest streak by LEVEL_QUEST_STREAK_BONUS (a daily
            // quest is +1) without moving an existing reset anchor (lastActiveDay), so the
            // missed-day reset stays keyed to the daily primary. Off a run it credits the manual
            // streak (saturating at uint16 max, mirroring awardQuestStreakBonus); while afking it
            // bumps the Sub streak base by the same amount so the unified score reflects it.
            PlayerQuestState storage qs = _questsStorage().questPlayerState[id];
            if (qs.afkingSince != 0) {
                questGame.recordAfkingSecondary_g3316(id, LEVEL_QUEST_STREAK_BONUS);
            } else {
                uint32 bumped = uint32(qs.streak) + LEVEL_QUEST_STREAK_BONUS;
                qs.streak = bumped > type(uint16).max ? type(uint16).max : uint16(bumped);
                // With no anchor the streak could never lapse: anchor the day before this credit,
                // so this day counts as missed unless the primary completes it.
                if (qs.lastActiveDay == 0) {
                    uint24 day = _questGameDay();
                    if (day > 1) qs.lastActiveDay = day - 1;
                }
                _grantCenturyShield(id, qs);
            }

            _questCreditFlip(id, 800);
            emit LevelQuestCompleted(id, lvl + 1, lqType, 800);
        } else {
            packed = uint256(currentVersion) | (uint256(progress) << LQ_PROGRESS_SHIFT);
            _questsStorage().levelQuestPlayerState[id] = packed;
        }
    }

    /// @dev Bit position in levelQuestPlayerState marking the growth-bet quest complete.
    ///      The word's low bits are version (0-23), progress (24-151) and the level quest's
    ///      completed flag (152); the growth flag occupies bit 153. rollLevelQuest bumps the
    ///      shared version at the request that moves `level`, before that level's growth round
    ///      opens, so the two quests share one lifecycle and the stale-version reset clears both
    ///      flags.
    uint16 private constant LQ_GROWTH_BET_BIT = 153;

    /// @dev The growth-bet quest is a participation quest, so it moves the streak by a
    ///      +1 rather than the level quest's LEVEL_QUEST_STREAK_BONUS — and, like that
    ///      bonus, it is a counter credit only, never the daily activity marker.
    uint16 private constant GROWTH_QUEST_STREAK_BONUS = 1;

    /// @notice The two gates the parimutuel growth market applies to a bet. Read-only —
    ///         no quest ledger writes.
    /// @dev earnsReward = recordGrowthBet's own eligibility (level quest or active
    ///      afking). mayBet = that, or any bit of PARTICIPATION_MASK set in the account's
    ///      mint word. Registration and third-party curses do not establish the account's own
    ///      participation. Paying doors register the account before writing its mint history,
    ///      so mayBet implies a nonzero ID.
    /// @param playerId The account to test.
    /// @param lvl The level to test against.
    /// @return mayBet True if the player may place a bet at all.
    /// @return earnsReward True if the placement also earns the growth quest.
    /// @return id The player's wallet ID (0 if unregistered; never allocates).
    function marketBetGates(uint32 playerId, uint24 lvl)
        external questsContext
        view
        override
        returns (bool mayBet, bool earnsReward, uint32 id)
    {
        uint256 mintData = questGame.mintPackedOfId_g5372(playerId);
        id = playerId;
        earnsReward =
            _levelQuestEligible(lvl, mintData) ||
            _questsStorage().questPlayerState[id].afkingSince != 0;
        mayBet = earnsReward || mintData & PARTICIPATION_MASK != 0;
    }

    /// @dev Mint-word fields written by purchases, passes (bought, won or conferred) and activity
    ///      awards (box boons and deity gifts, which add to LEVEL_COUNT): bits 0-223 (last level
    ///      through LEVEL_UNITS) less the curse counter (203-207) and the unused bit 147.
    ///      Bits 224-255 are unused and excluded.
    uint256 private constant PARTICIPATION_MASK =
        ((uint256(1) << (BitPackingLib.LEVEL_UNITS_SHIFT + 16)) - 1)
            & ~(BitPackingLib.MASK_5 << BitPackingLib.CURSE_COUNT_SHIFT)
            & ~(uint256(1) << 147);

    /// @notice Credit the growth-bet participation quest for a player.
    /// @dev Access: PARIMUTUEL only. Eligibility is the level quest's gate, or an active
    ///      afking run: the sub is buying this level's tickets out of the player's own
    ///      funding — participation as real as a manual mint, just never routed through
    ///      the units tally — and a funded seat clears the loyalty bar besides. The level
    ///      quest proper keeps the plain gate. PARIMUTUEL's one-bet-per-round gate is the
    ///      real idempotence guarantee here — bit 153 only short-circuits a repeat within
    ///      the same version epoch until the next level-quest progress event rewrites the
    ///      word and clears it.
    /// @param id The bettor's wallet ID, as `marketBetGates` returned it in the same call
    ///        (keys the quest record and the credit).
    /// @param lvl The level the bet was placed on, as PARIMUTUEL read it from the game in the
    ///        same call.
    /// @param reward FLIP to credit on first completion this level.
    /// @return paid The FLIP actually credited (0 when ineligible or already completed).
    function recordGrowthBet(uint32 id, uint24 lvl, uint256 reward)
        external questsContext
        override
        returns (uint256 paid)
    {
        if (msg.sender != ContractAddresses.PARIMUTUEL) revert OnlyParimutuel();
        if (reward == 0) return 0;

        uint24 currentVersion = uint24(_questsStorage().activeQuestsPacked >> LEVEL_QUEST_VERSION_SHIFT);
        uint256 packed = _questsStorage().levelQuestPlayerState[id];

        // Version mismatch: this is the first touch of the word this level, so drop the
        // previous level's progress and both completion flags.
        if (uint24(packed) != currentVersion) packed = uint256(currentVersion);
        if ((packed >> LQ_GROWTH_BET_BIT) & 1 == 1) return 0;

        if (
            !_levelQuestEligible(lvl, questGame.mintPackedOfId_g5372(id)) &&
            _questsStorage().questPlayerState[id].afkingSince == 0
        ) return 0;

        _questsStorage().levelQuestPlayerState[id] = packed | (uint256(1) << LQ_GROWTH_BET_BIT);

        // Advance the streak by the participation +1 WITHOUT moving an existing
        // lastActiveDay — the level-quest completion's pattern, so the missed-day reset
        // stays keyed to the daily primary and a bet never stands in for a daily quest.
        // Sync first so the bump lands on a post-lapse streak rather than resurrecting one
        // already missed; while afking it feeds the Sub streak base so finalize reconciles it.
        // The sync bills against the Game's logical day, as the streak view does.
        uint24 questDay = _questGameDay();
        if (questDay != 0) {
            PlayerQuestState storage qs = _questsStorage().questPlayerState[id];
            _questSyncState(qs, id, questDay);
            if (qs.afkingSince != 0) {
                questGame.recordAfkingSecondary_g3316(id, GROWTH_QUEST_STREAK_BONUS);
            } else {
                uint32 bumped = uint32(qs.streak) + GROWTH_QUEST_STREAK_BONUS;
                qs.streak = bumped > type(uint16).max ? type(uint16).max : uint16(bumped);
                // With no anchor the streak could never lapse: anchor the day before this
                // credit, so this day counts as missed unless the primary completes it.
                if (qs.lastActiveDay == 0 && questDay > 1) qs.lastActiveDay = questDay - 1;
                _grantCenturyShield(id, qs);
            }
        }

        _questCreditFlip(id, reward);
        emit GrowthBetQuestCompleted(id, lvl, reward);
        return reward;
    }

    /// @notice Returns a player's level quest state for frontend display.
    /// @dev Reads the packed active level quest and the player's level progress word;
    ///      `eligible` applies the level-quest gates to the ID's Game mint word.
    /// @param id Wallet ID of the player to query.
    /// @return questType The active level quest type (1-3, 5-8, or 11 for the craps day-pass
    ///         quest).
    /// @return progress The player's accumulated progress.
    /// @return target The target value for completion.
    /// @return completed Whether the player has completed the quest this level.
    /// @return eligible Whether the player is eligible for level quests.
    function getPlayerLevelQuestView(uint32 id)
        external questsContext
        view
        override
        returns (uint8 questType, uint128 progress, uint256 target, bool completed, bool eligible)
    {
        uint256 active = _questsStorage().activeQuestsPacked;
        questType = uint8(active >> LEVEL_QUEST_TYPE_SHIFT);

        uint256 packed = _questsStorage().levelQuestPlayerState[id];
        uint24 playerVersion = uint24(packed);

        if (playerVersion == uint24(active >> LEVEL_QUEST_VERSION_SHIFT) && questType != 0) {
            progress = uint128(packed >> LQ_PROGRESS_SHIFT);
            completed = (packed >> LQ_COMPLETED_BIT) & 1 == 1;
        }

        uint24 lvl = questGame.currentLvl();
        target = _levelQuestTargetValue(
            questType,
            PriceLookupLib.priceForLevel(lvl + 1)
        );
        eligible = _isLevelQuestEligible(id, lvl, false);
    }

    function _questCreditFlip(uint32 id, uint256 amount) internal virtual {
        coinflip.creditFlip_g317(id, amount);
    }
}
