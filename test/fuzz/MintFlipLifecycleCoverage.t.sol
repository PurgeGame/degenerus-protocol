// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {StageDayFixture} from "./helpers/CompleteDayFixtures.sol";
import {OpenVrfRequest} from "../helpers/OpenVrfRequest.sol";
import {Vm} from "forge-std/Vm.sol";
import {GameSlotKeys} from "../helpers/GameSlots.sol";

/// @title MintFlipLifecycleCoverage -- the mineFlip afking lifecycle invariant: every subscriber is
///        STAMPED an afking box each day (the buy/stamp leg), then after the day's RNG/jackpot work
///        every stamped box is OPENED (the open leg), and `mineFlip()` signals `NoWork()` ONLY once
///        both legs are fully drained. No subscriber is ever permanently skipped by either cursor leg.
///
/// @notice The two cursor legs, each proven non-stranding here:
///   - STAMP/BUY leg (GameAfkingModule `runSubscriberWork_g6352`, cursor `_subCursor`): once per
///     daily request the miner pins `_afkingResetDay = dailyIdx + 1` and resets `_subCursor`,
///     `_subOpenCursor` and `subsFullyProcessed` (GameMiner), then a weight-budgeted walk of the
///     FULL set runs until `subsFullyProcessed`. So every in-set sub is stamped each day.
///   - OPEN leg (mineFlip's Afking stage, GameAfkingModule `runAfkingWork_g8553`, cursor `_subOpenCursor`):
///     a forward walk from the cursor until no box is pending, admitting each box against the
///     call's gas allowance and resuming from the stored cursor across calls. The stage is
///     complete only once the pending box count reaches zero. The HumanBoxes stage
///     (`runHumanBoxWork_g315`) follows it in the fixed engine order.
///   - `mineFlip()` reverts `NoWork()` ONLY when no stage has work — i.e. advance, afking, and
///     human boxes all fully drained.
///
/// @notice A box is openable iff the entry-gate is open (`!rngLockedFlag && !_livenessTriggered`) AND
///   a pending stamped box AND `_recordedDailyWord(stamp day) != 0`.
///
/// @dev N is large enough that the open leg cannot finish in one call at the keeper allowance, so the
///   cursor resumes mid-set (the load-bearing condition for the open leg's resume property — proven
///   explicitly in `test_OpenLegSpansMultipleCalls`).
///   The full day cycle is driven through the production engine (mineFlip only);
///   per-sub state is read from the packed subscriber lanes. Test-only: ZERO contracts/*.sol mutation.
contract MintFlipLifecycleCoverage is StageDayFixture {
    // -------------------------------------------------------------------------
    // Game-resident packed byte offsets
    // -------------------------------------------------------------------------

    /// @dev subsFullyProcessed lives at slot 0, byte 28 (a bool packed with the level word).
    uint256 private constant SUBS_FULLY_PROCESSED_BYTE = 28;

    function setUp() public {
        _deployProtocol();
        _t = block.timestamp + 1 days;
        vm.warp(_t);
        vm.deal(address(game), 5_000_000 ether);
        _finishSubscriptionWindow();
    }

    // =========================================================================
    // 1 — stamp-then-open full coverage, NoWork only after both legs drained
    // =========================================================================

    /// @notice The headline invariant. With more subs than one keeper call can open, drive ONE full day cycle:
    ///   (a) after the stamp phase, EVERY sub carries a pending box of the active day (full STAMP coverage,
    ///       proving the buy-leg cursor walked the whole [0, len) set with no strand);
    ///   (b) drain the boxes across MULTIPLE mineFlip calls (the open leg spans calls and
    ///       resumes mid-set because each box is admitted against the call's gas allowance);
    ///   (c) after draining, EVERY sub has no pending stamped box (full OPEN coverage,
    ///       proving the open-leg walk reached every sub with no strand);
    ///   (d) ONLY THEN does `mineFlip()` revert `NoWork()` — never while either leg had pending work
    ///       (probed before every engine call of the drain).
    function test_AllSubsStampedThenAllBoxesOpenedBeforeNoWork() public {
        uint256 N = 100; // the open leg must span >= 2 calls at the keeper allowance
        address[] memory subs = _spawnSubs(N, "life_");

        // --- STAMP phase: the new day's subscriber preparation stamps every in-set sub before
        // the day's request; the stamps commit to that request's word. ---
        _stampToRequest(uint256(keccak256("life_stamp")) | 1);

        // (a) FULL STAMP COVERAGE: every sub was stamped this day. The buy-leg cursor reached the set
        // end (subsFullyProcessed) and walked the whole [0, len) set — no sub left unstamped.
        assertTrue(_subsFullyProcessed(), "stamp phase completed (subsFullyProcessed)");
        assertGt(GameSlotKeys.afkingResetDay(address(game)), 0, "non-vacuity: the STAGE stamped a real process day");
        for (uint256 i; i < N; i++) {
            // The box resolves on the session word of the request that commits it, once the
            // stamp day seals.
            assertTrue(_isPending(subs[i]), "post-stamp: every sub carries a pending box committed to the day's request");
        }

        // (b) DRAIN through the keeper across MULTIPLE calls: the day's processing runs in minimal
        // checkpoints (the call that releases the lock opens what its leftover admits), then
        // realistic-allowance keeper calls drain the AFKing backlog, resuming mid-set.
        address keeper = makeAddr("life_keeper");
        uint256 openCalls = _drainDay(subs, keeper, uint256(keccak256("life_stampc")) | 1, true);
        assertGt(openCalls, 1, "load-bearing: draining the set spanned MULTIPLE open calls (cursor resumed mid-set)");

        // (c) FULL OPEN COVERAGE: every sub's box was opened — no stamp left pending.
        for (uint256 i; i < N; i++) {
            assertFalse(_isPending(subs[i]), "OPEN coverage: every stamped box was opened (marker advanced)");
            assertFalse(_isOpenable(subs[i]), "OPEN coverage: no openable box left behind for any sub");
        }

        // (d) NoWork ONLY after every read consumer and trailing cohort is drained.
        _settleIdle(uint256(keccak256("life_idle")));
        require(!game.advanceDue() && !game.rngLocked(), "fixture: still clean -> NoWork is the genuine drained signal");
        // The crank has a craps arm, so a NoWork probe has to quiet the table too or it is
        // asserting an idleness it never set up.
        _quietCrapsTable();
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSignature("NoWork()"));
        game.mineRun(0);
    }

    /// @notice Load-bearing isolation: prove a SINGLE bounded mineFlip call does NOT
    ///         drain all N boxes — so the multi-call resume in the headline test is genuinely
    ///         exercised, not vacuously satisfied by a one-shot drain.
    function test_OpenLegSpansMultipleCalls() public {
        uint256 N = 100;
        address[] memory subs = _spawnSubs(N, "span_");
        _stampToRequest(uint256(keccak256("span_stamp")) | 1);
        for (uint256 i; i < N; i++) {
            assertTrue(_isPending(subs[i]), "fixture: each sub carries a pending box");
        }
        _toAfkingStage(uint256(keccak256("span_stampc")) | 1);

        // One bounded engine call (a realistic 2M allowance) cannot clear the
        // AFKing backlog: each box is admitted only while the remaining allowance covers its
        // declared bound.
        uint256 openableBefore = _countOpenable(subs);
        assertGt(openableBefore, 0, "fixture: an AFKing backlog is the next work");
        uint256 openedOne = _openViaValveWith(subs, BOUNDED_OPEN_ALLOWANCE);
        assertGt(openedOne, 0, "non-vacuity: the bounded call opened boxes");
        uint256 myRemaining = _countOpenable(subs);
        assertGt(myRemaining, 0, "load-bearing: a single bounded call left some of my subs UN-opened (multi-call required)");

        // Drain the rest: the open leg resumes the cursor mid-set across calls until every one of
        // my subs is drained.
        for (uint256 i; i < 64; i++) {
            if (_countOpenable(subs) == 0) break;
            _openViaValveWith(subs, BOUNDED_OPEN_ALLOWANCE);
        }
        for (uint256 i; i < N; i++) {
            assertFalse(_isOpenable(subs[i]), "multiple open calls drained every one of my subs (cursor resume)");
        }
        // After a full drain the engine finds no box work (whole set drained).
        _drainAllOpenable();
        assertEq(_countPending(subs), 0, "drained: no sub carries a pending box");
        uint8 next = game.nextMinerAction();
        assertTrue(next != 9 && next != 10, "drained: the engine selects no AFKing or human box work"); // Afking, HumanBoxes
    }

    // =========================================================================
    // 2 — churn: subscribe mid-cycle / across a day boundary still fully covered
    // =========================================================================

    /// @notice The strand trigger: a `subscribe` GROWS the set while a cursor sits at the old length.
    ///   Subscribe extra subs mid-cycle and across a day boundary, then run another full day cycle and
    ///   assert the churned subs are stamped (next-day, per the buy-leg per-day reset that rewinds the
    ///   cursor to 0) AND their boxes opened (the open leg starts from 0 too) — none permanently skipped.
    function test_ChurnSubscribeMidCycleStillFullyCovered() public {
        // First set: an initial set, stamped + opened through one clean cycle so both cursors walk to the
        // set length and PARK there (the exact pre-condition the strand needs).
        uint256 N1 = 90; // more than one keeper call can open
        address[] memory wave1 = _spawnSubs(N1, "churn1_");
        _runStageNewDay(uint256(keccak256("churn_w1stamp")) | 1);
        _settleGame(uint256(keccak256("churn_w1stampc")) | 1);
        _drainAllOpenable(); // both cursors now parked at/near the set length
        for (uint256 i; i < N1; i++) {
            assertFalse(_isOpenable(wave1[i]), "wave1 fully opened before the churn");
        }

        // CHURN: grow the set with fresh subs while the cursors are parked at the old length — exactly
        // the "subscribe grows the set while a cursor sits at the old length" strand trigger.
        uint256 N2 = 40;
        address[] memory wave2 = _spawnSubs(N2, "churn2_");
        assertEq(_subscriberCount(), N1 + N2 + _baseSubCount(), "the churn grew _subscribers (push, no cursor reset)");

        // Run ANOTHER full day cycle. The buy-leg per-day reset rewinds _subCursor to 0 and re-walks the
        // WHOLE grown set, so the churned subs (and wave1) are all stamped for the new day.
        vm.recordLogs();
        _runStageNewDay(uint256(keccak256("churn_w2stamp")) | 1);
        _settleGame(uint256(keccak256("churn_w2stampc")) | 1);
        assertTrue(_subsFullyProcessed(), "the new-day STAGE drained the whole grown set");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint24 day2 = GameSlotKeys.afkingResetDay(address(game));
        for (uint256 i; i < N2; i++) {
            assertEq(_deliveries(logs, wave2[i], day2), 1, "churn: each churned sub stamped on the new day (buy-leg reset re-walked the set)");
        }
        for (uint256 i; i < N1; i++) {
            assertEq(_deliveries(logs, wave1[i], day2), 1, "churn: each wave1 sub re-stamped on the new day too");
        }

        // Preparation zeroed _subOpenCursor, so the open leg walks forward from the start until nothing
        // is pending — the wave1 subs and the churned subs all open.
        _drainAllOpenable();
        for (uint256 i; i < N2; i++) {
            assertFalse(_isPending(wave2[i]), "churn: each churned sub's box opened (the walk reached it)");
        }
        for (uint256 i; i < N1; i++) {
            assertFalse(_isPending(wave1[i]), "churn: each wave1 sub's box opened (no strand below the parked cursor)");
        }

        // Both legs drained -> mineFlip cleanly signals NoWork (no churned sub permanently skipped).
        address keeper = makeAddr("churn_keeper");
        require(!game.advanceDue() && !game.rngLocked(), "fixture: clean");
        // The crank has a craps arm, so a NoWork probe has to quiet the table too or it is
        // asserting an idleness it never set up.
        _quietCrapsTable();
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSignature("NoWork()"));
        game.mineRun(0);
    }

    // =========================================================================
    // 3 — multi-day: every sub stamped AND opened EVERY day (per-day reset + drain to zero pending)
    // =========================================================================

    /// @notice Run 3 consecutive day cycles with a fixed set; assert every sub is STAMPED on each day
    ///   (the buy-leg per-day reset re-walks the full set) AND OPENED on each day (the open leg
    ///   drains the set), with strictly increasing per-day stamp/open markers — the invariant holds
    ///   across days, no sub permanently skipped on any day.
    function test_MultiDayEverySubEveryDay() public {
        uint256 N = 90; // more than one keeper call can open, so each day's open phase spans calls
        address[] memory subs = _spawnSubs(N, "multi_");

        uint32 prevDay;
        for (uint256 dayIdx; dayIdx < 3; dayIdx++) {
            // STAMP the whole set for this day.
            _stampToRequest(uint256(keccak256(abi.encode("multi_stamp", dayIdx))) | 1);
            assertTrue(_subsFullyProcessed(), "each day: the STAGE drained the whole set");

            uint32 dayMark = GameSlotKeys.afkingResetDay(address(game));
            assertGt(dayMark, prevDay, "each day advances the stamp marker (a genuinely new day)");
            for (uint256 i; i < N; i++) {
                assertTrue(_isPending(subs[i]), "multi-day: every sub has a pending box this day");
            }

            // OPEN the whole set for this day (spans multiple calls at the keeper allowance).
            uint256 openCalls = _drainDay(subs, makeAddr("multi_keeper"), uint256(keccak256(abi.encode("multi_stampc", dayIdx))) | 1, false);
            assertGt(openCalls, 1, "multi-day: draining the set spanned multiple open calls this day");
            for (uint256 i; i < N; i++) {
                assertFalse(_isPending(subs[i]), "multi-day OPEN: every sub's box opened this day");
            }
            prevDay = dayMark;
        }
    }

    // =========================================================================
    // Box-drive helpers
    // =========================================================================

    /// @dev Spawn `n` seated, funded, lootbox-mode subscribers. They join `_subscribers`; the
    ///      first new-day STAGE buy stamps a box on each. Funding is generous so the daily
    ///      buys never underflow the pool (no funding-kill mid-test).
    function _spawnSubs(uint256 n, string memory prefix) internal returns (address[] memory subs) {
        subs = new address[](n);
        for (uint256 i; i < n; i++) {
            address p = makeAddr(string(abi.encodePacked(prefix, vm.toString(i))));
            _fundAfkingFor(p, 200 ether); // generous: covers every daily buy across the test
            _subscribeLootbox(p, 1);
            (, uint256 position1) = GameSlotKeys.subLane(address(game), game.walletIdOf_g3120(p));
            require(position1 > 0, "fixture: the sub joined the set");
            subs[i] = p;
        }
    }

    /// @dev A realistic keeper allowance for the open leg: each AFKing box is admitted only while
    ///      the remaining allowance covers its declared bound, so a backlog spans calls.
    uint256 private constant BOUNDED_OPEN_ALLOWANCE = 2_000_000;

    function _isPending(address who) internal view returns (bool) {
        return GameSlotKeys.afkingBoxPending(address(game), game.walletIdOf_g3120(who));
    }

    /// @dev AfkingDelivered events for `who` on `day` among `logs`.
    function _deliveries(Vm.Log[] memory logs, address who, uint24 day) internal view returns (uint256 c) {
        bytes32 sig = keccak256("AfkingDelivered(uint32,uint256)");
        uint32 id = game.walletIdOf_g3120(who);
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game) || logs[i].topics.length != 2 || logs[i].topics[0] != sig) continue;
            if (uint32(uint256(logs[i].topics[1])) != id) continue;
            if (uint24(abi.decode(logs[i].data, (uint256)) >> 128) == day) ++c;
        }
    }

    function _countPending(address[] memory subs) internal view returns (uint256 c) {
        for (uint256 i; i < subs.length; i++) if (_isPending(subs[i])) c++;
    }

    /// @dev Settle the current day, move to the next, and step the engine in single-unit checkpoints
    ///      through the subscriber preparation until the day's request is the next work.
    function _stampToRequest(uint256 vrfWord) internal {
        _settleIdle(vrfWord ^ 0xF00D);
        _t += 1 days;
        vm.warp(_t);
        for (uint256 i; i < 600; i++) {
            if (game.nextMinerAction() == 16) return; // MinerAction.RequestDaily
            _stepSingleUnit();
        }
        revert("harness: the daily request never became the next work");
    }

    /// @dev Step the day's request and processing in single-unit checkpoints until its AFKing backlog
    ///      is the next work (the call that releases the lock opens what its leftover admits).
    function _toAfkingStage(uint256 vrfWord) internal {
        for (uint256 i; i < 600; i++) {
            if (game.nextMinerAction() == 8) return; // MinerAction.Afking
            _fulfillPending(vrfWord);
            if (game.advanceDue()) _stepSingleUnit();
        }
        revert("harness: the AFKing stage never became the next work");
    }

    /// @dev Drive the stamped day to completion: single-unit checkpoints up to the AFKing stage, then
    ///      `keeper` mineFlip calls at BOUNDED_OPEN_ALLOWANCE until every sub's box is open. Returns
    ///      the number of engine calls that opened at least one of `subs`. With `probe`, asserts
    ///      before every call that NoWork does not fire while any of `subs` is pending.
    function _drainDay(address[] memory subs, address keeper, uint256 vrfWord, bool probe)
        internal
        returns (uint256 openCalls)
    {
        for (uint256 i; i < 600 && game.nextMinerAction() != 8 && _countPending(subs) != 0; i++) {
            if (probe) assertFalse(_mintFlipWouldNoWork(keeper), "NoWork must NOT fire while open-pending boxes exist");
            _fulfillPending(vrfWord);
            if (!game.advanceDue()) continue;
            uint256 before = _countPending(subs);
            _stepSingleUnit();
            if (_countPending(subs) < before) openCalls++;
        }
        for (uint256 i; i < 200 && _countPending(subs) != 0; i++) {
            if (probe) assertFalse(_mintFlipWouldNoWork(keeper), "NoWork must NOT fire while open-pending boxes exist");
            _fulfillPending(vrfWord);
            if (!game.advanceDue()) continue;
            uint256 before = _countPending(subs);
            vm.prank(keeper);
            game.mineRun{gas: BOUNDED_OPEN_ALLOWANCE}(0); // MUST NOT revert while boxes remain
            if (_countPending(subs) < before) openCalls++;
        }
        assertEq(_countPending(subs), 0, "harness: the day's stamped boxes all opened");
    }

    /// @dev Answer outstanding requests and finish delivered cohorts until the engine is idle.
    function _settleIdle(uint256 vrfWord) internal {
        _drainCohorts(vrfWord + 2, 40);
    }

    /// @dev Maximum calibration admits the mandatory first unit and no optional
    ///      aggregation, preserving each checkpoint without a success-only gas search.
    function _stepSingleUnit() internal {
        game.mineRun{gas: 30_000_000}(type(uint32).max);
    }

    /// @dev One engine call with a bounded gas allowance; returns how many of `subs` it opened.
    function _openViaValveWith(address[] memory subs, uint256 allowance) internal returns (uint256 opened) {
        uint256 before = _countPending(subs);
        vm.prank(makeAddr("life_opener"));
        game.mineRun{gas: allowance}(0);
        opened = before - _countPending(subs);
    }

    /// @dev Count how many of `subs` currently carry an openable box.
    function _countOpenable(address[] memory subs) internal view returns (uint256 c) {
        for (uint256 i; i < subs.length; i++) if (_isOpenable(subs[i])) c++;
    }

    /// @dev Mine until the engine reports no work, so every stamped box has been opened in order.
    function _drainAllOpenable() internal {
        vm.startPrank(makeAddr("life_opener"));
        uint256 calls = _mineAll(256);
        vm.stopPrank();
        require(calls < 256, "drain did not converge");
    }

    /// @dev Would `keeper`'s mineFlip be the clean NoWork no-op RIGHT NOW? Probes via a try/catch that
    ///      reverts state on a successful call (so the probe never advances the drain). A NoWork revert
    ///      => true; any other outcome (work done, or any other revert) => false.
    function _mintFlipWouldNoWork(address keeper) internal returns (bool) {
        uint256 snap = vm.snapshotState();
        bool noWork;
        vm.prank(keeper);
        try game.mineRun(0) {
            noWork = false; // a category had work -> not NoWork
        } catch (bytes memory reason) {
            noWork = (reason.length == 4 && bytes4(reason) == bytes4(keccak256("NoWork()")));
        }
        vm.revertToStateAndDelete(snap); // discard any state the probe mutated
        return noWork;
    }

    function _settleGame(uint256 vrfWord) internal override {
        _finishReadConsumers();
        _drainDelivering(vrfWord, 240);
    }

    function _fulfillPending(uint256 vrfWord) internal {
        OpenVrfRequest.answer(mockVRF, vrfWord);
    }

    // =========================================================================
    // Storage reads — subscriber set, the per-sub markers
    // =========================================================================

    /// @dev The number of subs the fixture self-subscribes at deploy (VAULT + SDGNRS), so
    ///      churn-count assertions account for the baseline non-test occupants.
    function _baseSubCount() internal pure returns (uint256) {
        return 2; // VAULT + sDGNRS self-subscribe in DeployProtocol
    }

    /// @dev `subsFullyProcessed` (slot 0, byte 28 — a bool packed with the level word).
    function _subsFullyProcessed() internal view returns (bool) {
        uint256 p0 = uint256(vm.load(address(game), bytes32(uint256(0))));
        return uint8(p0 >> (SUBS_FULLY_PROCESSED_BYTE * 8)) != 0;
    }

    /// @dev Openable under the entry-gate: an unopened box of the current cohort and the cohort's
    ///      stamp-day word has landed.
    function _isOpenable(address who) internal view returns (bool) {
        if (!_isPending(who)) return false;
        return game.rngWordForDay(GameSlotKeys.afkingResetDay(address(game))) != 0;
    }
}
