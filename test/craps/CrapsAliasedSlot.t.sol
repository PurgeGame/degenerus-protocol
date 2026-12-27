// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {CrapsBattleStorage} from "../../contracts/storage/CrapsBattleStorage.sol";
import {Vm} from "forge-std/Vm.sol";
import {CrapsViews} from "./CrapsViews.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {BattleHarness, BattleFixture} from "./CrapsBattle.t.sol";

/// @title Aliased bonus-slot entry -- regression
/// @notice `_slotWindow` accepts only the slot that names a window: after decoding, it requires
///         `w.bound == slot`. A slot offset from a real window's slot by a multiple of 2^27 names
///         the same day/period and so the same battle key, and is refused. These pin that: the
///         aliased door reverts, a settled field cannot be paid twice, the scheduled keeper crosses
///         the window, and ordinary real-slot and custom-battle entry both work.
contract CrapsAliasedSlotTest is BattleFixture {
    uint256 internal constant PLAIN_WORD = 40 << 8;
    uint256 internal constant PER = 1;
    uint256 internal constant ALIAS_STRIDE = 1 << 27;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");
    address internal dave = makeAddr("dave");

    function setUp() public {
        _installPins();
        _warpToTableGenesis();
        craps = new BattleHarness();
        _openFirstTableDay(craps, PLAIN_WORD);
    }

    function _seat(address who, uint256 period) internal returns (uint256) {
        vm.prank(who);
        return craps.throwCraps(period, _seven(), 1);
    }

    /// @dev A window is opened and seated. A direct entry on the REAL slot works up to the arm:
    ///      the round-trip check binds only the caller's own slot number. Once armed, a slot offset
    ///      by 2^27 names the same battle key but fails `w.bound == slot`, so every door built on
    ///      `_slotWindow` -- `enterBattle` included -- refuses it.
    function test_aliasedSlotIsNotAWindow() public {
        vm.prank(ContractAddresses.GAME);
        craps.openBonusDay();
        uint64 slot = _slotAt(craps, PER);
        bytes32 key = craps.keyOfSlot(slot);

        _seat(alice, PER);
        _seat(bob, PER);

        // A legitimate entry on the real slot, before the arm, still lands normally.
        uint64 entrantsBeforeCarol = craps.battleOf(key).entrants;
        vm.prank(carol);
        uint256 carolId = craps.enterBattle(slot, _seven(), 1);
        assertEq(carolId >> 64, uint256(slot), "a legitimate real-slot entry must key to that slot");
        assertEq(
            craps.battleOf(key).entrants,
            entrantsBeforeCarol + 1,
            "a legitimate real-slot entry must still join the field"
        );
        assertGt(flip.burned(carol), 0, "carol's legitimate entry was not charged");

        _warpPastClose(PER);
        uint48 index = craps.armWindow(slot);
        _setWord(index, uint256(keccak256("aliased-slot-word")));

        uint64 entrantsArmed = craps.battleOf(key).entrants;

        // ---- the aliased slot ------------------------------------------------------------------
        uint64 alias_ = uint64(uint256(slot) + ALIAS_STRIDE);
        assertLt(uint256(alias_), craps.customSlotBase(), "alias must stay in the bonus lane");

        vm.prank(dave);
        vm.expectRevert(CrapsBattleStorage.NoSuchBattle.selector);
        craps.enterBattle(alias_, _seven(), 1);

        assertEq(craps.battleOf(key).entrants, entrantsArmed, "entrants moved despite the revert");
        assertEq(flip.burned(dave), 0, "dave was charged despite the revert");
    }

    /// @dev The same field, settled once and then walked a second time through the real slot. With
    ///      the alias door shut, nothing outside the finalized field's own cursor can ever hand it
    ///      a fresh seat, so a repeat settle finds nothing left owing and pays nobody. The scheduled
    ///      keeper mineFlip drives, which walks the same slot lane, still crosses the finalized
    ///      window.
    function test_settledWindowPaysOnce() public {
        vm.prank(ContractAddresses.GAME);
        craps.openBonusDay();
        uint64 slot = _slotAt(craps, PER);
        bytes32 key = craps.keyOfSlot(slot);

        _seat(alice, PER);
        _seat(bob, PER);

        _warpPastClose(PER);
        uint48 index = craps.armWindow(slot);
        _setWord(index, uint256(keccak256("settled-window-word")));

        craps.settleSlot(slot);
        CrapsViews.Battle memory done = craps.battleOf(key);
        assertTrue(done.finalized, "fixture: the window did not finalize");
        uint64 entrants0 = done.entrants;
        assertEq(done.resolved, entrants0, "fixture: cursor short of the field");

        uint256 creditedBefore = coinflip.totalCredited();
        uint256 compsBefore = flip.compAccruals();
        uint256 progressiveBefore = craps.progressivePool();

        // ---- settle the real slot a second time ---------------------------------------------
        vm.recordLogs();
        craps.settleSlot(slot);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        CrapsViews.Battle memory again = craps.battleOf(key);

        assertEq(again.resolved, entrants0, "the second walk moved the cursor past a finalized field");
        assertEq(_potsIn(logs).length, 0, "a settled window paid a pot a second time");
        assertEq(coinflip.totalCredited(), creditedBefore, "total credited moved on the second settle");
        assertEq(flip.compAccruals(), compsBefore, "comps accrued on the second settle");
        assertEq(craps.progressivePool(), progressiveBefore, "the progressive pool moved on the second settle");

        // ---- the scheduled keeper is unaffected: it still crosses the finalized window ----------
        (bool progressed,) = _crank(craps);
        assertTrue(progressed, "the keeper did not progress past a finalized window");
    }

    /// @dev A custom battle's slot is its own dictionary key -- `_customTerms` never decodes a
    ///      slot into a day/period pair, so it has no round-trip to fail: a real custom slot takes
    ///      entries.
    function test_customBattleSlotUnaffected() public {
        uint40 close = uint40(vm.getBlockTimestamp() + 1 hours);
        vm.prank(vaultOwner);
        uint64 slot = craps.createBattle(60, 5, 5, 0, close, true, 0);
        assertGe(uint256(slot), craps.customSlotBase(), "a custom battle slot must sit above the custom base");

        vm.prank(carol);
        uint256 betId = craps.enterBattle(slot, _seven(), 1);
        assertEq(betId >> 64, uint256(slot), "the custom entry must key to its own slot");
        assertGt(flip.burned(carol), 0, "the custom entry was not charged");
    }

    // ---- timing cases ------------------------------------------------------------------------
    // The aliased door is shut at every point of a window's life, and the field it would have
    // joined resolves to completion on its armed head count, so no late seat can leave a window
    // partly walked.

    function _armedWindow() internal returns (uint64 slot, bytes32 key, uint48 index) {
        vm.prank(ContractAddresses.GAME);
        craps.openBonusDay();
        slot = _slotAt(craps, PER);
        key = craps.keyOfSlot(slot);
        _seat(alice, PER);
        _seat(bob, PER);
        _warpPastClose(PER);
        index = craps.armWindow(slot);
    }

    function _aliasReverts(uint64 slot, bytes4 reason) internal {
        uint64 alias_ = uint64(uint256(slot) + ALIAS_STRIDE);
        assertLt(uint256(alias_), craps.customSlotBase(), "alias must stay in the bonus lane");
        vm.prank(dave);
        vm.expectRevert(reason);
        craps.enterBattle(alias_, _seven(), 1);
        assertEq(flip.burned(dave), 0, "dave was charged despite the revert");
    }

    function _settlesWhole(uint64 slot, bytes32 key, uint64 entrants) internal {
        craps.settleSlot(slot);
        CrapsViews.Battle memory b = craps.battleOf(key);
        assertEq(b.entrants, entrants, "the field grew after the arm");
        assertEq(b.resolved, entrants, "the field did not resolve to its armed head count");
        assertTrue(b.finalized, "the field did not finalize");
    }

    /// @dev (c) Shut, word not yet delivered: the alias is refused, and once the word lands the
    ///      field settles on exactly the seats it had when armed.
    function test_aliasRefusedWhileWordPending() public {
        (uint64 slot, bytes32 key, uint48 index) = _armedWindow();
        uint64 entrants = craps.battleOf(key).entrants;
        _aliasReverts(slot, CrapsBattleStorage.NoSuchBattle.selector);
        _setWord(index, uint256(keccak256("pending-word")));
        _settlesWhole(slot, key, entrants);
        (bool progressed,) = _crank(craps);
        assertTrue(progressed, "the keeper did not cross the settled window");
    }

    /// @dev (a) Shut, word public, field not yet walked: neither the alias nor the window's own
    ///      slot takes a seat, so a board chosen against the known dice has no way in.
    function test_aliasRefusedWithWordPublicBeforeSettlement() public {
        (uint64 slot, bytes32 key, uint48 index) = _armedWindow();
        _setWord(index, uint256(keccak256("public-word")));
        uint64 entrants = craps.battleOf(key).entrants;
        _aliasReverts(slot, CrapsBattleStorage.NoSuchBattle.selector);
        vm.prank(carol);
        vm.expectRevert(CrapsBattleStorage.BonusPeriodSpent.selector);
        craps.enterBattle(slot, _seven(), 1);
        _settlesWhole(slot, key, entrants);
    }

    /// @dev (b) Fully settled: the alias is refused and the finalized field is untouched.
    function test_aliasRefusedAfterFinalization() public {
        (uint64 slot, bytes32 key, uint48 index) = _armedWindow();
        _setWord(index, uint256(keccak256("final-word")));
        uint64 entrants = craps.battleOf(key).entrants;
        _settlesWhole(slot, key, entrants);
        _aliasReverts(slot, CrapsBattleStorage.NoSuchBattle.selector);
        CrapsViews.Battle memory b = craps.battleOf(key);
        assertEq(b.entrants, entrants, "a finalized field grew");
        assertEq(b.resolved, entrants, "a finalized field's cursor moved");
        assertTrue(b.finalized, "a finalized field reopened");
    }

    /// @dev The jackpot remainders: the day's jackpot window admits only its exact slot, and the
    ///      detached remainder admits nothing, so their aliases fail at the joinability test.
    function test_jackpotRemainderAliasesRefused() public {
        vm.prank(ContractAddresses.GAME);
        craps.openBonusDay();
        _aliasReverts(_slotAt(craps, 5), CrapsBattleStorage.BonusPeriodSpent.selector);
        _aliasReverts(_slotAt(craps, 6), CrapsBattleStorage.BonusPeriodSpent.selector);
    }
}
