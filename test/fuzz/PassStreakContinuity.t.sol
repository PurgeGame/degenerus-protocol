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
        uint256 data = _withPassStreakFrontLoad(_pack(lastCompleted, streak), throughLevel, levelsToAdd);
        newStreak = uint24((data >> BitPackingLib.LEVEL_STREAK_SHIFT) & BitPackingLib.MASK_24);
        newLastCompleted =
            uint24((data >> BitPackingLib.MINT_STREAK_LAST_COMPLETED_SHIFT) & BitPackingLib.MASK_24);
    }

    function _pack(uint24 lastCompleted, uint24 streak) private pure returns (uint256) {
        return (uint256(lastCompleted) << BitPackingLib.MINT_STREAK_LAST_COMPLETED_SHIFT)
            | (uint256(streak) << BitPackingLib.LEVEL_STREAK_SHIFT);
    }
}

/// @notice A pass front-loads the mint streak onto the run the streak readers show: a run still
///         alive at the routed ticket level is extended by the pass span, a lapsed one starts over
///         at that span. A pass bought while a level's own window is still open continues the run;
///         one bought after that window closed unminted does not revive it.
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
    }

    /// @dev In every phase the front-loaded streak is the streak the readers show plus the span.
    ///      `lastCompleted` is drawn within three levels either side of the current one, where the
    ///      alive-or-lapsed rule decides.
    function testFuzz_FrontLoadAddsTheSpanToTheReadersStreak(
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

        assertEq(loaded, uint256(h.effective(lastCompleted, streak)) + span, "readers' streak plus the span");
        assertEq(last, horizon > lastCompleted ? horizon : lastCompleted, "lastCompleted never regresses");
    }
}
