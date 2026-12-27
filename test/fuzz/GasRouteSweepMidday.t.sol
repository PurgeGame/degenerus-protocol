// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {console2} from "forge-std/console2.sol";
import {GasRouteSweep, GasBurnProxy} from "./helpers/GasRouteSweep.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {IVRFCoordinator} from "../../contracts/interfaces/IVRFCoordinator.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @notice Sweeps a mineRun call's gas and calibration across the window between admission refusal and
///         ample gas where a mid-day request would open, with the selection read of the coordinator's
///         subscription balance (a failed read only defers the request). Outcomes: a revert, a return
///         with no request and no credit charge, or the request exactly as with ample gas.
contract GasRouteSweepMiddayTest is DeployProtocol, GasRouteSweep {
    uint256 private constant BILLED_GAS = 300_000;
    uint256 private constant CHARGE_MULT = 2;
    uint256 private constant TIP_ALLOWANCE = 0.25 gwei;
    address internal constant IMPL = address(0xF005);
    uint256 internal constant READ_MIN = 50_000;
    uint256 internal constant REQUEST_MIN = 500_000;

    address internal donor;
    address internal outsider;
    uint32 internal mult;
    uint256 internal priorRequest;
    uint256 internal creditBefore;
    uint256 internal expectedCharge;
    bool internal finalMode;
    uint256 internal _preRequestDigest;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        donor = makeAddr("midday_donor");
        outsider = makeAddr("midday_outsider");
        vm.deal(donor, 1_000 ether);
        vm.deal(outsider, 1_000 ether);
        vm.deal(address(game), 5_000 ether);
        mockVRF.fundSubscription(1, 1_000 ether);
        _completeCurrentWork();
        vm.fee(1 gwei);
        vm.etch(IMPL, address(mockVRF).code);
    }

    function _completeCurrentWork() private {
        for (uint256 i; i < 500; ++i) {
            uint256 id = mockVRF.lastRequestId();
            if (id != 0) {
                (,, bool fulfilled) = mockVRF.pendingRequests(id);
                if (!fulfilled) mockVRF.fulfillRandomWords(id, 0xC0FFEE);
            }
            if (game.rngComplete() && !game.advanceDue() && !game.rngLocked()) return;
            game.mineRun{gas: 15_000_000}(0);
        }
        revert("fixture: engine did not reach idle");
    }

    function _charge() internal view returns (uint256) {
        uint256 fee = block.basefee < 0.01 gwei ? 0.01 gwei : block.basefee;
        return BILLED_GAS * (fee + TIP_ALLOWANCE) * CHARGE_MULT;
    }

    function _configure(uint256 needPct) internal {
        vm.etch(address(mockVRF), address(new GasBurnProxy(
            IMPL, READ_MIN * needPct / 100, REQUEST_MIN * needPct / 100,
            IVRFCoordinator.requestRandomWords.selector)).code);
    }

    /// @dev The request, its credit charge and nothing else: earlier passes' work is allowed to differ.
    function _digest() internal view returns (uint256) {
        return uint256(keccak256(abi.encode(
            game.middayRngCredits(donor), mockVRF.lastRequestId(),
            game.extsload_g2807007(bytes32(GameSlots.VRF_REQUEST_ID)),
            game.extsload_g2807007(bytes32(GameSlots.LOOTBOX_RNG_PACKED)), mockVRF.starvedCalls()
        )));
    }

    /// @dev The game's low storage slots (flags, request session, pending pools, lootbox packing), the donor's
    ///      credit and the coordinator's request count: everything a mineRun pass or a later one can change.
    function _world() internal view returns (uint256 h) {
        h = uint256(keccak256(abi.encode(game.middayRngCredits(donor), mockVRF.lastRequestId())));
        for (uint256 i; i < 24; ++i) h = uint256(keccak256(abi.encode(h, game.extsload_g2807007(bytes32(i)))));
    }

    function _preDigest() internal override returns (uint256) { return finalMode ? _world() : _digest(); }

    /// @dev In follow-up mode the first call opens the request itself only with plenty of gas.
    function _upperBound() internal view override returns (uint256) {
        if (!finalMode) return 0;
        uint256 ub = 4_000_000 * uint256(mult) / 10_000 + 10_000_000;
        return ub > 8_000_000_000 ? 8_000_000_000 : ub;
    }

    function _probe(uint256 gasAmount) internal override returns (ProbeResult memory r) {
        uint256 snap = vm.snapshotState();
        vm.prank(donor);
        (bool ok, bytes memory out) = address(game).call{gas: gasAmount}(abi.encodeWithSignature("mineRun(uint32)", mult));
        r.ok = ok;
        r.empty = !ok && out.length == 0;
        if (!ok && out.length >= 4) {
            bytes32 w;
            assembly ("memory-safe") { w := mload(add(out, 32)) }
            r.selector = bytes4(w);
        }
        r.digest = _digest();
        if (finalMode) {
            // A later ample-gas call must reach the same end state as one ample-gas run.
            r.aux = ok && r.digest == _preRequestDigest;
            vm.prank(donor);
            address(game).call{gas: 30_000_000}(abi.encodeWithSignature("mineRun(uint32)", uint32(10_000)));
            r.digest = _world();
        }
        bool requested = mockVRF.lastRequestId() > priorRequest;
        uint256 credit = game.middayRngCredits(donor);
        // The intended outcome: the request opened, charged exactly the credit charge (or nothing).
        r.canonical = requested && mockVRF.starvedCalls() == 0 && credit == creditBefore - expectedCharge;
        // Never a charge without a request, never a request with a different charge.
        // A violation is poisoned into the digest, so it can equal neither the untouched state nor the reference.
        if (ok && !requested && credit != creditBefore) r.digest = 0xBADBAD;
        if (ok && requested && creditBefore - credit != expectedCharge) r.digest = 0xBADBAD;
        vm.revertToStateAndDelete(snap);
    }

    function _multipliers() internal pure returns (uint32[8] memory) {
        return [uint32(2_500), 10_000, 15_000, 20_000, 40_000, 100_000, 1_000_000, type(uint32).max];
    }

    function _seed(uint256 s, uint256 mode) private {
        if (s == 0) {
            vm.prank(outsider);
            game.purchaseOrderFor{value: 0.5 ether}(
                0, 0, BoxOrderLib.boCustomFloor(0.5 ether), bytes32(0), MintPaymentKind.DirectEth, false);
            vm.prank(address(admin));
            game.creditMiddayRng(donor, _charge() * 3);
            expectedCharge = _charge();
        } else {
            vm.prank(outsider);
            game.purchaseOrderFor{value: 1.01 ether}(
                0, 400, BoxOrderLib.boCustomFloor(1 ether), bytes32(0), MintPaymentKind.DirectEth, false);
            expectedCharge = 0;
        }
        if (mode == 1) {
            // An earlier committed pass: the growth settlement stage runs, then the request is selected.
            vm.store(address(game), bytes32(0), bytes32(uint256(vm.load(address(game), bytes32(0))) | (uint256(1) << 251)));
        }
        priorRequest = mockVRF.lastRequestId();
        creditBefore = game.middayRngCredits(donor);
        _preRequestDigest = _digest();
        vm.prank(donor);
        assertEq(game.minerAction(), mode == 0 ? 17 : 18, "the request (17) or the settlement stage (18) is next");
    }

    function _scenario(uint256 s, uint256 mode, uint256 needPct, string memory label) private returns (uint256 failures, uint256 deferrals, uint256 bad) {
        uint256 base = vm.snapshotState();
        _seed(s, mode);
        for (uint256 mi; mi < 8; ++mi) {
            mult = _multipliers()[mi];
            _configure(needPct);
            Tally memory t = _sweep();
            console2.log(_tag(label, s == 0 ? "below+credit" : "above", 0, mult, mode == 0), _fmt(t));
            failures += t.failure; deferrals += t.noop; bad += _violations(t, mult);
        }
        vm.revertToStateAndDelete(base);
    }

    function _run(uint256 needPct, string memory label) internal returns (uint256 failures, uint256 deferrals, uint256 bad) {
        vm.fee(1 gwei);
        for (uint256 s; s < 2; ++s) {
            for (uint256 mode; mode < 2; ++mode) {
                (uint256 f, uint256 d, uint256 b) = _scenario(s, mode, needPct, label);
                failures += f; deferrals += d; bad += b;
            }
        }
    }

    function test_Sweep_midday_selection_read_free() public { _clean(0, "MIDDAY free"); }

    function test_Sweep_midday_selection_read_need_min_over_1p2() public { _clean(83, "MIDDAY need=min/1.2"); }

    function test_Sweep_midday_selection_read_need_min() public { _clean(100, "MIDDAY need=min"); }

    function _clean(uint256 needPct, string memory label) internal {
        (,, uint256 bad) = _run(needPct, label);
        assertEq(bad, 0, "no charge without the request, no different request, no vacuous configuration");
    }

    /// @notice Positive control. A failed selection read is a permitted deferral, so it can never show as a
    ///         failure; the control is that a coordinator costing ten times the read's minimum visibly raises
    ///         the number of deferred (no request, no charge) points above the free coordinator's.
    function test_Control_midday_selection_read_cost_above_minimum() public {
        (, uint256 free,) = _run(0, "midday-selection-read free (control base)");
        (uint256 failures, uint256 slow,) = _run(1000, "midday-selection-read CONTROL need=10*min");
        assertEq(failures, 0, "a failed selection read only defers");
        assertGt(slow, free, "the sweep sees the deferral when the premise fails");
    }

    /// @notice Reach proof: at ample gas the selection reads the subscription and the request opens, with the
    ///         credit charged, through the cost-bearing coordinator mock.
    function test_Reach_midday_selection_read() public {
        vm.fee(1 gwei);
        _seed(0, 0);
        _configure(100);
        vm.expectCall(address(mockVRF), abi.encodeWithSignature("getSubscription(uint256)", uint256(1)));
        vm.expectCall(address(mockVRF), abi.encodePacked(IVRFCoordinator.requestRandomWords.selector));
        vm.prank(donor);
        game.mineRun{gas: 20_000_000}(10_000);
        assertGt(mockVRF.lastRequestId(), priorRequest, "the request opened");
        assertEq(creditBefore - game.middayRngCredits(donor), expectedCharge, "the credit charge");
        uint256 g0 = gasleft();
        mockVRF.getSubscription(1);
        assertGe(g0 - gasleft(), READ_MIN - 5_000, "the coordinator mock spends its need");
    }

    // bounded:GameMiner._mineFlip:213 (the external worker call) and :214 (the module delegatecall): a mineRun
    // whose first pass (the growth settlement worker) commits and whose later pass (the mid-day request worker)
    // is dispatched. At every point: a revert, or the earlier pass kept and a failed later pass rolled back,
    // after which one more ample-gas call reaches the end state of a single ample-gas run, or the same
    // end state at once. auxSuccess counts the points where the request was deferred and the follow-up completed it.
    // A deferral can also be a break before the dispatch: the sweep does not show that a later worker was
    // dispatched, failed and rolled back.
    function _runDispatch(uint256 needPct, string memory label) internal returns (uint256 failures, uint256 aux) {
        vm.fee(1 gwei);
        finalMode = true;
        for (uint256 s; s < 2; ++s) {
            uint256 base = vm.snapshotState();
            _seed(s, 1);
            for (uint256 mi; mi < 8; ++mi) {
                mult = _multipliers()[mi];
                _configure(needPct);
                Tally memory t = _sweep();
                console2.log(_tag(label, s == 0 ? "below+credit" : "above", 0, mult, false), _fmt(t));
                failures += t.failure + t.noop + t.revertUnexpected; aux += t.auxSuccess;
            }
            vm.revertToStateAndDelete(base);
        }
    }

    function test_Sweep_miner_dispatch_worker_free() public {
        (uint256 f, uint256 a) = _runDispatch(0, "miner-dispatch free");
        assertEq(f, 0, "no failed later pass leaves a different end state");
        assertGt(a, 0, "later passes were deferred and completed by a follow-up call");
    }
    function test_Sweep_miner_dispatch_worker_need_min_over_1p2() public {
        (uint256 f,) = _runDispatch(83, "miner-dispatch need=min/1.2");
        assertEq(f, 0, "no failed later pass leaves a different end state");
    }
    function test_Sweep_miner_dispatch_worker_need_min() public {
        (uint256 f,) = _runDispatch(100, "miner-dispatch need=min");
        assertEq(f, 0, "no failed later pass leaves a different end state");
    }
}
