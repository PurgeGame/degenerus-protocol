// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DegenesisDeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {Vm} from "forge-std/Vm.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @notice Gas of the miner's daily request, completion certificate and terminal entry.
contract LogicalDaysGasTest is DegenesisDeployProtocol {
    address private player = address(0xA11CE);

    function setUp() public {
        _deployProtocol(false);
        mockVRF.fundSubscription(1, 1_000 ether);
        _giveWalletId(player);
    }

    function measure(address to, address caller, bytes calldata input) external returns (uint256 used) {
        require(msg.sender == address(this));
        bool trace = vm.envOr("LDAYS_SLOT_TRACE", false);
        if (trace) vm.startStateDiffRecording();
        vm.prank(caller);
        (bool ok, bytes memory result) = to.call(input);
        used = vm.lastCallGas().gasTotalUsed;
        if (trace) {
            Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
            emit log_named_bytes("slot_accesses", abi.encode(to, input, accesses));
        }
        if (!ok) assembly ("memory-safe") { revert(add(result, 32), mload(result)) }
    }

    function test_FreshDailyRequest() public {
        vm.warp(block.timestamp + 1 days);
        uint256 used = this.measure(address(game), player, abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
        assertTrue(game.rngLocked());
        emit log_named_uint("fresh_daily_request", used);
    }

    function test_PostDegenesisDailyRequest() public {
        // Same production request with the sale already closed; no bonus timestamp write.
        uint256 header = uint256(vm.load(address(game), bytes32(0)));
        header = (header & ~(uint256(0xffffff) << 24)) | (uint256(9) << 24);
        header = (header & ~(uint256(0xff) << 216)) | (uint256(7) << 216);
        vm.store(address(game), bytes32(0), bytes32(header));
        uint256 cf = uint256(vm.load(address(coinflip), bytes32(uint256(4))));
        vm.store(address(coinflip), bytes32(uint256(4)), bytes32((cf & ~(uint256(0xffffff) << 176)) | (uint256(9) << 176)));
        // Baseline daily eligibility still follows the calendar day.
        vm.warp((uint256(9) + ContractAddresses.DEPLOY_DAY_BOUNDARY) * 1 days + 82_621);
        uint8 requestAction = 16;
        for (uint256 i; i < 100 && game.nextMinerAction() != requestAction; ++i) {
            game.mineRun(type(uint32).max);
        }
        assertEq(game.nextMinerAction(), requestAction, "prepare the request without consuming it");
        emit log_named_uint("post_degenesis_request", this.measure(address(game), player,
            abi.encodeWithSignature("mineRun(uint32)", uint32(0))));
        assertTrue(game.rngLocked());
    }

    function test_CompletionCertificate() public {
        // An authenticated published and fully drained daily read, with the daily phase unlocked.
        uint256 header = uint256(vm.load(address(game), bytes32(0)));
        header = (header & ~(uint256(0xffffff) << 24)) | (uint256(2) << 24);
        header |= (uint256(1) << 192) | (uint256(1) << 232) | (uint256(1) << 255);
        header &= ~((uint256(1) << 248) | (uint256(1) << 254) | (uint256(0xff) << 152));
        vm.store(address(game), bytes32(0), bytes32(header));
        vm.store(address(game), bytes32(uint256(3)), bytes32(uint256(777)));
        uint256 session = uint256(vm.load(address(game), bytes32(GameSlots.RNG_REQUEST_DAY)));
        session = (session & ~uint256(0xffffffff)) | 2;
        session = (session & ~(uint256(0xffffff) << 216)) | (uint256(2) << 216);
        vm.store(address(game), bytes32(GameSlots.RNG_REQUEST_DAY), bytes32(session));
        vm.warp(block.timestamp + 1 days);
        emit log_named_uint("completion_certificate", this.measure(address(game), player, abi.encodeWithSignature("mineRun(uint32)", uint32(0))));
        assertTrue(game.rngComplete());
    }

    function test_TerminalEntry() public {
        vm.warp(block.timestamp + 1 days);
        game.mineRun(0);
        assertTrue(game.rngLocked());
        vm.warp(block.timestamp + 14 days);
        emit log_named_uint("terminal_entry", this.measure(address(game), player, abi.encodeWithSignature("mineRun(uint32)", uint32(0))));
        assertTrue(game.livenessTriggered());
    }
}
