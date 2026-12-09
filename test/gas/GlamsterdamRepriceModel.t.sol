// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {GlamsterdamReprice} from "../helpers/GlamsterdamReprice.sol";

contract RepriceModelSink {
    uint256 public x;
    uint256 public t1;
    uint256 public t2;
    uint256 public r1;
    uint256 public r2;

    function poke() external {
        x = 1;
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

        // Four checked calls without return data (poke, setT twice, setR); the caller's own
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
