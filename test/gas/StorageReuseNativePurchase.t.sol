// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {PurchaseDailyLevelOneSaturated} from "./PurchaseDailyWorstCase.t.sol";

/// @dev The saturated level-one draw tests at a high day index.
contract StorageReuseNativePurchaseTest is PurchaseDailyLevelOneSaturated {
    function _purchaseFixtureDay() internal pure override returns (uint24) { return 21_000; }
}
