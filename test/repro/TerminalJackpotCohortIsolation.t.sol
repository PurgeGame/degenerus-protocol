// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {claimableBalance} from "../helpers/ClaimableBalance.sol";
import {Vm} from "forge-std/Vm.sol";

import {RecyclingState} from "../helpers/RecyclingState.sol";
import {TicketQueueStorage as RingStorage} from "../fuzz/helpers/TicketQueueStorage.sol";
import {DeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {DegenerusGame} from "../../contracts/DegenerusGame.sol";
import {BucketSeed} from "../helpers/BucketSeed.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @dev Etch-only storage overlay used to construct and inspect exact terminal states while every
///      measured advance still executes the production DegenerusGame runtime.
contract TerminalCohortSeeder is DegenerusGame, BucketSeed {
    function exposedVrfDead() external view returns (bool) { return _vrfDead(); }

    function seedPhase(bool inJackpot, bool isLastPurchase, bool locked) external {
        jackpotPhaseFlag = inJackpot;
        lastPurchaseDay = isLastPurchase;
        rngLockedFlag = locked;
    }

    function exposedGameOverTicketLevel(uint24 lvl) external view returns (uint24) {
        return _gameOverTicketLevel(lvl);
    }

    function seedTerminalState(
        uint24 lvl,
        bool inJackpot,
        bool isLastPurchase,
        bool locked,
        bool readDrained,
        uint256 preFreezeWord,
        uint24 queueLevel,
        address readPlayer,
        address writePlayer,
        uint32 entriesEach
    ) external {
        uint24 day = _wallDay();

        purchaseStartDay = day - 30;
        dailyIdx = day;
        dailyComplete = !inJackpot && !isLastPurchase;
        lastDailyRequestWallDay = day - 1;
        lastDailyCompletedAt = uint48(block.timestamp - (dailyComplete ? 1 days : 30 days));
        level = lvl;
        jackpotPhaseFlag = inJackpot;
        jackpotCounter = 0;
        lastPurchaseDay = isLastPurchase;
        rngLockedFlag = locked;
        phaseTransitionActive = false;
        gameOver = false;
        dailyJackpotCoinTicketsPending = false;
        ticketsFullyProcessed = readDrained;
        ticketWriteSlot = false;
        prizePoolFrozen = false;

        // Only one word exists. A held daily request may have delivered its final
        // word; an unanswered request has the nonzero waiting payload and no ready bit.
        lootboxRngPacked = 2;
        if (locked && preFreezeWord > 1) {
            rngWordCurrent = preFreezeWord; _setRngComplete(false);
        } else {
            rngWordCurrent = RNG_WORD_WAITING;
        }
        if (locked) _setRngRequest(777); else _clearRngRequest();
        _setRngSessionPublished(!locked);
        // A delivered request is inside its own 30-day window. The independent
        // completion clock still forces a hard ending in jackpot/transition states.
        rngRequestTime = locked ? uint48(block.timestamp - (preFreezeWord > 1 ? 2 days : 120 days)) : 1;

        ticketCursor = 0;
        ticketLevel = 0;
        foilGenerationDay = 0;
        foilFirstDrawDay = 0;
        foilCursor = 0;

        if (readPlayer != address(0) && entriesEach != 0) {
            _seedQueue(_tqReadKey(queueLevel), readPlayer, entriesEach);
        }
        if (writePlayer != address(0) && entriesEach != 0) {
            _seedQueue(_tqWriteKey(queueLevel), writePlayer, entriesEach);
        }
    }

    function seedGraceOnlyTerminalState(
        uint24 lvl,
        address readPlayer,
        uint32 entries
    ) external {
        uint24 day = _wallDay();

        // Trigger game-over through a daily request with nothing delivered for 30 days (VRF
        // dead). dailyIdx stays at `day`, keeping the deadman false and the day caught up and
        // sealed, so the purchase deadline stays off: the dead request is the only trigger.
        purchaseStartDay = day;
        dailyIdx = day;
        dailyComplete = false;
        lastDailyRequestWallDay = day;
        lastDailyCompletedAt = uint48(block.timestamp);
        level = lvl;
        _setLevelPrizePool(lvl, type(uint256).max);
        jackpotPhaseFlag = false;
        lastPurchaseDay = false;
        rngLockedFlag = true;
        gameOver = false;
        ticketsFullyProcessed = false;
        ticketWriteSlot = false;
        prizePoolFrozen = true;

        rngWordCurrent = RNG_WORD_WAITING;
        _recordDailyRng(day, 0);
        _setRngRequest(777);
        _setRngSessionPublished(false);
        rngRequestTime = uint48(block.timestamp - 30 days);

        lootboxRngPacked = 1;
        rngFlagsAndNudges |= uint16(1) << 12;
        // The outstanding request has no delivered payload; its paid cohort remains queued.
        ticketCursor = 0;
        ticketLevel = 0;
        _seedQueue(_tqReadKey(lvl + 1), readPlayer, entries);
    }

    function seedFoilWrite(uint24 lvl, address player) external {
        uint32 id = _seedWallet(player);
        _foilAppend(_foilWriteKey(), (uint256(id) << 192) | (uint256(lvl) << 160) | uint256(uint160(player)));
        foilRecord[lvl & 3][id] = (uint256(20000) << _FOIL_MULT_SHIFT)
            | (uint256(100) << _FOIL_SCORE_SHIFT) | (uint256(lvl) << _FOIL_LEVEL_SHIFT);
    }

    function setFoilParity(bool writeSlot) external { ticketWriteSlot = writeSlot; foilWriteSlot = writeSlot; }

    function seedFoilRead(uint24 lvl, address player, bool processed) external {
        uint32 id = _seedWallet(player);
        _foilAppend(_foilReadKey(), (uint256(id) << 192) | (uint256(lvl) << 160) | uint256(uint160(player)));
        uint256 record = (uint256(20000) << _FOIL_MULT_SHIFT) | (uint256(100) << _FOIL_SCORE_SHIFT);
        if (processed) {
            _seedBucket(lvl, 0, player, 16);
            record |= _FOIL_READY;
            foilCursor = 1;
        }
        foilRecord[lvl & 3][id] = record | (uint256(lvl) << _FOIL_LEVEL_SHIFT);
    }

    function foilCursorState() external view returns (uint256) { return foilCursor; }

    function foilState(uint24 lvl, address player) external view returns (uint256 writeLength, uint256 readLength, bool ready) {
        return (foilWriteCount, foilReadCount, _foilRecordWord(_walletIdOf(player), lvl) & _FOIL_READY != 0);
    }

    function seedEveryTrait(uint24 lvl, address player) external {
        for (uint16 trait; trait < 256; ++trait) {
            _seedBucket(lvl, uint8(trait), player, 1);
        }
    }

    function seedWriteQueue(uint24 lvl, address player, uint32 entries) external {
        _seedQueue(_tqWriteKey(lvl), player, entries);
    }

    function holderEntryCount(uint24 lvl, address player) external view returns (uint256 count) {
        for (uint16 trait; trait < 256; ++trait) {
            uint256 len = _bucketLength(lvl, uint8(trait));
            for (uint256 i; i < len; ++i) {
                if (_bucketOwnerAt(lvl, uint8(trait), i) == player) ++count;
            }
        }
    }

    function totalQueuedOwed(uint24 lvl, address player) external view returns (uint256) {
        return uint256(uint32(_owedOf(lvl, player) >> 8)) +
            uint256(uint32(_owedOf(lvl | TICKET_SLOT_BIT, player) >> 8));
    }

    function ticketBufferState() external view returns (bool writeSlot, bool readDrained) {
        return (ticketWriteSlot, ticketsFullyProcessed);
    }

    function _seedQueue(uint24 key, address player, uint32 entries) private {
        uint80 ownerBits = (uint80(_seedWallet(player)) << OWNER_IDX_SHIFT);
        _tqAppend(key, uint32(ownerBits >> OWNER_IDX_SHIFT));
        _seedOwedAt(key, player, ownerBits | (uint80(entries) << 8));
    }
}

/// @title TerminalJackpotCohortIsolation
/// @notice Proves the terminal level policy and, critically, that a jackpot ticket bought after
///         the RNG commitment cannot be promoted from the write buffer into the terminal draw.
contract TerminalJackpotCohortIsolation is DeployProtocol {
    bytes private realGameCode;

    uint24 private constant LEVEL = 777;
    uint32 private constant ENTRIES = 8;
    uint256 private constant TERMINAL_WORD = uint256(keccak256("terminal-word")) | 1;
    uint256 private constant PRE_FREEZE_WORD = uint256(keccak256("pre-freeze-word")) | 1;

    address private committedBuyer;
    address private frozenBuyer;
    address private lateBuyer;
    address private currentLevelWinner;
    address private nextLevelWinner;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 200 days);
        realGameCode = address(game).code;

        committedBuyer = makeAddr("committedBuyer");
        frozenBuyer = makeAddr("frozenBuyer");
        lateBuyer = makeAddr("lateBuyer");
        currentLevelWinner = makeAddr("currentLevelWinner");
        nextLevelWinner = makeAddr("nextLevelWinner");
    }

    function testTerminalLevelMatrixUsesLogicalCommittedCohort() public {
        TerminalCohortSeeder seeder = _installSeeder();

        seeder.seedPhase(false, false, false);
        assertEq(seeder.exposedGameOverTicketLevel(LEVEL), LEVEL + 1, "ordinary purchase -> next level");

        seeder.seedPhase(false, true, false);
        assertEq(seeder.exposedGameOverTicketLevel(LEVEL), LEVEL + 1, "unrequested last-purchase -> next level");

        seeder.seedPhase(false, true, true);
        assertEq(seeder.exposedGameOverTicketLevel(LEVEL), LEVEL, "locked transition -> promoted level");

        seeder.seedPhase(true, false, false);
        assertEq(seeder.exposedGameOverTicketLevel(LEVEL), LEVEL, "jackpot -> current level");

        _restoreGame();
    }

    function testHardDeadlineDuringJackpotRetainsUncreatedClaimWeights() public {
        // Queue roots recycle under an absolute-level tag: the jump to level 777 models every
        // earlier level's queue as drained so the level-777 roots can bind.
        RingStorage.retireCompleted(address(game), LEVEL - 1);
        TerminalCohortSeeder seeder = _installSeeder();
        seeder.seedTerminalState(
            LEVEL,
            true,
            false,
            true,
            false,
            PRE_FREEZE_WORD,
            LEVEL,
            committedBuyer,
            frozenBuyer,
            ENTRIES
        );
        // Seed deterministic payout sentinels at both candidate levels. Only the current-level
        // sentinel may claim terminal ETH when jackpotPhaseFlag is true.
        seeder.seedEveryTrait(LEVEL, currentLevelWinner);
        seeder.seedEveryTrait(LEVEL + 1, nextLevelWinner);
        _restoreGame();
        vm.deal(address(game), 100 ether);

        uint256 requests = mockVRF.lastRequestId();
        vm.recordLogs();
        _finishHardEnding();
        _assertOnlyCurrentLevelClaims(vm.getRecordedLogs());
        assertEq((uint256(game.extsload_g2807007(bytes32(0))) >> 254) & 1, 0, "hard ending revokes callback authority");
        assertEq(mockVRF.lastRequestId(), requests, "hard ending requests no new entropy");
        assertEq(_holderEntryCount(LEVEL, committedBuyer), 0, "unfinished read tickets stay uncreated");
        assertEq(_holderEntryCount(LEVEL, frozenBuyer), 0, "unfinished write tickets stay uncreated");
        assertEq(_totalQueuedOwed(LEVEL, committedBuyer), ENTRIES, "read claim weight retained");
        assertEq(_totalQueuedOwed(LEVEL, frozenBuyer), ENTRIES, "write claim weight retained");
        assertEq(_holderEntryCount(LEVEL, currentLevelWinner), 256, "created current inventory retained");
        assertEq(claimableBalance(game, nextLevelWinner), 0, "other level receives no payout");
    }

    /// @dev The hard ending draws nothing: it fixes one pot for the latched level, which holders
    ///      claim ticket by ticket. Trait 0, position 0 names the current-level sentinel's ticket.
    function _assertOnlyCurrentLevelClaims(Vm.Log[] memory logs) private {
        bytes32 topic = keccak256("DeadVrfPayoutFixed(uint24,uint256,uint256,uint256,uint256)");
        uint256 found;
        while (found < logs.length && (logs[found].emitter != address(game) || logs[found].topics[0] != topic)) {
            ++found;
        }
        assertLt(found, logs.length, "the ending fixed a deterministic payout");
        assertEq(uint256(logs[found].topics[1]), LEVEL, "the payout is fixed for the current level");
        (uint256 pot, uint256 created, uint256 uncreated, uint256 traits) =
            abi.decode(logs[found].data, (uint256, uint256, uint256, uint256));
        assertEq(created, 256, "one level's created tickets share the pot");

        uint256[] memory refs = new uint256[](1);
        uint32 nextId = game.walletIdOf_g3120(nextLevelWinner);
        vm.expectRevert(bytes4(keccak256("E()")));
        game.claimDeadVrf(nextId, refs);

        game.claimDeadVrf(game.walletIdOf_g3120(currentLevelWinner), refs);
        uint256 share = (pot * created * 100) / (created * 100 + uncreated) / traits;
        assertGt(share, 0, "the ticket is worth something");
        assertEq(claimableBalance(game, currentLevelWinner), share, "the current-level ticket claims its share");
    }

    function testPurchaseTerminalFreezesUnsnappedNextLevelBeforeRequest() public {
        TerminalCohortSeeder seeder = _installSeeder();
        seeder.seedTerminalState(
            LEVEL,
            false,
            false,
            false,
            true,
            0,
            LEVEL + 1,
            address(0),
            committedBuyer,
            ENTRIES
        );
        _restoreGame();
        vm.deal(address(game), 100 ether);

        _decideEnding();
        // No RNG boundary existed, so terminal entry must first swap write->read, then request VRF.
        game.mineRun(0);
        assertTrue(game.rngLocked(), "terminal VRF request opened after cohort snapshot");
        assertFalse(game.gameOver(), "waiting for terminal word");
        (bool writeSlot, bool readDrained) = _ticketBufferState();
        assertTrue(writeSlot, "unsnapped purchase cohort was frozen into read slot");
        assertFalse(readDrained, "frozen cohort still awaits processing");

        uint256 requestId = mockVRF.lastRequestId();
        mockVRF.fulfillRandomWords(requestId, TERMINAL_WORD);

        // The terminal word is applied in its own transaction.
        game.mineRun(0);
        assertTrue(game.rngWordForDay(game.currentDayView_g542950() + 1) != 0, "separate terminal identity applied");
        assertEq(_holderEntryCount(LEVEL + 1, committedBuyer), 0, "the application runs no drain batch");

        // Drain the frozen cohort, then settle in a separate transaction.
        game.mineRun(0);
        assertGt(_holderEntryCount(LEVEL + 1, committedBuyer), 0, "purchase cohort materialized at level+1");
        assertFalse(game.gameOver(), "payout remains isolated after the finishing batch");

        game.mineRun(0);
        assertTrue(game.gameOver(), "purchase-phase terminal settlement completes");
        assertEq(_totalQueuedOwed(LEVEL + 1, committedBuyer), 0, "committed purchase queue drained");
    }

    function testFoilOnlyWriteCohortEntersTerminalJackpot() public {
        _assertFoilWriteCohortEntersTerminalJackpot(false);
    }

    function testFoilAndOrdinaryWriteCohortEnterTerminalJackpot() public {
        _assertFoilWriteCohortEntersTerminalJackpot(true);
    }

    function _assertFoilWriteCohortEntersTerminalJackpot(bool withOrdinary) private {
        address foilBuyer = makeAddr("terminalFoilBuyer");
        TerminalCohortSeeder seeder = _installSeeder();
        seeder.seedTerminalState(
            LEVEL, false, false, false, true, 0, LEVEL + 1,
            address(0), withOrdinary ? committedBuyer : address(0), withOrdinary ? ENTRIES : 0
        );
        seeder.seedFoilWrite(LEVEL + 1, foilBuyer);
        _restoreGame();
        vm.deal(address(game), 100 ether);

        _decideEnding();
        game.mineRun(0);
        assertTrue(game.rngLocked(), "terminal request opened");
        seeder = _installSeeder();
        (uint256 writeLength, uint256 readLength, bool ready) = seeder.foilState(LEVEL + 1, foilBuyer);
        assertEq(writeLength, 0, "paid foil frozen before terminal request");
        assertEq(readLength, 1, "foil committed to terminal read cohort");
        assertFalse(ready, "foil waits for its committed word");
        // A foil appended after the request must remain outside this draw.
        seeder.seedFoilWrite(LEVEL + 1, lateBuyer);
        _restoreGame();

        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), TERMINAL_WORD);
        game.mineRun(0);
        assertEq(_holderEntryCount(LEVEL + 1, foilBuyer), 0, "application does not generate entries");
        for (uint256 i; i < 8 && _holderEntryCount(LEVEL + 1, foilBuyer) == 0; ++i) {
            game.mineRun(0);
            assertFalse(game.gameOver(), "foil generation completes before terminal payout");
        }
        assertEq(_holderEntryCount(LEVEL + 1, foilBuyer), 16, "all paid foil entries enter final inventory");
        seeder = _installSeeder();
        (writeLength, readLength, ready) = seeder.foilState(LEVEL + 1, foilBuyer);
        assertTrue(ready, "paid foil was processed");
        (, , bool lateReady) = seeder.foilState(LEVEL + 1, lateBuyer);
        assertFalse(lateReady, "post-request foil remains unprocessed");
        _restoreGame();

        for (uint256 i; i < 8 && !game.gameOver(); ++i) game.mineRun(0);
        assertTrue(game.gameOver(), "terminal payout completes");
        assertEq(_holderEntryCount(LEVEL + 1, foilBuyer), 16, "foil entries retained after payout");
        assertEq(_holderEntryCount(LEVEL + 1, lateBuyer), 0, "post-request foil never enters draw");
        if (withOrdinary) assertGt(_holderEntryCount(LEVEL + 1, committedBuyer), 0, "ordinary entries also generated");
    }

    function testPartialReadFoilThenWriteFoilAtEvenParity() public {
        _assertPartialReadAndWriteFoils(false);
    }

    function testPartialReadFoilThenWriteFoilAtOddParity() public {
        _assertPartialReadAndWriteFoils(true);
    }

    function _assertPartialReadAndWriteFoils(bool writeSlot) private {
        address processedBuyer = makeAddr("processedTerminalFoil");
        address readBuyer = makeAddr("readTerminalFoil");
        address writeBuyer = makeAddr("writeTerminalFoil");
        address irrelevantBuyer = makeAddr("irrelevantTerminalFoil");
        TerminalCohortSeeder seeder = _installSeeder();
        seeder.seedTerminalState(LEVEL, false, false, true, false, PRE_FREEZE_WORD,
            LEVEL + 1, address(0), address(0), 0);
        seeder.setFoilParity(writeSlot);
        seeder.seedFoilRead(LEVEL + 1, processedBuyer, true);
        seeder.seedFoilRead(LEVEL + 1, readBuyer, false);
        seeder.seedFoilWrite(LEVEL + 1, writeBuyer);
        seeder.seedFoilWrite(LEVEL + 2, irrelevantBuyer);
        _restoreGame();
        vm.deal(address(game), 100 ether);

        _decideEnding();
        game.mineRun(0); // Release the earlier request; retain its delivered word.
        seeder = _installSeeder();
        assertEq(seeder.foilCursorState(), 1, "earlier partial foil cursor preserved");
        _restoreGame();
        for (uint256 i; i < 12 && mockVRF.lastRequestId() == 0; ++i) game.mineRun(0);
        assertGt(mockVRF.lastRequestId(), 0, "terminal request follows old read completion");
        assertTrue(game.rngLocked(), "terminal word still pending");
        assertEq(_holderEntryCount(LEVEL + 1, processedBuyer), 16, "processed prefix not duplicated");
        assertEq(_holderEntryCount(LEVEL + 1, readBuyer), 16, "old read generated before next request");
        assertEq(_holderEntryCount(LEVEL + 1, writeBuyer), 0, "new read awaits terminal word");
        seeder = _installSeeder();
        (uint256 writeLength, uint256 readLength,) = seeder.foilState(LEVEL + 1, writeBuyer);
        assertEq(writeLength, 0, "terminal swap consumed write cohort exactly once");
        assertEq(readLength, 2, "both write records committed before terminal word");
        _restoreGame();

        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), TERMINAL_WORD);
        game.mineRun(0);
        assertFalse(game.gameOver(), "application cannot pay terminal jackpot");
        for (uint256 i; i < 8 && _holderEntryCount(LEVEL + 1, writeBuyer) == 0; ++i) {
            game.mineRun(0);
            assertFalse(game.gameOver(), "finishing foil drain returns before payout");
        }
        assertEq(_holderEntryCount(LEVEL + 1, writeBuyer), 16, "terminal write generated exactly once");
        for (uint256 i; i < 8 && !game.gameOver(); ++i) game.mineRun(0);
        assertTrue(game.gameOver(), "terminal payout completes");
        assertEq(_holderEntryCount(LEVEL + 1, processedBuyer), 16, "prefix still exactly sixteen");
        assertEq(_holderEntryCount(LEVEL + 1, readBuyer), 16, "old read still exactly sixteen");
        assertEq(_holderEntryCount(LEVEL + 1, writeBuyer), 16, "write still exactly sixteen");
        seeder = _installSeeder();
        (, , bool irrelevantReady) = seeder.foilState(LEVEL + 2, irrelevantBuyer);
        assertFalse(irrelevantReady, "irrelevant level never generated for terminal draw");
        _restoreGame();
    }

    function testHardDeadlineDuringTransitionUsesPromotedReadCohort() public {
        TerminalCohortSeeder seeder = _installSeeder();
        seeder.seedTerminalState(
            LEVEL,
            false,
            true,
            true,
            false,
            PRE_FREEZE_WORD,
            LEVEL,
            committedBuyer,
            address(0),
            ENTRIES
        );
        // A later purchase in this raw phase is already routed to promoted LEVEL+1 and must remain
        // outside the terminal draw selected from the pre-request purchase cohort at LEVEL.
        seeder.seedWriteQueue(LEVEL + 1, lateBuyer, ENTRIES);
        _restoreGame();
        vm.deal(address(game), 100 ether);

        uint256 requests = mockVRF.lastRequestId();
        _finishHardEnding();
        assertEq((uint256(game.extsload_g2807007(bytes32(0))) >> 254) & 1, 0, "hard ending revokes callback authority");
        assertEq(mockVRF.lastRequestId(), requests, "no terminal RNG is needed");
        assertEq(_holderEntryCount(LEVEL, committedBuyer), 0, "promoted tickets stay uncreated");
        assertEq(_totalQueuedOwed(LEVEL, committedBuyer), ENTRIES, "promoted claim weight retained");
        assertEq(_holderEntryCount(LEVEL + 1, lateBuyer), 0, "later level remains excluded");
        assertEq(_totalQueuedOwed(LEVEL + 1, lateBuyer), ENTRIES, "later queue untouched");

    }

    function testRefusedTerminalRequestsKeepOneTimerAndNoCallbackAuthority() public {
        TerminalCohortSeeder seeder = _installSeeder();
        seeder.seedTerminalState(LEVEL, false, false, false, true, 0, LEVEL + 1, address(0), address(0), 0);
        _restoreGame();
        vm.deal(address(game), 100 ether);
        _decideEnding();
        vm.mockCallRevert(address(mockVRF), bytes4(keccak256("requestRandomWords((bytes32,uint256,uint16,uint32,uint32,bytes))")), abi.encodeWithSignature("Error(string)", "refused"));
        game.mineRun(0); // arms and asks; the refusal is recorded
        uint256 state = uint256(game.extsload_g2807007(bytes32(0)));
        uint256 stamp = (state >> 48) & type(uint48).max;
        assertGt(stamp, 1, "first attempt arms a real refusal timer");
        assertEq((state >> 254) & 1, 0, "failed request has no callback authority");
        assertEq((state >> 255) & 1, 0, "terminal session remains unpublished");
        assertEq(uint64(uint256(game.extsload_g2807007(bytes32(GameSlots.VRF_REQUEST_ID))) >> (8 * GameSlots.VRF_REQUEST_ID_OFFSET)), 0, "no request in flight after the refusal");
        mockVRF.fulfillRandomWordsRaw(1, address(game), 42);
        assertEq(RecyclingState.currentWord(address(game)), 0, "idle ID cannot authorize a terminal callback");
        for (uint256 i; i < 3; ++i) {
            vm.warp(vm.getBlockTimestamp() + 1 hours);
            // A refused request with nothing else to do returns without progress or reward.
            game.mineRun(0);
            state = uint256(game.extsload_g2807007(bytes32(0)));
            assertEq((state >> 48) & type(uint48).max, stamp, "refusal cannot reset the timeout");
            assertEq((state >> 254) & 1, 0, "refused request has no callback authority");
        }
        vm.warp(stamp + 30 days);
        seeder = _installSeeder();
        assertTrue(seeder.exposedVrfDead(), "unanswered terminal attempt expires without a live ID");
        _restoreGame();
        vm.clearMockedCalls();
        for (uint256 i; i < 5 && !game.gameOver(); ++i) game.mineRun(0);
        assertTrue(game.gameOver(), "refused terminal RNG cannot strand the ending");
    }

    function testExpiredStallEndsDeterministicallyWithoutDrawing() public {
        TerminalCohortSeeder seeder = _installSeeder();
        seeder.seedGraceOnlyTerminalState(LEVEL, committedBuyer, ENTRIES);
        _restoreGame();
        vm.deal(address(game), 100 ether);

        // The request has had nothing delivered for 30 days: VRF is dead, and the ending uses no
        // entropy at all. The committed cohort is counted, never drawn or drained.
        assertTrue(game.livenessTriggered(), "the dead request is the only trigger in this fixture");
        for (uint256 i; i < 5 && !game.gameOver(); ++i) game.mineRun(0);
        assertTrue(game.gameOver(), "the deterministic ending completes");
        assertEq(_holderEntryCount(LEVEL + 1, committedBuyer), 0, "no ticket was materialized");
        assertEq(_totalQueuedOwed(LEVEL + 1, committedBuyer), ENTRIES, "the cohort stays queued for its claim");
        assertTrue(game.livenessTriggered(), "the trigger stays on after game over");
    }

    function _finishHardEnding() private {
        assertTrue(game.livenessTriggered(), "hard deadline reached");
        for (uint256 i; i < 64 && !game.gameOver(); ++i) game.mineRun{gas: 16_000_000}(0);
        assertTrue(game.gameOver(), "hard ending completes without normal consumers");
    }

    /// @dev The ending's first call only decides it (VRF alive: the loan book settles first) and
    ///      the second settles the empty book; the ending's own work starts on the next call.
    function _decideEnding() private {
        game.mineRun(0);
        game.mineRun(0);
    }

    function _installSeeder() private returns (TerminalCohortSeeder seeder) {
        vm.etch(address(game), type(TerminalCohortSeeder).runtimeCode);
        seeder = TerminalCohortSeeder(payable(address(game)));
    }

    function _restoreGame() private {
        vm.etch(address(game), realGameCode);
    }

    function _holderEntryCount(uint24 lvl, address player) private returns (uint256 count) {
        TerminalCohortSeeder seeder = _installSeeder();
        count = seeder.holderEntryCount(lvl, player);
        _restoreGame();
    }

    function _totalQueuedOwed(uint24 lvl, address player) private returns (uint256 owed) {
        TerminalCohortSeeder seeder = _installSeeder();
        owed = seeder.totalQueuedOwed(lvl, player);
        _restoreGame();
    }

    function _ticketBufferState() private returns (bool writeSlot, bool readDrained) {
        TerminalCohortSeeder seeder = _installSeeder();
        (writeSlot, readDrained) = seeder.ticketBufferState();
        _restoreGame();
    }
}
