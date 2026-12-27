// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {QuestStateSeed} from "../helpers/QuestStateSeed.sol";

/// @notice Regression: days covered by an open AFKing run are never billed as missed. During a run
///         the Game makes no Quests call between beginAfking and finalizeAfking, so a manual action
///         that reaches a Quests handler on a later run day (here a self coinflip deposit ->
///         handleFlip -> _questSyncState) must not bill the run's days: held shields, the dormant
///         streak and shieldCenturyHighWater stay put, and finalizeAfking grants no century already
///         credited. Each case compares against the identical run with no manual action (control); the
///         manual run must match it exactly. Full protocol; quest state is seeded once with
///         vm.store to a reachable shape (streak 250, primary completed on the subscribe day,
///         century high-water 2).
contract AfkingMidRunShieldBurn is QuestStateSeed {
    uint256 private _t;
    uint256 private _nonce;

    function setUp() public {
        _deployProtocol();
        _t = block.timestamp + 1 days;
        vm.warp(_t);
        vm.deal(address(game), 5_000_000 ether);
        _finishSubscriptionWindow();
    }

    function _afkingSince(uint32 id) internal view returns (uint256) { return _field(id, 26, 24); }

    // ---- drive helpers (same production path as QuestBoonAfkingStreakLoss) ----
    function _settle(uint256 vrfWord) internal {
        _drainDelivering(vrfWord, 240);
    }

    function _deliverDay() internal {
        uint256 w = uint256(keccak256(abi.encode("reg-afk", _nonce++))) | 1;
        _settle(w ^ 0xF00D);
        _t += 1 days;
        vm.warp(_t);
        _settle(w);
        _settle(uint256(keccak256(abi.encode("reg-afk-c", w))) | 1);
        vm.startPrank(makeAddr("deliver_opener"));
        _mineAll(64);
        vm.stopPrank();
    }

    /// @dev Subscribe on day S, deliver 3 run days, then (optionally) one manual coinflip deposit,
    ///      then cancel. Returns the post-finalize shields / high-water / streak.
    function _scenario(address p, uint8 shieldsHeld, bool manual)
        internal returns (uint256 shieldsAfter, uint256 hwAfter, uint256 streakAfter, uint256 midShields, uint256 midHw)
    {
        uint32 id = _giveWalletId(p);
        uint24 s = uint24(game.currentDayView_g542950());
        // Primary completed on day `s`; century high-water = streak / 100.
        _seedQuestState(id, s, 250, 2, shieldsHeld);

        vm.deal(address(this), 50 ether);
        game.depositAfkingFunding{value: 50 ether}(id);
        uint256 seat = _grantSeat(p);
        vm.prank(p);
        game.subscribe(0, false, 1, seat);
        assertEq(_afkingSince(id), s, "run started on S");
        assertEq(_shields(id), shieldsHeld, "beginAfking billed nothing");

        _deliverDay();
        _deliverDay();
        _deliverDay();
        assertGt(uint256(game.currentDayView_g542950()), uint256(s) + 2, "run covers >= 2 later days");
        assertEq(_shields(id), shieldsHeld, "the run itself never touches Quests");

        if (manual) _selfDeposit(p, 1_000);
        midShields = _shields(id);
        midHw = _highWater(id);

        vm.prank(p);
        game.subscribe(0, false, 0, 0); // cancel -> finalizeAfking
        assertEq(_afkingSince(id), 0, "finalized");
        shieldsAfter = _shields(id);
        hwAfter = _highWater(id);
        streakAfter = _streak(id);
    }

    /// Case A: shields held through the run stay held; a mid-run manual action burns none.
    function test_MidRunManualActionBurnsNoShield() public {
        address p = makeAddr("afk_shield_holder");
        uint256 snap = vm.snapshotState();
        (uint256 cShields, uint256 cHw, uint256 cStreak,,) = _scenario(p, 5, false);
        assertTrue(vm.revertToState(snap));
        (uint256 mShields, uint256 mHw, uint256 mStreak, uint256 midShields, uint256 midHw) = _scenario(p, 5, true);

        assertEq(cShields, 5, "control keeps all 5 shields");
        assertEq(midShields, 5, "a mid-run manual action bills no run-covered day");
        assertEq(midHw, cHw, "mid-run high-water untouched");
        assertEq(mShields, cShields, "same shields as the control after finalize");
        assertEq(mStreak, cStreak, "finalized streak identical: the run covered those days");
        assertEq(mHw, cHw, "high-water identical");
    }

    /// Case B: no shields. The mid-run manual action neither zeroes the dormant streak's century
    /// high-water nor lets finalize re-grant centuries already credited before the run.
    function test_MidRunManualActionKeepsHighWaterAndGrantsNoCentury() public {
        address p = makeAddr("afk_no_shield");
        uint256 snap = vm.snapshotState();
        (uint256 cShields, uint256 cHw, uint256 cStreak,,) = _scenario(p, 0, false);
        assertTrue(vm.revertToState(snap));
        (uint256 mShields, uint256 mHw, uint256 mStreak, uint256 midShields, uint256 midHw) = _scenario(p, 0, true);

        assertEq(cShields, 0, "control: centuries 1-2 already credited, nothing new");
        assertEq(cHw, 2, "control: high-water stays at century 2");
        assertEq(midHw, 2, "mid-run high-water untouched by the manual action");
        assertEq(midShields, 0);
        assertEq(mStreak, cStreak, "same finalized streak");
        assertEq(mHw, cHw, "same high-water after finalize");
        assertEq(mShields, cShields, "no re-granted century shields");
    }
}
