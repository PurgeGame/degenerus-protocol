// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {JackpotBattle} from "../../contracts/JackpotBattle.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MineFlipGas} from "../../contracts/libraries/MineFlipGas.sol";
import {MineFlipGasBounds as GasBounds} from "../../contracts/libraries/MineFlipGasBounds.sol";
import {GlamsterdamReprice} from "../helpers/GlamsterdamReprice.sol";
import {ColdFirstReprice} from "../helpers/ColdFirstReprice.sol";

/// @notice The dearest scheduled arming: a closed window with a day field and all four custom places
///         ended beside it, on a buffer whose slot list holds no word yet.
contract CustomBattleArmGas is DeployProtocol, ColdFirstReprice {
    uint256 private constant ALLOWANCE = 3_000_000;
    address private constant CREATOR = address(0xC4EA);

    function setUp() public {
        vm.fee(1 gwei);
        _deployProtocol();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        mockVRF.fundSubscription(1, 1_000 ether);
        vm.deal(address(game), 5_000 ether);
        vm.prank(ContractAddresses.OWNER_GOVERNANCE);
        JackpotBattle(address(crapsBattle)).setBattleCreator(CREATOR, true);
        _giveWalletId(CREATOR);
        _settle();
        vm.warp(_dayStart() + 1 days + 60);
        _settle();
    }

    function _dayStart() private view returns (uint256) {
        uint256 t = vm.getBlockTimestamp();
        return t - ((t - 82_620) % 1 days);
    }

    function _settle() private {
        for (uint256 i; i < 400; ++i) {
            (bool ok,) = address(game).call{gas: 15_000_000}(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (ok) continue;
            uint256 id = mockVRF.lastRequestId();
            (,, bool fulfilled) = mockVRF.pendingRequests(id);
            if (id == 0 || fulfilled) return;
            mockVRF.fulfillRandomWords(id, uint256(keccak256(abi.encode(id))));
        }
        revert("harness: work did not stop");
    }

    function _closed(uint256 customs) private returns (uint64[4] memory slots) {
        uint256 close = _dayStart() + 20 minutes;
        for (uint256 i; i < customs; ++i) {
            vm.prank(CREATOR);
            slots[i] = JackpotBattle(address(crapsBattle)).createBattle(100, 3, 5, 0, uint40(close), false, 0);
            vm.prank(ContractAddresses.GAME);
            coin.mintForGame_g152734(CREATOR, 1_000_000);
            vm.prank(CREATOR);
            crapsBattle.enterBattle(slots[i], 1, 1);
        }
        vm.warp(close);
    }

    function test_GlamsterdamArmWithFourEndedCustomBattles() public {
        bytes memory data = abi.encodeCall(JackpotBattle.runCrapsMaintenance_g10712, (ALLOWANCE));
        uint256[5] memory cold;
        bytes32[5] memory results;
        uint256 base = vm.snapshotState();
        for (uint256 k; k < 5; ++k) {
            uint64[4] memory slots = _closed(k);
            uint64 head = uint64(uint256(crapsBattle.currentDayIndex()) * 8 + 1);
            bytes memory result;
            (cold[k], result) = _coldFrame(address(crapsBattle), address(game), data, ALLOWANCE);
            assertTrue(abi.decode(result, (MineFlipGas.Result)).progressed, "arming commits work");
            results[k] = keccak256(result);
            assertGt(crapsBattle.slotIndexOf(head), 0, "the window is armed");
            for (uint256 i; i < k; ++i) {
                assertEq(crapsBattle.slotIndexOf(slots[i]), crapsBattle.slotIndexOf(head), "with every ended custom battle");
            }
            assertTrue(vm.revertToState(base));
        }
        for (uint256 k; k < 5; ++k) {
            _closed(k);
            GlamsterdamReprice.Result memory r = this.coldFirstReplay(address(crapsBattle), address(game), data,
                ALLOWANCE, cold[k], results[k]);
            _report(string.concat("arm_with_customs_", vm.toString(k)), r, GasBounds.CRAPS_ARM_GAS_MAX);
            assertLe(r.osakaExec, GasBounds.CRAPS_ARM_GAS_MAX, "Osaka");
            assertLe(r.glamsterdamExec + r.stateGas, GasBounds.CRAPS_ARM_GAS_MAX, "Glamsterdam");
            _assertPessimal(r, GasBounds.CRAPS_ARM_GAS_MAX);
            assertTrue(vm.revertToState(base));
        }
    }

    /// @dev One arming never happens without the whole step's gas, so no ended battle is left behind.
    /// forge-config: default.fuzz.runs = 64
    function testFuzz_ShortGasArmsAllOrNothing(uint256 allowance) public {
        uint64[4] memory slots = _closed(4);
        allowance = bound(allowance, 0, 2_000_000);
        uint64 head = uint64(uint256(crapsBattle.currentDayIndex()) * 8 + 1);
        vm.prank(address(game));
        JackpotBattle(address(crapsBattle)).runCrapsMaintenance_g10712{gas: allowance + 100_000}(allowance);
        for (uint256 i; i < 4; ++i) {
            assertEq(crapsBattle.slotIndexOf(slots[i]), crapsBattle.slotIndexOf(head), "all or nothing");
        }
    }
}
