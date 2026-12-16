// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {MineFlipGas} from "../../../contracts/libraries/MineFlipGas.sol";

/// @dev A dependency that works normally but needs `readNeed` (reads) or `xferNeed` (the selected
///      transfer) execution gas: it fails ("starved") when entered with less, and otherwise spends
///      that much before answering from `impl`. A zero need makes it free. State lives at the proxy.
contract GasBurnProxy {
    address immutable impl;
    uint256 immutable readNeed;
    uint256 immutable xferNeed;
    bytes4 immutable xferSel;

    constructor(address impl_, uint256 readNeed_, uint256 xferNeed_, bytes4 xferSel_) {
        impl = impl_; readNeed = readNeed_; xferNeed = xferNeed_; xferSel = xferSel_;
    }

    /// @dev The call's TOTAL execution (its own state work included) is `need`: the answer is computed first,
    ///      then the rest of the need is burned. Entered with less than the need it fails ("starved").
    fallback() external payable {
        uint256 n = msg.sig == xferSel ? xferNeed : readNeed;
        uint256 s = gasleft();
        if (n != 0) require(s + 3_000 >= n, "starved");
        (bool ok, bytes memory result) = impl.delegatecall(msg.data);
        if (!ok) assembly ("memory-safe") { revert(add(result, 32), mload(result)) }
        if (n > 3_000) while (s - gasleft() < n - 3_000) {}
        assembly ("memory-safe") { return(add(result, 32), mload(result)) }
    }
}

/// @title GasRouteSweep -- gas x multiplier sweep driver.
/// @notice A caller's gas and calibration may only move chunk boundaries or make a call revert, never
///         commit a swallowed-failure policy (skip, fallback, zero-read, expire). The driver finds the
///         admission edge of one configuration and probes below, around and above it. Each probe runs
///         the route once with a chosen gas under a state snapshot and reports whether it reverted and a
///         digest of the observable outcome. A probe that returned is SUCCESS when its digest equals the
///         ample-gas reference, NOOP when it equals the untouched state, FAILURE otherwise.
abstract contract GasRouteSweep is Test {
    uint256 internal constant GRID_START = 20_000;
    uint256 internal constant GRID_CAP = 6_000_000_000;

    struct ProbeResult {
        bool ok;
        bytes4 selector;
        uint256 digest;
        bool canonical;
        bool aux; // route-specific marker, counted when the point is a SUCCESS
    }

    struct Tally {
        uint256 points;
        uint256 revertProtocol;
        uint256 revertOther;
        uint256 success;
        uint256 noop;
        uint256 failure;
        uint256 edge; // lowest gas that reaches the reference outcome (0: none up to the grid cap)
        uint256 minNonRevert; // lowest probed gas that returned
        uint256 firstFailureGas;
        uint256 noopBelowEdge;
        uint256 noopAboveEdge;
        uint256 auxSuccess;
    }

    /// @dev Run the route with `gasAmount` under a snapshot, restore, and report. Configuration set
    ///      before the sweep selects the multiplier, mode and allowance gap.
    function _probe(uint256 gasAmount) internal virtual returns (ProbeResult memory);

    /// @dev The digest of the untouched state.
    function _preDigest() internal virtual returns (uint256);

    /// @dev Routes whose success is judged after a follow-up call reach their ample region well above the edge
    ///      (the first call itself finishes everything only with plenty of gas): sweep geometrically up to this.
    function _upperBound() internal view virtual returns (uint256) { return 0; }

    function _isProtocolRefusal(bytes4 sel) internal pure returns (bool) {
        return sel == MineFlipGas.InsufficientExecutionGas.selector || sel == MineFlipGas.WorkGasBound.selector
            || sel == MineFlipGas.EmptyRevert.selector;
    }

    function _tally(Tally memory t, uint256 gasAmount, uint256 pre, uint256 ref, bool hasRef) private {
        ProbeResult memory p = _probe(gasAmount);
        ++t.points;
        if (!p.ok) {
            if (_isProtocolRefusal(p.selector)) ++t.revertProtocol;
            else ++t.revertOther;
            return;
        }
        if (t.minNonRevert == 0 || gasAmount < t.minNonRevert) t.minNonRevert = gasAmount;
        if (hasRef && p.digest == ref) {
            if (p.canonical) { ++t.success; if (p.aux) ++t.auxSuccess; }
            else if (t.failure++ == 0) t.firstFailureGas = gasAmount;
        } else if (p.digest == pre) {
            ++t.noop;
            if (hasRef && t.edge != 0 && gasAmount >= t.edge) ++t.noopAboveEdge;
            else ++t.noopBelowEdge;
        } else {
            if (t.failure++ == 0) t.firstFailureGas = gasAmount;
        }
    }

    /// @dev Geometric grid from the start: tallies the points that changed nothing and stops at the first
    ///      point that changed state. Returns the last unchanged gas and that first changed gas (0: none).
    function _findFirstChange(Tally memory t, uint256 pre) private returns (uint256 lo, uint256 firstChange) {
        for (uint256 g = GRID_START; g <= GRID_CAP; g = g * 3 / 2) {
            ProbeResult memory p = _probe(g);
            if (p.ok && p.digest != pre) return (lo, g);
            ++t.points;
            if (!p.ok) {
                if (_isProtocolRefusal(p.selector)) ++t.revertProtocol;
                else ++t.revertOther;
            } else {
                ++t.noop; ++t.noopBelowEdge;
                if (t.minNonRevert == 0) t.minNonRevert = g;
            }
            lo = g;
        }
    }

    function _edgeBetween(uint256 lo, uint256 hi, uint256 ref) private returns (uint256) {
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            ProbeResult memory p = _probe(mid);
            if (p.ok && p.digest == ref) hi = mid; else lo = mid;
        }
        return hi;
    }

    function _around(Tally memory t, uint256 pre, uint256 ref, uint256 edge) private {
        for (uint256 g = edge > 30_000 ? edge - 30_000 : 1; g <= edge + 60_000; g += 1_000) _tally(t, g, pre, ref, true);
        uint256 step = edge / 40 > 20_000 ? edge / 40 : 20_000;
        for (uint256 g = edge + 60_000 + step; g <= 3 * edge + 2_000_000; g += step) _tally(t, g, pre, ref, true);
        uint256 top = _upperBound();
        for (uint256 g = 3 * edge + 2_000_000; g < top; g = g * 115 / 100) _tally(t, g, pre, ref, true);
        if (top != 0) _tally(t, top, pre, ref, true);
        uint256[8] memory pct = [uint256(2), 5, 10, 25, 50, 75, 90, 97];
        for (uint256 i; i < pct.length; ++i) _tally(t, edge * pct[i] / 100, pre, ref, true);
    }

    function _sweep() internal returns (Tally memory t) {
        uint256 pre = _preDigest();
        (uint256 lo, uint256 firstChange) = _findFirstChange(t, pre);
        if (firstChange == 0) return t; // nothing ever committed up to the cap: every point reverts or is a no-op
        ProbeResult memory r = _probe(firstChange * 8);
        require(r.ok && r.canonical && r.digest != pre, "ample gas must produce the intended outcome");
        uint256 ref = r.digest;
        // The grid point that first changed state, then the smallest reference-equal gas below ample.
        _tally(t, firstChange, pre, ref, true);
        t.edge = _edgeBetween(lo, firstChange * 8, ref);
        _around(t, pre, ref, t.edge);
        _tally(t, firstChange * 8, pre, ref, true);
    }

    function _u(uint256 v) private pure returns (string memory) { return vm.toString(v); }

    function _fmt(Tally memory t) internal pure returns (string memory) {
        string memory a = string.concat("edge=", _u(t.edge), " minNonRevert=", _u(t.minNonRevert), " points=", _u(t.points));
        string memory b = string.concat(" revertProtocol=", _u(t.revertProtocol), " revertOther=", _u(t.revertOther));
        string memory c = string.concat(" success=", _u(t.success), " noop=", _u(t.noop));
        string memory d = string.concat(" (below/above edge ", _u(t.noopBelowEdge), "/", _u(t.noopAboveEdge), ")");
        return string.concat(a, b, c, d, " FAILURE=", _u(t.failure), " auxSuccess=", _u(t.auxSuccess));
    }

    function _tag(string memory label, string memory scenario, uint256 gapWei, uint32 m, bool firstUnit)
        internal pure returns (string memory)
    {
        string memory a = string.concat(label, " scenario=", scenario, " gap=", _u(gapWei));
        return string.concat(a, " mult=", _u(m), firstUnit ? " first-unit " : " continuation ");
    }
}

/// @dev As GasBurnProxy with up to three selectors costing `xferNeed` (the others cost `readNeed`).
contract GasBurnProxyMulti {
    address immutable impl;
    uint256 immutable readNeed;
    uint256 immutable xferNeed;
    bytes4 immutable selA;
    bytes4 immutable selB;
    bytes4 immutable selC;

    constructor(address impl_, uint256 readNeed_, uint256 xferNeed_, bytes4 a, bytes4 b, bytes4 c) {
        impl = impl_; readNeed = readNeed_; xferNeed = xferNeed_; selA = a; selB = b; selC = c;
    }

    fallback() external payable {
        bytes4 sig = msg.sig;
        uint256 n = (sig == selA || sig == selB || sig == selC) ? xferNeed : readNeed;
        uint256 s = gasleft();
        if (n != 0) require(s + 3_000 >= n, "starved");
        (bool ok, bytes memory result) = impl.delegatecall(msg.data);
        if (!ok) assembly ("memory-safe") { revert(add(result, 32), mload(result)) }
        if (n > 3_000) while (s - gasleft() < n - 3_000) {}
        assembly ("memory-safe") { return(add(result, 32), mload(result)) }
    }
}

/// @dev An ETH recipient that spends `need` gas in total before accepting, and fails when entered with less.
contract GasBurnReceiver {
    uint256 immutable need;
    constructor(uint256 need_) { need = need_; }
    receive() external payable {
        uint256 n = need;
        if (n == 0) return;
        uint256 s = gasleft();
        require(s + 3_000 >= n, "starved");
        while (s - gasleft() < n - 3_000) {}
    }
}
