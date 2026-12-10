// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {FinalSweepPayoutLegs} from "../fuzz/FinalSweepPayoutLegs.t.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {MinerloopGasProbe} from "../helpers/MinerloopGasProbe.sol";
import {GlamsterdamReprice} from "../helpers/GlamsterdamReprice.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {PeripheralSlots} from "../helpers/PeripheralSlots.sol";
import {MineFlipGasBounds as GasBounds} from "../../contracts/libraries/MineFlipGasBounds.sol";
import {DegenerusGame} from "../../contracts/DegenerusGame.sol";

import {GNRUS} from "../../contracts/GNRUS.sol";
import {SourceConstant} from "../helpers/SourceConstant.sol";

/// Optional continuation with the real terminal module and a caller-owned gas floor.
contract GnrusSweepHost is DegenerusGame {
    function optionalSweep(uint256 allowance) external {
        (bool ok, bytes memory reason) = ContractAddresses.GAME_GAMEOVER_MODULE.delegatecall(
            abi.encodeWithSignature("runGameOverAdvance(uint24,uint24,uint256)", dailyIdx, level, allowance));
        if (!ok) assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
    }
}

/// Only the Game's balance read exhausts its forwarded gas. Every exit still uses real token code.
contract GnrusSweepReadFailure {
    address private immutable implementation;
    constructor(address target) { implementation = target; }
    fallback() external {
        if (msg.sig == bytes4(keccak256("balanceOf(address)"))
            && abi.decode(msg.data[4:], (address)) == ContractAddresses.GAME) {
            assembly ("memory-safe") { invalid() }
        }
        address target = implementation;
        assembly ("memory-safe") {
            calldatacopy(0, 0, calldatasize())
            let ok := delegatecall(gas(), target, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            if iszero(ok) { revert(0, returndatasize()) }
            return(0, returndatasize())
        }
    }
}

contract GnrusHolderSeed is GNRUS {
    function holders(address a, address b) external {
        balanceOf[address(this)] = 0;
        balanceOf[a] = 50 ether;
        balanceOf[b] = 50 ether;
        totalSupply = 100 ether;
    }
}

contract GnrusFinalSweepGasTest is FinalSweepPayoutLegs, MinerloopGasProbe {
    function seedSweep(uint8 assets, bool holdings) external {
        require(msg.sender == address(this));
        if (holdings) {
            _unwrapFromVault(ContractAddresses.GNRUS, 1000 ether);
            _dgnrsFromVault(ContractAddresses.GNRUS, 1000 ether);
        }
        _driveToGameOver();
        _backSubscription();
        uint256 st = mockStETH.balanceOf(address(game));
        if (st != 0) { vm.prank(address(game)); mockStETH.transfer(address(0xdead), st); }
        vm.deal(address(game), assets == 0 ? 0 : assets == 1 ? 90 ether : 40 ether);
        if (assets >= 2) mockStETH.mint(address(game), 60 ether);
        // Both payout asset legs can be exercised by each sequential burn.
        vm.deal(address(sdgnrs), 0);
        mockStETH.mint(address(sdgnrs), 80 ether);
        vm.warp(block.timestamp + 30 days + 1);
    }

    function _measured(uint8 assets, bool holdings) private {
        this.seedSweep(assets, holdings);
        (GlamsterdamReprice.Result memory r,) = _probe(address(game), keeper,
            abi.encodeCall(game.mineRun, (uint32(0))), GasBounds.TERMINAL_FINAL_SWEEP + GasBounds.TERMINAL_SWEEP_TAIL);
        assertGt(gnrus.sweptAt(), 0);
        assertEq(sdgnrs.balanceOf(ContractAddresses.GNRUS), 0);
        assertEq(dgnrs.balanceOf(ContractAddresses.GNRUS), 0);
        _report(string.concat("gnrus_final_sweep_assets_", vm.toString(assets), "_holdings_", vm.toString(holdings)),
            r, GasBounds.TERMINAL_FINAL_SWEEP);
        assertLe(r.osakaExec, GasBounds.TERMINAL_FINAL_SWEEP);
        assertLe(r.glamsterdamExec + r.stateGas, GasBounds.TERMINAL_FINAL_SWEEP);
        _assertPessimal(r, GasBounds.TERMINAL_FINAL_SWEEP);
        assertLt(GasBounds.TERMINAL_FINAL_SWEEP + GasBounds.TERMINAL_SWEEP_TAIL, 10_000_000);
        // Reserve also has to permit the shutdown's 1M minimum plus 250k tail and EIP-150/frame.
        emit log_named_uint("shutdown_admission", _shutdownAdmission());
        emit log_named_uint("sweep_after_read", GasBounds.TERMINAL_SWEEP_AFTER_READ);
    }

    function test_GasHookAfterSinksPaid() public {
        this.seedSweep(2, true);
        vm.mockCall(address(gnrus), abi.encodeCall(gnrus.onFinalSweep, ()), bytes(""));
        vm.prank(keeper); game.mineRun(0);
        vm.clearMockedCalls();
        (GlamsterdamReprice.Result memory r,) = _probe(address(gnrus), address(game),
            abi.encodeCall(gnrus.onFinalSweep, ()), GasBounds.TERMINAL_SWEEP_AFTER_READ);
        _report("gnrus_hook_after_sinks", r, GasBounds.TERMINAL_SWEEP_AFTER_READ);
        emit log_named_uint("hook_plus_shutdown_admission_osaka", r.osakaExec + _shutdownAdmission());
        emit log_named_uint("hook_plus_shutdown_admission_glamsterdam", r.glamsterdamExec + r.stateGas
            + _shutdownAdmission());
        assertEq(sdgnrs.balanceOf(ContractAddresses.GNRUS), 0);
        assertEq(dgnrs.balanceOf(ContractAddresses.GNRUS), 0);
    }

    /// @dev VRF shutdown admission as TERMINAL_SWEEP_AFTER_READ composes it, read from the sources
    ///      (the floor and reserve are literal call arguments, the frame a private constant): a
    ///      continuation admits reserve + frame + floor + floor / 63 (BoundedCall._remaining),
    ///      1,275,873 at 1M floor, 250k reserve and 10k frame.
    function _shutdownAdmission() private view returns (uint256) {
        string memory gameOver = "contracts/modules/DegenerusGameGameOverModule.sol";
        uint256 floor = SourceConstant.read(gameOver, "callRemaining(meter, ContractAddresses.ADMIN, ", 0);
        uint256 reserve = SourceConstant.read(gameOver, "callRemaining(meter, ContractAddresses.ADMIN, ", 1);
        uint256 frame = SourceConstant.read("contracts/libraries/BoundedCall.sol", "uint256 private constant CALL_OVERHEAD = ");
        return floor + floor / 63 + reserve + frame;
    }

    /// @dev The sweep with GNRUS holding no tokens (its hook makes no cash-out). Mode 0: every
    ///      payout leg is an stETH transfer into a receiver holding none, the last one finished
    ///      with a 1-wei ETH call; 1: the mixed fixture; 2: ETH only.
    function seedAfterRead(uint8 mode) external {
        require(msg.sender == address(this));
        this.seedSweep(mode == 2 ? 1 : 2, false);
        if (mode != 0) return;
        address[3] memory sinks = [ContractAddresses.VAULT, ContractAddresses.SDGNRS, ContractAddresses.GNRUS];
        // Each receiver's MockStETH.sharesOf word starts empty.
        for (uint256 i; i < 3; ++i) {
            vm.store(address(mockStETH), keccak256(abi.encode(sinks[i], PeripheralSlots.STETH_SHARES_OF)), 0);
        }
        // stETH above every sink's balance, so each of the three legs takes a share of it.
        mockStETH.mint(address(game), 1000 ether);
        vm.deal(address(game), 1);
    }

    /// @dev Last call-family step of `opcode` to `target` before `end`, and its gas operand.
    function _traced(VmSafe.DebugStep[] memory steps, uint8 opcode, address target, uint256 end)
        private pure returns (uint256 at, uint256 operand)
    {
        at = type(uint256).max;
        for (uint256 i; i < end && i < steps.length; ++i) {
            if (steps[i].opcode != opcode || steps[i].stack.length < 2) continue;
            if (address(uint160(steps[i].stack[1])) != target) continue;
            at = i;
            operand = steps[i].stack[0];
            if (end == type(uint256).max) break;
        }
        require(at != type(uint256).max, "call not traced");
    }

    /// @dev Last `kind` record of `account` before `end`.
    function _record(VmSafe.AccountAccess[] memory acc, VmSafe.AccountAccessKind kind, address account, uint256 end)
        private pure returns (uint256 at)
    {
        at = type(uint256).max;
        for (uint256 i; i < end && i < acc.length; ++i) {
            if (acc[i].kind != kind || acc[i].account != account) continue;
            at = i;
            if (end == type(uint256).max) break;
        }
        require(at != type(uint256).max, "call not recorded");
    }

    function sweepTraced() external {
        require(msg.sender == address(this));
        vm.prank(keeper);
        game.mineRun(0);
    }

    /// @notice TERMINAL_SWEEP_AFTER_READ: everything from the sweep's stETH read to the VRF shutdown
    ///         call (the read, the event, the three payout legs and GNRUS's hook without a
    ///         cash-out), plus the shutdown admission. Both calls forward all gas in the sweep's
    ///         first unit, so their gas operands bracket the region in one frame. The region's
    ///         Glamsterdam deltas come from its own access records.
    function _afterRead(uint8 mode) private {
        this.seedAfterRead(mode);
        uint256 snap = vm.snapshotState();
        vm.startDebugTraceRecording();
        this.sweepTraced();
        VmSafe.DebugStep[] memory steps = vm.stopAndReturnDebugTraceRecording();
        (uint256 shutdownStep, uint256 atShutdown) = _traced(steps, 0xF1, ContractAddresses.ADMIN, type(uint256).max);
        (, uint256 atRead) = _traced(steps, 0xFA, ContractAddresses.STETH_TOKEN, shutdownStep);
        assertTrue(vm.revertToState(snap));
        vm.startStateDiffRecording();
        this.sweepTraced();
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        assertTrue(vm.revertToState(snap));
        uint256 count;
        for (uint256 i; i < acc.length; ++i) {
            if (acc[i].account == address(vm)) continue;
            if (acc[i].account == address(this) && acc[i].kind != VmSafe.AccountAccessKind.Resume) continue;
            assertFalse(acc[i].reverted, "repricing assumes successful frames");
            acc[count++] = acc[i];
        }
        assembly ("memory-safe") { mstore(acc, count) }
        uint256 shutdownRecord = _record(acc, VmSafe.AccountAccessKind.Call, ContractAddresses.ADMIN, type(uint256).max);
        uint256 readRecord = _record(acc, VmSafe.AccountAccessKind.StaticCall, ContractAddresses.STETH_TOKEN, shutdownRecord);
        VmSafe.AccountAccess[] memory toShutdown = new VmSafe.AccountAccess[](shutdownRecord);
        for (uint256 k; k < shutdownRecord; ++k) toShutdown[k] = acc[k];
        VmSafe.AccountAccess[] memory toRead = new VmSafe.AccountAccess[](readRecord);
        for (uint256 k; k < readRecord; ++k) toRead[k] = acc[k];
        GlamsterdamReprice.Result memory a = _legsRepriced(atRead, toShutdown);
        GlamsterdamReprice.Result memory b = _legsRepriced(atRead, toRead);
        _logUndeclared(atRead, toShutdown, toRead);
        _logLegsRaised(a, b, "declared");
        uint256 osaka = atRead - atShutdown;
        uint256 exec = uint256(int256(osaka) + a.execDelta - b.execDelta);
        uint256 state = a.finalStateGas - b.finalStateGas;
        emit log_named_string("unit", string.concat("sweep_after_read_mode_", vm.toString(mode)));
        emit log_named_uint("osaka", osaka);
        emit log_named_uint("glamsterdam_exec", exec);
        emit log_named_uint("glamsterdam_state", state);
        emit log_named_uint("glamsterdam_total", exec + state);
        emit log_named_uint("new_slots", a.newSlots - b.newSlots);
        emit log_named_uint("value_calls", a.valueCalls - b.valueCalls);
        uint256 shutdown = _shutdownAdmission();
        emit log_named_uint("plus_shutdown_admission_glamsterdam", exec + state + shutdown);
        emit log_named_uint("bound", GasBounds.TERMINAL_SWEEP_AFTER_READ);
        assertLe(osaka + shutdown, GasBounds.TERMINAL_SWEEP_AFTER_READ,
            "Osaka legs and shutdown admission fit TERMINAL_SWEEP_AFTER_READ");
        assertLe(exec + state + shutdown, GasBounds.TERMINAL_SWEEP_AFTER_READ,
            "Glamsterdam legs and shutdown admission fit TERMINAL_SWEEP_AFTER_READ");
        // The legs' slots priced from their costliest start values (a slot the prefix already
        // wrote keeps its prefix price, so the difference can only fall short of zero by rounding
        // at a shared slot; it is clamped).
        int256 extra = int256(a.pessimalExtra) - int256(b.pessimalExtra);
        uint256 pessimal = extra > 0 ? osaka + uint256(extra) : osaka;
        emit log_named_uint("osaka_pessimal", pessimal);
        assertLe(pessimal + shutdown, GasBounds.TERMINAL_SWEEP_AFTER_READ,
            "pessimal Osaka legs and shutdown admission fit TERMINAL_SWEEP_AFTER_READ");
        int256 glamExtra = int256(a.glamsterdamPessimalExtra) - int256(b.glamsterdamPessimalExtra);
        uint256 glamPessimal = glamExtra > 0 ? exec + state + uint256(glamExtra) : exec + state;
        emit log_named_uint("glamsterdam_pessimal", glamPessimal);
        assertLe(glamPessimal + shutdown, GasBounds.TERMINAL_SWEEP_AFTER_READ,
            "pessimal Glamsterdam legs and shutdown admission fit TERMINAL_SWEEP_AFTER_READ");
    }

    /// @dev The sweep's records `recs` repriced with the legs' never-empty slots:
    ///      - GNRUS sweptAt (its slot also holds finalized): the final sweep needs GO_TIME
    ///        (_handleFinalSweep), written by _finishTerminalPayout after the game-over latch
    ///        (_handleGameOverDrain) has called burnAtGameOver, which sets finalized before the
    ///        leg stores sweptAt (onFinalSweep).
    ///      - The Game's stETH share word: a leg transfers part of a balance the read found positive.
    function _legsRepriced(uint256 atRead, VmSafe.AccountAccess[] memory recs)
        private
        view
        returns (GlamsterdamReprice.Result memory)
    {
        address[] memory neAccount = new address[](2);
        bytes32[] memory neSlot = new bytes32[](2);
        (neAccount[0], neSlot[0]) = (ContractAddresses.GNRUS, bytes32(PeripheralSlots.GNR_SWEPT_AT));
        (neAccount[1], neSlot[1]) = (ContractAddresses.STETH_TOKEN,
            keccak256(abi.encode(address(game), PeripheralSlots.STETH_SHARES_OF)));
        return GlamsterdamReprice.repriceFull(atRead, recs, address(game), neAccount, neSlot, new address[](0));
    }

    function _logUndeclared(uint256 atRead, VmSafe.AccountAccess[] memory toShutdown,
        VmSafe.AccountAccess[] memory toRead) private {
        if (!vm.envOr("GLAM_DETAIL", false)) return;
        _logLegsRaised(GlamsterdamReprice.reprice(atRead, toShutdown, address(game)),
            GlamsterdamReprice.reprice(atRead, toRead, address(game)), "undeclared");
    }

    /// @dev Logs the slots the whole sweep raises that the prefix up to the read does not raise.
    function _logLegsRaised(GlamsterdamReprice.Result memory a, GlamsterdamReprice.Result memory b, string memory tag)
        private
    {
        if (!vm.envOr("GLAM_DETAIL", false)) return;
        emit log_named_string("legs_raised", tag);
        for (uint256 i; i < a.raisedSlot.length; ++i) {
            if (_raisedIn(b, a.raisedAccount[i], a.raisedSlot[i])) continue;
            emit log_named_address("raised_account", a.raisedAccount[i]);
            emit log_named_bytes32("  raised_slot", a.raisedSlot[i]);
            emit log_named_bytes32("  raised_found", a.raisedFound[i]);
            emit log_named_uint("  raised_glamsterdam", a.raisedGlamsterdam[i]);
        }
    }

    function _raisedIn(GlamsterdamReprice.Result memory r, address account, bytes32 slot)
        private
        pure
        returns (bool)
    {
        for (uint256 j; j < r.raisedSlot.length; ++j) {
            if (r.raisedSlot[j] == slot && r.raisedAccount[j] == account) return true;
        }
        return false;
    }

    function test_GasAfterReadFreshStethLegs() public { _afterRead(0); }
    function test_GasAfterReadMixedLegs() public { _afterRead(1); }
    function test_GasAfterReadEthLegs() public { _afterRead(2); }

    /// @dev The sweep with GNRUS's hook mocked: every sink paid, GNRUS still holding both tokens.
    function _sinksPaid(uint8 assets) private {
        this.seedSweep(assets, true);
        vm.mockCall(address(gnrus), abi.encodeCall(gnrus.onFinalSweep, ()), bytes(""));
        vm.prank(keeper); game.mineRun(0);
        vm.clearMockedCalls();
    }

    /// @notice Each cash-out burn, cold, for every asset mix the sweep can leave: an empty, ETH-only
    ///         or mixed Game means GNRUS may hold no stETH yet, so the burn's stETH leg can write a
    ///         fresh balance. Every case fits GNRUS_CASHOUT_BURN at Osaka and Glamsterdam prices.
    function test_GasCashoutBurnsFitTheirAdmission() public {
        // B: the wrapped burn needs DGNRS totalSupply >= amount > 0 (DGNRS totalSupply) and sDGNRS backing
        // held by DGNRS >= amount (sDGNRS balanceOf[DGNRS]), so both words are nonzero
        // when the burn writes them.
        _declare(ContractAddresses.DGNRS, bytes32(PeripheralSlots.DGN_TOTAL_SUPPLY), DECL_B);
        _declare(ContractAddresses.SDGNRS,
            _mapSlot(uint256(uint160(ContractAddresses.DGNRS)), PeripheralSlots.SD_BALANCE_OF), DECL_B);
        uint256 worst;
        for (uint8 assets; assets < 3; ++assets) {
            uint256 snap = vm.snapshotState();
            _sinksPaid(assets);
            uint256 nativeHeld = sdgnrs.balanceOf(ContractAddresses.GNRUS);
            uint256 wrappedHeld = dgnrs.balanceOf(ContractAddresses.GNRUS);
            assertGt(nativeHeld, 0);
            assertGt(wrappedHeld, 0);
            (GlamsterdamReprice.Result memory r,) = _probe(address(sdgnrs), ContractAddresses.GNRUS,
                abi.encodeCall(sdgnrs.burn, (nativeHeld)), GasBounds.GNRUS_CASHOUT_BURN);
            _report(string.concat("gnrus_cashout_burn_assets_", vm.toString(assets)), r, GasBounds.GNRUS_CASHOUT_BURN);
            worst = _fits(r, worst);
            (r,) = _probe(address(sdgnrs), ContractAddresses.GNRUS,
                abi.encodeCall(sdgnrs.burnWrapped, (wrappedHeld)), GasBounds.GNRUS_CASHOUT_BURN);
            _report(string.concat("gnrus_cashout_burn_wrapped_assets_", vm.toString(assets)), r,
                GasBounds.GNRUS_CASHOUT_BURN);
            worst = _fits(r, worst);
            vm.revertToState(snap);
        }
        emit log_named_uint("gnrus_cashout_worst_total", worst);
    }

    function _fits(GlamsterdamReprice.Result memory r, uint256 worst) private pure returns (uint256) {
        uint256 glamsterdam = r.glamsterdamExec + r.stateGas;
        assertLe(r.osakaExec, GasBounds.GNRUS_CASHOUT_BURN);
        assertLe(glamsterdam, GasBounds.GNRUS_CASHOUT_BURN);
        _assertPessimal(r, GasBounds.GNRUS_CASHOUT_BURN);
        if (r.osakaExec > worst) worst = r.osakaExec;
        return glamsterdam > worst ? glamsterdam : worst;
    }

    /// @notice A refused cash-out never blocks the sweep, so a refusal must never be a gas shortage the
    ///         caller chose: at every gas the hook either refuses whole or cashes out both tokens.
    function test_cashoutIsNeverSkippedForShortGas() public {
        _sinksPaid(2);
        uint256 snap = vm.snapshotState();
        uint256 completed;
        for (uint256 g = 40_000; g <= 2_500_000; g += 5_000) {
            vm.prank(address(game));
            (bool ok,) = address(gnrus).call{gas: g}(abi.encodeCall(gnrus.onFinalSweep, ()));
            if (ok) {
                ++completed;
                assertEq(sdgnrs.balanceOf(ContractAddresses.GNRUS), 0, "a completed hook cashed out sDGNRS");
                assertEq(dgnrs.balanceOf(ContractAddresses.GNRUS), 0, "a completed hook cashed out DGNRS");
            }
            vm.revertToState(snap);
        }
        assertGt(completed, 0, "the hook completes with enough gas");
    }

    /// @notice The final sweep is one-shot: at every supplied gas it either reverts whole, keeping the
    ///         VRF subscription and GNRUS's holdings, or it completes with the subscription cancelled
    ///         and both cash-outs done. No gas makes it skip the cancellation or a cash-out.
    function test_sweepAtAnyGasCompletesWholeOrRevertsWhole() public {
        this.seedSweep(2, true);
        uint256 subId = admin.subscriptionId();
        assertGt(subId, 0);
        (,,, address owner,) = mockVRF.getSubscription(subId);
        assertTrue(owner != address(0), "fixture: a live subscription");
        assertEq(mockVRF.pendingCount(subId), 0, "fixture: no pending request, so a cancel is accepted");
        uint256 snap = vm.snapshotState();
        uint256 lowest = type(uint256).max;
        for (uint256 g = 600_000; g <= 6_000_000; g += 20_000) {
            vm.prank(keeper);
            (bool ok,) = address(game).call{gas: g}(abi.encodeCall(game.mineRun, (uint32(0))));
            if (ok) {
                if (g < lowest) lowest = g;
                assertGt(gnrus.sweptAt(), 0, "a completed call swept");
                assertEq(admin.subscriptionId(), 0, "a completed sweep retired the subscription");
                (,,, owner,) = mockVRF.getSubscription(subId);
                assertEq(owner, address(0), "a completed sweep cancelled the subscription");
                assertEq(sdgnrs.balanceOf(ContractAddresses.GNRUS), 0, "a completed sweep cashed out sDGNRS");
                assertEq(dgnrs.balanceOf(ContractAddresses.GNRUS), 0, "a completed sweep cashed out DGNRS");
            } else {
                assertEq(gnrus.sweptAt(), 0, "a refused call left the sweep undone");
                assertEq(admin.subscriptionId(), subId, "a refused call kept the subscription");
            }
            vm.revertToState(snap);
        }
        assertLt(lowest, type(uint256).max, "the sweep completes within the swept range");
        emit log_named_uint("lowest_completing_sweep_gas_warm", lowest);
        assertLt(lowest, (uint256(1) << 24) - 21_000, "the sweep fits one transaction");
    }

    /// @dev A read that burns all the gas forwarded to it leaves a continuation exactly the
    ///      after-read reserve: the legs, both GNRUS cash-outs and the VRF shutdown complete from it.
    function test_afterReadReserveCarriesTheSweepWhenTheReadBurnsItsGas() public {
        this.seedSweep(2, true);
        // Copy the healthy mock's runtime into a fresh implementation; retain all token storage.
        address implementation = address(0x5D6701);
        vm.etch(implementation, address(mockStETH).code);
        GnrusSweepReadFailure proxy = new GnrusSweepReadFailure(implementation);
        vm.etch(address(mockStETH), address(proxy).code);
        vm.etch(address(game), type(GnrusSweepHost).runtimeCode);
        uint256 nativeHeld = sdgnrs.balanceOf(ContractAddresses.GNRUS);
        assertGt(nativeHeld, 0, "fixture: GNRUS holds sDGNRS to cash out");
        (bool ok,) = address(game).call{gas: 4_000_000}(abi.encodeCall(GnrusSweepHost.optionalSweep, (3_000_000)));
        assertTrue(ok, "the reserve after a failed read carries the legs, the cash-outs and the shutdown");
        assertGt(gnrus.sweptAt(), 0, "the sweep committed");
        assertEq(sdgnrs.balanceOf(ContractAddresses.GNRUS), 0, "the cash-out ran");
        assertEq(address(game).balance, 0);
    }

    function test_GasGnrusSweepMixedBothTokens() public { _measured(2, true); }
    function test_GasGnrusSweepEthBothTokens() public { _measured(1, true); }
    function test_GasGnrusSweepEmptyGameBothTokens() public { _measured(0, true); }
    function test_GasGnrusSweepZeroTokenBalances() public { _measured(2, false); }

    function test_cashoutMatchesBurningBothTokensAfterAllSinksPaid() public {
        this.seedSweep(2, true);
        uint256 nativeHeld = sdgnrs.balanceOf(ContractAddresses.GNRUS);
        uint256 wrappedHeld = dgnrs.balanceOf(ContractAddresses.GNRUS);
        uint256 snap = vm.snapshotState();
        vm.mockCallRevert(address(sdgnrs), abi.encodeWithSelector(sdgnrs.burn.selector), hex"abcd");
        vm.mockCallRevert(address(sdgnrs), abi.encodeWithSelector(sdgnrs.burnWrapped.selector), hex"abcd");
        vm.prank(keeper); game.mineRun(0);
        assertGt(gnrus.sweptAt(), 0);
        assertEq(sdgnrs.balanceOf(ContractAddresses.GNRUS), nativeHeld);
        assertEq(dgnrs.balanceOf(ContractAddresses.GNRUS), wrappedHeld);
        vm.clearMockedCalls();
        uint256 beforeEth = ContractAddresses.GNRUS.balance;
        uint256 beforeSt = mockStETH.balanceOf(ContractAddresses.GNRUS);
        vm.prank(ContractAddresses.GNRUS); sdgnrs.burn(nativeHeld);
        vm.prank(ContractAddresses.GNRUS); sdgnrs.burnWrapped(wrappedHeld);
        uint256 expectedEth = ContractAddresses.GNRUS.balance;
        uint256 expectedSt = mockStETH.balanceOf(ContractAddresses.GNRUS);
        assertGt(expectedEth + expectedSt, beforeEth + beforeSt);
        assertTrue(vm.revertToState(snap)); vm.clearMockedCalls();
        vm.prank(keeper); game.mineRun(0);
        assertEq(sdgnrs.balanceOf(ContractAddresses.GNRUS), 0);
        assertEq(dgnrs.balanceOf(ContractAddresses.GNRUS), 0);
        assertEq(ContractAddresses.GNRUS.balance, expectedEth);
        assertApproxEqAbs(mockStETH.balanceOf(ContractAddresses.GNRUS), expectedSt, 2);
    }

    function test_oneRefusedBurnDoesNotPreventTheOtherOrTheSweep() public {
        this.seedSweep(2, true);
        uint256 nativeHeld = sdgnrs.balanceOf(ContractAddresses.GNRUS);
        vm.mockCallRevert(address(sdgnrs), abi.encodeWithSelector(sdgnrs.burn.selector), hex"abcd");
        vm.prank(keeper); game.mineRun(0);
        assertGt(gnrus.sweptAt(), 0);
        assertEq(sdgnrs.balanceOf(ContractAddresses.GNRUS), nativeHeld);
        assertEq(dgnrs.balanceOf(ContractAddresses.GNRUS), 0);
        assertEq(address(game).balance, 0);
        assertEq(mockStETH.balanceOf(address(game)), 0);
    }

    function test_emptyGameStillCashesOutGnrusTokens() public {
        this.seedSweep(0, true);
        uint256 beforeValue = ContractAddresses.GNRUS.balance + mockStETH.balanceOf(ContractAddresses.GNRUS);
        vm.prank(keeper); game.mineRun(0);
        assertGt(gnrus.sweptAt(), 0);
        assertEq(sdgnrs.balanceOf(ContractAddresses.GNRUS), 0);
        assertEq(dgnrs.balanceOf(ContractAddresses.GNRUS), 0);
        assertGt(ContractAddresses.GNRUS.balance + mockStETH.balanceOf(ContractAddresses.GNRUS), beforeValue);
    }

    /// @notice A dead stETH leg (an empty revert or a short return) skips both cash-outs, never the
    ///         one-shot sweep: only the protocol's own gas refusals are re-raised.
    function test_deadStethLegSkipsTheCashoutsNotTheSweep() public {
        bytes memory toGnrus = abi.encodeWithSelector(mockStETH.transfer.selector, ContractAddresses.GNRUS);
        for (uint256 mode; mode < 2; ++mode) {
            uint256 snap = vm.snapshotState();
            this.seedSweep(0, true);
            uint256 nativeHeld = sdgnrs.balanceOf(ContractAddresses.GNRUS);
            uint256 wrappedHeld = dgnrs.balanceOf(ContractAddresses.GNRUS);
            uint256 subId = admin.subscriptionId();
            if (mode == 0) vm.mockCallRevert(address(mockStETH), toGnrus, "");
            else vm.mockCall(address(mockStETH), toGnrus, hex"01");
            vm.prank(keeper); game.mineRun(0);
            assertGt(gnrus.sweptAt(), 0, "the sweep completes");
            assertEq(admin.subscriptionId(), 0, "the sweep retires the subscription");
            (,,, address owner,) = mockVRF.getSubscription(subId);
            assertEq(owner, address(0), "the sweep cancels the subscription");
            assertEq(sdgnrs.balanceOf(ContractAddresses.GNRUS), nativeHeld, "the sDGNRS cash-out is skipped");
            assertEq(dgnrs.balanceOf(ContractAddresses.GNRUS), wrappedHeld, "the DGNRS cash-out is skipped");
            vm.clearMockedCalls();
            assertTrue(vm.revertToState(snap));
        }
    }

    function test_holderExitBeforeAndAfterCashoutUsesThenCurrentLiquidBacking() public {
        this.seedSweep(2, true);
        address early = address(0xA111);
        address late = address(0xB222);
        bytes memory original = address(gnrus).code;
        vm.etch(address(gnrus), type(GnrusHolderSeed).runtimeCode);
        GnrusHolderSeed(payable(address(gnrus))).holders(early, late);
        vm.etch(address(gnrus), original);
        vm.deal(address(gnrus), 10 ether);
        vm.prank(early); gnrus.burn(50 ether);
        assertEq(gnrus.balanceOf(early), 0);
        assertEq(gnrus.totalSupply(), 50 ether);
        vm.prank(keeper); game.mineRun(0);
        uint256 lateValue = address(gnrus).balance + mockStETH.balanceOf(address(gnrus));
        vm.prank(late); gnrus.burn(50 ether);
        assertEq(gnrus.totalSupply(), 0);
        assertApproxEqAbs(late.balance + mockStETH.balanceOf(late), lateValue, 2);
    }

}
