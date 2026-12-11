// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Vm, VmSafe} from "forge-std/Vm.sol";
import {DegenerusGame} from "../../contracts/DegenerusGame.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {GlamsterdamReprice} from "../helpers/GlamsterdamReprice.sol";
import {PessimalRaise} from "../helpers/PessimalRaise.sol";
import {SourceConstant} from "../helpers/SourceConstant.sol";

/// @dev Uses the actual Game runtime and a fixed cold-storage callback fixture.
///      Constructor, coordinator bookkeeping and purchase setup are outside the measurement.
contract StackSpillCallbackGasTest is Test {
    address private constant TARGET = address(0x1000);
    address private constant COORDINATOR = address(0x2000);
    uint256 private constant REQUEST = 123;
    uint256 private constant WORD = 123456789;
    uint256 private constant FLAGS = (uint256(1) << 254) | (uint256(1) << 152);
    DegenerusGame private game;

    function setUp() public {
        vm.etch(TARGET, vm.getDeployedCode("DegenerusGame.sol:DegenerusGame"));
        game = DegenerusGame(payable(TARGET));
        vm.store(TARGET, bytes32(GameSlots.VRF_COORDINATOR),
            bytes32(uint256(uint160(COORDINATOR)) | (REQUEST << (8 * GameSlots.VRF_REQUEST_ID_OFFSET))));
        vm.store(TARGET, bytes32(0), bytes32(FLAGS));
        vm.store(TARGET, bytes32(GameSlots.RNG_WORD_CURRENT), bytes32(uint256(1)));
    }

    function _fulfill(uint256 request) private returns (uint256) {
        uint256[] memory words = new uint256[](1);
        words[0] = WORD;
        vm.prank(COORDINATOR);
        game.rawFulfillRandomWords(request, words);
        Vm.Gas memory measured = vm.lastCallGas();
        uint256 intrinsic;
        if (vm.envOr("FOUNDRY_ISOLATE", false)) {
            bytes memory data = abi.encodeCall(game.rawFulfillRandomWords, (request, words));
            intrinsic = 21_000;
            for (uint256 i; i < data.length; ++i) intrinsic += data[i] == 0 ? 4 : 16;
        }
        return measured.gasTotalUsed - intrinsic;
    }

    function test_FulfillmentGasPin() public {
        // Cold callback execution only; calldata intrinsic gas is outside this frame.
        assertEq(_fulfill(REQUEST), 8_158, "callback execution gas changed");
        assertEq(uint256(vm.load(TARGET, bytes32(uint256(3)))), WORD);
        assertEq(uint256(vm.load(TARGET, bytes32(0))), FLAGS);
    }

    /// @notice The callback's one SSTORE overwrites the never-zero waiting sentinel, so it creates no
    ///         slot: Glamsterdam adds only the first-change repricing to the cold Osaka frame.
    function test_FulfillmentGlamsterdamFitsCallbackLimit() public {
        uint256 snap = vm.snapshotState();
        uint256 osaka = _fulfill(REQUEST);
        assertTrue(vm.revertToState(snap));
        assertEq(uint256(vm.load(TARGET, bytes32(GameSlots.RNG_WORD_CURRENT))), 1, "waiting sentinel");
        vm.startStateDiffRecording();
        _fulfill(REQUEST);
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        uint256 count;
        for (uint256 i; i < acc.length; ++i) {
            if (acc[i].account == address(vm)) continue;
            acc[count++] = acc[i];
        }
        assembly ("memory-safe") { mstore(acc, count) }
        GlamsterdamReprice.Result memory r = GlamsterdamReprice.reprice(osaka, acc, TARGET);
        // DegenerusGameGameOverModule.VRF_CALLBACK_GAS_LIMIT (private), the callback gas wired at
        // deployment; a governance rotation passes its own limit.
        uint256 limit = SourceConstant.read("contracts/modules/DegenerusGameGameOverModule.sol",
            "uint32 private constant VRF_CALLBACK_GAS_LIMIT = ");
        emit log_named_uint("osaka", osaka);
        emit log_named_uint("glamsterdam_exec", r.glamsterdamExec);
        emit log_named_uint("glamsterdam_state", r.stateGas);
        emit log_named_uint("glamsterdam_total", r.glamsterdamExec + r.stateGas);
        emit log_named_uint("bound", limit);
        PessimalRaise.check("vrf_fulfillment", "VRF_CALLBACK_GAS_LIMIT", limit, osaka,
            r.glamsterdamExec + r.stateGas, PessimalRaise.raise(osaka, acc, TARGET));
        assertEq(r.sstores, 1, "one callback SSTORE");
        assertEq(r.newSlots, 0, "the callback creates no slot");
        assertEq(r.stateGas, 0, "no state gas");
        assertLe(r.glamsterdamExec + r.stateGas, limit, "Glamsterdam callback fits VRF_CALLBACK_GAS_LIMIT");
    }

    function test_StaleRequestGasPin() public {
        assertEq(_fulfill(REQUEST + 1), 3_136, "stale callback execution gas changed");
        assertEq(uint256(vm.load(TARGET, bytes32(uint256(3)))), 1);
        assertEq(uint256(vm.load(TARGET, bytes32(0))), FLAGS);
    }
}
