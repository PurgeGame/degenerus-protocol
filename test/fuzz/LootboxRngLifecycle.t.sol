// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {OwnerTargetCall} from "../helpers/OwnerTargetCall.sol";
import {RecyclingState} from "../helpers/RecyclingState.sol";

import {VrfSessionFixture} from "./helpers/VrfSessionFixture.sol";
import {MockVRFCoordinator} from "../../contracts/mocks/MockVRFCoordinator.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";

/// @title LootboxRngLifecycle -- Audit tests for lootbox RNG index lifecycle
/// @notice Covers index mutations, word writes, zero guards and the full lifecycle.
contract LootboxRngLifecycle is VrfSessionFixture {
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
        game.mineRun(0); // required publication; the callback stores only the final word
            _lastFulfilledReqId = reqId;
        }
        for (uint256 i = 0; i < 50; i++) {
            if (!game.rngLocked()) break;
            game.mineRun(0);
        }
        _finishReadConsumers();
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

        _finishReadConsumers();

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
        if (!quietCraps) mockVRF.fundSubscription(1, 100e18);
    }

    /// @dev The physical write-buffer tag (what the lootbox index now is), read through RecyclingState.writeBuffer.
    function _readLootboxRngIndex() internal view returns (uint48) {
        return RecyclingState.writeBuffer(address(game));
    }

    /// @dev Read the lootbox word for the buffer `index` through RecyclingState.word (nonzero only for the published read buffer).
    function _readLootboxWord(uint48 index) internal view returns (uint256) {
        return RecyclingState.word(address(game), index);
    }

    /// @dev The stored entry at (`index`, `position`); a purchase never rewrites another's entry.
    function _entry(uint48 index, uint256 position) internal view returns (uint256) {
        return RecyclingState.boxEntry(address(game), index, position);
    }

    /// @dev Whether the entry at (`index`, `position`) has settled: the cursor alone marks it, and
    ///      only while `index` is the sealed read buffer (a later seal of the same physical buffer
    ///      starts a new cohort).
    function _settled(uint48 index, uint256 position) internal view returns (bool) {
        return RecyclingState.readBuffer(address(game)) == index && _boxCursor() > position;
    }

    /// @dev Make a lootbox purchase for buyer with the given lootbox ETH amount. Returns the
    ///      position its one entry took in the write buffer.
    function _makePurchase(address buyer, uint256 lootboxAmount) internal returns (uint256 position) {
        uint48 index = _readLootboxRngIndex();
        position = RecyclingState.boxCount(address(game), index);
        vm.deal(buyer, 100 ether);
        vm.prank(buyer);
        // numCoins = 400 (minimum for 1 ETH lootbox), total = purchase + lootbox
        game.purchaseOrderFor{value: lootboxAmount + 0.01 ether}(
            0, 400, BoxOrderLib.boCustomFloor(lootboxAmount), bytes32(0), MintPaymentKind.DirectEth, false
        );
        assertEq(RecyclingState.boxCount(address(game), index), position + 1, "one appended entry per purchase");
        uint256 entry = _entry(index, position);
        assertEq(BoxOrderLib.boId(entry), game.walletIdOf_g3120(buyer), "the entry holds the buyer's wallet ID");
        assertEq(BoxOrderLib.boCount(entry), 1, "one box");
        assertEq(BoxOrderLib.boSizeWei(entry), lootboxAmount, "of the purchased size");
    }

    // ──────────────────────────────────────────────────────────────────────
    // Index Mutation Correctness
    // ──────────────────────────────────────────────────────────────────────

    /// @notice A fresh daily request toggles the physical write tag.
    function test_indexIncrementsOnFreshDaily() public {
        uint48 indexBefore = _readLootboxRngIndex();

        // mineFlip triggers daily VRF request -> requestDailyRng_g8190 -> physical tag toggle
        game.mineRun(0);

        uint48 indexAfter = _readLootboxRngIndex();
        assertEq(indexAfter, indexBefore ^ 1, "Fresh daily request must toggle the physical tag");
    }

    /// @notice A mid-day request (mineFlip's RequestMidday stage) toggles the physical write tag.
    function test_indexIncrementsOnMidDay() public {
        _setupForMidDayRng();

        uint48 indexBefore = _readLootboxRngIndex();

        // Pending lootbox ETH at the threshold makes the mid-day request the engine's next work.
        assertEq(game.nextMinerAction(), uint8(DegenerusGameStorage.MinerAction.RequestMidday), "mid-day request is due");
        game.mineRun(0);

        uint48 indexAfter = _readLootboxRngIndex();
        assertEq(indexAfter, indexBefore ^ 1, "Mid-day request must toggle the physical tag");
    }

    /// @notice Coordinator swap does NOT change lootboxRngIndex.
    function test_indexNoIncrementOnCoordinatorSwap() public {
        // Complete day 1
        _completeDay(0xDEAD0001);

        // Day 2: trigger VRF request
        vm.warp(block.timestamp + 1 days);
        game.mineRun(0);
        assertTrue(game.rngLocked(), "Day 2 VRF request pending");

        // Record index before swap
        uint48 indexBefore = _readLootboxRngIndex();

        // Coordinator swap
        _doCoordinatorSwap();

        // Index unchanged
        uint48 indexAfter = _readLootboxRngIndex();
        assertEq(indexAfter, indexBefore, "Coordinator swap should NOT change lootboxRngIndex");
    }

    /// @notice Over N days (2-10), the write tag toggles once per day.
    function test_indexSequentialAcrossMultipleDays(uint8 numDays) public {
        numDays = uint8(bound(numDays, 2, 10));
        _holdMiddayRequests();

        uint48 indexBefore = _readLootboxRngIndex();

        // Complete each day using absolute timestamps, starting from day 2 (setUp already warped there)
        for (uint8 d = 2; d <= numDays + 1; d++) {
            vm.warp(_relTs(uint256(d) * 86400));
            _completeDay(uint256(0xDEAD0000 + d));
        }

        uint48 indexAfter = _readLootboxRngIndex();
        assertEq(
            indexAfter,
            indexBefore ^ uint48(numDays & 1),
            "write tag must toggle exactly once per fresh day"
        );
    }

    // ──────────────────────────────────────────────────────────────────────
    // Word-to-Index Correctness
    // ──────────────────────────────────────────────────────────────────────

    /// @notice The published daily word lands in the buffer the request sealed.
    function test_wordWriteDaily(uint256 vrfWord) public {
        vm.assume(vrfWord > 1);

        uint48 indexBefore = _readLootboxRngIndex();

        // mineFlip triggers VRF request -> write tag toggles
        game.mineRun(0);

        // Fulfill VRF
        uint256 reqId = mockVRF.lastRequestId();
        mockVRF.fulfillRandomWords(reqId, vrfWord);
        game.mineRun(0); // required publication; the callback stores only the final word

        // Complete processing
        for (uint256 i = 0; i < 50; i++) {
            if (!game.rngLocked()) break;
            game.mineRun(0);
        }

        // Word should be stored at indexBefore (the index reserved by this request)
        uint256 storedWord = _readLootboxWord(indexBefore);
        assertEq(storedWord, vrfWord, "daily and ticket words use the same normalized entropy");
    }

    /// @notice The published mid-day word lands in the buffer the request sealed.
    function test_wordWriteMidDay(uint256 vrfWord) public {
        vm.assume(vrfWord > 1);

        // Closed Craps windows are settled first: publishing a window's word can arm the next
        // closed window and request it in the same call, recycling this word's buffer.
        _setupForMidDayRng(true);

        uint48 indexBefore = _readLootboxRngIndex();

        // The engine's mid-day request seals the write buffer
        assertEq(game.nextMinerAction(), uint8(DegenerusGameStorage.MinerAction.RequestMidday), "mid-day request is due");
        game.mineRun(0);

        // Fulfill mid-day VRF
        uint256 reqId = mockVRF.lastRequestId();
        mockVRF.fulfillRandomWords(reqId, vrfWord);
        game.mineRun(0); // required publication; the callback stores only the final word

        // Word stored at indexBefore (the buffer the mid-day request sealed)
        uint256 storedWord = _readLootboxWord(indexBefore);
        assertEq(storedWord, vrfWord, "Mid-day word should be stored at correct index");
    }

    /// @notice A daily word delivered on its request day but published after the next boundary
    ///         lands unchanged in the reserved index and completes its own day.
    function test_wordWriteStaleRedirect(uint256 vrfWord) public {
        vm.assume(vrfWord > 1);

        // Complete the first post-deploy day normally
        _completeDay(0xDEAD0001);

        // Next day (day 3 absolute): trigger VRF request
        uint256 day3Start = _relTs(3 * 86400);
        vm.warp(day3Start);
        game.mineRun(0);
        assertTrue(game.rngLocked(), "Day 3 VRF pending");
        uint256 reqId = mockVRF.lastRequestId();

        // The request toggled the write tag, so the reserved buffer is the other one.
        uint48 reservedIndex = (_readLootboxRngIndex() ^ 1);

        // Deliver on day 3 and leave the word unpublished.
        mockVRF.fulfillRandomWords(reqId, vrfWord);
        _lastFulfilledReqId = reqId;

        // Cross into day 4 before any publication.
        vm.warp(_relTs(4 * 86400));

        // The publishing call may also drain the read consumers and issue the next request,
        // which recycles this buffer, so the publication event is the witness.
        vm.recordLogs();
        game.mineRun(0);
        uint256 storedWord = _publishedAt(vm.getRecordedLogs(), reservedIndex, reqId);
        assertEq(storedWord, vrfWord, "the late publication carries the delivered word");

        // When the publishing call already completed day 3 (and may have opened a mid-day
        // request this harness never answers), there is nothing left for this request.
        if (_readVrfRequestId() == reqId) game.mineRun(0);

        // Process day 3 until its request is retired (the completing call may issue
        // day 4's request); its word is still the published word until then.
        for (uint256 i = 0; i < 50; i++) {
            if (!game.rngLocked() || _readVrfRequestId() != reqId) break;
            assertEq(_readLootboxWord(reservedIndex), storedWord, "the word stays at the reserved index");
            game.mineRun(0);
        }
        assertEq(game.rngWordForDay(_relDay(3)), vrfWord, "the late word completes its own day");
    }

    /// @notice A coordinator swap re-sends the stalled request for the same reserved index, and
    ///         its word (landing days late) finalizes that index: nothing is orphaned.
    function test_swapReissueFinalizesTheReservedIndex() public {
        // Complete the first post-deploy day (day 2) normally
        _completeDay(0xDEAD0001);

        // Next day (day 3 absolute): trigger VRF request
        vm.warp(_relTs(3 * 86400));
        game.mineRun(0);
        assertTrue(game.rngLocked(), "Day 3 VRF pending");
        uint48 reservedIndex = (_readLootboxRngIndex() ^ 1);

        // Coordinator swap: the same request is re-sent on the new coordinator
        MockVRFCoordinator newVRF = _doCoordinatorSwap();
        mockVRF = newVRF;
        assertEq((_readLootboxRngIndex() ^ 1), reservedIndex, "the reserved index is kept");
        assertEq(_readLootboxWord(reservedIndex), 0, "no word yet");

        // The re-sent request is answered two days late and finishes day 3
        vm.warp(_relTs(5 * 86400));
        newVRF.fundSubscription(1, 100e18);
        uint256 published = _fulfillAndDrain(newVRF, 0xDEAD0005, reservedIndex);
        assertTrue(published != 0, "the re-sent request's word finalizes the reserved index");
    }

    function _deliverCallback(uint256 request, uint256 word) private {
        uint256[] memory words = new uint256[](1);
        words[0] = word;
        vm.prank(address(mockVRF));
        game.rawFulfillRandomWords(request, words);
    }

    function test_ZeroRequestIdCannotPublishUnrequestedEntropy() public {
        uint48 index = _readLootboxRngIndex();
        _deliverCallback(0, 42);
        assertEq(_readLootboxWord(index ^ 1), 0);
        assertEq(_readLootboxRngIndex(), index);
    }

    /// @notice A callback for a superseded request cannot fulfill a newly reserved word.
    function test_wordWriteIdempotent(uint256 vrfWord) public {
        vm.assume(vrfWord > 1);
        _holdMiddayRequests();
        uint48 indexBefore = _readLootboxRngIndex();
        _completeDay(vrfWord);
        uint256 oldRequest = mockVRF.lastRequestId();
        // The coordinator answers each request once: a second answer to the consumed request is outside the model.
        assertEq(_readLootboxWord(indexBefore), vrfWord, "the consumed session keeps its word");
        vm.warp(block.timestamp + 1 days);
        game.mineRun(0);
        uint256 request = mockVRF.lastRequestId();
        assertGt(request, oldRequest);
        assertEq(_readLootboxWord(indexBefore), 0, "completed normal words leave storage history");
        _deliverCallback(oldRequest, vrfWord);
        assertEq(_readLootboxWord(indexBefore ^ 1), 0, "stale callback cannot fulfill the new request");
        uint256 nextWord = (vrfWord ^ 0xBEEF) | 2;
        mockVRF.fulfillRandomWords(request, nextWord);
        for (uint256 i; i < 50 && game.rngLocked(); ++i) game.mineRun(0);
        assertEq(_readLootboxWord(indexBefore ^ 1), nextWord);
    }

    // ──────────────────────────────────────────────────────────────────────
    // Zero-State Guards
    // ──────────────────────────────────────────────────────────────────────

    /// @notice A daily word of 0 never records as 0 or as the request sentinel 1.
    function test_zeroGuardRawFulfill() public {
        uint48 buffer = _readLootboxRngIndex();
        uint24 day = game.currentDayView_g542950();
        game.mineRun(0);
        uint256 request = mockVRF.lastRequestId();
        mockVRF.fulfillRandomWords(request, 0);
        assertEq(_readRngWordCurrent(), 0, "reserved zero remains waiting");
        assertEq(_readLootboxWord(buffer), 0, "no word was published");
        assertEq(game.rngWordForDay(day), 0);
        assertTrue(game.rngLocked(), "unanswered session stays locked for retry");
        vm.warp(block.timestamp + 20 hours + 2);
        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retryGameRng, ()), 0);
        assertGt(mockVRF.lastRequestId(), request, "reserved zero requires a fresh retry");
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), 2);
        for (uint256 i; i < 100 && game.rngLocked(); ++i) game.mineRun(0);
        assertEq(_readLootboxWord(buffer), 2, "retry uses the same read buffer");
    }

    /// @notice A reserved response to a swap's re-issue waits for the retry, which is due 20 hours
    ///         after the swap and publishes its word into the same sealed buffer.
    function test_reservedWordAfterCoordinatorSwapIsRetriedAfterTheSwapClock() public {
        _completeDay(0xDEAD0001);
        vm.warp(block.timestamp + 1 days);
        game.mineRun(0);
        uint48 buffer = _readLootboxRngIndex() ^ 1;
        MockVRFCoordinator newVRF = _doCoordinatorSwap();
        uint256 swapAt = vm.getBlockTimestamp();
        mockVRF = newVRF;
        newVRF.fundSubscription(1, 100e18);
        newVRF.fulfillRandomWords(newVRF.lastRequestId(), 0);
        assertEq(_readRngWordCurrent(), 0);
        assertEq(_readLootboxWord(buffer), 0);
        uint256 request = newVRF.lastRequestId();
        vm.warp(swapAt + 20 hours - 1);
        vm.expectRevert(bytes4(keccak256("RngNotReady()")));
        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retryGameRng, ()), 0);
        assertEq(newVRF.lastRequestId(), request, "the retry waits 20 hours from the swap");
        assertEq(_readRngWordCurrent(), 0, "reserved response remains unanswered");
        vm.warp(swapAt + 20 hours);
        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retryGameRng, ()), 0);
        assertGt(newVRF.lastRequestId(), request, "the retry replaces the refused re-issue");
        // The completing call issues the next request, which recycles the buffer: read the event.
        assertEq(_fulfillAndDrain(newVRF, 2, buffer), 2, "the retried word publishes into the sealed buffer");
    }

    /// @dev Answer the live request and drain its session until its day completes. A late answer
    ///      can complete its day after the next boundary, and the completing call then issues
    ///      the next request, so the drain also stops once the request ID moves on. Returns the
    ///      word published at `index` while the answered request was still live (the next
    ///      request recycles that buffer).
    function _fulfillAndDrain(MockVRFCoordinator vrf, uint256 word, uint48 index)
        internal returns (uint256 published)
    {
        uint256 request = vrf.lastRequestId();
        assertEq(_readVrfRequestId(), request, "answering the live request");
        vrf.fulfillRandomWords(request, word);
        // One call may publish, drain the read consumers and issue the next request, which
        // recycles this buffer; the publication event is the durable witness.
        vm.recordLogs();
        for (uint256 i = 0; i < 50; i++) {
            if (!game.rngLocked() || _readVrfRequestId() != request) break;
            game.mineRun(0);
        }
        published = _publishedAt(vm.getRecordedLogs(), index, request);
        assertTrue(!game.rngLocked() || _readVrfRequestId() != request, "answered request's day completes");
    }

    /// @dev The word LootboxRngApplied published at `index` for `request` (0 if none); at most once.
    function _publishedAt(Vm.Log[] memory logs, uint48 index, uint256 request) internal view returns (uint256 word) {
        bytes32 topic = keccak256("LootboxRngApplied(uint48,uint256,uint256)");
        uint256 count;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(game) || logs[i].topics.length == 0 || logs[i].topics[0] != topic) continue;
            (uint48 idx, uint256 w, uint256 rid) = abi.decode(logs[i].data, (uint48, uint256, uint256));
            if (idx == index && rid == request) { word = w; ++count; }
        }
        assertLe(count, 1, "an index is published once per request");
    }

    /// @notice A mid-day word of 0 is refused: nothing is published and the reservation waits.
    function test_zeroGuardMidDay() public {
        _setupForMidDayRng();
        uint48 buffer = _readLootboxRngIndex();
        assertEq(game.nextMinerAction(), uint8(DegenerusGameStorage.MinerAction.RequestMidday), "mid-day request is due");
        game.mineRun(0);
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), 0);
        assertEq(_readRngWordCurrent(), 0, "reserved zero remains waiting");
        assertEq(_readLootboxWord(buffer), 0, "midday zero is never published");
        assertFalse(game.isRngFulfilled());
        assertEq(_readLootboxRngIndex(), buffer ^ 1, "the reservation remains unchanged");
    }

    // ──────────────────────────────────────────────────────────────────────
    // Full Purchase-to-Open Lifecycle
    // ──────────────────────────────────────────────────────────────────────

    /// @notice Full daily lifecycle: purchase -> mineFlip -> VRF fulfill -> process -> the engine opens the box.
    function test_fullLifecycleDailyPath() public {
        address buyer = makeAddr("dailyBuyer");

        // Record index at purchase time
        uint48 purchaseIndex = _readLootboxRngIndex();

        // Purchase lootbox
        uint256 pos = _makePurchase(buyer, 1 ether);

        // mineFlip triggers VRF request
        game.mineRun(0);
        assertTrue(game.rngLocked(), "Should be locked after VRF request");

        // VRF fulfills
        uint256 reqId = mockVRF.lastRequestId();
        mockVRF.fulfillRandomWords(reqId, 0xDEAD0001);

        // Process until unlocked
        for (uint256 i = 0; i < 50; i++) {
            if (!game.rngLocked()) break;
            game.mineRun(0);
        }
        assertFalse(game.rngLocked(), "Should be unlocked after processing");

        // Verify word was stored before opening
        uint256 storedWord = _readLootboxWord(purchaseIndex);
        assertTrue(storedWord != 0, "Word should be stored at purchase index before open");

        // The engine's human-box stage opens the box on that word. It runs before Craps
        // maintenance, whose mid-day request for the day's elapsed windows rotates the box buffers.
        vm.startPrank(buyer);
        for (uint256 i; i < 16 && !_settled(purchaseIndex, pos); ++i) game.mineRun(0);
        vm.stopPrank();
        assertTrue(_settled(purchaseIndex, pos), "the engine opened the box on its word");
    }

    /// @notice Full mid-day lifecycle: purchase -> mid-day request -> VRF fulfill -> the engine opens the box.
    function test_fullLifecycleMidDayPath() public {
        // Setup: complete a day first so daily word exists for today. Closed Craps windows are
        // settled first so the publication below arms no further window and requests nothing.
        _setupForMidDayRng(true);

        address buyer = makeAddr("midDayBuyer");

        // Record the index at purchase time
        uint48 purchaseIndex = _readLootboxRngIndex();

        // Purchase lootbox (creates pending ETH for the mid-day request)
        uint256 pos = _makePurchase(buyer, 1 ether);

        // The engine's mid-day request seals the write buffer
        assertEq(game.nextMinerAction(), uint8(DegenerusGameStorage.MinerAction.RequestMidday), "mid-day request is due");
        game.mineRun(0);

        // VRF fulfills mid-day; the callback stores the word and the next miner call publishes it.
        uint256 reqId = mockVRF.lastRequestId();
        mockVRF.fulfillRandomWords(reqId, 0xCAFE);
        game.mineRun(0); // mandatory midday publication

        // Verify word stored
        uint256 storedWord = _readLootboxWord(purchaseIndex);
        assertTrue(storedWord != 0, "Mid-day word should be stored at purchase index");

        // The engine's human-box stage opens the box on that word.
        vm.startPrank(buyer);
        _mineAll(16);
        vm.stopPrank();
        assertTrue(_settled(purchaseIndex, pos), "the engine opened the box on its word");
    }

    /// @notice Before VRF fulfillment the engine waits (RngNotReady) and the box is DEFERRED,
    ///         not dropped: it stays queued for the human-box stage of its word.
    function test_fullLifecycleRngNotReady() public {
        address buyer = makeAddr("notReadyBuyer");

        // Record index at purchase time
        uint48 purchaseIndex = _readLootboxRngIndex();

        // Purchase lootbox
        uint256 pos = _makePurchase(buyer, 1 ether);
        uint256 entry = _entry(purchaseIndex, pos);

        // mineFlip triggers VRF request (write tag toggles)
        game.mineRun(0);
        assertTrue(game.rngLocked(), "Should be locked after VRF request");

        // Do NOT fulfill VRF -- word at purchaseIndex is still 0

        // The engine's only action is to wait for the word; the box stays queued (deferred,
        // not dropped) for the human-box stage once the word lands.
        vm.prank(buyer);
        vm.expectRevert(bytes4(keccak256("RngNotReady()")));
        game.mineRun(0);
        assertEq(RecyclingState.readBuffer(address(game)), purchaseIndex, "the request sealed the purchase buffer");
        assertEq(RecyclingState.boxCount(address(game), purchaseIndex), pos + 1, "the seal latched the entry");
        assertEq(_entry(purchaseIndex, pos), entry, "the entry is intact");
        assertFalse(_settled(purchaseIndex, pos), "box still queued -- not consumed while the word is pending");
    }

    /// @notice Multiple indices: purchases at different indices each use their respective VRF word.
    function test_fullLifecycleMultipleIndices() public {
        address buyer = makeAddr("multiBuyer");
        _holdMiddayRequests();

        // First index: purchase at index N on day 2 (setUp already warped to day 2)
        uint48 indexN = _readLootboxRngIndex();
        uint256 posN = _makePurchase(buyer, 1 ether);

        // Complete the first post-deploy day (stores word at indexN)
        _completeDay(0xDEAD0001);
        uint256 wordN = _readLootboxWord(indexN);
        assertGt(wordN, 0);
        assertTrue(game.boxIndexComplete(indexN), "first read settled before next request");
        assertTrue(_settled(indexN, posN), "the first day's box opened on its word");

        // Next day (day 3 absolute): purchase in the other buffer
        vm.warp(_relTs(3 * 86400));
        uint48 indexN1 = _readLootboxRngIndex();
        assertEq(indexN1, indexN ^ 1, "Index should have toggled after first day");

        uint256 posN1 = _makePurchase(buyer, 1 ether);

        // Complete the second day (stores word at indexN1)
        _completeDay(0xDEAD0002);

        // The previous cycle is settled and invalidated; its event is the replay source.
        assertEq(_readLootboxWord(indexN), 0);
        uint256 wordN1 = _readLootboxWord(indexN1);
        assertTrue(wordN != 0, "First cycle had a nonzero committed word");
        assertTrue(wordN1 != 0, "Word at indexN+1 should be nonzero");
        assertTrue(wordN != wordN1, "Different days should have different words");

        // Both boxes open in order: each day's human-box stage consumed its own cohort's entry.
        vm.startPrank(buyer);
        _mineAll(16);
        vm.stopPrank();
        assertTrue(_settled(indexN1, posN1), "the second day's box opened on its word");
    }
}
