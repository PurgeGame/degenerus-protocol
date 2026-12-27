// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {DegenerusGameMintStreakUtils} from "../../contracts/modules/DegenerusGameMintStreakUtils.sol";
import {BitPackingLib} from "../../contracts/libraries/BitPackingLib.sol";

contract PassStreakHarness is DegenerusGameMintStreakUtils {
    function configure(uint24 lvl, bool jackpot, bool transition) external {
        level = lvl;
        jackpotPhaseFlag = jackpot;
        phaseTransitionActive = transition;
    }

    function routed() external view returns (uint24) {
        return _activeTicketLevel();
    }

    /// @dev The mint streak the readers show for this stored pair at the routed ticket level.
    function effective(uint24 lastCompleted, uint24 streak) external view returns (uint24) {
        return _mintStreakEffectiveFromPacked(_pack(lastCompleted, streak), _activeTicketLevel());
    }

    function frontLoad(uint24 lastCompleted, uint24 streak, uint24 throughLevel, uint24 levelsToAdd)
        external view returns (uint24 newStreak, uint24 newLastCompleted)
    {
        uint256 data = _withPassFrontLoad(_pack(lastCompleted, streak), throughLevel, levelsToAdd);
        newStreak = uint24((data >> BitPackingLib.LEVEL_STREAK_SHIFT) & BitPackingLib.MASK_24);
        newLastCompleted =
            uint24((data >> BitPackingLib.MINT_STREAK_LAST_COMPLETED_SHIFT) & BitPackingLib.MASK_24);
    }

    /// @dev The level count after the front-load, from a stored LAST_LEVEL and count.
    function frontLoadCount(uint24 lastLevel, uint24 count, uint24 throughLevel, uint24 levelsToAdd)
        external view returns (uint24)
    {
        uint256 data = _withPassFrontLoad(
            (uint256(lastLevel) << BitPackingLib.LAST_LEVEL_SHIFT)
                | (uint256(count) << BitPackingLib.LEVEL_COUNT_SHIFT),
            throughLevel,
            levelsToAdd
        );
        return uint24((data >> BitPackingLib.LEVEL_COUNT_SHIFT) & BitPackingLib.MASK_24);
    }

    /// @dev The stored streak after a mint streak record at the routed level and a pass
    ///      front-load, in either order.
    function streakAfter(
        bool mintFirst, uint24 lastCompleted, uint24 streak, uint24 throughLevel, uint24 levelsToAdd
    ) external returns (uint24) {
        uint32 p = 1;
        mintPacked_[p] = _pack(lastCompleted, streak);
        uint24 mintLevel = _activeTicketLevel();
        if (mintFirst) _recordMintStreakForLevel(p, mintLevel);
        mintPacked_[p] = _withPassFrontLoad(mintPacked_[p], throughLevel, levelsToAdd);
        if (!mintFirst) _recordMintStreakForLevel(p, mintLevel);
        return uint24((mintPacked_[p] >> BitPackingLib.LEVEL_STREAK_SHIFT) & BitPackingLib.MASK_24);
    }

    function _pack(uint24 lastCompleted, uint24 streak) private pure returns (uint256) {
        return (uint256(lastCompleted) << BitPackingLib.MINT_STREAK_LAST_COMPLETED_SHIFT)
            | (uint256(streak) << BitPackingLib.LEVEL_STREAK_SHIFT);
    }
}

/// @notice A pass front-loads the mint streak onto the run the streak readers show: a run still
///         alive at the routed ticket level grows by the pass levels it has not yet recorded, a
///         lapsed one starts over at the pass span. A pass bought while a level's own window is
///         still open continues the run; one bought after that window closed unminted does not
///         revive it. The level count grows by the pass levels above the last whole-ticket level.
///         Each covered level counts once in each statistic.
contract PassStreakContinuityTest is Test {
    PassStreakHarness private h;

    function setUp() public {
        h = new PassStreakHarness();
    }

    function test_JackpotPhasePassContinuesALiveRun() public {
        h.configure(9, true, false);
        assertEq(h.routed(), 9, "non-vacuity: tickets route to the current level");
        assertEq(h.effective(8, 8), 8, "non-vacuity: the run through level 8 is alive");
        (uint24 streak, uint24 last) = h.frontLoad(8, 8, 19, 10);
        assertEq(streak, 18, "the run continues");
        assertEq(last, 19, "lastCompleted moves to the pass horizon");
    }

    function test_PurchasePhasePassDoesNotReviveALapsedRun() public {
        h.configure(9, false, false);
        assertEq(h.routed(), 10, "non-vacuity: tickets route to the next level");
        assertEq(h.effective(8, 8), 0, "non-vacuity: level 9's window closed unminted, the run lapsed");
        (uint24 streak, uint24 last) = h.frontLoad(8, 8, 19, 10);
        assertEq(streak, 10, "the streak starts over at the pass span");
        assertEq(last, 19);
    }

    function test_PurchasePhasePassContinuesARunThroughTheCurrentLevel() public {
        h.configure(9, false, false);
        assertEq(h.effective(9, 9), 9, "non-vacuity: the run through level 9 is alive");
        (uint24 streak,) = h.frontLoad(9, 9, 19, 10);
        assertEq(streak, 19);
    }

    function test_TransitionSpanFollowsTheRoutedLevel() public {
        h.configure(9, true, true);
        assertEq(h.routed(), 10, "non-vacuity: the level's draws have ended");
        (uint24 streak,) = h.frontLoad(8, 8, 19, 10);
        assertEq(streak, 10);
    }

    function test_ZeroSpanLeavesTheStreakUntouched() public {
        h.configure(9, false, false);
        (uint24 streak, uint24 last) = h.frontLoad(8, 8, 19, 0);
        assertEq(streak, 8);
        assertEq(last, 8);
        assertEq(h.frontLoadCount(10, 7, 19, 0), 7, "a zero span leaves the count untouched");
    }

    /// @dev Level 10 (the routed level at level 9) was minted and recorded before a pass that
    ///      starts at level 10: the run grows by the pass levels above it.
    function test_PassAfterAMintOnItsFirstLevelExtendsTheRunOnce() public {
        h.configure(9, false, false);
        assertEq(h.effective(10, 10), 10, "non-vacuity: the run through level 10 is alive");
        (uint24 streak, uint24 last) = h.frontLoad(10, 10, 19, 10);
        assertEq(streak, 19, "lazy: levels 10-19 add ten to the run through level 9");
        assertEq(last, 19);
        (streak,) = h.frontLoad(10, 10, 109, 100);
        assertEq(streak, 109, "whale: levels 10-109 add one hundred to the run through level 9");
    }

    /// @dev A whole-ticket mint on the pass's first level counted that level; a mint below the
    ///      span, or one at or below the prior freeze, removes none of the pass levels.
    function test_CountSkipsOnlyALevelAWholeTicketMintCounted() public {
        assertEq(h.frontLoadCount(10, 3, 19, 10), 12, "lazy: level 10 already counted, nine more");
        assertEq(h.frontLoadCount(10, 3, 109, 100), 102, "whale: level 10 already counted, 99 more");
        assertEq(h.frontLoadCount(9, 3, 19, 10), 13, "a mint below the span: all ten count");
        assertEq(h.frontLoadCount(0, 0, 19, 10), 10, "nothing minted: all ten count");
        // Renewal over a pass frozen through 14: the delta is 15-19; LAST_LEVEL 11 (a mint the
        // freeze already covered) lies below it.
        assertEq(h.frontLoadCount(11, 30, 19, 5), 35, "renewal: the freeze delta counts whole");
        assertEq(h.frontLoadCount(19, 30, 19, 10), 30, "a LAST_LEVEL at the horizon adds none");
    }

    function test_CountSaturates() public {
        uint24 max = type(uint24).max;
        assertEq(h.frontLoadCount(0, max - 3, 19, 10), max, "clamps at the uint24 maximum");
        assertEq(h.frontLoadCount(10, max, 19, 10), max, "a saturated count stays saturated");
    }

    /// @dev A jackpot-phase buyer minted the current level 9, the level tickets route to; the pass
    ///      covers 10-19, all above it.
    function test_JackpotPhaseMintBelowTheSpanLeavesTheSpanWhole() public {
        h.configure(9, true, false);
        assertEq(h.routed(), 9, "non-vacuity: tickets route to the current level");
        (uint24 streak,) = h.frontLoad(9, 9, 19, 10);
        assertEq(streak, 19, "the run through level 9 gains all ten pass levels");
        assertEq(h.frontLoadCount(9, 9, 19, 10), 19, "the count gains all ten pass levels");
    }

    /// @dev Renewal over a running pass frozen through 14 (lastCompleted 14): the delta 15-19 adds five.
    function test_RenewalAddsTheFreezeDelta() public {
        h.configure(9, false, false);
        (uint24 streak, uint24 last) = h.frontLoad(14, 20, 19, 5);
        assertEq(streak, 25);
        assertEq(last, 19);
    }

    /// @dev A pass whose horizon is below `lastCompleted` records no level and moves nothing back.
    function test_PassBelowLastCompletedKeepsIt() public {
        h.configure(9, false, false);
        (uint24 streak, uint24 last) = h.frontLoad(25, 7, 19, 10);
        assertEq(streak, 7, "no level above lastCompleted to add");
        assertEq(last, 25, "lastCompleted never regresses");
    }

    /// @dev In every phase the front-loaded streak is the streak the readers show plus the pass
    ///      levels above `lastCompleted`, so a level the run already recorded is not added again and
    ///      the run never gains more than the span. A lapsed run lies below the whole span and
    ///      restarts at it. `lastCompleted` is drawn within three levels either side of the current
    ///      one, where the alive-or-lapsed rule decides.
    function testFuzz_FrontLoadAddsTheUnrecordedPassLevelsToTheReadersStreak(
        uint24 lvl, bool jackpot, bool transition, uint24 behind, uint24 streak, uint24 span
    ) public {
        lvl = uint24(bound(lvl, 0, 1_000_000));
        behind = uint24(bound(behind, 0, 6));
        uint24 lastCompleted = lvl + 3 > behind ? lvl + 3 - behind : 0;
        streak = lastCompleted == 0 ? 0 : uint24(bound(streak, 1, 1_000_000));
        span = uint24(bound(span, 1, 100));
        h.configure(lvl, jackpot, transition);

        uint24 horizon = lvl + 100;
        (uint24 loaded, uint24 last) = h.frontLoad(lastCompleted, streak, horizon, span);

        uint256 unrecorded;
        for (uint256 l = uint256(horizon) - span + 1; l <= horizon; ++l) {
            if (l > lastCompleted) ++unrecorded;
        }
        uint256 readers = h.effective(lastCompleted, streak);
        assertEq(loaded, readers + unrecorded, "readers' streak plus the unrecorded pass levels");
        assertEq(last, horizon, "lastCompleted moves to the pass horizon");
    }

    /// @dev A mint at the routed level that is the pass's first level, recorded before or after a
    ///      pass over the next `span` levels, leaves the same streak.
    function testFuzz_MintAndPassOrderGiveTheSameStreak(
        uint24 lvl, bool transition, uint24 behind, uint24 streak, uint24 span
    ) public {
        lvl = uint24(bound(lvl, 0, 1_000_000));
        behind = uint24(bound(behind, 0, 4));
        uint24 lastCompleted = lvl + 1 > behind ? lvl + 1 - behind : 0;
        streak = lastCompleted == 0 ? 0 : uint24(bound(streak, 1, 1_000_000));
        span = uint24(bound(span, 1, 100));
        h.configure(lvl, transition, transition);
        assertEq(h.routed(), lvl + 1, "non-vacuity: the routed level is the pass's first level");

        uint24 through = lvl + span;
        uint24 mintFirst = h.streakAfter(true, lastCompleted, streak, through, span);
        uint24 passFirst = h.streakAfter(false, lastCompleted, streak, through, span);
        assertEq(mintFirst, passFirst, "order-independent");
    }
}
