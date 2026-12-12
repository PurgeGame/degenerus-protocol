// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm, VmSafe} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";
import {GlamsterdamReprice} from "./GlamsterdamReprice.sol";
import {GasDeclarations} from "./GasDeclarations.sol";
import {GameSlots} from "./GameSlots.sol";

/// @notice The declared pessimal repricing of a suite's recorded call, run in its own contract so
///         the suite's storage, declarations and assertions stay as they are. The global
///         declarations of GasDeclarations apply to every quote; a quote's own declarations
///         (`PessimalRaise.declare`) apply to that quote only.
contract DeclaredRepricer is GasDeclarations {
    function quote(
        uint256 measured,
        VmSafe.AccountAccess[] memory acc,
        address to,
        PessimalRaise.Decl[] memory decls
    ) external returns (GlamsterdamReprice.Result memory r) {
        for (uint256 i; i < decls.length; ++i) {
            PessimalRaise.Decl memory d = decls[i];
            if (d.kind == PessimalRaise.EXISTS) _alwaysExists(d.account);
            else if (d.kind == PessimalRaise.WALLETS) _declareWallets(acc, d.account, uint256(d.slot) >> 128, uint128(uint256(d.slot)));
            else if (d.kind == PessimalRaise.RANGE) _declareRange(acc, d.account, uint256(d.slot) >> 128, uint128(uint256(d.slot)));
            else _declare(d.account, d.slot, d.kind);
        }
        r = _repriceDeclared(measured, acc, to);
        _logRaised(r);
        _clearDeclarations();
        _clearExisting();
    }

    /// @dev Declares B the slots first..first + count - 1 of `host` that the records write
    ///      (PessimalRaise.declareRange).
    function _declareRange(VmSafe.AccountAccess[] memory acc, address host, uint256 first, uint256 count) private {
        for (uint256 i; i < acc.length; ++i) {
            VmSafe.StorageAccess[] memory sa = acc[i].storageAccesses;
            for (uint256 j; j < sa.length; ++j) {
                if (!sa[j].isWrite || sa[j].account != host) continue;
                uint256 slot = uint256(sa[j].slot);
                if (slot >= first && slot - first < count) _declare(host, sa[j].slot, PessimalRaise.B);
            }
        }
    }

    /// @dev Declares B the balance words and wallet elements of ids lo..hi that the records write
    ///      on `host` (PessimalRaise.declareWallets).
    function _declareWallets(VmSafe.AccountAccess[] memory acc, address host, uint256 lo, uint256 hi) private {
        bytes32[] memory balance = new bytes32[](hi - lo + 1);
        for (uint256 id = lo; id <= hi; ++id) balance[id - lo] = _balancesSlot(uint32(id));
        uint256 elements = uint256(_arrayData(bytes32(GameSlots.WALLETS)));
        for (uint256 i; i < acc.length; ++i) {
            VmSafe.StorageAccess[] memory sa = acc[i].storageAccesses;
            for (uint256 j; j < sa.length; ++j) {
                if (!sa[j].isWrite || sa[j].account != host) continue;
                uint256 slot = uint256(sa[j].slot);
                if (slot >= elements + lo && slot <= elements + hi) {
                    _declare(host, sa[j].slot, PessimalRaise.B);
                    continue;
                }
                for (uint256 k; k < balance.length; ++k) {
                    if (balance[k] != sa[j].slot) continue;
                    _declare(host, sa[j].slot, PessimalRaise.B);
                    break;
                }
            }
        }
    }
}

/// @notice The pessimal figures of units the suites compose from their own measured figures: a
///         unit's raise is the declared pessimal raise of its records (or a composition of raises
///         when the unit is a difference of calls), and its pessimal figures are its measured
///         figures plus that raise. `check` holds them to the unit's bound.
/// @dev Declarations live in the calling test contract's storage at a fixed hashed slot, so a
///      declaration made before a state snapshot survives the snapshot's revert like any other
///      fixture state, and one made after a snapshot is gone once the state reverts to it: declare
///      before the snapshot the measurement reverts to, or after its last revert. Every quote logs
///      how many declarations it applied (`pessimal_declarations`). `clear` ends the list.
library PessimalRaise {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    /// @dev Declaration kinds: as GasDeclarations (A genesis sticky, B unit precondition, F first
    ///      write only), and EXISTS for a codeless account that exists whenever the unit runs.
    uint8 internal constant A = 1;
    uint8 internal constant B = 2;
    uint8 internal constant F = 3;
    uint8 internal constant EXISTS = 4;
    /// @dev A range of registered wallet ids (declareWallets).
    uint8 internal constant WALLETS = 5;
    /// @dev A range of contiguous slots (declareRange).
    uint8 internal constant RANGE = 6;

    struct Decl {
        address account;
        bytes32 slot;
        uint8 kind;
    }

    /// @dev Raise of each declared pessimal figure over the measured figure of the same records.
    struct Raise {
        uint256 osaka;
        uint256 steady;
        uint256 first;
        uint256 credit;
    }

    bytes32 private constant DECLS_SLOT = keccak256("degenerus.test.pessimal-raise.declarations");

    function _list() private pure returns (Decl[] storage list) {
        bytes32 slot = DECLS_SLOT;
        assembly ("memory-safe") { list.slot := slot }
    }

    /// @dev Declares `slot` of `account` for every later quote until `clear`. Each call site states,
    ///      from the contract code, why the slot is not empty when the unit writes it.
    ///      A declaration made after a state snapshot is dropped when the state reverts to it.
    function declare(address account, bytes32 slot, uint8 kind) internal {
        _list().push(Decl(account, slot, kind));
    }

    /// @dev Declares a codeless account that exists whenever the unit runs.
    function exists(address account) internal {
        _list().push(Decl(account, bytes32(0), EXISTS));
    }

    /// @dev B for a unit that credits registered wallet `id` of the Game-layout `host` (a bucket
    ///      holder, a ticket owner, a drawn winner: every such id comes from _registerWallet):
    ///      - its balancesPacked word holds the 1-wei claimable sentinel stored at registration
    ///        (_registerWallet), which every debit keeps (_claimWinningsInternal,
    ///        _settleShortfallNoPool, _resolveBuy, _autoRepayLoan; _debitLender and the final
    ///        sweep touch only the sink wallets 1..3);
    ///      - its wallets element holds its address in the low 160 bits, which every element
    ///        writer keeps (_addHalfPasses, _takeHalfPasses, seizeLoan).
    function declareWallet(address host, uint32 id) internal {
        declare(host, mapSlot(id, GameSlots.BALANCES_PACKED), B);
        declare(host, bytes32(uint256(arrayData(GameSlots.WALLETS)) + id), B);
    }

    /// @dev declareWallet for every registered id lo..hi whose balance word or wallet element the
    ///      quoted records write (the drawn winners of a leg, read from the records).
    function declareWallets(address host, uint32 lo, uint32 hi) internal {
        _list().push(Decl(host, bytes32((uint256(lo) << 128) | hi), WALLETS));
    }

    /// @dev B for the slots first..first + count - 1 of `account` (the elements of a fixed-size
    ///      array), as one declaration: the quote declares each slot of the range the records write.
    function declareRange(address account, uint256 first, uint256 count) internal {
        require(first >> 128 == 0 && count >> 128 == 0, "range out of encoding");
        _list().push(Decl(account, bytes32((first << 128) | count), RANGE));
    }

    function clear() internal {
        Decl[] storage list = _list();
        while (list.length != 0) list.pop();
    }

    function mapSlot(uint256 key, uint256 slot) internal pure returns (bytes32) {
        return keccak256(abi.encode(key, slot));
    }

    function arrayData(uint256 slot) internal pure returns (bytes32) {
        return keccak256(abi.encode(slot));
    }

    /// @dev The repricer at a fixed address, so its use leaves the test contract's nonce (and the
    ///      addresses of contracts it creates later) as they are.
    function _repricer() private returns (DeclaredRepricer q) {
        q = DeclaredRepricer(address(uint160(uint256(keccak256("pessimal survey repricer")))));
        if (address(q).code.length == 0) VM.etch(address(q), VM.getDeployedCode("PessimalRaise.sol:DeclaredRepricer"));
    }

    /// @dev The declared pessimal repricing of the records `acc` of a call measured at `measured`.
    function quote(uint256 measured, VmSafe.AccountAccess[] memory acc, address to)
        internal
        returns (GlamsterdamReprice.Result memory)
    {
        Decl[] memory decls = _list();
        console2.log("pessimal_declarations:", decls.length);
        return _repricer().quote(measured, acc, to, decls);
    }

    /// @dev The raise of the records `acc` of a call measured at `measured`, frame target `to`.
    function raise(uint256 measured, VmSafe.AccountAccess[] memory acc, address to)
        internal
        returns (Raise memory w)
    {
        GlamsterdamReprice.Result memory s = quote(measured, acc, to);
        uint256 total = s.glamsterdamExec + s.stateGas;
        w.osaka = s.osakaPessimal > s.osakaExec ? s.osakaPessimal - s.osakaExec : 0;
        w.steady = s.steadyGlamsterdamPessimal > total ? s.steadyGlamsterdamPessimal - total : 0;
        w.first = s.glamsterdamPessimal > total ? s.glamsterdamPessimal - total : 0;
        w.credit = s.releasedCredit;
    }

    /// @dev Writes the declared pessimal figures of the same records into `r`'s pessimal fields.
    function declared(GlamsterdamReprice.Result memory r, uint256 measured, VmSafe.AccountAccess[] memory acc, address to)
        internal
    {
        Raise memory w = raise(measured, acc, to);
        uint256 total = r.glamsterdamExec + r.stateGas;
        r.osakaPessimal = r.osakaExec + w.osaka;
        r.steadyGlamsterdamPessimal = total + w.steady;
        r.glamsterdamPessimal = total + w.first;
        r.releasedCredit = w.credit;
    }

    /// @dev The raise held in `r` after `declared`.
    function held(GlamsterdamReprice.Result memory r) internal pure returns (Raise memory w) {
        uint256 total = r.glamsterdamExec + r.stateGas;
        w.osaka = r.osakaPessimal > r.osakaExec ? r.osakaPessimal - r.osakaExec : 0;
        w.steady = r.steadyGlamsterdamPessimal > total ? r.steadyGlamsterdamPessimal - total : 0;
        w.first = r.glamsterdamPessimal > total ? r.glamsterdamPessimal - total : 0;
        w.credit = r.releasedCredit;
    }

    /// @dev The raise of a unit taken as the difference of two records (`a` less `b`, its prefix
    ///      or the same call refused before the unit). A subtracted raise larger than the whole
    ///      one would hide part of the unit's raise, so it fails instead of flooring at zero.
    function minus(Raise memory a, Raise memory b) internal pure returns (Raise memory w) {
        if (a.osaka < b.osaka || a.steady < b.steady || a.first < b.first) {
            revert("subtracted raise exceeds the whole call's");
        }
        w.osaka = a.osaka - b.osaka;
        w.steady = a.steady - b.steady;
        w.first = a.first - b.first;
        w.credit = a.credit > b.credit ? a.credit - b.credit : 0;
    }

    /// @dev The larger raise of two units, figure by figure.
    function max(Raise memory a, Raise memory b) internal pure returns (Raise memory w) {
        w.osaka = a.osaka > b.osaka ? a.osaka : b.osaka;
        w.steady = a.steady > b.steady ? a.steady : b.steady;
        w.first = a.first > b.first ? a.first : b.first;
        w.credit = a.credit > b.credit ? a.credit : b.credit;
    }

    /// @dev The raise of a unit composed of two others.
    function plus(Raise memory a, Raise memory b) internal pure returns (Raise memory w) {
        w.osaka = a.osaka + b.osaka;
        w.steady = a.steady + b.steady;
        w.first = a.first + b.first;
        w.credit = a.credit + b.credit;
    }

    /// @dev One word per raise (osaka, steady, first; 80 bits each), for suites short of stack.
    function pack(Raise memory a) internal pure returns (uint256) {
        return (a.osaka << 160) | (a.steady << 80) | a.first;
    }

    function unpack(uint256 x) internal pure returns (Raise memory w) {
        w.osaka = x >> 160;
        w.steady = (x >> 80) & type(uint80).max;
        w.first = x & type(uint80).max;
    }

    /// @dev A unit's raise spread over `n` equal parts (per entry, per bet).
    function per(Raise memory a, uint256 n) internal pure returns (Raise memory w) {
        w.osaka = (a.osaka + n - 1) / n;
        w.steady = (a.steady + n - 1) / n;
        w.first = (a.first + n - 1) / n;
        w.credit = (a.credit + n - 1) / n;
    }

    /// @dev Logs one line per figure of a unit: its measured Osaka and Glamsterdam figures, the
    ///      pessimal figures (figure plus raise) and the bound.
    function report(
        string memory label,
        string memory boundName,
        uint256 bound,
        uint256 osaka,
        uint256 glamsterdam,
        Raise memory w
    ) internal pure {
        console2.log("pessimal_unit:", label);
        console2.log("  pessimal_bound:", boundName, bound);
        console2.log("  pessimal_osaka:", osaka);
        console2.log("  pessimal_osaka_pessimal:", osaka + w.osaka);
        console2.log("  pessimal_glamsterdam:", glamsterdam);
        console2.log("  pessimal_steady:", glamsterdam + w.steady);
        console2.log("  pessimal_first_write:", glamsterdam + w.first);
        console2.log("  pessimal_released_credit:", w.credit);
    }

    /// @dev The unit's pessimal figures fit the bound it is admitted against: Osaka, and the
    ///      Glamsterdam total both in the steady state and on a first write of the game.
    function check(
        string memory label,
        string memory boundName,
        uint256 bound,
        uint256 osaka,
        uint256 glamsterdam,
        Raise memory w
    ) internal pure {
        report(label, boundName, bound, osaka, glamsterdam, w);
        VM.assertLe(osaka + w.osaka, bound, "pessimal Osaka figure exceeds the bound");
        VM.assertLe(glamsterdam + w.steady, bound, "steady pessimal Glamsterdam figure exceeds the bound");
        VM.assertLe(glamsterdam + w.first, bound, "first-write pessimal Glamsterdam figure exceeds the bound");
    }

    /// @dev As `check`, with the first-write Glamsterdam figure held to its own bound.
    function checkSteady(
        string memory label,
        string memory boundName,
        uint256 bound,
        uint256 firstWriteBound,
        uint256 osaka,
        uint256 glamsterdam,
        Raise memory w
    ) internal pure {
        report(label, boundName, bound, osaka, glamsterdam, w);
        console2.log("  pessimal_first_write_bound:", firstWriteBound);
        VM.assertLe(osaka + w.osaka, bound, "pessimal Osaka figure exceeds the bound");
        VM.assertLe(glamsterdam + w.steady, bound, "steady pessimal Glamsterdam figure exceeds the bound");
        VM.assertLe(glamsterdam + w.first, firstWriteBound, "first-write pessimal Glamsterdam figure exceeds its bound");
    }
}
