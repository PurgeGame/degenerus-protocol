// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {console2} from "forge-std/console2.sol";
import {GasRouteSweep, GasBurnProxy} from "./helpers/GasRouteSweep.sol";
import {DegenerusGameJackpotModule} from "../../contracts/modules/DegenerusGameJackpotModule.sol";
import {IVRFCoordinator} from "../../contracts/interfaces/IVRFCoordinator.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MockStETH} from "../../contracts/mocks/MockStETH.sol";
import {MineFlipGas} from "../../contracts/libraries/MineFlipGas.sol";

/// @dev The yield-surplus distribution over settable pool state (the level-entry route of runDailyPhase).
contract GasRouteYieldHarness is DegenerusGameJackpotModule {
    function wire(address coordinator, uint32 callbackGas) external {
        vrfCoordinator = IVRFCoordinator(coordinator);
        vrfSubscriptionId = 1;
        vrfCallbackGasLimit = callbackGas;
    }
    function seed() external {
        _setCurrentPrizePool(3 ether);
        _setPrizePools(2 ether, 1 ether);
        _setPendingPools(1 ether, 1 ether);
        prizePoolFrozen = true;
        yieldAccumulator = 1 ether;
        balancesPacked[SDGNRS_WALLET_ID] = uint256(2 ether) + 1 + (uint256(3 ether) << 128);
        claimablePool = 5 ether;
    }
    function target() external view returns (uint256 t) { (, t) = _vrfNativeLevels(); }
    function vaultClaimable() external view returns (uint256) { return _claimableOf(VAULT_WALLET_ID); }
    function pool() external view returns (uint256) { return claimablePool; }
    function digestState() external view returns (uint256) {
        return uint256(keccak256(abi.encode(
            address(this).balance, claimablePool, yieldAccumulator, balancesPacked[VAULT_WALLET_ID],
            balancesPacked[SDGNRS_WALLET_ID], balancesPacked[GNRUS_WALLET_ID],
            _getCurrentPrizePool(), _getNextPrizePool(), _getFuturePrizePool()
        )));
    }
}

/// @dev A coordinator that works normally but starves (reverts) when entered with less gas than it needs.
contract GasRouteCoordinator {
    uint256 public nativeBalance;
    uint256 public sent;
    uint256 public fundCalls;
    uint256 public needRead;
    uint256 public needFund;

    function configure(uint256 balance, uint256 readNeed, uint256 fundNeed) external {
        nativeBalance = balance; needRead = readNeed; needFund = fundNeed;
    }
    /// @dev The call's total execution, its own state writes included, is `need`; a call entered with less
    ///      fails ("starved").
    function _enter(uint256 s, uint256 n) private pure {
        if (n != 0) require(s + 3_000 >= n, "starved");
    }
    function _burnTo(uint256 s, uint256 n) private view {
        if (n > 3_000) while (s - gasleft() < n - 3_000) {}
    }
    function getSubscription(uint256) external view returns (uint96, uint96, uint64, address, address[] memory) {
        uint256 s = gasleft();
        uint256 n = needRead;
        _enter(s, n);
        address[] memory consumers = new address[](1);
        consumers[0] = address(this);
        uint96 bal = uint96(nativeBalance);
        _burnTo(s, n);
        return (type(uint96).max, bal, 0, address(this), consumers);
    }
    function fundSubscriptionWithNative(uint256) external payable {
        uint256 s = gasleft();
        uint256 n = needFund;
        _enter(s, n);
        nativeBalance += msg.value; sent += msg.value; ++fundCalls;
        _burnTo(s, n);
    }
}

contract GasRouteSweepVrfTest is GasRouteSweep {
    GasRouteYieldHarness internal h;
    GasRouteCoordinator internal c;
    MockStETH internal st;
    address internal constant IMPL = address(0xF004);

    // Active probe configuration.
    uint32 internal mult;
    bool internal must;
    uint256 internal gap;

    uint256 internal constant READ_MIN = 50_000;
    uint256 internal constant FUND_MIN = 250_000;

    function setUp() public {
        deployCodeTo("MockStETH.sol:MockStETH", ContractAddresses.STETH_TOKEN);
        st = MockStETH(payable(ContractAddresses.STETH_TOKEN));
        vm.etch(IMPL, address(st).code);
        vm.setNonce(address(this), 10);
        h = new GasRouteYieldHarness();
        c = new GasRouteCoordinator();
        h.wire(address(c), 150_000);
        h.seed();
    }

    /// @dev `need` is a divisor percentage of each dependency's declared minimum (0 = free).
    function _configure(uint256 coordPct, uint256 stethPct, uint256 assetsWei, uint256 coordBalance) internal {
        c.configure(coordBalance, READ_MIN * coordPct / 100, FUND_MIN * coordPct / 100);
        vm.etch(address(st), address(new GasBurnProxy(IMPL, READ_MIN * stethPct / 100, 0, bytes4(0))).code);
        vm.deal(address(h), assetsWei);
    }

    function _stateDigest() internal view returns (uint256) {
        return uint256(keccak256(abi.encode(h.digestState(), c.nativeBalance(), c.sent(), c.fundCalls())));
    }

    function _preDigest() internal override returns (uint256) { return _stateDigest(); }

    function _probe(uint256 gasAmount) internal override returns (ProbeResult memory r) {
        uint256 snap = vm.snapshotState();
        uint256 allowance_ = gasAmount > gap ? gasAmount - gap : 0;
        (bool ok, bytes memory out) = address(h).call{gas: gasAmount}(abi.encodeWithSelector(
            h.distributeYieldSurplus.selector, uint256(0), MineFlipGas.budget(allowance_, mult, must)));
        r.ok = ok;
        r.empty = !ok && out.length == 0;
        if (!ok) r.selector = out.length >= 4 ? bytes4(_head(out)) : bytes4(0);
        r.digest = _stateDigest();
        // The intended outcome: the subscription was topped up to the target and the remaining surplus split.
        r.canonical = c.fundCalls() == 1 && c.nativeBalance() == h.target();
        vm.revertToStateAndDelete(snap);
    }

    function _head(bytes memory b) private pure returns (bytes32 w) {
        assembly ("memory-safe") { w := mload(add(b, 32)) }
    }

    function _multipliers() internal pure returns (uint32[8] memory) {
        return [uint32(2_500), 10_000, 15_000, 20_000, 40_000, 100_000, 1_000_000, type(uint32).max];
    }

    /// @dev The coordinator's reads and funding cost `coordPct` percent of their declared minimums, the stETH
    ///      read `stethPct` percent of its own.
    function _run(uint256 coordPct, uint256 stethPct, string memory label)
        internal returns (uint256 failures, uint256 noops, uint256 bad)
    {
        uint256[2] memory assets = [uint256(15 ether), uint256(14.2 ether)]; // yield 1.0 ether, then 0.2 ether
        for (uint256 s; s < 2; ++s) {
            for (uint256 gi; gi < 2; ++gi) {
                gap = gi == 0 ? 0 : 500_000;
                for (uint256 mi; mi < 8; ++mi) {
                    mult = _multipliers()[mi];
                    for (uint256 m; m < 2; ++m) {
                        must = m == 0;
                        _configure(coordPct, stethPct, assets[s], 0);
                        Tally memory t = _sweep();
                        console2.log(_tag(label, s == 0 ? "yield1.0" : "yield0.2", gap, mult, must), _fmt(t));
                        failures += t.failure; noops += t.noop; bad += _violations(t, mult);
                    }
                }
            }
        }
    }

    function _clean(uint256 coordPct, uint256 stethPct, string memory label) internal {
        (, uint256 noops, uint256 bad) = _run(coordPct, stethPct, label);
        assertEq(bad, 0, "no point commits the top-up skip or a partial distribution, and every configuration is non-vacuous");
        // A returned call that changed nothing is the skip; with working dependencies it never occurs.
        assertEq(noops, 0, "no returned no-op");
    }

    // bounded:vrf-topup -- the coordinator read and the native funding call.
    function test_Sweep_vrf_topup_free() public { _clean(0, 0, "vrf-topup free"); }
    function test_Sweep_vrf_topup_need_min_over_1p2() public { _clean(83, 83, "vrf-topup need=min/1.2"); }
    function test_Sweep_vrf_topup_need_min() public { _clean(100, 100, "vrf-topup need=min"); }

    /// @notice Positive control: dependencies that cost 130% of the declared minimum break the premise, and
    ///         the sweep then finds points that commit the skip (so a clean result above is not blind).
    function test_Control_vrf_topup_cost_above_minimum() public {
        (uint256 failures,,) = _run(130, 130, "vrf-topup CONTROL need=1.3*min");
        assertGt(failures, 0, "the sweep sees the skip when the premise fails");
    }

    // bounded:yield-steth-read -- the stETH balance read that opens the distribution; only it costs gas here.
    function test_Sweep_yield_steth_read_free() public { _clean(0, 0, "yield-steth-read free"); }
    function test_Sweep_yield_steth_read_need_min_over_1p2() public { _clean(0, 83, "yield-steth-read need=min/1.2"); }
    function test_Sweep_yield_steth_read_need_min() public { _clean(0, 100, "yield-steth-read need=min"); }

    /// @notice Positive control: a read costing ten times its minimum fails inside its admission, and the whole
    ///         distribution is skipped with no ledger change (a no-op), never part of it. Probed directly at a
    ///         geometric ladder of gas values (no ample reference is needed to classify a skip).
    function test_Control_yield_steth_read_cost_above_minimum() public {
        mult = 10_000; must = false; gap = 0;
        _configure(0, 1000, 15 ether, 0);
        uint256 pre = _preDigest();
        uint256 skips; uint256 partials;
        for (uint256 g = 100_000; g < 30_000_000; g = g * 12 / 10) {
            uint256 snap = vm.snapshotState();
            (bool ok, bytes memory out) = address(h).call{gas: g}(abi.encodeWithSelector(
                h.distributeYieldSurplus.selector, uint256(0), MineFlipGas.budget(g, mult, must)));
            uint256 d = _stateDigest();
            bool top = c.fundCalls() == 1 && c.nativeBalance() == h.target();
            if (ok && d == pre) ++skips;
            else if (ok && !top) {
                ++partials;
                console2.log(string.concat("PARTIAL g=", vm.toString(g), " fundCalls=", vm.toString(c.fundCalls()),
                    " nativeBalance=", vm.toString(c.nativeBalance()), " sent=", vm.toString(c.sent())));
                console2.log(string.concat(" claimableVault=", vm.toString(h.vaultClaimable()), " pool=", vm.toString(h.pool()),
                    " out.length=", vm.toString(out.length)));
            } else if (ok) console2.log(string.concat("top-up g=", vm.toString(g)));
            vm.revertToStateAndDelete(snap);
        }
        assertEq(partials, 0, "a failed read is a full skip, never a partial distribution");
        assertGt(skips, 0, "the sweep sees the skip when the premise fails");
    }

    /// forge-config: default.fuzz.runs = 500
    /// @notice Any gas, any multiplier from 0.25x to 100x, either mode, any allowance gap: a returned call is
    ///         exactly the ample-gas outcome (the top-up and split), never a skip.
    function testFuzz_vrf_topup_any_gas_any_multiplier(uint32 m, uint256 g, bool first, bool lowYield, uint256 gapSeed)
        public
    {
        mult = uint32(bound(m, 2_500, 1_000_000));
        must = first;
        gap = bound(gapSeed, 0, 2_000_000);
        _configure(100, 100, lowYield ? 14.2 ether : 15 ether, 0);
        uint256 pre = _preDigest();
        uint256 ample = 4_000_000 * uint256(mult) / 10_000 + 10_000_000 + gap;
        ProbeResult memory r = _probe(ample);
        assertTrue(r.ok && r.canonical && r.digest != pre, "ample gas tops up");
        ProbeResult memory p = _probe(bound(g, 0, 2 * ample));
        if (p.ok) assertEq(p.digest, r.digest, "a returned call is the ample outcome");
    }

    /// @notice Reach proof: at ample gas the route calls the three dependencies it sweeps (the stETH balance
    ///         read, the coordinator read, the native funding call), each through the cost-bearing mock.
    function test_Reach_vrf_topup_and_yield_steth_read() public {
        mult = 10_000; must = true; gap = 0;
        _configure(100, 100, 15 ether, 0);
        vm.expectCall(ContractAddresses.STETH_TOKEN, abi.encodeWithSelector(st.balanceOf.selector, address(h)));
        vm.expectCall(address(c), abi.encodeWithSelector(c.getSubscription.selector, uint256(1)));
        vm.expectCall(address(c), abi.encodeWithSelector(c.fundSubscriptionWithNative.selector, uint256(1)));
        (bool ok,) = address(h).call{gas: 20_000_000}(abi.encodeWithSelector(
            h.distributeYieldSurplus.selector, uint256(0), MineFlipGas.budget(20_000_000, 10_000, true)));
        assertTrue(ok);
        assertEq(c.fundCalls(), 1, "the funding call ran");
        assertEq(c.nativeBalance(), h.target(), "the subscription reached its target");
        // Each mock really spends its need (a probe that reaches it spends the same).
        uint256 g0 = gasleft();
        st.balanceOf(address(h));
        assertGe(g0 - gasleft(), READ_MIN - 5_000, "the stETH mock spends its need");
        g0 = gasleft();
        c.getSubscription(1);
        assertGe(g0 - gasleft(), READ_MIN - 5_000, "the coordinator read spends its need");
        g0 = gasleft();
        c.fundSubscriptionWithNative{value: 1}(1);
        assertGe(g0 - gasleft(), FUND_MIN - 5_000, "the funding call spends its need");
    }
}
