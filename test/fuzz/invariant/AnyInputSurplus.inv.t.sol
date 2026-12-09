// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {AnyInputSafety} from "./AnyInputSafety.inv.t.sol";

/// @title AnyInputSurplus -- the any-input campaign on a Game that holds a yield surplus
/// @notice The base fixture has no surplus, so its surplus ledger (property (h)) holds with both
///         yield sinks idle. Here the Game starts with stETH outside its ledgers, as accrued Lido
///         yield would leave it, so the yield split runs at level transitions and the ledger must
///         balance against the amounts it logs.
contract AnyInputSurplus is AnyInputSafety {
    uint256 internal constant SEEDED_SURPLUS = 40 ether;

    /// @dev Own counter keys, so the coverage and non-vacuity floors count this suite's runs, not the parent's.
    function _counterKey(string memory k) internal pure override returns (string memory) {
        return string.concat("SPL_", k);
    }

    function setUp() public override {
        super.setUp();
        handler.surplusSeed(SEEDED_SURPLUS);
        startTotal = _trackedTotal();
        delete trackedStart;
        _recordTrackedStart();
    }

    /// @dev Inline config is not inherited, so the base suite's budgets are restated here.
    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 100
    /// forge-config: deep.invariant.runs = 256
    /// forge-config: deep.invariant.depth = 128
    function invariant_anyInputSafety() public override {
        super.invariant_anyInputSafety();
    }

    function _assertSurplusSinks() internal view override {
        assertGt(vm.envOr(_counterKey("ANY_SURPLUS_LOGGED"), uint256(0)), 0, "vacuous: no yield sink ever spent surplus");
    }

    /// @notice The fixture's surplus is exactly the seeded amount.
    function test_FixtureHoldsTheSeededSurplus() public view {
        assertEq(handler.signedSurplus(), int256(SEEDED_SURPLUS), "surplus is the seed");
        assertEq(game.yieldPoolView(), SEEDED_SURPLUS, "the Game reports the same surplus");
    }
}
