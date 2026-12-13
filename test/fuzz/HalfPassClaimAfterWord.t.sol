// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {TicketQueueStorage as TQ} from "./helpers/TicketQueueStorage.sol";
import {GameSlotKeys} from "../helpers/GameSlots.sol";

/// @title HalfPassClaimAfterWord -- a half-pass claim with a daily word known.
/// @notice `claimWhalePass` takes the claimant's own half passes and queues the claimant's own tickets at
///         levels `level + 1` to `level + 100`. With a daily request answered and its word not yet
///         applied, a holder that already holds the far-future lanes tops them up; a holder that would open
///         a new far-future lane is refused by the lock. Neither claim changes a read-side cohort or a
///         selection of the pending word: the day's Game logs equal the twin without the claims, every
///         entry the claim queues sits on a write key or a far-future key above the current level, and the
///         holder's entries at the current level and on every read key are unchanged.
contract HalfPassClaimAfterWord is DeployProtocol {
    bytes32 private constant MINER_WORK_SIG = keccak256("MinerWork(address,uint8,uint256,uint256)");
    bytes32 private constant QUEUED = keccak256("EntriesQueued(uint32,uint24,uint32)");
    bytes32 private constant QUEUED_RANGE = keccak256("EntriesQueuedRange(uint32,uint24,uint24,uint24,uint32)");
    uint24 private constant SLOT_BIT = uint24(1) << 23;
    uint24 private constant FAR_BIT = uint24(1) << 22;
    uint256 private constant HALF_PASSES = 6;

    bytes32 private constant TRAITS = keccak256("TraitsGenerated(uint32,uint256,uint32)");
    uint256[] private _tg;
    bytes32[] private _trail;
    bytes32[] private _heads;
    address private topUp = address(0xA11CE);
    address private fresh = address(0xB0B);
    uint32 private topUpId;
    uint32 private freshId;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        mockVRF.fundSubscription(1, 1_000 ether);
        vm.deal(address(game), 1_000 ether);
        _complete();
        topUpId = _giveWalletId(topUp);
        freshId = _giveWalletId(fresh);
    }

    function _setHalfPasses(uint32 id, uint256 n) private {
        bytes32 slot = GameSlotKeys.walletElement(id);
        uint256 element = uint256(vm.load(address(game), slot));
        vm.store(address(game), slot, bytes32((element & ((uint256(1) << 192) - 1)) | (n << 192)));
    }

    function _writeBit() private view returns (uint24) {
        return ((uint256(vm.load(address(game), bytes32(0))) >> 200) & 1) != 0 ? SLOT_BIT : 0;
    }

    /// @dev The holder's owed entries at every level 1..level+101 on the read key, the write key and
    ///      the far-future key, folded into one word per level class.
    function _owed(uint32 id, uint24 lvl) private view returns (uint256[] memory out) {
        out = new uint256[]((uint256(lvl) + 101) * 3);
        uint24 wbit = _writeBit();
        for (uint24 l = 1; l <= lvl + 101; ++l) {
            out[(l - 1) * 3] = TQ.owedById(address(game), l | (wbit ^ SLOT_BIT), id); // read
            out[(l - 1) * 3 + 1] = TQ.owedById(address(game), l | wbit, id); // write
            out[(l - 1) * 3 + 2] = TQ.owedById(address(game), l | FAR_BIT, id); // far
        }
    }

    uint24 private lvl;
    uint256[] private topBefore;
    uint256[] private freshBefore;

    function test_HalfPassClaimAfterWordLeavesTheWordsSelectionsUnchanged() public {
        // The top-up holder opens its lanes before the request.
        _setHalfPasses(topUpId, HALF_PASSES);
        vm.prank(topUp);
        game.claimWhalePass(0);

        // A daily request is out and answered; the word is known and not applied.
        vm.warp(vm.getBlockTimestamp() + 1 days);
        for (uint256 i; i < 300 && !game.rngLocked(); ++i) {
            _answerStale();
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", type(uint32).max));
            if (!ok) break;
        }
        assertTrue(game.rngLocked(), "the daily request is out");
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), 0x4A1F);
        assertTrue(game.isRngFulfilled(), "the word is known");
        assertTrue(game.rngLocked(), "the daily lock is held");
        _setHalfPasses(topUpId, HALF_PASSES);
        _setHalfPasses(freshId, HALF_PASSES);
        lvl = game.currentLvl();
        uint256 snap = vm.snapshotState();

        (bytes32 quiet, uint256 quietLogs) = _finish();
        bytes32[] memory quietTrail = _trail;
        bytes32[] memory quietHeads = _heads;
        uint256[] memory quietTg = _tg;

        assertTrue(vm.revertToState(snap));
        delete _trail;
        delete _heads;
        delete _tg;
        topBefore = _owed(topUpId, lvl);
        freshBefore = _owed(freshId, lvl);
        _topUpClaim();
        _freshClaim();

        (bytes32 acted, uint256 actedLogs) = _finish();
        for (uint256 i; i < quietTrail.length && i < _trail.length; ++i) {
            if (quietTrail[i] == _trail[i]) continue;
            emit log_named_uint("first differing log", i);
            emit log_named_bytes32("quiet topic", quietHeads[i]);
            emit log_named_bytes32("claim topic", _heads[i]);
            break;
        }
        emit log_named_uint("TraitsGenerated in the quiet day", quietTg.length / 3);
        emit log_named_uint("TraitsGenerated in the claim day", _tg.length / 3);
        uint256 extra;
        for (uint256 i; i + 2 < _tg.length; i += 3) {
            bool inQuiet;
            for (uint256 k; k + 2 < quietTg.length; k += 3) {
                if (quietTg[k] == _tg[i] && quietTg[k + 1] == _tg[i + 1] && quietTg[k + 2] == _tg[i + 2]) inQuiet = true;
            }
            if (inQuiet) continue;
            ++extra;
            assertEq(_tg[i], topUpId, "an extra entry run belongs to the claimant");
            emit log_named_uint("claimant's extra entries minted by the day", _tg[i + 2]);
        }
        emit log_named_uint("extra entry runs minted for the claimant", extra);
        assertEq(actedLogs, quietLogs, "the day logs the same number of events");
        assertEq(acted, quiet, "no selection of the known word changed");
    }

    /// @dev The top-up claim lands on the lanes the holder already has, all above the current level.
    function _topUpClaim() private {
        vm.recordLogs();
        vm.prank(topUp);
        game.claimWhalePass(0);
        Vm.Log[] memory topLogs = vm.getRecordedLogs();
        _assertQueuedAboveLevel(topLogs, topUpId, lvl, "top-up");
        uint256[] memory topAfter = _owed(topUpId, lvl);
        uint256 raised;
        for (uint24 l = 1; l <= lvl + 101; ++l) {
            uint256 r = (l - 1) * 3;
            assertEq(topAfter[r], topBefore[r], "a read key is unchanged");
            if (l <= lvl || l > lvl + 100) {
                assertEq(topAfter[r + 1], topBefore[r + 1], "no write-key entry outside level + 1 .. level + 100");
                assertEq(topAfter[r + 2], topBefore[r + 2], "no far entry outside level + 1 .. level + 100");
            } else if (topAfter[r + 1] > topBefore[r + 1] || topAfter[r + 2] > topBefore[r + 2]) {
                ++raised;
            }
        }
        assertGt(raised, 0, "the top-up raised entries at future levels");
        emit log_named_uint("levels raised by the top-up claim", raised);
    }

    /// @dev The holder that would open new far-future lanes is refused by the lock, with no write.
    function _freshClaim() private {
        vm.prank(fresh);
        (bool freshOk, bytes memory err) = address(game).call(abi.encodeWithSignature("claimWhalePass(uint32)", uint32(0)));
        emit log_named_uint("fresh holder's claim landed", freshOk ? 1 : 0);
        uint256[] memory freshAfter = _owed(freshId, lvl);
        if (freshOk) {
            for (uint24 l = 1; l <= lvl; ++l) {
                assertEq(freshAfter[(l - 1) * 3 + 1], freshBefore[(l - 1) * 3 + 1], "no entry at or below the current level");
            }
        } else {
            assertEq(bytes4(err), bytes4(keccak256("RngLocked()")), "the lock refuses a new far-future lane");
            for (uint256 i; i < freshAfter.length; ++i) assertEq(freshAfter[i], freshBefore[i], "a refused claim wrote nothing");
        }
    }

    /// @dev Every queue event of the claim names `id` and levels inside level + 1 .. level + 100.
    function _assertQueuedAboveLevel(Vm.Log[] memory logs, uint32 id, uint24 lvl, string memory who) private {
        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game) || logs[i].topics.length < 2) continue;
            if (logs[i].topics[0] == QUEUED && uint32(uint256(logs[i].topics[1])) == id) {
                (uint24 target,) = abi.decode(logs[i].data, (uint24, uint32));
                assertGt(target, lvl, string.concat(who, ": a queued level above the current one"));
                assertLe(target, lvl + 100, string.concat(who, ": a queued level within 100"));
                ++seen;
            } else if (logs[i].topics[0] == QUEUED_RANGE && uint32(uint256(logs[i].topics[1])) == id) {
                (uint24 start, uint24 n, uint24 stride,) = abi.decode(logs[i].data, (uint24, uint24, uint24, uint32));
                assertGt(start, lvl, string.concat(who, ": a range starts above the current level"));
                assertLe(uint256(start) + uint256(n == 0 ? 0 : n - 1) * stride, uint256(lvl) + 100,
                    string.concat(who, ": a range ends within level + 100"));
                ++seen;
            }
        }
        assertGt(seen, 0, string.concat(who, ": the claim queued entries"));
    }

    function _finish() private returns (bytes32 digest, uint256 count) {
        for (uint256 i; i < 300; ++i) {
            if (game.rngComplete() && !game.advanceDue() && !game.rngLocked()) break;
            _answerStale();
            vm.recordLogs();
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 j; j < logs.length; ++j) {
                if (logs[j].emitter != address(game) || logs[j].topics.length == 0) continue;
                if (logs[j].topics[0] == MINER_WORK_SIG) continue;
                if (logs[j].topics[0] == TRAITS) {
                    (uint256 key, uint32 take) = abi.decode(logs[j].data, (uint256, uint32));
                    _tg.push(uint256(logs[j].topics[1]));
                    _tg.push(key);
                    _tg.push(take);
                    // The claimants' own entries the day mints are counted apart: more of their own
                    // tickets is an amount; every other record must still match.
                    uint32 w = uint32(uint256(logs[j].topics[1]));
                    if (w == topUpId || w == freshId) continue;
                }
                digest = keccak256(abi.encode(digest, logs[j].topics, logs[j].data));
                _trail.push(keccak256(abi.encode(logs[j].topics, logs[j].data)));
                _heads.push(logs[j].topics[0]);
                ++count;
            }
            if (!ok) break;
        }
    }

    function _answerStale() private {
        uint256 id = mockVRF.lastRequestId();
        if (id == 0) return;
        (,, bool fulfilled) = mockVRF.pendingRequests(id);
        if (!fulfilled && !game.rngLocked()) mockVRF.fulfillRandomWords(id, 777);
    }

    function _complete() private {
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
}
