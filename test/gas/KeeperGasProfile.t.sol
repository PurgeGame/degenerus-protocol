// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {KeeperLifecycleBase} from "./helpers/KeeperLifecycleBase.sol";

/// @dev Actual purchases, callbacks and keeper calls; no queue/completion/storage seeding.
///      Owner gas rule (2026-10-03): the engine admits checkpoints while the supplied allowance
///      covers the next declared bound, so a call given unbounded gas measures its own allowance
///      (a whole-lifecycle call reached ~140M). Every keeper call here therefore gets a realistic
///      10M allowance and must either progress or stop on NoWork: a required checkpoint that a
///      10M call cannot admit fails the run. Whole-call figures are logged, never bounded.
contract KeeperGasProfileTest is KeeperLifecycleBase {
    /// @dev A realistic mineFlip allowance.
    uint256 internal constant KEEPER_CALL_GAS = 10_000_000;
    uint256 keeperCalls;

    function _drive(uint256 daySeed) private {
        for (uint256 i; i < 512; ++i) {
            _fulfillPending(daySeed);
            vm.prank(buyers[0]);
            vm.recordLogs();
            try game.mineRun{gas: KEEPER_CALL_GAS}(0) {
                keeperRefund += _refundLastCall();
                uint256 used = vm.snapshotGasLastCall("lifecycle-keeper");
                keeperGas += used;
                ++keeperCalls;
                if (used > maxKeeperGas) maxKeeperGas = used;
                _attribute(used);
            } catch (bytes memory reason) {
                assertEq(bytes4(reason), bytes4(keccak256("NoWork()")), "real lifecycle stopped on unfinished required work");
                assertFalse(game.rngLocked(), "NoWork cannot leave a locked daily stage");
                return;
            }
        }
        fail("real lifecycle exhausted bounded keeper calls");
    }

    uint256[64] catGas;
    uint256[64] catCalls;
    uint256[64] catMax;
    bytes32 constant ADV = keccak256("Advance(uint8,uint24)");
    bytes32 constant MB = keccak256("MinerBounty(uint8,address,uint256)");

    /// @dev cat = 32 + stage for advance calls; kind for bounty-only calls; 0 unpaid/skip.
    function _attribute(uint256 used) private {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 cat;
        uint256 kind;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == ADV) { (uint8 st,) = abi.decode(logs[i].data, (uint8, uint24)); cat = 32 + st; }
            else if (logs[i].topics[0] == MB) { (uint8 k,) = abi.decode(logs[i].data, (uint8, uint256)); kind = k; }
        }
        if (cat == 0) cat = kind;
        catGas[cat] += used; ++catCalls[cat]; if (used > catMax[cat]) catMax[cat] = used;
    }

    function test_KeeperGasProfile() public {
        vm.pauseTracing();
        for (uint256 day; day < 16; ++day) {
            _purchaseDay();
            vm.warp(vm.getBlockTimestamp() + 1 days);
            _drive(day);
            _trackRetirements();
        }
        assertGe(game.currentLvl(), 3, "must exercise completed levels beyond genesis");
        assertGe(retirements, 3, "must observe actual parity buffer takeovers");
        emit log_named_uint("final completed level", game.currentLvl());
        emit log_named_uint("observed parity retirements", retirements);
        for (uint256 i = 1; i < 4; ++i) emit log_named_uint("non-keeper claimable", game.claimableWinningsOf(buyers[i]));
        _logGasTotals();
        emit log_named_uint("keeper calls (each at a 10M allowance)", keeperCalls);
        for (uint256 c; c < 64; ++c) if (catCalls[c] != 0) {
            emit log_named_uint("== category (0 unpaid, 1 miner bounty, 32+stage advance)", c);
            emit log_named_uint("calls", catCalls[c]);
            emit log_named_uint("gas", catGas[c]);
            emit log_named_uint("max", catMax[c]);
        }
    }
}
