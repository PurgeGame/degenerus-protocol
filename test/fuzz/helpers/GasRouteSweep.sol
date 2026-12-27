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
/// @dev Limit: the burning mocks admit an entry with up to 3,000 gas less than their need, and accounts
///      the test touched before the probe are warm (2,500 gas cheaper to enter than cold). A need set to
///      a declared minimum therefore tests about that minimum less 5,500 gas.
abstract contract GasRouteSweep is Test {
    uint256 internal constant GRID_START = 20_000;
    uint256 internal constant GRID_CAP = 6_000_000_000;
    uint256 internal constant TOP_CAP = 8_000_000_000;

    struct ProbeResult {
        bool ok;
        bool empty; // reverted with no data (out of gas inside the call)
        bytes4 selector;
        uint256 digest;
        bool canonical;
        bool aux; // route-specific marker, counted when the point is a SUCCESS
    }

    struct Tally {
        uint256 points;
        uint256 revertProtocol; // the protocol's own gas refusals
        uint256 revertEmpty; // no data: out of gas
        uint256 revertOther; // any other revert the route accepts as a revert
        uint256 revertUnexpected; // any other revert the route does not accept
        uint256 success;
        uint256 noop;
        uint256 failure;
        uint256 edge; // lowest gas that reaches the reference outcome (0: none up to the grid cap)
        uint256 minNonRevert; // lowest probed gas that returned
        uint256 firstFailureGas;
        uint256 noopBelowEdge;
        uint256 noopAboveEdge;
        uint256 auxSuccess;
        uint256 maxEmptyGas; // highest gas at which a call reverted with no data
        uint256 transitions; // class changes between adjacent probes, each refined
    }

    /// @dev Run the route with `gasAmount` under a snapshot, restore, and report. Configuration set
    ///      before the sweep selects the multiplier, mode and allowance gap.
    function _probe(uint256 gasAmount) internal virtual returns (ProbeResult memory);

    /// @dev The digest of the untouched state.
    function _preDigest() internal virtual returns (uint256);

    /// @dev Routes whose success is judged after a follow-up call reach their ample region well above the edge
    ///      (the first call itself finishes everything only with plenty of gas): sweep geometrically up to this.
    function _upperBound() internal view virtual returns (uint256) { return 0; }

    /// @dev Ratio (basis points) of consecutive gas values of the schedule, and the half width and step of the
    ///      dense scan around every class transition and the edge.
    function _ratioBps() internal view virtual returns (uint256) { return 10_200; }
    function _denseHalfWidth() internal view virtual returns (uint256) { return 20_000; }
    function _denseStep() internal view virtual returns (uint256) { return 1_000; }

    /// @dev A revert other than the protocol's gas refusals or empty data that the route accepts as a revert
    ///      (a route whose dependency failure is propagated, not swallowed, accepts any).
    function _acceptRevert(bytes4) internal view virtual returns (bool) { return false; }

    /// @dev Highest gas at which an empty-data revert (out of gas inside the call) is acceptable. An empty revert
    ///      is still a revert (nothing commits); the default accepts any and the figure is reported
    ///      (`maxEmptyGas`) so a window where the call runs out of gas instead of being refused shows.
    function _emptyRevertCeiling() internal view virtual returns (uint256) { return type(uint256).max; }

    function _isProtocolRefusal(bytes4 sel) internal pure returns (bool) {
        return sel == MineFlipGas.InsufficientExecutionGas.selector || sel == MineFlipGas.WorkGasBound.selector
            || sel == MineFlipGas.EmptyRevert.selector;
    }

    /// @dev Vacuity and sanity guards for one configuration of a clean (non-control) sweep: no failure, no
    ///      unexpected revert, an edge reached (the all-revert u32-max multiplier excepted), and no
    ///      out-of-gas revert above the ceiling. Returns the number of violated guards.
    function _violations(Tally memory t, uint32 m) internal view returns (uint256 bad) {
        bad = t.failure + t.revertUnexpected;
        if (t.edge == 0 && m != type(uint32).max) ++bad;
        if (t.maxEmptyGas > _emptyRevertCeiling()) ++bad;
    }

    function _classify(ProbeResult memory p, uint256 pre, uint256 ref, bool hasRef) private view returns (uint256) {
        if (!p.ok) {
            if (p.empty) return 1;
            return 16 + uint256(uint32(p.selector));
        }
        if (hasRef && p.digest == ref) return p.canonical ? 2 : 3;
        if (p.digest == pre) return 4;
        return 5;
    }

    /// @dev Count one probe's outcome; returns its class (revert classes carry the selector).
    function _tallyProbe(Tally memory t, uint256 gasAmount, ProbeResult memory p, uint256 pre, uint256 ref, bool hasRef)
        private returns (uint256)
    {
        ++t.points;
        if (!p.ok) {
            if (p.empty) {
                ++t.revertEmpty;
                if (gasAmount > t.maxEmptyGas) t.maxEmptyGas = gasAmount;
            } else if (_isProtocolRefusal(p.selector)) {
                ++t.revertProtocol;
            } else if (_acceptRevert(p.selector)) {
                ++t.revertOther;
            } else {
                ++t.revertUnexpected;
            }
            return _classify(p, pre, ref, hasRef);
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
        return _classify(p, pre, ref, hasRef);
    }

    function _tally(Tally memory t, uint256 gasAmount, uint256 pre, uint256 ref, bool hasRef) private returns (uint256) {
        return _tallyProbe(t, gasAmount, _probe(gasAmount), pre, ref, hasRef);
    }

    /// @dev Geometric grid from the start: tallies the points that changed nothing and stops at the first
    ///      point that changed state. Returns the last unchanged gas and that first changed gas (0: none).
    function _findFirstChange(Tally memory t, uint256 pre) private returns (uint256 lo, uint256 firstChange) {
        for (uint256 g = GRID_START; g <= GRID_CAP; g = g * 3 / 2) {
            ProbeResult memory p = _probe(g);
            if (p.ok && p.digest != pre) return (lo, g);
            _tallyProbe(t, g, p, pre, 0, false);
            lo = g;
        }
    }

    /// @dev Smallest reference-equal gas in (lo, hi]; every probe is classified and counted.
    function _edgeBetween(Tally memory t, uint256 lo, uint256 hi, uint256 pre, uint256 ref) private returns (uint256) {
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            ProbeResult memory p = _probe(mid);
            _tallyProbe(t, mid, p, pre, ref, true);
            if (p.ok && p.digest == ref && p.canonical) hi = mid; else lo = mid;
        }
        return hi;
    }

    /// @dev Locate the class change inside (lo, hi) by bisection (counting every probe) and scan densely around it.
    function _refine(Tally memory t, uint256 lo, uint256 hi, uint256 loClass, uint256 pre, uint256 ref) private {
        ++t.transitions;
        while (hi - lo > _denseStep()) {
            uint256 mid = (lo + hi) / 2;
            uint256 c = _tally(t, mid, pre, ref, true);
            if (c == loClass) lo = mid; else hi = mid;
        }
        uint256 half = _denseHalfWidth();
        uint256 from = hi > half ? hi - half : 1;
        for (uint256 g = from; g <= hi + half; g += _denseStep()) _tally(t, g, pre, ref, true);
    }

    function _schedule(Tally memory t, uint256 pre, uint256 ref, uint256 top) private {
        uint256 ratio = _ratioBps();
        uint256 cap = 1;
        for (uint256 g = GRID_START; g <= top; g = g * ratio / 10_000 + 1) ++cap;
        uint256[] memory gs = new uint256[](cap);
        uint256[] memory cls = new uint256[](cap);
        uint256 n;
        for (uint256 g = GRID_START; g <= top; g = g * ratio / 10_000 + 1) {
            gs[n] = g;
            cls[n] = _tally(t, g, pre, ref, true);
            ++n;
        }
        for (uint256 i = 1; i < n; ++i) {
            if (cls[i] != cls[i - 1]) _refine(t, gs[i - 1], gs[i], cls[i - 1], pre, ref);
        }
        // The edge and the ample outcome get their own dense windows, as do the points of the first scan.
        uint256 edge = t.edge;
        uint256 half = _denseHalfWidth();
        for (uint256 g = edge > half ? edge - half : 1; g <= edge + 3 * half; g += _denseStep()) _tally(t, g, pre, ref, true);
        if (top != 0) _tally(t, top, pre, ref, true);
    }

    function _sweep() internal returns (Tally memory t) {
        uint256 pre = _preDigest();
        (uint256 lo, uint256 firstChange) = _findFirstChange(t, pre);
        if (firstChange == 0) return t; // nothing ever committed up to the cap: every point reverts or is a no-op
        // The first state change can be partial progress (a cursor moving): raise the ample gas until the
        // intended outcome appears.
        uint256 refGas = firstChange * 8;
        ProbeResult memory r = _probe(refGas);
        for (uint256 i; i < 6 && !(r.ok && r.canonical && r.digest != pre) && refGas < GRID_CAP; ++i) {
            refGas *= 8;
            r = _probe(refGas);
        }
        require(r.ok && r.canonical && r.digest != pre, "ample gas must produce the intended outcome");
        uint256 ref = r.digest;
        // The grid point that first changed state, then the smallest reference-equal gas below ample.
        _tally(t, firstChange, pre, ref, true);
        t.edge = _edgeBetween(t, lo, refGas, pre, ref);
        uint256 top = 3 * t.edge + 2_000_000;
        uint256 ub = _upperBound();
        if (ub > top) top = ub;
        if (top < refGas) top = refGas;
        if (top > TOP_CAP) top = TOP_CAP;
        _schedule(t, pre, ref, top);
        _tally(t, refGas, pre, ref, true);
    }

    function _u(uint256 v) private pure returns (string memory) { return vm.toString(v); }

    function _fmt(Tally memory t) internal pure returns (string memory) {
        string memory a = string.concat("edge=", _u(t.edge), " minNonRevert=", _u(t.minNonRevert), " points=", _u(t.points));
        string memory b = string.concat(" revertProtocol=", _u(t.revertProtocol), " revertEmpty=", _u(t.revertEmpty));
        string memory b2 = string.concat(" revertOther=", _u(t.revertOther), " revertUnexpected=", _u(t.revertUnexpected));
        string memory c = string.concat(" success=", _u(t.success), " noop=", _u(t.noop));
        string memory d = string.concat(" (below/above edge ", _u(t.noopBelowEdge), "/", _u(t.noopAboveEdge), ")");
        string memory e = string.concat(" transitions=", _u(t.transitions), " maxEmptyGas=", _u(t.maxEmptyGas));
        return string.concat(a, b, b2, c, d, e, " FAILURE=", _u(t.failure), " auxSuccess=", _u(t.auxSuccess));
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
