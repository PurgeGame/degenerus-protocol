// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {console2} from "forge-std/console2.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {GasRouteSweep, GasBurnProxy, GasBurnProxyMulti} from "./helpers/GasRouteSweep.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {TicketQueueStorage as TQ} from "./helpers/TicketQueueStorage.sol";
import {DegenerusGame} from "../../contracts/DegenerusGame.sol";
import {IStETH} from "../../contracts/interfaces/IStETH.sol";
import {IVRFCoordinator} from "../../contracts/interfaces/IVRFCoordinator.sol";
import {IDegenerusGameTicketModule} from "../../contracts/interfaces/IDegenerusGameModules.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";

contract GasRouteTerminalSeeder is DegenerusGame {
    function credit(uint32 id, uint256 amount) external {
        balancesPacked[id] += amount;
        claimablePool += uint128(amount);
    }
}

/// @dev Level-1 purchase-phase state `age` days into its purchase window, sealed yesterday.
contract GasRouteDeadlineSeeder is DegenerusGame {
    function seed(uint24 age) external {
        TQ.retireCompleted(address(this), 2);
        uint24 day = _wallDay();
        level = 1;
        purchaseStartDay = day - age;
        dailyIdx = day - 1;
        dailyComplete = true;
        lastDailyCompletedAt = uint48(block.timestamp - 1 days);
        lastDailyRequestWallDay = _wallDay() - 1;
        _setRngComplete(true);
        _setLevelPrizePool(1, 10 ether);
        _setPrizePools(9 ether, 0);
        currentPrizePool = 0;
        ticketsFullyProcessed = true;
        subsFullyProcessed = true;
        _afkingResetDay = day;
    }
}

interface IGnrus {
    function totalSupply() external view returns (uint256);
}

/// @notice Terminal-path sweeps. (A) Every stage of a game ending that starts with a live coordinator (the
///         purchase deadline fired): the terminal request, its application, the ticket drain batches, the
///         payout. Each stage is probed at the state it starts in; a point is SUCCESS when, after one
///         ample-gas completion drive, the whole world equals the world of a single ample-gas run, so a
///         swallowed failure that changed the ending cannot hide in an earlier return. (B) GNRUS._redeemTo:
///         the stETH balance read before the claim (:390) and after it (:400), which fall back to zero.
///         bounded:DegenerusGameGameOverModule._requestTerminalRng:441, _terminalDrainBatch:507,
///         _handleGameOverAdvance:377/413, DegenerusGameAdvanceModule._handleGameOverPath:568,
///         GNRUS._redeemTo:390/400. The sDGNRS payout (_payGameOverValue:1141/1145) is not swept here.
contract GasRouteSweepTerminalTest is DeployProtocol, GasRouteSweep {
    address internal constant IMPL_ST = address(0xF004);
    address internal constant IMPL_VRF = address(0xF005);
    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);
    address internal constant KEEPER = address(0xBEEF);
    uint256 internal constant READ = 50_000;
    uint256 internal constant GNRUS_READ = 100_000;
    uint256 internal constant XFER = 300_000;
    uint256 internal constant REQUEST = 500_000;
    uint256 internal constant WORD = 0x5eed5eed5eed;

    uint32 internal mult;
    address internal burnTarget;
    bytes internal burnData;
    address internal burner;
    uint256 internal mode; // 0 terminal stage, 1 burn
    bytes internal realCode;

    function setUp() public {
        _deployProtocol();
        mockVRF.fundSubscription(1, 100e18);
        vm.warp(block.timestamp + 200 days);
        vm.deal(address(game), 100 ether);
        vm.deal(KEEPER, 100 ether);
        vm.deal(ALICE, 100 ether);
        vm.deal(BOB, 100 ether);
        realCode = address(game).code;
        vm.etch(IMPL_ST, address(mockStETH).code);
        vm.etch(IMPL_VRF, address(mockVRF).code);
    }

    function _restore() private {
        vm.etch(address(game), realCode);
        uint256 packed = uint256(vm.load(address(coinflip), bytes32(uint256(4))));
        vm.store(address(coinflip), bytes32(uint256(4)),
            bytes32((packed & ~(uint256(0xffffff) << 176)) | (uint256(game.currentDayView_g542950()) << 176)));
    }

    function _configure(uint256 pct) internal {
        vm.etch(address(mockStETH), address(new GasBurnProxyMulti(IMPL_ST, READ * pct / 100, XFER * pct / 100,
            IStETH.transfer.selector, IStETH.approve.selector, IStETH.transferFrom.selector)).code);
        vm.etch(address(mockVRF), address(new GasBurnProxy(IMPL_VRF, READ * pct / 100, REQUEST * pct / 100,
            IVRFCoordinator.requestRandomWords.selector)).code);
    }

    function _crank(uint256 gasAmount, uint32 m) internal returns (bool ok) {
        vm.prank(KEEPER);
        (ok,) = address(game).call{gas: gasAmount}(abi.encodeWithSignature("mineRun(uint32)", m));
    }

    /// @dev The oracle answers a request with a word that depends only on its id, so the same request gets the
    ///      same word whichever call (or follow-up crank) issued it.
    function _fulfil(uint256) internal {
        uint256 id = mockVRF.lastRequestId();
        if (id == 0) return;
        (,, bool fulfilled) = mockVRF.pendingRequests(id);
        if (!fulfilled) { try mockVRF.fulfillRandomWords(id, uint256(keccak256(abi.encode(WORD, id)))) {} catch {} }
    }

    function _complete() internal {
        uint256 idle;
        for (uint256 i; i < 24 && idle < 2; ++i) {
            if (_crank(30_000_000, 10_000)) idle = 0; else ++idle;
            _fulfil(i);
        }
    }

    /// @dev The whole observable world: the game's low storage, its ledgers, and every holder's balances.
    function _world() internal view returns (uint256 h) {
        h = uint256(keccak256(abi.encode(
            game.gameOver(), mockVRF.lastRequestId(), mockVRF.starvedCalls(), address(game).balance,
            mockStETH.sharesOf(address(game)), game.claimablePoolView())));
        h = uint256(keccak256(abi.encode(h, _holders(ALICE), _holders(BOB), _holders(ContractAddresses.VAULT),
            _holders(ContractAddresses.SDGNRS), _holders(ContractAddresses.GNRUS))));
        for (uint256 i; i < 96; ++i) h = uint256(keccak256(abi.encode(h, game.extsload_g2807007(bytes32(i)))));
    }

    function _holders(address who) private view returns (uint256) {
        return uint256(keccak256(abi.encode(game.claimableWinningsOf(who), who.balance, mockStETH.sharesOf(who))));
    }

    function _burnDigest() internal view returns (uint256) {
        return uint256(keccak256(abi.encode(
            burner.balance, mockStETH.sharesOf(burner), burnTarget.balance, mockStETH.sharesOf(burnTarget),
            game.claimableWinningsOf(burnTarget), game.claimablePoolView(), address(game).balance,
            mockStETH.sharesOf(address(game)), mockStETH.starvedCalls(),
            IGnrus(burnTarget).totalSupply()
        )));
    }

    function _preDigest() internal override returns (uint256) { return mode == 0 ? _world() : _burnDigest(); }

    /// @dev A stage judged after the completion drive also reaches the gas at which the call itself finishes it.
    function _upperBound() internal view override returns (uint256) {
        if (mode != 0) return 0;
        uint256 ub = 8_000_000 * uint256(mult) / 10_000 + 30_000_000;
        return ub > 8_000_000_000 ? 8_000_000_000 : ub;
    }

    // The terminal sweeps run a full completion drive per probe: a coarser schedule keeps them affordable.
    function _ratioBps() internal view override returns (uint256) { return mode == 0 ? 10_800 : 10_200; }
    function _denseHalfWidth() internal view override returns (uint256) { return mode == 0 ? 8_000 : 20_000; }
    function _denseStep() internal view override returns (uint256) { return mode == 0 ? 2_000 : 1_000; }
    /// @dev A reverted terminal call changes nothing, whatever data it carries (RngNotReady, NoWork, ...).
    function _acceptRevert(bytes4) internal view override returns (bool) { return true; }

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
        r.empty = !ok && out.length == 0;
        if (!ok && out.length >= 4) {
            bytes32 w;
            assembly ("memory-safe") { w := mload(add(out, 32)) }
            r.selector = bytes4(w);
        }
        vm.revertToStateAndDelete(snap);
    }

    function _multipliers() internal pure returns (uint32[8] memory) {
        return [uint32(2_500), 10_000, 15_000, 20_000, 40_000, 100_000, 1_000_000, type(uint32).max];
    }

    // ------------------------------------------------------------------------------------------------
    // (A) the ending

    function _answer() private {
        uint256 id = mockVRF.lastRequestId();
        if (id == 0) return;
        (,, bool done) = mockVRF.pendingRequests(id);
        if (!done) mockVRF.fulfillRandomWords(id, uint256(keccak256(abi.encode(id, "word"))));
    }

    /// @dev Level 1, 30 days into its purchase window with the target unmet, the deadline day sealed with a
    ///      live coordinator, two ticket holders; then one more day, so the ending is due and unprocessed.
    function _endingDue() internal {
        vm.etch(address(game), type(GasRouteDeadlineSeeder).runtimeCode);
        GasRouteDeadlineSeeder(payable(address(game))).seed(30);
        _restore();
        for (uint256 i; i < 256 && !game.rngLocked(); ++i) game.mineRun(0);
        require(game.rngLocked(), "fixture: the deadline day requests its word");
        _answer();
        for (uint256 i; i < 50 && game.rngLocked(); ++i) game.mineRun(0);
        require(!game.rngLocked() && !game.livenessTriggered(), "fixture: the deadline day seals");
        for (uint256 i; i < 1024; ++i) {
            if (game.gameOver()) break;
            _answer();
            game.mineRun(0);
            _answer();
            if (!game.rngLocked() && !game.advanceDue()) break;
        }
        // Ticket buys small enough to leave the level's pool target unmet (the ending needs it unmet).
        vm.prank(ALICE);
        game.purchaseOrderFor{value: 0.03 ether}(0, 1200, 0, bytes32(0), MintPaymentKind.DirectEth, false);
        vm.prank(BOB);
        game.purchaseOrderFor{value: 0.02 ether}(0, 800, 0, bytes32(0), MintPaymentKind.DirectEth, false);
        require(!game.livenessTriggered(), "fixture: purchases keep the deadline day open");
        vm.warp(block.timestamp + 1 days);
        require(game.livenessTriggered(), "fixture: the purchase deadline fires the ending");
        require(!game.gameOver(), "fixture: the ending is unprocessed");
    }

    function _hasWork() private returns (bool) {
        mult = 10_000;
        uint256 pre = _world();
        ProbeResult memory p = _probe(30_000_000);
        return p.ok && p.digest != pre;
    }

    uint256 internal accFailures;
    uint256 internal accBad;
    uint256 internal accStages;

    /// @dev Stages `from` to `to - 1` of the ending (a stage is one ample-gas crank with work); each is swept at
    ///      the state it starts in. Split across tests so that one test stays within the per-test gas limit.
    function _terminalStages(uint256 pct, string memory label, uint256 multCount, uint256 from, uint256 to)
        internal returns (uint256 failures, uint256 bad, uint256 stages)
    {
        mode = 0;
        _endingDue();
        _configure(pct);
        for (uint256 k; k < to; ++k) {
            if (!_hasWork()) break;
            if (k >= from) {
                ++accStages;
                for (uint256 mi; mi < multCount; ++mi) {
                    mult = _multipliers()[mi];
                    Tally memory t = _sweep();
                    console2.log(_tag(label, string.concat("stage", vm.toString(k)), 0, mult, true), _fmt(t));
                    accFailures += t.failure;
                    accBad += _violations(t, mult);
                }
            }
            _crank(30_000_000, 10_000);
            _fulfil(k);
        }
        return (accFailures, accBad, accStages);
    }

    /// @dev The ending has exactly six stages with work (0 to 5): a range must sweep every stage it covers, so a
    ///      broken fixture (an ending that starts late or ends early) cannot pass vacuously.
    function _cleanTerminal(uint256 pct, string memory label, uint256 from, uint256 to) internal {
        (, uint256 bad, uint256 stages) = _terminalStages(pct, label, 8, from, to);
        assertEq(bad, 0, "the end state never depends on a call's gas, and no configuration is vacuous");
        uint256 last = to < 6 ? to : 6;
        assertEq(stages, last > from ? last - from : 0, "every stage with work in the range was swept");
    }

    // Stages 0-2 and 3-5 of the ending, for each cost model. The second range runs past the last stage, so a
    // seventh stage with work would be swept and fail the stage count.
    function test_Sweep_terminal_stages_free_a() public { _cleanTerminal(0, "terminal free", 0, 3); }
    function test_Sweep_terminal_stages_free_b() public { _cleanTerminal(0, "terminal free", 3, 6); }
    function test_Sweep_terminal_stages_free_c() public { _cleanTerminal(0, "terminal free", 6, 10); }
    function test_Sweep_terminal_stages_need_min_over_1p2_a() public { _cleanTerminal(83, "terminal need=min/1.2", 0, 3); }
    function test_Sweep_terminal_stages_need_min_over_1p2_b() public { _cleanTerminal(83, "terminal need=min/1.2", 3, 6); }
    function test_Sweep_terminal_stages_need_min_over_1p2_c() public { _cleanTerminal(83, "terminal need=min/1.2", 6, 10); }
    function test_Sweep_terminal_stages_need_min_a() public { _cleanTerminal(100, "terminal need=min", 0, 3); }
    function test_Sweep_terminal_stages_need_min_b() public { _cleanTerminal(100, "terminal need=min", 3, 6); }
    function test_Sweep_terminal_stages_need_min_c() public { _cleanTerminal(100, "terminal need=min", 6, 10); }

    /// @notice Control: a coordinator costing ten times its request minimum. A refused request is retried by the
    ///         follow-up, so the end state stays the same: the sweep must still find no failure.
    function test_Control_terminal_stages_cost_above_minimum() public {
        (uint256 failures,,) = _terminalStages(1000, "terminal CONTROL need=10*min", 2, 0, 3);
        assertEq(failures, 0, "a refused request only defers the ending");
    }

    /// @notice Reach proof: the ending reaches the terminal request through the cost-bearing coordinator, the
    ///         ticket drain batches through the ticket module, and ends with the game over.
    function test_Reach_terminal_request_and_drain() public {
        _endingDue();
        _configure(100);
        vm.startStateDiffRecording();
        for (uint256 i; i < 20 && !game.gameOver(); ++i) {
            _crank(30_000_000, 10_000);
            _fulfil(i);
        }
        VmSafe.AccountAccess[] memory a = vm.stopAndReturnStateDiff();
        assertTrue(game.gameOver(), "the ending completed");
        bool requested;
        bool gameOverModule;
        uint256 drains;
        for (uint256 i; i < a.length; ++i) {
            if (a[i].reverted || a[i].data.length < 4) continue;
            bytes4 sel = bytes4(a[i].data);
            if (a[i].account == address(mockVRF) && sel == IVRFCoordinator.requestRandomWords.selector
                && a[i].kind == VmSafe.AccountAccessKind.Call) requested = true;
            if (a[i].account == ContractAddresses.GAME_GAMEOVER_MODULE
                && a[i].kind == VmSafe.AccountAccessKind.DelegateCall) gameOverModule = true;
            if (a[i].account == ContractAddresses.GAME_TICKET_MODULE
                && sel == IDegenerusGameTicketModule.runTicketWork_g1150.selector
                && a[i].kind == VmSafe.AccountAccessKind.DelegateCall) ++drains;
        }
        assertTrue(requested, "the terminal request reached the coordinator");
        assertTrue(gameOverModule, "the game-over module ran");
        assertGt(drains, 0, "a terminal ticket drain batch ran");
        console2.log(string.concat("reach: terminal request=", requested ? "1" : "0", " gameOverModule=",
            gameOverModule ? "1" : "0", " ticketDrainDelegatecalls=", vm.toString(drains)));
    }

    // ------------------------------------------------------------------------------------------------
    // (B) GNRUS redeem

    /// @dev Scenario 0: on-hand ETH + stETH cover the payout. 1: the payout also pulls the game's claimable (paid
    ///      in ETH). 2: GNRUS holds nothing on hand and the game pays its claimable in stETH, so the payout is
    ///      settled from the stETH balance read AFTER the claim (:400) and the read before it (:390) cannot matter.
    function _gnrusBurn(uint256 pct, string memory label)
        internal returns (uint256 failures, uint256 bad, uint256 s2Failures)
    {
        mode = 1;
        for (uint256 s; s < 3; ++s) {
            uint256 base = vm.snapshotState();
            _gnrusSeed(s);
            vm.etch(address(mockStETH), address(new GasBurnProxyMulti(IMPL_ST, GNRUS_READ * pct / 100, XFER * pct / 100,
                IStETH.transfer.selector, IStETH.approve.selector, IStETH.transferFrom.selector)).code);
            mult = 10_000;
            Tally memory t = _sweep();
            console2.log(_tag(label, s == 0 ? "on-hand" : (s == 1 ? "pulls-claimable-in-eth" : "pulls-claimable-in-steth"),
                0, 0, true), _fmt(t));
            failures += t.failure + t.noop;
            bad += _violations(t, 10_000) + t.noop;
            if (s == 2) s2Failures = t.failure + t.noop;
            vm.revertToStateAndDelete(base);
        }
    }

    function _gnrusSeed(uint256 s) private {
        burner = ALICE;
        burnTarget = ContractAddresses.GNRUS;
        vm.deal(burnTarget, s == 0 ? 3 ether : (s == 1 ? 1 ether : 0));
        if (s != 2) mockStETH.mint(burnTarget, s == 0 ? 3 ether : 1 ether);
        if (s != 0) {
            bytes memory real = address(game).code;
            vm.etch(address(game), type(GasRouteTerminalSeeder).runtimeCode);
            GasRouteTerminalSeeder(payable(address(game))).credit(game.walletIdOf_g3120(burnTarget), 10 ether);
            vm.etch(address(game), real);
            vm.deal(address(game), s == 1 ? 12 ether : 0);
            mockStETH.mint(address(game), s == 1 ? 10 ether : 12 ether);
        }
        uint256 supply = IGnrus(burnTarget).totalSupply();
        deal(burnTarget, ALICE, supply, true);
        burnData = abi.encodeWithSignature("burn(uint256)", supply);
    }

    function _cleanGnrus(uint256 pct, string memory label) internal {
        (, uint256 bad,) = _gnrusBurn(pct, label);
        assertEq(bad, 0, "a burn pays as with ample gas, or reverts; no vacuous configuration");
    }

    function test_Sweep_gnrus_redeem_read_free() public { _cleanGnrus(0, "gnrus-redeem free"); }
    function test_Sweep_gnrus_redeem_read_need_min_over_1p2() public { _cleanGnrus(83, "gnrus-redeem need=min/1.2"); }
    function test_Sweep_gnrus_redeem_read_need_min() public { _cleanGnrus(100, "gnrus-redeem need=min"); }

    /// @notice Positive control: a stETH read costing ten times its 100k minimum overruns its admission and
    ///         reads as zero. Scenario 2 isolates the read after the claim (:400): a burn that pays nothing.
    function test_Control_gnrus_redeem_read_cost_above_minimum() public {
        (uint256 f,, uint256 s2) = _gnrusBurn(1000, "gnrus-redeem CONTROL need=10*min");
        assertGt(f, 0, "the sweep sees the zero-read when the premise fails");
        assertGt(s2, 0, "the read after the claim (:400) decides the payout");
    }

    /// @notice Reach proof: in scenario 2 the burn reads GNRUS's stETH balance twice (before and after the claim)
    ///         and pays its holder in stETH.
    function test_Reach_gnrus_redeem_second_read() public {
        mode = 1;
        _gnrusSeed(2);
        vm.etch(address(mockStETH), address(new GasBurnProxyMulti(IMPL_ST, GNRUS_READ, XFER,
            IStETH.transfer.selector, IStETH.approve.selector, IStETH.transferFrom.selector)).code);
        uint256 ethBefore = ALICE.balance;
        vm.expectCall(address(mockStETH), abi.encodeWithSelector(IStETH.balanceOf.selector, burnTarget), 2);
        vm.prank(ALICE);
        (bool ok,) = burnTarget.call{gas: 20_000_000}(burnData);
        assertTrue(ok);
        assertGt(mockStETH.sharesOf(ALICE), 0, "paid in stETH after the claim");
        assertEq(ALICE.balance, ethBefore, "no ETH leg");
    }
}
