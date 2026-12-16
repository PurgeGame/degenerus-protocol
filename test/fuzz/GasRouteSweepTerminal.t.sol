// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {console2} from "forge-std/console2.sol";
import {GasRouteSweep, GasBurnProxy, GasBurnProxyMulti} from "./helpers/GasRouteSweep.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {DegenerusGame} from "../../contracts/DegenerusGame.sol";
import {IStETH} from "../../contracts/interfaces/IStETH.sol";
import {IVRFCoordinator} from "../../contracts/interfaces/IVRFCoordinator.sol";
import {IsDGNRS} from "../../contracts/interfaces/IsDGNRS.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";

contract GasRouteTerminalSeeder is DegenerusGame {
    function credit(uint32 id, uint256 amount) external {
        balancesPacked[id] += amount;
        claimablePool += uint128(amount);
    }
}

/// @notice Terminal-path sweeps. (A) Every stage of a game ending (the terminal request, its application, the
///         ticket drain batches, the payout) is probed with a gas x multiplier sweep at the state it starts in;
///         a point is SUCCESS when, after one ample-gas completion drive, the whole world equals the world of a
///         single ample-gas run, so a swallowed failure that changed the ending can not hide in an earlier
///         return. (B) GNRUS._redeemTo:390/400 (the stETH balance read that falls back to zero). (C) sDGNRS
///         burn after game over (_payGameOverValue:1141/1145).
///         bounded:DegenerusGameGameOverModule._requestTerminalRng:441, _terminalDrainBatch:507,
///         _handleGameOverAdvance:377/413, DegenerusGameAdvanceModule._handleGameOverPath:568,
///         sDGNRS._payGameOverValue:1141/1145, GNRUS._redeemTo:390/400.
contract GasRouteSweepTerminalTest is DeployProtocol, GasRouteSweep {
    address internal constant IMPL_ST = address(0xF004);
    address internal constant IMPL_VRF = address(0xF005);
    address internal constant ALICE = address(0xA11CE);
    address internal constant KEEPER = address(0xBEEF);
    uint256 internal constant READ = 50_000;
    uint256 internal constant GNRUS_READ = 100_000;
    uint256 internal constant XFER = 300_000;
    uint256 internal constant REQUEST = 500_000;
    uint256 internal constant WORD = 0x5eed5eed5eed;

    uint32 internal mult;
    // Probe target for the (B)/(C) burns.
    address internal burnTarget;
    bytes internal burnData;
    address internal burner;
    uint256 internal mode; // 0 terminal stage, 1 burn

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        vm.deal(KEEPER, 100 ether);
        vm.deal(ALICE, 100 ether);
        mockVRF.fundSubscription(1, 100e18);
        vm.etch(IMPL_ST, address(mockStETH).code);
        vm.etch(IMPL_VRF, address(mockVRF).code);
    }

    function _configure(uint256 pct, uint256 gnrusPct) internal {
        vm.etch(address(mockStETH), address(new GasBurnProxyMulti(IMPL_ST, READ * pct / 100, XFER * pct / 100,
            IStETH.transfer.selector, IStETH.approve.selector, IStETH.transferFrom.selector)).code);
        vm.etch(address(mockVRF), address(new GasBurnProxy(IMPL_VRF, READ * pct / 100, REQUEST * pct / 100,
            IVRFCoordinator.requestRandomWords.selector)).code);
        gnrusPct; // reads of the GNRUS burn use the stETH proxy's read need, set per test
    }

    function _crank(uint256 gasAmount, uint32 m) internal returns (bool ok) {
        vm.prank(KEEPER);
        (ok,) = address(game).call{gas: gasAmount}(abi.encodeWithSignature("mineRun(uint32)", m));
    }

    function _fulfil(uint256 salt) internal {
        uint256 id = mockVRF.lastRequestId();
        if (id == 0) return;
        (,, bool fulfilled) = mockVRF.pendingRequests(id);
        if (!fulfilled) { try mockVRF.fulfillRandomWords(id, WORD + salt) {} catch {} }
    }

    function _complete() internal {
        uint256 idle;
        for (uint256 i; i < 24 && idle < 2; ++i) {
            if (_crank(30_000_000, 10_000)) idle = 0; else ++idle;
            _fulfil(i);
        }
    }

    function _world() internal view returns (uint256 h) {
        h = uint256(keccak256(abi.encode(
            game.gameOver(), mockVRF.lastRequestId(), mockVRF.starvedCalls(), address(game).balance,
            mockStETH.sharesOf(address(game)), game.claimablePoolView(),
            ContractAddresses.VAULT.balance, mockStETH.sharesOf(ContractAddresses.VAULT),
            ContractAddresses.SDGNRS.balance, mockStETH.sharesOf(ContractAddresses.SDGNRS),
            ContractAddresses.GNRUS.balance, mockStETH.sharesOf(ContractAddresses.GNRUS)
        )));
        for (uint256 i; i < 64; ++i) h = uint256(keccak256(abi.encode(h, game.extsload_g2807007(bytes32(i)))));
    }

    function _burnDigest() internal view returns (uint256) {
        return uint256(keccak256(abi.encode(
            burner.balance, mockStETH.sharesOf(burner), burnTarget.balance, mockStETH.sharesOf(burnTarget),
            game.claimableWinningsOf(burnTarget), game.claimablePoolView(), address(game).balance,
            mockStETH.sharesOf(address(game)), mockStETH.starvedCalls()
        )));
    }

    function _preDigest() internal override returns (uint256) { return mode == 0 ? _world() : _burnDigest(); }

    /// @dev A terminal stage judged after the completion drive: also reach the gas at which the call itself
    ///      finishes its stage.
    function _upperBound() internal view override returns (uint256) {
        if (mode != 0) return 0;
        uint256 ub = 8_000_000 * uint256(mult) / 10_000 + 30_000_000;
        return ub > 8_000_000_000 ? 8_000_000_000 : ub;
    }

    function _probe(uint256 gasAmount) internal override returns (ProbeResult memory r) {
        uint256 snap = vm.snapshotState();
        bool ok;
        bytes memory out;
        if (mode == 0) {
            vm.prank(KEEPER);
            (ok, out) = address(game).call{gas: gasAmount}(abi.encodeWithSignature("mineRun(uint32)", mult));
            _fulfil(0);
            _complete();
            r.digest = _world();
            r.canonical = game.gameOver();
        } else {
            vm.prank(burner);
            (ok, out) = burnTarget.call{gas: gasAmount}(burnData);
            r.digest = _burnDigest();
            r.canonical = burner.balance + mockStETH.sharesOf(burner) > 0;
        }
        r.ok = ok;
        if (!ok && out.length >= 4) {
            bytes32 w;
            assembly ("memory-safe") { w := mload(add(out, 32)) }
            r.selector = bytes4(w);
        }
        vm.revertToStateAndDelete(snap);
    }

    function _multipliers() internal pure returns (uint32[4] memory) {
        return [uint32(2_500), 10_000, 40_000, type(uint32).max];
    }

    /// @dev Play whole days with a live coordinator (a crank to idle and a fulfilment per crank) until the level's
    ///      purchase deadline fires the ending, then stop before it is processed. A long idle jump would instead
    ///      latch the dead-coordinator ending, which makes no terminal request.
    function _runUntilEndingDue() internal {
        for (uint256 d; d < 80 && !game.livenessTriggered(); ++d) {
            vm.warp(block.timestamp + 1 days);
            if (game.livenessTriggered()) break;
            uint256 idle;
            for (uint256 i; i < 30 && idle < 2; ++i) {
                if (_crank(30_000_000, 10_000)) idle = 0; else ++idle;
                _fulfil(d * 100 + i);
            }
        }
        require(game.livenessTriggered() && !game.gameOver(), "fixture: the ending is due and unprocessed");
    }

    /// @dev (A) One stage per ample crank, from the first call after the liveness timeout to the end.
    function _terminalStages(uint256 pct, string memory label) internal returns (uint256 failures) {
        mode = 0;
        vm.prank(ALICE);
        game.purchaseOrderFor{value: 1.01 ether}(
            0, 400, BoxOrderLib.boCustomFloor(1 ether), bytes32(0), MintPaymentKind.DirectEth, false);
        _runUntilEndingDue();
        _configure(pct, pct);
        for (uint256 k; k < 14; ++k) {
            for (uint256 mi; mi < 4; ++mi) {
                mult = _multipliers()[mi];
                Tally memory t = _sweep();
                console2.log(_tag(label, string.concat("stage", vm.toString(k)), 0, mult, true), _fmt(t));
                failures += t.failure;
            }
            bool progressed = _crank(30_000_000, 10_000);
            _fulfil(k);
            if (!progressed && game.gameOver()) break;
        }
    }

    /// @notice Diagnostic: the ample-gas crank sequence of the ending, one line per crank.
    function test_Diag_terminal_drive() public {
        vm.prank(ALICE);
        game.purchaseOrderFor{value: 1.01 ether}(
            0, 400, BoxOrderLib.boCustomFloor(1 ether), bytes32(0), MintPaymentKind.DirectEth, false);
        _runUntilEndingDue();
        _configure(0, 0);
        for (uint256 k; k < 14; ++k) {
            vm.prank(KEEPER);
            (bool ok, bytes memory out) = address(game).call{gas: 30_000_000}(abi.encodeWithSignature("mineRun(uint32)", uint32(10_000)));
            bytes4 sel = out.length >= 4 ? bytes4(out) : bytes4(0);
            uint256 id = mockVRF.lastRequestId();
            bool fulfilled;
            if (id != 0) (,, fulfilled) = mockVRF.pendingRequests(id);
            console2.log(string.concat("crank ", vm.toString(k), " ok=", ok ? "1" : "0", " sel=", vm.toString(sel),
                " gameOver=", game.gameOver() ? "1" : "0", " lastRequest=", vm.toString(id), fulfilled ? " fulfilled" : " pending"));
            _fulfil(k);
        }
    }

    function test_Sweep_terminal_stages_free() public { assertEq(_terminalStages(0, "terminal free"), 0, "the end state never depends on a call's gas"); }
    function test_Sweep_terminal_stages_need_min_over_1p2() public { assertEq(_terminalStages(83, "terminal need=min/1.2"), 0, "the end state never depends on a call's gas"); }
    function test_Sweep_terminal_stages_need_min() public { assertEq(_terminalStages(100, "terminal need=min"), 0, "the end state never depends on a call's gas"); }

    /// @dev Cost control for the terminal request: a coordinator that costs ten times the request minimum. A
    ///      refused request is retried by the follow-up, so the end state is unchanged; the control is that the
    ///      sweep still ends in the same world (and reports how often a stage was deferred).
    function test_Control_terminal_stages_cost_above_minimum() public {
        assertEq(_terminalStages(1000, "terminal CONTROL need=10*min"), 0, "a refused request only defers the ending");
    }

    /// @dev (B) GNRUS burn. Scenario 0: on-hand ETH + stETH cover the payout. Scenario 1: the payout also pulls
    ///      the game's claimable for GNRUS.
    function _gnrusBurn(uint256 pct, string memory label) internal returns (uint256 failures, uint256 edges) {
        mode = 1;
        for (uint256 s; s < 2; ++s) {
            uint256 base = vm.snapshotState();
            burner = ALICE;
            burnTarget = ContractAddresses.GNRUS;
            vm.deal(burnTarget, s == 0 ? 3 ether : 1 ether);
            mockStETH.mint(burnTarget, s == 0 ? 3 ether : 1 ether);
            if (s == 1) {
                bytes memory real = address(game).code;
                vm.etch(address(game), type(GasRouteTerminalSeeder).runtimeCode);
                GasRouteTerminalSeeder(payable(address(game))).credit(game.walletIdOf_g3120(burnTarget), 10 ether);
                vm.etch(address(game), real);
                vm.deal(address(game), 12 ether);
                mockStETH.mint(address(game), 10 ether);
            }
            // The holder's GNRUS: half the supply.
            uint256 supply = IGnrus(burnTarget).totalSupply();
            deal(burnTarget, ALICE, supply, true);
            burnData = abi.encodeWithSignature("burn(uint256)", supply);
            // The GNRUS reads need `GNRUS_READ` (its declared 100k minimum), the transfers `XFER`.
            vm.etch(address(mockStETH), address(new GasBurnProxyMulti(IMPL_ST, GNRUS_READ * pct / 100, XFER * pct / 100,
                IStETH.transfer.selector, IStETH.approve.selector, IStETH.transferFrom.selector)).code);
            mult = 10_000;
            Tally memory t = _sweep();
            console2.log(_tag(label, s == 0 ? "on-hand" : "pulls-game-claimable", 0, 0, true), _fmt(t));
            failures += t.failure + t.noop; edges += t.edge;
            vm.revertToStateAndDelete(base);
        }
    }

    function test_Sweep_gnrus_redeem_read_free() public { (uint256 f,) = _gnrusBurn(0, "gnrus-redeem free"); assertEq(f, 0, "a burn pays as with ample gas, or reverts"); }
    function test_Sweep_gnrus_redeem_read_need_min_over_1p2() public { (uint256 f,) = _gnrusBurn(83, "gnrus-redeem need=min/1.2"); assertEq(f, 0, "a burn pays as with ample gas, or reverts"); }
    function test_Sweep_gnrus_redeem_read_need_min() public { (uint256 f,) = _gnrusBurn(100, "gnrus-redeem need=min"); assertEq(f, 0, "a burn pays as with ample gas, or reverts"); }

    /// @notice Positive control: a stETH read costing ten times its 100k minimum overruns its admission and
    ///         reads as zero: the sweep sees burns that pay the wrong amount.
    function test_Control_gnrus_redeem_read_cost_above_minimum() public {
        (uint256 f,) = _gnrusBurn(1000, "gnrus-redeem CONTROL need=10*min");
        assertGt(f, 0, "the sweep sees the zero-read when the premise fails");
    }
}

interface IGnrus {
    function totalSupply() external view returns (uint256);
}
