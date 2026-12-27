// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "../helpers/DeployProtocol.sol";
import {DegenesisWeekOpening} from "../helpers/DegenesisWeekOpening.sol";
import {WalletIdTruthInvariant} from "./WalletIdTruth.inv.t.sol";

/// @title WalletIdTruthDegenesisWeek -- the wallet-ID truth after a real Degenesis week (turbo launch)
/// @notice Every log from Game construction on, the whole sale included, reaches the handler's registry
///         ghost: the opening keeps the suite's recording. The registry starts with the sale's buyers.
contract WalletIdTruthDegenesisWeek is WalletIdTruthInvariant, DegenesisWeekOpening {
    function _deployTimestamp() internal pure override(DeployProtocol, DegenesisWeekOpening) returns (uint256) {
        return DEPLOY_TS_DEGENESIS;
    }

    function _dgwKeepLogs() internal pure override returns (bool) {
        return true;
    }

    /// @dev Own counter keys, so the coverage and non-vacuity floors count this suite's runs, not the parent's.
    function _counterKey(string memory k) internal pure override returns (string memory) {
        return string.concat("DGT_", k);
    }

    function _openGame() internal override {
        _degenesisWeek(true);
    }
}
