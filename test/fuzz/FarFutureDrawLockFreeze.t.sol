// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {BafBracketFixture, BafStageHost} from "../helpers/BafStageHost.sol";
import {TicketQueueStorage as TQ} from "./helpers/TicketQueueStorage.sol";
import {EntropyLib} from "../../contracts/libraries/EntropyLib.sol";
import {RngTags} from "../../contracts/libraries/RngTags.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MineFlipGasBounds as GasBounds} from "../../contracts/libraries/MineFlipGasBounds.sol";
import {PurchaseDailySeeder} from "../gas/PurchaseDailyWorstCase.t.sol";
import {PurchaseBattleStagesBase} from "./PurchaseBattleStages.t.sol";

/// @dev The production Game with the seams the far-lane attack needs: the lock bit, a half-pass
///      grant and a read of one far lane's owed word.
contract FarWriteHost is BafStageHost {
    function setLock(bool on) external { rngLockedFlag = on; }

    /// @dev `who` holds a far-future lane at every level of [from, to].
    function seedLanes(address who, uint24 from, uint24 to) external {
        for (uint24 t = from; t <= to; ++t) _seedQueued(_tqFarFutureKey(t), t, who, uint80(4 << 8));
    }

    function giveHalfPasses(uint32 id, uint256 halves) external { _addHalfPasses(id, halves); }

    /// @dev The far-future lane word of `id` at `lvl` (bit 31 marks an existing lane).
    function farLane(uint32 id, uint24 lvl) external view returns (uint256 lane) {
        uint256 position = (uint256(lvl) - 1) % 100;
        uint256 slot;
        assembly ("memory-safe") {
            mstore(0, id)
            mstore(32, farFutureOwed.slot)
            slot := add(keccak256(0, 64), shr(3, position))
        }
        uint256 word;
        assembly ("memory-safe") { word := sload(slot) }
        lane = (word >> ((position & 7) << 5)) & 0xffffffff;
    }
}

/// @title FarFutureDrawLockFreeze -- the far-future draws of a daily request ignore later writes.
/// @notice The purchase-phase jackpot battle's award walk and the BAF far-future sampling read the
///         far-future ticket queues while the daily lock is held. A new far lane reverts under the
///         lock, a top-up changes only the owed word, and near purchases write the other side, so
///         the lane ids and lengths those draws read cannot move after the request.
contract FarFutureBafLockFreeze is BafBracketFixture {
    uint24 private constant LVL = 20;
    uint256 private word;
    bytes32 private constant CANDIDATES = keccak256("BafCandidates(uint24,uint16,uint32[])");
    uint256 private constant ONE = GasBounds.BAF_AWARD_GROUP + GasBounds.BAF_AWARD_TAIL
        + GasBounds.DAILY_PHASE_TAIL + 150_000;
    uint24 private constant FAR_BIT = uint24(1) << 22;
    bytes4 private constant RNG_LOCKED = bytes4(keccak256("RngLocked()"));

    FarWriteHost private fhost;
    address private topper = address(0x70B9E4);
    uint32 private topperId;
    uint24 private probe;

    struct Run {
        bytes32 awardDigest;
        bytes32 farDigest;
        uint256 rounds;
        uint256 farFilled;
        uint256 topperCandidates;
        uint256 refused;
        uint256 toppedUp;
    }

    function setUp() public {
        // A word the independent BAF gate admits.
        word = uint256(keccak256("far-future-baf-freeze")) | 1;
        while ((EntropyLib.hash2(RngTags.BAF_GATE, word) & 1) == 0) word += 2;
        _deployProtocol();
        vm.warp(block.timestamp + 40 days);
        TQ.retireCompleted(address(game), LVL + 1);
        vm.etch(address(game), type(FarWriteHost).runtimeCode);
        host = BafStageHost(payable(address(game)));
        fhost = FarWriteHost(payable(address(game)));
        host.seedSession(LVL, word, false);
        _syncCoinflipFixtureDay(game.currentDayView_g542950());
        host.seedPools(40 ether, 200 ether, 0, LVL - 1, 35 ether);
        _seedBracket(LVL);
        _armDepositDraw();
        vm.deal(address(game), address(game).balance + 2_000 ether);

        // The topper holds a far-future lane at every far level and carries the largest BAF score.
        fhost.seedLanes(topper, LVL + 2, LVL + 100);
        vm.deal(topper, 1_000 ether);
        topperId = game.walletIdOf_g3120(topper);
        vm.prank(ContractAddresses.COINFLIP);
        jackpots.recordBafFlip(topperId, LVL, 1_000_000_000 ether);
        host.seedPools(40 ether, 200 ether, 0, LVL - 1, 35 ether);
        host.seedFrozen(true, 0, 2 ether);
    }

    function testFarDrawsIgnorePostRequestWrites() public {
        // A whale pass queues every second level from its start, so the probe is an odd offset.
        probe = LVL + 31;
        assertGt(fhost.farLane(topperId, probe) & 0x80000000, 0, "fixture: the topper holds far lanes");
        host.seedSession(LVL, word, false);
        host.daily(9_500_000);
        assertEq(host.workView().kind, 7, "the BAF award stage is armed");
        uint256 armed = vm.snapshotState();

        Run memory base = _run(false);
        assertEq(base.rounds, 48, "every scatter round logged its slate");
        assertGt(base.farFilled, 0, "the far-future rounds sampled live lanes");
        assertGt(base.topperCandidates, 0, "the topper's lanes were among the sampled candidates");

        assertTrue(vm.revertToStateAndDelete(armed));
        Run memory hit = _run(true);
        assertGt(hit.refused, 0, "new far lanes were refused under the lock");
        assertGt(hit.toppedUp, 0, "the top-up on the existing lane succeeded");
        assertEq(hit.rounds, base.rounds, "same rounds");
        assertEq(hit.topperCandidates, base.topperCandidates, "same sampled topper lanes");
        assertEq(hit.farDigest, base.farDigest, "far-future lengths and lane ids are unchanged");
        assertEq(hit.awardDigest, base.awardDigest, "candidates, winners and awards are unchanged");
    }

    function _run(bool attack) private returns (Run memory r) {
        for (uint256 calls; host.workView().kind == 7; ++calls) {
            assertLt(calls, 40, "BAF completes");
            if (attack) _attack(r);
            vm.recordLogs();
            host.daily(ONE);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 j; j < logs.length; ++j) {
                if (logs[j].emitter != address(game) || logs[j].topics.length == 0) continue;
                r.awardDigest = keccak256(abi.encode(r.awardDigest, logs[j].topics, logs[j].data));
                if (logs[j].topics[0] != CANDIDATES) continue;
                (uint16 round, uint32[] memory candidates) = abi.decode(logs[j].data, (uint16, uint32[]));
                assertEq(uint256(round), r.rounds, "rounds appear in order");
                ++r.rounds;
                for (uint256 k; k < candidates.length; ++k) {
                    if (round >= 24 && candidates[k] != 0) ++r.farFilled;
                    if (candidates[k] == topperId) ++r.topperCandidates;
                }
            }
        }
        for (uint24 t = LVL + 2; t <= LVL + 99; ++t) {
            uint256 len = TQ.length(address(game), t | FAR_BIT);
            r.farDigest = keccak256(abi.encode(r.farDigest, t, len));
            for (uint256 i; i < len; ++i) {
                r.farDigest = keccak256(abi.encode(r.farDigest, TQ.ownerIdAt(address(game), t | FAR_BIT, i)));
            }
        }
    }

    function _attack(Run memory r) private {
        // Fresh accounts that would need new far lanes.
        address stranger = address(uint160(0xF00D0000 + r.refused));
        vm.deal(stranger, 1_000 ether);
        r.refused += _refusedLocked(stranger, 50 ether,
            abi.encodeWithSignature("purchaseWhalePass(uint32,uint256,bytes32)", uint32(0), uint256(1), bytes32(0)));
        r.refused += _refusedLocked(stranger, 10 ether,
            abi.encodeWithSignature("purchaseLazyPass(uint32,bytes32)", uint32(0), bytes32(0)));
        r.refused += _refusedLocked(stranger, 100 ether,
            abi.encodeWithSignature("purchaseDeityPass(uint32,uint8,bytes32)", uint32(0), uint8(9), bytes32(0)));
        uint32 claimer = host.seedWallet(address(uint160(0xC1A100 + r.refused)));
        fhost.giveHalfPasses(claimer, 8);
        r.refused += _refusedLocked(host.walletKeyOf(claimer), 0,
            abi.encodeWithSignature("claimWhalePass(uint32)", claimer));
        // Near tickets for a fresh account land on the near write side.
        vm.prank(stranger);
        (bool nearOk,) = address(game).call{value: 5 ether}(abi.encodeWithSignature(
            "purchaseOrderFor(uint32,uint256,uint256,bytes32,uint8,bool)",
            uint32(0), uint256(400), uint256(0), bytes32(0), uint8(0), false));
        nearOk;
        // A top-up on lanes the topper already holds.
        uint256 before = fhost.farLane(topperId, probe) & 0x3fffffff;
        vm.prank(topper);
        (bool ok,) = address(game).call{value: 50 ether}(
            abi.encodeWithSignature("purchaseWhalePass(uint32,uint256,bytes32)", uint32(0), uint256(1), bytes32(0)));
        if (ok && (fhost.farLane(topperId, probe) & 0x3fffffff) > before) ++r.toppedUp;
        vm.getRecordedLogs();
    }

    function _refusedLocked(address who, uint256 value, bytes memory call_) private returns (uint256) {
        vm.deal(who, who.balance + value);
        vm.prank(who);
        (bool ok, bytes memory err) = address(game).call{value: value}(call_);
        return !ok && bytes4(err) == RNG_LOCKED ? 1 : 0;
    }
}

/// @notice The purchase-phase battle's far-future award walk on a real request: the request locks
///         the battle, the word applies, and the walk reads far lanes while writers try to add or
///         top up lanes.
contract FarFutureBattleLockFreeze is PurchaseBattleStagesBase {
    uint24 private constant FAR_BIT = uint24(1) << 22;
    bytes4 private constant RNG_LOCKED = bytes4(keccak256("RngLocked()"));
    uint256 private strangers;

    function setUp() public {
        _start(_shape(128, 0, FF_HOLDERS, NEXT_POOL_QUIET, PREV_POOL_OPEN25));
    }

    function testFarDrawsIgnorePostRequestWrites() public {
        uint256 snap = vm.snapshotState();

        // Baseline: the word applies and the battle walks the far queues.
        _apply();
        (bytes32 baseDigest, uint256 baseEntries) = _battle();
        assertGt(baseEntries, 0, "the battle drew entries from the far queues");
        bytes32 baseFar = _farState();

        // Attack: writers after the request, after the word, and the same walk.
        assertTrue(vm.revertToStateAndDelete(snap));
        bytes32 farAtRequest = _farState();
        uint256 refused = _attackWriters();
        assertEq(_farState(), farAtRequest, "far lengths and lane ids do not move after the request");
        _apply();
        refused += _attackWriters();
        assertGt(refused, 0, "new far lanes were refused under the lock");
        (bytes32 hitDigest, uint256 hitEntries) = _battle();
        assertEq(hitEntries, baseEntries, "same battle entries");
        assertEq(hitDigest, baseDigest, "battle seats and winners are unchanged");
        assertEq(_farState(), baseFar, "far lengths and lane ids after the walk match the baseline");
    }

    function _farState() private view returns (bytes32 digest) {
        uint24 pl = game.currentLvl() + 1;
        for (uint24 t = pl + 1; t <= pl + 99; ++t) {
            uint256 len = TQ.length(address(game), t | FAR_BIT);
            digest = keccak256(abi.encode(digest, t, len));
            for (uint256 i; i < len; ++i) {
                digest = keccak256(abi.encode(digest, TQ.ownerIdAt(address(game), t | FAR_BIT, i)));
            }
        }
    }

    function _attackWriters() private returns (uint256 refused) {
        address stranger = address(uint160(0xF00D0000 + strangers++));
        vm.deal(stranger, 1_000 ether);
        refused += _locked(stranger, 50 ether,
            abi.encodeWithSignature("purchaseWhalePass(uint32,uint256,bytes32)", uint32(0), uint256(1), bytes32(0)));
        refused += _locked(stranger, 10 ether,
            abi.encodeWithSignature("purchaseLazyPass(uint32,bytes32)", uint32(0), bytes32(0)));
        refused += _locked(stranger, 100 ether,
            abi.encodeWithSignature("purchaseDeityPass(uint32,uint8,bytes32)", uint32(0), uint8(9), bytes32(0)));
        vm.prank(stranger);
        (bool nearOk,) = address(game).call{value: 5 ether}(abi.encodeWithSignature(
            "purchaseOrderFor(uint32,uint256,uint256,bytes32,uint8,bool)",
            uint32(0), uint256(400), uint256(0), bytes32(0), uint8(0), false));
        nearOk;
        vm.getRecordedLogs();
    }

    function _locked(address who, uint256 value, bytes memory call_) private returns (uint256) {
        vm.prank(who);
        (bool ok, bytes memory err) = address(game).call{value: value}(call_);
        return !ok && bytes4(err) == RNG_LOCKED ? 1 : 0;
    }
}
