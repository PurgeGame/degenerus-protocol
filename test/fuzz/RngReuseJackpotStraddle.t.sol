// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {CrapsBattleStorage} from "../../contracts/storage/CrapsBattleStorage.sol";

import {DeployProtocol} from "./helpers/DeployProtocol.sol";

/// @title RngReuseJackpotStraddle — a day left unfinished across a wall-day boundary never
///        lends its VRF word to the next day.
///
/// @notice A logical day opens only when its own VRF request goes out, and that request waits
///         for the previous day to complete. So a wall day crossed while day D still holds the
///         lock (jackpot half pending, or stopped before the jackpot-phase entry) finishes D on
///         D's word, and D+1 records a word from a fresh request. The tests also pin the
///         preferred-board freeze across a pending jackpot battle.
contract RngReuseJackpotStraddleTest is DeployProtocol {
    address private buyer;
    uint256 private lastFulfilledReqId;
    uint256 private vrfNonce;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);

        buyer = makeAddr("rngreuse_buyer");
        _giveWalletId(buyer);
        _giveWalletId(address(0xC0FFEE));
        vm.deal(buyer, 1_000_000 ether);
        vm.deal(address(game), 5_000 ether);

        // Subscription funding for any VRF request path (mirrors the RngRetry PoC).
        mockVRF.fundSubscription(1, 1_000 ether);
    }

    // ==================== Tests ====================

    function test_PreferredBoardFrozenAcrossPendingBattleAndMidnight() public {
        vm.prank(buyer); crapsBattle.setPreferredBoard(0, 3);
        uint24 day = _driveToJackpotPendingSet();
        uint256 wordD = game.rngWordForDay(day);
        _assertPreferenceFrozen();
        vm.warp(block.timestamp + 2 days + 1);
        _assertPreferenceFrozen();
        _drainUntilUnlocked();
        assertFalse(game.rngLocked());
        vm.prank(buyer); crapsBattle.setPreferredBoard(0, 0);
        assertEq(crapsBattle.preferredBoardOf(game.walletIdOf_g3120(buyer)), 0);
        // The next logical day must not inherit the revealed pending-battle word. The drain
        // finishes the pending day on its own word and runs on to the wall day's request, so
        // day + 1 takes its word from that request whatever the wall clock says.
        assertTrue(game.rngWordForDay(day + 1) != wordD, "the next day never inherits the pending day's word");
    }

    function _assertPreferenceFrozen() private {
        assertTrue(game.rngLocked());
        uint32 saved = crapsBattle.preferredBoardOf(game.walletIdOf_g3120(buyer));
        vm.prank(buyer); vm.expectRevert(CrapsBattleStorage.BetLocked.selector);
        crapsBattle.setPreferredBoard(0, saved == 0 ? 3 : 0);
        // A fresh wallet cannot initialize even the random board during the commitment.
        vm.prank(address(0xC0FFEE)); vm.expectRevert(CrapsBattleStorage.BetLocked.selector);
        crapsBattle.setPreferredBoard(0, 0);
    }


    function testControl_PendingCompletedSameDay_FreshWordNextDay() public {
        uint24 D = _driveToJackpotPendingSet();
        uint256 wordD = game.rngWordForDay(D);
        emit log_named_uint("[control] jackpot pending-set on day", D);
        emit log_named_uint("[control] rngWordForDay(D)", wordD);
        assertTrue(wordD != 0, "control: day D word must be recorded at pending-set");
        assertTrue(game.rngLocked(), "control: still locked at pending-set (no unlock yet)");

        // COMPLETE the deferred settlement (and any phase transition) SAME-DAY:
        // drain until the day fully unlocks. No wall-day straddle.
        _drainUntilUnlocked();
        assertTrue(!game.rngLocked(), "control: day D must fully unlock same-day");
        assertEq(game.currentDayView_g542950(), D, "control: still day D after same-day completion");

        // Cross the wall-day and run the next day normally: it must request a FRESH word.
        vm.warp(block.timestamp + 1 days + 1);
        // The wall clock creates no logical day: day D+1 exists only once D has completed and its request goes out.
        assertEq(game.currentDayView_g542950(), D, "control: the wall clock alone adds no logical day");
        uint24 D1 = D + 1;
        uint256 wordD1 = _advanceUntilWordRecorded(D1); // fulfills the fresh request

        emit log_named_uint("[control] rngWordForDay(D+1)", wordD1);
        assertTrue(wordD1 != 0, "control: day D+1 word must be recorded");
        assertTrue(
            wordD1 != wordD,
            "control: completing the pending same-day -> D+1 gets a FRESH, distinct VRF word"
        );
    }

    /// @notice A wall day crossed with the pending jackpot half unfinished does not hand day D's
    ///         word to D+1: D completes on its own word, then D+1 records a word from its own
    ///         request.
    function testFix_PendingStraddle_DPlus1GetsFreshWord() public {
        uint24 D = _driveToJackpotPendingSet();
        uint256 wordD = game.rngWordForDay(D);
        emit log_named_uint("[pending] jackpot pending-set on day", D);
        emit log_named_uint("[pending] rngWordForDay(D)", wordD);
        assertTrue(wordD != 0, "day D word must be recorded at pending-set");
        assertTrue(game.rngLocked(), "still locked at pending-set (pending NOT completed)");

        // STRADDLE: cross the wall-day WITHOUT completing the deferred settlement.
        vm.warp(block.timestamp + 1 days + 1);
        assertEq(game.currentDayView_g542950(), D, "the wall clock alone adds no logical day");
        uint24 D1 = D + 1;

        // Advance + fulfill: day D completes (deferred half on wordD), then D+1 asks fresh.
        uint256 wordD1 = _advanceUntilWordRecorded(D1);

        emit log_named_uint("[pending] rngWordForDay(D+1)", wordD1);
        assertTrue(wordD1 != 0, "no orphan: day D+1 still gets a word written");
        assertTrue(
            wordD1 != wordD,
            "day D+1 gets a fresh word, not day D's"
        );
    }

    /// @notice The same holds at a break point with no jackpot pending: day D's transition word
    ///         is applied and the lock is held, before the consolidation that enters the jackpot
    ///         phase. The pending flag's only writer, the fresh daily jackpot leg, has not run.
    function testFix_TransitionStraddle_DPlus1GetsFreshWord() public {
        // The checkpoint is the day's last step before the jackpot entry: the transition word is
        // applied, the lock is held and the pending flag is false. The engine can compose the
        // entry with the first jackpot stages in one call, so the drive snapshots each step and
        // rolls back the one that enters.
        _driveToTransitionCheckpoint();
        uint24 D = game.currentDayView_g542950();
        uint256 wordD = game.rngWordForDay(D);
        emit log_named_uint("[transition] entered jackpot on day", D);
        emit log_named_uint("[transition] rngWordForDay(D)", wordD);
        assertTrue(wordD != 0, "transition: day D word applied at jackpot entry");
        assertTrue(game.rngLocked(), "transition: not unlocked at jackpot entry");
        assertFalse(_pendingSet(), "transition: the pending flag is false at this break point");

        // STRADDLE across the wall-day WITHOUT completing/sealing the day.
        vm.warp(block.timestamp + 1 days + 1);
        assertEq(game.currentDayView_g542950(), D, "transition: the wall clock alone adds no logical day");
        uint24 D1 = D + 1;
        // Advance + fulfill: day D's jackpot sequence runs on wordD, then the wall day
        // requests its own fresh word.
        uint256 wordD1 = _advanceUntilWordRecorded(D1);
        assertTrue(game.jackpotPhase(), "transition: day D entered the jackpot phase on its own word");

        emit log_named_uint("[transition] rngWordForDay(D+1)", wordD1);
        assertTrue(wordD1 != 0, "transition: no orphan - day D+1 word recorded");
        assertTrue(
            wordD1 != wordD,
            "with nothing pending, day D+1 still gets a fresh word, not day D's"
        );
    }

    // ==================== Drive helpers ====================

    /// @dev slot 0 byte 22: dailyJackpotCoinTicketsPending (golden layout).
    uint256 private constant PENDING_BIT = 176;
    bytes4 private constant INSUFFICIENT_GAS = bytes4(keccak256("InsufficientExecutionGas()"));

    /// @dev One engine step at the smallest of three allowances that admits the next chunk. The
    ///      engine keeps admitting chunks while the allowance covers the next declared bound, so
    ///      an unbounded call runs a whole jackpot day; small allowances stop between stages.
    ///      Returns false when the engine has nothing to do now (NoWork / RngNotReady).
    function _step() internal returns (bool) {
        uint256[3] memory allowances = [uint256(1_500_000), 4_500_000, 8_700_000];
        for (uint256 k; k < 3; ++k) {
            (bool ok, bytes memory err) =
                address(game).call{gas: allowances[k]}(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (ok) return true;
            if (err.length == 0 || (err.length == 4 && bytes4(err) == INSUFFICIENT_GAS)) continue;
            return false;
        }
        (bool okFull, ) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
        return okFull;
    }

    function _pendingSet() internal view returns (bool) {
        return (uint256(vm.load(address(game), bytes32(0))) >> PENDING_BIT) & 1 != 0;
    }

    /// @notice Drive the game from genesis into the jackpot phase, then advance
    ///         until the daily-jackpot pending is set (STAGE_JACKPOT_DAILY_STARTED)
    ///         — i.e. the deferred coin/ticket settlement is queued but NOT yet
    ///         completed and NOT unlocked. Returns that day's index.
    function _driveToJackpotPendingSet() internal returns (uint24) {
        _driveToJackpotPhase();

        for (uint256 i = 0; i < 400; i++) {
            require(!game.gameOver(), "gameOver before jackpot pending-set");
            require(game.jackpotPhase(), "left jackpot phase before pending-set");
            if (_pendingSet() && game.rngLocked()) return game.currentDayView_g542950();

            _fulfillVrf();
            if (!_step()) {
                // Day fully drained / no work yet: move to the next wall-day.
                vm.warp(block.timestamp + 1 days + 1);
            }
        }
        revert("did not reach jackpot pending-set");
    }

    /// @notice Drive to the transition day's last checkpoint before the jackpot entry: the
    ///         last-purchase transition word is applied under the lock and the next engine step
    ///         runs the consolidation that enters the jackpot phase. Each step on that day runs
    ///         from a snapshot; the step that would enter the jackpot phase is rolled back.
    function _driveToTransitionCheckpoint() internal {
        for (uint256 i = 0; i < 4000; i++) {
            require(!game.gameOver(), "gameOver before jackpot phase");
            require(!game.jackpotPhase(), "passed the transition checkpoint");
            _fulfillVrf();
            (, , bool lpd, bool locked, ) = game.purchaseInfo_g1027();
            if (lpd && locked && game.rngWordForDay(game.currentDayView_g542950()) != 0) {
                uint256 snap = vm.snapshotState();
                bool stepped = _step();
                if (game.jackpotPhase()) {
                    vm.revertToState(snap);
                    return;
                }
                vm.deleteStateSnapshot(snap);
                if (stepped) continue;
            }
            if (!_step()) {
                vm.warp(block.timestamp + 1 days + 1);
                _raiseNextPool(49.9 ether);
                _tryBuyTickets(buyer, 4000, 10 ether);
            }
        }
        revert("did not reach the transition checkpoint");
    }

    /// @notice Drive purchase phase to target, transition, until jackpotPhase() == true.
    function _driveToJackpotPhase() internal {
        for (uint256 i = 0; i < 4000; i++) {
            require(!game.gameOver(), "gameOver before jackpot phase");
            if (game.jackpotPhase()) return;

            _fulfillVrf();
            if (!_step()) {
                // Next wall-day: seed the next pool over target + buy so the level
                // transition (→ jackpot phase) happens promptly.
                vm.warp(block.timestamp + 1 days + 1);
                _raiseNextPool(49.9 ether);
                _tryBuyTickets(buyer, 4000, 10 ether);
            }
        }
        revert("did not reach jackpot phase");
    }

    /// @notice Advance + fulfill within the current day until RNG unlocks
    ///         (pending completed and any phase transition drained).
    function _drainUntilUnlocked() internal {
        for (uint256 i = 0; i < 120; i++) {
            if (!game.rngLocked()) return;
            _fulfillVrf();
            (bool ok, ) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) return;
        }
    }

    /// @notice Advance + fulfill until rngWordForDay(day) is recorded (control: D+1 wants a fresh word).
    function _advanceUntilWordRecorded(uint24 day) internal returns (uint256) {
        for (uint256 i = 0; i < 120; i++) {
            if (game.rngWordForDay(day) != 0) break;
            _fulfillVrf();
            (bool ok, ) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }
        return game.rngWordForDay(day);
    }

    // ==================== Low-level helpers ====================

    /// @dev Fulfill the latest pending VRF request with a UNIQUE word per request
    ///      (so distinct days legitimately get distinct words — keyed on reqId+nonce).
    function _fulfillVrf() internal {
        if (game.rngLocked()) _assertPreferenceFrozen();
        uint256 reqId = mockVRF.lastRequestId();
        if (reqId == 0 || reqId == lastFulfilledReqId) return;
        (, , bool fulfilled) = mockVRF.pendingRequests(reqId);
        if (fulfilled) {
            lastFulfilledReqId = reqId;
            return;
        }
        vrfNonce++;
        uint256 w = uint256(keccak256(abi.encode("v60-rngreuse-vrf", reqId, vrfNonce)));
        if (w == 0) w = 1;
        mockVRF.fulfillRandomWords(reqId, w);
        if (game.rngLocked()) _assertPreferenceFrozen();
        lastFulfilledReqId = reqId;
    }
}
