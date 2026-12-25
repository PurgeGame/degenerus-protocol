// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {ColdTerminalFixture} from "./AdvanceColdTerminalGas.t.sol";
import {DegenerusGame} from "../../contracts/DegenerusGame.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MineFlipGas} from "../../contracts/libraries/MineFlipGas.sol";
import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {DeadVrfGasSeeder} from "./DeadVrfEndingGas.t.sol";
import {MinerloopGasProbe} from "../helpers/MinerloopGasProbe.sol";
import {GlamsterdamReprice} from "../helpers/GlamsterdamReprice.sol";
import {GameSlotKeys} from "../helpers/GameSlots.sol";
import {PeripheralSlots} from "../helpers/PeripheralSlots.sol";
import {MineFlipGasBounds as GasBounds} from "../../contracts/libraries/MineFlipGasBounds.sol";

contract TerminalSetupNativeHost is DegenerusGame {
    function nativeTerminalSetup(uint256 allowance) external {
        (bool ok, bytes memory reason) = ContractAddresses.GAME_GAMEOVER_MODULE.delegatecall(
            abi.encodeWithSignature("runGameOverAdvance(uint24,uint24,uint256)", _wallDay(), level,
                MineFlipGas.budget(allowance, 10_000, true)));
        if (!ok) assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
    }
}

/// @dev Normal-ending fixture: 30 paid deities (no refunds on a normal ending) and full trait
/// buckets. The budget retains the bounded balance-read reserve and can admit
/// later jackpot work. Native opcode/call traces separate setup from that work.
contract TerminalSetupNativeGasTest is ColdTerminalFixture {
    function _fresh() internal pure override returns (bool) { return false; }

    function test_NativeTerminalSetupWithThirtyPaidDeities() public {
        assertFalse(game.gameOver(), "setup not yet run");
        vm.etch(address(game), type(TerminalSetupNativeHost).runtimeCode);
        TerminalSetupNativeHost host = TerminalSetupNativeHost(payable(address(game)));
        vm.cool(address(game));
        vm.cool(ContractAddresses.GAME_GAMEOVER_MODULE);
        vm.cool(address(mockStETH));
        vm.cool(address(sdgnrs));
        vm.cool(address(coinflip));
        vm.recordLogs();
        host.nativeTerminalSetup(2_000_000);
        uint256 used = vm.lastCallGas().gasTotalUsed;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 refunds;
        uint256 winners;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == keccak256("DeityPassRefundsSettled(uint256)")) refunds += abi.decode(logs[i].data, (uint256));
            if (logs[i].topics[0] == keccak256("JackpotEthWin(uint32,uint24,uint16,uint256,uint256)")) ++winners;
        }
        assertTrue(game.gameOver(), "setup latches ending");
        assertEq(refunds, 0, "a normal ending refunds no deity pass");
        assertGt(winners, 0, "trace includes the separate jackpot worker");
        assertLt(used, 10_000_000, "combined setup and admitted draw fit");
        emit log_named_uint("terminal_setup_and_admitted_draw", used);
    }
}

/// @dev Deterministic-ending setup at level 9: paid deities up to the 32-deity cap, the Degenesis
///      split already done (its addition is DEGENESIS_TERMINAL_GAS, measured in DegenesisGas), and a
///      Vault budget and sDGNRS AFKing funding to release.
contract TerminalSetupWorstSeeder is DeadVrfGasSeeder {
    function seedWorstSetup() external returns (uint32[] memory paid) {
        uint256 n = 32 - _deityCount();
        paid = new uint32[](n);
        for (uint256 i; i < n; ++i) {
            uint32 id = _seedDeity(address(uint160(0xD3170000 + i)));
            deityPassPricePaid[id] = 20 ether;
            paid[i] = id;
        }
        degenesisClosed = uint8(DEGENESIS_DAYS);
        degenesisVaultBudget = 1 ether;
        balancesPacked[SDGNRS_WALLET_ID] += uint256(1 ether) << 128;
        claimablePool += 2 ether;
    }

    /// @dev The tally paused before its 256-bucket scan; no bucket of the terminal level is created,
    ///      so the scan's whole effect is the stage moving to 3 (created count and traits stay 0).
    function finishEmptyScan() external {
        require(deadTallyStage == 2, "tally paused before the scan");
        deadTallyStage = 3;
    }

    function setupState() external view returns (uint8 stage, uint256 deities) {
        return (deadTallyStage, _deityCount());
    }
}

/// @notice TERMINAL_SETUP admits the terminal drain's setup (with DEGENESIS_TERMINAL_GAS for the
///         Degenesis split, under TERMINAL_TAIL). Its costliest reachable shape is the deterministic
///         ending below level 10: the settling sDGNRS redemption batch resolves at the flat ending
///         roll, every paid deity of the full 32 is refunded into its claimable word, the Vault budget
///         and sDGNRS AFKing funding leave claimablePool, the terminal burns and tombstone run, the
///         pools clear, and the pot is fixed. The normal ending refunds nothing and hands its draw to
///         separately admitted jackpot work. The measured call is the whole terminal step after a
///         finished tally (its prelude included), cold.
contract TerminalSetupBoundGasTest is DeployProtocol, MinerloopGasProbe {
    uint32[] private paid;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 4000 days);
        vm.deal(address(game), 5000 ether);
        bytes memory code = address(game).code;
        vm.etch(address(game), type(TerminalSetupWorstSeeder).runtimeCode);
        TerminalSetupWorstSeeder s = TerminalSetupWorstSeeder(payable(address(game)));
        s.seedDeadStall(9);
        paid = s.seedWorstSetup();
        vm.etch(address(game), code);
        _seedSettlingRedemption();
        // The first terminal step latches the level and the deterministic ending and runs the
        // empty queue stages; its 2M allowance refuses the 256-bucket scan (TERMINAL_TALLY_FINAL).
        vm.etch(address(game), type(TerminalSetupNativeHost).runtimeCode);
        TerminalSetupNativeHost(payable(address(game))).nativeTerminalSetup(2_000_000);
        vm.etch(address(game), type(TerminalSetupWorstSeeder).runtimeCode);
        s.finishEmptyScan();
        (uint8 stage, uint256 deities) = s.setupState();
        vm.etch(address(game), type(TerminalSetupNativeHost).runtimeCode);
        assertEq(stage, 3, "the tally finished before the measured setup");
        assertEq(deities, 32, "the deity list is full");
        assertFalse(game.gameOver(), "the setup has not run");
    }

    /// @dev sDGNRS storage (slot 0: supply | reserve | open batch id; slot 6 bits 128..159: the
    ///      settling batch; slots 10 + 2 * parity and the next: the batch) holds a closed, unresolved
    ///      batch, as a close leaves it.
    function _seedSettlingRedemption() private {
        address s = address(sdgnrs);
        uint256 w0 = uint256(vm.load(s, bytes32(0)));
        uint256 id = w0 >> 224;
        uint256 supply = uint128(w0);
        uint256 reserve = uint96(w0 >> 128) + 1 ether;
        vm.store(s, bytes32(0), bytes32(supply | (reserve << 128) | ((id + 1) << 224)));
        uint256 w6 = uint256(vm.load(s, bytes32(uint256(6))));
        vm.store(s, bytes32(uint256(6)), bytes32((w6 & ~(uint256(type(uint32).max) << 128)) | (id << 128)));
        uint256 base = 10 + 2 * (id & 1);
        vm.store(s, bytes32(base), bytes32(uint256(1e18) | (uint256(1 ether) << 80)));
        vm.store(s, bytes32(base + 1), bytes32(uint256(0.5 ether) | (id << 224)));
        assertEq(sdgnrs.pendingRedemptionEthValue(), reserve, "seeded reserve");
    }

    function test_ColdDeadEndingSetupFitsTerminalSetup() public {
        // Every refund credits a registered deity's claimable word, which registration seeds with
        // the 1-wei sentinel that no debit removes (_registerWallet, _spendClaimable).
        for (uint256 i; i < paid.length; ++i) _neverEmpty(address(game), GameSlotKeys.balances(paid[i]));
        // The settling batch the dead ending resolves holds tokens and its id.
        _declareRedemptionBatches();
        // Below level 30 the wrapper still holds the unvested DGNRS that burnAtGameOver burns, so the
        // DGNRS supply and the sDGNRS balance backing it are nonzero.
        _neverEmpty(address(dgnrs), bytes32(PeripheralSlots.DGN_TOTAL_SUPPLY));
        _neverEmpty(address(sdgnrs), _mapSlot(uint256(uint160(address(dgnrs))), PeripheralSlots.SD_BALANCE_OF));
        (GlamsterdamReprice.Result memory r,) = _probe(address(game), address(this),
            abi.encodeCall(TerminalSetupNativeHost.nativeTerminalSetup, (uint256(3_000_000))), 10_000_000);
        assertTrue(game.gameOver(), "the setup latched the ending");
        assertGt(game.claimableWinningsOf(address(uint160(0xD3170000))), 0, "deities were refunded");
        _report("terminal_setup_dead_32_deities", r, GasBounds.TERMINAL_SETUP);
        emit log_named_uint("new_slots", r.newSlots);
        assertLe(r.osakaExec, GasBounds.TERMINAL_SETUP, "Osaka terminal setup exceeds TERMINAL_SETUP");
        assertLe(r.glamsterdamExec + r.stateGas, GasBounds.TERMINAL_SETUP,
            "Glamsterdam terminal setup exceeds TERMINAL_SETUP");
        _assertPessimal(r, GasBounds.TERMINAL_SETUP);
        assertLt(GasBounds.TERMINAL_SETUP + GasBounds.DEGENESIS_TERMINAL_GAS + GasBounds.TERMINAL_TAIL, 10_000_000,
            "terminal setup checkpoint under 10M");
    }
}
