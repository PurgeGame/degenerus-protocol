// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {CrapsHighReserveCases} from "./CrapsHighReserveCases.sol";
import {JackpotTableHarness} from "./JackpotTableHarness.sol";

/// @dev The same cases with the build's own dice engine. Builds under every profile.
contract CrapsHighReserveRealDiceTest is CrapsHighReserveCases {
    function _newTable() internal override returns (JackpotTableHarness) {
        return new JackpotTableHarness();
    }
}
