// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {GlamsterdamReprice} from "../helpers/GlamsterdamReprice.sol";
import {GasDeclarations} from "../helpers/GasDeclarations.sol";

contract RepriceModelSink {
    uint256 public x;
    uint256 public t1;
    uint256 public t2;
    uint256 public r1;
    uint256 public r2;
    address public peer;

    function poke() external {
        x = 1;
    }

    function clearX() external {
        x = 0;
    }

    function setPeer(address p) external {
        peer = p;
    }

    /// @dev A funding call: raises t1 and t2 by the value sent, then pokes the peer sink.
    function fund() external payable {
        t1 += msg.value;
        t2 += msg.value;
        RepriceModelSink(payable(peer)).poke();
    }

    /// @dev Sets and clears x, then writes `a` and `b` to t1 twice over, each step in its own frame.
    function bulgeThenToggle(uint256 a, uint256 b) external {
        this.poke();
        this.clearX();
        this.toggle(a, b, 2);
    }

    function setT(uint256 a, uint256 b) external {
        t1 = a;
        t2 = b;
    }

    function setR(bool fail) external {
        r1 = 9;
        r2 = 9;
        if (fail) revert();
    }

    function setRTo(uint256 v, bool fail) external {
        r1 = v;
        r2 = v;
        if (fail) revert();
    }

    /// @dev Two slots written in a frame that reverts, then written again in one that commits.
    function revertThenWrite(uint256 v) external {
        try this.setRTo(v, true) {} catch {}
        this.setRTo(v, false);
    }

    /// @dev Sets both slots, clears them, then sets them again, each step in its own frame.
    function setClearSet(uint256 a, uint256 b) external {
        this.setT(a, a);
        this.setT(0, 0);
        this.setT(b, b);
    }

    function setT1(uint256 v) external {
        t1 = v;
    }

    /// @dev Writes `a` then `b` to one slot `n` times, each write in its own frame so the
    ///      optimizer cannot merge the stores.
    function toggle(uint256 a, uint256 b, uint256 n) external {
        for (uint256 i; i < n; ++i) {
            this.setT1(a);
            this.setT1(b);
        }
    }

    /// @dev Three different values in a row to one slot, each in its own frame.
    function count3(uint256 v) external {
        this.setT1(v);
        this.setT1(v + 1);
        this.setT1(v + 2);
    }

    receive() external payable {}
}

/// @dev A value call the sink's `fund` takes, then a second call to the sink without value.
contract FundingModelCaller {
    constructor() payable {}

    function fundThenPoke(RepriceModelSink sink) external {
        sink.fund{value: 1}();
        sink.poke();
    }
}

contract RepriceModelCaller {
    RepriceModelSink public immutable sink;
    uint256 public a;

    constructor(RepriceModelSink s) payable {
        sink = s;
    }

    function run(address dead) external {
        sink.poke();
        payable(address(sink)).transfer(1);
        (bool ok,) = dead.call{value: 1}("");
        require(ok);
        sink.setT(7, 7);
        sink.setT(0, 0);
        try sink.setR(true) {} catch {}
        a = 5;
    }
}

/// @notice Pins GlamsterdamReprice to the EIP-8037 / EIP-8038 schedule on a call whose accesses
///         are known: two value sends (one to a dead account), code-size checks, two slots created
///         and cleared inside the call, two slots written in a reverted frame, and two kept slots.
contract GlamsterdamRepriceModelTest is Test {
    function test_ModelPricesEachGlamsterdamTerm() external {
        RepriceModelSink sink = new RepriceModelSink();
        RepriceModelCaller caller = new RepriceModelCaller{value: 10}(sink);
        address dead = address(uint160(0xDEAD0000DEAD));
        uint256 snap = vm.snapshotState();

        vm.startDebugTraceRecording();
        caller.run(dead);
        VmSafe.DebugStep[] memory steps = vm.stopAndReturnDebugTraceRecording();
        uint256 census;
        for (uint256 i; i < steps.length; ++i) {
            if (steps[i].contractAddr != address(this) && (steps[i].opcode == 0x3b || steps[i].opcode == 0x3c)) {
                ++census;
            }
        }
        assertTrue(vm.revertToState(snap));

        vm.startStateDiffRecording();
        caller.run(dead);
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        GlamsterdamReprice.Result memory r = GlamsterdamReprice.reprice(1_000_000, acc, address(caller));

        // Four checked calls without return data (poke, setT twice, setRTo); the caller's own
        // check before `run` sits at the measured frame's depth and is outside the call.
        assertEq(census, 4, "opcode census");
        assertEq(r.codeReads, census, "code reads inside the call");
        assertEq(r.valueCalls, 2, "transfer and the dead-account send");
        assertEq(r.newAccounts, 1, "the dead account");
        assertEq(r.coldAccounts, 2, "sink and the dead account; the target is warm");
        // x, t1, t2, r1, r2 and a are each first changes from zero.
        assertEq(r.firstChanges, 6, "first changes");
        assertEq(r.newSlots, 2, "x and a stay; t1/t2 are cleared and r1/r2 revert");
        assertEq(
            r.execDelta,
            int256(2 * 400 + 2 * 2_300 + 4 * 100) - 25_000 - 6 * 9_900,
            "cold accounts, value calls, code reads, dropped new-account charge, first changes"
        );
        assertEq(r.glamsterdamExec, uint256(int256(1_000_000) + r.execDelta), "execution");
        assertEq(r.finalStateGas, 2 * 97_920 + 183_600, "state gas kept at the end");
        // Peak: x and the dead account (281,520), then t1 and t2 before their clear.
        assertEq(r.stateGas, 2 * 97_920 + 183_600 + 97_920, "peak state gas");
        // Every written slot starts empty, so the pessimal price is the price paid.
        assertEq(r.pessimalExtra, 0, "nothing to raise from empty slots");
        assertEq(r.osakaPessimal, r.osakaExec, "pessimal equals measured from empty slots");
        assertTrue(vm.revertToState(snap));
    }

    function measuredSetT(RepriceModelSink sink, uint256 a, uint256 b) external returns (uint256) {
        sink.setT(a, b);
        return vm.lastCallGas().gasTotalUsed;
    }

    function measuredRevertThenWrite(RepriceModelSink sink, uint256 v) external returns (uint256) {
        sink.revertThenWrite(v);
        return vm.lastCallGas().gasTotalUsed;
    }

    function _recordedSetT(RepriceModelSink sink) private returns (uint256 gas, GlamsterdamReprice.Result memory r) {
        vm.startStateDiffRecording();
        gas = this.measuredSetT(sink, 7, 7);
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        r = GlamsterdamReprice.reprice(gas, acc, address(sink));
    }

    function _recordedRevertThenWrite(RepriceModelSink sink)
        private
        returns (uint256 gas, GlamsterdamReprice.Result memory r)
    {
        vm.startStateDiffRecording();
        gas = this.measuredRevertThenWrite(sink, 9);
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        r = GlamsterdamReprice.reprice(gas, acc, address(sink));
    }

    /// @dev The same call from three storage contents: empty slots, slots holding other values,
    ///      and slots already holding the written values. The pessimal figure of each run is the
    ///      gas of the run from empty slots.
    function test_PessimalRebuildsTheEmptySlotCall() external {
        RepriceModelSink sink = new RepriceModelSink();
        uint256 snap = vm.snapshotState();
        (uint256 fresh, GlamsterdamReprice.Result memory r0) = _recordedSetT(sink);
        assertEq(r0.pessimalExtra, 0, "empty slots: nothing raised");
        assertEq(r0.pessimalRaised, 0, "empty slots: no slot raised");
        assertTrue(vm.revertToState(snap));

        sink.setT(3, 3);
        (uint256 changed, GlamsterdamReprice.Result memory r1) = _recordedSetT(sink);
        assertEq(r1.pessimalRaised, 2, "two slots changed from another value");
        assertEq(r1.pessimalExtra, 2 * (20_000 - 2_900), "a change from another value pays 2,900");
        assertEq(r1.osakaPessimal, fresh, "pessimal of the changed-slot run is the empty-slot run");
        assertEq(changed + r1.pessimalExtra, fresh, "measured plus the raise");
        assertTrue(vm.revertToState(snap));

        sink.setT(7, 7);
        (uint256 same, GlamsterdamReprice.Result memory r2) = _recordedSetT(sink);
        assertEq(r2.pessimalRaised, 2, "two slots written without a change");
        assertEq(r2.pessimalExtra, 2 * (20_000 - 100), "a write that changes nothing pays 100");
        assertEq(same + r2.pessimalExtra, fresh, "pessimal of the unchanged-slot run is the empty-slot run");
        assertTrue(vm.revertToState(snap));
    }

    /// @dev A slot named as never empty is priced at 2,900, the cost of changing a nonzero value;
    ///      naming a slot the run found empty is refused.
    function test_NeverEmptySlotsArePricedAsAChange() external {
        RepriceModelSink sink = new RepriceModelSink();
        sink.setT(3, 3);
        uint256 snap = vm.snapshotState();
        (uint256 changed,) = _recordedSetT(sink);
        assertTrue(vm.revertToState(snap));
        sink.setT(7, 7);
        vm.startStateDiffRecording();
        uint256 same = this.measuredSetT(sink, 7, 7);
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        address[] memory a = new address[](1);
        bytes32[] memory sl = new bytes32[](1);
        a[0] = address(sink);
        sl[0] = bytes32(uint256(1)); // t1
        GlamsterdamReprice.Result memory r = GlamsterdamReprice.repriceKnown(same, acc, address(sink), a, sl);
        assertEq(r.pessimalExtra, (2_900 - 100) + (20_000 - 100), "t1 as a change, t2 as empty");
        a = new address[](2);
        sl = new bytes32[](2);
        a[0] = address(sink);
        a[1] = address(sink);
        sl[0] = bytes32(uint256(1));
        sl[1] = bytes32(uint256(2)); // t2
        r = GlamsterdamReprice.repriceKnown(same, acc, address(sink), a, sl);
        assertEq(same + r.pessimalExtra, changed, "both never empty: the run that changes both values");
    }

    function repriceKnownExternal(
        uint256 gas, VmSafe.AccountAccess[] memory acc, address to, address[] memory a, bytes32[] memory sl
    ) external pure returns (uint256) {
        return GlamsterdamReprice.repriceKnown(gas, acc, to, a, sl).osakaPessimal;
    }

    function test_NamingAnEmptySlotNeverEmptyIsRefused() external {
        RepriceModelSink sink = new RepriceModelSink();
        vm.startStateDiffRecording();
        uint256 gas = this.measuredSetT(sink, 7, 7);
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        address[] memory a = new address[](1);
        bytes32[] memory sl = new bytes32[](1);
        a[0] = address(sink);
        sl[0] = bytes32(uint256(1));
        vm.expectRevert(bytes("reprice: a never-empty slot was empty"));
        this.repriceKnownExternal(gas, acc, address(sink), a, sl);
    }

    /// @dev A slot written in a frame that reverts is clean again, so its next write is priced
    ///      as a first write a second time.
    function test_PessimalPricesEachEpisodeAfterARevert() external {
        RepriceModelSink sink = new RepriceModelSink();
        uint256 snap = vm.snapshotState();
        (uint256 fresh, GlamsterdamReprice.Result memory r0) = _recordedRevertThenWrite(sink);
        assertEq(r0.pessimalExtra, 0, "empty slots: both episodes already pay 20,000");
        assertTrue(vm.revertToState(snap));

        sink.setRTo(4, false);
        (uint256 changed, GlamsterdamReprice.Result memory r1) = _recordedRevertThenWrite(sink);
        assertEq(r1.pessimalExtra, 4 * (20_000 - 2_900), "two slots, two episodes each");
        assertEq(changed + r1.pessimalExtra, fresh, "pessimal of the changed-slot run is the empty-slot run");
        assertTrue(vm.revertToState(snap));
    }

    function measuredSetClearSet(RepriceModelSink sink) external returns (uint256) {
        sink.setClearSet(7, 8);
        return vm.lastCallGas().gasTotalUsed;
    }

    function _recordedSetClearSet(RepriceModelSink sink)
        private
        returns (uint256 gas, GlamsterdamReprice.Result memory r)
    {
        vm.startStateDiffRecording();
        gas = this.measuredSetClearSet(sink);
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        r = GlamsterdamReprice.reprice(gas, acc, address(sink));
    }

    /// @dev A slot cleared to zero and set again inside the call pays a second 20,000 from an
    ///      empty start; the pessimal figure keeps both, and a run from other contents is raised to
    ///      the empty-start run.
    function test_PessimalKeepsTheSecondSetAfterAClear() external {
        RepriceModelSink sink = new RepriceModelSink();
        uint256 snap = vm.snapshotState();
        (uint256 fresh, GlamsterdamReprice.Result memory r0) = _recordedSetClearSet(sink);
        assertEq(r0.pessimalExtra, 0, "empty slots: both sets already pay 20,000");
        assertEq(r0.osakaPessimal, fresh, "empty slots: pessimal equals measured");
        assertTrue(vm.revertToState(snap));

        sink.setT(3, 3);
        (uint256 changed, GlamsterdamReprice.Result memory r1) = _recordedSetClearSet(sink);
        assertEq(r1.pessimalRaised, 2, "both slots raised");
        assertEq(r1.pessimalExtra, 2 * (20_000 + 20_000 - 2_900 - 100), "both sets priced from empty");
        assertEq(r1.osakaPessimal, fresh, "pessimal of the changed-slot run is the empty-slot run");
        assertTrue(vm.revertToState(snap));

        sink.setT(7, 7);
        (uint256 same, GlamsterdamReprice.Result memory r2) = _recordedSetClearSet(sink);
        assertEq(same + r2.pessimalExtra, fresh, "pessimal of the unchanged-slot run is the empty-slot run");
        assertTrue(vm.revertToState(snap));
    }

    /// @dev A first write of zero pays at most 2,900 whatever the slot held: from empty it changes
    ///      nothing, from a nonzero value it is a change.
    function test_PessimalPricesAFirstClearAsAChange() external {
        RepriceModelSink sink = new RepriceModelSink();
        sink.setT(3, 3);
        uint256 snap = vm.snapshotState();
        vm.startStateDiffRecording();
        uint256 cleared = this.measuredSetT(sink, 0, 0);
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        GlamsterdamReprice.Result memory r = GlamsterdamReprice.reprice(cleared, acc, address(sink));
        assertEq(r.pessimalExtra, 0, "a clear from a nonzero value is already the costliest");
        assertTrue(vm.revertToState(snap));
        sink.setT(0, 0);
        vm.startStateDiffRecording();
        uint256 noop = this.measuredSetT(sink, 0, 0);
        acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        r = GlamsterdamReprice.reprice(noop, acc, address(sink));
        assertEq(r.pessimalExtra, 2 * (2_900 - 100), "a clear of an empty slot is raised to a change");
        assertEq(noop + r.pessimalExtra, cleared, "pessimal of the no-op clear is the clear from nonzero");
        assertTrue(vm.revertToState(snap));
    }

    function measuredToggle(RepriceModelSink sink) external returns (uint256) {
        sink.toggle(7, 8, 10);
        return vm.lastCallGas().gasTotalUsed;
    }

    function _recordedToggle(RepriceModelSink sink) private returns (uint256 gas, GlamsterdamReprice.Result memory r) {
        vm.startStateDiffRecording();
        gas = this.measuredToggle(sink);
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        r = GlamsterdamReprice.reprice(gas, acc, address(sink));
    }

    /// @dev A slot written back and forth between two nonzero values costs most when it starts at
    ///      one of them: each return to the start value makes the next change a first change again
    ///      (2,900). Ten round trips cost 30,000 from such a start against 21,900 from empty. The
    ///      pessimal figure of the empty-start run and of a run from another value is the gas of
    ///      the costliest start.
    function test_PessimalCoversAStartValueTheCallWritesAgain() external {
        RepriceModelSink sink = new RepriceModelSink();
        uint256 snap = vm.snapshotState();
        (uint256 fresh, GlamsterdamReprice.Result memory r0) = _recordedToggle(sink);
        assertEq(r0.pessimalRaised, 1, "the toggled slot is raised");
        assertEq(r0.pessimalExtra, (20 * 100 + 10 * 2_800) - (20_000 + 19 * 100), "raised to the recurring start");
        assertTrue(vm.revertToState(snap));

        sink.setT(7, 0);
        (uint256 fromFirst, GlamsterdamReprice.Result memory r1) = _recordedToggle(sink);
        assertEq(r1.pessimalExtra, 0, "a start at the first value is already the costliest");
        assertEq(fromFirst, fresh + r0.pessimalExtra, "pessimal of the empty-start run is the run from the first value");
        assertTrue(vm.revertToState(snap));

        sink.setT(8, 0);
        (uint256 fromSecond, GlamsterdamReprice.Result memory r2) = _recordedToggle(sink);
        assertEq(r2.pessimalExtra, 0, "a start at the second value costs the same");
        assertEq(fromSecond, fromFirst, "both recurring starts cost the same");
        assertTrue(vm.revertToState(snap));

        sink.setT(3, 0);
        (uint256 other, GlamsterdamReprice.Result memory r3) = _recordedToggle(sink);
        assertEq(other + r3.pessimalExtra, fromFirst, "pessimal of a run from another value is the costliest start");
        assertTrue(vm.revertToState(snap));
    }

    function measuredCount3(RepriceModelSink sink) external returns (uint256) {
        sink.count3(5);
        return vm.lastCallGas().gasTotalUsed;
    }

    function _recordedToggleKnown(RepriceModelSink sink, bool t1NeverEmpty)
        private
        returns (GlamsterdamReprice.Result memory r)
    {
        vm.startStateDiffRecording();
        uint256 gas = this.measuredToggle(sink);
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        address[] memory a = new address[](t1NeverEmpty ? 1 : 0);
        bytes32[] memory sl = new bytes32[](t1NeverEmpty ? 1 : 0);
        if (t1NeverEmpty) {
            a[0] = address(sink);
            sl[0] = bytes32(uint256(1)); // t1
        }
        r = GlamsterdamReprice.repriceKnown(gas, acc, address(sink), a, sl);
    }

    /// @dev Glamsterdam pessimal pricing of written slots. There is no Glamsterdam EVM to measure
    ///      against, so the figures are derived by hand from the schedule the model states: 100 per
    ///      write, 10,000 more per first change, 97,920 state gas for a slot set from empty. One write
    ///      of 7 to each of t1 and t2: from empty each slot pays 108,020 (measured); from 3 each pays
    ///      10,100 and is raised to the empty start, so the pessimal figure of the run from 3 equals
    ///      the Glamsterdam total of the run from empty (the execution terms match: 10,100 - 2,900
    ///      above the Osaka change price where the empty run pays 10,100 - 20,000 below it). A slot
    ///      named never empty is not priced from empty.
    function test_GlamsterdamPessimalPricesTheEmptyStart() external {
        RepriceModelSink sink = new RepriceModelSink();
        uint256 snap = vm.snapshotState();
        (, GlamsterdamReprice.Result memory r0) = _recordedSetT(sink);
        assertEq(r0.glamsterdamPessimalExtra, 0, "empty slots: the measured run is the empty start");
        assertEq(r0.glamsterdamPessimal, r0.glamsterdamExec + r0.stateGas, "pessimal equals measured from empty");
        assertEq(r0.stateGas, 2 * 97_920, "two new slots");
        assertTrue(vm.revertToState(snap));

        sink.setT(3, 3);
        (, GlamsterdamReprice.Result memory r1) = _recordedSetT(sink);
        assertEq(r1.stateGas, 0, "no new slot from 3");
        assertEq(r1.glamsterdamPessimalRaised, 2, "both slots raised");
        assertEq(r1.glamsterdamPessimalExtra, 2 * 97_920, "each slot raised by its state gas");
        assertEq(r1.glamsterdamPessimal, r0.glamsterdamExec + r0.stateGas,
            "pessimal of the run from 3 is the Glamsterdam total of the run from empty");
        assertEq(r1.raisedSlot.length, 2, "both raised slots listed");
        assertEq(r1.raisedFound[0], bytes32(uint256(3)), "the value the call found");
        assertEq(r1.raisedGlamsterdam[0], 97_920, "the slot's raise");
        assertTrue(vm.revertToState(snap));

        sink.setT(3, 3);
        vm.startStateDiffRecording();
        uint256 gas = this.measuredSetT(sink, 7, 7);
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        address[] memory a = new address[](1);
        bytes32[] memory sl = new bytes32[](1);
        a[0] = address(sink);
        sl[0] = bytes32(uint256(1)); // t1
        GlamsterdamReprice.Result memory r2 = GlamsterdamReprice.repriceKnown(gas, acc, address(sink), a, sl);
        assertEq(r2.glamsterdamPessimalExtra, 97_920, "t1 never empty: only t2 is raised");
        assertTrue(vm.revertToState(snap));
    }

    /// @dev The toggle (7, 8 ten times on t1, 20 writes), figures by hand from the stated schedule
    ///      (no Glamsterdam EVM exists to measure). Empty start: 2,000 + 10,000 + 97,920 = 109,920.
    ///      Start 7 or 8: ten first changes, 2,000 + 100,000 = 102,000, no state gas. Start 99:
    ///      one first change, 12,000. From empty nothing is raised; from 7 the empty start is
    ///      7,920 dearer; t1 named never empty from 7 is already its costliest start; from 99 named
    ///      never empty it rises to the start of 7: 90,000.
    function test_GlamsterdamPessimalPricesEveryNonzeroStart() external {
        RepriceModelSink sink = new RepriceModelSink();
        uint256 snap = vm.snapshotState();
        assertEq(_recordedToggleKnown(sink, false).glamsterdamPessimalExtra, 0, "from empty");
        assertTrue(vm.revertToState(snap));
        sink.setT(7, 0);
        assertEq(_recordedToggleKnown(sink, false).glamsterdamPessimalExtra, 109_920 - 102_000, "from 7");
        assertTrue(vm.revertToState(snap));
        sink.setT(7, 0);
        assertEq(_recordedToggleKnown(sink, true).glamsterdamPessimalExtra, 0, "from 7, never empty");
        assertTrue(vm.revertToState(snap));
        sink.setT(99, 0);
        assertEq(_recordedToggleKnown(sink, true).glamsterdamPessimalExtra, 102_000 - 12_000, "from 99, never empty");
        assertTrue(vm.revertToState(snap));
    }

    function measuredToggleTwice(RepriceModelSink sink) external returns (uint256) {
        sink.toggle(7, 8, 2);
        return vm.lastCallGas().gasTotalUsed;
    }

    function measuredBulgeThenToggle(RepriceModelSink sink) external returns (uint256) {
        sink.bulgeThenToggle(7, 8);
        return vm.lastCallGas().gasTotalUsed;
    }

    function _recordedBulge(RepriceModelSink sink) private returns (GlamsterdamReprice.Result memory r) {
        vm.startStateDiffRecording();
        uint256 gas = this.measuredBulgeThenToggle(sink);
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        r = GlamsterdamReprice.reprice(gas, acc, address(sink));
    }

    /// @dev t1 written 7, 8, 7, 8 from empty holds 97,920 at the end; from a start of 7 it holds
    ///      none and pays a second first change (10,000). Alone, the start of 7 is cheaper by 87,920
    ///      and nothing is raised. When the call first sets and clears x, its peak (x's 97,920) is
    ///      reached before t1 is set and stays the peak from a start of 7, so that start costs
    ///      10,000 more than the measured run: the pessimal figure of the empty-start run is the
    ///      Glamsterdam total of the run from 7. Figures by hand from the stated schedule.
    function test_GlamsterdamPessimalKeepsAPeakReachedBeforeTheSlotIsSet() external {
        RepriceModelSink sink = new RepriceModelSink();
        uint256 snap = vm.snapshotState();
        vm.startStateDiffRecording();
        uint256 gas = this.measuredToggleTwice(sink);
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        GlamsterdamReprice.Result memory alone = GlamsterdamReprice.reprice(gas, acc, address(sink));
        assertEq(alone.glamsterdamPessimalExtra, 0, "no state gas released: the start of 7 is cheaper");
        assertEq(alone.releasedCredit, 0, "nothing restored");
        assertTrue(vm.revertToState(snap));

        GlamsterdamReprice.Result memory r0 = _recordedBulge(sink);
        assertEq(r0.stateGas, 97_920, "peak: x, then t1");
        assertEq(r0.releasedCredit, 10_000, "the second first change is restored");
        assertEq(r0.glamsterdamPessimalExtra, 10_000, "raised to the start of 7");
        assertEq(r0.glamsterdamPessimalRaised, 0, "no single slot is raised");
        assertTrue(vm.revertToState(snap));

        sink.setT(7, 0);
        GlamsterdamReprice.Result memory r1 = _recordedBulge(sink);
        assertEq(r1.stateGas, 97_920, "from 7 the peak is x alone");
        assertEq(r1.glamsterdamExec + r1.stateGas, r0.glamsterdamPessimal,
            "pessimal of the empty-start run is the Glamsterdam total of the run from 7");
        assertTrue(vm.revertToState(snap));
    }

    function measuredRunFull(RepriceModelCaller caller, address dead) external returns (uint256) {
        caller.run(dead);
        return vm.lastCallGas().gasTotalUsed;
    }

    /// @dev A value call to a codeless account the recording found initialized is priced as a new
    ///      account: 25,000 Osaka, 183,600 state gas at Glamsterdam (by hand from the stated
    ///      schedule). The same call to an account the recording found empty is already charged; an
    ///      account declared always existing and a recipient with code are not raised.
    function test_PessimalPricesACodelessRecipientAsNew() external {
        RepriceModelSink sink = new RepriceModelSink();
        RepriceModelCaller caller = new RepriceModelCaller{value: 10}(sink);
        address dead = address(uint160(0xDEAD0000DEAD));
        uint256 snap = vm.snapshotState();
        (GlamsterdamReprice.Result memory empty,) = _recordedRunFull(caller, dead, new address[](0));
        assertEq(empty.newAccounts, 1, "the recording found the recipient empty");
        assertEq(empty.deadAccountsRaised, 0, "an empty recipient is already charged");
        assertTrue(vm.revertToState(snap));

        vm.deal(dead, 1);
        (GlamsterdamReprice.Result memory live, VmSafe.AccountAccess[] memory acc) =
            _recordedRunFull(caller, dead, new address[](0));
        assertEq(live.newAccounts, 0, "the recording found the recipient initialized");
        assertEq(live.deadAccountsRaised, 1, "one codeless recipient; the sink has code");
        GlamsterdamReprice.Result memory slotsOnly = GlamsterdamReprice.reprice(live.osakaExec, acc, address(caller));
        assertEq(live.osakaPessimal - slotsOnly.osakaPessimal, 25_000, "Osaka new-account charge");
        assertEq(live.glamsterdamPessimal - slotsOnly.glamsterdamPessimal, 183_600, "new-account state gas");
        assertTrue(vm.revertToState(snap));

        vm.deal(dead, 1);
        address[] memory exists = new address[](1);
        exists[0] = dead;
        (GlamsterdamReprice.Result memory declared,) = _recordedRunFull(caller, dead, exists);
        assertEq(declared.deadAccountsRaised, 0, "declared always existing");
        assertTrue(vm.revertToState(snap));
    }

    function _recordedRunFull(RepriceModelCaller caller, address dead, address[] memory exists)
        private
        returns (GlamsterdamReprice.Result memory r, VmSafe.AccountAccess[] memory acc)
    {
        vm.startStateDiffRecording();
        uint256 gas = this.measuredRunFull(caller, dead);
        acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        r = GlamsterdamReprice.repriceFull(gas, acc, address(caller), new address[](0), new bytes32[](0), exists);
    }

    /// @dev A never-empty slot is not priced from empty, so a nonzero start decides: three
    ///      different values written in a row cost 2,900 + 100 + 100 from an unrelated start and
    ///      2,900 + 100 + 2,900 from a start equal to the second value.
    function test_NeverEmptySlotPaysItsCostliestNonzeroStart() external {
        RepriceModelSink sink = new RepriceModelSink();
        address[] memory a = new address[](1);
        bytes32[] memory sl = new bytes32[](1);
        a[0] = address(sink);
        sl[0] = bytes32(uint256(1)); // t1
        uint256 snap = vm.snapshotState();

        sink.setT(6, 0);
        vm.startStateDiffRecording();
        uint256 fromSecond = this.measuredCount3(sink);
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        GlamsterdamReprice.Result memory r = GlamsterdamReprice.repriceKnown(fromSecond, acc, address(sink), a, sl);
        assertEq(r.pessimalExtra, 0, "a start at the second value is already the costliest");
        assertTrue(vm.revertToState(snap));

        sink.setT(99, 0);
        vm.startStateDiffRecording();
        uint256 other = this.measuredCount3(sink);
        acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        r = GlamsterdamReprice.repriceKnown(other, acc, address(sink), a, sl);
        assertEq(r.pessimalExtra, 2_800, "raised by the second first-change");
        assertEq(other + r.pessimalExtra, fromSecond, "pessimal of the unrelated start is the run from the second value");
        assertTrue(vm.revertToState(snap));
    }

    function measured(RepriceModelCaller caller, address dead) external returns (uint256) {
        caller.run(dead);
        return vm.lastCallGas().gasTotalUsed;
    }

    /// @dev Recording warms every account and slot it sees for the rest of the test; the replay's
    ///      cold-equivalent must rebuild the isolated cold call exactly, and a later "cold" call reads
    ///      as warm as the replay.
    function test_ColdEquivalentRebuildsTheColdCall() external {
        RepriceModelSink sink = new RepriceModelSink();
        RepriceModelCaller caller = new RepriceModelCaller{value: 10}(sink);
        address dead = address(uint160(0xDEAD0000DEAD));
        uint256 snap = vm.snapshotState();
        uint256 cold = this.measured(caller, dead);
        assertTrue(vm.revertToState(snap));
        vm.startStateDiffRecording();
        uint256 replay = this.measured(caller, dead);
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        assertTrue(vm.revertToState(snap));
        uint256 later = this.measured(caller, dead);
        assertLt(replay, cold, "the recorded replay reads warm");
        assertEq(later, replay, "a later cold call in the same test reads as warm as the replay");
        assertEq(GlamsterdamReprice.coldEquivalent(replay, acc, address(caller), address(this)), cold,
            "cold-equivalent of the replay");
    }
}

/// @notice The declared repricing: a first-write-only (F) slot is declared for the steady figure and
///         priced from empty in the first-write figure; a declared slot the run found empty is priced
///         from empty in both. Figures by hand from the model's stated schedule (no Glamsterdam EVM).
contract GasDeclarationsModelTest is GasDeclarations {
    function measuredSetT(RepriceModelSink sink, uint256 a, uint256 b) external returns (uint256) {
        sink.setT(a, b);
        return vm.lastCallGas().gasTotalUsed;
    }

    function _declaredSetT(RepriceModelSink sink) private returns (GlamsterdamReprice.Result memory r) {
        vm.startStateDiffRecording();
        uint256 gas = this.measuredSetT(sink, 7, 7);
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        r = _repriceDeclared(gas, acc, address(sink));
    }

    function test_FirstWriteSlotRaisesOnlyTheFirstWriteFigure() external {
        RepriceModelSink sink = new RepriceModelSink();
        sink.setT(3, 3);
        _declare(address(sink), bytes32(uint256(1)), DECL_F); // t1
        _declare(address(sink), bytes32(uint256(2)), DECL_B); // t2
        GlamsterdamReprice.Result memory r = _declaredSetT(sink);
        assertEq(r.glamsterdamPessimalExtra, 97_920, "first write: t1 priced from empty, t2 declared");
        assertEq(r.glamsterdamPessimal - r.steadyGlamsterdamPessimal, 97_920, "steady: t1 declared too");
        assertEq(r.steadyGlamsterdamPessimal, r.glamsterdamExec + r.stateGas, "steady: nothing raised");
        assertEq(r.osakaPessimal - r.steadyOsakaPessimal, 20_000 - 2_900, "Osaka: t1 from empty vs a change");
    }

    function test_DeclaredSlotFoundEmptyIsPricedFromEmpty() external {
        RepriceModelSink sink = new RepriceModelSink();
        _declare(address(sink), bytes32(uint256(1)), DECL_B); // t1, empty in this run
        GlamsterdamReprice.Result memory r = _declaredSetT(sink);
        assertEq(r.glamsterdamPessimalExtra, 0, "slots found empty: measured from empty already");
        assertEq(r.steadyGlamsterdamPessimal, r.glamsterdamPessimal, "no F slot: steady equals first write");
    }

    function measuredFundThenPoke(FundingModelCaller caller, RepriceModelSink sink) external returns (uint256) {
        caller.fundThenPoke(sink);
        return vm.lastCallGas().gasTotalUsed;
    }

    /// @dev The funded figures price as found only the funding callee's own slots written inside
    ///      the first value call to it: the sink's t1 and t2 (3 to 4 inside `fund`). The peer's x,
    ///      written inside that call by another account, and the sink's x, written by a later call,
    ///      stay priced from empty. Each x write stores the 1 the slot holds (100 measured) and
    ///      costs 100 + 10,000 + 97,920 from empty, 107,920 more; t1 and t2 cost 97,920 more from
    ///      empty.
    function test_FundedFiguresPriceOnlyTheFundingCalleesOwnSlots() external {
        RepriceModelSink sink = new RepriceModelSink();
        RepriceModelSink peer = new RepriceModelSink();
        FundingModelCaller caller = new FundingModelCaller{value: 10}();
        sink.setPeer(address(peer));
        sink.setT(3, 3);
        sink.poke();
        peer.poke();
        _fundingCallee = address(sink);
        vm.startStateDiffRecording();
        uint256 gas = this.measuredFundThenPoke(caller, sink);
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        GlamsterdamReprice.Result memory r = _repriceDeclared(gas, acc, address(caller));
        assertEq(r.glamsterdamPessimalExtra, 2 * 97_920 + 2 * 107_920, "unfunded: all four slots from empty");
        assertEq(r.glamsterdamPessimal - r.fundedGlamsterdamPessimal, 2 * 97_920, "funded: t1 and t2 as found");
        assertEq(r.fundedSteadyGlamsterdamPessimal, r.fundedGlamsterdamPessimal, "no F slot");
        assertEq(r.fundedGlamsterdamPessimal, r.glamsterdamExec + r.stateGas + 2 * 107_920,
            "both x writes stay priced from empty");
    }
}
