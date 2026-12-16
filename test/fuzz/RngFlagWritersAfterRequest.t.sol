// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {JackpotBattle} from "../../contracts/JackpotBattle.sol";
import {Craps} from "../../contracts/Craps.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {RecyclingState} from "../helpers/RecyclingState.sol";

/// @title RngFlagWritersAfterRequest -- the writers of the flag word after a request.
/// @notice The game's flag word holds the nudge count, the redemption-window bit, the buffer
///         index and the completion state. Three player-reachable writers touch it: the Craps
///         table's `closeBattle`, `reverseFlip` and `redeemFlip`. After a request none of them
///         moves what that request's word selects: every protocol log of the session (Craps
///         settlements included) equals the twin's. The tests do not show where the tickets a
///         redemption queues are rolled.
contract RngFlagWritersAfterRequest is DeployProtocol {
    bytes32 private constant MINER_WORK_SIG = keccak256("MinerWork(address,uint8,uint256,uint256)");
    uint256 private constant FLAG_BIT_REDEEM_OPEN = 1 << 9;
    uint256 private constant FLAG_NUDGES = 0xff;
    uint256 private constant PRIZE_POOLS_SLOT = GameSlots.PRIZE_POOLS_PACKED;
    uint256 private constant CRAPS_PENDING_SHIFT = 250;

    error NoWork();
    error RngNotReady();
    error E();

    uint8 private constant DOOR_NUDGE = 0;
    uint8 private constant DOOR_REDEEM = 1;
    uint8 private constant WIN_BEFORE_WORD = 0;
    uint8 private constant WIN_AFTER_WORD = 1;
    uint8 private constant WIN_BETWEEN = 2;
    uint8 private constant IDLE_ACTION = 0;
    uint8 private constant WAIT_ACTION = 2;

    /// @dev Calls tried, calls landed and the first refusal selector, by door and window.
    uint256[3][2] private triedBy;
    uint256[3][2] private landedBy;
    bytes4[3][2] private refusedBy;

    address private constant KEEPER = address(0xC0FFEE);
    address private constant ALICE = address(0xA11CE);
    address private constant BOB = address(0xB0B);
    address private constant DAVE = address(0xDA7E);
    bytes32 private constant BET_SETTLED_SIG = keccak256("CrapsBetSettled(uint256,uint32,uint256,uint256)");
    bytes32 private constant DEGENERETTE_RESOLVED_SIG =
        keccak256("DegeneretteResolved(uint32,uint32,uint64,uint256,uint32,bytes)");

    /// @dev Each isolated test transaction receives its own block environment; the mid-day request
    ///      is priced off the base fee.
    modifier pricedBlock() {
        vm.fee(1 gwei);
        _;
    }

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        mockVRF.fundSubscription(1, 1_000 ether);
        _giveWalletId(KEEPER);
        vm.deal(address(game), 5_000 ether);
        _completeCurrentWork();
    }

    // ------------------------------------------------------------------------------------------
    // closeBattle after a request
    // ------------------------------------------------------------------------------------------

    struct Obs {
        uint16 flags;
        uint8 dailyComplete;
        uint48 completedAt;
        uint256 lootbox;
    }

    function _obs() private view returns (Obs memory o) {
        o.flags = uint16(uint256(vm.load(address(game), bytes32(GameSlots.RNG_FLAGS_AND_NUDGES))) >> 240);
        o.dailyComplete = uint8(uint256(vm.load(address(game), bytes32(GameSlots.DAILY_COMPLETE))) >> (8 * GameSlots.DAILY_COMPLETE_OFFSET));
        o.completedAt = uint48(uint256(vm.load(address(game), bytes32(GameSlots.LAST_DAILY_COMPLETED_AT))) >> (8 * GameSlots.LAST_DAILY_COMPLETED_AT_OFFSET));
        o.lootbox = uint256(vm.load(address(game), bytes32(GameSlots.LOOTBOX_RNG_PACKED)));
    }

    function _crapsBit(Obs memory o, uint256 index) private pure returns (bool) {
        return (o.lootbox >> (CRAPS_PENDING_SHIFT + index)) & 1 != 0;
    }

    /// @dev A custom battle with one entrant, closing one second after creation.
    function _battleWithEntrant(address player) private returns (uint64 slot) {
        Craps.Bets memory board;
        board.passLine = 3;
        board.place8 = 3;
        board.place9 = 1;
        uint128 bankroll = 6000;
        vm.prank(ContractAddresses.GAME);
        coin.mintForGame_g152734(player, uint256(bankroll) * 105 / 100);
        uint16 goal = uint16(crapsBattle.MIN_BATTLE_GOAL_MULT());
        vm.prank(ContractAddresses.OWNER_GOVERNANCE);
        slot = JackpotBattle(address(crapsBattle)).createBattle(
            600, 10, goal, 0, uint40(block.timestamp + 1), false, 0
        );
        vm.prank(player);
        lastBet = crapsBattle.enterBattle(slot, board, 1);
    }

    uint256 private lastBet;

    function _midDayRequest() private {
        _completeCurrentWork();
        _purchaseBox(1.01 ether);
        uint256 before = mockVRF.lastRequestId();
        bytes memory last;
        for (uint256 i; i < 100 && mockVRF.lastRequestId() == before; ++i) {
            bool ok;
            (ok, last) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }
        if (mockVRF.lastRequestId() == before) {
            emit log_named_uint("next miner action", game.nextMinerAction());
            emit log_named_bytes("last mineRun error", last);
        }
        assertGt(mockVRF.lastRequestId(), before, "a mid-day request is out");
        assertFalse(game.rngLocked(), "a mid-day request takes no daily lock");
    }

    /// A battle closed while a mid-day request is in flight binds the buffer that request did not
    /// seal: its stored index is the write buffer plus one, the word that session delivers does not
    /// reach it, and it settles only once a later request seals that buffer.
    function test_closeBattleDuringInFlightRequestBindsTheNextBuffer() public pricedBlock {
        uint64 slot = _battleWithEntrant(ALICE);
        uint256 bet = lastBet;
        vm.warp(block.timestamp + 2);
        _midDayRequest();
        uint256 write = (_obs().flags >> 12) & 1;
        uint48 index = JackpotBattle(address(crapsBattle)).closeBattle(slot);
        assertEq(index, write, "the close takes the write buffer");
        assertEq(crapsBattle.slotIndexOf(slot), write + 1, "the stored index is the write buffer plus one");

        _deliver(0x51D);
        _finishDay();
        assertEq(crapsBattle.wordAt(index), 0, "the session's word did not reach the write buffer");
        assertEq(crapsBattle.bonusCursorOf(slot), 0, "the read stage did not settle the field");
        assertFalse(crapsBattle.betOf(bet).settled, "the entrant is not settled by that session");

        // A later request seals the buffer; its word settles the field.
        vm.warp(block.timestamp + 1 days);
        _mineToDailyRequest();
        _deliver(0x7E57);
        _finishDay();
        assertTrue(crapsBattle.betOf(bet).settled, "the next request's word settles the entrant");
    }


    /// A battle closed before the daily request is settled by that request's word. Closing two more
    /// between the request and the end of its cohort arms the write buffer: the flag word, the
    /// completion state and the certificate time are untouched and only the write-side Craps
    /// pending bit is set. The session's protocol logs, the earlier battle's settlement among them,
    /// equal the twin's; the write buffer gets no word and the two later battles stay unsettled.
    function testCloseBattleAfterRequestLeavesGameFlagsUnchanged() public pricedBlock {
        uint64 slotP = _battleWithEntrant(DAVE);
        uint256 betP = lastBet;
        uint64 slotA = _battleWithEntrant(ALICE);
        uint256 betA = lastBet;
        uint64 slotB = _battleWithEntrant(BOB);
        uint256 betB = lastBet;
        uint64 slotC = _battleWithEntrant(KEEPER);

        vm.warp(block.timestamp + 1 days);
        uint48 indexP = JackpotBattle(address(crapsBattle)).closeBattle(slotP);
        _mineToDailyRequest();
        assertTrue(game.rngLocked(), "the daily request is out");
        Obs memory atRequest = _obs();
        uint256 write = (atRequest.flags >> 12) & 1;
        assertEq(indexP, write ^ 1, "the battle closed before the request is in the buffer the request sealed");
        uint256 snap = vm.snapshotState();

        // Twin A: nothing is closed after the request.
        vm.recordLogs();
        _deliver(0xD1CE);
        bytes32 quietDigest = _fold(bytes32(0), vm.getRecordedLogs());
        vm.recordLogs();
        _finishDay();
        quietDigest = _fold(quietDigest, vm.getRecordedLogs());
        Obs memory quiet = _obs();
        uint256 settledP = _countLogs(address(crapsBattle), BET_SETTLED_SIG, bytes32(betP));
        assertGt(settledP, 0, "the battle closed before the request settles in the session");
        assertTrue(crapsBattle.betOf(betP).settled, "the earlier battle's entrant is settled");
        uint256 wordP = crapsBattle.wordAt(indexP);

        // Twin B: one battle closes with the word outstanding, one after it is delivered and before
        // any mining call. The closes' own records are not part of the session.
        assertTrue(vm.revertToState(snap));
        delete _trail;
        delete _heads;
        delete _datas;
        delete _emitters;
        delete _t1s;
        uint48 index = JackpotBattle(address(crapsBattle)).closeBattle(slotA);
        assertEq(index, write, "the battle arms the write buffer");
        _assertOnlyWriteBitMoved(atRequest, _obs(), write);

        vm.recordLogs();
        _deliver(0xD1CE);
        bytes32 closedDigest = _fold(bytes32(0), vm.getRecordedLogs());
        Obs memory delivered = _obs();
        uint48 second = JackpotBattle(address(crapsBattle)).closeBattle(slotB);
        assertEq(second, write, "the second battle also arms the write buffer");
        _assertOnlyWriteBitMoved(delivered, _obs(), write);
        vm.recordLogs();
        _finishDay();
        closedDigest = _fold(closedDigest, vm.getRecordedLogs());
        Obs memory closed = _obs();
        assertEq(_countLogs(address(crapsBattle), BET_SETTLED_SIG, bytes32(betP)), settledP, "the earlier battle settles the same");
        assertEq(closedDigest, quietDigest, "every protocol log of the session equals the twin's");
        assertEq(crapsBattle.wordAt(indexP), wordP, "the sealed buffer has the same word");
        assertEq(crapsBattle.wordAt(uint48(write)), 0, "the session's word did not reach the write buffer");
        assertEq(crapsBattle.bonusCursorOf(slotA), 0, "the first later battle is not settled");
        assertEq(crapsBattle.bonusCursorOf(slotB), 0, "the second later battle is not settled");
        assertFalse(crapsBattle.betOf(betA).settled, "the first later entrant is not settled");
        assertFalse(crapsBattle.betOf(betB).settled, "the second later entrant is not settled");
        assertEq(closed.flags, quiet.flags, "the flag word ends as the twin's");
        assertEq(closed.dailyComplete, quiet.dailyComplete, "dailyComplete ends as the twin's");
        assertEq(closed.completedAt, quiet.completedAt, "the certificate time is the twin's");

        // A mid-day session: the same close arms the buffer the session did not seal.
        _midDayRequest();
        Obs memory mid = _obs();
        uint48 third = JackpotBattle(address(crapsBattle)).closeBattle(slotC);
        assertEq(third, (mid.flags >> 12) & 1, "the battle arms the write buffer in a session");
        _assertOnlyWriteBitMoved(mid, _obs(), third);
    }

    /// @dev Folded logs of the current trace from `emitter` with this event and first topic.
    function _countLogs(address emitter, bytes32 sig, bytes32 t1) private view returns (uint256 n) {
        for (uint256 i; i < _heads.length; ++i) {
            if (_emitters[i] == emitter && _heads[i] == sig && _t1s[i] == t1) ++n;
        }
    }

    function _assertOnlyWriteBitMoved(Obs memory before, Obs memory after_, uint256 write) private pure {
        assertEq(after_.flags, before.flags, "the flag word is unchanged");
        assertEq(after_.dailyComplete, before.dailyComplete, "dailyComplete is unchanged");
        assertEq(after_.completedAt, before.completedAt, "the certificate time is unchanged");
        assertTrue(_crapsBit(after_, write), "the write-side pending bit is set");
        assertEq(_crapsBit(after_, write ^ 1), _crapsBit(before, write ^ 1), "the read-side pending bit is unchanged");
    }

    // ------------------------------------------------------------------------------------------
    // reverseFlip and redeemFlip after a request
    // ------------------------------------------------------------------------------------------

    /// Under the daily lock both writers are refused before and after the word. After a mid-day
    /// request, and between the daily unlock and the end of the read consumers, they succeed and
    /// move only their own bits; the mid-day and daily sessions resolve exactly as in a run
    /// without them.
    function testNudgeAndRedeemWindowAfterRequestLeaveSelectionsUnchanged() public pricedBlock {
        _fund(ALICE, 10_000_000 ether);
        _fund(BOB, 10_000_000 ether);

        // Leg A: the daily lock refuses both writers, before and after the word.
        vm.warp(block.timestamp + 1 days);
        _mineToDailyRequest();
        assertTrue(game.rngLocked(), "the daily request is out");
        uint16 lockedFlags = _obs().flags;
        _expectRefusedWithPoolOverTarget();
        _deliver(0xFEED);
        _expectRefusedWithPoolOverTarget();
        assertEq(_obs().flags, lockedFlags, "refused writers leave the flag word alone");
        _finishDay();

        // Leg B: a mid-day request with pending boxes and a pending bet; the redemption window
        // can open (target met, lock clear).
        _completeCurrentWork();
        _seedNextPoolOverTarget();
        vm.deal(BOB, 10 ether);
        vm.prank(BOB);
        game.betDegenerette{value: 0.05 ether}(0, 0, 0.05 ether, 1, 13);
        _midDayRequest();
        uint256 snap = vm.snapshotState();
        uint16 requestFlags = _obs().flags;
        assertEq(requestFlags & FLAG_BIT_REDEEM_OPEN, 0, "the redemption window is closed at the request");

        (bytes32 digestA, bytes32 flagsA) = _mineThrough(false, 0xCAFE);
        bytes32 bobId = bytes32(uint256(game.walletIdOf_g3120(BOB)));
        assertGt(_countLogs(address(game), DEGENERETTE_RESOLVED_SIG, bobId), 0, "twin A: BOB's bet resolves in the session");
        assertTrue(vm.revertToState(snap));
        _resetRecord();
        (bytes32 digestB, bytes32 flagsB) = _crank(true, 0xCAFE);
        _logRecord("leg B");
        assertGt(_countLogs(address(game), DEGENERETTE_RESOLVED_SIG, bobId), 0, "twin B: BOB's bet resolves in the session");
        // Each door landed in each window (the word outstanding, the word delivered before any
        // mining call, between mining calls).
        for (uint8 w; w < 3; ++w) {
            assertGt(landedBy[DOOR_NUDGE][w], 0, "the nudge landed in the window");
            assertGt(landedBy[DOOR_REDEEM][w], 0, "the redemption landed in the window");
        }
        assertEq(digestB, digestA, "every protocol log of the session (boxes, bets, Craps) is the same with and without the writers");
        assertEq(flagsB, flagsA, "the flag bits other than the writers' own match at every step");

        // Leg C: between the daily unlock and the end of the read consumers. The redemption here is
        // small enough that it opens no mid-day session of its own (a larger one queues a new
        // cohort whose own word and drain would add events to the day).
        redeemQty = 200;
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _mineToDailyRequest();
        snap = vm.snapshotState();
        (bytes32 dailyA, bytes32 dailyFlagsA) = _dailyThrough(0);
        bytes32[] memory quietTrail = _trail;
        bytes32[] memory quietHeads = _heads;
        // Twin B: first the nudge alone, then the redemption alone, then both.
        assertTrue(vm.revertToState(snap));
        _resetRecord();
        (bytes32 dailyN,) = _dailyThrough(1);
        _logRecord("leg C nudge alone");
        _traceDiff("nudge alone", quietTrail, quietHeads);
        uint256[2] memory aloneN = [landedBy[DOOR_NUDGE][WIN_BETWEEN], landedBy[DOOR_REDEEM][WIN_BETWEEN]];
        assertTrue(vm.revertToState(snap));
        _resetRecord();
        (bytes32 dailyR,) = _dailyThrough(2);
        _logRecord("leg C redeem alone");
        _traceDiff("redeem alone", quietTrail, quietHeads);
        uint256[2] memory aloneR = [landedBy[DOOR_NUDGE][WIN_BETWEEN], landedBy[DOOR_REDEEM][WIN_BETWEEN]];
        assertTrue(vm.revertToState(snap));
        _resetRecord();
        (bytes32 dailyB, bytes32 dailyFlagsB) = _dailyThrough(3);
        _logRecord("leg C both");
        _traceDiff("both", quietTrail, quietHeads);
        assertGt(aloneN[DOOR_NUDGE], 0, "the nudge landed alone in the read window");
        assertEq(aloneN[DOOR_REDEEM], 0, "no redemption in the nudge-alone twin");
        assertGt(aloneR[DOOR_REDEEM], 0, "the redemption landed alone in the read window");
        assertEq(aloneR[DOOR_NUDGE], 0, "no nudge in the redemption-alone twin");
        assertGt(landedBy[DOOR_NUDGE][WIN_BETWEEN], 0, "the nudge landed in the read window");
        assertGt(landedBy[DOOR_REDEEM][WIN_BETWEEN], 0, "the redemption landed in the read window");
        assertEq(dailyN, dailyA, "the nudge alone leaves the daily read consumers unchanged");
        assertEq(dailyR, dailyA, "the redemption alone leaves the daily read consumers unchanged");
        assertEq(dailyB, dailyA, "the daily read consumers resolve the same");
        assertEq(dailyFlagsB, dailyFlagsA, "the flag bits other than the writers' own match at every step");
    }

    /// @dev The first Game log of the written twin that differs from the quiet twin's, with the
    ///      logs that follow it.
    function _traceDiff(string memory label, bytes32[] memory quietTrail, bytes32[] memory quietHeads) private {
        emit log_string(label);
        emit log_named_uint("logs: quiet", quietTrail.length);
        emit log_named_uint("logs: written", _trail.length);
        for (uint256 i; i < quietTrail.length && i < _trail.length; ++i) {
            if (quietTrail[i] == _trail[i]) continue;
            emit log_named_uint("first differing log", i);
            emit log_named_bytes32("quiet topic", quietHeads[i]);
            emit log_named_bytes32("written topic", _heads[i]);
            emit log_named_bytes("written log data", _datas[i]);
            for (uint256 k = i + 1; k < _trail.length && k < i + 6; ++k) {
                emit log_named_bytes32("written log head", _heads[k]);
            }
            for (uint256 k = i + 1; k < quietHeads.length && k < i + 6; ++k) {
                emit log_named_bytes32("quiet log head", quietHeads[k]);
            }
            return;
        }
    }

    /// @dev The refusals with the next pool over its target, so the redemption's refusal is the
    ///      lock's; the pool is put back after.
    function _expectRefusedWithPoolOverTarget() private {
        uint256 s0 = vm.snapshotState();
        _seedNextPoolOverTarget();
        _expectRefused();
        assertTrue(vm.revertToState(s0));
    }

    function _expectRefused() private {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSignature("RngLocked()"));
        game.reverseFlip(_nudgeCost());
        vm.prank(ALICE);
        vm.expectRevert(E.selector);
        game.redeemFlip(0, 4000);
    }

    /// @dev The quoted whole-FLIP cost of the next nudge: 100, then 1.5x per queued nudge.
    function _nudgeCost() private view returns (uint256 cost) {
        cost = 100;
        for (uint256 n = RecyclingState.nudgeCount(address(game)); n != 0; --n) cost = (cost * 15) / 10;
    }

    function _resetRecord() private {
        delete triedBy;
        delete landedBy;
        delete refusedBy;
    }

    function _logRecord(string memory label) private {
        emit log_string(label);
        for (uint8 d; d < 2; ++d) {
            for (uint8 w; w < 3; ++w) {
                emit log_named_uint(d == 0 ? "nudge tried" : "redeem tried", triedBy[d][w]);
                emit log_named_uint(d == 0 ? "nudge landed" : "redeem landed", landedBy[d][w]);
                emit log_named_bytes32(d == 0 ? "nudge refusal" : "redeem refusal", bytes32(refusedBy[d][w]));
            }
        }
    }

    /// @dev `mode` bit 0 nudges (ALICE), bit 1 redeems (BOB). A nudge lands when the nudge count
    ///      moves; a redemption lands when it burns FLIP from the redeemer. Every call is counted
    ///      under its door and window, and a refusal keeps its selector.
    function _writers(uint8 mode, uint8 window) private {
        if (mode & 1 != 0) {
            uint8 nudges = uint8(_obs().flags);
            vm.prank(ALICE);
            (bool ok, bytes memory err) = address(game).call(abi.encodeWithSignature("reverseFlip(uint256)", _nudgeCost()));
            ++triedBy[DOOR_NUDGE][window];
            if (ok && uint8(_obs().flags) != nudges) ++landedBy[DOOR_NUDGE][window];
            else if (!ok) refusedBy[DOOR_NUDGE][window] = bytes4(err);
        }
        if (mode & 2 != 0) {
            uint256 held = coin.balanceOf(BOB);
            vm.prank(BOB);
            (bool ok, bytes memory err) =
                address(game).call(abi.encodeWithSignature("redeemFlip(uint32,uint256)", uint32(0), redeemQty));
            ++triedBy[DOOR_REDEEM][window];
            if (ok && coin.balanceOf(BOB) < held) ++landedBy[DOOR_REDEEM][window];
            else if (!ok) refusedBy[DOOR_REDEEM][window] = bytes4(err);
        }
        vm.getRecordedLogs();
    }

    function _mineThrough(bool, uint256 word) private returns (bytes32 digest, bytes32 flags) {
        return _crank(false, word);
    }

    function _stuck() private {
        uint256 id = mockVRF.lastRequestId();
        (,, bool fulfilled) = mockVRF.pendingRequests(id);
        emit log_named_uint("rngComplete", game.rngComplete() ? 1 : 0);
        emit log_named_uint("advanceDue", game.advanceDue() ? 1 : 0);
        emit log_named_uint("rngLocked", game.rngLocked() ? 1 : 0);
        emit log_named_uint("nextMinerAction", game.nextMinerAction());
        emit log_named_uint("isRngFulfilled", game.isRngFulfilled() ? 1 : 0);
        emit log_named_uint("last request id", id);
        emit log_named_uint("last request fulfilled", fulfilled ? 1 : 0);
    }

    /// @dev One engine checkpoint at a time: the smallest allowance that makes progress, so the
    ///      certification of the daily read cohort is observable before any later request.
    function _mineOneCheckpoint() private returns (bool ok, bytes memory err) {
        for (uint256 g = 1_000_000; g <= 16_750_000; g += 250_000) {
            (ok, err) = address(game).call{gas: g}(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (ok) return (true, "");
            bytes4 sel = bytes4(err);
            if (sel == NoWork.selector || sel == RngNotReady.selector) return (false, err);
        }
    }

    /// @dev A mineRun refusal is only the no-work or not-ready answer.
    function _assertIdleRefusal(bytes memory err) private {
        bytes4 sel = bytes4(err);
        assertTrue(sel == NoWork.selector || sel == RngNotReady.selector, "mineRun refused with an unexpected error");
    }

    /// @dev Deliver the word and crank to idle. With `write`, both writers act before the word,
    ///      after it and between mining calls. The flag digest masks the writers' own bits.
    function _crank(bool write, uint256 word) private returns (bytes32 digest, bytes32 flags) {
        bool done;
        for (uint256 i; i < 300 && !done; ++i) {
            uint256 id = mockVRF.lastRequestId();
            (,, bool fulfilled) = mockVRF.pendingRequests(id);
            bool pending = id != 0 && !fulfilled;
            if (write && i == 0) {
                assertTrue(pending, "the word is outstanding for the first writers");
                _writers(3, WIN_BEFORE_WORD);
            }
            if (pending) {
                mockVRF.fulfillRandomWords(id, word ^ id);
                if (write && i == 0) _writers(3, WIN_AFTER_WORD);
            } else if (write && i % 2 == 1) {
                _writers(3, WIN_BETWEEN);
            }
            vm.recordLogs();
            (bool ok, bytes memory err) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            digest = _fold(digest, vm.getRecordedLogs());
            flags = keccak256(abi.encode(flags, _obs().flags & ~uint16(FLAG_NUDGES | FLAG_BIT_REDEEM_OPEN)));
            if (!ok) {
                _assertIdleRefusal(err);
                done = game.rngComplete() && !game.advanceDue();
            }
        }
        if (!(game.rngComplete() && !game.advanceDue())) _stuck();
        assertTrue(game.rngComplete() && !game.advanceDue(), "the session completed");
    }

    /// @dev The daily word is delivered at once; the writers act once the lock has cleared and
    ///      read consumers still have work, until the day's read cohort is certified. The digest
    ///      covers exactly that daily session: a redemption may queue a mid-day request of its
    ///      own, whose word and drain are a later session.
    function _dailyThrough(uint8 mode) private returns (bytes32 digest, bytes32 flags) {
        _deliver(0xDA11);
        delete _trail;
        delete _heads;
        delete _datas;
        delete _emitters;
        delete _t1s;
        bool windowOpen;
        bool write = mode != 0;
        for (uint256 i; i < 300 && !game.rngComplete(); ++i) {
            if (write && !game.rngLocked()) {
                windowOpen = true;
                _writers(mode, WIN_BETWEEN);
            }
            vm.recordLogs();
            (bool ok, bytes memory err) = _mineOneCheckpoint();
            digest = _fold(digest, vm.getRecordedLogs());
            flags = keccak256(abi.encode(flags, _obs().flags & ~uint16(FLAG_NUDGES | FLAG_BIT_REDEEM_OPEN)));
            if (!ok) _assertIdleRefusal(err);
        }
        if (!game.rngComplete()) _stuck();
        assertTrue(game.rngComplete(), "the daily read cohort was certified");
        (bool complete,,) = game.dailySessionState();
        assertTrue(complete, "the daily session completed");
        assertFalse(game.rngLocked(), "the daily lock is released");
        if (write) assertTrue(windowOpen, "the writers met the unlocked read-consumer window");
    }

    bytes32[] private _trail;
    bytes32[] private _heads;
    bytes[] private _datas;
    address[] private _emitters;
    bytes32[] private _t1s;
    uint256 private redeemQty = 4000;

    /// @dev Every log of a protocol contract, by emitter, topics and data, dropping the mining
    ///      crank's own bounty record.
    function _fold(bytes32 digest, Vm.Log[] memory logs) private returns (bytes32) {
        for (uint256 j; j < logs.length; ++j) {
            Vm.Log memory l = logs[j];
            if (!_isProtocol(l.emitter) || l.topics.length == 0) continue;
            if (l.emitter == address(game) && l.topics[0] == MINER_WORK_SIG) continue;
            bytes memory shown = l.emitter == address(game) ? l.data : _zeroWords(l.data, _otherAmountMask(l.emitter, l.topics[0]));
            bytes32 h = keccak256(abi.encode(l.emitter, l.topics, shown));
            digest = keccak256(abi.encode(digest, h));
            _trail.push(h);
            _heads.push(l.topics[0]);
            _datas.push(l.data);
            _emitters.push(l.emitter);
            _t1s.push(l.topics.length > 1 ? l.topics[1] : bytes32(0));
        }
        return digest;
    }

    /// @dev Amount words of other contracts' records, keyed by emitter and event: a coinflip stake
    ///      update's credit and running total, and an sDGNRS transfer's amount. Their topics (the
    ///      account, the day, the pool) are compared.
    function _otherAmountMask(address emitter, bytes32 topic0) private pure returns (uint256) {
        if (emitter == ContractAddresses.COINFLIP && topic0 == keccak256("CoinflipStakeUpdated(uint32,uint24,uint256,uint256)")) return 0x3;
        if (emitter == ContractAddresses.SDGNRS && topic0 == keccak256("Transfer(address,address,uint256)")) return 0x1;
        if (emitter == ContractAddresses.SDGNRS && topic0 == keccak256("PoolTransfer(uint8,address,uint256)")) return 0x1;
        return 0;
    }

    function _zeroWords(bytes memory data, uint256 mask) private pure returns (bytes memory kept) {
        kept = bytes.concat(data);
        for (uint256 w; (w + 1) * 32 <= kept.length && w < 8; ++w) {
            if (mask & (uint256(1) << w) == 0) continue;
            assembly ("memory-safe") { mstore(add(add(kept, 32), mul(w, 32)), 0) }
        }
    }

    function _isProtocol(address a) private pure returns (bool) {
        address[41] memory set = [
            ContractAddresses.CRAPS_LIFECYCLE_MODULE, ContractAddresses.GAME_ACTIONS_MODULE,
            ContractAddresses.GAME_PURCHASE_MODULE, ContractAddresses.ICONS_32, ContractAddresses.GAME_MINT_MODULE,
            ContractAddresses.GAME_ADVANCE_MODULE, ContractAddresses.GAME_WHALE_MODULE,
            ContractAddresses.GAME_JACKPOT_MODULE, ContractAddresses.GAME_DECIMATOR_MODULE,
            ContractAddresses.GAME_GAMEOVER_MODULE, ContractAddresses.GAME_LOOTBOX_MODULE,
            ContractAddresses.GAME_BOON_MODULE, ContractAddresses.GAME_DEGENERETTE_MODULE,
            ContractAddresses.GAME_BINGO_MODULE, ContractAddresses.GAME_AFKING_MODULE, ContractAddresses.COIN,
            ContractAddresses.COINFLIP, ContractAddresses.VAULT, ContractAddresses.AFFILIATE,
            ContractAddresses.JACKPOTS, ContractAddresses.QUESTS, ContractAddresses.GAME, ContractAddresses.SDGNRS,
            ContractAddresses.DGNRS, ContractAddresses.ADMIN, ContractAddresses.DEITY_PASS, ContractAddresses.WWXRP,
            ContractAddresses.GNRUS, ContractAddresses.GAME_FOILPACK_MODULE, ContractAddresses.AFKING_SUB_TOKEN,
            ContractAddresses.PARIMUTUEL, ContractAddresses.RECORD_BOUNTY, ContractAddresses.CRAPS,
            ContractAddresses.CRAPS_ENGINE, ContractAddresses.JACKPOT_BATTLE, ContractAddresses.GAME_TICKET_MODULE,
            ContractAddresses.GAME_MINER_MODULE, ContractAddresses.GAME_RNG_MODULE,
            ContractAddresses.GAME_JACKPOT_DRAW_MODULE, ContractAddresses.GAME_DEGENESIS_MODULE,
            ContractAddresses.OWNER_GOVERNANCE
        ];
        for (uint256 i; i < set.length; ++i) if (set[i] == a) return true;
        return false;
    }

    // ------------------------------------------------------------------------------------------
    // Drive helpers
    // ------------------------------------------------------------------------------------------

    function _fund(address who, uint256 flip) private {
        _giveWalletId(who);
        vm.prank(ContractAddresses.GAME);
        coin.mintForGame_g152734(who, flip);
    }

    function _purchaseBox(uint256 value) private {
        vm.deal(ALICE, ALICE.balance + value + 1 ether);
        vm.prank(ALICE);
        game.purchaseOrderFor{value: value}(
            0, 400, BoxOrderLib.boCustomFloor(1 ether), bytes32(0), MintPaymentKind.DirectEth, false
        );
    }

    function _seedNextPoolOverTarget() private {
        uint256 packed = uint256(vm.load(address(game), bytes32(PRIZE_POOLS_SLOT)));
        uint256 target = game.prizePoolTargetView() + 1 ether;
        if ((packed & ((uint256(1) << 128) - 1)) >= target) return;
        vm.store(address(game), bytes32(PRIZE_POOLS_SLOT), bytes32((packed & ~((uint256(1) << 128) - 1)) | target));
    }

    function _completeCurrentWork() private {
        for (uint256 i; i < 500; ++i) {
            uint256 id = mockVRF.lastRequestId();
            if (id != 0) {
                (,, bool fulfilled) = mockVRF.pendingRequests(id);
                if (!fulfilled) mockVRF.fulfillRandomWords(id, 0xC0FFEE);
            }
            if (game.rngComplete() && !game.advanceDue() && !game.rngLocked()) return;
            game.mineRun{gas: 15_000_000}(0);
        }
        revert("fixture: engine did not reach idle");
    }

    /// @dev Crank, answering stale requests, until the daily lock is set by the day's request.
    function _mineToDailyRequest() private {
        for (uint256 i; i < 300 && !game.rngLocked(); ++i) {
            uint256 id = mockVRF.lastRequestId();
            if (id != 0) {
                (,, bool fulfilled) = mockVRF.pendingRequests(id);
                if (!fulfilled) mockVRF.fulfillRandomWords(id, 777);
            }
            (bool ok, bytes memory err) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", type(uint32).max));
            if (!ok) {
                emit log_named_uint("next miner action", game.nextMinerAction());
                emit log_named_bytes("mineRun error", err);
                emit log_named_uint("day", game.currentDayView_g542950());
                emit log_named_uint("wall day", game.currentWallDayView());
                break;
            }
        }
        require(game.rngLocked(), "harness: no daily request");
    }

    function _deliver(uint256 word) private {
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), word);
    }

    /// @dev Crank until mineRun has nothing left to do. The delivered word's session must be
    ///      consumed: the day's certificate is set, the lock is released and the miner is idle or
    ///      waits only on a later request than the delivered one.
    function _finishDay() private {
        uint256 delivered = mockVRF.lastRequestId();
        for (uint256 i; i < 300; ++i) {
            (bool ok, bytes memory err) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (ok) continue;
            _assertIdleRefusal(err);
            (bool complete,,) = game.dailySessionState();
            if (!complete || game.rngLocked()) _stuck();
            assertTrue(complete, "the day's certificate is set");
            assertFalse(game.rngLocked(), "the daily lock is released");
            uint8 action = game.nextMinerAction();
            if (!(action == IDLE_ACTION || (action == WAIT_ACTION && mockVRF.lastRequestId() != delivered))) _stuck();
            assertTrue(
                action == IDLE_ACTION || (action == WAIT_ACTION && mockVRF.lastRequestId() != delivered),
                "nothing is left to mine for the delivered word"
            );
            return;
        }
        _stuck();
        revert("harness: the day did not finish");
    }
}
