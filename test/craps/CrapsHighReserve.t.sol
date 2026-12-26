// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {CrapsHighReserveCases} from "./CrapsHighReserveCases.sol";
import {JackpotTableHarness} from "./JackpotTableHarness.sol";
import {MockableJackpotTableHarness} from "./MockableJackpotTableHarness.sol";
import {CrapsEngine} from "../../contracts/CrapsEngine.sol";
import {Craps} from "../../contracts/Craps.sol";

contract CrapsHighReserveTest is CrapsHighReserveCases {
    /// @dev Busts isolate the reserve from engine returns and unrelated progressive awards.
    function _newTable() internal override returns (JackpotTableHarness) {
        Craps.SlipResult memory bust;
        vm.mockCall(address(0xC6A6), abi.encodeWithSelector(CrapsEngine.settleBattle.selector), abi.encode(bust));
        return new MockableJackpotTableHarness();
    }
}
