// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {console2} from "forge-std/console2.sol";
import {GasRouteSweep, GasBurnProxyMulti, GasBurnReceiver} from "./helpers/GasRouteSweep.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {DegenerusGame} from "../../contracts/DegenerusGame.sol";
import {IStETH} from "../../contracts/interfaces/IStETH.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";

/// @dev Etched over the game only to seed a claimable balance, then the real runtime is restored.
contract GasRoutePayoutSeeder is DegenerusGame {
    function credit(uint32 id, uint256 amount) external {
        balancesPacked[id] += amount;
        claimablePool += uint128(amount);
    }
}

/// @notice The non-terminal payout paths move ETH and stETH to a claimant. Their dependency calls (the stETH
///         balance read, transfer / approve / transferFrom, the ETH call to the payee, sDGNRS.depositSteth)
///         are unbounded calls whose failure reverts the claim, so a caller's gas can only make the claim
///         revert, never pay the other asset or pay nothing. The sweep checks that over gas.
///         bounded:DegenerusGamePayoutUtils._payoutWithStethFallback:69, _transferSteth:37/41,
///         GameActions._payoutWithEthFallback:77, sDGNRS.depositSteth:845.
contract GasRouteSweepPayoutTest is DeployProtocol, GasRouteSweep {
    address internal constant IMPL = address(0xF004);
    address internal constant ALICE = address(0xA11CE);
    uint256 internal constant READ = 50_000;
    uint256 internal constant XFER = 300_000;
    uint256 internal constant ETH_RECIPIENT = 300_000;

    address internal caller;
    address internal payee;
    bytes internal callData;
    uint256 internal pendingCredit;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        vm.etch(IMPL, address(mockStETH).code);
    }

    function _credit(address who, uint256 amount) private {
        uint32 id = game.walletIdOf_g3120(who);
        if (id == 0) id = _giveWalletId(who);
        bytes memory real = address(game).code;
        vm.etch(address(game), type(GasRoutePayoutSeeder).runtimeCode);
        GasRoutePayoutSeeder(payable(address(game))).credit(id, amount);
        vm.etch(address(game), real);
    }

    /// @dev Scenarios: 0 EOA payee (ETH leg, then stETH), 1 contract payee that spends gas on receipt,
    ///      2 sDGNRS payee (approve + depositSteth), 3 the Vault's stETH-first claim (stETH, then ETH).
    function _seed(uint256 s) private {
        if (s == 3) {
            caller = ContractAddresses.VAULT;
            payee = ContractAddresses.VAULT;
            callData = abi.encodeWithSignature("claimWinningsStethFirst()");
            vm.deal(address(game), 8 ether);
            mockStETH.mint(address(game), 3 ether);
        } else {
            caller = s == 2 ? ContractAddresses.SDGNRS : ALICE;
            payee = caller;
            callData = abi.encodeWithSignature("claimClaimable(uint32)", uint32(0));
            vm.deal(address(game), 4 ether);
            mockStETH.mint(address(game), 20 ether);
        }
        _credit(payee, 10 ether);
    }

    function _configure(uint256 pct, uint256 s) private {
        vm.etch(address(mockStETH), address(new GasBurnProxyMulti(IMPL, READ * pct / 100, XFER * pct / 100,
            IStETH.transfer.selector, IStETH.approve.selector, IStETH.transferFrom.selector)).code);
        if (s == 1) vm.etch(payee, address(new GasBurnReceiver(ETH_RECIPIENT * pct / 100)).code);
    }

    function _digest() internal view returns (uint256) {
        uint256 id = game.walletIdOf_g3120(payee);
        return uint256(keccak256(abi.encode(
            payee.balance, mockStETH.sharesOf(payee), game.claimableWinningsOf(payee), id,
            game.claimablePoolView(), address(game).balance, mockStETH.sharesOf(address(game)),
            address(ContractAddresses.SDGNRS).balance, mockStETH.sharesOf(ContractAddresses.SDGNRS),
            mockStETH.starvedCalls()
        )));
    }

    function _preDigest() internal override returns (uint256) { return _digest(); }

    /// @dev A payout dependency failure is not swallowed: it reverts the claim, with whatever data it carries.
    function _acceptRevert(bytes4) internal view override returns (bool) { return true; }
    function _emptyRevertCeiling() internal view override returns (uint256) { return type(uint256).max; }

    function _probe(uint256 gasAmount) internal override returns (ProbeResult memory r) {
        uint256 snap = vm.snapshotState();
        vm.prank(caller);
        (bool ok, bytes memory out) = address(game).call{gas: gasAmount}(callData);
        r.ok = ok;
        r.empty = !ok && out.length == 0;
        if (!ok && out.length >= 4) {
            bytes32 w;
            assembly ("memory-safe") { w := mload(add(out, 32)) }
            r.selector = bytes4(w);
        }
        r.digest = _digest();
        // The intended outcome: the whole claim paid (claimable back to the 1-wei sentinel), both assets moved.
        r.canonical = game.claimableWinningsOf(payee) <= 1;
        vm.revertToStateAndDelete(snap);
    }

    function _run(uint256 pct, string memory label) internal returns (uint256 failures, uint256 noops, uint256 edges, uint256 bad) {
        for (uint256 s; s < 4; ++s) {
            uint256 base = vm.snapshotState();
            _seed(s);
            _configure(pct, s);
            Tally memory t = _sweep();
            console2.log(_tag(label, s == 0 ? "eoa" : (s == 1 ? "burn-receiver" : (s == 2 ? "sdgnrs" : "vault-steth-first")),
                0, 0, true), _fmt(t));
            failures += t.failure; noops += t.noop; edges += t.edge; bad += _violations(t, 10_000);
            vm.revertToStateAndDelete(base);
        }
    }

    function _clean(uint256 pct, string memory label) internal {
        (, uint256 noops,, uint256 bad) = _run(pct, label);
        assertEq(bad, 0, "a payout pays the same assets as with ample gas, or reverts; no vacuous configuration");
        assertEq(noops, 0, "a payout never returns having paid nothing");
    }

    function test_Sweep_payout_fallbacks_free() public { _clean(0, "payout free"); }
    function test_Sweep_payout_fallbacks_need_min_over_1p2() public { _clean(83, "payout need=min/1.2"); }
    function test_Sweep_payout_fallbacks_need_min() public { _clean(100, "payout need=min"); }

    /// @notice Positive control: the sweep sees a dependency's cost. A payout whose dependencies cost ten times
    ///         more needs more gas before it succeeds (its success edge moves up), and still never pays partly.
    function test_Control_payout_fallbacks_cost_moves_the_edge() public {
        (uint256 f0,, uint256 e0,) = _run(0, "payout free (control base)");
        (uint256 f1,, uint256 e1,) = _run(1000, "payout CONTROL need=10*min");
        assertEq(f0 + f1, 0, "no partial payout at any cost");
        assertGt(e1, e0, "the sweep sees the dependency cost");
    }

    /// @notice Reach proof: at ample gas the claim reads and moves stETH through the cost-bearing mock and pays.
    function test_Reach_payout_fallbacks() public {
        _seed(0);
        _configure(100, 0);
        vm.expectCall(address(mockStETH), abi.encodeWithSelector(IStETH.balanceOf.selector, address(game)));
        vm.expectCall(address(mockStETH), abi.encodeWithSelector(IStETH.transfer.selector));
        vm.prank(caller);
        (bool ok,) = address(game).call{gas: 20_000_000}(callData);
        assertTrue(ok);
        assertEq(ALICE.balance, 4 ether, "the ETH leg");
        assertGt(mockStETH.sharesOf(ALICE), 0, "the stETH leg");
        uint256 g0 = gasleft();
        mockStETH.balanceOf(address(game));
        assertGe(g0 - gasleft(), READ - 5_000, "the token mock spends its need");
    }
}
