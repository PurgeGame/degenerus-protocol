// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "../helpers/DeployProtocol.sol";
import {DegenesisWeekOpening} from "../helpers/DegenesisWeekOpening.sol";
import {GameFSMInvariant} from "./GameFSM.inv.t.sol";

/// @title GameFSMDegenesisTurbo -- the game FSM invariants after a real Degenesis week (turbo launch)
/// @notice Deploys on day index 1, plays a busy Degenesis week whose next pool closes above 50 ETH, so
///         the index-9 request latches the turbo and level 1 plays its one-day jackpot; then the base
///         suite's scripted opening and campaign run on that game. Adds: nothing reopens the sale.
contract GameFSMDegenesisTurbo is GameFSMInvariant, DegenesisWeekOpening {
    function _deployTimestamp() internal pure virtual override(DeployProtocol, DegenesisWeekOpening) returns (uint256) {
        return DEPLOY_TS_DEGENESIS;
    }

    function _turbo() internal pure virtual returns (bool) {
        return true;
    }

    function _acc(string memory k, uint256 v) internal virtual override returns (uint256) {
        return super._acc(string.concat(_turbo() ? "DGT_" : "DGN_", k), v);
    }

    function _openGame() internal override {
        _degenesisWeek(_turbo());
    }

    /// @notice After the period nothing reopens or appends to the sale, whatever the FSM does.
    function invariant_degenesisSaleStaysClosed() public view {
        _assertSaleStaysClosed();
    }
}

/// @title GameFSMDegenesisNoTurbo -- the same, after a week whose next pool closes below 50 ETH
/// @notice No turbo at the index-9 request: level 0 continues and the scripted opening raises the level
///         through ordinary play.
contract GameFSMDegenesisNoTurbo is GameFSMDegenesisTurbo {
    function _turbo() internal pure override returns (bool) {
        return false;
    }
}
