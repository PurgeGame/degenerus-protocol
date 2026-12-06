// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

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

/// @notice Requirements for completing a quest
struct QuestRequirements {
    /// @notice Count required for count-based quests: whole tickets (MINT_FLIP), foil packs (FOIL)
    ///         or craps actions (CRAPS_*)
    uint32 mints;
    /// @notice Token amount required - whole FLIP for token quests, wei for ETH quests
    uint256 tokenAmount;
}

/// @notice Information about a single quest
struct QuestInfo {
    /// @notice The Game logical day this quest is active (bootstrap = day 1)
    uint24 day;
    /// @notice The type of quest (mint, flip, affiliate, etc.)
    uint8 questType;
    /// @notice Reserved; always false — no path in the quest system sets it
    bool highDifficulty;
    /// @notice The requirements to complete this quest
    QuestRequirements requirements;
}

/// @notice Player-facing view of quest state including progress and completion status
struct PlayerQuestView {
    /// @notice The two active quests for today
    QuestInfo[2] quests;
    /// @notice Player's current progress on each quest
    uint128[2] progress;
    /// @notice Whether the player has completed each quest
    bool[2] completed;
    /// @notice The last day the primary (slot 0) quest was credited: completed off a run, or delivered by a run that has since ended
    uint24 lastCompletedDay;
    /// @notice The player's effective (missed-day/shield-decayed) base streak
    uint32 baseStreak;
}

/// @title IDegenerusQuests
/// @notice Interface for the daily quest system that rewards players for game actions
/// @dev Quests reset daily and track player progress across mint, flip, and other actions.
///      Every per-player quest record is keyed by the caller-supplied uint32 wallet ID; Quests
///      has no player entry points and resolves no address (level-quest eligibility reads the
///      ID's mint word from the Game). Wallet ID 0 means
///      "no wallet". Callers always pass a nonzero ID they hold (Game modules, Coinflip's
///      Game registry lookup, FLIP after registration, Affiliate's stored IDs, Parimutuel after
///      `marketBetGates`); the `marketBetGates` view may receive 0 and then reports `mayBet`
///      false. Handlers do not reject unallocated IDs themselves; caller checks
///      still apply. A view of an untouched ID
///      (including 0) returns its zero/default result.
interface IDegenerusQuests {
    /// @notice Rolls the daily quest for a given day using provided entropy.
    /// @dev Called by AdvanceModule (via GAME delegatecall) to determine which quests are active.
    /// @param day The Game logical day to roll quests for
    /// @param entropy The last applied daily word for the slot 1 roll; 0 on day 2 (LOOTBOX)
    /// @param forceMintFlip Force slot 1 to MINT_FLIP (a standard level's first jackpot day, when
    ///        FLIP buying is open for the whole quest day); otherwise MINT_FLIP is excluded from the
    ///        slot 1 roll.
    /// @param forceFoil Force slot 1 to FOIL (the day the purchase phase opens); otherwise FOIL
    ///        is excluded from the slot 1 roll.
    /// @param forceDecimator Force slot 1 to DECIMATOR (the day a decimator burn window is
    ///        armed). Outranks the other two.
    function rollDailyQuest(
        uint24 day,
        uint256 entropy,
        bool forceMintFlip,
        bool forceFoil,
        bool forceDecimator
    ) external;

    /// @notice Records player flip activity and checks quest completion
    /// @dev Called by COINFLIP when a player stakes a coinflip (onlyCoin admits COIN, COINFLIP, GAME and AFFILIATE).
    ///      The quest belongs to the staked account for self and operator deposits and to the
    ///      paying sender for a gift; Coinflip folds the returned reward into the staked
    ///      account's deposit.
    /// @param id Wallet ID whose quest progresses
    /// @param flipCredit The amount of flip credit used
    /// @param day The Game's current logical day, as the caller holds it
    /// @return reward The quest reward amount earned (0 if quest not completed)
    /// @return questType The type of quest that was completed
    /// @return streak The player's current quest streak
    /// @return completed Whether a quest was completed by this action
    function handleFlip_g217(uint32 id, uint256 flipCredit, uint24 day)
        external
        returns (uint256 reward, uint8 questType, uint32 streak, bool completed);

    /// @notice Records player decimator activity and checks quest completion
    /// @dev Called by FLIP when a player burns into the decimator (onlyCoin admits COIN, COINFLIP, GAME and AFFILIATE).
    ///      FLIP obtains the burner's ID first (Game `walletIdOf_g3120`, then
    ///      `registerWallet_g9539(key, true)` on zero). Quests credits the reward itself by ID.
    /// @param id Wallet ID of the burner
    /// @param burnAmount The amount of tokens burned in the decimator
    /// @return reward The quest reward amount earned (0 if quest not completed)
    /// @return questType The type of quest that was completed
    /// @return streak The player's current quest streak
    /// @return completed Whether a quest was completed by this action
    function handleDecimator(uint32 id, uint256 burnAmount)
        external
        returns (uint256 reward, uint8 questType, uint32 streak, bool completed);

    /// @notice Foil-pack purchase handler: shared primary purchase legs, then the foil
    ///         secondary quest and streak floor, in one GAME call
    /// @dev Called by the game's foil module (GAME context) on a foil-pack buy. Runs the
    ///      shared primary purchase legs, the streak snapshot, then the foil secondary quest
    ///      and streak floor. Credits the foil-quest reward itself by ID and floors an afking
    ///      buyer's streak through Game `floorAfkingStreakBase(id, ...)`.
    /// @param id Wallet ID of the buyer
    /// @param ethMintSpendWei Gross ETH-denominated foil spend in wei (credited to MINT_ETH:
    ///        daily progress in milli-ETH after per-action truncation, level progress in wei)
    /// @param flipMintQty FLIP-paid ticket-equivalent mint units
    /// @param lootBoxAmount ETH spent on lootbox in wei
    /// @param mintPrice Current ticket price in wei (daily targets)
    /// @param levelQuestPrice Price for level quest targets (level+1 price)
    /// @return reward Primary-leg FLIP reward (0 if not completed)
    /// @return questType The primary quest type processed
    /// @return completed Whether the primary quest completed by this action
    /// @return streakSnapshot Reward streak for the foil-EV activity score, at least the foil
    ///         streak floor
    /// @return afking Whether the buyer has an afking run (live streak resolved by Game)
    function handleFoilPurchase(
        uint32 id,
        uint256 ethMintSpendWei,
        uint32 flipMintQty,
        uint256 lootBoxAmount,
        uint256 mintPrice,
        uint256 levelQuestPrice
    ) external returns (uint256 reward, uint8 questType, bool completed, uint32 streakSnapshot, bool afking);

    /// @notice Records player affiliate activity and checks quest completion
    /// @dev Called by AFFILIATE when an affiliate's earnings are credited (onlyCoin admits COIN,
    ///      COINFLIP, GAME and AFFILIATE). AFFILIATE passes the winning owner's or upline's
    ///      stored ID (no decode). Affiliate credits the returned reward.
    /// @param id Wallet ID of the affiliate (code owner or upline) earning the reward
    /// @param amount The amount of affiliate rewards earned
    /// @param day The Game's current logical day, or 0 to read it from the Game
    /// @return reward The quest reward amount earned (0 if quest not completed)
    /// @return questType The type of quest that was completed
    /// @return streak The player's current quest streak
    /// @return completed Whether a quest was completed by this action
    function handleAffiliate_g2566281(uint32 id, uint256 amount, uint24 day)
        external
        returns (uint256 reward, uint8 questType, uint32 streak, bool completed);

    /// @notice Records player Degenerette activity and checks quest completion
    /// @dev Called by the game contract when a player places a Degenerette bet. The quest and
    ///      the reward (credited here by ID) belong to the bet's FUNDER.
    /// @param id Wallet ID of the funder
    /// @param amount The bet amount (wei for ETH, base units for FLIP)
    /// @param paidWithEth True if the bet was paid with ETH, false if paid with FLIP
    /// @param mintPrice The next level's ticket price, priceForLevel(level + 1), in wei (0 for
    ///        FLIP bets); it prices this bet's daily and level quest targets
    /// @param day The Game's current logical day
    /// @return reward The quest reward amount earned (0 if quest not completed)
    /// @return questType The type of quest that was completed
    /// @return streak The player's current quest streak
    /// @return completed Whether a quest was completed by this action
    function handleDegenerette_g3(uint32 id, uint256 amount, bool paidWithEth, uint256 mintPrice, uint24 day)
        external
        returns (uint256 reward, uint8 questType, uint32 streak, bool completed);

    /// @notice Records combined purchase-path activity (mint tickets + lootbox) and checks quest completion
    /// @dev Called by MintModule for the unified purchase path. Combines the mint + lootbox
    ///      quest legs into a single cross-contract call. Returns streak for compute-once
    ///      score forwarding. The caller credits the returned reward.
    /// @param day The Game's current logical day
    /// @param id Wallet ID of the buyer
    /// @param ethMintSpendWei Gross ETH-denominated spend on tickets + lootbox in wei
    ///        (fresh + recycled), credited to the MINT_ETH quest (daily progress in milli-ETH
    ///        after per-action truncation; level progress in wei)
    /// @param flipMintQty FLIP-paid ticket-equivalent mint units
    /// @param lootBoxAmount ETH spent on lootbox in wei (full amount, fresh + recycled)
    /// @param mintPrice Current ticket price in wei (purchaseLevel price for daily targets)
    /// @param levelQuestPrice Price for level quest targets (level+1 price)
    /// @return reward The quest reward amount earned (0 if quest not completed)
    /// @return questType The type of quest that was processed
    /// @return streak The player's current quest streak (for score forwarding)
    /// @return completed Whether a quest was completed by this action
    /// @return afking Whether the buyer has an afking run (live streak resolved by Game)
    function handlePurchase_g23478(
        uint24 day,
        uint32 id,
        uint256 ethMintSpendWei,
        uint32 flipMintQty,
        uint256 lootBoxAmount,
        uint256 mintPrice,
        uint256 levelQuestPrice
    ) external returns (uint256 reward, uint8 questType, uint32 streak, bool completed, bool afking);

    /// @notice Awards bonus streak days to a player
    /// @dev GAME only. Adds to the player's streak (to the afking run's streak base while
    ///      afking); a zero amount or day is a no-op.
    /// @param id Wallet ID of the player to award bonus to
    /// @param amount The number of bonus streak days to award
    /// @param currentDay The caller's current logical game day, which is the live quest day
    function awardQuestStreakBonus(uint32 id, uint16 amount, uint24 currentDay) external;

    /// @notice Record a paid craps action: quest progress and the whole-day streak credit.
    /// @dev Access: COIN only. FLIP is the single reporter for the whole craps surface, so no
    ///      other quest handler gains a caller comparison. Carries no boon value — a craps boon
    ///      boosts the slip's bankroll return at settlement, never entry-time coinflip credit.
    ///      CRAPS obtains the buyer's ID before the bet body and FLIP forwards it from
    ///      `burnCoinForCraps_g292454`. Credits the join-quest reward itself by ID.
    /// @param id Wallet ID of the player who paid for the action.
    /// @param actionFlags Bit 0 paid join, bit 1 paid day pass, bit 2 normal day streak,
    ///        bit 3 high day streak.
    function recordCrapsAction_g14623(uint32 id, uint8 actionFlags) external;

    /// @notice Grant quest streak shields to a player (each absorbs one missed day)
    /// @dev GAME-only. Used by the lootbox quest-shield boon.
    /// @param id Wallet ID of the player to grant shields to
    /// @param amount The number of shields to add (uint8-saturating)
    function awardQuestStreakShield(uint32 id, uint16 amount) external;

    /// @notice Begins an afking run: snapshots the synced streak and records the run's start day
    /// @dev GAME-only. While afking, the Game-side compute-on-read owns the player's streak and
    ///      slot-0 completions after the start day are streak-neutral / reward-deferred (the run
    ///      credits from the next day, so a start-day completion credits as off a run); returns the
    ///      synced streak so the caller bases the run's snapshot on it.
    /// @param id Wallet ID of the subscriber starting an afking run
    /// @param currentDay The caller's current logical game day, which is the live quest day
    /// @return streak The player's synced streak at the start of the run
    function beginAfking(uint32 id, uint24 currentDay) external returns (uint24 streak);

    /// @notice Ends an afking run: hands the afking-computed streak back to the manual system
    /// @dev GAME-only, called on every run-ending path before the run leaves the subscriber set.
    ///      Idempotent (a no-op unless the player is currently afking). Hands back the
    ///      Game-computed earned streak. A delivered endpoint (a day after the run's start day)
    ///      becomes the manual system's anchor and is stamped as that day's credited primary; a
    ///      run ended on its start day leaves the anchor (an unanchored streak takes the day before).
    ///      Revert-free for any input (it runs on mineRun sub-ending paths).
    /// @param id Wallet ID of the subscriber whose run is ending
    /// @param earnedStreak The run's live streak at the reward endpoint, Game-computed
    /// @param afkingCoveredDay The run's reward endpoint (its last delivered day)
    function finalizeAfking(uint32 id, uint24 earnedStreak, uint24 afkingCoveredDay) external;

    /// @notice Returns the quest state for a specific player
    /// @dev Zero results for an untouched ID (including 0).
    /// @param id Wallet ID of the player to query
    /// @return streak The player's raw stored streak (not missed-day/shield-decayed; use getPlayerQuestView / effectiveBaseStreak for the effective value)
    /// @return lastCompletedDay The last day the primary (slot 0) quest was credited: completed off a run, or delivered by a run that has since ended
    /// @return progress The player's current progress on each of the two quests
    /// @return completed Whether the player has completed each of the two quests
    function playerQuestStates(uint32 id)
        external
        view
        returns (
            uint32 streak,
            uint24 lastCompletedDay,
            uint128[2] memory progress,
            bool[2] memory completed
        );

    /// @notice Roll the level quest using provided entropy.
    /// @dev Called by AdvanceModule (via GAME delegatecall) at the request that moves `level`.
    /// @param entropy The last applied daily word.
    function rollLevelQuest(uint256 entropy) external;

    /// @notice Credit the growth-bet participation quest for a player.
    /// @dev Called directly by PARIMUTUEL when a bet is placed, and gated on that identity.
    ///      Idempotence comes from PARIMUTUEL's one-bet-per-round gate, not this call itself —
    ///      the internal bit only short-circuits a repeat until level-quest progress rewrites
    ///      the word within the same version epoch. `id` keys the quest record, the eligibility
    ///      mint-word read and the credit; it is the ID `marketBetGates(id, lvl)` returned in the
    ///      same transaction (`mayBet` implies it is nonzero).
    /// @param id Wallet ID of the bettor (from `marketBetGates`).
    /// @param lvl The level the bet was placed on, which the caller already read from the
    ///        game in this same call — passing it through saves re-reading it.
    /// @param reward FLIP to credit on first completion this level.
    /// @return paid The FLIP actually credited (0 when ineligible or already completed).
    function recordGrowthBet(uint32 id, uint24 lvl, uint256 reward) external returns (uint256 paid);

    /// @notice The two gates the parimutuel growth market applies to a bet.
    /// @dev Read-only. earnsReward is recordGrowthBet's eligibility; mayBet is the weaker
    ///      lifetime bar — has this account ever bought anything. Mint statistics are keyed by
    ///      the supplied wallet ID. Paying doors register the account before updating its record.
    /// @param playerId Wallet ID to test.
    /// @param lvl The level to test against.
    /// @return mayBet True if the player may place a bet at all.
    /// @return earnsReward True if the placement also earns the growth quest.
    /// @return id `playerId`, echoed.
    function marketBetGates(uint32 playerId, uint24 lvl)
        external
        view
        returns (bool mayBet, bool earnsReward, uint32 id);

    /// @notice Returns a player's level quest state for frontend display.
    /// @dev `eligible` reads the ID's mint word from the Game. Progress, completion and
    ///      eligibility read zero/false for an untouched ID (including 0).
    /// @param id Wallet ID of the player to query.
    /// @return questType The active level quest type (1, 2, 3, 5, 6, 7, 8, or 11 for the craps
    ///         day-pass quest).
    /// @return progress The player's accumulated progress.
    /// @return target The target value for completion.
    /// @return completed Whether the player has completed the quest this level.
    /// @return eligible Whether the player is eligible for level quests.
    function getPlayerLevelQuestView(uint32 id)
        external
        view
        returns (uint8 questType, uint128 progress, uint256 target, bool completed, bool eligible);

    /// @notice Returns the player's daily quest view, including the effective
    ///         (missed-day/shield-decayed) base streak. A pure view — no mutation.
    /// @dev Per-player fields are zero for an untouched ID (including 0).
    /// @param id Wallet ID of the player to query.
    /// @return viewData The player's quest view with the effective baseStreak.
    function getPlayerQuestView(uint32 id)
        external
        view
        returns (PlayerQuestView memory viewData);

    /// @notice The player's decay-aware effective reward streak (getPlayerQuestView's baseStreak),
    ///         computed without materializing the per-quest view structs — a cheap read for scoring.
    /// @param id Wallet ID of the player to query (0 returns 0).
    /// @return The effective (decay-applied) reward streak.
    function effectiveBaseStreak(uint32 id) external view returns (uint32);

    /// @notice effectiveBaseStreak plus the player's afking-run flag, from one quest-state read.
    /// @dev Game's activity score passes the ID from the mint word it already holds.
    /// @param id Wallet ID of the player to query (0 returns (0, false)).
    /// @param day The Game's current logical day.
    /// @return streak The effective (decay-applied) reward streak.
    /// @return afking True while the player is mid afking-run.
    function effectiveBaseStreakAndAfking_g1521(uint32 id, uint24 day) external view returns (uint32 streak, bool afking);
}
