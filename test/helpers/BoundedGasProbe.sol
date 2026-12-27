// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {GlamsterdamReprice} from "./GlamsterdamReprice.sol";
import {ColdAccessPremium} from "./ColdAccessPremium.sol";

/// @dev Drops the cheatcode records and `self`'s own, compacting `acc` in place. Forge can attach a
///      resumed callee's storage accesses to a wrapper Resume record after a mocked nested call.
///      Each storage access has its own authoritative account, so those records are retained.
function measuredRecords(VmSafe.AccountAccess[] memory acc, address cheatcodes, address self)
    pure
    returns (VmSafe.AccountAccess[] memory)
{
    uint256 n;
    for (uint256 i; i < acc.length; ++i) {
        if (acc[i].account == cheatcodes) continue;
        if (acc[i].account == self && acc[i].kind != VmSafe.AccountAccessKind.Resume) continue;
        acc[n++] = acc[i];
    }
    assembly ("memory-safe") { mstore(acc, n) }
    return acc;
}

/// @dev Digest of the current value of every slot `acc` touched, in access order.
function touchedState(VmSafe vm, VmSafe.AccountAccess[] memory acc) view returns (bytes32 digest) {
    for (uint256 i; i < acc.length; ++i) {
        VmSafe.StorageAccess[] memory sa = acc[i].storageAccesses;
        for (uint256 j; j < sa.length; ++j) {
            digest = keccak256(abi.encode(digest, sa[j].account, sa[j].slot, vm.load(sa[j].account, sa[j].slot)));
        }
    }
}

/// @dev An access list naming every account and slot `accesses` touched, so a replay runs fully warm.
function coveringAccessList(VmSafe.AccountAccess[] memory accesses) pure returns (VmSafe.AccessListItem[] memory list) {
    uint256 n = accesses.length;
    for (uint256 i; i < accesses.length; ++i) n += accesses[i].storageAccesses.length;
    list = new VmSafe.AccessListItem[](n);
    uint256 next;
    for (uint256 i; i < accesses.length; ++i) {
        list[next++] = VmSafe.AccessListItem(accesses[i].account, new bytes32[](0));
        for (uint256 j; j < accesses[i].storageAccesses.length; ++j) {
            VmSafe.StorageAccess memory a = accesses[i].storageAccesses[j];
            bytes32[] memory keys = new bytes32[](1);
            keys[0] = a.slot;
            list[next++] = VmSafe.AccessListItem(a.account, keys);
        }
    }
}

/// @dev ColdAccessPremium with the sender warm as well. A first write's surcharge exceeds a first
///      read's, which counts the slots first written.
function coldSurcharge(VmSafe.AccountAccess[] memory acc, address sender, address target)
    pure returns (uint256 charge, uint256 accountCount, uint256 firstWrites)
{
    uint256 slotCount;
    (charge, accountCount, slotCount) = ColdAccessPremium.premium(acc, target);
    firstWrites = (charge - accountCount * ColdAccessPremium.ACCOUNT - slotCount * ColdAccessPremium.SLOAD)
        / (ColdAccessPremium.SSTORE - ColdAccessPremium.SLOAD);
    if (sender == target || uint160(sender) <= 0x100) return (charge, accountCount, firstWrites);
    for (uint256 i; i < acc.length; ++i) {
        if (acc[i].account == sender && acc[i].kind != VmSafe.AccountAccessKind.Resume) {
            charge -= ColdAccessPremium.ACCOUNT;
            --accountCount;
            break;
        }
    }
}

/// @dev Value-bearing calls inside the frame and the accounts they create.
function valueCallCensus(VmSafe.AccountAccess[] memory acc) pure returns (uint256 calls, uint256 created) {
    for (uint256 i = 1; i < acc.length; ++i) {
        if (acc[i].kind == VmSafe.AccountAccessKind.Call && acc[i].value != 0) {
            ++calls;
            if (!acc[i].initialized) ++created;
        }
    }
}

/// @dev EXTCODESIZE and EXTCODECOPY steps outside `self`.
function extcodeCensus(VmSafe.DebugStep[] memory steps, address self) pure returns (uint256 n) {
    for (uint256 i; i < steps.length; ++i) {
        if (steps[i].contractAddr != self && (steps[i].opcode == 0x3b || steps[i].opcode == 0x3c)) ++n;
    }
}

/// @dev One measurement per test. Cold execution precedes state-diff recording;
///      the warmed replay must reproduce its exact cold-access surcharge.
abstract contract BoundedGasProbe is Test {
    /// @dev The last measured call's Osaka figure with every written slot priced from its
    ///      costliest start value (GlamsterdamReprice.osakaPessimal).
    uint256 internal lastOsakaPessimal;
    /// @dev The last measured call's projected Glamsterdam total with the same pessimal raise.
    uint256 internal lastGlamsterdamPessimal;

    function boundedMeasured(address target, address sender, uint256 value, bytes calldata data) external returns (uint256 gasUsed, int64 refund)
    {
        require(msg.sender == address(this), "measurement self-call");
        vm.prank(sender);
        (bool ok, bytes memory reason) = target.call{value: value}(data);
        VmSafe.Gas memory gas = vm.lastCallGas();
        gasUsed = gas.gasTotalUsed;
        refund = gas.gasRefunded;
        if (!ok) assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
    }

    function _measureBounded(string memory label, address target, address sender, uint256 value, bytes memory data, bool warm)
        internal returns (uint256 projectedExec, uint256 projectedState)
    {
        // Measure cold first: this Forge version retains recorder state across
        // isolated transactions after a recorded replay. The fully warm replay is
        // valid and independently cross-checks this initial uninstrumented call.
        uint256 snapshot = vm.snapshotState();
        (uint256 coldGas, int64 coldRefund) = this.boundedMeasured(target, sender, value, data);
        assertTrue(vm.revertToState(snapshot));
        snapshot = vm.snapshotState();
        vm.startStateDiffRecording();
        this.boundedMeasured(target, sender, value, data);
        VmSafe.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        assertTrue(vm.revertToState(snapshot));
        vm.accessList(coveringAccessList(accesses));
        (uint256 warmGas, int64 warmRefund) = this.boundedMeasured(target, sender, value, data);
        vm.noAccessList();
        VmSafe.AccountAccess[] memory acc = measuredRecords(accesses, address(vm), address(this));
        (uint256 surcharge, uint256 coldAccounts, uint256 firstWrites) = coldSurcharge(acc, sender, target);
        emit log_named_uint("cold_frame_crosscheck", coldGas);
        emit log_named_uint("warm_frame_crosscheck", warmGas);
        emit log_named_uint("cold_surcharge", surcharge);
        assertEq(coldGas, warmGas + surcharge, "benchmark cold/warm cross-check");
        assertTrue(vm.revertToState(snapshot));
        vm.startDebugTraceRecording();
        this.boundedMeasured(target, sender, value, data);
        VmSafe.DebugStep[] memory steps = vm.stopAndReturnDebugTraceRecording();
        uint256 extcodes = extcodeCensus(steps, address(this));
        uint256 used = warm ? warmGas : coldGas;
        int64 refund = warm ? warmRefund : coldRefund;
        (address[] memory neAccount, bytes32[] memory neSlot) = _boundedNeverEmpty(acc);
        if (neSlot.length != 0 && vm.envOr("GLAM_DETAIL", false)) {
            _logBoundedRaised("undeclared", GlamsterdamReprice.repriceFull(used, acc, target,
                new address[](0), new bytes32[](0), new address[](0)));
        }
        GlamsterdamReprice.Result memory g =
            GlamsterdamReprice.repriceFull(used, acc, target, neAccount, neSlot, new address[](0));
        emit log_named_uint("never_empty_declared", neSlot.length);
        _logBoundedRaised("declared", g);
        // The repricer counts value calls, new accounts and code reads from the access records;
        // the opcode census and the record scan must agree with it.
        assertEq(g.codeReads, extcodes, "EXTCODESIZE/EXTCODECOPY census matches the access records");
        {
            (uint256 valueCalls, uint256 newAccounts) = valueCallCensus(acc);
            assertEq(g.valueCalls, valueCalls, "value calls inside the frame");
            assertEq(g.newAccounts, newAccounts, "accounts created by value calls");
        }
        projectedExec = uint256(int256(used) + g.execDelta - int256(g.coldAccounts * 400))
            + (warm ? 0 : coldAccounts * 400) - (warm ? 0 : firstWrites * 100);
        projectedState = g.stateGas;
        emit log_named_string("bounded_case", label);
        emit log_named_uint("osaka_frame_gross", used);
        lastOsakaPessimal = g.osakaPessimal;
        // The projected Glamsterdam total plus the Glamsterdam pessimal raise of the slots and
        // accounts (the same terms GlamsterdamReprice adds to its own Glamsterdam total).
        lastGlamsterdamPessimal = projectedExec + projectedState + g.glamsterdamPessimalExtra;
        emit log_named_uint("glamsterdam_pessimal", lastGlamsterdamPessimal);
        emit log_named_uint("osaka_pessimal", g.osakaPessimal);
        emit log_named_uint("pessimal_raised_slots", g.pessimalRaised);
        emit log_named_int("refund_counter", refund);
        emit log_named_uint("projected_glamsterdam_exec", projectedExec);
        emit log_named_uint("projected_glamsterdam_state", projectedState);
        emit log_named_uint("projected_glamsterdam_total", projectedExec + projectedState);
        emit log_named_uint("value_calls", g.valueCalls);
        emit log_named_uint("extcode_operations", g.codeReads);
        emit log_named_uint("first_write_cold_slots", firstWrites);
        emit log_named_uint("cold_accounts", coldAccounts);
        emit log_named_uint("new_accounts", g.newAccounts);
        emit log_named_uint("new_slots", g.newSlots);
        emit log_named_uint("sstores", g.sstores);

    }

    /// @dev Slots the measured unit finds nonzero on every run, priced as never empty (the repricer
    ///      requires each one it meets to be found nonzero). A suite overrides this with the
    ///      slots and their reasons; the records of the measured call are passed in.
    function _boundedNeverEmpty(VmSafe.AccountAccess[] memory)
        internal
        view
        virtual
        returns (address[] memory neAccount, bytes32[] memory neSlot)
    {
        return (new address[](0), new bytes32[](0));
    }

    function _logBoundedRaised(string memory tag, GlamsterdamReprice.Result memory g) internal {
        if (!vm.envOr("GLAM_DETAIL", false)) return;
        emit log_named_string("bounded_raised", tag);
        emit log_named_uint("glam_raised_slots", g.glamsterdamPessimalRaised);
        emit log_named_uint("glam_dead_accounts", g.deadAccountsRaised);
        for (uint256 i; i < g.raisedSlot.length; ++i) {
            emit log_named_address("raised_account", g.raisedAccount[i]);
            emit log_named_bytes32("  raised_slot", g.raisedSlot[i]);
            emit log_named_bytes32("  raised_found", g.raisedFound[i]);
            emit log_named_uint("  raised_glamsterdam", g.raisedGlamsterdam[i]);
        }
    }
}
