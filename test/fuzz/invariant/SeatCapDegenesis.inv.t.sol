// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {DeployProtocol} from "../helpers/DeployProtocol.sol";
import {DegenesisWeekOpening} from "../helpers/DegenesisWeekOpening.sol";
import {SeatCapInvariant} from "./SeatCap.inv.t.sol";

/// @title SeatCapDegenesis -- the AFKing seat bound after a real Degenesis week (turbo launch)
contract SeatCapDegenesis is SeatCapInvariant, DegenesisWeekOpening {
    function _deployTimestamp() internal pure override(DeployProtocol, DegenesisWeekOpening) returns (uint256) {
        return DEPLOY_TS_DEGENESIS;
    }

    /// @dev Own counter keys, so the coverage and non-vacuity floors count this suite's runs, not the parent's.
    function _counterKey(string memory k) internal pure override returns (string memory) {
        return string.concat("DGT_", k);
    }

    function _openGame() internal override {
        _degenesisWeek(true);
    }
}
