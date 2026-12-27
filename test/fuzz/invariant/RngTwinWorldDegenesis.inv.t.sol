// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "../helpers/DeployProtocol.sol";
import {DegenesisWeekOpening} from "../helpers/DegenesisWeekOpening.sol";
import {RngTwinReport} from "../handlers/RngTwinHandler.sol";
import {RngTwinWorld} from "./RngTwinWorld.inv.t.sol";

/// @title RngTwinWorldDegenesis -- property (t) of RngTwinWorld after a real Degenesis week (turbo launch)
/// @notice The modes are those of RngTwinWorld: the identity tier, the integrity checks and the
///         floors fail in every mode; the amount tier is reported by default and fails under
///         RNGTWIN_STRICT=true. A big campaign: this file with the other two RngTwinWorld files,
///         under FOUNDRY_PROFILE=deep or with raised inline numbers.
contract RngTwinWorldDegenesis is RngTwinWorld, DegenesisWeekOpening {
    function _deployTimestamp() internal pure override(DeployProtocol, DegenesisWeekOpening) returns (uint256) {
        return DEPLOY_TS_DEGENESIS;
    }

    function _counterKey(string memory k) internal pure override returns (string memory) {
        return string.concat("TWD_", k);
    }

    function _openGame() internal override {
        _degenesisWeek(true);
    }

    /// @dev This fixture's words give the foil probe no 4+ match.
    function _minLocatedFoilMatches() internal pure override returns (uint256) {
        return 0;
    }

    /// @dev Inline config is not inherited: the budget is stated on this suite.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 64
    /// forge-config: deep.invariant.runs = 64
    /// forge-config: deep.invariant.depth = 96
    function invariant_anyInputSafety() public override {
        super.invariant_anyInputSafety();
    }

    /// @dev The scripted daily window starts from the genesis fixture (level 0), which this suite
    ///      does not.
    function test_TwinWindowWithDoorsMatches() public override {
        vm.skip(true);
    }

    /// @dev Non-vacuity at the CI budget (16 runs of 64 calls), set well under the measured campaign.
    function _twinFloors() internal pure override returns (RngTwinReport.Floors memory f) {
        f.runs = 16;
        f.windows = 400;
        f.doorsBefore = 200;
        f.doorsAfter = 200;
        f.doorsMid = 50;
        f.twinnedPct = 50;
        f.claims = 30;
        f.families = 0x3033a;
        f.familyWindows = 40;
    }
}
