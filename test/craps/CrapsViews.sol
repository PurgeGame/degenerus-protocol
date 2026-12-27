// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {MineFlipGas} from "../../contracts/libraries/MineFlipGas.sol";
import {CrapsBattle, IReadCohortLifecycle} from "../../contracts/CrapsBattle.sol";
import {Craps} from "../../contracts/Craps.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {ICrapsEngine} from "../../contracts/CrapsInterfaces.sol";
import {JackpotBattleViews} from "./JackpotBattleViews.sol";
import {CrapsSeedViews} from "./CrapsSeedViews.sol";
import {CrapsPreferenceLib} from "../../contracts/libraries/CrapsPreferenceLib.sol";
import {WalletTableLib} from "../../contracts/libraries/WalletTableLib.sol";
import {EntropyLib} from "../../contracts/libraries/EntropyLib.sol";
import {RngTags} from "../../contracts/libraries/RngTags.sol";

interface ICrapsWalletIdView {
    function walletIdOf_g3120(address player) external view returns (uint32);
}

/// @title Craps reader surface for tests
/// @notice `CrapsBattle` keeps its reader surface internal and the indexer rebuilds it from the
///         events. The suite reads it through these externals over the same internals.
/// @dev Test-only. It is never deployed to a live chain, so its size is nobody's constraint.
contract CrapsViews is CrapsSeedViews, CrapsBattle, JackpotBattleViews {
    function _appendBet(uint256 id, uint256 word) internal {
        _appendBetOnDay(id, word, _betWriteDay(id));
    }


    /// @dev The composite of a settlement, for harnesses. Production receives it from the engine
    ///      in Settlement.rank.
    function _compositeOf(Settlement memory s) internal pure returns (uint256) {
        SlipResult memory r;
        r.bankrollOut = s.won * FLIP;
        r.peakBankroll = s.peak * FLIP;
        r.handsPlayed = s.handsPlayed;
        r.stop = s.stop;
        return _rankOf(r);
    }

    /// @dev A bit position no bet field reads, for tests that inject ignored bits.
    uint256 internal constant _BET_SCORE_SHIFT = 190;
    function entryPrice(address player, uint256 base) external view returns (uint256) { return _newcomer(_idOf(player)) ? base + base / 20 : base; }

    /// @dev Canonical Game wallet ID, or zero before registration.
    function _idOf(address player) internal view returns (uint32 id) {
        id = ICrapsWalletIdView(_GAME).walletIdOf_g3120(player);
    }

    /// @dev The account key of a stored bet owner ID (the Game's wallet table).
    function _ownerOfId(uint32 id) internal view returns (address) {
        return id == 0 ? address(0) : WalletTableLib.ownerOf(id);
    }

    /// @dev The RNG salt the table uses for `player`'s paid entries: the wallet ID when the Game
    ///      has one, else the address (engine probes on arbitrary players).
    function _saltOf(address player) internal view returns (uint256) {
        uint32 id = _idOf(player);
        return id != 0 ? id : uint256(uint160(player));
    }

    /// @dev The key the engine gives a seat's board scatter and survival coin: the owner ID for a
    ///      paid seat in a day-derived window, else `uint160(H(CRAPS_BET_KEY, word, betId))`.
    function _seatKeyOf(uint256 betId) internal view returns (uint256) {
        uint256 header = _loadBet(betId);
        uint256 slot = betId >> 64;
        if (header >> 72 == 0 && slot < _CUSTOM_SLOT_BASE) return uint32(header);
        return uint160(EntropyLib.hash3(RngTags.CRAPS_BET_KEY, _wordAt(_indexOf(slot)), betId));
    }

    /// @notice `_seatKeyOf` in the address form the salt helpers take: the owner's wallet for a
    ///         paid day-window seat (so `_saltOf` maps it back to the ID), else the key itself.
    function seatSaltOf(uint256 betId) external view returns (address) {
        uint256 header = _loadBet(betId);
        if (header >> 72 == 0 && betId >> 64 < _CUSTOM_SLOT_BASE) return _ownerOfId(uint32(header));
        return address(uint160(_seatKeyOf(betId)));
    }

    // ── Constants ───────────────────────────────────────────────────────────
    uint256 public constant MIN_BANKROLL_FLIP = _MIN_BANKROLL_FLIP;
    uint256 public constant MAX_BANKROLL_MULT = _MAX_BANKROLL_MULT;
    uint256 public constant MIN_BATTLE_GOAL_MULT = _MIN_BATTLE_GOAL_MULT;
    uint256 public constant MAX_GOAL_MULT = _MAX_GOAL_MULT;
    /// @dev The schedule's close offsets, as `CrapsBattleCore._currentBonusSlot` writes them: routine
    ///      closes every six hours plus the clock alignment, the opener 20 minutes in, and the last
    ///      window 20 minutes before the turnover.
    uint256 public constant BONUS_PERIOD = 6 hours;
    uint256 public constant BONUS_PERIODS_PER_DAY = _BONUS_PERIODS_PER_DAY;
    uint256 public constant BONUS_SLOTS_PER_DAY = _BONUS_SLOTS_PER_DAY;
    uint256 public constant CUSTOM_SLOT_BASE = _CUSTOM_SLOT_BASE;
    uint256 public constant BONUS_EVENT_CLOSE = 20 minutes;
    /// @dev The routine tiers' total buy-ins, as packed into `_bonusPreset`.
    uint256 public constant BONUS_SMALL_BANKROLL = 600;
    uint256 public constant BONUS_MED_BANKROLL = 1800;
    uint256 public constant BONUS_LARGE_BANKROLL = 4500;
    uint256 public constant BONUS_CHIPS = _BONUS_CHIPS;
    uint256 public constant BOOST_ACTION_BPS = _BOOST_ACTION_BPS;
    uint256 public constant BPS_DENOMINATOR = _BPS_DENOMINATOR;
    uint256 public constant BOOST_ACTION_WINDOW_DAYS = _BOOST_ACTION_WINDOW_DAYS;
    uint256 public constant BASE_MAIN_BUDGET = _BASE_MAIN_BUDGET;
    uint256 public constant HIGH_MAIN_NUM = _HIGH_MAIN_NUM;
    uint256 public constant HIGH_MAIN_DEN = _HIGH_MAIN_DEN;
    uint256 public constant BOOST_MAX_MULT = _BOOST_MAX_MULT;
    uint256 public constant MAX_SLIP_HANDS = _MAX_SLIP_HANDS;
    uint256 public constant BATTLE_STAKE_UNIT = _BATTLE_STAKE_UNIT;
    uint256 public constant MAX_ROLLS = _MAX_ROLLS;
    uint256 public constant SLIP_ROLL_BUDGET = _SLIP_ROLL_BUDGET;
    uint256 public constant SLIP_ROLL_CEILING = _SLIP_ROLL_BUDGET - 1 + _MAX_ROLLS;
    uint256 public constant ESC_HANDS = _ESC_HANDS;
    uint256 public constant ESC_FAST_FROM = _ESC_FAST_FROM;
    uint256 public constant ESC_CAP = _ESC_CAP;
    function schedRound(uint256 bank) external pure returns (uint256) { return _schedRound(bank); }
    uint256 public constant SCHED_GOAL = _SCHED_GOAL;
    uint256 public constant DICE_RUN_RECORD_FLOOR = _DICE_RUN_RECORD_FLOOR;
    uint256 public constant MAX_HIGH_MULT = _MAX_HIGH_MULT;

    /// @dev The game address and a board's stake, which production keeps internal.
    function GAME() external pure returns (address) {
        return _GAME;
    }

    function stakeFor(Craps.Bets memory b) external pure returns (uint256) {
        return _stakeFor(b);
    }

    /// @dev The board a slip actually PLAYS: its chips grown by the ones the dice place. No slip
    ///      settles on what it posted, so every oracle comparison has to be made against this.
    ///      Production draws it inside settlement and does not expose it — a client rebuilds it
    ///      from the slot, the word and the seat's key (`_seatKeyOf`).
    function drawnBoardOf(uint256 betId) external view returns (Craps.Bets memory board) {
        return drawnBoardAt(betId, uint64(betId >> 64));
    }

    /// @dev The same board, for a slip whose id does NOT name the window it plays. A day ticket
    ///      sits in all six, so the chip and the word are the WINDOW's, not the id's.
    function drawnBoardAt(uint256 betId, uint64 slot) public view returns (Craps.Bets memory board) {
        uint256 header = _loadBet(betId);
        Window memory w = _slotWindow(slot);
        uint256 chipFlip = w.played / BONUS_CHIPS;
        uint256 packed = (header >> _BET_CHIPS_SHIFT) & _BET_CHIPS_MASK;
        uint256 placed;
        (, placed) = _packChips(uint32(packed));
        board = _boardFrom(packed, chipFlip);
        _scatterInto(
            board,
            uint256(keccak256(abi.encode(uint256(28), _wordAt(_indexOf(slot)), _seatKeyOf(betId)))),
            chipFlip,
            BONUS_CHIPS - placed
        );
    }

    /// @dev The composite the fold compares: the goal flag, then the primary its product ranks
    ///      on, then the money it came home with. Restated here so a suite can assert the ladder
    ///      and place one field at a time.
    function compositeOf(bool goal, uint256 primary, uint256 wonFlip) external pure returns (uint256) {
        return (goal ? _SC_GOAL_BIT : 0) | ((primary & _SC_PRIMARY_MASK) << _SC_PRIMARY_SHIFT)
            | ((wonFlip & _SC_WON_MASK) << _SC_WON_SHIFT);
    }

    /// @dev Struct-shaped overloads of the packed doors. A packed board is three bits a leg in
    ///      board order, don't pass at bit 27: the word `setPreferredBoard` takes, a bet stores
    ///      and `CrapsSlipPlaced` emits.
    function _pack(Craps.Bets calldata c) private pure returns (uint32) {
        return uint32(
            uint256(c.passLine) | (uint256(c.place4) << 3) | (uint256(c.place5) << 6) | (uint256(c.place6) << 9)
                | (uint256(c.place8) << 12) | (uint256(c.place9) << 15) | (uint256(c.place10) << 18)
                | (uint256(c.hard4) << 21) | (uint256(c.hard8) << 24) | (uint256(c.dontPass) << 27)
        );
    }

    function packBoard(Craps.Bets calldata c) external pure returns (uint32) {
        return _pack(c);
    }

    function enterBattle(uint64 slot, Craps.Bets calldata chips, uint16 multiple) external returns (uint256) {
        return enterBattle(0, slot, _pack(chips), multiple);
    }

    function throwCraps(uint256 period, Craps.Bets calldata chips, uint16 multiple)
        external
        returns (uint256)
    {
        return throwCraps(0, period, _pack(chips), multiple);
    }

    function playCraps(Craps.Bets calldata chips, uint16 multiple) external returns (uint256) {
        return playCraps(0, _pack(chips), multiple);
    }

    function amendSlip(uint256 betId, Craps.Bets calldata chips) external {
        amendSlip(0, betId, _pack(chips));
    }

    /// @dev Self-path overloads: account 0 is the caller.
    function enterBattle(uint64 slot, uint32 chips, uint16 multiple) external returns (uint256) {
        return enterBattle(0, slot, chips, multiple);
    }

    function throwCraps(uint256 period, uint32 chips, uint16 multiple) external returns (uint256) {
        return throwCraps(0, period, chips, multiple);
    }

    function playCraps(uint32 chips, uint16 multiple) external returns (uint256) {
        return playCraps(0, chips, multiple);
    }

    function amendSlip(uint256 betId, uint32 chips) external {
        amendSlip(0, betId, chips);
    }

    function applyCrapsPasses(uint24 startDay, uint8 count, bool high, uint32 chips) external {
        applyCrapsPasses(0, startDay, count, high, chips);
    }

    function buyFutureCrapsDays(uint24 startDay, uint8 count, bool high, uint32 chips) external {
        buyFutureCrapsDays(0, startDay, count, high, chips);
    }

    /// @dev Blank-board forms of the pass applicators.
    function applyCrapsPasses(uint24 startDay, uint8 count, bool high) external {
        applyCrapsPasses(0, startDay, count, high, 0);
    }

    function buyFutureCrapsDays(uint24 startDay, uint8 count, bool high) external {
        buyFutureCrapsDays(0, startDay, count, high, 0);
    }

    function rngCohortComplete(uint48 index) external view returns (bool) {
        return index < 2 && _rngCursor(index) == _rngSlots[index].length;
    }

    // ── Table / RNG ─────────────────────────────────────────────────────────
    function currentIndex() external view returns (uint48) {
        return _writeBuffer();
    }

    function currentDayIndex() external view returns (uint24) {
        return _currentDayIndex();
    }

    function wordAt(uint48 index) external view returns (uint256) {
        return _wordAt(index);
    }

    function dailyWordAt(uint24 day) external view returns (uint256) {
        return _dailyWordAt(day);
    }

    function seedFor(uint48 index) external view returns (bytes32) {
        return _seedFor(index);
    }

    // ── Bets and battles ────────────────────────────────────────────────────
    /// @dev Compact 72-bit slip plus the derived awarded bit at 72, for codec assertions.
    function betWordOf(uint256 betId) external view returns (uint256) {
        return _loadBet(betId);
    }

    /// @dev Overwrite a stored bet word. Test-only, and the ONLY way to grade a settlement with
    ///      and without a boon on the SAME run: seats are seeded individually, so two slips are
    ///      two different runs and could never be compared.
    function setBetWord(uint256 betId, uint256 word) external {
        _storeBet(betId, word);
    }

    /// @dev The craps boon riding a slip, one-hot as stored.
    function boonMaskOf(uint256 betId) external view returns (uint256) {
        return (_loadBet(betId) >> BET_BOON_SHIFT()) & BET_BOON_MASK();
    }

    function BET_CHIPS_SHIFT() external pure returns (uint256) {
        return _BET_CHIPS_SHIFT;
    }

    function BET_CHIPS_MASK() external pure returns (uint256) {
        return _BET_CHIPS_MASK;
    }

    function BET_BOON_SHIFT() public pure returns (uint256) {
        return _BET_BOON_SHIFT;
    }

    function BET_BOON_MASK() public pure returns (uint256) {
        return _BET_BOON_MASK;
    }

    function BOON_PAYOUT_BASE_CAP() external pure returns (uint256) {
        return _BOON_PAYOUT_BASE_CAP;
    }

    /// @dev The settlement bonus itself, so the cap and the three tiers can be graded exactly
    ///      rather than inferred from a random run's payout.
    function boonBonusOf(uint256 mask, uint256 basePaid) external pure returns (uint256) {
        return _boonBonus(mask, basePaid);
    }

    function customBattleCount() external view returns (uint64) {
        return _customBattleCount;
    }

    // ── Bonus schedule ──────────────────────────────────────────────────────
    function currentBonusSlot() external view returns (uint24 day, uint256 period, uint256 slot) {
        return _currentBonusSlot();
    }

    /// @dev The table a slot shut onto, plus one — zero for a window still taking bets. The raw
    ///      field, so a fixture can tell "armed" from "not armed" without inferring it.
    function slotIndexOf(uint64 slot) external view returns (uint48) {
        return _slotIndexOf(slot);
    }

    // ── The high-roller lane ────────────────────────────────────────────────
    /// @dev What size a day's high lane runs at, from that day's own committed word. Zero while
    ///      the word has not landed.
    function highMultForDay(uint24 day) external view returns (uint256) {
        return _highMultOf(_dailyWordAt(day));
    }

    /// @dev A player's uncommitted pass credits, both lanes. Storage-internal on the contract —
    ///      the whole reader surface is — so a suite reads them back through here.
    function passCreditsOf(address player) external view returns (uint256 normal, uint256 high) {
        uint256 w = _passCreditsById[_idOf(player)];
        return (w & _PASS_MAX, (w >> _PASS_HIGH_SHIFT) & _PASS_MAX);
    }

    /// @dev Root of the ID-keyed pass word (passes, board, initialized bit).
    function passCreditsByIdSlot() external pure returns (uint256 slot) {
        assembly ("memory-safe") { slot := _passCreditsById.slot }
    }

    /// @dev Overwrite a body's pass bank. Test-only. The constructor banks `_SEED_PASSES` normal
    ///      passes to sDGNRS and the Vault, which is production state every suite inherits — so a
    ///      test whose claim is about the FLIP leg of the funding ladder says here that the bank
    ///      is empty, rather than leaving the reader to wonder which leg actually paid.
    function setPassCredits(address player, uint32 normal, uint32 high) external {
        uint32 id = _idOf(player);
        require(id != 0, "setPassCredits: no wallet ID");
        _passCreditsById[id] = (_passCreditsById[id] & ~uint256(type(uint64).max))
            | uint256(normal) | (uint256(high) << _PASS_HIGH_SHIFT);
    }

    /// @dev The deployment seed, so a suite can state the figure rather than repeat the literal.
    function SEED_PASSES() external pure returns (uint256) {
        return _SEED_PASSES;
    }

    /// @dev THE SHIPPED AWARD SPLIT, driven directly, so the deterministic formula is gradable on
    ///      each of its boundaries without staging a field whose boost lands exactly there. The
    ///      tap packs the tag the way every payout site does.
    function splitAward(bytes32 key, address player, uint8 source, uint256 gross)
        external
        returns (uint256 banked)
    {
        return _splitAward(key, _idOf(player), (uint256(source) << 248) | gross);
    }

    /// @dev The award split's denominations and cap, stated once for the suites.
    function NORMAL_PASS_VALUE() external pure returns (uint256) {
        return _NORMAL_PASS_VALUE;
    }

    function HIGH_PASS_VALUE() external pure returns (uint256) {
        return _HIGH_PASS_VALUE;
    }

    function MAX_HIGH_PASSES_PER_AWARD() external pure returns (uint256) {
        return _MAX_HIGH_PASSES_PER_AWARD;
    }

    /// @dev A day's ticket counts: the total in the low 32 bits, period zero's high count above
    ///      it. A whole-day high ticket bumps every period's counter alike; only an upgrade makes
    ///      them differ.
    function dayTicketsOf(uint24 day) external view returns (uint64) {
        uint256 t = _loadDayTickets(uint256(day) * BONUS_SLOTS_PER_DAY);
        return uint64(uint32(t)) | (uint64(uint32(t >> _DT_HIGH_SHIFT)) << 32);
    }

    /// @dev The stored ticket word, raw: total low, six per-period high counts above.
    function dayTicketsWordOf(uint24 day) external view returns (uint256) {
        return _loadDayTickets(uint256(day) * BONUS_SLOTS_PER_DAY);
    }

    /// @dev One period's high-ticket count.
    function dayHighTicketsOf(uint24 day, uint256 period) external view returns (uint256) {
        return (_loadDayTickets(uint256(day) * BONUS_SLOTS_PER_DAY) >> (_DT_HIGH_SHIFT * (period + 1)))
            & _MASK32;
    }

    /// @dev The day state: `DAY_SEATED()` for any claim, zero for none. The stored value is the
    ///      seat number; `daySeatNumberOf` reads it raw.
    function dayStateOf(uint24 day, address player) external view returns (uint256) {
        // `_daySlotOf` is private on the contract; the derivation is one multiply, so the view
        // restates it rather than asking for a visibility change on production code.
        return _loadDaySeat(uint256(day) * BONUS_SLOTS_PER_DAY, _idOf(player)) == 0 ? 0 : 1;
    }

    /// @dev The holder's day-ticket seat number, or zero — the raw stored value.
    function daySeatNumberOf(uint24 day, address player) external view returns (uint256) {
        return _loadDaySeat(uint256(day) * BONUS_SLOTS_PER_DAY, _idOf(player)) & _MASK32;
    }

    function daySeatNumberOfId(uint24 day, uint32 playerId) external view returns (uint256) {
        return _loadDaySeat(uint256(day) * BONUS_SLOTS_PER_DAY, playerId) & _MASK32;
    }

    function seatedIn(uint64 slot, address player) external view returns (bool) {
        uint32 id = _idOf(player);
        if (slot >= _CUSTOM_SLOT_BASE) return _bonusSeated[_slotWindow(slot).key][id];
        return _loadDaySeat(uint256(slot) & ~uint256(7), id) & (uint256(1) << (32 + (slot & 7))) != 0;
    }

    function seatedInId(uint64 slot, uint32 id) external view returns (bool) {
        if (slot >= _CUSTOM_SLOT_BASE) return _bonusSeated[_slotWindow(slot).key][id];
        return _loadDaySeat(uint256(slot) & ~uint256(7), id) & (uint256(1) << (32 + (slot & 7))) != 0;
    }

    function windowReservedOf(uint64 slot) external view returns (uint256 count, uint256 high) {
        bytes32 key = bytes32(uint256(slot));
        return (_loadBattle(key) & _MASK32, uint32(_loadHighField(key)));
    }

    function DAY_SEATED() external pure returns (uint256) {
        return 1;
    }

    /// @dev Whether the day-lane seat `player` holds on `day` is a HIGH one. The lane lives on the
    ///      ticket itself rather than in the day state, so it is read off the bet the day holds.
    ///      Bit 65 is period zero's flag, which every whole-day high ticket sets.
    function daySeatIsHigh(uint24 day, address player) external view returns (bool) {
        uint256 daySlot = uint256(day) * BONUS_SLOTS_PER_DAY;
        uint64 n = uint32(_loadDayTickets(daySlot));
        uint32 id = _idOf(player);
        for (uint64 i = 1; i <= n; ++i) {
            uint256 w = _loadBet((daySlot << 64) | i);
            if (id != 0 && uint32(w) == id) return w & _BET_HIGH_BIT != 0;
        }
        return false;
    }

    /// @dev The six per-period high flags of `player`'s day ticket, bit `p` for period `p`.
    function daySeatHighMaskOf(uint24 day, address player) external view returns (uint256) {
        uint256 daySlot = uint256(day) * BONUS_SLOTS_PER_DAY;
        uint256 seat = _loadDaySeat(daySlot, _idOf(player));
        if (seat == 0) return 0;
        return (_loadBet((daySlot << 64) | seat) >> _BET_HIGH_SHIFT)
            & (_BET_DAYHIGH_MASK >> _BET_HIGH_SHIFT);
    }

    function NORMAL_FUTURE_DAY_PRICE() external pure returns (uint256) {
        return _NORMAL_FUTURE_DAY_PRICE;
    }

    function HIGH_FUTURE_DAY_PRICE() external pure returns (uint256) {
        return _HIGH_FUTURE_DAY_PRICE;
    }

    /// @dev The offset that puts every routine close on a round clock time.
    function BONUS_CLOCK_ALIGN() external pure returns (uint256) {
        return 3 minutes;
    }

    /// @dev How far ahead of the day's turnover the last window shuts.
    function EVENT_LEAD() external pure returns (uint256) {
        return 20 minutes;
    }

    function highMultOfWord(uint256 word) external pure returns (uint256) {
        return _highMultOf(word);
    }

    /// @dev The whole sideboard, decoded. `bankrollRider` is true for the one-seat lane that
    ///      settled on its own run; `done` covers both that and a claimed competitive lane.
    function highFieldOf(bytes32 key)
        external
        view
        returns (uint32 entrants, uint256 best, uint64 winnerSeat, bool bankrollRider, bool done)
    {
        uint256 f = _loadHighField(key);
        entrants = uint32(f);
        best = (f >> _HF_SCORE_SHIFT) & _SC_BEST_MASK;
        winnerSeat = uint64((f >> _HF_WINNER_SHIFT) & _MASK32);
        bankrollRider = entrants == 1;
        done = f & _HF_DONE_BIT != 0;
    }

    function highStakedOf(uint24 day) external view returns (uint256) {
        return _loadDayStaked(day) >> _DAY_HIGH_SHIFT;
    }

    function highBudgetOf(uint24 day) external view returns (uint256) {
        return (_loadBudget(day) >> 112) & _BUDGET_MASK;
    }

    function drawBudgetsFor(uint24 day) external view returns (uint256 mainBudget, uint256 highBudget) {
        return _drawBudgets(day);
    }

    /// @dev THE SPLIT, restated. `_drawBudgets` returns the RAW main allocation; this is the one
    ///      helper that turns it into the ladder half the windows share and the half banked in the
    ///      progressive, and the suite grades both through it rather than re-deriving `/ 2`.
    function splitMainBudget(uint256 rawMain) external pure returns (uint256 ladder, uint256 progressive) {
        return _splitMainBudget(rawMain);
    }

    /// @dev The ladder half a day would open on, before it opens — what `boostBudgetOf` will hold.
    function ladderBudgetFor(uint24 day) external view returns (uint256 ladder) {
        (uint256 m,) = _drawBudgets(day);
        (ladder,) = _splitMainBudget(m);
    }

    /// @dev Store the budget word `day` would open on without opening it, so a sweep over many
    ///      days or words can read each window's share.
    function storeDrawnBudget(uint24 day) external {
        (uint256 m, uint256 h) = _drawBudgets(day);
        (uint256 ladder,) = _splitMainBudget(m);
        _storeBudget(day, ladder | (h << 112) | (_routineWeight(_dailyWordAt(day)) << _BUDGET_W_SHIFT));
    }

    /// @dev What a day would bank in the progressive when it opens.
    function progressiveContributionFor(uint24 day) external view returns (uint256 contribution) {
        (uint256 m,) = _drawBudgets(day);
        (, contribution) = _splitMainBudget(m);
    }

    /// @dev The scheduled format's HIGH-POINT cutoffs, as inclusive multiples of the run's own
    ///      starting bankroll — exactly the pair `_payProgressive` applies.
    function progressiveThresholds() external pure returns (uint256 common, uint256 rare) {
        return (_PROG_COMMON, _PROG_RARE);
    }

    /// @dev The composite a scheduled goal folds, built through the shipped comparator: the goal
    ///      flag, the high point in whole FLIP and the ending bankroll.
    function goalScore(uint256 peakFlip, uint256 endFlip) public pure returns (uint256) {
        Settlement memory s;
        s.stop = Craps.SlipStop.Goal;
        s.peak = peakFlip;
        s.won = endFlip;
        return _compositeOf(s);
    }

    /// @dev The escalator itself, so its boundaries and its ceiling are pinned on the shipped
    ///      function rather than on a run that happens to reach them.
    function escOf(uint256 hand) external pure returns (uint256) {
        return _escOf(hand);
    }

    /// @dev The whole settlement of a bet, high point included — what the paying path computes.
    function settlementOf(uint256 betId) external view returns (Settlement memory) {
        uint256 header = _loadBet(betId);
        uint256 slot = betId >> 64;
        return _fullSettlementOf(betId, header, _slotWindow(slot), _wordAt(_indexOf(slot)));
    }

    /// @dev `_settlementOf` with every engine word. The table reads only the payment, scaled
    ///      bankroll, rank and hottest hand; suites also grade the high point, hands and stop.
    function _fullSettlementOf(uint256 betId, uint256 header, Window memory w, uint256 word)
        internal view returns (Settlement memory s)
    {
        Craps.SlipResult memory r = ICrapsEngine(ContractAddresses.CRAPS_ENGINE).settleBattle(
            betId, header, w.played / 10, w.bankroll, w.goal, w.bound, (uint256(w.entrants) << 64) | w.seat, word);
        assembly ("memory-safe") { s := r }
    }

    /// @dev The table index a slip settles on, whichever way it was bound. Test-side: the
    ///      production contract has no reader for it since the preview moved here.
    function _indexOf(uint256 slot) internal view returns (uint48 index) {
        index = _slotIndexOf(slot);
        if (index == 0) revert RngNotReady();
        unchecked {
            index -= 1;
        }
    }

    /// @notice What `betId` would settle to, if its table has rolled.
    /// @dev Test helper mirroring `_resolve`'s arithmetic: the production contract ships no such
    ///      view. It returns the GROSS figure: for a sole high roller that is the value before
    ///      settlement banks day passes out of the lane's protocol share (`_splitAward`), so the
    ///      suite compares it against the pre-conversion total, not against what lands liquid.
    function previewSettlement(uint256 betId) external view returns (uint256 won, uint256 paid) {
        uint256 header = _loadBet(betId);
        if (uint32(header) == 0) revert NoSuchBet();
        // Through `_indexOf`, so a slip previews on the table its slot actually shut onto.
        uint256 word = _wordAt(_indexOf(betId >> 64));
        if (word == 0) revert RngNotReady();
        Window memory w = _slotWindow(betId >> 64);
        Settlement memory s = _settlementOf(betId, header, w, word, 0);
        // The same scaling a settlement applies, and in the same place: after the rounding.
        unchecked {
            uint256 scale = header & _BET_HIGH_BIT != 0 ? w.highMult : 1;
            won = s.won * scale;
            paid = s.paid * scale;
            // `paid` is still the bare scaled payment here, so it doubles as the boon base.
            paid += _boonBonus((header >> _BET_BOON_SHIFT) & _BET_BOON_MASK, paid);
            // A SOLE high roller's extra bounties and its lane's boost ride this same run, so a
            // preview that left them out would under-quote the one seat they belong to. A
            // CONTESTED lane is paid to one of its seats when the field finishes, not returned by
            // a run, so it is no part of what this quotes.
            if (header & _BET_HIGH_BIT != 0 && uint32(_loadHighField(w.key)) == 1) {
                uint256 lane = _laneBoost(w, word);
                paid += _ride(s.paid, (scale - 1) * w.stakeUnits * _BATTLE_STAKE_UNIT + lane, w.bankroll);
            }
        }
    }

    function PROG_ROUTINE_COMMON_BPS() external pure returns (uint256) {
        return _PROG_ROUTINE_COMMON_BPS;
    }

    function PROG_ROUTINE_RARE_BPS() external pure returns (uint256) {
        return _PROG_ROUTINE_COMMON_BPS << _PROG_RARE_DOUBLINGS;
    }

    /// @dev The exact share the contract takes of a pool at a rung, so a suite states the rung it
    ///      expects rather than restating the floor arithmetic beside it.
    function poolShareOf(uint256 pool, uint256 bps) external pure returns (uint256) {
        return _jackpotPoolShare(pool, bps);
    }

    /// @dev The progressive award for a finalized scheduled winner, driven directly.
    function payProgressiveAt(bytes32 key, address winner, uint256 peakFlip, uint256 score) external {
        Window memory w;
        w.key = key;
        _payProgressive(w, peakFlip, score, 0, _idOf(winner));
    }

    /// @dev The composite's money component, clamp included.
    function wonComponentOf(uint256 won) external pure returns (uint256) {
        return _wonComponent(won);
    }

    /// @dev How far a slot's field has settled. Production has no such reader (mineFlip's craps stages
    ///      report their own progress); the suites grade batches by it.
    function bonusCursorOf(uint64 slot) external view returns (uint64) {
        return _bonusCursorOf(slot);
    }

    /// @dev The scheduled cursor, raw. Zero until the first day opens.
    function minerSlot() external view returns (uint64) {
        return _minerSlot;
    }

    /// @dev Write straight into the pool, so a fixture can put a known balance on the table
    ///      without opening thirty days to accumulate one.
    function seedProgressive(uint256 amount) external {
        _progressive = amount;
    }

    /// @dev EXACTLY `n` SEATS, whatever they cost. Each call passes all remaining gas and a
    ///      one-seat limit, so the limit alone ends it and the count is exact while seats remain.
    function resolveSeats(uint64 slot, uint64 n) external {
        for (uint64 i = 0; i < n; ++i) {
            _resolveSlotRange(slot, gasleft(), 1);
        }
    }

    /// @dev Test-only settle door. Production settles every armed slot only through mineFlip's
    ///      craps read stage, which walks the read cohort in order and hands each field to
    ///      `resolveRngSlot` under the same admission rule as below. Fixtures that need one
    ///      specific field settled without walking the cohort call this instead.
    function settleGas(uint64 slot, uint256 allowance) external returns (MineFlipGas.Result memory) {
        return _settleField(slot, allowance);
    }

    function settleSlot(uint64 slot) external {
        _settleField(slot, gasleft());
    }

    function _settleField(uint64 slot, uint256 allowance) private returns (MineFlipGas.Result memory result) {
        if (allowance == 0) return result;
        MineFlipGas.Meter memory meter = MineFlipGas.start(allowance);
        if (!MineFlipGas.canRun(meter, _SEAT_GAS_MAX, _SETTLE_TAIL_GAS + _CREDIT_GAS_MAX + _WORK_TAIL_GAS)) return result;
        result = this.resolveRngSlot_g1079(slot, MineFlipGas.child(meter, _WORK_TAIL_GAS + 30_000));
        MineFlipGas.finish(meter);
    }

    /// @dev The window's or battle's entry has not ended yet, so there is nothing to shut.
    error BonusStillRunning();

    /// @dev Test-only: arm one ended custom battle by itself. Production arms it with the next
    ///      scheduled window to close, inside the same maintenance step.
    function closeBattle(uint64 slot) external returns (uint48 index) {
        uint256 c = _customBattle[slot];
        if (c == 0) revert NoSuchBattle();
        if (block.timestamp < ((c >> _CB_CLOSE_SHIFT) & _CB_CLOSE_MASK)) revert BonusStillRunning();
        if (_slotIndexOf(slot) != 0) revert BonusPeriodSpent();
        bytes32 key = _rngBattleKey(slot);
        if (_loadBattle(key) == 0) revert BonusPeriodSpent();
        index = _writeBuffer();
        _setSlotIndex(slot, index + 1);
        IReadCohortLifecycle(address(this)).registerRngSlot_g709(index, slot, key);
        emit CrapsBonusArmed(key, uint48(slot), index);
    }

    /// @dev Test-only arm door, so the suite can shut and bind one chosen window directly.
    ///      Production arms scheduled windows only in order, through the maintenance cursor
    ///      mineFlip drives.
    function armWindow(uint64 slot) external returns (uint48 index) {
        if (_isJackpotSlot(slot)) revert BonusStillRunning();
        (,, uint256 open) = _currentBonusSlot();
        if (slot >= open) revert BonusStillRunning();
        if (_slotIndexOf(slot) != 0) revert BonusPeriodSpent();
        Window memory w = _slotWindow(slot);
        if (_loadBattle(w.key) == 0) revert BonusPeriodSpent();
        if (_loadBudget(uint24(slot / _BONUS_SLOTS_PER_DAY)) == 0) revert BonusPeriodSpent();
        index = _armSlot(slot, w);
    }

    function _armSlot(uint64 slot, Window memory w) internal returns (uint48 index) {
        unchecked {
            index = _writeBuffer();
            _setSlotIndex(slot, index + 1);
            // The day field joins the window HERE rather than at the ticket sale, so selling a day
            // ticket never touches six scoreboards. Both counts are already frozen — tickets
            // stop when the day's first window stops taking bets, and THIS period's high count
            // stops moving at this window's own entry close, before anything can be shut.
            // One read carries all the counts; the window folds in the total and the high count
            // that belongs to its own period — counter `p + 1` of the word, which is
            // `slot % _BONUS_SLOTS_PER_DAY` exactly. A custom battle is not on the day clock and
            // carries no day field at all.
            if (slot < _CUSTOM_SLOT_BASE) {
                uint256 tickets = _loadDayTickets(uint256(slot) & ~uint256(7));
                if (uint32(tickets) != 0) _storeBattle(w.key, _loadBattle(w.key) + (uint32(tickets)));
                uint256 dayHigh = (tickets >> (_DT_HIGH_SHIFT * (uint256(slot) % _BONUS_SLOTS_PER_DAY))) & _MASK32;
                if (dayHigh != 0) _storeHighField(w.key, _loadHighField(w.key) + (dayHigh));
            }
        }
        // The shut window joins the write buffer's RNG round like any other consumer: the next
        // request, daily or mid-day, settles it. Its pending bit counts as work for that request.
        IReadCohortLifecycle(address(this)).registerRngSlot_g709(index, slot, w.key);
        emit CrapsBonusArmed(w.key, uint48(slot), index);
    }

    /// @dev The day's 4:2:1 routine denominator, and a window's tier draw.
    function routineWeightOf(uint256 word) external pure returns (uint256) {
        return _routineWeight(word);
    }

    function tierPickAt(uint256 word, uint256 period) external pure returns (uint256) {
        return _tierPick(word, period);
    }

    function boostWeightOf(uint24 day) external view returns (uint256) {
        return _loadBudget(day) >> _BUDGET_W_SHIFT;
    }

    function highBoostUnitsOf(uint64 slot, uint256 word) external view returns (uint256) {
        return _highBoostUnits(_slotWindow(slot), word);
    }

    function boostBaseOf(uint64 slot) external view returns (uint256) {
        return _boostBase(_slotWindow(slot));
    }

    function highBaseOf(uint64 slot) external view returns (uint256) {
        return _highBase(_slotWindow(slot));
    }

    function highMultOfSlot(uint64 slot) external view returns (uint256) {
        return _slotWindow(slot).highMult;
    }

    /// @dev The table index a slot shut onto — what a fixture needs to move the word under a
    ///      field it has already armed.
    function indexOfSlot(uint64 slot) external view returns (uint48) {
        return _indexOf(slot);
    }

    /// @dev The FLIP a seat's run pays when `slot`'s field settles, from the settlement engine
    ///      itself: the scaled run, its boon, and — for a lane's SOLE high rider — the ride on its
    ///      extra bounties and admitted lane boost. Unlike `previewSettlement` this prices a DAY
    ///      ticket too: a day ticket's own slot never shuts onto a table, so it is quoted on the
    ///      window that settles it. The harness bound is built on this figure.
    function settlementOn(uint256 betId, uint64 slot) external view returns (uint256 paid) {
        uint256 header = _loadBet(betId);
        if (uint32(header) == 0) return 0;
        uint256 word = _wordAt(_indexOf(slot));
        if (word == 0) revert RngNotReady();
        Window memory w = _slotWindow(slot);
        // A day ticket sits after the window's own seats: own count plus its day-local seat.
        if ((betId >> 64) != slot) {
            unchecked {
                uint256 dayN = uint32(_loadDayTickets((slot / _BONUS_SLOTS_PER_DAY) * _BONUS_SLOTS_PER_DAY));
                w.seat = uint64(w.entrants - dayN) + uint64(betId);
            }
        }
        Settlement memory s = _settlementOf(betId, header, w, word, 0);
        // A day ticket stores six high flags and the window's period picks its own.
        uint256 bit = _BET_HIGH_BIT;
        unchecked {
            if ((betId >> 64) != slot) bit <<= (slot % _BONUS_SLOTS_PER_DAY) - 1;
        }
        bool hi = header & bit != 0;
        unchecked {
            uint256 scale = hi ? w.highMult : 1;
            paid = s.paid * scale;
            paid += _boonBonus((header >> _BET_BOON_SHIFT) & _BET_BOON_MASK, paid);
            if (hi && uint32(_loadHighField(w.key)) == 1) {
                uint256 lane = _roundBoost(_highBoostUnits(w, word)) * _BATTLE_STAKE_UNIT;
                paid += _ride(s.paid, (scale - 1) * w.stakeUnits * _BATTLE_STAKE_UNIT + lane, w.bankroll);
            }
        }
    }

    /// @dev Where a slot's day tickets live — the day slot's bet-id base — and how many there
    ///      are. The resolve walk settles a window's own seats `1..ownN` at the slot and then the
    ///      day tickets `1..n` under this base. A custom battle carries no day field.
    function dayFieldOf(uint64 slot) external view returns (uint256 base, uint64 n) {
        if (slot >= _CUSTOM_SLOT_BASE) return (0, 0);
        unchecked {
            uint256 d = (uint256(slot) / _BONUS_SLOTS_PER_DAY) * _BONUS_SLOTS_PER_DAY;
            return (d << 64, uint32(_loadDayTickets(d)));
        }
    }

    /// @dev A slot's match key without owning a seat in it. `battleKeyOf` needs a bet, and a
    ///      fixture that only wants the scoreboard has no reason to place one.
    function keyOfSlot(uint64 slot) external view returns (bytes32) {
        return _slotWindow(slot).key;
    }

    /// @dev The ten-chip ROUND a window plays. `bonusTermsFor` quotes the SEVEN chips an entrant
    ///      POSTS, which is a different number — and the depth every format rule reads is the
    ///      bankroll against the whole round.
    function roundOf(uint64 slot) external view returns (uint256) {
        return _slotWindow(slot).played;
    }

    // ── Day action and budget ───────────────────────────────────────────────
    function dayStaked(uint24 day) external view returns (uint256) {
        return (_loadDayStaked(day) & _BUDGET_MASK);
    }

    /// @dev The engine's own shooter-boost primitives, restated so the suite can grade the
    ///      schedule without duplicating the production table.
    function shooterBoostTerms(uint256 placed) external pure returns (uint256) {
        return _shooterBoostTerms(placed);
    }

    function survived(bytes32 seed, uint256 n, address player) external pure returns (bool) {
        return _survived(seed, n, uint256(uint160(player)));
    }

    function boostBudgetOf(uint24 day) external view returns (uint256) {
        return _loadBudget(day) & _BUDGET_MASK;
    }

    // ── Decoded readers ─────────────────────────────────────────────────────
    /// @notice A placed bet slip, decoded — what `betOf` returns. Its logical ID is
    ///         `(slot << 64) | seat`; scheduled records become unavailable after bank reuse.
    /// @param player        Who staked it: the account key of the stored owner wallet ID.
    /// @param playerId      The owner's wallet ID as the bet word stores it (bits 0-31).
    /// @param slot          The battle this slip sits in. Its terms — bankroll, target,
    ///                      bounty — are the SLOT's; read them with `customBattleOf` or
    ///                      `bonusTermsFor`.
    /// @param seat          This entrant's place in its field, 1-based — the low half of its id.
    /// @param settled       Whether it has been resolved, read off the slot's resolve cursor.
    /// @param battleClaimed Whether this slip's battle has paid. A battle pays the instant its
    ///                      last seat scores, so this is simply whether the field finished.
    /// @param chips         The ten leg counts as one thirty-bit word, three bits each — the nine
    ///                      light legs at bits 0..26 and the dark side at 27..29. Zero is a blank
    ///                      ticket; the draw places all ten chips.
    /// @dev The header is created at placement. Its chip slice may change through `amendSlip`
    ///      before close; settlement never writes the bet, and the slot's cursor carries its
    ///      settled mark.
    struct Bet {
        address player;
        uint32 playerId;
        uint64 slot;
        uint64 seat;
        bool settled;
        bool battleClaimed;
        uint256 chips;
    }

    /// @notice One battle's scoreboard, decoded — what `battleOf` returns.
    /// @param entrants     Slips entered (and still in) the battle.
    /// @param resolved     Entrants whose runs have settled.
    /// @param winnerId     The winning seat within this slot; combine it with the slot for the bet id.
    /// @param finalized    Every entrant resolved: the scoreboard is the verdict.
    /// @param winningStop  The winning outcome class, meaningful once finalized.
    /// @param winningHands The winning hand count — meaningful once finalized, and only where the
    ///                     composite encodes it: a BUST, whose primary leads with its shooter
    ///                     count. A goal ranks on its high point alone and reports zero here.
    /// @param winningPeak  The winner's HIGH POINT in whole FLIP, once finalized.
    /// @param winningEnd   The winner's raw ENDING bankroll in whole FLIP, once finalized — what
    ///                     it was actually paid on, which a goal's peak may sit well above.
    /// @dev The high point AS A MULTIPLE is not restated here: a battle key is a hash, so this
    ///      reader cannot recover the starting bankroll to divide by. `CrapsBattleFinalized`
    ///      carries `winningScoreBps` for exactly that reason, and a caller holding the window's
    ///      terms divides `winningPeak` by them.
    /// @param battleStake  One entrant's stake (wei).
    /// @param seed         FLIP donated onto this battle by third parties (wei), via `donate`;
    ///                     zero if nobody has. Never the protocol's own boost — a window's boost
    ///                     is drawn from the word that settles it (`_boostUnits`).
    ///                     Every field that forms pays it out — there is no head count below
    ///                     which it falls back out of the pot.
    /// @param pot          `battleStake x entrants`, plus banked seed (wei). A tier boost is drawn
    ///                     from the word that settles the field and is therefore not included here.
    struct Battle {
        uint64 entrants;
        uint64 resolved;
        uint64 winnerId;
        bool finalized;
        Craps.SlipStop winningStop;
        uint16 winningHands;
        uint256 winningPeak;
        uint256 winningEnd;
        uint256 battleStake;
        uint256 seed;
        uint256 pot;
    }

    /// @dev Whether a bet has settled. No slip carries a settled bit — its slot's cursor marks the
    ///      whole field at once, and an id's low half is its place in that field.
    function _settledOf(uint256 betId) internal view returns (bool) {
        uint256 slot = betId >> 64;
        uint256 ordinal = uint64(betId);
        if (_loadBet(betId) >> _AWARD_UNITS_SHIFT != 0) {
            (, uint64 dayN) = _dayField(slot);
            ordinal += dayN;
        }
        return ordinal <= _bonusCursorOf(slot);
    }

    /// @notice The custom battle at `slot`: its match key, the table it shut onto (zero until it
    ///         does), and its packed definition. `terms` is handed back whole rather than spread
    ///         into eight returns — the layout is fixed by `CrapsBattleCreated` and a client
    ///         decodes it for nothing, where eight returns cost real code on a table with none
    ///         to spare.
    function customBattleOf(uint64 slot) external view returns (bytes32 battleKey, uint48 index, uint256 terms) {
        (Window memory w, uint256 c) = _customTerms(slot);
        uint48 stored = _slotIndexOf(slot);
        unchecked {
            if (stored != 0) index = stored - 1;
        }
        return (w.key, index, c);
    }

    /// @notice One of today's windows as it stands: its battle, the table it settled on (zero
    ///         until it shuts), its seed, and whether it is still taking entries.
    function bonusWindowOf(uint256 period)
        external
        view
        returns (bytes32 battleKey, uint48 index, uint256 seed, bool joinable)
    {
        (uint24 today,, uint256 slot) = _currentBonusSlot();
        if (period >= _BONUS_PERIODS_PER_DAY) return (bytes32(0), 0, 0, false);
        Window memory w = _windowTerms(today, period);
        battleKey = w.key;
        uint256 target = w.bound;
        uint48 stored = _slotIndexOf(target);
        if (stored != 0) index = stored - 1;
        uint256 g = _loadBattle(w.key);
        // The MOST this window can pay on top of the stakes, plus whatever has been donated onto
        // it. The rung itself is the settling table's, so the drawn figure exists only once its
        // word lands; `bonusBoostBand` is the spread it is drawn from.
        seed = _boostBase(w) * _BOOST_MAX_MULT + ((g >> _BG_SEED_SHIFT) & _BG_SEED_MASK) * _BATTLE_STAKE_UNIT;
        joinable = g != 0 && stored == 0 && target >= slot;
    }

    /// @notice What a bonus window's boost can be, in wei: its worst rung, its MEAN, and its
    ///         ceiling. Every window is a lottery — the rung comes off the word that SETTLES the
    ///         table, which does not exist while the field is forming — so this is the whole of
    ///         what is knowable at entry.
    /// @dev `mid` is the ladder's mean and therefore this window's share of the day's budget
    ///      exactly — the day's ladder budget split across the five routine windows by tier
    ///      (`_windowShare`), the jackpot window taking none — which is what makes a day's budget an EXPECTATION rather
    ///      than a cap: the realised total can land far above it or far below.
    function bonusBoostBand(uint24 day, uint256 period)
        external
        view
        returns (uint256 low, uint256 mid, uint256 high)
    {
        if (_dailyWordAt(day) == 0 || period >= _BONUS_PERIODS_PER_DAY) return (0, 0, 0);
        Window memory w = _windowTerms(day, period);
        unchecked {
            uint256 base = _boostBase(w);
            // The bottom rung is a quarter of the base, so an unlucky window is never nothing —
            // it is simply the smallest thing the schedule pays.
            low = base / 4;
            mid = base;
            high = base * _BOOST_MAX_MULT;
        }
    }

    /// @notice Whether today's windows have been opened yet, and when the next day's can be.
    function bonusDayOf() external view returns (uint24 openedDay, bool openableNow) {
        uint256 latch = _bonus;
        uint24 today = _currentDayIndex();
        unchecked {
            if (latch != 0) openedDay = uint24(latch - 1);
        }
        openableNow = latch < uint256(today) + 1 && _dailyWordAt(today) != 0;
    }

    /// @dev A stored composite back into what it says. `hands` is recoverable for a BUST, whose
    ///      primary leads with its shooter count, and reads zero for a goal, whose primary is its
    ///      high point alone. A bust's high point ranks it against other busts but DECODES AS
    ///      ZERO: the progressive, the record and the finalization log read a high point only
    ///      for a goal, whatever a bust once held.
    function _decodeBest(uint256 best)
        internal
        pure
        returns (Craps.SlipStop stop, uint256 hands, uint256 peakFlip, uint256 endFlip)
    {
        unchecked {
            uint256 primary = (best >> _SC_PRIMARY_SHIFT) & _SC_PRIMARY_MASK;
            endFlip = (best >> _SC_WON_SHIFT) & _SC_WON_MASK;
            if (best & _SC_GOAL_BIT == 0) {
                return (Craps.SlipStop.Bust, primary >> _SC_BUST_HANDS_SHIFT, 0, endFlip);
            }
            return (Craps.SlipStop.Goal, 0, primary, endFlip);
        }
    }

    function _boostUnits(Window memory w, uint256 word) internal view returns (uint256) {
        unchecked {
            // Multiplied in WEI and only then cut to granules. Flooring the base first would
            // round a small window's whole boost away — a thin day funds well under one granule
            // per window, and it is the top rungs that make such a window pay at all.
            return (_boostBase(w) * _boostMult(word, w.bound)) / (4 * _BATTLE_STAKE_UNIT);
        }
    }

    /// @dev The progressive award for a finalized scheduled winner, through the test-only
    ///      self-call inherited from JackpotBattleViews.
    function _payProgressive(Window memory w, uint256 peakFlip, uint256 score, uint256 winnerId, uint256 winnerWord) internal {
        this.payProgressive(w, peakFlip, score, winnerId, winnerWord);
    }

    function betOf(uint256 betId) external view returns (Bet memory bet) {
        uint256 header = _loadBet(betId);
        bet.playerId = uint32(header);
        bet.player = _ownerOfId(bet.playerId);
        bet.slot = uint64(betId >> 64);
        bet.seat = uint64(betId);
        bet.settled = _settledOf(betId);
        uint256 slot = betId >> 64;
        // A DAY TICKET holds no battle of its own — it plays all six of its day's, and the
        // reserved slot it lives at names no window — so there is no single field whose finish
        // this could report and it stays false. Read those six through their own slots.
        if (slot >= _CUSTOM_SLOT_BASE || slot % _BONUS_SLOTS_PER_DAY != 0) {
            uint256 board = _loadBattle(_slotWindow(slot).key);
            uint256 field = board & _MASK32;
            bet.battleClaimed = field != 0 && ((board >> _BG_RESOLVED_SHIFT) & _MASK32) == field;
        }
        bet.chips = (header >> _BET_CHIPS_SHIFT) & _BET_CHIPS_MASK;
    }

    /// @notice The battle a bet is entered in — its slot's, since that is the only battle a slip
    ///         at that slot can be in.
    function battleKeyOf(uint256 betId) external view returns (bytes32) {
        if (uint32(_loadBet(betId)) == 0) revert NoSuchBet();
        return _slotWindow(betId >> 64).key;
    }

    /// @notice One battle's scoreboard, decoded. The winning stop and hand count mean something
    ///         once `finalized`.
    function battleOf(bytes32 key) external view returns (Battle memory info) {
        uint256 g = _loadBattle(key);
        info.entrants = uint32(g);
        info.resolved = uint32(g >> _BG_RESOLVED_SHIFT);
        info.winnerId = uint64(uint32(g >> _BG_WINNER_SHIFT));
        info.finalized = info.entrants != 0 && info.resolved == info.entrants;
        info.battleStake = ((g >> _BG_STAKE_SHIFT) & _BSTAKE_MAX) * _BATTLE_STAKE_UNIT;
        // DONATIONS ONLY. A window's own seed is a function of the day's word, and a key is a
        // hash — there is no day to recover here — so read the full figure from `bonusWindowOf`,
        // which takes the period.
        info.seed = ((g >> _BG_SEED_SHIFT) & _BG_SEED_MASK) * _BATTLE_STAKE_UNIT;
        info.pot = info.battleStake * info.entrants + info.seed;
        if (info.finalized) {
            (Craps.SlipStop stop, uint256 hands, uint256 peakFlip, uint256 endFlip) =
                _decodeBest((g >> _BG_BEST_SHIFT) & _SC_BEST_MASK);
            info.winningStop = stop;
            info.winningHands = uint16(hands);
            info.winningPeak = peakFlip;
            info.winningEnd = endFlip;
        }
    }

    /// @notice The terms a bonus battle armed in `period` of `day` carries — derivable from the
    ///         day's word alone, so a front end can publish the whole day's timetable the moment
    ///         that word lands, including windows nobody has armed yet. Zero bankroll means that
    ///         day has no word and nothing is scheduled.
    function bonusTermsFor(uint24 day, uint256 period)
        external
        view
        returns (
            uint128 bankroll,
            uint128 goal,
            uint256 boardStake,
            uint256 battleStake,
            uint256 boostQuote
        )
    {
        if (_dailyWordAt(day) == 0 || period >= _BONUS_PERIODS_PER_DAY) {
            return (0, 0, 0, 0, 0);
        }
        Window memory w = _windowTerms(day, period);
        (bankroll, goal, boardStake) = (w.bankroll, w.goal, w.postedStake);
        battleStake = w.stakeUnits * _BATTLE_STAKE_UNIT;
        // The MOST this window can put up on top of the stakes, before any donation adds to it.
        // Every window is a lottery, so a ceiling is the honest single number; `bonusBoostBand`
        // gives the spread.
        boostQuote = _boostBase(w) * _BOOST_MAX_MULT;
    }
    function preferredBoardOf(uint32 walletId) external view returns (uint32 chips) {
        (chips,) = CrapsPreferenceLib.decode(_passCreditsById[walletId]);
    }
    function progressivePool() external view returns (uint256) {
        return _progressive;
    }
}

/// @dev Adds the settlement of a bet at a named window, for harnesses that grade day tickets.
contract CrapsFieldViews is CrapsViews {
    /// @dev The same settlement, for a slip whose id does NOT name the window it plays. A day
    ///      ticket sits in all six, so the terms and the word are the WINDOW's, not the id's —
    ///      the very pair settlement hands `_resolve` for a seat in the day tail.
    function settlementIn(uint256 betId, uint64 slot) external view returns (Settlement memory) {
        Window memory w = _slotWindow(slot);
        (uint256 dayBase, uint64 dayN) = _dayField(slot);
        uint64 ownN = uint64(w.entrants) - dayN - uint64(w.drawn);
        uint64 local = uint64(betId);
        w.seat = betId >> 64 == slot ? (local <= ownN ? local : local + dayN) : ownN + local;
        require(betId >> 64 == slot || (betId & ~uint256(type(uint64).max)) == dayBase, "preview field");
        return _fullSettlementOf(betId, _loadBet(betId), w, _slotWord(slot, _gameState()));
    }
}
