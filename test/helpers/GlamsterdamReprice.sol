// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {VmSafe} from "forge-std/Vm.sol";

/// @notice Re-prices a measured Osaka call under the Glamsterdam schedule (EIP-8037 / EIP-8038)
///         from its recorded account and storage accesses, for a transaction without a state-gas
///         reservoir (every state charge is taken from gas_left, which `gasleft()` reads):
///         - SSTORE first change of a slot in the transaction: 20,000 (0->x) / 2,900 (x->y)
///           becomes 10,000 plus the 100 warm access (cold access 2,100 is unchanged). A slot
///           whose first access is the write is cold, where Amsterdam charges 2,100 + 10,000;
///           the model keeps the extra 100 (conservative, it cannot see warmth from earlier
///           frames of the same transaction);
///         - cold account access 2,600 becomes 3,000;
///         - a value-bearing CALL inside the call costs 11,300 instead of 9,000;
///         - EXTCODESIZE / EXTCODECOPY inside the call add one warm access (100);
///         - a value CALL to a dead account drops the 25,000 execution charge for 183,600 state gas;
///         - each new slot (zero at the start of the call, then nonzero) adds 97,920 state gas,
///           refilled when it is cleared again.
///         `stateGas` is the peak state gas held during the call: a slot created and cleared again
///         inside the call draws 97,920 from gas_left until the clear refills it. `finalStateGas`
///         is what stays charged at the end. Admission compares `glamsterdamExec + stateGas`.
///         `osakaPessimal` is the measured Osaka gas with every written slot priced as if the call
///         found it holding the costliest value: the first SSTORE of a nonzero value costs 20,000
///         (from empty) and of zero 2,900 (from a nonzero value); a later SSTORE costs 20,000 when
///         it sets a slot that holds zero (an empty start is clean again at zero) and 100
///         otherwise. That is the price of the slot's writes from an empty start. From a nonzero
///         start value every write costs 100, plus 2,800 each time the slot is changed while it
///         holds that value: the first write of a clean slot, and every later write that finds a
///         value written earlier in the call equal to it. Each slot is charged the largest of its
///         measured price, the empty-start price and the costliest nonzero start, so the figure
///         bounds the recorded writes of every slot over every value the slot can hold when the
///         call begins, and a figure under a declared bound does not depend on the test having
///         built the costliest state. `pessimalRaised` counts the slots whose price it raised and
///         `pessimalExtra` is the gas added. Pass a cold measurement: slot and account warmth are
///         the caller's to correct.
///         `repriceKnown` takes the slots that are never empty when the measured unit runs (a
///         packed header that always holds a nonzero field, the record the unit was called to
///         finish): their first SSTORE is priced 2,900, the most a write to a nonzero slot costs.
///         Each such slot is a claim about the protocol and needs its own check.
///         `glamsterdamPessimal` is `glamsterdamExec + stateGas` with every written slot priced the
///         same way at Glamsterdam prices: a write costs 100 and a first change 10,000 more; from
///         an empty start a slot that stores a nonzero value also holds 97,920 state gas; from a
///         nonzero start it holds none. Each slot is charged the largest of its measured, empty-start
///         and costliest nonzero-start prices (`_glamsterdamRaise`); a never-empty slot is not
///         priced from empty. A slot the call found empty and leaves set holds its 97,920 in the
///         measured figure and none from a nonzero start, so that saving is set against the
///         start's extra first changes. The saving is certain only while the call releases no
///         state gas (a peak reached before the slot is set does not fall), so the amount set off
///         is added back, up to the state gas the call released (`releasedCredit`).
///         `repriceFull` adds the accounts: a value call to a codeless account
///         the recording found initialized is priced as a new account in both pessimal figures.
/// @dev Wrap the measured call in vm.startStateDiffRecording / vm.stopAndReturnStateDiff and
///      pass the accesses with `to`, the transaction's target (warm in a real transaction).
///      Calls at the shallowest recorded call depth are the measured frames themselves; their
///      own CALL cost and any code-size check before them are outside the measured gas.
library GlamsterdamReprice {
    uint256 internal constant NEW_SLOT_STATE_GAS = 97_920;
    uint256 internal constant NEW_ACCOUNT_STATE_GAS = 183_600;
    uint256 internal constant VALUE_CALL_DELTA = 2_300;
    uint256 internal constant CODE_READ_DELTA = 100;
    uint256 internal constant OSAKA_NEW_ACCOUNT_GAS = 25_000;
    uint256 private constant MAX_SLOTS = 16_384;
    address private constant VM = address(uint160(uint256(keccak256("hevm cheat code"))));
    uint256 private constant MAX_ACCOUNTS = 128;

    struct Result {
        uint256 osakaExec;
        uint256 sstores;
        uint256 firstChanges;
        uint256 newSlots;
        uint256 coldAccounts;
        int256 execDelta;
        uint256 glamsterdamExec;
        uint256 stateGas;
        uint256 valueCalls;
        uint256 newAccounts;
        uint256 codeReads;
        uint256 finalStateGas;
        uint256 osakaPessimal;
        uint256 pessimalExtra;
        uint256 pessimalRaised;
        uint256 glamsterdamPessimal;
        uint256 glamsterdamPessimalExtra;
        uint256 glamsterdamPessimalRaised;
        uint256 deadAccountsRaised;
        // The part of `glamsterdamPessimalExtra` that restores state-gas savings the call's own
        // releases could undo (see the library notice).
        uint256 releasedCredit;
        // Steady figures: the same repricing with first-write-only slots also declared never empty
        // (set by a caller that declares such slots; equal to the pessimal figures otherwise).
        uint256 steadyOsakaPessimal;
        uint256 steadyGlamsterdamPessimal;
        // Funded figures: as the pessimal and steady Glamsterdam figures, with every slot of a
        // funding call's callee written inside that call priced as found (set by a caller that names
        // the callee; the call is admitted at its forwarded gas).
        uint256 fundedGlamsterdamPessimal;
        uint256 fundedSteadyGlamsterdamPessimal;
        // The slots `glamsterdamPessimal` raised: account, slot, the value the call found, the raise.
        address[] raisedAccount;
        bytes32[] raisedSlot;
        bytes32[] raisedFound;
        uint256[] raisedGlamsterdam;
    }

    struct Slots {
        address[] account;
        bytes32[] slot;
        bytes32[] original;
        bytes32[] current;
        // Committed value: writes inside reverted frames still pay execution gas but leave no state.
        bytes32[] committed;
        bool[] pending;
        uint256[] pendingIdx;
        // Pessimal pricing: whether the slot is written since it was last clean, and the pessimal
        // SSTORE price of the slot less its measured price.
        bool[] written;
        int256[] pdiff;
        // Nonzero-start pricing: per slot the SSTORE count, the measured SSTORE gas, the writes
        // that found the slot clean and the later changes away from a nonzero value; `rec*` lists
        // each of the last two with the value written (clean) or the value left.
        uint256[] writes;
        uint256[] paid;
        uint256[] cleanWrites;
        uint256[] leaves;
        uint256[] recIdx;
        bytes32[] recVal;
        bool[] recClean;
        // Glamsterdam pricing: per slot the measured first changes, the first changes from an empty
        // start, whether any write stores a nonzero value, and whether the slot is declared never
        // empty.
        uint256[] firstChanges;
        uint256[] emptyFirstChanges;
        bool[] storesNonzero;
        bool[] neverEmpty;
        uint256 nRec;
        uint256 n;
        uint256 nPending;
        // State gas released during the call (cleared or reverted new slots, reverted new
        // accounts), and the end-of-call state gas set against dearer nonzero starts.
        uint256 released;
        uint256 credit;
    }

    function reprice(uint256 measured, VmSafe.AccountAccess[] memory acc, address to)
        internal
        pure
        returns (Result memory r)
    {
        return repriceKnown(measured, acc, to, new address[](0), new bytes32[](0));
    }

    /// @param neAccount Accounts of the slots that are never empty when the unit runs.
    /// @param neSlot Their slots, index for index.
    function repriceKnown(
        uint256 measured,
        VmSafe.AccountAccess[] memory acc,
        address to,
        address[] memory neAccount,
        bytes32[] memory neSlot
    ) internal pure returns (Result memory r) {
        require(neAccount.length == neSlot.length, "reprice: never-empty lists differ in length");
        uint64 topDepth = type(uint64).max;
        uint256 nWrites;
        uint256 nAccesses;
        for (uint256 i; i < acc.length; ++i) {
            if (_isCall(acc[i].kind) && acc[i].depth < topDepth) topDepth = acc[i].depth;
            VmSafe.StorageAccess[] memory w = acc[i].storageAccesses;
            for (uint256 j; j < w.length; ++j) {
                if (w[j].isWrite) ++nWrites;
            }
            nAccesses += w.length;
        }
        // A call touches at most as many distinct slots as it records storage accesses; sizing the
        // slot table to that keeps the memory of several repricings in one frame small.
        uint256 cap = nAccesses < MAX_SLOTS ? nAccesses : MAX_SLOTS;
        address[] memory warm = new address[](MAX_ACCOUNTS);
        uint256 nAccts;
        warm[nAccts++] = to;
        Slots memory s = Slots(
            new address[](cap), new bytes32[](cap), new bytes32[](cap),
            new bytes32[](cap), new bytes32[](cap), new bool[](cap),
            new uint256[](cap), new bool[](cap), new int256[](cap),
            new uint256[](cap), new uint256[](cap), new uint256[](cap),
            new uint256[](cap), new uint256[](nWrites), new bytes32[](nWrites), new bool[](nWrites),
            new uint256[](cap), new uint256[](cap), new bool[](cap), new bool[](cap),
            0, 0, 0, 0, 0
        );
        int256 delta;
        uint256 held;
        uint256 heldAccounts;
        uint256 pendingAccounts;
        for (uint256 i; i < acc.length; ++i) {
            VmSafe.AccountAccessKind kind = acc[i].kind;
            // A committed record after records of a reverted frame means that frame has ended:
            // its slots are back at their committed values and its state gas is refilled.
            if (!acc[i].reverted) {
                held = _rollBack(s, held) - pendingAccounts;
                s.released += pendingAccounts;
                pendingAccounts = 0;
            }
            if (kind != VmSafe.AccountAccessKind.Resume) {
                address a = acc[i].account;
                bool known;
                for (uint256 k; k < nAccts; ++k) {
                    if (warm[k] == a) {
                        known = true;
                        break;
                    }
                }
                // Precompiles are always warm.
                if (!known && uint160(a) > 0x100) {
                    require(nAccts < MAX_ACCOUNTS, "reprice: account table full");
                    warm[nAccts++] = a;
                    ++r.coldAccounts;
                    delta += 400;
                }
            }
            if (acc[i].depth > topDepth) {
                if (kind == VmSafe.AccountAccessKind.Call && acc[i].value != 0) {
                    ++r.valueCalls;
                    delta += int256(VALUE_CALL_DELTA);
                    if (!acc[i].initialized) {
                        ++r.newAccounts;
                        delta -= int256(OSAKA_NEW_ACCOUNT_GAS);
                        // Charged before the child frame; a reverted child refills it.
                        held += NEW_ACCOUNT_STATE_GAS;
                        if (acc[i].reverted) pendingAccounts += NEW_ACCOUNT_STATE_GAS;
                        else heldAccounts += NEW_ACCOUNT_STATE_GAS;
                        if (held > r.stateGas) r.stateGas = held;
                    }
                } else if (
                    kind == VmSafe.AccountAccessKind.Extcodesize || kind == VmSafe.AccountAccessKind.Extcodecopy
                ) {
                    ++r.codeReads;
                    delta += int256(CODE_READ_DELTA);
                }
            }
            VmSafe.StorageAccess[] memory sa = acc[i].storageAccesses;
            for (uint256 j; j < sa.length; ++j) {
                uint256 idx = _slot(s, sa[j]);
                if (s.pending[idx] && !sa[j].reverted) held = _restore(s, idx, held);
                if (!sa[j].isWrite) continue;
                ++r.sstores;
                bytes32 cur = s.current[idx];
                bytes32 nv = sa[j].newValue;
                // Osaka folds the warm term into 20,000 / 2,900 on a first change and charges 100
                // otherwise; Amsterdam charges 100 + 10,000 on a first change and 100 otherwise.
                uint256 osakaPaid = 100;
                if (nv != cur && cur == s.original[idx]) {
                    ++r.firstChanges;
                    ++s.firstChanges[idx];
                    bool fresh = s.original[idx] == bytes32(0);
                    delta += int256(10_100) - (fresh ? int256(20_000) : int256(2_900));
                    osakaPaid = fresh ? 20_000 : 2_900;
                }
                _recordWrite(s, idx, cur, nv, osakaPaid);
                s.pdiff[idx] += int256(_pessimalPrice(s, idx, sa[j], cur, neAccount, neSlot)) - int256(osakaPaid);
                held = _reheld(s, held, _charge(s.original[idx], cur), _charge(s.original[idx], nv));
                if (held > r.stateGas) r.stateGas = held;
                s.current[idx] = nv;
                if (!sa[j].reverted) {
                    s.committed[idx] = nv;
                    s.pending[idx] = false;
                } else if (!s.pending[idx]) {
                    require(s.nPending < s.pendingIdx.length, "reprice: pending table full");
                    s.pending[idx] = true;
                    s.pendingIdx[s.nPending++] = idx;
                }
            }
        }
        r.raisedAccount = new address[](s.n);
        r.raisedSlot = new bytes32[](s.n);
        r.raisedFound = new bytes32[](s.n);
        r.raisedGlamsterdam = new uint256[](s.n);
        // A slot created and cleared again within the call refills its state gas.
        for (uint256 k; k < s.n; ++k) {
            if (s.original[k] == bytes32(0) && s.committed[k] != bytes32(0)) ++r.newSlots;
            if (s.writes[k] == 0) continue;
            // Each slot pays the largest of its measured, empty-start and nonzero-start prices.
            uint256 most = _nonzeroStartMost(s, k);
            int256 raise = int256(100 * s.writes[k]) - int256(s.paid[k]) + int256(2_800 * most);
            if (s.pdiff[k] > raise) raise = s.pdiff[k];
            if (raise > 0) {
                ++r.pessimalRaised;
                r.pessimalExtra += uint256(raise);
            }
            uint256 glamRaise = _glamsterdamRaise(s, k, most);
            if (glamRaise != 0) {
                uint256 j = r.glamsterdamPessimalRaised++;
                r.glamsterdamPessimalExtra += glamRaise;
                r.raisedAccount[j] = s.account[k];
                r.raisedSlot[j] = s.slot[k];
                r.raisedFound[j] = s.original[k];
                r.raisedGlamsterdam[j] = glamRaise;
            }
        }
        r.releasedCredit = s.credit < s.released ? s.credit : s.released;
        r.glamsterdamPessimalExtra += r.releasedCredit;
        {
            uint256 m = r.glamsterdamPessimalRaised;
            address[] memory ra = r.raisedAccount;
            bytes32[] memory rs = r.raisedSlot;
            bytes32[] memory rf = r.raisedFound;
            uint256[] memory rg = r.raisedGlamsterdam;
            assembly ("memory-safe") { mstore(ra, m) mstore(rs, m) mstore(rf, m) mstore(rg, m) }
        }
        r.osakaExec = measured;
        r.osakaPessimal = measured + r.pessimalExtra;
        r.execDelta = delta;
        r.glamsterdamExec = uint256(int256(measured) + delta);
        r.finalStateGas = r.newSlots * NEW_SLOT_STATE_GAS + heldAccounts;
        if (r.finalStateGas > r.stateGas) r.stateGas = r.finalStateGas;
        r.glamsterdamPessimal = r.glamsterdamExec + r.stateGas + r.glamsterdamPessimalExtra;
        r.steadyOsakaPessimal = r.osakaPessimal;
        r.steadyGlamsterdamPessimal = r.glamsterdamPessimal;
    }

    /// @notice `repriceKnown` plus the accounts: a value-bearing call inside the call to an account
    ///         without code that the recording found initialized is priced as if the account did
    ///         not exist, once per account: 25,000 more in `osakaPessimal` (the new-account charge)
    ///         and 183,600 more in `glamsterdamPessimal` (the new-account state gas). An account with
    ///         code exists whatever the storage holds. `existAccount` names codeless accounts that
    ///         exist whenever the unit runs; each is a claim about the protocol, like a never-empty
    ///         slot. View: it reads the accounts' code.
    function repriceFull(
        uint256 measured,
        VmSafe.AccountAccess[] memory acc,
        address to,
        address[] memory neAccount,
        bytes32[] memory neSlot,
        address[] memory existAccount
    ) internal view returns (Result memory r) {
        r = repriceKnown(measured, acc, to, neAccount, neSlot);
        uint64 topDepth = type(uint64).max;
        for (uint256 i; i < acc.length; ++i) {
            if (_isCall(acc[i].kind) && acc[i].depth < topDepth) topDepth = acc[i].depth;
        }
        address[] memory raised = new address[](acc.length);
        uint256 n;
        for (uint256 i; i < acc.length; ++i) {
            if (acc[i].depth <= topDepth || acc[i].kind != VmSafe.AccountAccessKind.Call) continue;
            address a = acc[i].account;
            if (acc[i].value == 0 || !acc[i].initialized || a.code.length != 0 || uint160(a) <= 0x100) continue;
            bool skip;
            for (uint256 k; k < existAccount.length && !skip; ++k) skip = existAccount[k] == a;
            for (uint256 k; k < n && !skip; ++k) skip = raised[k] == a;
            if (skip) continue;
            raised[n++] = a;
        }
        r.deadAccountsRaised = n;
        r.pessimalExtra += n * OSAKA_NEW_ACCOUNT_GAS;
        r.osakaPessimal += n * OSAKA_NEW_ACCOUNT_GAS;
        r.glamsterdamPessimalExtra += n * NEW_ACCOUNT_STATE_GAS;
        r.glamsterdamPessimal += n * NEW_ACCOUNT_STATE_GAS;
        r.steadyOsakaPessimal = r.osakaPessimal;
        r.steadyGlamsterdamPessimal = r.glamsterdamPessimal;
    }

    /// @notice Osaka cold-equivalent gas of a recorded replay. This Foundry build warms each account
    ///         and slot before its first recorded access and keeps doing so for the rest of the
    ///         test, so a recorded replay, and any later "cold" call in the same test, reads warm.
    ///         Adds back 2,500 per existing account other than `target`, `skip` and precompiles
    ///         (an account that does not exist yet is not pre-warmed, so the replay already paid its
    ///         cold access), 2,000 per slot first read and 2,100 per slot first written (slots of
    ///         `skip` excluded).
    /// @dev Pass `skip` = the test contract, whose own accesses sit outside the measured frame.
    ///      A probe takes max(measured cold, this): exact for a test's first recording, and the
    ///      corrected figure for every later one.
    function coldEquivalent(uint256 replayGas, VmSafe.AccountAccess[] memory acc, address target, address skip)
        internal
        pure
        returns (uint256 gas)
    {
        gas = replayGas;
        address[] memory accounts = new address[](MAX_ACCOUNTS);
        uint256 na;
        address[] memory slotAccounts = new address[](MAX_SLOTS);
        bytes32[] memory slots = new bytes32[](MAX_SLOTS);
        uint256 ns;
        for (uint256 i; i < acc.length; ++i) {
            address a = acc[i].account;
            if (acc[i].kind != VmSafe.AccountAccessKind.Resume && a != target && a != skip && a != VM
                && uint160(a) > 0x100) {
                bool seen;
                for (uint256 k; k < na; ++k) {
                    if (accounts[k] == a) {
                        seen = true;
                        break;
                    }
                }
                if (!seen) {
                    require(na < MAX_ACCOUNTS, "coldEquivalent: account table full");
                    accounts[na++] = a;
                    if (acc[i].initialized) gas += 2_500;
                }
            }
            VmSafe.StorageAccess[] memory sa = acc[i].storageAccesses;
            for (uint256 j; j < sa.length; ++j) {
                if (sa[j].account == skip) continue;
                bool seen;
                for (uint256 k = ns; k != 0; --k) {
                    if (slots[k - 1] == sa[j].slot && slotAccounts[k - 1] == sa[j].account) {
                        seen = true;
                        break;
                    }
                }
                if (seen) continue;
                require(ns < MAX_SLOTS, "coldEquivalent: slot table full");
                slotAccounts[ns] = sa[j].account;
                slots[ns++] = sa[j].slot;
                gas += sa[j].isWrite ? 2_100 : 2_000;
            }
        }
    }

    function _isCall(VmSafe.AccountAccessKind kind) private pure returns (bool) {
        return kind == VmSafe.AccountAccessKind.Call || kind == VmSafe.AccountAccessKind.DelegateCall
            || kind == VmSafe.AccountAccessKind.CallCode || kind == VmSafe.AccountAccessKind.StaticCall
            || kind == VmSafe.AccountAccessKind.Create;
    }

    function _rollBack(Slots memory s, uint256 held) private pure returns (uint256) {
        for (uint256 k; k < s.nPending; ++k) {
            uint256 idx = s.pendingIdx[k];
            if (s.pending[idx]) held = _restore(s, idx, held);
        }
        s.nPending = 0;
        return held;
    }

    /// @dev A slot's state gas moves from `from` to `to`; what it gives back counts as released.
    function _reheld(Slots memory s, uint256 held, uint256 from, uint256 to) private pure returns (uint256) {
        if (from > to) s.released += from - to;
        return held - from + to;
    }

    function _restore(Slots memory s, uint256 idx, uint256 held) private pure returns (uint256) {
        held = _reheld(s, held, _charge(s.original[idx], s.current[idx]), _charge(s.original[idx], s.committed[idx]));
        s.current[idx] = s.committed[idx];
        s.pending[idx] = false;
        if (s.committed[idx] == s.original[idx]) s.written[idx] = false;
        return held;
    }

    /// @dev Pessimal Osaka price of one SSTORE. The first write to a clean slot pays what a change
    ///      from a value it does not hold costs: 20,000 for a nonzero value (from empty), 2,900 for
    ///      zero (from a nonzero value), 2,900 for a never-empty slot. A later write pays what the
    ///      same write pays from an empty start, where the slot is clean again whenever it holds
    ///      zero: 20,000 to set a zero slot, 100 otherwise. A never-empty slot pays its measured
    ///      price on later writes (its start value is the measured one).
    function _pessimalPrice(
        Slots memory s,
        uint256 idx,
        VmSafe.StorageAccess memory a,
        bytes32 cur,
        address[] memory neAccount,
        bytes32[] memory neSlot
    ) private pure returns (uint256) {
        bool neverEmpty;
        for (uint256 k; k < neSlot.length; ++k) {
            if (neSlot[k] == a.slot && neAccount[k] == a.account) {
                require(s.original[idx] != bytes32(0), "reprice: a never-empty slot was empty");
                neverEmpty = true;
                break;
            }
        }
        s.neverEmpty[idx] = neverEmpty;
        bytes32 nv = a.newValue;
        if (!s.written[idx]) {
            s.written[idx] = true;
            return neverEmpty || nv == bytes32(0) ? 2_900 : 20_000;
        }
        if (nv == cur) return 100;
        if (neverEmpty) return cur == s.original[idx] ? 2_900 : 100;
        return cur == bytes32(0) ? 20_000 : 100;
    }

    /// @dev Notes one SSTORE for the nonzero-start price, before `_pessimalPrice` marks the slot
    ///      written. A clean slot holds the start value, so its write is a change from every start
    ///      value but the one it writes. A later write is a change from the start value only when
    ///      the value it replaces equals it.
    function _recordWrite(Slots memory s, uint256 idx, bytes32 cur, bytes32 nv, uint256 osakaPaid) private pure {
        ++s.writes[idx];
        s.paid[idx] += osakaPaid;
        if (nv != bytes32(0)) {
            s.storesNonzero[idx] = true;
            // From an empty start the slot is clean while it holds zero, so a clean write and a
            // later write that finds zero both change it when they store a nonzero value.
            if (!s.written[idx] || cur == bytes32(0)) ++s.emptyFirstChanges[idx];
        }
        if (!s.written[idx]) {
            ++s.cleanWrites[idx];
            s.recIdx[s.nRec] = idx;
            s.recVal[s.nRec] = nv;
            s.recClean[s.nRec++] = true;
        } else if (nv != cur && cur != bytes32(0)) {
            ++s.leaves[idx];
            s.recIdx[s.nRec] = idx;
            s.recVal[s.nRec++] = cur;
        }
    }

    /// @dev The most first changes slot `k`'s writes make from any nonzero start value c: every
    ///      clean write of a value other than c, and every later change that replaces a written c.
    ///      A start value the call never writes is left by every clean write and by nothing else.
    ///      From c the writes cost 100 each plus 2,800 per first change at Osaka prices and 10,000
    ///      per first change at Glamsterdam prices, with no state gas (the slot is not new).
    function _nonzeroStartMost(Slots memory s, uint256 k) private pure returns (uint256 most) {
        most = s.cleanWrites[k];
        if (s.leaves[k] == 0) return most;
        for (uint256 i; i < s.nRec; ++i) {
            if (s.recIdx[i] != k || s.recClean[i]) continue;
            bytes32 c = s.recVal[i];
            uint256 left;
            for (uint256 j; j < s.nRec; ++j) {
                if (s.recIdx[j] != k) continue;
                if (s.recClean[j] ? s.recVal[j] != c : s.recVal[j] == c) ++left;
            }
            if (left > most) most = left;
        }
    }

    /// @dev Glamsterdam price of slot `k`'s writes over its start values, less the measured price;
    ///      zero when no start costs more. Each write costs 100 and each first change 10,000 more.
    ///      Empty start (not for a never-empty slot, nor for a slot the call found empty, whose
    ///      measured run is that start): a first change at every write that stores a nonzero value
    ///      into a clean or zero slot, and 97,920 when any write stores a nonzero value (counted
    ///      even when a later clear refills it, the safe side). Nonzero start: `most` first changes
    ///      and no state gas. A slot the call found empty and leaves set holds 97,920 at the end
    ///      of the measured run, which a nonzero start does not: that is set against the start's
    ///      extra first changes, and the amount set off is counted in `s.credit`.
    function _glamsterdamRaise(Slots memory s, uint256 k, uint256 most) private pure returns (uint256 raise) {
        uint256 base = 100 * s.writes[k];
        uint256 measured = base + 10_000 * s.firstChanges[k];
        uint256 worst = base + 10_000 * most;
        if (!s.neverEmpty[k] && s.original[k] != bytes32(0)) {
            uint256 empty = base + 10_000 * s.emptyFirstChanges[k] + (s.storesNonzero[k] ? NEW_SLOT_STATE_GAS : 0);
            if (empty > worst) worst = empty;
        }
        if (worst <= measured) return 0;
        raise = worst - measured;
        if (s.original[k] == bytes32(0) && s.committed[k] != bytes32(0)) {
            uint256 offset = raise < NEW_SLOT_STATE_GAS ? raise : NEW_SLOT_STATE_GAS;
            s.credit += offset;
            raise -= offset;
        }
    }

    function _charge(bytes32 original, bytes32 value) private pure returns (uint256) {
        return original == bytes32(0) && value != bytes32(0) ? NEW_SLOT_STATE_GAS : 0;
    }

    function _slot(Slots memory s, VmSafe.StorageAccess memory a) private pure returns (uint256 idx) {
        for (uint256 k = s.n; k != 0; --k) {
            if (s.slot[k - 1] == a.slot && s.account[k - 1] == a.account) return k - 1;
        }
        require(s.n < s.account.length, "reprice: slot table full");
        idx = s.n++;
        s.account[idx] = a.account;
        s.slot[idx] = a.slot;
        s.original[idx] = a.previousValue;
        s.current[idx] = a.previousValue;
        s.committed[idx] = a.previousValue;
    }
}
