// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {claimableBalance} from "../helpers/ClaimableBalance.sol";
import {OneSettleDayFixture} from "./helpers/CompleteDayFixtures.sol";
import {OpenVrfRequest} from "../helpers/OpenVrfRequest.sol";
import {activityScoreOf} from "../helpers/ActivityScoreOf.sol";
import {GameSlotKeys} from "../helpers/GameSlots.sol";

/// @title ActivityScorePointFloorTest -- proves the whole-point activity score's sole sub-point leg
///        (the quest streak) floors at `floor(questStreak/2)`, and that the manual quest streak and the
///        live afking-run streak base feed the score through ONE exact integer path with afking-XOR-manual
///        exclusivity.
///
/// @notice The score is whole points end-to-end; the only place precision is intentionally dropped is
///   the quest-streak leg (`bonusPoints += questStreak / 2`, DegenerusGameMintStreakUtils._playerActivityScoreAt).
///   A round-half-up policy (5 -> 3) or a 0.5-pt-granular representation would diverge from the floored value
///   asserted here, so each assertion fails-without the shipped floor.
///
/// @dev Drives `game.playerActivityScore` (the public getter reaching `_playerActivityScoreAt`) against a
///   fresh fixture where a player's ONLY score contributor is a known quest streak: at deploy `level == 0`,
///   so `_mintCountBonusPoints` returns 0 and the affiliate cached leg reads 0, a fresh player carries no
///   deity pass / whale pass / curse, and `_mintStreakEffectiveFromPacked` returns 0 — the quest leg is the
///   whole score. The manual streak is reached by writing `questPlayerState[player]` directly (the same
///   decay-aware value `effectiveBaseStreakAndAfking` reads), with the day anchors left 0 so the decay branch
///   is inert and `state.streak` reads straight through.
contract ActivityScorePointFloorTest is OneSettleDayFixture {
    /// @dev A deity-passed player with no quest streak scores exactly 50 + 25 + 80 = 155 points (the deity
    ///      base plus the deity activity bonus), with zero affiliate/whale/curse contribution — so the quest
    ///      leg of a deity afker's score is precisely `score - 155`.
    uint256 private constant DEITY_BASELINE_POINTS = 155;

    function setUp() public {
        _deployProtocol();
        _t = block.timestamp + 1 days;
        vm.warp(_t);
        vm.deal(address(game), 5_000_000 ether);
        _finishSubscriptionWindow();
    }

    // =========================================================================
    // The quest-streak floor rule
    // =========================================================================

    /// @notice End-to-end, the public `playerActivityScore` quest leg is exactly `floor(questStreak/2)`.
    ///         A fresh player whose sole contributor is a manual quest streak of an ODD value reads back a
    ///         clean whole-point score that drops the trailing half-point: streak 7 -> score 3 (not 3.5, not
    ///         the round-half-up 4). The even-vs-odd differences (6 vs 7 -> +0, 8 vs 9 -> +0, 8 vs 10 -> +1)
    ///         independently witness that the odd half-point never reaches the score.
    function test_QuestStreakLegIsoEndToEnd() public {
        // Non-vacuity: a fresh player has a zero score, so any streak contribution stands alone.
        address fresh = makeAddr("floor_fresh");
        assertEq(activityScoreOf(address(game), fresh), 0, "fresh player has no score contributor (quest leg isolated)");

        // Odd streak 7: the score is exactly floor(7/2) = 3. A 0.5-pt-granular score (3.5-equivalent) or a
        // round-half-up score (4) would not equal 3.
        address odd = makeAddr("floor_odd7");
        _seedQuestStreak(odd, 7);
        assertEq(_effectiveStreakSeenByScore(odd), 7, "the score reads the driven manual streak of 7");
        assertEq(activityScoreOf(address(game), odd), 3, "odd streak 7 -> clean whole-point score floor(7/2) = 3");

        // Even/odd difference pairs: the odd member contributes the SAME points as the even one below it
        // (the half-point is dropped), and a +2 streak step adds exactly one point.
        address e6 = makeAddr("floor_e6");
        address o7 = makeAddr("floor_o7");
        address e8 = makeAddr("floor_e8");
        address o9 = makeAddr("floor_o9");
        address e10 = makeAddr("floor_e10");
        _seedQuestStreak(e6, 6);
        _seedQuestStreak(o7, 7);
        _seedQuestStreak(e8, 8);
        _seedQuestStreak(o9, 9);
        _seedQuestStreak(e10, 10);

        uint256 s6 = activityScoreOf(address(game), e6);
        uint256 s7 = activityScoreOf(address(game), o7);
        uint256 s8 = activityScoreOf(address(game), e8);
        uint256 s9 = activityScoreOf(address(game), o9);
        uint256 s10 = activityScoreOf(address(game), e10);

        assertEq(s7 - s6, 0, "6 vs 7: the odd half-point is dropped (floor(7/2) - floor(6/2) == 0)");
        assertEq(s9 - s8, 0, "8 vs 9: the odd half-point is dropped (floor(9/2) - floor(8/2) == 0)");
        assertEq(s10 - s8, 1, "8 vs 10: a +2 streak step adds exactly one whole point");
    }

    // =========================================================================
    // Shared drive helpers
    // =========================================================================

    /// @dev The effective quest streak the activity score reads for `player` — the same value
    ///      `_effectiveQuestStreak` resolves (manual for a non-afker, live compute-on-read for an afker).
    function _effectiveStreakSeenByScore(address player) internal view returns (uint32 streak) {
        (streak, ) = quests.effectiveBaseStreakAndAfking_g1521(game.walletIdOf_g3120(player), _fixtureGameDay());
    }

    // =========================================================================
    // The single exact integer streak path + afking-XOR-manual exclusivity
    // =========================================================================

    /// @notice The live run supplies the quest leg, then funding eviction hands the earned
    ///         streak to the manual decay system. Exactly one source is scored at either point.
    function test_LiveAfkingStreakFeedsScore_XOR() public {
        address p = makeAddr("xor_afker");
        uint16 manualStreak = 4; // dormant manual: floors to 2, distinct from the live value's floor
        _seedQuestStreak(p, manualStreak);
        GameSlotKeys.grantDeityBit(address(game), game.walletIdOf_g3120(p));
        _fundAfkingFor(p, 400 ether);
        _subscribeLootbox(p, 1);

        // Deliver funded days until the live compute-on-read streak reaches an ODD value >= 9, then read the
        // score while the run is still live (the delivery covers the current day, so covered + 1 >= today).
        uint32 liveStreak;
        uint256 liveScore;
        bool reachedLive;
        for (uint256 d; d < 16; d++) {
            _deliverDay(uint256(keccak256(abi.encode("xor_dd", d))) | 1);
            liveStreak = GameSlotKeys.liveAfkingStreak(address(game), game.walletIdOf_g3120(p));
            if (liveStreak >= 9 && liveStreak % 2 == 1) {
                liveScore = activityScoreOf(address(game), p);
                reachedLive = true;
                break;
            }
        }
        assertTrue(reachedLive, "non-vacuity: the run reached a live odd streak >= 9");

        // LIVE: the score reads the live afking value, not the manual snapshot. live=9 -> floor(9/2)=4, which
        // differs from the manual fallback floor(4/2)=2, so this distinguishes the two sources.
        assertEq(liveScore - DEITY_BASELINE_POINTS, uint256(liveStreak) / 2, "live: the quest leg is floor(liveAfkingStreak/2)");
        assertEq(liveScore - DEITY_BASELINE_POINTS, 4, "live: floor(9/2) = 4 (the live source, not the manual floor(4/2)=2)");

        // Remove funding and seal three real days: eviction finalizes the run, and the
        // returned manual streak follows the rolled-day decay rule.
        _skipDaysNoDelivery(p, 0x0DECA1);
        _skipDaysNoDelivery(p, 0x0DECA2);
        _skipDaysNoDelivery(p, 0x0DECA3);
        assertEq(GameSlotKeys.liveAfkingStreak(address(game), game.walletIdOf_g3120(p)), 0, "the run decayed (live afking streak read is 0 after a missed funded day)");

        (uint32 manualAfter, bool afking) = quests.effectiveBaseStreakAndAfking_g1521(game.walletIdOf_g3120(p), _fixtureGameDay());
        assertFalse(afking, "the underfunded run handed back to manual quests");
        uint256 postScore = activityScoreOf(address(game), p);
        assertEq(postScore - DEITY_BASELINE_POINTS, uint256(manualAfter) / 2,
            "post-eviction: only the decay-aware manual quest leg contributes");

    }

    // =========================================================================
    // Afking-run drive helpers
    // =========================================================================

    function _isMember(address player) internal view returns (bool) {
        (, uint256 position1) = GameSlotKeys.subLane(address(game), game.walletIdOf_g3120(player));
        return position1 != 0;
    }

    /// @dev Warp forward one simulated day WITHOUT delivering a buy — manufactures the decay gap.
    function _skipDaysNoDelivery(address player, uint256 vrfWord) internal {
        // Removing prepaid ETH (and any jackpot credit) makes the daily buy actually skip.
        uint256 funded = game.afkingFundingOf(player);
        vm.prank(player);
        game.withdrawAfkingFunding(0, funded);
        if (claimableBalance(game, player) != 0) { // the 1-wei sentinel alone is not claimable
            vm.prank(player);
            game.claimClaimable(0);
        }
        uint256 w = uint256(keccak256(abi.encode("skip", vrfWord, _deliverNonce++))) | 1;
        _runStageNewDay(w);
        _settleGame(uint256(keccak256(abi.encode("skipc", w))) | 1);
        assertFalse(_isMember(player), "non-vacuity: the unfunded run expired at the pass");
    }

    function _settleGame(uint256 vrfWord) internal override {
        for (uint256 d; d < 240; d++) {
            if (_daySealed()) return;
            _fulfillPending(vrfWord);
            if (_daySealed()) return;
            game.mineRun(0);
            _fulfillPending(vrfWord);
        }
    }

    /// @dev A false advance hint can mean the read cohort must drain first.
    function _daySealed() internal view returns (bool) {
        uint24 sealedDay = uint24(uint256(vm.load(address(game), bytes32(uint256(0)))) >> 24);
        return game.currentDayView_g542950() == sealedDay && !game.advanceDue() && !game.rngLocked();
    }

    function _fulfillPending(uint256 vrfWord) internal {
        OpenVrfRequest.answer(mockVRF, vrfWord);
    }
}
