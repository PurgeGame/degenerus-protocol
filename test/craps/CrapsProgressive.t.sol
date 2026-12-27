// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {CrapsViews, CrapsFieldViews} from "./CrapsViews.sol";
import {Vm} from "forge-std/Vm.sol";
import {Craps} from "../../contracts/Craps.sol";
import {CrapsBattle, IReadCohortLifecycle} from "../../contracts/CrapsBattle.sol";
import {CrapsPins} from "./CrapsPins.sol";
import {_countSig} from "../helpers/LogHelpers.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";

/// @dev Taps for the progressive alone. Every one of them drives a SHIPPED internal — the fold
///      that stores a winner's composite and the award branch a finalization runs.
contract ProgHarness is CrapsFieldViews {

    function bookDay(uint24 day, uint256 staked) external {
        _bookDay(day, staked, 0);
    }

    function bookHighDay(uint24 day, uint256 staked) external {
        _bookDay(day, staked, staked);
    }

    /// @dev The shipped fold. Production reaches it once per settled seat; a suite reaches it
    ///      directly so the scoreboard's packing can be graded without running a field through
    ///      the engine to produce one particular high point. `slot` is the field the fold
    ///      registers and, once it completes it, pays.
    function scoreAt(bytes32 key, uint256 score, uint64 seat, uint256 stakeUnits, uint64 slot) external {
        Window memory w;
        w.key = key;
        w.stakeUnits = stakeUnits;
        w.bound = uint48(slot);
        // A REAL SCHEDULED SHAPE, because the fold pays the field the moment it completes it —
        // 3,000 FLIP two and a half rounds deep chasing 5x.
        w.bankroll = 3000;
        w.goal = 15_000;
        w.played = 1200;
        // This fold-only fixture bypasses armWindow. Enroll its real field before
        // its first score so finalization has the same obligation as an armed field.
        if (uint32(_loadBattle(key) >> _BG_RESOLVED_SHIFT) == 0 && uint32(_loadBattle(key)) != 0) {
            _setSlotIndex(w.bound, 1);
            IReadCohortLifecycle(address(this)).registerRngSlot_g709(0, w.bound, key);
        }
        _scoreBattle(w, score, seat, 0);
    }

    /// @dev The composite a BUST folds: shooters completed, whether it kept anything, its high
    ///      point, then the remainder. The high point is pinned high here so it never separates
    ///      two of these: the tests that use this compare on shooters and remainder.
    function bustScore(uint256 hands, uint256 endFlip, uint256 standing) external pure returns (uint256) {
        Settlement memory s;
        s.stop = Craps.SlipStop.Bust;
        s.handsPlayed = hands;
        s.won = endFlip;
        s.peak = 1e30; // saturates the bust's high-point bits, identical across these scores
        return _compositeOf(s);
    }

    /// @dev THE AWARD BRANCH, on a synthesized result: the shipped comparator builds the
    ///      composite, production's decoder reads the high point back out of it, and the shipped
    ///      award reads that high point. A bust decodes to a zero high point, so it clears no
    ///      cutoff.
    function awardAt(
        uint64 slot,
        uint256 bankrollFlip,
        bool goal,
        uint256 peakFlip,
        uint256 standing,
        address winner
    ) external returns (uint256 credited) {
        Window memory w;
        w.key = keccak256(abi.encode("prog", slot, bankrollFlip, peakFlip, standing));

        Settlement memory st;
        st.stop = goal ? Craps.SlipStop.Goal : Craps.SlipStop.Bust;
        st.peak = peakFlip;
        st.handsPlayed = 7;
        (, uint256 peak,) = _jackpotDecodeBest(_compositeOf(st));

        uint256 before = _progressive;
        uint256 winnerWord = uint256(_idOf(winner)) | (standing << _BET_SCORE_SHIFT);
        _payProgressive(w, peak, (peak * BPS_DENOMINATOR) / bankrollFlip, (uint256(slot) << 64) | 1, winnerWord);
        credited = before - _progressive;
    }

    /// @dev A raw writer for the scoreboard word, so a fixture can stand a field up at an exact
    ///      shape.
    function writeBattleWord(bytes32 key, uint256 word) external {
        _storeBattle(key, word);
    }

    function boostUnitsAt(uint64 slot) external view returns (uint256) {
        Window memory w = _slotWindow(slot);
        return _boostUnits(w, _wordAt(_indexOf(slot)));
    }

    function roundBoostFor(uint256 units) external pure returns (uint256) {
        return _roundBoost(units);
    }

    function jackpotDecodeBest(uint256 best)
        external
        pure
        returns (Craps.SlipStop stop, uint256 peakFlip, uint256 endFlip)
    {
        return _jackpotDecodeBest(best);
    }

    /// @dev Stand the board on `best`, held by `seat`, in the middle of a field's settlement.
    function writeBoardLeader(bytes32 key, uint256 best, uint64 seat) external {
        uint256 g = _loadBattle(key);
        g = (g & ~((_SC_BEST_MASK << _BG_BEST_SHIFT) | (uint256(_MASK32) << _BG_WINNER_SHIFT)))
            | (best << _BG_BEST_SHIFT) | (uint256(seat) << _BG_WINNER_SHIFT);
        _storeBattle(key, g);
    }

    function winnerRegionShift() external pure returns (uint256 winnerShift, uint256 primaryMask) {
        return (_BG_WINNER_SHIFT, _SC_PRIMARY_MASK);
    }

    function _daySlotOfPub(uint24 day) public pure returns (uint256) {
        return uint256(day) * BONUS_SLOTS_PER_DAY;
    }

    /// @dev The fractional copy a sole rider's capital comes home on, so a fixture can assert what
    ///      rode without restating the arithmetic that decides it.
    function rideOf(uint256 paid, uint256 capital, uint256 bankroll) external pure returns (uint256) {
        return _ride(paid, capital, bankroll);
    }

    /// @dev The high point the fold is currently holding, in whole FLIP.
    function leaderPeakOf(bytes32 key) external view returns (uint256) {
        return ((_loadBattle(key) >> _BG_BEST_SHIFT) >> _SC_PRIMARY_SHIFT) & _SC_PRIMARY_MASK;
    }
}

/// @title The Craps progressive
/// @notice One pool, funded by half of every opened day's main allocation and paid out to the
///         winner a scheduled field already named when that winner's HIGH POINT clears a
///         published cutoff.
contract CrapsProgressiveTest is CrapsPins {
    ProgHarness internal craps;

    uint256 internal constant PLAIN_WORD = 40 << 8;

    /// @dev The progressive award's log signature, named once. Spelled out at every site it would
    ///      wrap past the line budget and read as noise rather than as an assertion.
    bytes32 internal constant _PAID_SIG = keccak256(
        "CrapsProgressivePaid(uint256,bytes32,uint32,bool,uint16,uint256,uint256,uint256,uint256,uint256)"
    );
    uint256 internal constant PER = 1;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");

    /// @dev A scheduled slot far from any this suite opens for real, for the taps that only need
    ///      the branch to believe it is looking at a protocol window. Slots run
    ///      `day * 8 + period + 1`, so 9 is day 1 period 0 — a ROUTINE window.
    uint64 internal constant TAP_SLOT = 9;
    /// @dev The EVENT of TAP_SLOT's own day: day 1, period 5, remainder 6.
    uint64 internal constant TAP_EVENT_SLOT = 14;

    /// @dev The bankroll every award tap runs at, in whole FLIP. Its 25x common cutoff is 75,000
    ///      FLIP and its 120x rare cutoff is 360,000 — both exact.
    uint256 internal constant TAP_BANKROLL = 3000;

    function setUp() public {
        _installPins();
        game.registerWallet_g9539(alice, true);
        game.registerWallet_g9539(bob, true);
        _warpToTableGenesis();
        craps = new ProgHarness();
        _openFirstTableDay(craps, PLAIN_WORD);
    }

    function _openDay() internal {
        vm.prank(ContractAddresses.GAME);
        craps.openBonusDay();
    }

    function _keyOf(uint256 period) internal view returns (bytes32) {
        return craps.keyOfSlot(_slotAt(craps, period));
    }

    // ════════════════════════════════════════════════════════════════════════
    // A. THE SPLIT — what a day raises, and where the two halves go.
    // ════════════════════════════════════════════════════════════════════════

    /// @dev ZERO ACTION: the raw allocation is exactly the base, and it halves exactly.
    function test_aColdDayRaisesFiftyThousandAndSplitsItInHalf() public {
        vm.warp(vm.getBlockTimestamp() + 10 days);
        uint24 today = craps.currentDayIndex();
        (uint256 raw, uint256 high) = craps.drawBudgetsFor(today);
        assertEq(raw, 50_000, "a cold day did not raise 50,000 FLIP");
        assertEq(high, 0, "a cold day funded a high lane");

        (uint256 ladder, uint256 contribution) = craps.splitMainBudget(raw);
        assertEq(ladder, 25_000, "the ladder half is not 25,000 FLIP");
        assertEq(contribution, 25_000, "the progressive contribution is not 25,000 FLIP");
    }

    /// @dev THE CONSERVATION LAW, on every residue. `ladder + progressive == raw` for the odd
    ///      figure as well as the even one — the ladder is floored, so the stray wei is the
    ///      pool's, and neither half ever rounds a wei into existence.
    function test_theSplitConservesTheRawAllocationIncludingTheOddWei(uint256 raw) public view {
        raw = bound(raw, 0, type(uint128).max);
        (uint256 ladder, uint256 contribution) = craps.splitMainBudget(raw);
        assertEq(ladder + contribution, raw, "the split lost or created a wei");
        assertEq(ladder, raw / 2, "the ladder is not the floored half");
    }

    /// @dev THE RATE IS UNTOUCHED. Twelve percent across both lanes, the high lane's own component
    ///      split 2:3, and no wei of action reaching both. Only the MAIN allocation is split.
    function test_theTwelvePercentRateAndTheHighLaneAreUnchanged() public {
        vm.warp(vm.getBlockTimestamp() + 10 days);
        uint24 today = craps.currentDayIndex();
        uint256 days_ = craps.BOOST_ACTION_WINDOW_DAYS();
        uint256 base = craps.BASE_MAIN_BUDGET();
        uint256 perDay = 7_000_000;

        for (uint256 i = 1; i <= days_; ++i) craps.bookDay(today - uint24(i), perDay);
        (uint256 m, uint256 h) = craps.drawBudgetsFor(today);
        assertEq(m, base + perDay * 12 / 100, "regular action is not worth 12% to the main lane");
        assertEq(h, 0, "regular action funded the high lane");

        uint24 later = today + uint24(days_);
        for (uint256 i = 1; i <= days_; ++i) craps.bookHighDay(later - uint24(i), perDay);
        (m, h) = craps.drawBudgetsFor(later);
        assertEq(m, base + perDay * 48 / 1000, "high action is not worth 4.8% to the main lane");
        assertEq(h, perDay * 72 / 1000, "high action is not worth 7.2% to its own lane");
        assertEq((m - base) + h, perDay * 12 / 100, "the two lanes do not sum to 12% of the action");

        // AND THE HIGH BUDGET IS NEVER SPLIT. What a day banks in the high lane is the whole
        // figure `_drawBudgets` returned.
        _setDailyWord(later, PLAIN_WORD);
        vm.warp(vm.getBlockTimestamp() + uint256(days_) * 1 days);
        assertEq(craps.currentDayIndex(), later, "the fixture did not land on the funded day");
        _openDay();
        assertEq(craps.highBudgetOf(later), h, "the high budget was split or moved");
        assertEq(craps.boostBudgetOf(later), m / 2, "the ladder is not half the raw main allocation");
        assertEq(craps.progressivePool(), m - m / 2, "the pool did not take the other half");
    }

    /// @dev A DAY FUNDS THE POOL ONCE. `openBonusDay` is permissionless in effect — the advance
    ///      calls it every crank — and arming runs from any caller's mineFlip, so the guard is what
    ///      stops the pool being topped up by whoever calls the most.
    function test_aDayFundsTheProgressiveExactlyOnce() public {
        uint24 today = craps.currentDayIndex();
        _openDay();
        uint256 once = craps.progressivePool();
        assertGt(once, 0, "the day funded nothing");

        for (uint256 i = 0; i < 5; ++i) _openDay();
        assertEq(craps.progressivePool(), once, "repeated opens funded the pool again");

        // Arming every window of the day, in any order, adds nothing either.
        vm.warp(vm.getBlockTimestamp() + 1 days);
        for (uint256 p = 0; p + 1 < craps.BONUS_PERIODS_PER_DAY(); ++p) {
            craps.armWindow(uint64(uint256(today) * craps.BONUS_SLOTS_PER_DAY() + p + 1));
        }
        assertEq(craps.progressivePool(), once, "arming funded the pool");
    }

    /// @dev THE FUNDING LOG carries what an indexer needs and agrees with the day-opened log.
    function test_theFundingLogAndTheDayOpenedLogAgree() public {
        uint24 today = craps.currentDayIndex();
        (uint256 raw,) = craps.drawBudgetsFor(today);
        vm.recordLogs();
        _openDay();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bytes32 fundSig = keccak256("CrapsProgressiveFunded(uint24,uint256,uint256)");
        bytes32 openSig = keccak256("CrapsHighRollerDayOpened(uint24,uint16,uint256,uint256)");
        uint256 funded;
        uint256 laddered;
        uint256 seen;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics[0] == fundSig) {
                assertEq(uint256(logs[i].topics[1]), today, "the funding log named another day");
                (uint256 contribution, uint256 balance) = abi.decode(logs[i].data, (uint256, uint256));
                assertEq(balance, contribution, "the first day's balance is not its own contribution");
                funded = contribution;
                ++seen;
            } else if (logs[i].topics[0] == openSig) {
                (, uint256 main,) = abi.decode(logs[i].data, (uint16, uint256, uint256));
                laddered = main;
            }
        }
        assertEq(seen, 1, "a day emitted other than one funding log");
        assertEq(funded + laddered, raw, "the two logs do not reconstruct the raw allocation");
        assertEq(craps.progressivePool(), funded, "the pool disagrees with its own log");
    }

    // ════════════════════════════════════════════════════════════════════════
    // B. THE CUTOFFS — every threshold, from both sides.
    // ════════════════════════════════════════════════════════════════════════

    /// @dev THE PUBLISHED PAIR, restated as literals so the constants are graded against the
    ///      specification rather than against itself.
    function test_theScheduledFormatCarriesThePublishedCutoffs() public view {
        // In SCORE BASIS POINTS, which is how the award compares them: 10,000 is 1x.
        (uint256 c, uint256 r) = craps.progressiveThresholds();
        assertEq(c, 250_000, "the common cutoff is off the published pair");
        assertEq(r, 1_200_000, "the rare cutoff is off the published pair");
        assertGt(c, craps.SCHED_GOAL() * craps.BPS_DENOMINATOR(), "the common cutoff is not above the target");
    }

    /// @dev BOTH CUTOFFS FROM BOTH SIDES. One FLIP below a cutoff is the rung below it; the
    ///      cutoff is inclusive.
    function test_eachCutoffIsInclusiveAndOneFlipBelowItIsNot() public {
        uint256 pool = 1_000_000;
        // TAP_SLOT is a ROUTINE window, so these are the 5% and 10% rungs.
        uint256 ROUTINE_COMMON = craps.poolShareOf(pool, craps.PROG_ROUTINE_COMMON_BPS());
        uint256 ROUTINE_RARE = craps.poolShareOf(pool, craps.PROG_ROUTINE_RARE_BPS());
        (uint256 cm, uint256 rm) = craps.progressiveThresholds();
        // The cutoffs are in SCORE BASIS POINTS; the tap's own bankroll turns them into whole
        // FLIP, and every scheduled bankroll is a whole-FLIP multiple of 300 so both land
        // exactly on a whole FLIP rather than between two.
        uint256 c = (TAP_BANKROLL * cm) / craps.BPS_DENOMINATOR();
        uint256 r = (TAP_BANKROLL * rm) / craps.BPS_DENOMINATOR();
        assertEq((TAP_BANKROLL * cm) % craps.BPS_DENOMINATOR(), 0, "the common cutoff is not a whole FLIP");
        assertEq((TAP_BANKROLL * rm) % craps.BPS_DENOMINATOR(), 0, "the rare cutoff is not a whole FLIP");

        assertEq(_awardWith(pool, c - 1, 12), 0, "a high point below common paid");
        assertEq(_awardWith(pool, c, 12), ROUTINE_COMMON, "the common cutoff did not pay the common rung");
        assertEq(_awardWith(pool, r - 1, 12), ROUTINE_COMMON, "one FLIP below rare is not the common rung");
        assertEq(_awardWith(pool, r, 12), ROUTINE_RARE, "the rare cutoff did not pay the rare rung");
    }

    /// @dev RARE OVERRIDES, it does not stack. A run that clears the rare cutoff has cleared the
    ///      common one too, and takes the half ALONE.
    function test_rareOverridesCommonAndNeverPaysBoth() public {
        uint256 pool = 1_000_000;
        uint256 ROUTINE_RARE = craps.poolShareOf(pool, craps.PROG_ROUTINE_RARE_BPS());
        (uint256 c, uint256 r) = craps.progressiveThresholds();
        assertGt(r, c, "the fixture's rare cutoff is not above its common one");
        uint256 rFlip = (TAP_BANKROLL * r) / craps.BPS_DENOMINATOR();

        craps.seedProgressive(pool);
        vm.recordLogs();
        craps.awardAt(TAP_SLOT, TAP_BANKROLL, true, rFlip, 12, alice);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        uint256 awards;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics[0] != _PAID_SIG) continue;
            (bool rare, uint16 poolBps, uint256 peak, uint256 scoreBps,, uint256 paid,) =
                abi.decode(logs[i].data, (bool, uint16, uint256, uint256, uint256, uint256, uint256));
            assertTrue(rare, "the rare cutoff logged a common award");
            assertEq(poolBps, craps.PROG_ROUTINE_RARE_BPS(), "the routine rare rung is not 10%");
            assertEq(peak, rFlip, "the log restated another high point");
            assertEq(scoreBps, r, "the logged multiple is not the peak over the start");
            assertEq(paid, ROUTINE_RARE, "the rare award is not the routine rare rung");
            ++awards;
        }
        assertEq(awards, 1, "a rare result emitted other than one award");
        assertEq(craps.progressivePool(), pool - ROUTINE_RARE, "the pool paid more than the rare rung");
    }

    /// @dev A GOAL BELOW THE COMMON CUTOFF PAYS NOTHING, and a BUST PAYS NOTHING however high it
    ///      got — past the rare cutoff included. A bust's peak reaches the composite's primary
    ///      field in neither product, so the stop is a structural gate rather than a tiebreak.
    function test_aShortGoalAndAHighBustBothPayNothing() public {
        uint256 pool = 900_000;
        (uint256 c, uint256 r) = craps.progressiveThresholds();

        uint256 cFlip = (TAP_BANKROLL * c) / craps.BPS_DENOMINATOR();
        uint256 rFlip = (TAP_BANKROLL * r) / craps.BPS_DENOMINATOR();
        assertEq(_awardWith(pool, cFlip - 1, 12), 0, "a goal below the common cutoff paid");
        assertEq(_awardWith(pool, 0, 12), 0, "a goal with no high point paid");

        craps.seedProgressive(pool);
        assertEq(
            craps.awardAt(TAP_SLOT, TAP_BANKROLL, false, rFlip + TAP_BANKROLL * 500, 12, alice),
            0,
            "a bust that had been far above the rare cutoff drew on the pool"
        );
        assertEq(craps.progressivePool(), pool, "a bust moved the pool");
    }

    /// @dev A CUSTOM BATTLE IS OUTSIDE THE POOL IN BOTH DIRECTIONS: settling one neither funds it
    ///      nor draws on it, and arms no record, even when its winner's high point is past every
    ///      cutoff.
    function test_aCustomBattleNeitherFundsNorDrawsOnThePool() public {
        uint256 pool = 500_000;
        craps.seedProgressive(pool);

        uint64 slot = _openBattle(craps, 600, 2, 5, 3);
        vm.prank(alice);
        craps.enterBattle(slot, 3 | (uint32(3) << 9) | (uint32(1) << 12), 1);
        vm.prank(bob);
        craps.enterBattle(slot, 3 | (uint32(3) << 12) | (uint32(1) << 15), 1);
        _closeOn(craps, slot, 1, uint256(keccak256("custom-word")));

        // Stand the board past the rare cutoff before the last seat finalizes the field.
        bytes32 key = craps.keyOfSlot(slot);
        craps.resolveSeats(slot, 1);
        craps.writeBoardLeader(key, craps.goalScore(1_000_000_000, 1_000_000_000), 1);
        vm.recordLogs();
        craps.settleSlot(slot);

        assertTrue(craps.battleOf(key).finalized, "the custom field did not finalize");
        assertEq(craps.battleOf(key).winningPeak, 1_000_000_000, "the forced high point did not stand");
        assertEq(_countSig(vm.getRecordedLogs(), _PAID_SIG), 0, "a custom winner was paid from the pool");
        assertEq(craps.progressivePool(), pool, "settling a custom battle moved the pool");
        assertEq(coinflip.diceRunArms(), 0, "a custom field armed the dice-run record");
    }

    /// @dev SEQUENTIAL AWARDS EAT THE LIVE BALANCE. No day's contribution is reserved for a window
    ///      and no snapshot is taken: the second award is a share of what the first left.
    function test_sequentialAwardsUseTheReducedLiveBalance() public {
        craps.seedProgressive(1_000_000);
        // Both taps are ROUTINE windows: 10% of a million, then 5% of the 900,000 it left.
        assertEq(
            craps.awardAt(TAP_SLOT, TAP_BANKROLL, true, TAP_BANKROLL * 120, 12, alice),
            100_000,
            "the rare rung is wrong"
        );
        assertEq(craps.progressivePool(), 900_000, "the pool is not what the rare rung left");
        assertEq(
            craps.awardAt(TAP_SLOT + 1, TAP_BANKROLL, true, TAP_BANKROLL * 25, 12, bob),
            45_000,
            "the common rung is wrong"
        );
        assertEq(craps.progressivePool(), 855_000, "the pool is not what the common rung left");
        assertEq(
            craps.awardAt(TAP_SLOT + 2, TAP_BANKROLL, true, TAP_BANKROLL * 120, 12, carol),
            85_500,
            "the third rung is wrong"
        );
        assertEq(craps.progressivePool(), 769_500, "funding minus payouts is not the pool");
    }

    /// @dev INTEGER DIVISION CANNOT OVERDRAW, and a pool too small to pay a rung produces a zero
    ///      award and NO cross-contract call at all.
    function test_aTinyPoolPaysZeroWithoutAnExternalCall(uint96 pool) public {
        craps.seedProgressive(pool);
        uint256 before = coinflip.credits();
        uint256 credited = craps.awardAt(TAP_SLOT, TAP_BANKROLL, true, TAP_BANKROLL * 25, 12, alice);
        assertLe(credited, pool, "the award overdrew the pool");
        assertEq(
            credited,
            craps.poolShareOf(pool, craps.PROG_ROUTINE_COMMON_BPS()),
            "the common rung is not the floored routine share"
        );
        assertEq(craps.progressivePool(), uint256(pool) - credited, "the pool did not fall by exactly the credit");
        if (credited == 0) {
            assertEq(coinflip.credits(), before, "a zero award still called coinflip");
        } else {
            assertEq(coinflip.credits(), before + 1, "a paying award did not credit exactly once");
        }
    }

    /// @dev The pool can be emptied and re-funded without anything special happening: an empty
    ///      pool simply has no rung, and the next day's contribution starts it again.
    function test_anEmptyPoolIsSafeAndRefundable() public {
        craps.seedProgressive(0);
        assertEq(craps.awardAt(TAP_SLOT, TAP_BANKROLL, true, TAP_BANKROLL * 120, 12, alice), 0, "an empty pool paid");
        assertEq(craps.progressivePool(), 0, "an empty pool moved");

        _openDay();
        assertGt(craps.progressivePool(), 0, "the pool did not refund on the next opened day");
    }

    // ════════════════════════════════════════════════════════════════════════
    // B2. THE RUNG SCHEDULE — which share of the pool.
    // ════════════════════════════════════════════════════════════════════════

    /// @dev A peak that clears the scheduled target's COMMON cutoff and nothing more, and one
    ///      that clears its RARE cutoff. Both at TAP_BANKROLL, so a fixture can name a rung without
    ///      restating the cutoff table beside it.
    uint256 internal constant COMMON_PEAK = TAP_BANKROLL * 25;
    uint256 internal constant RARE_PEAK = TAP_BANKROLL * 120;

    /// @dev EVERY RUNG IS A FLOORED SHARE AND THE POOL IS CONSERVED, at every rung of the
    ///      schedule and for any pool. The award is `floor(pool * bps / 10_000)` exactly, it never
    ///      exceeds the pool, and the pool falls by exactly what was credited.
    function testFuzz_everyRungIsAFlooredShareAndConservesThePool(uint96 pool, uint8 pick) public {
        uint64[2] memory slots = [TAP_SLOT, TAP_EVENT_SLOT];
        uint64 slot = slots[pick % 2];
        bool rare = (pick >> 1) % 2 == 1;

        uint256 bps = rare ? 1000 : 500;

        craps.seedProgressive(pool);
        uint256 credited =
            craps.awardAt(slot, TAP_BANKROLL, true, rare ? RARE_PEAK : COMMON_PEAK, 12, alice);

        assertEq(credited, craps.poolShareOf(pool, bps), "the rung is not the floored share of the pool");
        assertEq(credited, (uint256(pool) * bps) / craps.BPS_DENOMINATOR(), "the safe form is not the plain one");
        assertLe(credited, pool, "the award overdrew the pool");
        assertEq(craps.progressivePool(), uint256(pool) - credited, "the pool fell by other than the credit");
    }

    // ════════════════════════════════════════════════════════════════════════
    // C. ACTIVITY INDEPENDENCE — the winner receives the full pool share.
    // ════════════════════════════════════════════════════════════════════════

    /// @dev THE PAYOUT LOG RECONCILES: rung, high point, multiple, candidate, credit and new
    ///      balance — with the old balance recoverable as the new one plus the credit.
    function test_theAwardLogReconstructsTheWholeTransaction() public {
        uint256 pool = 900_000;
        craps.seedProgressive(pool);
        vm.recordLogs();
        craps.awardAt(TAP_SLOT, TAP_BANKROLL, true, TAP_BANKROLL * 25, 6, alice);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bool seen;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics[0] != _PAID_SIG) continue;
            assertEq(uint256(logs[i].topics[3]), uint256(_idFor(alice)), "the award named another player");
            (
                bool rare,
                uint16 poolBps,
                uint256 peak,
                uint256 scoreBps,
                uint256 candidate,
                uint256 paid,
                uint256 balance
            ) = abi.decode(logs[i].data, (bool, uint16, uint256, uint256, uint256, uint256, uint256));
            assertFalse(rare, "a 25x high point is not rare");
            assertEq(poolBps, craps.PROG_ROUTINE_COMMON_BPS(), "the routine common rung is not 5%");
            assertEq(peak, TAP_BANKROLL * 25, "the log carried another high point");
            assertEq(scoreBps, 25 * craps.BPS_DENOMINATOR(), "the log carried another multiple");
            assertEq(candidate, pool / 20, "the candidate is not the routine common rung");
            assertEq(paid, candidate, "the award is not the full rung share");
            assertEq(balance + paid, pool, "the new balance plus the credit is not the old balance");
            seen = true;
        }
        assertTrue(seen, "no award was logged");
    }

    // ════════════════════════════════════════════════════════════════════════
    // D. THE LADDER AND THE LANE — full rewards for every winner.
    // ════════════════════════════════════════════════════════════════════════

    /// @dev The winner receives the full main bonus on each of five days. Check actual liquid and deferred
    ///      awards together so pass conversion cannot hide a withheld reward.
    function test_mainAwardsHaveNoActivityForfeiture() public {
        for (uint256 s; s < 5; ++s) {
            _freshDay();
            _seat(alice, PER);
            _warpPastClose(PER);
            uint48 index = _armAt(PER);
            uint64 slot = _slotAt(craps, PER);
            bytes32 key = craps.keyOfSlot(slot);
            uint256 snap = vm.snapshotState();
            bool found;
            for (uint256 i; i < 96 && !found; ++i) {
                _setWord(index, uint256(keccak256(abi.encode("ladder", s, i))));
                uint256 boost = craps.boostUnitsAt(slot);
                if (boost == 0) continue;
                (bool won, Vm.Log[] memory logs, uint256 next) = _keepIfAliceWins(slot, snap);
                snap = next;
                if (won) {
                    PaidOut[] memory pots = _potsIn(logs);
                    assertEq(pots.length, 1);
                    (, uint256 gross, uint256 liquid) = _splitsIn(logs, 1);
                    uint256 principal = craps.battleOf(key).entrants * craps.battleOf(key).battleStake;
                    uint256 fullBonus = craps.roundBoostFor(boost) * craps.BATTLE_STAKE_UNIT();
                    _assertScheduledPotConserved(logs, principal + fullBonus);
                    assertEq(pots[0].amount + gross - liquid, principal + fullBonus - (principal + fullBonus) / 10, "the winner's scheduled share was reduced");
                    found = true;
                }
            }
            assertTrue(found, "no word gave the player a boosted win");
        }
    }

    /// @dev The sole high rider receives the full lane bonus as additional capital on its run.
    function test_scorelessSoleHighRiderReceivesFullBonusCapital() public {
        _freshDayWithAction(true);
        uint64 slot = _slotAt(craps, PER);
        uint256 laneUnits;

        _seatHigh(alice, PER);
        _warpPastClose(PER);
        uint48 index = _armAt(PER);
        for (uint256 i = 0; i < 512; ++i) {
            _setWord(index, uint256(keccak256(abi.encode("sole", i))));
            laneUnits = craps.highBoostUnitsOf(slot, craps.wordAt(index));
            if (laneUnits > 0) break;
        }
        assertGt(laneUnits, 0, "the day funded no high lane: the fixture proves nothing");

        uint256 poolBefore = craps.progressivePool();
        vm.recordLogs();
        craps.settleSlot(slot);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // Neither lane nor main awards withhold anything into the progressive.
        assertEq(craps.progressivePool(), poolBefore, "lane or main awards moved the pool");

        // Liquid plus pass value must account for the full bonus riding the same dice run.
        PaidOut[] memory rides = _lanePaymentsIn(logs, true);
        assertEq(rides.length, 1, "the sole lane did not settle exactly once");
        CrapsBattle.Settlement memory s = craps.settlementIn(rides[0].betId, slot);
        uint256 extra =
            (craps.highMultOfSlot(slot) - 1) * craps.battleOf(craps.keyOfSlot(slot)).battleStake;
        (uint128 bank,,,,) = craps.bonusTermsFor(craps.currentDayIndex(), PER);
        uint256 boostCapital = craps.roundBoostFor(laneUnits) * craps.BATTLE_STAKE_UNIT();
        (, uint256 laneGross, uint256 laneLiquid) = _splitsIn(logs, 3);
        assertEq(rides[0].amount + laneGross - laneLiquid, craps.rideOf(s.paid, extra + boostCapital, bank), "full bonus did not ride");
    }

    /// @dev A contested high winner receives the whole funded principal and protocol bonus.
    function test_scorelessContestedHighWinnerReceivesFullBonus() public {
        _freshDayWithAction(true);
        uint64 slot = _slotAt(craps, PER);
        _seatHigh(alice, PER);
        _seatHigh(bob, PER);
        _warpPastClose(PER);
        uint48 index = _armAt(PER);
        uint256 laneUnits;
        for (uint256 i = 0; i < 512; ++i) {
            _setWord(index, uint256(keccak256(abi.encode("contested", i))));
            laneUnits = craps.highBoostUnitsOf(slot, craps.wordAt(index));
            if (laneUnits > 0) break;
        }
        assertGt(laneUnits, 0, "the day funded no high lane: the fixture proves nothing");

        (uint32 heads,,,,) = craps.highFieldOf(craps.keyOfSlot(slot));
        assertEq(heads, 2, "the lane is not contested");
        uint256 principal = uint256(heads) * (craps.highMultOfSlot(slot) - 1)
            * craps.battleOf(craps.keyOfSlot(slot)).battleStake;

        uint256 poolBefore = craps.progressivePool();
        vm.recordLogs();
        craps.settleSlot(slot);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        PaidOut[] memory lane = _lanePaymentsIn(logs, false);
        assertEq(lane.length, 1, "a contested lane did not pay exactly once");
        (, uint256 laneGross, uint256 laneLiquid) = _splitsIn(logs, 2);
        assertEq(lane[0].amount + laneGross - laneLiquid, principal + craps.roundBoostFor(laneUnits) * craps.BATTLE_STAKE_UNIT(), "lane did not pay principal plus full bonus");
        assertEq(craps.progressivePool(), poolBefore, "lane or main awards moved the pool");
    }

    // ════════════════════════════════════════════════════════════════════════
    // E. THE SCOREBOARD — what the composite holds and how seats rank on it.
    // ════════════════════════════════════════════════════════════════════════

    /// @dev EVERY SCHEDULED PRESET DIVIDES EXACTLY. The depth and the one target stay fixed at
    ///      every window of every day the schedule can draw.
    function test_everyScheduledPresetIsFiveDeepAtFiveX() public {
        // The five ordinary windows. The last period is the jackpot battle, whose bankroll is
        // sized only when its field seals.
        uint256 periods = craps.BONUS_PERIODS_PER_DAY() - 1;
        for (uint24 d = 1; d <= 300; ++d) {
            _setDailyWord(d, uint256(keccak256(abi.encode("presets", d))));
            for (uint256 p = 0; p < periods; ++p) {
                (uint128 bank, uint128 goal,,,) = craps.bonusTermsFor(d, p);
                // THE ROUND, not the seven chips an entrant posts: `bonusTermsFor` quotes the
                // posted stack, and the depth is against the whole ten-chip round.
                uint256 round = craps.roundOf(uint64(uint256(d) * craps.BONUS_SLOTS_PER_DAY() + p + 1));
                assertGt(round, 0, "a scheduled window plays a zero round");
                assertEq(uint256(goal) % uint256(bank), 0, "a scheduled goal is not a whole multiple of its bankroll");
                assertEq(round * 5, uint256(bank) * 2, "a scheduled depth is not two and a half rounds");
                uint256 mult = uint256(goal) / uint256(bank);
                assertEq(mult, craps.SCHED_GOAL(), "a scheduled target is not 5x");
            }
        }
    }

    /// @dev THE SCOREBOARD ROUND-TRIPS EVERY HIGH POINT THE COMPOSITE CAN HOLD, up to and past
    ///      anything a scheduled table can produce, and the seat packed above it is never
    ///      disturbed.
    function test_everyHighPointRoundTripsBesideItsSeat() public {
        (, uint256 primaryMask) = craps.winnerRegionShift();
        assertGt(primaryMask, 60_000 * 300, "the primary field cannot hold a maximal scheduled run");

        uint256[8] memory probe = [uint256(0), 1, 300, 60_000, 1_000_000, 1e9, 1e12, primaryMask];
        for (uint256 i = 0; i < 8; ++i) {
            bytes32 key = keccak256(abi.encode("peaks", i));
            craps.writeBattleWord(key, 2); // two entrants, so the fold cannot finalize and pay
            craps.scoreAt(key, craps.goalScore(probe[i], 0), uint64(i + 1), 0, TAP_SLOT);
            // Read off the LIVE fold, not the finalized view: the field is still open, which is
            // exactly the state in which a displacement has to keep the two slices apart.
            assertEq(craps.leaderPeakOf(key), probe[i], "a high point did not round-trip");
            assertEq(craps.battleOf(key).winnerId, i + 1, "the seat above it moved");
        }

        // A 32-bit seat, at the top of its own range, still reads back whole beside a high point.
        bytes32 wide = keccak256("wide");
        craps.writeBattleWord(wide, 2);
        craps.scoreAt(wide, craps.goalScore(123_456, 0), type(uint32).max, 0, TAP_SLOT);
        assertEq(craps.battleOf(wide).winnerId, type(uint32).max, "a full-width seat was truncated");
        assertEq(craps.leaderPeakOf(wide), 123_456, "the high point beside a full-width seat moved");
    }

    /// @dev A LARGE HIGH POINT IS NEVER WRAPPED INTO A SMALL SCORE. The money components SATURATE
    ///      at the field rather than masking into it, so a figure past the horizon still ranks at
    ///      the top of the ladder instead of at the bottom of it.
    function test_anEnormousHighPointSaturatesRatherThanWrapping() public {
        (, uint256 primaryMask) = craps.winnerRegionShift();
        uint256 saturating = craps.goalScore(primaryMask + 1_000_000, 0);
        uint256 ordinary = craps.goalScore(60_000 * 300, 0);
        assertGt(saturating, ordinary, "a wrapped high point ranked below an ordinary one");
        assertEq(
            (saturating >> 60) & primaryMask, primaryMask, "the saturating figure did not land on the field's ceiling"
        );
    }

    /// @dev THE HIGH POINT FOLLOWS THE LEAD AND NOTHING ELSE. A challenger that wins takes its own
    ///      figure with it; one that loses leaves the board exactly where it was.
    function test_theHighPointMovesWithTheLeaderAndOnlyWithIt() public {
        bytes32 key = keccak256("lead");
        craps.writeBattleWord(key, 5); // five entrants, so nothing finalizes mid-test
        uint256 low = craps.bustScore(3, 10, 12);
        uint256 high = craps.goalScore(4321, 10);

        craps.scoreAt(key, low, 1, 0, TAP_SLOT);
        assertEq(craps.battleOf(key).winnerId, 1, "the first entrant did not lead unopposed");
        assertEq(craps.leaderPeakOf(key) >> 34, 3, "a bust's primary does not lead with its shooter count");

        // A LOSING challenger moves neither.
        craps.scoreAt(key, low - 1, 2, 0, TAP_SLOT);
        assertEq(craps.battleOf(key).winnerId, 1, "a losing challenger took the lead");
        assertEq(craps.leaderPeakOf(key) >> 34, 3, "a losing challenger overwrote the board");

        // A WINNING one takes both.
        craps.scoreAt(key, high, 3, 0, TAP_SLOT);
        assertEq(craps.battleOf(key).winnerId, 3, "the displacing entrant did not take the lead");
        assertEq(craps.leaderPeakOf(key), 4321, "the displaced leader's primary was left behind");
    }

    /// @dev THE COMPARATOR IS THE HIGH POINT, and a goal still beats every bust. A goal that
    ///      got further wins even though it took longer; a bust with an enormous remainder loses
    ///      to any goal at all.
    function test_theHigherGoalWinsAndEveryBustLosesToIt() public {
        bytes32 key = keccak256("rank");
        craps.writeBattleWord(key, 5);
        uint256 far = craps.goalScore(90_000, 100);
        uint256 near = craps.goalScore(15_000, 100);
        assertGt(far, near, "a higher high point does not outrank a lower one");

        craps.scoreAt(key, near, 1, 0, TAP_SLOT);
        craps.scoreAt(key, far, 2, 0, TAP_SLOT);
        assertEq(craps.battleOf(key).winnerId, 2, "the higher high point did not take the lead");

        // A BUST with an enormous remainder still loses to any goal.
        craps.scoreAt(key, craps.bustScore(511, 1e12, 12), 3, 0, TAP_SLOT);
        assertEq(craps.battleOf(key).winnerId, 2, "a rich bust outranked a goal");
    }

    /// @dev THE COMPOSITE DECODES BACK TO WHAT IT SAYS, through the decoder the payout reads: a
    ///      GOAL's primary is its high point, and a BUST, whose primary is its shooter count,
    ///      decodes no high point.
    function test_theCompositeDecodesToTheFigureItHolds() public {
        (Craps.SlipStop stop, uint256 peak, uint256 end) =
            craps.jackpotDecodeBest(craps.compositeOf(true, 7777, 1234));
        assertEq(uint8(stop), uint8(Craps.SlipStop.Goal), "a goal did not decode as a goal");
        assertEq(peak, 7777, "a goal did not decode its high point");
        assertEq(end, 1234, "a goal did not decode its ending bankroll");

        (stop, peak, end) = craps.jackpotDecodeBest(craps.compositeOf(false, (41 << 34) | 777, 9));
        assertEq(uint8(stop), uint8(Craps.SlipStop.Bust), "a bust did not decode as a bust");
        assertEq(peak, 0, "a bust decoded a high point (it ranks busts but never reaches a reader)");
        assertEq(end, 9, "a bust did not decode its remainder");

        // And a real board reports the same through `battleOf`.
        bytes32 key = keccak256("stamped");
        craps.writeBattleWord(key, 1);
        craps.scoreAt(key, craps.goalScore(7777, 42), 1, 0, TAP_SLOT);
        CrapsViews.Battle memory b = craps.battleOf(key);
        assertTrue(b.finalized, "the one-seat field did not finalize");
        assertEq(b.winningPeak, 7777, "the board did not report its high point");
        assertEq(b.winningEnd, 42, "the board did not report its ending bankroll");
        assertEq(b.winningHands, 0, "a goal reported a shooter count");
    }

    /// @dev THE ENGINE'S OWN HIGH POINT REACHES THE SCOREBOARD. A real field, settled through the
    ///      shipped lane: the figure the board ends up holding is the WINNER's, taken from the
    ///      same `_settlementOf` the payment used, and it agrees with the finalized log.
    function test_theScoreboardHoldsTheWinnersOwnEngineHighPoint() public {
        _freshDay();
        _seat(alice, PER);
        _seat(bob, PER);
        _seat(carol, PER);
        _warpPastClose(PER);
        uint48 index = _armAt(PER);
        _setWord(index, uint256(keccak256("engine-peak")));

        uint64 slot = _slotAt(craps, PER);
        bytes32 key = craps.keyOfSlot(slot);
        uint256 entrants = craps.battleOf(key).entrants;

        // Read every seat's high point BEFORE settling, off the shared settlement.
        uint256[] memory peaks = new uint256[](entrants + 1);
        uint256[] memory ends = new uint256[](entrants + 1);
        for (uint64 n = 1; n <= entrants; ++n) {
            CrapsBattle.Settlement memory st = craps.settlementIn(_idAt(slot, n), slot);
            peaks[n] = st.peak;
            ends[n] = st.won;
            assertGe(st.peak, st.won, "a run's high point sat below its ending bankroll");
        }

        vm.recordLogs();
        craps.settleSlot(slot);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        CrapsViews.Battle memory done = craps.battleOf(key);
        assertTrue(done.finalized, "the field did not finalize");
        assertEq(done.winningEnd, ends[done.winnerId], "the board holds another seat's ending bankroll");
        if (done.winningStop == Craps.SlipStop.Goal) {
            assertEq(done.winningPeak, peaks[done.winnerId], "the board holds another seat's high point");
        }

        // And the finalized log agrees with the board on every figure it restates.
        (uint64 loggedWinner, uint256 loggedPeak, uint256 loggedEnd,) = _finalizedIn(logs, key);
        assertEq(loggedWinner, done.winnerId, "the log named another seat");
        assertEq(loggedPeak, done.winningPeak, "the log and the board disagree on the high point");
        assertEq(loggedEnd, done.winningEnd, "the log and the board disagree on the ending bankroll");
    }

    /// @dev THE HIGH POINT IS NEVER PAID. A qualified run is credited its ROUNDED ending-bankroll
    ///      payment — a post-goal losing shooter may have pulled the raw figure below the peak —
    ///      and never the mark it touched on the way.
    function test_theEndingBankrollIsPaidAndTheHighPointIsNot() public {
        _freshDay();
        _seat(alice, PER);
        _seat(bob, PER);
        _warpPastClose(PER);
        uint48 index = _armAt(PER);

        uint64 slot = _slotAt(craps, PER);
        uint256 own = _ownSeatsOf(craps, slot);
        uint256 sawGap;
        for (uint256 i = 0; i < 64 && sawGap == 0; ++i) {
            _setWord(index, uint256(keccak256(abi.encode("gap", i))));
            for (uint64 n = 1; n <= own; ++n) {
                CrapsBattle.Settlement memory st = craps.settlementIn(_idAt(slot, n), slot);
                if (st.stop != Craps.SlipStop.Goal || st.peak <= st.paid) continue;
                // The run's rounded payment stayed BELOW its own peak, and the preview quotes
                // that payment exactly. Round-to-nearest may sit above the raw ending bankroll.
                (, uint256 quoted) = craps.previewSettlement(_idAt(slot, n));
                assertEq(quoted, st.paid, "the preview did not quote the rounded ending payment");
                assertLt(quoted, st.peak, "a run was quoted its high point");
                ++sawGap;
            }
        }
        assertGt(sawGap, 0, "no word produced a goal that ended below its own high point");
    }

    // ════════════════════════════════════════════════════════════════════════
    // F. SETTLEMENT SAFETY — batching, reentry, and the books.
    // ════════════════════════════════════════════════════════════════════════

    /// @dev SPLIT BATCHES AND REPEATED CALLS PAY ONCE. The award lives in the one branch where the
    ///      last seat scores, and the cursor makes that branch unreachable a second time — so a
    ///      field cut into batches, and re-resolved afterwards, draws on the pool exactly once.
    function test_splitBatchesAndRepeatedResolutionPayOnce() public {
        _freshDay();
        _seat(alice, PER);
        _seat(bob, PER);
        _seat(carol, PER);
        _warpPastClose(PER);
        uint48 index = _armAt(PER);
        _setWord(index, uint256(keccak256("batched")));

        uint64 slot = _slotAt(craps, PER);
        bytes32 key = craps.keyOfSlot(slot);
        craps.seedProgressive(1_000_000);
        vm.recordLogs();
        craps.resolveSeats(slot, 1);
        craps.resolveSeats(slot, 1);
        // Stand the board past the rare cutoff, so the field's finalization must pay the pool.
        craps.writeBoardLeader(key, craps.goalScore(1_000_000_000, 1_000_000_000), 1);
        craps.settleSlot(slot);
        craps.settleSlot(slot);
        craps.settleSlot(slot);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertTrue(craps.battleOf(key).finalized, "the batched field did not finalize");
        bytes32 potSig = keccak256("CrapsBattlePaid(uint256,bytes32,uint32,uint256)");
        assertEq(_countSig(logs, potSig), 1, "the pot did not pay exactly once");
        assertEq(_countSig(logs, _PAID_SIG), 1, "the progressive did not pay exactly once");
        assertEq(craps.progressivePool(), 900_000, "the pool did not fall by exactly one rare award");
    }

    /// @dev THE POOL IS REDUCED BEFORE THE CREDIT. Read back from inside the coinflip call itself:
    ///      a reentrant reader sees the post-payment balance, so no callback can be handed a pool
    ///      that still contains what is being paid out of it.
    function test_thePoolIsReducedBeforeTheExternalCredit() public {
        PoolWatcher watcher = new PoolWatcher();
        vm.etch(ContractAddresses.COINFLIP, address(watcher).code);
        PoolWatcher(ContractAddresses.COINFLIP).arm(address(craps));

        craps.seedProgressive(1_000_000);
        uint256 credited = craps.awardAt(TAP_SLOT, TAP_BANKROLL, true, TAP_BANKROLL * 120, 12, alice);
        assertEq(credited, 100_000, "the fixture did not draw the routine rare rung");
        assertEq(
            PoolWatcher(ContractAddresses.COINFLIP).seen(),
            900_000,
            "the callee saw a pool that still held the award"
        );
        assertEq(craps.progressivePool(), 900_000, "the pool did not settle on the post-payment balance");
    }

    /// @dev NONE OF THIS TOUCHES THE ACTION BOOKS. `_dayStaked` is bankroll handle and nothing
    ///      else: the day's contribution and every award leave it exactly where a field's
    ///      bankrolls put it.
    function test_noProgressiveMoneyEverFeedsTheActionBooks() public {
        _freshDay();
        uint24 day = craps.currentDayIndex();
        uint256 staked = craps.dayStaked(day);
        uint256 highStaked = craps.highStakedOf(day);

        // Funding and an award, both with the books held up against them.
        _openDay();
        craps.seedProgressive(1_000_000);
        craps.awardAt(TAP_SLOT, TAP_BANKROLL, true, TAP_BANKROLL * 130, 12, alice);
        assertEq(craps.dayStaked(day), staked, "progressive money reached the day's action");
        assertEq(craps.highStakedOf(day), highStaked, "progressive money reached the high action");

        // And a real settled field books its BANKROLLS and nothing the pool did.
        _seat(alice, PER);
        _warpPastClose(PER);
        uint48 index = _armAt(PER);
        _setWord(index, uint256(keccak256("books")));
        uint64 slot = _slotAt(craps, PER);
        uint256 entrants = craps.battleOf(craps.keyOfSlot(slot)).entrants;
        (uint128 bank,,,,) = craps.bonusTermsFor(day, PER);
        uint256 before = craps.dayStaked(day);
        craps.settleSlot(slot);
        assertEq(
            craps.dayStaked(day) - before, uint256(bank) * entrants, "the field booked other than its bankrolls"
        );
    }

    /// @dev THE HIGH LANE CANNOT CLAIM IT. The award is keyed to the MAIN scoreboard's winner and
    ///      to nothing else, so a field whose lane goes to a different seat still pays the
    ///      progressive to the seat the main comparator named.
    function test_aHighLaneVictoryAloneCannotClaimTheProgressive() public {
        _freshDayWithAction(true);
        _seatHigh(alice, PER);
        _seatHigh(bob, PER);
        _seat(carol, PER);
        _warpPastClose(PER);
        uint48 index = _armAt(PER);
        uint64 slot = _slotAt(craps, PER);
        bytes32 key = craps.keyOfSlot(slot);

        // Search for a table whose LANE winner is not its MAIN winner, so the two are actually
        // separable — otherwise the assertion below is satisfied by coincidence.
        bool split;
        uint64 mainSeat;
        for (uint256 i = 0; i < 96 && !split; ++i) {
            _setWord(index, uint256(keccak256(abi.encode("lane-vs-main", i))));
            craps.seedProgressive(1_000_000);
            uint256 snap = vm.snapshotState();
            vm.recordLogs();
            craps.settleSlot(slot);
            PaidOut[] memory lane = _lanePaymentsIn(vm.getRecordedLogs(), false);
            mainSeat = craps.battleOf(key).winnerId;
            split = lane.length == 1 && lane[0].betId != _idAt(slot, mainSeat);
            vm.revertToState(snap);
        }
        assertTrue(split, "no word separated the lane winner from the main winner");

        // The same table again, with the main winner's board standing past the rare cutoff before
        // the last seat settles, so the field must pay the progressive.
        uint256 mainId = _idAt(slot, mainSeat);
        uint64 entrants = uint64(craps.battleOf(key).entrants);
        vm.recordLogs();
        craps.resolveSeats(slot, entrants - 1);
        craps.writeBoardLeader(key, craps.goalScore(1_000_000_000, 1_000_000_000), mainSeat);
        craps.settleSlot(slot);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        PaidOut[] memory paid = _lanePaymentsIn(logs, false);
        assertEq(paid.length, 1, "the contested lane did not pay exactly once");
        assertTrue(paid[0].betId != mainId, "the lane winner is the main winner");
        uint256 awards;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics[0] != _PAID_SIG) continue;
            assertEq(uint256(logs[i].topics[1]), mainId, "the progressive named a seat the main board did not");
            ++awards;
        }
        assertEq(awards, 1, "the field did not pay exactly one progressive award");
    }

    /// @dev THE POOL CANNOT BE OVERDRAWN, at any balance, any high point and any score. Integer
    ///      division floors, and the pool falls by
    ///      exactly what was credited.
    function testFuzz_theAwardNeverOverdrawsAndTheBooksClose(uint96 pool, uint32 peakMult, uint8 standing) public {
        uint256 held = standing % 16;
        // A high point as a MULTIPLE of the tap's own bankroll, from nothing to far past the rare
        // cutoff — the range the award actually reads.
        uint256 m = bound(uint256(peakMult), 0, 4000);
        uint256 peakFlip = TAP_BANKROLL * m;
        craps.seedProgressive(pool);

        uint256 credited = craps.awardAt(TAP_SLOT, TAP_BANKROLL, true, peakFlip, held, alice);
        assertLe(credited, pool, "the award overdrew the pool");
        assertEq(craps.progressivePool(), uint256(pool) - credited, "the pool fell by other than the credit");

        // And it is the RIGHT rung: rare overrides common, and below common nothing is paid.
        (uint256 c, uint256 r) = craps.progressiveThresholds();
        uint256 score = m * craps.BPS_DENOMINATOR();
        // TAP_SLOT is a ROUTINE window, so the two rungs are 10% and 5%.
        uint256 bps = score >= r
            ? craps.PROG_ROUTINE_RARE_BPS()
            : (score >= c ? craps.PROG_ROUTINE_COMMON_BPS() : 0);
        uint256 candidate = bps == 0 ? 0 : craps.poolShareOf(pool, bps);
        assertEq(credited, candidate, "the award is not the full rung share");
    }

    /// @dev THE WHOLE LEDGER CLOSES. Over a scripted run of days and awards, funding minus
    ///      awards is the pool — reconstructed from the logs alone, which is exactly what an
    ///      indexer has.
    function test_theLogsReconstructThePoolFromGenesis() public {
        vm.recordLogs();
        for (uint256 i = 0; i < 4; ++i) {
            _freshDay();
            _seat(alice, PER);
            _warpPastClose(PER);
            uint48 index = _armAt(PER);
            _setWord(index, uint256(keccak256(abi.encode("ledger", i))));
            craps.settleSlot(_slotAt(craps, PER));
        }
        craps.awardAt(TAP_SLOT, TAP_BANKROLL, true, TAP_BANKROLL * 130, 6, bob);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        int256 ledger;
        for (uint256 i = 0; i < logs.length; ++i) {
            bytes32 sig = logs[i].topics[0];
            if (sig == keccak256("CrapsProgressiveFunded(uint24,uint256,uint256)")) {
                (uint256 amount,) = abi.decode(logs[i].data, (uint256, uint256));
                ledger += int256(amount);
            } else if (sig == _PAID_SIG) {
                (,,,,, uint256 paid,) = abi.decode(
                    logs[i].data, (bool, uint16, uint256, uint256, uint256, uint256, uint256)
                );
                ledger -= int256(paid);
            }
        }
        assertGt(ledger, 0, "the scripted run banked nothing at all");
        assertEq(uint256(ledger), craps.progressivePool(), "the logs do not reconstruct the pool");
    }

    /// @dev WHAT THE PROGRESSIVE COSTS, measured rather than argued. Three figures: the day that
    ///      funds it, a finalization that does not qualify, and one that does.
    ///
    ///      The qualifying path is the only one that spends anything beyond a branch, and it is
    ///      reached at most once per finalized field — never per entrant, and never on a seat that
    ///      is not the last to score.
    function test_whatTheProgressiveCosts() public {
        // ONE: the day that funds it. The pool's slot is cold on the first opened day and warm
        // ever after, so both are worth stating.
        vm.warp(_dayStart() + 1 days + _closeOf(PER - 1));
        _setDailyWord(craps.currentDayIndex(), PLAIN_WORD);
        uint256 g = gasleft();
        _openDay();
        emit log_named_uint("openBonusDay, pool slot COLD ", g - gasleft());

        vm.warp(_dayStart() + 1 days + _closeOf(PER - 1));
        _setDailyWord(craps.currentDayIndex(), PLAIN_WORD);
        g = gasleft();
        _openDay();
        emit log_named_uint("openBonusDay, pool slot warm ", g - gasleft());

        // TWO: a finalization that does not qualify — the branch every ordinary field takes.
        _seat(alice, PER);
        _seat(bob, PER);
        _warpPastClose(PER);
        uint48 index = _armAt(PER);
        _setWord(index, uint256(keccak256("cost")));
        uint64 slot = _slotAt(craps, PER);
        uint256 entrants = craps.battleOf(craps.keyOfSlot(slot)).entrants;
        g = gasleft();
        craps.settleSlot(slot);
        uint256 whole = g - gasleft();
        emit log_named_uint("settleSlot, whole field      ", whole);
        emit log_named_uint("  entrants                   ", entrants);
        emit log_named_uint("  per entrant                ", whole / entrants);

        // THREE: the qualifying award itself, on a pool that pays.
        craps.seedProgressive(1_000_000);
        g = gasleft();
        craps.awardAt(TAP_SLOT, TAP_BANKROLL, true, TAP_BANKROLL * 120, 12, alice);
        emit log_named_uint("a paying rare award          ", g - gasleft());

        craps.seedProgressive(1_000_000);
        g = gasleft();
        craps.awardAt(TAP_SLOT, TAP_BANKROLL, true, TAP_BANKROLL * 10, 12, alice);
        emit log_named_uint("a non-qualifying test        ", g - gasleft());

        // The settle walk stays far inside the batch ceiling the schedule is sized against.
        assertLt(whole, 2_250_000, "a whole field's settlement passed the engine's gas ceiling");
    }

    // ════════════════════════════════════════════════════════════════════════
    // Fixtures
    // ════════════════════════════════════════════════════════════════════════

    function _armAt(uint256 period) internal returns (uint48 index) {
        (, uint48 already,,) = craps.bonusWindowOf(period);
        index = already == 0 ? craps.armWindow(_slotAt(craps, period)) : already;
    }

    /// @dev Move to a day nobody has opened, land inside the window under test, and open it.
    function _freshDay() internal {
        vm.warp(_dayStart() + 1 days + _closeOf(PER - 1));
        _setDailyWord(craps.currentDayIndex(), PLAIN_WORD);
        _openDay();
    }

    /// @dev The same, with a week of action behind it. `high` books it as HIGH action, so the day
    ///      actually funds a high lane.
    function _freshDayWithAction(bool high) internal {
        vm.warp(_dayStart() + 10 days + _closeOf(PER - 1));
        uint24 today = craps.currentDayIndex();
        for (uint256 i = 1; i <= craps.BOOST_ACTION_WINDOW_DAYS(); ++i) {
            if (high) craps.bookHighDay(today - uint24(i), 40_000_000);
            else craps.bookDay(today - uint24(i), 40_000_000);
        }
        _setDailyWord(today, PLAIN_WORD);
        _openDay();
    }

    /// @dev Seven chips, packed: three on the line, three on place-6 and one on place-8.
    uint32 internal constant SEVEN = 3 | (uint32(3) << 9) | (uint32(1) << 12);

    function _seat(address who, uint256 period) internal returns (uint256) {
        vm.prank(who);
        return craps.throwCraps(period, SEVEN, 1);
    }

    function _seatHigh(address who, uint256 period) internal returns (uint256) {
        // The multiple is READ FIRST and held: an external call inside the argument list would
        // consume the prank below and seat the test contract instead of `who`.
        uint16 mult = uint16(craps.highMultOfSlot(_slotAt(craps, period)));
        vm.prank(who);
        return craps.throwCraps(period, SEVEN, mult);
    }

    /// @dev Settle the field and keep the settlement only where alice takes it, handing back its
    ///      logs. Otherwise rewind to `snap` and hand back a fresh snapshot for the next word.
    function _keepIfAliceWins(uint64 slot, uint256 snap)
        internal
        returns (bool won, Vm.Log[] memory logs, uint256 nextSnap)
    {
        vm.recordLogs();
        craps.settleSlot(slot);
        if (craps.betOf(_idAt(slot, craps.battleOf(craps.keyOfSlot(slot)).winnerId)).player == alice) {
            return (true, vm.getRecordedLogs(), snap);
        }
        vm.revertToState(snap);
        nextSnap = vm.snapshotState();
    }

    /// @dev A seat's real bet id: a window's own seats first, then the day tail behind them.
    function _idAt(uint64 slot, uint64 n) internal view returns (uint256) {
        uint24 day = uint24(uint256(slot) / craps.BONUS_SLOTS_PER_DAY());
        uint64 dayN = uint32(craps.dayTicketsOf(day));
        uint64 ownN = uint64(craps.battleOf(craps.keyOfSlot(slot)).entrants) - dayN;
        return n <= ownN ? (uint256(slot) << 64) | n : (craps._daySlotOfPub(day) << 64) | (n - ownN);
    }

    /// @dev The award a pool of `pool` pays a full run at these terms, seeding the pool first so
    ///      a sweep grades every cutoff against the same balance. `peakFlip` is a whole-FLIP high
    ///      point against `TAP_BANKROLL`.
    function _awardWith(uint256 pool, uint256 peakFlip, uint256 standing) internal returns (uint256) {
        craps.seedProgressive(pool);
        return craps.awardAt(TAP_SLOT, TAP_BANKROLL, true, peakFlip, standing, alice);
    }

    /// @dev The finalized log for one battle key.
    function _finalizedIn(Vm.Log[] memory logs, bytes32 key)
        internal
        pure
        returns (uint64 winner, uint256 peak, uint256 end, uint256 scoreBps)
    {
        bytes32 sig = keccak256("CrapsBattleFinalized(bytes32,uint8,uint64,uint256,uint256,uint256,uint256)");
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics[0] != sig || logs[i].topics[1] != key) continue;
            (, winner, peak, end, scoreBps,) =
                abi.decode(logs[i].data, (uint8, uint64, uint256, uint256, uint256, uint256));
            return (winner, peak, end, scoreBps);
        }
        revert("no finalization log for that battle");
    }

    // ════════════════════════════════════════════════════════════════════════
    // G. THE PASS SPLIT — half of each protocol award banks as passes, per source.
    // ════════════════════════════════════════════════════════════════════════

    bytes32 internal constant _SPLIT_SIG =
        keccak256("CrapsProtocolAwardSplit(bytes32,uint32,uint8,uint256,uint256)");

    /// @dev Every split a resolve announced for `source`: how many, and the summed gross/liquid.
    function _splitsIn(Vm.Log[] memory logs, uint8 source)
        internal
        pure
        returns (uint256 count, uint256 gross, uint256 liquid)
    {
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics[0] != _SPLIT_SIG || uint256(logs[i].topics[3]) != source) continue;
            (uint256 g, uint256 l) = abi.decode(logs[i].data, (uint256, uint256));
            ++count;
            gross += g;
            liquid += l;
        }
    }

    /// @dev The summed pass VALUE every split banked for `who`, whatever the source.
    function _splitValueTo(Vm.Log[] memory logs, address who) internal view returns (uint256 total) {
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics[0] != _SPLIT_SIG) continue;
            if (uint256(logs[i].topics[2]) != uint256(game.walletIdOf_g3120(who))) continue;
            (uint256 g, uint256 l) = abi.decode(logs[i].data, (uint256, uint256));
            total += g - l;
        }
    }

    /// @dev THE PROGRESSIVE DEBITS GROSS AND PAYS LIQUID PLUS PASSES. The pool falls by the whole
    ///      award — a pass is that award paying in a different shape — while
    ///      the Coinflip credit is only the liquid remainder, and the two conserve the gross.
    function test_aProgressiveAwardDebitsGrossAndPaysLiquidPlusPasses() public {
        uint256 pool = 1_000_000;
        craps.seedProgressive(pool);
        uint256 candidate = craps.poolShareOf(pool, craps.PROG_ROUTINE_COMMON_BPS());
        uint256 before = coinflip.staked(alice);
        vm.recordLogs();
        uint256 debited =
            craps.awardAt(TAP_SLOT, TAP_BANKROLL, true, TAP_BANKROLL * 25, 12, alice);

        // The gross award is what leaves the pool.
        assertEq(debited, candidate, "the pool debit is not the gross award");
        assertEq(craps.progressivePool(), pool - candidate, "the pool retained the pass slice");

        // A 50,000 target halves to 25,000 — one normal pass, and the rest of the gross liquid.
        (uint256 n, uint256 h) = craps.passCreditsOf(alice);
        assertEq(n, 1, "the award did not bank its one normal pass");
        assertEq(h, 0, "a normal-denomination award banked a high");
        assertEq(
            coinflip.staked(alice) - before,
            candidate - craps.NORMAL_PASS_VALUE(),
            "the liquid credit is not the gross minus the pass value"
        );

        (uint256 count, uint256 g, uint256 l) = _splitsIn(vm.getRecordedLogs(), 4);
        assertEq(count, 1, "the progressive did not announce exactly one split");
        assertEq(g, candidate, "the split misstates the gross award");
        assertEq(l, candidate - craps.NORMAL_PASS_VALUE(), "the split misstates the liquid remainder");
    }

    /// @dev A HUGE PROGRESSIVE AWARD CAPS AT THIRTY HIGHS, and the cap deletes nothing: the pool
    ///      still falls by the whole gross, and everything the cap refused pays out liquid.
    function test_aHugeProgressiveAwardCapsAtThirtyHighs() public {
        // Big enough that half the 5% award buys more than thirty 520,800-FLIP high passes.
        uint256 pool = 700_000_000;
        craps.seedProgressive(pool);
        uint256 candidate = craps.poolShareOf(pool, craps.PROG_ROUTINE_COMMON_BPS());
        uint256 before = coinflip.staked(alice);
        uint256 debited =
            craps.awardAt(TAP_SLOT, TAP_BANKROLL, true, TAP_BANKROLL * 25, 12, alice);

        assertEq(debited, candidate, "the pool debit is not the gross award");
        (uint256 n, uint256 h) = craps.passCreditsOf(alice);
        assertEq(n, 0, "a high-denomination award banked normals");
        assertEq(h, craps.MAX_HIGH_PASSES_PER_AWARD(), "the cap did not hold at thirty");
        assertEq(
            coinflip.staked(alice) - before,
            candidate - 30 * craps.HIGH_PASS_VALUE(),
            "the capped excess did not return as liquid FLIP"
        );
    }

    /// @dev A PUMPED MAIN BOOST SPLITS AND THE BOUNTIES STAY LIQUID. On a day whose action funds
    ///      a converting boost, the winner's pot is the bounties plus only the LIQUID part of the
    ///      admitted boost; the pass value banks beside it and the three conserve exactly.
    function test_aPumpedMainBoostSplitsAndTheBountiesStayLiquid() public {
        _freshDayWithAction(false);
        _seat(alice, PER);
        _warpPastClose(PER);
        uint48 index = _armAt(PER);
        uint64 slot = _slotAt(craps, PER);
        bytes32 key = craps.keyOfSlot(slot);

        bool found;
        uint256 drew;
        Vm.Log[] memory logs;
        uint256 snap = vm.snapshotState();
        for (uint256 i = 0; i < 96 && !found; ++i) {
            _setWord(index, uint256(keccak256(abi.encode("mainsplit", i))));
            drew = craps.roundBoostFor(craps.boostUnitsAt(slot)) * craps.BATTLE_STAKE_UNIT();
            // A boost too small to convert proves nothing here; the boundary suite owns that case.
            if (drew < 2 * craps.NORMAL_PASS_VALUE()) continue;
            (found, logs, snap) = _keepIfAliceWins(slot, snap);
        }
        assertTrue(found, "no word gave alice a converting boosted win: the fixture proves nothing");

        (uint256 count, uint256 g, uint256 l) = _splitsIn(logs, 1);
        assertEq(count, 1, "the main ladder did not announce exactly one split");
        assertEq(g, drew - drew / 10, "main protocol split excludes longest-hand tenth");
        uint256 banked = g - l;
        assertGt(banked, 0, "a converting boost banked nothing");

        // The pot: every bounty whole, plus only the liquid part of the boost.
        CrapsViews.Battle memory done = craps.battleOf(key);
        uint256 stakes = done.battleStake * done.entrants;
        PaidOut[] memory pots = _potsIn(logs);
        assertEq(pots.length, 1, "the field paid other than one pot");
        _assertScheduledPotConserved(logs, stakes + drew);
        assertEq(pots[0].amount, stakes + drew - (stakes + drew) / 10 - banked, "main payout and deferred passes conserve scheduled remainder");

        // And the banked value is exactly the passes alice now holds.
        (uint256 n, uint256 h) = craps.passCreditsOf(alice);
        assertEq(
            n * craps.NORMAL_PASS_VALUE() + h * craps.HIGH_PASS_VALUE(),
            _splitValueTo(logs, alice),
            "the banked credits do not price back to the split value"
        );
    }

    /// @dev On a pumped day a winner's boost splits and banks passes.
    function test_scorelessWinnerReceivesPassAwardsOnAPumpedDay() public {
        _freshDayWithAction(false);
        _seat(alice, PER);
        _warpPastClose(PER);
        uint48 index = _armAt(PER);
        uint64 slot = _slotAt(craps, PER);
        bytes32 key = craps.keyOfSlot(slot);

        bool found;
        Vm.Log[] memory logs;
        uint256 snap = vm.snapshotState();
        for (uint256 i = 0; i < 96 && !found; ++i) {
            _setWord(index, uint256(keccak256(abi.encode("zerosplit", i))));
            if (craps.boostUnitsAt(slot) == 0) continue;
            (found, logs, snap) = _keepIfAliceWins(slot, snap);
        }
        assertTrue(found, "no word gave alice a boosted win: the fixture proves nothing");

        (uint256 count,,) = _splitsIn(logs, 1);
        assertGt(count, 0, "the full bonus did not split");
        (uint256 n, uint256 h) = craps.passCreditsOf(alice);
        assertGt(n + h, 0, "the win banked no passes");
    }

    /// @dev A SOLE RIDER'S PROTOCOL RIDE SPLITS AND THE BOUNTY RIDE STAYS WHOLE. The pass slice
    ///      is priced off the pro-rata copy the LANE BOOST alone earned; the extra bounties'
    ///      ride pays out liquid in full, and the combined-floor figure is preserved to the wei.
    function test_aSoleRidersProtocolRideSplitsAndTheBountyRideStaysWhole() public {
        _freshDayWithAction(true);
        uint64 slot = _slotAt(craps, PER);
        _seatHigh(alice, PER);
        _warpPastClose(PER);
        uint48 index = _armAt(PER);

        bool found;
        uint256 lane;
        Vm.Log[] memory logs;
        uint256 snap = vm.snapshotState();
        for (uint256 i = 0; i < 256 && !found; ++i) {
            _setWord(index, uint256(keccak256(abi.encode("solesplit", i))));
            lane = craps.roundBoostFor(craps.highBoostUnitsOf(slot, craps.wordAt(index)))
                * craps.BATTLE_STAKE_UNIT();
            if (lane == 0) continue;
            vm.recordLogs();
            craps.settleSlot(slot);
            logs = vm.getRecordedLogs();
            // The claim needs a CONVERTING protocol ride — a run good enough that half its
            // lane-boost copy buys at least one pass.
            (uint256 c,,) = _splitsIn(logs, 3);
            if (c == 1) {
                found = true;
            } else {
                vm.revertToState(snap);
                snap = vm.snapshotState();
            }
        }
        assertTrue(found, "no word produced a converting sole ride: the fixture proves nothing");

        PaidOut[] memory rides = _lanePaymentsIn(logs, true);
        assertEq(rides.length, 1, "the sole lane did not settle exactly once");
        CrapsBattle.Settlement memory s = craps.settlementIn(rides[0].betId, slot);
        uint256 extra = (craps.highMultOfSlot(slot) - 1) * craps.battleOf(craps.keyOfSlot(slot)).battleStake;
        (uint128 bank,,,,) = craps.bonusTermsFor(craps.currentDayIndex(), PER);

        // The combined floor first: what rode home plus the pass value is the WHOLE ride, the
        // same single-floor figure the seat was always owed.
        (, uint256 g, uint256 l) = _splitsIn(logs, 3);
        assertEq(g, craps.rideOf(s.paid, lane, bank), "the split's gross is not the protocol ride");
        assertEq(
            rides[0].amount + (g - l),
            craps.rideOf(s.paid, extra + lane, bank),
            "liquid ride plus pass value is not the combined-floor ride"
        );
        // And the bounty ride is untouched: the liquid payment covers it in full.
        assertGe(rides[0].amount, craps.rideOf(s.paid, extra, bank), "the pass slice ate into the bounty ride");
    }

    /// @dev A CONTESTED LANE SPLITS ONLY ITS BOOST. Every seat posted the same extra bounties and
    ///      that principal pays out whole and liquid; only the admitted protocol boost halves
    ///      into passes.
    function test_aContestedLanesBoostSplitsAndThePrincipalPaysWhole() public {
        _freshDayWithAction(true);
        uint64 slot = _slotAt(craps, PER);
        _seatHigh(alice, PER);
        _seatHigh(bob, PER);
        _warpPastClose(PER);
        uint48 index = _armAt(PER);

        uint256 lane;
        for (uint256 i = 0; i < 512; ++i) {
            _setWord(index, uint256(keccak256(abi.encode("contestedsplit", i))));
            lane = craps.roundBoostFor(craps.highBoostUnitsOf(slot, craps.wordAt(index)))
                * craps.BATTLE_STAKE_UNIT();
            if (lane >= 2 * craps.NORMAL_PASS_VALUE()) break;
        }
        assertGe(lane, 2 * craps.NORMAL_PASS_VALUE(), "the day funded no converting lane: the fixture proves nothing");

        (uint32 heads,,,,) = craps.highFieldOf(craps.keyOfSlot(slot));
        assertEq(heads, 2, "the lane is not contested");
        uint256 principal =
            uint256(heads) * (craps.highMultOfSlot(slot) - 1) * craps.battleOf(craps.keyOfSlot(slot)).battleStake;

        vm.recordLogs();
        craps.settleSlot(slot);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        (uint256 count, uint256 g, uint256 l) = _splitsIn(logs, 2);
        assertEq(count, 1, "the contested lane did not announce exactly one split");
        assertEq(g, lane, "the split's gross is not the admitted lane boost");
        assertGt(g - l, 0, "a converting lane banked nothing");

        PaidOut[] memory paid = _lanePaymentsIn(logs, false);
        assertEq(paid.length, 1, "a contested lane did not pay exactly once");
        assertEq(paid[0].amount, principal + l, "the lane paid other than principal plus the liquid boost");
    }

    /// @dev A CUSTOM BATTLE NEVER SPLITS. It carries no house money, so there is no protocol
    ///      award to halve: the pot pays whole, no split is announced and no pass is banked.
    function test_aCustomBattleSplitsNothing() public {
        uint64 slot = _openBattle(craps, 600, 2, 5, 3);
        vm.prank(alice);
        craps.enterBattle(slot, 3 | (uint32(3) << 9) | (uint32(1) << 12), 1);
        vm.prank(bob);
        craps.enterBattle(slot, 3 | (uint32(3) << 12) | (uint32(1) << 15), 1);
        _closeOn(craps, slot, 1, uint256(keccak256("custom-split-word")));
        vm.recordLogs();
        craps.settleSlot(slot);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != _SPLIT_SIG, "a custom battle announced a split");
        }
        (uint256 an, uint256 ah) = craps.passCreditsOf(alice);
        (uint256 bn, uint256 bh) = craps.passCreditsOf(bob);
        assertEq(an + ah + bn + bh, 0, "a custom battle banked passes");
    }
}

/// @dev A coinflip stand-in that reads the pool back from INSIDE the credit it is being paid
///      through. What it sees is what any callee would see, so it is the strongest statement of
///      "state first, credit second" the architecture allows.
contract PoolWatcher {
    address private crapsTable;
    uint256 public seen;

    function arm(address t) external {
        crapsTable = t;
    }

    function creditFlip_g317(uint32, uint256) external {
        seen = ICrapsPool(crapsTable).progressivePool();
    }
}

interface ICrapsPool {
    function progressivePool() external view returns (uint256);
}
