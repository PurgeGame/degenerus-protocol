// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "../helpers/DeployProtocol.sol";
import {DegenesisWeekOpening} from "../helpers/DegenesisWeekOpening.sol";
import {AnyInputSafety} from "./AnyInputSafety.inv.t.sol";

/// @title AnyInputSafetyDegenesis -- any-input safety, conservation and liveness after a real Degenesis
///        week (turbo launch)
/// @notice The base suite's fixture (actors, deities, bystander, custom battle, loans, auto-rebuy) is built
///         on the game a busy sale left at level 1; the campaign then runs every door, including the two
///         Degenesis buy doors, which refuse after the sale.
contract AnyInputSafetyDegenesis is AnyInputSafety, DegenesisWeekOpening {
    function _deployTimestamp() internal pure override(DeployProtocol, DegenesisWeekOpening) returns (uint256) {
        return DEPLOY_TS_DEGENESIS;
    }

    /// @dev Own counter keys, so the coverage and non-vacuity floors count this suite's runs, not the parent's.
    function _counterKey(string memory k) internal pure virtual override returns (string memory) {
        return string.concat("DGT_", k);
    }

    function _openGame() internal override {
        _degenesisWeek(true);
    }

    /// @dev Inline config is not inherited, so the base suite's budgets are restated here.
    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 100
    /// forge-config: deep.invariant.runs = 256
    /// forge-config: deep.invariant.depth = 128
    function invariant_anyInputSafety() public virtual override {
        super.invariant_anyInputSafety();
    }

    /// @dev This fixture's words give the foil probe no 4+ match.
    function _minLocatedFoilMatches() internal pure override returns (uint256) {
        return 0;
    }
}
