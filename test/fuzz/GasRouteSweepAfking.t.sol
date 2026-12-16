// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {console2} from "forge-std/console2.sol";
import {GasRouteSweep, GasBurnProxy} from "./helpers/GasRouteSweep.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {AfkingStethHost} from "./helpers/AfkingStethFixture.sol";
import {IStETH} from "../../contracts/interfaces/IStETH.sol";
import {MineFlipGas} from "../../contracts/libraries/MineFlipGas.sol";

/// @dev The AFKing host plus whether the subscriber pass's cursor has moved beyond the single member (so a
///      member skipped without being funded or expired shows in the digest even if its ledger is untouched).
contract GasRouteAfkHost is AfkingStethHost {
    function processed(bool ticketMember) external view returns (bool) {
        uint256 c = _subCursor;
        return ticketMember ? c > SUBSCRIBER_TICKET_PHASE : c > 0;
    }
}

/// @notice Sweeps the caller's gas and calibration across the whole window between admission refusal and
///         ample gas for the AFKing stETH pull, whose inner failure expires an ordinary member.
contract GasRouteSweepAfkingTest is DeployProtocol, GasRouteSweep {
    address internal constant PLAYER = address(0xA11CE);
    address internal constant IMPL = address(0xF004);
    uint256 internal constant READ_MIN = 50_000;
    uint256 internal constant XFER_MIN = 300_000;

    GasRouteAfkHost internal host;
    bool internal ticketScenario;
    uint32 internal mult;
    bool internal must;
    uint256 internal gap;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 2 days);
        vm.etch(address(game), type(GasRouteAfkHost).runtimeCode);
        host = GasRouteAfkHost(payable(address(game)));
        vm.deal(address(game), 100 ether);
        host.prepare();
        vm.etch(IMPL, address(mockStETH).code);
    }

    function _configure(uint256 needPct) internal {
        vm.etch(address(mockStETH), address(new GasBurnProxy(
            IMPL, READ_MIN * needPct / 100, XFER_MIN * needPct / 100, IStETH.transferSharesFrom.selector)).code);
    }

    function _memberDigest() private view returns (bytes32) {
        AfkingStethHost.SubView memory v = host.stateOf(PLAYER);
        return keccak256(abi.encode(
            host.memberOf(PLAYER), v.position1, v.quantity, v.tickets, v.checkpointDay, v.checkpointStreak,
            v.removalPending));
    }

    function _tokenDigest() private view returns (bytes32) {
        return keccak256(abi.encode(
            mockStETH.sharesOf(PLAYER), mockStETH.allowance(PLAYER, address(game)),
            mockStETH.sharesOf(address(game)), mockStETH.starvedCalls()));
    }

    function _ledgerDigest() private view returns (bytes32) {
        return keccak256(abi.encode(
            game.afkingFundingOf(PLAYER), host.claimableOf(PLAYER), host.pendingBoxes(),
            game.claimablePoolView(), game.nextPrizePoolView(), game.futurePrizePoolView(), host.entries(PLAYER)));
    }

    function _digest() internal view returns (uint256) {
        return uint256(keccak256(abi.encode(_memberDigest(), _tokenDigest(), _ledgerDigest(), host.processed(ticketScenario))));
    }

    function _preDigest() internal override returns (uint256) { return _digest(); }

    function _probe(uint256 gasAmount) internal override returns (ProbeResult memory r) {
        uint256 snap = vm.snapshotState();
        uint256 allowance_ = gasAmount > gap ? gasAmount - gap : 0;
        (bool ok, bytes memory out) = address(host).call{gas: gasAmount}(
            abi.encodeCall(AfkingStethHost.subWork, (MineFlipGas.budget(allowance_, mult, must))));
        r.ok = ok;
        r.empty = !ok && out.length == 0;
        if (!ok && out.length >= 4) {
            bytes32 w;
            assembly ("memory-safe") { w := mload(add(out, 32)) }
            r.selector = bytes4(w);
        }
        r.digest = _digest();
        // The intended outcome: still a member, the shortfall pulled from the member's stETH, no starved call.
        r.canonical = host.memberOf(PLAYER) != 0 && mockStETH.sharesOf(PLAYER) < 1 ether
            && mockStETH.starvedCalls() == 0;
        vm.revertToStateAndDelete(snap);
    }

    function _multipliers() internal pure returns (uint32[8] memory) {
        return [uint32(2_500), 10_000, 15_000, 20_000, 40_000, 100_000, 1_000_000, type(uint32).max];
    }

    bool internal quick;

    function _run(uint256 needPct, string memory label) internal returns (uint256 failures, uint256 bad) {
        for (uint256 s; s < (quick ? 1 : 2); ++s) {
            uint256 base = vm.snapshotState();
            ticketScenario = s == 1;
            host.add(PLAYER, s == 1, 1, 0, 1); // s0: a box member (the first unit), s1: a ticket member
            mockStETH.mint(PLAYER, 1 ether);
            vm.prank(PLAYER);
            mockStETH.approve(address(game), 1 ether);
            for (uint256 gi; gi < (quick ? 1 : 2); ++gi) {
                gap = gi == 0 ? 0 : 500_000;
                for (uint256 mi = quick ? 1 : 0; mi < (quick ? 2 : 8); ++mi) {
                    mult = _multipliers()[mi];
                    for (uint256 m; m < 2; ++m) {
                        must = m == 0;
                        _configure(needPct);
                        Tally memory t = _sweep();
                        console2.log(_tag(label, s == 0 ? "box" : "ticket", gap, mult, must), _fmt(t));
                        failures += t.failure; bad += _violations(t, mult);
                    }
                }
            }
            vm.revertToStateAndDelete(base);
        }
    }

    function test_Sweep_afking_pull_free() public { _clean(0, "AFK free"); }

    function test_Sweep_afking_pull_need_min_over_1p2() public { _clean(83, "AFK need=min/1.2"); }

    function test_Sweep_afking_pull_need_min() public { _clean(100, "AFK need=min"); }

    function _clean(uint256 needPct, string memory label) internal {
        (, uint256 bad) = _run(needPct, label);
        assertEq(bad, 0, "no point expires a fundable member, and every configuration is non-vacuous");
    }

    /// @notice Positive control: dependencies that cost ten times their declared minimums overrun the pull's
    ///         whole 1M admission, and the sweep then finds points that expire a fundable member (130% stays
    ///         inside the headroom the 1M outer minimum leaves over the inner minimums).
    function test_Control_afking_pull_cost_above_minimum() public {
        quick = true; // one scenario, 1x, both modes: the 10x-cost probes burn millions of gas each
        (uint256 failures,) = _run(1000, "AFK CONTROL need=10*min");
        assertGt(failures, 0, "the sweep sees the expiry when the premise fails");
    }

    /// forge-config: default.fuzz.runs = 300
    /// @notice Any gas, any multiplier from 0.25x to 100x, either mode, any allowance gap, any dependency cost
    ///         up to its minimum: the call reverts, defers with nothing changed, or funds exactly as with ample
    ///         gas. It never expires the member.
    function testFuzz_afking_pull_any_gas_any_multiplier(
        uint32 m, uint256 g, bool first, bool ticket, uint256 gapSeed, uint8 needSeed
    ) public {
        mult = uint32(bound(m, 2_500, 1_000_000));
        must = first;
        gap = bound(gapSeed, 0, 2_000_000);
        ticketScenario = ticket;
        host.add(PLAYER, ticket, 1, 0, 1);
        mockStETH.mint(PLAYER, 1 ether);
        vm.prank(PLAYER);
        mockStETH.approve(address(game), 1 ether);
        _configure(needSeed % 3 == 0 ? 0 : (needSeed % 3 == 1 ? 83 : 100));
        uint256 pre = _digest();
        uint256 ample = 4_000_000 * uint256(mult) / 10_000 + 10_000_000 + gap;
        ProbeResult memory r = _probe(ample);
        assertTrue(r.ok && r.canonical && r.digest != pre, "ample gas funds the member");
        ProbeResult memory p = _probe(bound(g, 0, 2 * ample));
        if (p.ok) assertTrue(p.digest == r.digest || p.digest == pre, "funded exactly, or nothing changed");
    }

    /// @notice Reach proof: at ample gas the pull makes every call the sweep stresses, through the cost-bearing
    ///         token mock, and funds the member.
    function test_Reach_afking_pull() public {
        mult = 10_000; must = true; gap = 0;
        host.add(PLAYER, false, 1, 0, 1);
        mockStETH.mint(PLAYER, 1 ether);
        vm.prank(PLAYER);
        mockStETH.approve(address(game), 1 ether);
        _configure(100);
        vm.expectCall(address(mockStETH), abi.encodeWithSelector(IStETH.balanceOf.selector, address(game)));
        vm.expectCall(address(mockStETH), abi.encodeWithSelector(IStETH.getSharesByPooledEth.selector));
        vm.expectCall(address(mockStETH), abi.encodeWithSelector(IStETH.getPooledEthByShares.selector));
        vm.expectCall(address(mockStETH), abi.encodeWithSelector(IStETH.sharesOf.selector, PLAYER));
        vm.expectCall(address(mockStETH), abi.encodeWithSelector(IStETH.allowance.selector, PLAYER, address(game)));
        vm.expectCall(address(mockStETH), abi.encodeWithSelector(IStETH.transferSharesFrom.selector));
        (bool ok,) = address(host).call{gas: 20_000_000}(
            abi.encodeCall(AfkingStethHost.subWork, (MineFlipGas.budget(20_000_000, 10_000, true))));
        assertTrue(ok);
        assertLt(mockStETH.sharesOf(PLAYER), 1 ether, "the pull moved shares");
        assertGt(host.memberOf(PLAYER), 0, "the member stays");
        uint256 g0 = gasleft();
        mockStETH.balanceOf(address(game));
        assertGe(g0 - gasleft(), READ_MIN - 5_000, "the token mock spends its need");
    }
}
