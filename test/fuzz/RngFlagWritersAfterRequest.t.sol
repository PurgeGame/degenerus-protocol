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
///         moves what that request's word selects.
contract RngFlagWritersAfterRequest is DeployProtocol {
    bytes32 private constant MINER_WORK_SIG = keccak256("MinerWork(address,uint8,uint256,uint256)");
    uint256 private constant FLAG_BIT_REDEEM_OPEN = 1 << 9;
    uint256 private constant FLAG_NUDGES = 0xff;
    uint256 private constant PRIZE_POOLS_SLOT = GameSlots.PRIZE_POOLS_PACKED;
    uint256 private constant CRAPS_PENDING_SHIFT = 250;

    address private constant KEEPER = address(0xC0FFEE);
    address private constant ALICE = address(0xA11CE);
    address private constant BOB = address(0xB0B);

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


    /// Closing a battle between a request and the end of its cohort arms the write buffer: the
    /// flag word, the completion state and the certificate time are untouched and only the
    /// write-side Craps pending bit is set. Completing the day gives the twin's certificate.
    function testCloseBattleAfterRequestLeavesGameFlagsUnchanged() public pricedBlock {
        uint64 slotA = _battleWithEntrant(ALICE);
        uint64 slotB = _battleWithEntrant(BOB);
        uint64 slotC = _battleWithEntrant(KEEPER);

        vm.warp(block.timestamp + 1 days);
        _mineToDailyRequest();
        assertTrue(game.rngLocked(), "the daily request is out");
        Obs memory atRequest = _obs();
        uint256 write = (atRequest.flags >> 12) & 1;
        uint256 snap = vm.snapshotState();

        // Twin A: nothing is closed.
        _deliver(0xD1CE);
        _finishDay();
        Obs memory quiet = _obs();

        // Twin B: one battle closes with the word outstanding, one after it is delivered and before
        // any mining call.
        assertTrue(vm.revertToState(snap));
        uint48 index = JackpotBattle(address(crapsBattle)).closeBattle(slotA);
        assertEq(index, write, "the battle arms the write buffer");
        _assertOnlyWriteBitMoved(atRequest, _obs(), write);

        _deliver(0xD1CE);
        Obs memory delivered = _obs();
        uint48 second = JackpotBattle(address(crapsBattle)).closeBattle(slotB);
        assertEq(second, write, "the second battle also arms the write buffer");
        _assertOnlyWriteBitMoved(delivered, _obs(), write);
        _finishDay();
        Obs memory closed = _obs();
        assertEq(closed.flags & ~uint16(0x1000), quiet.flags & ~uint16(0x1000), "the flag word ends as the twin's");
        assertEq(closed.dailyComplete, quiet.dailyComplete, "dailyComplete ends as the twin's");
        assertEq(closed.completedAt, quiet.completedAt, "the certificate time is the twin's");

        // A mid-day session: the same close arms the buffer the session did not seal.
        _midDayRequest();
        Obs memory mid = _obs();
        uint48 third = JackpotBattle(address(crapsBattle)).closeBattle(slotC);
        assertEq(third, (mid.flags >> 12) & 1, "the battle arms the write buffer in a session");
        _assertOnlyWriteBitMoved(mid, _obs(), third);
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
        _fund(ALICE, 100_000 ether);
        _fund(BOB, 100_000 ether);

        // Leg A: the daily lock refuses both writers, before and after the word.
        vm.warp(block.timestamp + 1 days);
        _mineToDailyRequest();
        assertTrue(game.rngLocked(), "the daily request is out");
        uint16 lockedFlags = _obs().flags;
        _expectRefused();
        _deliver(0xFEED);
        _expectRefused();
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
        assertTrue(vm.revertToState(snap));
        (bytes32 digestB, bytes32 flagsB, uint256 landed) = _mineThroughWriting(0xCAFE);
        assertGt(landed, 0, "the writers landed after the request");
        assertEq(digestB, digestA, "boxes, bets and Craps resolve the same with and without the writers");
        assertEq(flagsB, flagsA, "the flag bits other than the writers' own match at every step");

        // Leg C: between the daily unlock and the end of the read consumers. The redemption here is
        // small enough that it opens no mid-day session of its own (a larger one queues a new
        // cohort whose own word and drain would add events to the day).
        redeemQty = 40;
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _mineToDailyRequest();
        snap = vm.snapshotState();
        (bytes32 dailyA, bytes32 dailyFlagsA) = _dailyThrough(0);
        bytes32[] memory quietTrail = _trail;
        bytes32[] memory quietHeads = _heads;
        // Twin B: first the nudge alone, then the redemption alone, then both.
        assertTrue(vm.revertToState(snap));
        (bytes32 dailyN,) = _dailyThrough(1);
        emit log_named_uint("nudge alone: equal (1 = yes)", dailyN == dailyA ? 1 : 0);
        assertTrue(vm.revertToState(snap));
        (bytes32 dailyR,) = _dailyThrough(2);
        emit log_named_uint("redeem alone: equal (1 = yes)", dailyR == dailyA ? 1 : 0);
        assertTrue(vm.revertToState(snap));
        (bytes32 dailyB, bytes32 dailyFlagsB) = _dailyThrough(3);
        for (uint256 i; i < quietTrail.length && i < _trail.length; ++i) {
            if (quietTrail[i] != _trail[i]) {
                emit log_named_uint("first differing log", i);
                emit log_named_bytes32("quiet topic", quietHeads[i]);
                emit log_named_bytes32("written topic", _heads[i]);
                for (uint256 k = i; k < _trail.length && k < i + 8; ++k) {
                    emit log_named_bytes32("written log head", _heads[k]);
                    emit log_named_bytes("written log data", _datas[k]);
                }
                for (uint256 k = i; k < quietHeads.length && k < i + 3; ++k) emit log_named_bytes32("quiet log head", quietHeads[k]);
                break;
            }
        }
        emit log_named_uint("logs: quiet", quietTrail.length);
        emit log_named_uint("logs: written", _trail.length);
        assertEq(dailyB, dailyA, "the daily read consumers resolve the same");
        assertEq(dailyFlagsB, dailyFlagsA, "the flag bits other than the writers' own match at every step");
    }

    function _expectRefused() private {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSignature("RngLocked()"));
        game.reverseFlip(_nudgeCost());
        vm.prank(ALICE);
        (bool ok,) = address(game).call(abi.encodeWithSignature("redeemFlip(uint32,uint256)", uint32(0), uint256(4000)));
        assertFalse(ok, "redeemFlip is refused under the lock");
    }

    /// @dev The quoted whole-FLIP cost of the next nudge: 100, then 1.5x per queued nudge.
    function _nudgeCost() private view returns (uint256 cost) {
        cost = 100;
        for (uint256 n = RecyclingState.nudgeCount(address(game)); n != 0; --n) cost = (cost * 15) / 10;
    }

    /// @dev One nudge and one redemption by different players; true when a write landed.
    function _writers() private returns (uint256 landed) {
        return _writers(3);
    }

    /// @dev `mode` bit 0 nudges, bit 1 redeems.
    function _writers(uint8 mode) private returns (uint256 landed) {
        uint16 flags = _obs().flags;
        bool nudged;
        bool redeemed;
        if (mode & 1 != 0) {
            vm.prank(ALICE);
            (nudged,) = address(game).call(abi.encodeWithSignature("reverseFlip(uint256)", _nudgeCost()));
        }
        if (mode & 2 != 0) {
            vm.prank(BOB);
            (redeemed,) = address(game).call(abi.encodeWithSignature("redeemFlip(uint32,uint256)", uint32(0), redeemQty));
        }
        vm.getRecordedLogs();
        uint16 after_ = _obs().flags;
        if (nudged && uint8(after_) != uint8(flags)) ++landed;
        if (redeemed && (after_ & FLAG_BIT_REDEEM_OPEN) != (flags & FLAG_BIT_REDEEM_OPEN)) ++landed;
    }

    function _mineThrough(bool, uint256 word) private returns (bytes32 digest, bytes32 flags) {
        (digest, flags,) = _crank(false, word);
    }

    function _mineThroughWriting(uint256 word) private returns (bytes32 digest, bytes32 flags, uint256 landed) {
        return _crank(true, word);
    }

    /// @dev Deliver the word and crank to idle. With `write`, both writers act before the word,
    ///      after it and between mining calls. The flag digest masks the writers' own bits.
    function _crank(bool write, uint256 word) private returns (bytes32 digest, bytes32 flags, uint256 landed) {
        for (uint256 i; i < 300; ++i) {
            if (write && i % 3 == 0) landed += _writers();
            uint256 id = mockVRF.lastRequestId();
            (,, bool fulfilled) = mockVRF.pendingRequests(id);
            if (id != 0 && !fulfilled) mockVRF.fulfillRandomWords(id, word ^ id);
            vm.recordLogs();
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            digest = _fold(digest, vm.getRecordedLogs());
            flags = keccak256(abi.encode(flags, _obs().flags & ~uint16(FLAG_NUDGES | FLAG_BIT_REDEEM_OPEN)));
            if (!ok && game.rngComplete() && !game.advanceDue()) break;
        }
    }

    /// @dev The daily word is delivered at once; the writers act once the lock has cleared and
    ///      read consumers still have work, then the day completes.
    function _dailyThrough(uint8 mode) private returns (bytes32 digest, bytes32 flags) {
        _deliver(0xDA11);
        delete _trail;
        delete _heads;
        delete _datas;
        bool windowOpen;
        bool write = mode != 0;
        for (uint256 i; i < 300; ++i) {
            if (write && !game.rngLocked() && !game.rngComplete()) {
                windowOpen = true;
                _writers(mode);
            }
            uint256 id = mockVRF.lastRequestId();
            (,, bool fulfilled) = mockVRF.pendingRequests(id);
            if (id != 0 && !fulfilled) mockVRF.fulfillRandomWords(id, 0xDA11 ^ id);
            vm.recordLogs();
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            digest = _fold(digest, vm.getRecordedLogs());
            flags = keccak256(abi.encode(flags, _obs().flags & ~uint16(FLAG_NUDGES | FLAG_BIT_REDEEM_OPEN)));
            if (!ok && game.rngComplete() && !game.advanceDue()) break;
        }
        if (write) assertTrue(windowOpen, "the writers met the unlocked read-consumer window");
    }

    bytes32[] private _trail;
    bytes32[] private _heads;
    bytes[] private _datas;
    uint256 private redeemQty = 4000;

    function _fold(bytes32 digest, Vm.Log[] memory logs) private returns (bytes32) {
        for (uint256 j; j < logs.length; ++j) {
            if (logs[j].emitter != address(game) || logs[j].topics.length == 0) continue;
            if (logs[j].topics[0] == MINER_WORK_SIG) continue;
            digest = keccak256(abi.encode(digest, logs[j].topics, logs[j].data));
            _trail.push(keccak256(abi.encode(logs[j].topics, logs[j].data)));
            _heads.push(logs[j].topics[0]);
            _datas.push(logs[j].data);
        }
        return digest;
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

    function _finishDay() private {
        for (uint256 i; i < 300; ++i) {
            if (game.rngComplete() && !game.advanceDue() && !game.rngLocked()) return;
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) return;
        }
        revert("harness: the day did not finish");
    }
}
