// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {AdvanceCenturyDiverseDestinations} from "./AdvanceCenturyConsolidationGas.t.sol";

/// @dev The inherited century cases at a late logical day with the Vault history mode on.
contract StorageReuseNativeCenturyContext is AdvanceCenturyDiverseDestinations {
    function _centuryDay() internal pure override returns (uint24) { return 21_000; }
    function _vaultHistoryMode() internal pure override returns (uint8) { return 1; }
}
