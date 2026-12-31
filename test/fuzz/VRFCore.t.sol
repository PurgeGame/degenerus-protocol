// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";
import {OwnerTargetCall} from "../helpers/OwnerTargetCall.sol";
import {RecyclingState} from "../helpers/RecyclingState.sol";

import {VrfSessionFixture} from "./helpers/VrfSessionFixture.sol";
import {MockVRFCoordinator} from "../../contracts/mocks/MockVRFCoordinator.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {GameSlots, GameSlotKeys} from "../helpers/GameSlots.sol";

/// @title VRFCore -- Audit tests for VRF request/fulfillment correctness
/// @notice Covers callback revert-safety, requestId lifecycle,
///         mutual exclusion, and the 20h vault-owner retry.
contract VRFCore is VrfSessionFixture {
    /// @dev Storage slot constants for direct state inspection via vm.load.
    ///      Verified via `forge inspect DegenerusGame storage-layout`.
    ///      Slot 0: packed timing/flags (see DegenerusGameStorage layout).
    ///      Slot 3: rngWordCurrent (uint256).
    ///      vrfRequestId: low 64 bits of the request id, in the coordinator's slot.
    uint256 constant SLOT_PACKED_0 = 0;
    uint256 constant SLOT_RNG_WORD_CURRENT = GameSlots.RNG_WORD_CURRENT;

    // ──────────────────────────────────────────────────────────────────────
    // Helpers
    // ──────────────────────────────────────────────────────────────────────

    /// @dev Complete a full day: mineFlip -> VRF fulfill -> loop until unlocked.
    ///      Tracks the last-known request ID to avoid double-fulfillment when the
    ///      game reuses a stale rngWordCurrent across day boundaries.
    function _completeDay(uint256 vrfWord) internal {
        _finishReadConsumers();
        game.mineRun(0);
        uint256 reqId = mockVRF.lastRequestId();
        if (reqId != _lastFulfilledReqId && reqId > 0) {
            mockVRF.fulfillRandomWords(reqId, vrfWord);
            _lastFulfilledReqId = reqId;
        }
        _mineUntilUnlocked();
        _finishReadConsumers();
    }

    /// @dev Mine until the daily lock is released, at most 50 calls.
    function _mineUntilUnlocked() internal {
        for (uint256 i = 0; i < 50 && game.rngLocked(); i++) game.mineRun(0);
    }

    /// @dev The physical write-buffer tag (the lootbox index), read through RecyclingState.writeBuffer.
    function _lootboxRngIndex() internal view returns (uint48) {
        return RecyclingState.writeBuffer(address(game));
    }

    /// @dev An open session (slot-0 bit) always carries its request's nonzero ID; a consumed
    ///      session may keep its answered ID with the bit clear.
    function _assertSessionMirror() internal view {
        bool active = (uint256(vm.load(address(game), bytes32(uint256(SLOT_PACKED_0)))) >> 254) & 1 != 0;
        if (active) {
            assertTrue(_readVrfRequestId() != 0, "an open session carries a nonzero ID");
            assertEq(_readVrfRequestId(), uint64(mockVRF.lastRequestId()), "the open session's ID is the live request");
        }
    }

    /// @dev Read LR_MID_DAY from lootboxRngPacked (bits [224:232]).
    function _lrMidDay() internal view returns (uint8) {
        return uint8(uint256(vm.load(address(game), bytes32(GameSlots.LOOTBOX_RNG_PACKED))) >> 224);
    }

    /// @dev Read the retry-spent flag: rngFlagsAndNudges (slot 0 bytes [30:32]) bit 10.
    function _readRetrySpent() internal view returns (bool) {
        uint256 packed = uint256(vm.load(address(game), bytes32(uint256(SLOT_PACKED_0))));
        return (packed >> 250) & 1 != 0;
    }

    /// @dev The mid-day request through mineFlip, its only door, as the engine's next action.
    function _mineMiddayRequest() internal returns (uint256 reqId) {
        uint256 prior = mockVRF.lastRequestId();
        game.mineRun(0);
        reqId = mockVRF.lastRequestId();
        assertGt(reqId, prior, "mineFlip issued the mid-day request");
        assertFalse(game.rngLocked(), "a mid-day request, not the daily one");
    }

    /// @dev Setup for mid-day lootbox RNG: complete a day, make a purchase on the
    ///      new day to create pending lootbox ETH, fund the VRF subscription natively.
    function _setupForMidDayRng() internal {
        _setupForMidDayRng(false);
    }

    /// @param quietCraps Fund the subscription before the purchase, so the lootbox request
    ///        under test is the only mid-day work and its publication arms no further window.
    ///        Mid-day requests for closed Craps windows are settled either way: they no longer
    ///        wait for a funded subscription.
    function _setupForMidDayRng(bool quietCraps) internal {
        // Complete day 1
        _completeDay(0xDEAD0001);

        // Warp to day 2 (next day boundary)
        vm.warp(block.timestamp + 1 days);

        // Complete day 2 so _recordedDailyWord(day2) != 0
        _completeDay(0xDEAD0002);

        // Craps windows request at any native balance; answer them so the lootbox request
        // under test is the next mid-day work.
        if (quietCraps) mockVRF.fundSubscription(1, 100e18);
        _settleMiddayRequests();

        // Purchase with lootbox amount to create pending ETH
        address buyer = makeAddr("lootboxBuyer");
        vm.deal(buyer, 100 ether);
        vm.prank(buyer);
        game.purchaseOrderFor{value: 1.01 ether}(0, 400, BoxOrderLib.boCustomFloor(1 ether), bytes32(0), MintPaymentKind.DirectEth, false);

        // Fund the VRF subscription (the mock records the native balance)
        // Admin created subscription 1 during deploy; fund it
        if (!quietCraps) mockVRF.fundSubscription(1, 100e18);
    }

    // ──────────────────────────────────────────────────────────────────────
    // Callback Revert-Safety
    // ──────────────────────────────────────────────────────────────────────

    /// @notice Callback never reverts on daily fulfillment with any fuzzed word.
    function test_callbackNeverReverts_daily(uint256 randomWord) public {
        // Trigger daily VRF request
        game.mineRun(0);
        assertTrue(game.rngLocked(), "rngLocked after mineFlip");

        uint256 reqId = mockVRF.lastRequestId();
        assertTrue(reqId > 0, "VRF request sent");

        // Fulfill with fuzzed word -- must not revert
        mockVRF.fulfillRandomWords(reqId, randomWord);

        // Words 0 and 1 leave the request waiting; any other word is stored as-is
        uint256 stored = _readRngWordCurrent();
        if (randomWord < 2) {
            assertEq(stored, 0, "Reserved word remains waiting for retry");
        } else {
            assertEq(stored, randomWord, "Word should be stored as-is");
        }
    }

    /// @notice Callback silently returns (no revert) when requestId doesn't match.
    function test_callbackNeverReverts_staleId(uint256 staleId, uint256 randomWord) public {
        // Trigger daily VRF request
        game.mineRun(0);
        uint256 realReqId = mockVRF.lastRequestId();

        // The game matches the low 64 bits; the coordinator's other IDs differ there.
        vm.assume(uint64(staleId) != uint64(realReqId));

        // Record state before
        uint256 wordBefore = _readRngWordCurrent();

        // Fulfill with wrong requestId via raw call -- must not revert, no state change
        mockVRF.fulfillRandomWordsRaw(staleId, address(game), randomWord);

        // State unchanged
        assertEq(_readRngWordCurrent(), wordBefore, "Stale ID should not change state");
    }

    /// @notice The coordinator answers a request once: it deletes the commitment before the
    ///         callback, so a delivered word is never replaced by a second answer for its ID.
    function test_coordinatorAnswersEachRequestOnce(uint256 randomWord) public {
        vm.assume(randomWord > 1);
        game.mineRun(0);
        uint256 reqId = mockVRF.lastRequestId();
        mockVRF.fulfillRandomWords(reqId, randomWord);
        assertEq(_readRngWordCurrent(), randomWord, "First fulfillment should store word");
        vm.expectRevert("already fulfilled");
        mockVRF.fulfillRandomWords(reqId, randomWord ^ 0xDEAD);
        assertEq(_readRngWordCurrent(), randomWord, "the delivered word stands");
    }

    /// @notice A consumed request keeps its ID, so a second answer to it (which the mock allows)
    ///         overwrites only the session word in slot 3; header and recorded day word stay.
    /// @dev Relies on the coordinator answering each request once (v2.5 deletes the commitment first).
    function test_secondAnswerToConsumedRequestOverwritesOnlyTheSessionWord(uint256 lateWord) public {
        vm.assume(lateWord > 1 && lateWord != 0xBEEF0001);
        game.mineRun(0);
        uint256 reqId = mockVRF.lastRequestId();
        uint24 day = game.currentDayView_g542950();
        mockVRF.fulfillRandomWords(reqId, 0xBEEF0001);
        _mineUntilUnlocked();
        assertFalse(game.rngLocked(), "the day consumed its word");
        bytes32 word = vm.load(address(game), bytes32(SLOT_RNG_WORD_CURRENT));
        bytes32 header = vm.load(address(game), bytes32(SLOT_PACKED_0));
        mockVRF.fulfillRandomWordsRaw(reqId, address(game), lateWord);
        assertTrue(vm.load(address(game), bytes32(SLOT_RNG_WORD_CURRENT)) != word, "slot 3 takes the second answer");
        assertEq(uint256(vm.load(address(game), bytes32(SLOT_RNG_WORD_CURRENT))), lateWord, "slot 3 holds the raw second word");
        assertEq(vm.load(address(game), bytes32(SLOT_PACKED_0)), header, "header unchanged");
        assertEq(game.rngWordForDay(day), 0xBEEF0001, "recorded day word unchanged");
    }

    /// @notice A superseded request answered late is ignored, even once its replacement has been
    ///         consumed and a later request is waiting: an old answer never stands in for a new one.
    function test_lateSupersededFulfillmentIgnored(uint256 lateWord) public {
        vm.assume(lateWord > 1);
        _completeDay(0xBEEF0001);
        vm.warp(block.timestamp + 1 days);
        game.mineRun(0);
        uint256 superseded = mockVRF.lastRequestId();
        vm.warp(block.timestamp + 21 hours);
        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retryGameRng, ()), 0);
        uint256 replacement = mockVRF.lastRequestId();
        assertTrue(replacement != superseded, "retry issued a new request");

        mockVRF.fulfillRandomWordsRaw(superseded, address(game), lateWord);
        assertEq(_readRngWordCurrent(), 0, "superseded answer ignored while the retry waits");
        mockVRF.fulfillRandomWords(replacement, 0xBEEF0002);
        _lastFulfilledReqId = replacement;
        _mineUntilUnlocked();
        assertFalse(game.rngLocked(), "the replacement completed the day");

        _finishReadConsumers();
        vm.warp(block.timestamp + 1 days);
        for (uint256 i = 0; i < 40 && mockVRF.lastRequestId() == replacement; i++) {
            try game.mineRun(0) {} catch { vm.warp(block.timestamp + 12 hours); }
        }
        uint256 next = mockVRF.lastRequestId();
        assertTrue(next != replacement, "a later request waits");
        mockVRF.fulfillRandomWordsRaw(superseded, address(game), lateWord);
        assertEq(_readRngWordCurrent(), 0, "superseded answer never fills a later request");
        mockVRF.fulfillRandomWords(next, 0xBEEF0003);
        assertEq(_readRngWordCurrent(), 0xBEEF0003, "the live request still answers");
    }

    /// @notice A rotation onto the same coordinator re-issues the request there; the old request
    ///         stays answerable by that coordinator but no longer matches.
    function test_sameCoordinatorReissueIgnoresSupersededRequest(uint256 lateWord) public {
        vm.assume(lateWord > 1);
        _completeDay(0xBEEF0001);
        vm.warp(block.timestamp + 1 days);
        game.mineRun(0);
        uint256 superseded = mockVRF.lastRequestId();
        uint256 newSubId = mockVRF.createSubscription();
        mockVRF.addConsumer(newSubId, address(game));
        vm.prank(address(admin));
        game.updateVrfCoordinatorAndSub(address(mockVRF), newSubId, bytes32(uint256(1)), 300_000);
        uint256 reissued = mockVRF.lastRequestId();
        assertTrue(reissued != superseded, "re-issued on the same coordinator");

        mockVRF.fulfillRandomWords(superseded, lateWord);
        assertEq(_readRngWordCurrent(), 0, "superseded answer ignored");
        mockVRF.fulfillRandomWords(reissued, 0xBEEF0002);
        assertEq(_readRngWordCurrent(), 0xBEEF0002, "the re-issued request answers");
    }

    /// @notice Callback reverts when msg.sender is not the VRF coordinator.
    function test_callbackReverts_unauthorizedSender() public {
        // Trigger daily VRF request
        game.mineRun(0);
        uint256 reqId = mockVRF.lastRequestId();

        // Attempt direct call from non-coordinator address
        uint256[] memory words = new uint256[](1);
        words[0] = 12345;

        vm.prank(address(0xdead));
        vm.expectRevert(bytes4(keccak256("OnlyCoordinator()")));
        game.rawFulfillRandomWords(reqId, words);
    }

    // ──────────────────────────────────────────────────────────────────────
    // vrfRequestId Lifecycle
    // ──────────────────────────────────────────────────────────────────────

    /// @notice Daily request: vrfRequestId set on request and kept after full processing.
    function test_vrfRequestIdLifecycle_dailyFreshRequest() public {
        // Before any request
        assertEq(_readVrfRequestId(), 0, "no request ID before the first request");

        // Trigger daily VRF request
        game.mineRun(0);
        uint256 reqId = mockVRF.lastRequestId();

        // vrfRequestId should match
        assertEq(_readVrfRequestId(), reqId, "vrfRequestId should match mock's lastRequestId");
        assertTrue(reqId > 0, "Request ID should be nonzero");
        _assertSessionMirror();

        // Fulfill
        mockVRF.fulfillRandomWords(reqId, 0xDEAD);

        // Process until unlocked (daily branch: rngWordCurrent set, mineFlip processes)
        _mineUntilUnlocked();
        assertFalse(game.rngLocked(), "Should be unlocked after full processing");

        // After _unlockRng the consumed request keeps its ID
        assertEq(_readVrfRequestId(), reqId, "the consumed request keeps its ID");
        _assertSessionMirror();
        assertFalse(game.isRngFulfilled(), "idle callback authority is disarmed");
    }

    /// @notice Requests carry the wired callback gas limit until a rotation replaces it.
    function test_callbackGasLimit_wiredThenRotated() public {
        _completeDay(0xDEAD0001);
        assertEq(mockVRF.lastCallbackGasLimit(), 150_000, "wired default");

        vm.warp(block.timestamp + 1 days);
        game.mineRun(0);
        assertTrue(game.rngLocked(), "daily in flight");
        MockVRFCoordinator newVRF = new MockVRFCoordinator();
        uint256 newSubId = newVRF.createSubscription();
        newVRF.addConsumer(newSubId, address(game));
        vm.prank(address(admin));
        game.updateVrfCoordinatorAndSub(address(newVRF), newSubId, bytes32(uint256(1)), 1_250_000);
        assertEq(newVRF.lastCallbackGasLimit(), 1_250_000, "re-issued request uses the new limit");

        newVRF.fulfillRandomWords(newVRF.lastRequestId(), 0xCAFE0002);
        _mineUntilUnlocked();
        assertFalse(game.rngLocked(), "day completes");
        uint256 slot = uint256(vm.load(address(game), bytes32(uint256(GameSlots.VRF_COORDINATOR))));
        assertEq(address(uint160(slot)), address(newVRF), "coordinator shares the slot");
        assertEq(uint32(slot >> 160), 1_250_000, "rotated limit persists for later requests");
    }

    /// @notice Mid-day request: vrfRequestId set on request and kept after publication.
    function test_vrfRequestIdLifecycle_middayRequest() public {
        // Closed Craps windows are settled first: publishing a window's word can arm the next
        // closed window and request it in the same call, which would replace the idle ID.
        _setupForMidDayRng(true);

        // Before the mid-day request the consumed daily request's ID is still stored
        assertEq(_readVrfRequestId(), mockVRF.lastRequestId(), "the consumed daily request keeps its ID");

        // Fire mid-day request
        uint256 reqId = _mineMiddayRequest();

        // vrfRequestId should match
        assertEq(_readVrfRequestId(), reqId, "vrfRequestId should match after the mid-day request");

        // Fulfill mid-day
        mockVRF.fulfillRandomWords(reqId, 0xCAFE);

        // The callback leaves publication pending; publishing keeps the ID and disarms the callback
        assertTrue(game.isRngFulfilled(), "callback leaves publication pending");
        game.mineRun(0);
        assertEq(_readVrfRequestId(), reqId, "publication keeps the answered ID");
        assertFalse(game.isRngFulfilled(), "publication disarms callback authority");
        // The request timestamp is retained
        assertGt(GameSlotKeys.rngRequestTime(address(game)), 1, "idle timestamp is retained");
    }

    /// @notice Fuzz retry scenario: request -> timeout -> retry -> fulfill.
    ///         lootboxRngIndex must remain unchanged between first request and post-retry.
    function test_retryDetection_fuzz(uint256 word1, uint256 word2) public {
        vm.assume(word1 > 1);
        _holdMiddayRequests();

        // Day 1: complete normally
        _completeDay(word1);
        assertFalse(game.rngLocked(), "Prior day must finish before retry scenario");

        // Day 2: request
        vm.warp(block.timestamp + 1 days);
        game.mineRun(0);

        // A successful case must execute a fresh request and its real replacement.
        uint256 currentReqId = mockVRF.lastRequestId();
        assertGt(currentReqId, _lastFulfilledReqId, "Fresh pending request required");
        assertEq(_readVrfRequestId(), currentReqId, "Game binds the fresh request");
        assertTrue(game.rngLocked(), "Fresh request holds the lock");
        assertEq(_readRngWordCurrent(), 0, "Fresh request awaits entropy");

        uint48 indexAfterRequest = _lootboxRngIndex();

        // Timeout + retry
        vm.warp(block.timestamp + 21 hours);
        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retryGameRng, ()), 0);
        uint48 indexAfterRetry = _lootboxRngIndex();
        assertEq(indexAfterRetry, indexAfterRequest, "Fuzz: retry should not change index");

        // Fulfill the retried request and complete the day
        uint256 newReqId = mockVRF.lastRequestId();
        assertGt(newReqId, currentReqId, "Timeout must issue a replacement request");
        assertEq(_readVrfRequestId(), newReqId, "Game binds the replacement request");
        assertTrue(game.rngLocked(), "Replacement request holds the lock");
        mockVRF.fulfillRandomWords(currentReqId, word1);
        assertEq(_readRngWordCurrent(), 0, "Retired request cannot supply retry entropy");
        mockVRF.fulfillRandomWords(newReqId, word2);
        if (word2 < 2) {
            assertEq(_readRngWordCurrent(), 0, "reserved replacement entropy remains unanswered");
            assertFalse(game.isRngFulfilled(), "reserved entropy never certifies delivery");
            assertTrue(game.rngLocked(), "reserved result cannot complete the commitment");
            assertEq(_lootboxRngIndex(), indexAfterRequest, "reserved result preserves the same cohort");
            vm.expectRevert(bytes4(keccak256("RngNotReady()")));
            OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retryGameRng, ()), 0);
            return;
        }
        assertEq(_readRngWordCurrent(), word2, "Replacement request supplies its own entropy");
        _lastFulfilledReqId = newReqId;
        _mineUntilUnlocked();

        // Index should still be the same (no double increment)
        assertFalse(game.rngLocked(), "Retried day must finish");
        assertEq(_lootboxRngIndex(), indexAfterRequest, "Fuzz: index unchanged after retry+fulfill");
    }

    // ──────────────────────────────────────────────────────────────────────
    // rngLockedFlag Mutual Exclusion
    // ──────────────────────────────────────────────────────────────────────

    /// @notice During daily RNG (rngLockedFlag==true), no mid-day request can be selected: the
    ///         engine waits for the daily word.
    function test_rngLocked_blocksMidDayRequest() public {
        // Complete day 1 so daily word exists
        _completeDay(0xDEAD0001);

        // Warp to day 2
        vm.warp(block.timestamp + 1 days);

        // Trigger daily VRF request -> rngLockedFlag = true
        game.mineRun(0);
        assertTrue(game.rngLocked(), "Daily RNG should lock");

        // No mid-day request is reachable: the engine waits on the daily word.
        uint256 dailyReqId = mockVRF.lastRequestId();
        assertEq(game.nextMinerAction(), 2, "the locked engine waits (Wait), it does not request");
        vm.expectRevert(bytes4(keccak256("RngNotReady()")));
        game.mineRun(0);
        assertEq(mockVRF.lastRequestId(), dailyReqId, "no mid-day request was issued under the lock");
    }

    /// @notice A stalled midday request can be retried only through Admin. Transport retry
    ///         preserves its mode and read cohort; a later fresh daily request waits for drainage.
    function test_midDayTicketRequest_refiredByOwnerRetryAfterStall() public {
        _setupForMidDayRng();

        uint256 stalledReqId = _mineMiddayRequest();
        assertFalse(game.rngLocked(), "mid-day request must not set the daily lock");

        // Word does NOT arrive; cross the day boundary, past the 20h retry window.
        vm.warp(block.timestamp + 1 days + 13 hours);

        // Nobody but the vault owner can replace it.
        vm.prank(makeAddr("nonOwner"));
        vm.expectRevert(bytes4(keccak256("NotOwner()")));
        admin.retryGameRng();

        // The vault owner authorizes a transport replacement through Admin.
        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retryGameRng, ()), 0);
        uint256 dailyReqId = mockVRF.lastRequestId();
        assertTrue(dailyReqId != stalledReqId, "Admin issued a replacement VRF request");
        assertFalse(game.rngLocked(), "retry retains the original midday request mode");

        // The abandoned mid-day request is rejected on late arrival (requestId mismatch).
        mockVRF.fulfillRandomWords(stalledReqId, 0x1111);

        // The replacement midday word drains its original batch and releases the latch.
        mockVRF.fulfillRandomWords(dailyReqId, 0xBEEF);
        uint256 lastFulfilled = dailyReqId;
        for (uint256 i = 0; i < 50; i++) {
            game.mineRun(0);
            uint256 rid = mockVRF.lastRequestId();
            if (rid != lastFulfilled && rid > 0) {
                mockVRF.fulfillRandomWords(rid, 0xD00D);
                lastFulfilled = rid;
            }
            if (!game.rngLocked() && _lrMidDay() == 0) break;
        }
        assertEq(_lrMidDay(), 0, "latch released after the original midday cohort drains");
    }

    /// @notice A mid-day ticket batch whose drain completes on the NEW-day path must still
    ///         release the LR_MID_DAY latch. The same-day release runs only while day == dIdx,
    ///         so a batch whose drain crosses the day boundary completes on the daily-drain gate
    ///         instead; that gate must release the latch too, or the mid-day fast path
    ///         (mineFlip's mid-day request) stays permanently blocked for the rest of the game.
    function test_midDayLatch_clearsOnCrossDayDrain() public {
        _setupForMidDayRng();

        // Mid-day request: swaps the non-empty ticket buffer -> LR_MID_DAY = 1, advances LR_INDEX.
        uint256 reqId = _mineMiddayRequest();
        assertEq(_lrMidDay(), 1, "LR_MID_DAY set by the mid-day ticket request");

        // The mid-day word ARRIVES (no stall) — the failure mode is purely the cross-day drain.
        mockVRF.fulfillRandomWords(reqId, 0xCAFE);

        // No same-day mineFlip: cross the day boundary so the read-slot drain lands on the
        // new-day daily-drain gate rather than the same-day mid-day block.
        vm.warp(block.timestamp + 1 days);

        // Drain the read slot + process the new day (fulfilling the daily VRF when requested).
        uint256 lastFulfilled = reqId;
        for (uint256 i = 0; i < 50; i++) {
            game.mineRun(0);
            uint256 rid = mockVRF.lastRequestId();
            if (rid != lastFulfilled && rid > 0) {
                mockVRF.fulfillRandomWords(rid, 0xDEAD0003);
                lastFulfilled = rid;
            }
            if (!game.rngLocked() && _lrMidDay() == 0) break;
        }

        // The latch is released once the batch fully drains — the mid-day fast path is not bricked.
        assertEq(_lrMidDay(), 0, "LR_MID_DAY released after the batch drains on the new-day path");
    }

    /// @notice The mid-day request remains open until the final minute before reset.
    function test_preResetWindow_isOneMinute() public {
        _setupForMidDayRng();

        uint256 secondsIntoGameDay = (block.timestamp - 82_620) % 1 days;
        uint256 nextDayBoundary = block.timestamp + 1 days - secondsIntoGameDay;
        uint256 snapshot = vm.snapshotState();

        // One second outside the final-minute window remains available.
        vm.warp(nextDayBoundary - 1 minutes - 1);
        _mineMiddayRequest();

        assertTrue(vm.revertToState(snapshot), "restore pre-request state");

        // The exact start of the final minute is blocked: the request is never selected, so a
        // mineFlip with nothing else to do finds no work and requests nothing.
        vm.warp(nextDayBoundary - 1 minutes);
        // Craps windows that closed since setup leave table maintenance, which is not a request.
        for (uint256 i; i < 16 && game.nextMinerAction() == uint8(DegenerusGameStorage.MinerAction.Maintenance); ++i) {
            game.mineRun(0);
        }
        uint256 priorReq = mockVRF.lastRequestId();
        assertEq(game.nextMinerAction(), 0, "the final minute selects no mid-day request");
        vm.expectRevert(bytes4(keccak256("NoWork()")));
        game.mineRun(0);
        assertEq(mockVRF.lastRequestId(), priorReq, "no request in the final minute");
    }

    // ──────────────────────────────────────────────────────────────────────
    // 20h Vault-Owner Retry
    // ──────────────────────────────────────────────────────────────────────

    /// @notice Before the retry window opens the Admin route rejects even the owner,
    ///         and after it opens a non-vault-owner still cannot fire the retry.
    function test_noRetry_before20hOrForNonOwners() public {
        // Day 1: complete normally
        _completeDay(0xDEAD0001);

        // Day 2: trigger VRF request
        vm.warp(block.timestamp + 1 days);
        game.mineRun(0);
        assertTrue(game.rngLocked(), "Day 2 VRF request pending");
        uint48 requestTime = GameSlotKeys.rngRequestTime(address(game));

        // 19h59m: even the vault owner waits
        vm.warp(uint256(requestTime) + 20 hours - 1 minutes);
        vm.expectRevert(bytes4(keccak256("RngNotReady()")));
        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retryGameRng, ()), 0);

        // Past 20h a non-owner still reverts: the retry is the vault owner's alone
        vm.warp(uint256(requestTime) + 20 hours + 1 minutes);
        vm.prank(makeAddr("nonOwner"));
        vm.expectRevert(bytes4(keccak256("NotOwner()")));
        admin.retryGameRng();
    }

    /// @notice The retry is the vault owner's, at 20h and not before; it
    ///         re-sends the same request without moving its stamp, is single-use (further
    ///         timeouts revert), and the retried request's late fulfillment completes the day.
    function test_ownerRetryAt20hIsSingleUse() public {
        // Day 1: complete normally
        _completeDay(0xDEAD0001);

        // Day 2: trigger VRF request
        vm.warp(block.timestamp + 1 days);
        game.mineRun(0);
        uint48 requestTime = GameSlotKeys.rngRequestTime(address(game));
        uint256 oldReqId = _readVrfRequestId();
        uint24 requestDay = game.currentDayView_g542950();
        uint48 indexBefore = _lootboxRngIndex();

        // 19h: not yet
        vm.warp(uint256(requestTime) + 19 hours);
        vm.expectRevert(bytes4(keccak256("RngNotReady()")));
        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retryGameRng, ()), 0);

        // 20h: the vault owner's retry re-sends the request; the stamp keeps its day
        vm.warp(uint256(requestTime) + 20 hours);
        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retryGameRng, ()), 0);
        uint256 retryReqId = _readVrfRequestId();
        assertTrue(retryReqId != oldReqId, "Retry re-issues the request");
        assertTrue(game.rngLocked(), "Still locked after retry");
        assertEq(_lootboxRngIndex(), indexBefore, "Index unchanged on retry");
        assertEq(GameSlotKeys.rngRequestTime(address(game)), requestTime, "Retry keeps the stamp");
        assertTrue(_readRetrySpent(), "Retry spends the request's retry");

        // Retry spent: another 20h on, even the vault owner gets RngNotReady
        vm.warp(uint256(requestTime) + 40 hours + 1);
        vm.expectRevert(bytes4(keccak256("RngNotReady()")));
        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retryGameRng, ()), 0);

        // The retried request's late fulfillment still lands and completes the day. It lands
        // after the next boundary, so the call that completes the day goes on to issue the
        // next day's daily request (a request is only selected once the prior day completes).
        mockVRF.fulfillRandomWords(retryReqId, 0xC0FFEE01);
        _lastFulfilledReqId = retryReqId;
        for (uint256 i = 0; i < 50; i++) {
            if (!game.rngLocked() || _readVrfRequestId() != retryReqId) break;
            game.mineRun(0);
        }
        assertTrue(game.rngWordForDay(requestDay) != 0, "Day completes on the retried request's word");

        // Next day starts with a fresh retry allowance
        assertGt(game.currentDayView_g542950(), requestDay, "Clock is past the retried day");
        assertTrue(game.rngLocked(), "Next day's daily request is issued");
        assertGt(_readVrfRequestId(), retryReqId, "Next day's request is fresh");
        assertFalse(_readRetrySpent(), "Fresh daily request re-arms the retry");
    }

    /// @notice A coordinator swap that re-issues a stalled daily request leaves the retry unspent
    ///         and restarts its clock: the retry is refused until 20 hours after the swap, then
    ///         replaces the re-issued request without moving the request stamp.
    function test_coordinatorSwapRestartsTheDailyRetryClock() public {
        // Day 1: complete normally
        _completeDay(0xDEAD0001);

        // Day 2: request stalls; governance swaps an hour later
        vm.warp(block.timestamp + 1 days);
        game.mineRun(0);
        uint48 requestTime = GameSlotKeys.rngRequestTime(address(game));
        vm.warp(uint256(requestTime) + 1 hours);
        MockVRFCoordinator newVRF = _doCoordinatorSwap();
        uint256 swapAt = vm.getBlockTimestamp();
        uint256 swapReqId = _readVrfRequestId();
        assertEq(GameSlotKeys.rngRequestTime(address(game)), requestTime, "Swap keeps the stamp");
        assertFalse(_readRetrySpent(), "Swap leaves the retry unspent");

        // Refused in the swap's block, at the request's own 20h mark and just before swap + 20h
        vm.expectRevert(bytes4(keccak256("RngNotReady()")));
        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retryGameRng, ()), 0);
        vm.warp(uint256(requestTime) + 20 hours + 1);
        vm.expectRevert(bytes4(keccak256("RngNotReady()")));
        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retryGameRng, ()), 0);
        vm.warp(swapAt + 20 hours - 1);
        vm.expectRevert(bytes4(keccak256("RngNotReady()")));
        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retryGameRng, ()), 0);
        assertEq(_readVrfRequestId(), swapReqId, "the swap's request stands");

        // Due 20h after the swap
        vm.warp(swapAt + 20 hours);
        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retryGameRng, ()), 0);
        uint256 retryReqId = _readVrfRequestId();
        assertTrue(retryReqId != swapReqId, "the retry replaces the re-issued request");
        assertEq(retryReqId, uint64(newVRF.lastRequestId()), "the retry asks the new coordinator");
        assertTrue(_readRetrySpent(), "the retry spends its allowance");
        assertEq(GameSlotKeys.rngRequestTime(address(game)), requestTime, "the retry keeps the stamp");
        assertTrue(game.rngLocked(), "the retry keeps the daily mode");

        // The replaced re-issue is ignored; the retried word completes the day
        newVRF.fulfillRandomWords(swapReqId, 0xC0FFEE01);
        assertEq(_readRngWordCurrent(), 0, "the replaced re-issue's word is ignored");
        newVRF.fulfillRandomWords(retryReqId, 0xC0FFEE02);
        _mineUntilUnlocked();
        assertFalse(game.rngLocked(), "Day completes on the retried request");
    }

    /// @notice The swap and the retry it allows leave the request's 30-day VRF-dead deadline at
    ///         the original send: a word delivered on the new coordinator but never published
    ///         still expires 30 days after the first request, not after the swap.
    function test_coordinatorSwapRetryKeepsTheVrfDeadDeadline() public {
        _completeDay(0xDEAD0001);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        game.mineRun(0);
        uint48 requestTime = GameSlotKeys.rngRequestTime(address(game));
        vm.warp(uint256(requestTime) + 1 hours);
        MockVRFCoordinator newVRF = _doCoordinatorSwap();
        uint256 swapAt = vm.getBlockTimestamp();

        vm.warp(swapAt + 20 hours);
        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retryGameRng, ()), 0);
        assertEq(GameSlotKeys.rngRequestTime(address(game)), requestTime, "the retry keeps the stamp");
        // Delivered, then left unpublished: no mining call runs from here on.
        newVRF.fulfillRandomWords(_readVrfRequestId(), 0xC0FFEE03);
        assertEq(_readRngWordCurrent(), 0xC0FFEE03, "the retried word is delivered");

        // Hold the no-completed-day deadman past the request's own deadline, so only `_vrfDead`
        // (request stamp + 30 days) can end the game in this window.
        bytes32 slot = bytes32(GameSlots.LAST_DAILY_COMPLETED_AT);
        uint256 shift = 8 * GameSlots.LAST_DAILY_COMPLETED_AT_OFFSET;
        uint256 word = uint256(vm.load(address(game), slot));
        word = (word & ~(uint256(type(uint48).max) << shift)) | (swapAt << shift);
        vm.store(address(game), slot, bytes32(word));

        vm.warp(uint256(requestTime) + 30 days - 1);
        assertFalse(game.livenessTriggered(), "the window still runs from the first request");
        vm.warp(uint256(requestTime) + 30 days);
        assertTrue(game.livenessTriggered(), "VRF dead 30 days after the first request, not the swap");
    }

    /// @notice A daily word delivered before the next boundary but not yet published still belongs
    ///         to its request day: the miner publishes it and records it for that day.
    function test_crossDayStaleWord() public {
        // Complete the first post-deploy day normally
        _completeDay(0xDEAD0001);

        // Trigger VRF request for the next day using absolute timestamp
        uint256 nextDayStart = _relTs(3 * 86400);
        vm.warp(nextDayStart);
        game.mineRun(0);
        assertTrue(game.rngLocked(), "Next day VRF pending");
        uint256 reqId = mockVRF.lastRequestId();

        // Fulfill the VRF (word stored in rngWordCurrent)
        mockVRF.fulfillRandomWords(reqId, 0xC0FFEE);
        _lastFulfilledReqId = reqId;
        assertEq(_readRngWordCurrent(), 0xC0FFEE, "Word should be stored");

        // Warp PAST day boundary to the following day using absolute timestamp
        uint256 followingDayStart = _relTs(4 * 86400);
        vm.warp(followingDayStart);

        // The next call publishes the delivered word and records it for the request's day; the
        // miner may then request the following day's word.
        game.mineRun(0);

        // Process until unlocked (may take multiple mineFlip calls for batched ticket work)
        for (uint256 i = 0; i < 50; i++) {
            if (!game.rngLocked()) break;
            // If a new VRF was requested, fulfill it
            uint256 latestReqId = mockVRF.lastRequestId();
            if (latestReqId > _lastFulfilledReqId) {
                mockVRF.fulfillRandomWords(latestReqId, 0xDA300003);
                _lastFulfilledReqId = latestReqId;
            }
            game.mineRun(0);
        }
        assertFalse(game.rngLocked(), "Should be unlocked after processing");

        // The day with the in-flight request records the word that request delivered
        assertEq(game.rngWordForDay(_relDay(3)), 0xC0FFEE, "Day 3 records the word its own request delivered");
    }
}
