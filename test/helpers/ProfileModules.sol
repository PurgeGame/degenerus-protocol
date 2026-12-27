// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

// Generated selected worker runtimes for standalone fixtures; no storage initialization.
import {Vm} from "forge-std/Vm.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {DegenerusGameEndgameModule} from "../../contracts/modules/DegenerusGameEndgameModule.sol";
import {DegenerusGameDecimatorModule} from "../../contracts/modules/DegenerusGameDecimatorModule.sol";
import {DegenerusGameDailyModule} from "../../contracts/modules/DegenerusGameDailyModule.sol";
import {DegenerusGamePassModule} from "../../contracts/modules/DegenerusGamePassModule.sol";
import {DegenerusGameBoxModule} from "../../contracts/modules/DegenerusGameBoxModule.sol";

library ProfileModules {
    function installGame(Vm vm) internal {
        vm.etch(ContractAddresses.GAME_MINT_MODULE, vm.getDeployedCode("DegenerusGameEndgameModule.sol:DegenerusGameEndgameModule"));
        vm.etch(ContractAddresses.GAME_DECIMATOR_MODULE, vm.getDeployedCode("DegenerusGameDecimatorModule.sol:DegenerusGameDecimatorModule"));
        vm.etch(ContractAddresses.GAME_ADVANCE_MODULE, vm.getDeployedCode("DegenerusGameDailyModule.sol:DegenerusGameDailyModule"));
        vm.etch(ContractAddresses.GAME_WHALE_MODULE, vm.getDeployedCode("DegenerusGamePassModule.sol:DegenerusGamePassModule"));
        vm.etch(ContractAddresses.GAME_LOOTBOX_MODULE, vm.getDeployedCode("DegenerusGameBoxModule.sol:DegenerusGameBoxModule"));
    }
    function installCraps(Vm vm) internal {
    }
}
