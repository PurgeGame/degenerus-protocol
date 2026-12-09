// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {DegenerusGameGameOverModule} from "../../contracts/modules/DegenerusGameGameOverModule.sol";
import {BucketSeed} from "../helpers/BucketSeed.sol";
import {MineFlipGas} from "../../contracts/libraries/MineFlipGas.sol";
import {MineFlipGasBounds as GasBounds} from "../../contracts/libraries/MineFlipGasBounds.sol";

contract DeadTallyCheckpointHarness is DegenerusGameGameOverModule, BucketSeed {
    /// @dev The deterministic ending is latched on the passed terminal level and its payout is
    ///      marked settled, so each terminal call (`runGameOverAdvance`, mineFlip's Terminal stage)
    ///      runs exactly the tally and stops at its boundary instead of continuing into the payout.
    ///      The tally reads none of these fields. The dead latch is the one `_latchDeadEnding`
    ///      writes (callback authority revoked, publication cleared, word waiting); past the
    ///      14-day VRF-dead window it makes the ending live.
    function latchDeadTally() external {
        _lrWrite(LR_GO_LVL_SHIFT, LR_GO_LVL_MASK, 1);
        _lrWrite(LR_GO_DEAD_SHIFT, LR_GO_DEAD_MASK, 1);
        _clearRngRequest();
        _setRngSessionPublished(false);
        rngWordCurrent = RNG_WORD_WAITING;
        _goWrite(GO_JACKPOT_PAID_SHIFT, GO_JACKPOT_PAID_MASK, 1);
    }

    function tallyStage() external view returns (uint8) { return deadTallyStage; }
    function seed(uint24 lvl, uint256 count) external {
        level = lvl;
        uint24 key = _tqReadKey(lvl);
        for (uint256 i; i < count; ++i) _seedQueued(key, lvl, address(uint160(0x10000 + i)), uint80(100) << 8);
    }
    /// @dev `count` far-future entries for `lvl`, each owing 100 whole entries.
    function seedFuture(uint24 lvl, uint256 count) external {
        level = lvl;
        uint24 key = _tqFarFutureKey(lvl);
        for (uint256 i; i < count; ++i) _seedQueued(key, lvl, address(uint160(0x20000 + i)), uint80(100) << 8);
    }

    /// @dev `count` foil packs for `lvl` in cohort 0, each with no filed record, so the tally
    ///      counts all sixteen of its tickets (the branch that reads the record word).
    function seedFoilPacks(uint24 lvl, uint256 count) external {
        level = lvl;
        for (uint256 i; i < count; ++i) {
            uint256 id = uint256(_seedWallet(address(uint160(0x30000 + i))));
            uint256 index = _foilCount(0);
            uint256 slot = _foilSlot(0, index);
            uint256 pack = (id << 192) | (uint256(lvl) << 160);
            assembly ("memory-safe") { sstore(slot, pack) }
            if (_foilWriteKey() == 0) foilWriteCount = uint32(index + 1);
            else foilReadCount = uint32(index + 1);
        }
    }

    function tallyState() external view returns (uint8 stage, uint32 pos, uint80 uncreated) {
        return (deadTallyStage, deadTallyPos, deadUncreated);
    }

    function seedCreated(uint24 lvl, uint256 live, uint256 salt)
        external returns (uint256 expectedCreated, uint256 expectedTraits)
    {
        _setTicketBufferLevel(lvl);
        traitBucketLive[lvl & 1] = live;
        traitBucketStale &= ~uint8(1 << (lvl & 1));
        uint256 base = _traitBufferBase(lvl);
        for (uint256 t; t < 256; ++t) {
            // Include live zero-count buckets and nonzero dead backing words.
            uint256 count = t % 8 == 0 ? 0 : uint32(uint256(keccak256(abi.encode(salt, t))));
            if (t == 255) count = type(uint32).max;
            uint256 header = (uint256(0xabcdef) << 32) | count;
            assembly ("memory-safe") { sstore(add(base, t), header) }
            if (live & (uint256(1) << t) != 0 && count != 0) {
                expectedCreated += count;
                ++expectedTraits;
            }
        }
        deadTallyStage = 2;
    }

    function createdState() external view returns (uint64 created, uint16 traits) {
        return (deadCreated, deadTraitCount);
    }
}

contract DeadTallyGasCheckpointsTest is Test {
    uint256 private constant EXPECTED_TALLY_FINAL = GasBounds.TERMINAL_TALLY_FINAL;
    uint256 private constant EXPECTED_TALLY_TAIL = GasBounds.TERMINAL_TALLY_TAIL;
    uint256 private constant ENGINE_MARGIN = MineFlipGas.CHECK_RESERVE;
    // The call's own entry spend (state reads, frame) comes off the allowance before the scan is admitted.
    uint256 private constant ENTRY_HEADROOM = 150_000;
    /// @dev Smallest realistic plain allowance that admits the fixed 256-bucket scan from a fresh call.
    uint256 private constant FULL_SCAN_ALLOWANCE =
        EXPECTED_TALLY_FINAL + EXPECTED_TALLY_TAIL + ENGINE_MARGIN + ENTRY_HEADROOM;

    /// @dev Past the 14-day VRF-dead window from a zero request time.
    function setUp() public {
        vm.warp(30 days);
    }

    function _harness() private returns (DeadTallyCheckpointHarness h) {
        h = new DeadTallyCheckpointHarness();
        h.latchDeadTally();
    }

    /// @dev One terminal call with `callGas` as its gas and allowance; true once the tally is done.
    function _tally(DeadTallyCheckpointHarness h, uint24 lvl, uint256 callGas) private returns (bool) {
        h.runGameOverAdvance{gas: callGas}(0, lvl, callGas);
        return h.tallyStage() == 3;
    }

    function testFuzz_CreatedTallyUsesOnlyLiveCounts(uint256 live, uint256 salt) public {
        _checkCreated(live, salt);
    }

    function test_CreatedTallyEmptyAndFullBitmap() public {
        _checkCreated(0, 1);
        _checkCreated(type(uint256).max, 2);
    }

    function _checkCreated(uint256 live, uint256 salt) private {
        DeadTallyCheckpointHarness h = _harness();
        (uint256 expectedCreated, uint256 expectedTraits) = h.seedCreated(110, live, salt);
        vm.cool(address(h));
        uint256 start = gasleft();
        assertTrue(_tally(h, 110, FULL_SCAN_ALLOWANCE));
        assertLt(start - gasleft(), FULL_SCAN_ALLOWANCE, "full scan fits existing admission bound and tail");
        (uint64 created, uint16 traits) = h.createdState();
        assertEq(created, expectedCreated, "counts ignore dead backing words and upper header bits");
        assertEq(traits, expectedTraits, "live zero-count bucket is not a populated trait");
    }

    function test_CreatedTallyCountsNothingForRetiredLevelAndIgnoresFutureAlias() public {
        DeadTallyCheckpointHarness h = _harness();
        h.seedCreated(110, type(uint256).max, 3);
        assertTrue(_tally(h, 108, gasleft()), "retired level finishes the tally");
        (uint64 retiredCreated, uint16 retiredTraits) = h.createdState();
        assertEq(retiredCreated, 0, "retired level must not read the retained level's counts");
        assertEq(retiredTraits, 0);
        h.seedCreated(110, type(uint256).max, 3);
        assertTrue(_tally(h, 112, gasleft()));
        (uint64 created, uint16 traits) = h.createdState();
        assertEq(created, 0, "future level must not read the retained level's counts");
        assertEq(traits, 0);
    }

    /// @dev Cold gas of one complete tally call over `n` records of one kind: 0 read-queue
    ///      entries, 1 far-future entries, 2 foil packs. A fresh harness per call, so every
    ///      record's slots are cold and the calls differ only in their records.
    function _tallyRecords(uint8 kind, uint256 n) private returns (uint256 used) {
        DeadTallyCheckpointHarness h = _harness();
        if (kind == 0) h.seed(110, n);
        else if (kind == 1) h.seedFuture(110, n);
        else h.seedFoilPacks(110, n);
        vm.cool(address(h));
        uint256 start = gasleft();
        assertTrue(_tally(h, 110, 30_000_000), "the tally completes");
        used = start - gasleft();
    }

    /// @notice TERMINAL_TALLY_RECORD admits each record of the dead tally. The worst record of
    ///         each kind reads every slot cold: a queue entry reads its queue word (a new word at
    ///         the first and the ninth position) and its owed word; a far-future entry also reads
    ///         its lane's queue header and lane word; a foil pack reads the pack and its record
    ///         word and counts the pack. The per-record marginal over one to nine records, cold,
    ///         must fit the bound. Records only read, so the figure is the same under every
    ///         storage content and under Glamsterdam (cold reads keep their price).
    function test_ColdTallyRecordFitsRecordBound() public {
        uint256 overall;
        for (uint8 kind; kind < 3; ++kind) {
            uint256 prev = _tallyRecords(kind, 0);
            uint256 worst;
            for (uint256 n = 1; n <= 9; ++n) {
                uint256 g = _tallyRecords(kind, n);
                assertGt(g, prev, "each record adds work");
                if (g - prev > worst) worst = g - prev;
                prev = g;
            }
            emit log_named_uint(kind == 0 ? "worst_cold_queue_record" : kind == 1
                ? "worst_cold_far_future_record" : "worst_cold_foil_record", worst);
            if (worst > overall) overall = worst;
        }
        emit log_named_uint("terminal_tally_record_bound", GasBounds.TERMINAL_TALLY_RECORD);
        assertLe(overall, GasBounds.TERMINAL_TALLY_RECORD, "a cold tally record exceeds TERMINAL_TALLY_RECORD");
    }

    function test_ColdTallyCheckpointsBelow10MAndLowGasHasSameWeight() public {
        DeadTallyCheckpointHarness h = _harness();
        h.seed(110, 3000);
        uint256 snap = vm.snapshotState();
        bool done;
        uint256 calls;
        while (!done && calls++ < 20) {
            vm.cool(address(h));
            uint256 start = gasleft();
            done = _tally(h, 110, 10_000_000);
            uint256 used = start - gasleft() + 21_000;
            emit log_named_uint("cold deterministic tally including intrinsic", used);
            assertLt(used, 10_000_000);
        }
        assertTrue(done);
        assertGt(calls, 1, "cold backlog spans checkpoints");
        (uint8 stage,, uint80 weight) = h.tallyState();
        assertEq(stage, 3);
        assertEq(weight, 3000 * 100 * 100);
        assertTrue(vm.revertToState(snap));
        done = false;
        calls = 0;
        while (!done && calls++ < 60) {
            vm.cool(address(h));
            done = _tally(h, 110, FULL_SCAN_ALLOWANCE);
        }
        emit log_named_uint("calls at the minimum full-scan allowance", calls);
        assertTrue(done);
        assertGt(calls, 2, "minimum allowance still splits the backlog across many calls");
        uint80 splitWeight;
        (stage,, splitWeight) = h.tallyState();
        assertEq(stage, 3);
        assertEq(splitWeight, weight);
    }
}
