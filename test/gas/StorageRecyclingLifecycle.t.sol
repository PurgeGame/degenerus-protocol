// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {KeeperLifecycleBase} from "./helpers/KeeperLifecycleBase.sol";

/// @dev Actual purchases, callbacks and keeper calls; no queue/completion/storage seeding.
contract StorageRecyclingLifecycleTest is KeeperLifecycleBase {
    uint256[32] queued;
    uint256[256] boxBuys;
    uint256[256] bets;
    uint256[32] generated;
    uint256[32] maxOccurrences;
    uint256[32] maxWords;

    function _drive(uint256 daySeed) private {
        for (uint256 i; i < 512; ++i) {
            _fulfillPending(daySeed);
            vm.prank(buyers[0]);
            try game.mineRun(0) {
                keeperRefund += _refundLastCall();
                uint256 used = vm.snapshotGasLastCall("lifecycle-keeper");
                keeperGas += used;
                if (used > maxKeeperGas) maxKeeperGas = used;
            } catch (bytes memory reason) {
                assertEq(bytes4(reason), bytes4(keccak256("NoWork()")), "real lifecycle stopped on unfinished required work");
                assertFalse(game.rngLocked(), "NoWork cannot leave a locked daily stage");
                return;
            }
        }
        fail("real lifecycle exhausted bounded keeper calls");
    }

    function _snapshotInventory(uint24 lvl) private {
        if (lvl >= 32) return;
        uint256 packed = uint256(game.extsload_g2807007(bytes32(GameSlots.TICKET_BUFFER_LEVELS)));
        if (uint24(packed >> (80 + (lvl & 1) * 24)) != lvl
            || packed & (uint256(1) << (GameSlots.TRAIT_BUCKET_STALE_OFFSET * 8 + (lvl & 1))) != 0) return;
        uint256 base = GameSlots.LVL_TRAIT_ENTRY + uint256(lvl & 1) * 256;
        uint256 occurrences; uint256 words;
        for (uint256 trait; trait < 256; ++trait) {
            uint256 header = uint256(game.extsload_g2807007(bytes32(base + trait)));
            uint256 bits = uint256(game.extsload_g2807007(bytes32(GameSlots.TRAIT_BUCKET_LIVE + (lvl & 1))));
            uint256 count = (bits >> trait) & 1 != 0 ? uint32(header) : 0;
            occurrences += count;
            words += (count + 7) / 8;
        }
        if (occurrences > maxOccurrences[lvl]) maxOccurrences[lvl] = occurrences;
        if (words > maxWords[lvl]) maxWords[lvl] = words;
    }

    function test_CurrentSourceVolumeAndPayerCostsThroughRepeatedRetirement() public {
        vm.recordLogs();
        for (uint256 day; day < 16; ++day) {
            _purchaseDay();
            vm.warp(vm.getBlockTimestamp() + 1 days);
            _drive(day);
            _trackRetirements();
            uint24 lvl = game.currentLvl();
            if (lvl > 0) _snapshotInventory(lvl - 1);
            _snapshotInventory(lvl);
            _snapshotInventory(lvl + 1);
            _snapshotInventory(lvl + 2);
        }
        assertGe(game.currentLvl(), 3, "must exercise completed levels beyond genesis");
        assertGe(retirements, 3, "must observe actual parity buffer takeovers");
        emit log_named_uint("final completed level", game.currentLvl());
        emit log_named_uint("observed parity retirements", retirements);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 legacyTraits = keccak256("TraitsGenerated(uint32,uint256,uint32)");
        bytes32 entries = keccak256("EntriesQueued(uint32,uint24,uint32)");
        bytes32 scaled = keccak256("EntriesQueuedScaled(uint32,uint24,uint32)");
        bytes32 range = keccak256("EntriesQueuedRange(uint32,uint24,uint24,uint24,uint32)");
        bytes32 boxes = keccak256("LootBoxBuy(uint32,uint48,uint32,uint256)");
        bytes32 bet = keccak256("DegeneretteBetPlaced(uint32,uint32,uint64,uint256)");
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory row = logs[i];
            if (row.emitter != address(game) || row.topics.length == 0) continue;
            if (row.topics.length == 4 && uint256(row.topics[0]) < (uint256(1) << 184)
                && row.data.length == 32) {
                uint256 mask = abi.decode(row.data, (uint256)) >> 128;
                for (uint256 seat; seat < 4; ++seat) {
                    uint256 lvl = uint256(row.topics[seat]) >> 160;
                    if (lvl >= 32) continue;
                    for (uint256 lane; lane < 4; ++lane) generated[lvl] += (mask >> (seat * 4 + lane)) & 1;
                }
            } else if (row.topics[0] == legacyTraits) {
                (uint256 baseKey, uint32 take) = abi.decode(row.data, (uint256, uint32));
                uint256 lvl = baseKey >> 224;
                if (lvl < 32) generated[lvl] += take;
            } else if (row.topics[0] == entries || row.topics[0] == scaled) {
                (uint24 lvl, uint32 n) = abi.decode(row.data, (uint24, uint32));
                if (lvl < 32) queued[lvl] += row.topics[0] == scaled ? n / 100 : n;
            } else if (row.topics[0] == range) {
                (uint24 start, uint24 length, uint24 stride, uint32 n) = abi.decode(row.data, (uint24, uint24, uint24, uint32));
                for (uint256 j; j < length && start + j * stride < 32; ++j) queued[start + j * stride] += n;
            } else if (row.topics[0] == boxes && uint256(row.topics[2]) < 256) ++boxBuys[uint256(row.topics[2])];
            else if (row.topics[0] == bet && uint256(row.topics[2]) < 256) ++bets[uint256(row.topics[2])];
        }
        _logGasTotals();
        for (uint256 lvl; lvl < 32; ++lvl) if (queued[lvl] != 0 || maxOccurrences[lvl] != 0) {
            emit log_named_uint("level", lvl);
            emit log_named_uint("queued entries at level", queued[lvl]);
            emit log_named_uint("generated trait occurrences from events", generated[lvl]);
            emit log_named_uint("observed generated trait occurrences", maxOccurrences[lvl]);
            emit log_named_uint("observed occupied trait words", maxWords[lvl]);
        }
        for (uint256 index; index < 256; ++index) if (boxBuys[index] != 0 || bets[index] != 0) {
            emit log_named_uint("cohort", index);
            emit log_named_uint("box purchase events", boxBuys[index]);
            emit log_named_uint("bet events", bets[index]);
        }
    }
}
