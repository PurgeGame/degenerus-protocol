// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {ForkGlamsterdamBudgetsBase} from "./ForkGlamsterdamBudgets.t.sol";
import {ForkPins} from "./ForkPins.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MineFlipGas} from "../../contracts/libraries/MineFlipGas.sol";
import {IVRFCoordinator, VRFRandomWordsRequest} from "../../contracts/interfaces/IVRFCoordinator.sol";

interface ICoordinatorEntry {
    function createSubscription() external returns (uint256 subId);
    function fundSubscriptionWithNative(uint256 subId) external payable;
    function cancelSubscription(uint256 subId, address to) external;
}

/// @title ForkDependencyEntryGas -- the least gas each dependency callee must START with, against the
///        pinned mainnet contracts, beside the minimum its BoundedCall site admits it with.
/// @notice ForkGlamsterdamBudgets prices the gas a cold call USES. A callee that forwards gas onward
///         (the stETH proxy chain, the coordinator's native refund, a protocol frame making its own
///         bounded calls) keeps 1/64 of each nested frame and its own admission tails, so the gas it
///         must start with can exceed the gas it uses. BoundedCall guarantees an admitted callee at
///         least its declared minimum, never more, so the failure policy behind a site is out of the
///         caller's reach only if the least starting gas is at or below that minimum.
///
///         Each row binary-searches the smallest CALL gas operand with which the call succeeds, every
///         probe an isolated cold transaction (FOUNDRY_ISOLATE=true; the search runs before any
///         state-diff recording, which pre-warms the rest of the test). The row then takes the
///         Osaka cold usage and the Glamsterdam total from ForkGlamsterdamBudgetsBase._probe, and
///         estimates the Glamsterdam starting gas as the Osaka starting gas plus the repricing
///         delta raised by 5% for the 1/64 kept across up to three nested frames.
///         Enforced: the call fails one gas below its least starting gas and succeeds at it; the
///         least starting gas (Osaka) is at or below the minimum; and so is the Glamsterdam estimate.
abstract contract ForkDependencyEntryGasBase is ForkGlamsterdamBudgetsBase {
    /// @dev A value CALL gives the callee its operand plus this stipend; BoundedCall subtracts it
    ///      first, so the callee's total starting gas is what the minimum is compared with.
    uint256 internal constant STIPEND = 2_300;

    struct EntryRow {
        uint256 leastStart;
        uint256 glamStart;
        uint256 osakaUsed;
        uint256 glamTotal;
    }

    function probeAt(Probe memory p, uint256 gasOperand) external returns (bool ok) {
        require(msg.sender == address(this), "probe self-call");
        vm.prank(p.sender);
        (ok,) = p.target.call{gas: gasOperand, value: p.value}(p.data);
    }

    /// @dev Smallest operand in (0, hi] with which the cold call succeeds. Every probe is its own
    ///      isolated transaction and every probe's state is rolled back.
    function _leastOperand(Probe memory p, uint256 hi) internal returns (uint256) {
        uint256 snap = vm.snapshotState();
        bool okHi = this.probeAt(p, hi);
        vm.revertToState(snap);
        require(okHi, "entry: call fails even at the search ceiling");
        uint256 lo;
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            snap = vm.snapshotState();
            bool ok = this.probeAt(p, mid);
            vm.revertToState(snap);
            if (ok) hi = mid;
            else lo = mid;
        }
        // Boundary re-check: fails one gas lower, succeeds at the boundary.
        snap = vm.snapshotState();
        bool below = this.probeAt(p, hi - 1);
        vm.revertToState(snap);
        snap = vm.snapshotState();
        bool at = this.probeAt(p, hi);
        vm.revertToState(snap);
        assertFalse(below, "entry: succeeds one gas below the searched boundary");
        assertTrue(at, "entry: fails at the searched boundary");
        return hi;
    }

    /// @dev The full row for an external dependency call.
    function _entry(string memory name, uint256 minimum, Probe memory p) internal returns (EntryRow memory e) {
        uint256 operand = _leastOperand(p, minimum * 4);
        e.leastStart = operand + (p.value != 0 ? STIPEND : 0);
        Row memory r = _probe(p, false);
        e.osakaUsed = r.osaka;
        e.glamTotal = r.total;
        uint256 delta = r.total > r.osaka ? r.total - r.osaka : 0;
        e.glamStart = e.leastStart + delta + delta / 20;
        _logEntry(name, minimum, e);
        assertTrue(r.ok, string.concat(name, ": replay failed"));
        assertLe(e.leastStart, minimum, string.concat(name, ": least starting gas above the admitted minimum (Osaka)"));
        assertLe(e.glamStart, minimum, string.concat(name, ": least starting gas above the admitted minimum (Glamsterdam)"));
    }

    function _logEntry(string memory name, uint256 minimum, EntryRow memory e) internal {
        emit log_string(string.concat("ENTRY | ", name));
        emit log_named_uint("  admitted minimum", minimum);
        emit log_named_uint("  least starting gas (osaka, cold)", e.leastStart);
        emit log_named_uint("  osaka cold gas used", e.osakaUsed);
        emit log_named_uint("  start minus used (nested 1/64 and tails)", e.leastStart > e.osakaUsed ? e.leastStart - e.osakaUsed : 0);
        emit log_named_uint("  glamsterdam total used", e.glamTotal);
        emit log_named_uint("  least starting gas (glamsterdam estimate)", e.glamStart);
        emit log_named_uint("  margin osaka", minimum - e.leastStart);
        emit log_named_uint("  margin glamsterdam", minimum > e.glamStart ? minimum - e.glamStart : 0);
    }

    /// @dev A protocol frame's least starting gas, its context word built from the operand as its
    ///      caller builds it: the caller's child() allowance sits at most scale(2,000) below the
    ///      operand (CALL_RESERVE 12,000 versus the BoundedCall overhead 10,000), so this word's
    ///      floor is the largest a production caller can hand the frame.
    function frameProbeAt(address sender, address target, bytes memory head, uint32 multiplier, bool first,
        uint256 gasOperand) external returns (bool ok)
    {
        require(msg.sender == address(this), "probe self-call");
        MineFlipGas.Meter memory m;
        m.multiplierBps = multiplier;
        uint256 lag = MineFlipGas.scale(m, 2_000);
        uint256 allowance = gasOperand > lag ? gasOperand - lag : 0;
        bytes memory data = abi.encodePacked(head, MineFlipGas.budget(allowance, multiplier, first));
        vm.prank(sender);
        (ok,) = target.call{gas: gasOperand}(data);
    }

    function _leastFrameOperand(address sender, address target, bytes memory head, uint32 multiplier, bool first,
        uint256 hi) internal returns (uint256)
    {
        uint256 snap = vm.snapshotState();
        bool okHi = this.frameProbeAt(sender, target, head, multiplier, first, hi);
        vm.revertToState(snap);
        require(okHi, "frame: fails even at the search ceiling");
        uint256 lo;
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            snap = vm.snapshotState();
            bool ok = this.frameProbeAt(sender, target, head, multiplier, first, mid);
            vm.revertToState(snap);
            if (ok) hi = mid;
            else lo = mid;
        }
        snap = vm.snapshotState();
        bool below = this.frameProbeAt(sender, target, head, multiplier, first, hi - 1);
        vm.revertToState(snap);
        assertFalse(below, "frame: succeeds one gas below the searched boundary");
        return hi;
    }

    /// @dev The outer site admits max(minimum, scale(minimum)) and the callee starts with at least that.
    function _frame(string memory name, uint256 minimum, address sender, address target, bytes memory head,
        uint32 multiplier, bool first) internal returns (uint256 least)
    {
        MineFlipGas.Meter memory m;
        m.multiplierBps = multiplier;
        uint256 admitted = MineFlipGas.scale(m, minimum);
        if (admitted < minimum) admitted = minimum;
        least = _leastFrameOperand(sender, target, head, multiplier, first, admitted * 2);
        emit log_string(string.concat("FRAME | ", name));
        emit log_named_uint("  multiplier bps", multiplier);
        emit log_named_uint("  first unit", first ? 1 : 0);
        emit log_named_uint("  admitted starting gas", admitted);
        emit log_named_uint("  least starting gas (osaka, cold)", least);
        emit log_named_uint("  margin osaka", admitted > least ? admitted - least : 0);
        assertLe(least, admitted, string.concat(name, ": frame needs more than its site admits"));
    }

    function _nativeRequestData() internal view returns (bytes memory) {
        return abi.encodeWithSelector(
            IVRFCoordinator.requestRandomWords.selector,
            VRFRandomWordsRequest({
                keyHash: ContractAddresses.VRF_KEY_HASH,
                subId: admin.subscriptionId(),
                requestConfirmations: 6,
                callbackGasLimit: 300_000,
                numWords: 1,
                extraArgs: hex"92fd13380000000000000000000000000000000000000000000000000000000000000001"
            })
        );
    }
}

contract ForkDependencyEntryGasTest is ForkDependencyEntryGasBase {
    function setUp() public {
        require(vm.envOr("FOUNDRY_ISOLATE", false), "entry gas needs isolated cold calls");
        _baseSetUp();
        address donor = makeAddr("nativeDonor");
        vm.deal(donor, 1 ether);
        vm.prank(donor);
        admin.donateVrf{value: 1 ether}();
    }

    // ---------------------------------------------------------------- stETH views (EXTERNAL_READ_GAS 50k)

    function test_balanceOfGameZeroShares() public {
        _entry("stETH.balanceOf(Game), zero shares [_vrfYieldSurplus/_boundedStethBalance]", 50_000,
            _view(address(game), ForkPins.STETH, abi.encodeWithSignature("balanceOf(address)", address(game))));
    }

    function test_balanceOfGameHoldingShares() public {
        vm.prank(address(game));
        lido.submit{value: 1 ether}(address(0));
        _entry("stETH.balanceOf(Game), holding shares [_vrfYieldSurplus/_boundedStethBalance]", 50_000,
            _view(address(game), ForkPins.STETH, abi.encodeWithSignature("balanceOf(address)", address(game))));
    }

    function test_balanceOfSdgnrsUnmetered() public {
        vm.deal(address(sdgnrs), 1 ether);
        vm.prank(address(sdgnrs));
        lido.submit{value: 1 ether}(address(0));
        _entry("stETH.balanceOf(sDGNRS) [BoundedCall.stethBalanceOrZero, STETH_READ_MIN_GAS]", 100_000,
            _view(address(sdgnrs), ForkPins.STETH, abi.encodeWithSignature("balanceOf(address)", address(sdgnrs))));
    }

    function test_getSharesByPooledEth() public {
        _entry("stETH.getSharesByPooledEth [pullAfkingSteth]", 50_000,
            _view(address(game), ForkPins.STETH, abi.encodeWithSignature("getSharesByPooledEth(uint256)", 1 ether)));
    }

    function test_getPooledEthByShares() public {
        _entry("stETH.getPooledEthByShares [pullAfkingSteth]", 50_000,
            _view(address(game), ForkPins.STETH, abi.encodeWithSignature("getPooledEthByShares(uint256)", playerShares)));
    }

    function test_sharesOf() public {
        _entry("stETH.sharesOf(source) [pullAfkingSteth]", 50_000,
            _view(address(game), ForkPins.STETH, abi.encodeWithSignature("sharesOf(address)", player)));
    }

    function test_allowance() public {
        _entry("stETH.allowance(source, Game) [pullAfkingSteth]", 50_000,
            _view(address(game), ForkPins.STETH,
                abi.encodeWithSignature("allowance(address,address)", player, address(game))));
    }

    // ---------------------------------------------------------------- stETH writes

    function test_transferSharesFromIntoZeroShareGame() public {
        _entry("stETH.transferSharesFrom into a zero-share Game [pullAfkingSteth, 300k]", 300_000,
            _send(address(game), ForkPins.STETH, 0,
                abi.encodeWithSignature("transferSharesFrom(address,address,uint256)", player, address(game), pullShares)));
    }

    function test_submitFirstStake() public {
        _entry("stETH.submit{1 ether}, first stake [stakeExcessEth, 300k]", 300_000,
            _send(address(game), ForkPins.STETH, 1 ether, abi.encodeWithSignature("submit(address)", address(0))));
    }

    function test_submitLargeFirstStake() public {
        _entry("stETH.submit{1000 ether}, first stake [stakeExcessEth, 300k]", 300_000,
            _send(address(game), ForkPins.STETH, 1000 ether, abi.encodeWithSignature("submit(address)", address(0))));
    }

    // ---------------------------------------------------------------- VRF coordinator

    function test_getSubscription() public {
        _entry("VRF.getSubscription, one consumer [_vrfNativeBalance, 50k]", 50_000,
            _view(address(game), ForkPins.VRF_COORDINATOR, abi.encodeWithSignature("getSubscription(uint256)", subId)));
    }

    function test_requestFirst() public {
        _entry("VRF.requestRandomWords, native, first request [_boundedVrfRequest, 500k]", 500_000,
            _send(address(game), ForkPins.VRF_COORDINATOR, 0, _nativeRequestData()));
    }

    function test_requestSecondOutstanding() public {
        bytes memory data = _nativeRequestData();
        vm.prank(address(game));
        (bool ok,) = ForkPins.VRF_COORDINATOR.call(data);
        assertTrue(ok, "fixture: first request");
        _entry("VRF.requestRandomWords, native, second outstanding [_boundedVrfRequest, 500k]", 500_000,
            _send(address(game), ForkPins.VRF_COORDINATOR, 0, data));
    }

    function test_fundHeldBalance() public {
        _entry("VRF.fundSubscriptionWithNative, nonzero balance [_topUpVrfNative, 250k]", 250_000,
            _send(address(game), ForkPins.VRF_COORDINATOR, 0.5 ether,
                abi.encodeWithSelector(ICoordinatorEntry.fundSubscriptionWithNative.selector, subId)));
    }

    function test_fundZeroBalance() public {
        vm.prank(address(admin));
        uint256 fresh = ICoordinatorEntry(ForkPins.VRF_COORDINATOR).createSubscription();
        _entry("VRF.fundSubscriptionWithNative, zero balance [_topUpVrfNative, 250k]", 250_000,
            _send(address(game), ForkPins.VRF_COORDINATOR, 0.5 ether,
                abi.encodeWithSelector(ICoordinatorEntry.fundSubscriptionWithNative.selector, fresh)));
    }

    function test_cancelSubscription() public {
        _entry("VRF.cancelSubscription, native refund to Vault [Admin.shutdownVrf, 450k]", 450_000,
            _send(address(admin), ForkPins.VRF_COORDINATOR, 0,
                abi.encodeWithSelector(ICoordinatorEntry.cancelSubscription.selector, subId, ContractAddresses.VAULT)));
    }

    // ---------------------------------------------------------------- protocol frames (1M sites)

    function _shutdown(uint32 multiplier, bool first) internal {
        _frame("Admin.shutdownVrf frame [GameOver._shutdownVrf, 1M]", 1_000_000, address(game), address(admin),
            abi.encodeWithSignature("shutdownVrf()"), multiplier, first);
    }

    function test_shutdownFrameContinuationLowCalibration() public { _shutdown(2_500, false); }
    function test_shutdownFrameContinuationDefault() public { _shutdown(10_000, false); }
    function test_shutdownFrameContinuationHighCalibration() public { _shutdown(40_000, false); }
    function test_shutdownFrameFirstUnit() public { _shutdown(10_000, true); }
}

/// @dev The AFKing pull frame: a settled day, a seat, a wallet ID, a subscription and a finite allowance.
contract ForkDependencyEntryGasAfkingTest is ForkDependencyEntryGasBase {
    uint32 private subscriberId;

    function setUp() public {
        require(vm.envOr("FOUNDRY_ISOLATE", false), "entry gas needs isolated cold calls");
        _baseSetUp();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _crank(200);
        require(!game.rngLocked(), "fixture: day settled");
        uint256 seat = _grantSeat(player);
        subscriberId = _giveWalletId(player);
        vm.prank(player);
        game.subscribe(0, true, 1, seat);
    }

    function _pull(uint32 multiplier, bool first) internal {
        _frame("Game.pullAfkingSteth frame, Game holds no shares [_tryFundAfkingSteth, 1M]", 1_000_000,
            address(game), address(game),
            abi.encodeWithSelector(game.pullAfkingSteth.selector, subscriberId, player, uint256(1 ether)),
            multiplier, first);
    }

    function test_pullFrameLowCalibration() public { _pull(2_500, false); }
    function test_pullFrameDefault() public { _pull(10_000, false); }
    function test_pullFrameHighCalibration() public { _pull(40_000, false); }
    function test_pullFrameVeryHighCalibration() public { _pull(400_000, false); }
    function test_pullFrameFirstUnit() public { _pull(10_000, true); }

    /// @dev Reference: the pull succeeds in full at the admitted minimum with the default calibration.
    function test_pullSucceedsAtAdmittedMinimum() public {
        uint256 before = lido.sharesOf(player);
        bool ok = this.frameProbeAt(address(game), address(game),
            abi.encodeWithSelector(game.pullAfkingSteth.selector, subscriberId, player, uint256(1 ether)),
            10_000, false, 1_000_000);
        assertTrue(ok, "pull at its admitted minimum");
        assertLt(lido.sharesOf(player), before, "pull moved real shares");
    }
}
