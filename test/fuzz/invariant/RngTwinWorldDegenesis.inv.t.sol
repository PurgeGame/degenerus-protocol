// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {AnyInputSafetyDegenesis} from "./AnyInputSafetyDegenesis.inv.t.sol";
import {AnyInputHandler} from "../handlers/AnyInputHandler.sol";
import {RngTwinHandler, RngTwinReport} from "../handlers/RngTwinHandler.sol";
import {twinSelectors} from "./RngTwinWorld.inv.t.sol";

/// @title RngTwinWorldDegenesis -- property (t) of RngTwinWorld after a real Degenesis week (turbo launch)
/// @notice The modes are those of RngTwinWorld: the identity tier, the integrity checks and the
///         floors fail in every mode; the amount tier is reported by default and fails under
///         RNGTWIN_STRICT=true. A big campaign: this file with the other two RngTwinWorld files,
///         under FOUNDRY_PROFILE=deep or with raised inline numbers.
contract RngTwinWorldDegenesis is AnyInputSafetyDegenesis {
    function _counterKey(string memory k) internal pure override returns (string memory) {
        return string.concat("TWD_", k);
    }

    function _makeHandler() internal override returns (AnyInputHandler) {
        return new RngTwinHandler(game, mockVRF, mockStETH, actors, BYSTANDER, bystanderSeat, dgve, dgvf, _counterKey(""));
    }

    function _selectors() internal pure override returns (bytes4[] memory) {
        return twinSelectors(super._selectors());
    }

    /// @dev The base door floors are measured on the base door table. The twin table trades most
    ///      whole-day drives for single day-start calls, so a campaign covers fewer days and that
    ///      measurement does not carry over; RngTwinReport.floors states this suite's own.
    function _requiredDoors(uint256 n) internal pure override returns (bool[] memory) {
        return new bool[](n);
    }

    /// @dev Inline config is not inherited: the budget is stated on this suite.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 64
    /// forge-config: deep.invariant.runs = 64
    /// forge-config: deep.invariant.depth = 96
    function invariant_anyInputSafety() public override {
        _checkSolvency();
        _followFlipFloor();
        _checkBystander();
        _checkConservation();
        _checkClaimablePoolIdentity();
        _checkEndings();
        _checkGuided();
        _checkSurplusLedger();
        RngTwinReport.check(RngTwinHandler(address(handler)));
    }

    /// @dev The twin report prints before the base floors, which revert on a vacuous campaign.
    function afterInvariant() public virtual override {
        RngTwinHandler t = RngTwinHandler(address(handler));
        t.settle();
        _followFlipFloor();
        RngTwinReport.check(t);
        RngTwinReport.accumulate(t, _counterKey(""));
        RngTwinReport.print(t, _counterKey(""));
        RngTwinReport.integrity(_counterKey(""));
        RngTwinReport.floors(_counterKey(""), _twinFloors());
        super.afterInvariant();
    }

    /// @dev As in RngTwinWorld: five inherited self-tests script the base handler and assert its exact
    ///      course, which a handler that takes calls for its windows does not follow.
    function test_queueOracleAcceptsSeizedRoot() public override {
        vm.skip(true);
    }

    function test_OracleFlagsPrematureEnding() public override {
        vm.skip(true);
    }

    function test_guidedPostGameOverClaims() public override {
        vm.skip(true);
    }

    function test_guidedLiveDoors() public override {
        vm.skip(true);
    }

    function test_guidedFoilProbeReadsPacks() public override {
        vm.skip(true);
    }

    /// @dev Check (b) also holds every bystander holding at its setUp value. A coinflip win that
    ///      aged out of the 90-day claim window (RngTwinHandler._followFlipExpiry) lowers that one
    ///      baseline with it.
    function _followFlipFloor() internal {
        uint256 floor = RngTwinHandler(address(handler)).bystanderFlipFloor();
        if (floor < baseline[3]) baseline[3] = floor;
    }

    /// @dev Non-vacuity at the CI budget (16 runs of 64 calls), set well under the measured campaign.
    function _twinFloors() internal pure virtual returns (RngTwinReport.Floors memory f) {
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
