// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {QaSlots} from "../helpers/QaSlots.sol";

import {OneSettleDayFixture} from "./helpers/CompleteDayFixtures.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {GameSlotKeys} from "../helpers/GameSlots.sol";

/// @title QuestBoonAfkingStreakLossTest -- the activity-boon streak award reaches a live AFKing run
///
/// @notice The activity boon (box opens, including an AFKing open, and the deity gift) goes through
///         `_creditActivity` (GameBoonActions), which runs as the GAME and calls
///         `quests.awardQuestStreakBonus(id, amount, currentDay)`. That entry is `onlyGame`, so the test
///         pranks the GAME into it with the player holding a live run: the same call the boon makes.
///
/// @notice While afking, the manual `state.streak` is dormant: `finalizeAfking` overwrites it with the
///         Game-computed earned streak. The bonus therefore goes to the run's checkpoint streak, and no
///         century shield is granted off the dormant value.
///
/// @dev The checkpoint streak is the 16 bits at bit 69 of the subscriber lane. The manual quest streak and
///      shield are read from the packed `questPlayerState` word.
contract QuestBoonAfkingStreakLossTest is OneSettleDayFixture {
    // -------------------------------------------------------------------------
    // questPlayerState packed-field byte offsets
    // -------------------------------------------------------------------------
    /// @dev lastCompletedDay u24 off0, lastActiveDay u24 off3, lastSyncDay u24 off6, streak u16 off9,
    ///      baseStreak u16 off11, shieldCenturyHighWater u8 off13, ..., completionMask u8 off24, streakShield u8 off25,
    ///      afkingSince u24 off26 (PlayerQuestState single-slot pack).
    uint256 private constant QUESTSTATE_SLOT = QaSlots.STATE;
    uint256 private constant OFF_QS_SYNCDAY = 6; // uint24 lastSyncDay
    uint256 private constant OFF_QS_STREAK = 9; // uint16 streak
    uint256 private constant OFF_QS_SHIELD = 25; // uint8 streakShield
    uint256 private constant OFF_QS_HIGHWATER = 13; // uint8 shieldCenturyHighWater

    function setUp() public {
        _deployProtocol();
        _t = block.timestamp + 1 days;
        vm.warp(_t);
        vm.deal(address(game), 5_000_000 ether);
        _finishSubscriptionWindow();
    }

    // =========================================================================
    // Activity-boon streak award during a live afking run
    // =========================================================================

    /// @notice With a player mid afking-run, the activity-boon streak award (`awardQuestStreakBonus` called as
    ///         GAME) goes into the afking sub streak base (recordAfkingSecondary_g3316): the base rises by the
    ///         bonus, the finalized earned streak includes it, and no century shield is granted off the dormant
    ///         manual streak.
    function test_ActivityBoonDuringAfking_RoutesToSubStreakBase_NoOrphanShield() public {
        address p = makeAddr("boon_afker");

        // ---- Arm a live afking run with a manual streak parked just below a century boundary. ----
        // Park the dormant manual streak at 95 (lastSyncDay non-zero, day anchors 0 so _questSyncState skips
        // its decay branch and leaves the value verbatim). The +10 bonus below crosses the 100 century.
        _setManualQuestStreak(p, 95);
        _fundAfkingFor(p, 50 ether);
        _subscribeLootbox(p, 1); // beginAfking: afkingActive = true; snapshots state.streak (95) into the checkpoint streak
        // Deliver one funded day so the run is LIVE (a credited day past the checkpoint) -- the precondition the
        // boon hits via an afking auto-open, and the precondition recordAfkingSecondary_g3316 requires to be non-vacuous.
        _deliverDay(0xB00FA1);
        assertGt(_fixtureEndpointDay(), _checkpointDayOf(p), "non-vacuity: a live afking run grounds the streak-bonus routing path");
        assertTrue(_afkingActiveOf(p), "non-vacuity: quest state marks the player mid afking-run");

        // Snapshot the protocol's pay-the-afker value (the afking sub streak base) BEFORE the bonus.
        uint256 subBaseBefore = _streakLatch16Of(p);
        uint8 shieldBefore = _streakShieldOf(p);
        assertEq(shieldBefore, 0, "non-vacuity: no streak shield held before the bonus");

        // ---- Fire the activity-boon streak award exactly as the boon module reaches it (onlyGame). ----
        // +10 takes the transient manual streak 95 -> 105, crossing the century-100 boundary.
        uint16 amount = 10;
        uint24 currentDay = uint24(game.currentDayView_g542950());
        uint32 pId = game.walletIdOf_g3120(p);
        vm.prank(ContractAddresses.GAME);
        quests.awardQuestStreakBonus(pId, amount, currentDay);

        // ===================================================================
        // (a) The bonus lands on the afking sub streak base, the value that pays the afker.
        // ===================================================================
        uint256 subBaseAfter = _streakLatch16Of(p);
        assertEq(
            subBaseAfter,
            subBaseBefore + amount,
            "(a) the activity-boon bonus reaches the afking sub streak base (the value that pays the afker)"
        );

        // ===================================================================
        // (b) No century shield is granted off the dormant manual streak while afking: the shield is earned
        //     once, off the reconciled value at finalize.
        // ===================================================================
        assertEq(
            _streakShieldOf(p),
            shieldBefore,
            "(b) no century shield is granted off the dormant manual streak while afking"
        );

        // ---- Finalize the run (explicit cancel) and confirm the post-finalize state is consistent. ----
        // The Game-side earned streak finalize will receive = the live afking streak (sub base including the
        // bonus, plus funded delivered days). Read it just before cancel.
        uint256 earnedExpected = _liveAfkingStreakOf(p);
        vm.prank(p);
        game.subscribe(0, false, 0, 0); // explicit cancel -> finalizeAfking

        // finalizeAfking writes the earned streak into the manual `state.streak` (slot off9), read here from
        // the slot.
        uint256 finalizedStreak = _manualStreakSlotOf(p);
        // The bonus rides the sub streak base into the earned streak, so the handback includes it once.
        assertEq(finalizedStreak, earnedExpected, "finalize hands back the earned streak (which now includes the bonus)");
        // The award above synced this day while the manual streak was dormant at 95; the handback rewrites
        // that day's snapshot, so the streak readers show the earned streak at once.
        assertEq(
            uint256(quests.effectiveBaseStreak(pId)),
            finalizedStreak,
            "readers see the handed-back streak the same day"
        );

        // No orphaned/double-credited century shield: the shield count and high-water must be EXACTLY what the
        // finalized streak's century justifies (here streak 106 -> century 1 -> exactly one shield, high-water 1),
        // never inflated by a shield granted off the transient pre-finalize manual streak.
        assertEq(
            uint256(_highWaterOf(p)),
            finalizedStreak / 100,
            "high-water matches the finalized streak's century (no orphan from a discarded transient streak)"
        );
        assertEq(
            uint256(_streakShieldOf(p)),
            finalizedStreak / 100,
            "exactly one century shield per finalized century - no orphaned/double-credited shield from the bonus"
        );
    }

    // =========================================================================
    // Reads
    // =========================================================================

    /// @dev The afking sub streak base: the lane's checkpoint streak.
    function _streakLatch16Of(address who) internal view returns (uint256) {
        (uint256 lane,) = GameSlotKeys.subLane(address(game), game.walletIdOf_g3120(who));
        return (lane >> 69) & 0xffff;
    }

    /// @dev The live afking streak: checkpoint streak plus the credited days past the checkpoint,
    ///      the value the finalize hand-back carries.
    function _liveAfkingStreakOf(address who) internal view returns (uint256) {
        uint256 day = _checkpointDayOf(who);
        uint256 endpoint = _fixtureEndpointDay();
        return _streakLatch16Of(who) + (endpoint > day ? endpoint - day : 0);
    }

    // ---- questPlayerState reads ----

    function _questField(address who, uint256 off, uint256 widthBits) internal view returns (uint256) {
        uint256 pk = uint256(vm.load(address(quests), keccak256(abi.encode(uint256(game.walletIdOf_g3120(who)), QUESTSTATE_SLOT)))) >> (off * 8);
        return pk & ((uint256(1) << widthBits) - 1);
    }

    function _streakShieldOf(address who) internal view returns (uint8) {
        return uint8(_questField(who, OFF_QS_SHIELD, 8));
    }

    function _highWaterOf(address who) internal view returns (uint8) {
        return uint8(_questField(who, OFF_QS_HIGHWATER, 8));
    }

    function _afkingActiveOf(address who) internal view returns (bool) {
        return _questField(who, 26, 24) != 0; // afkingSince u24 off26
    }

    /// @dev The manual quest streak `state.streak` (offset 9) read from the slot -- the
    ///      value finalizeAfking writes back.
    function _manualStreakSlotOf(address who) internal view returns (uint256) {
        return _questField(who, OFF_QS_STREAK, 16);
    }

    // =========================================================================
    // Writers
    // =========================================================================

    /// @dev Park `who`'s dormant manual quest streak at `q` (lastSyncDay non-zero, day anchors 0) so
    ///      _questSyncState skips its decay branch and leaves `q` verbatim, and beginAfking snapshots `q`.
    function _setManualQuestStreak(address who, uint16 q) internal {
        uint32 id = _giveWalletId(who);
        bytes32 slot = keccak256(abi.encode(uint256(id), QUESTSTATE_SLOT));
        uint256 word = (uint256(q) << (OFF_QS_STREAK * 8)) | (uint256(1) << (OFF_QS_SYNCDAY * 8));
        vm.store(address(quests), slot, bytes32(word));
    }
}
