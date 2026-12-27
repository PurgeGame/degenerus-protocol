// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {ActivityCurveLib} from "../../contracts/libraries/ActivityCurveLib.sol";

/// @title ConsumerPointEquivalenceTest -- golden waypoints and shape properties of ActivityCurveLib.
/// @notice Pins the decMultBps multiplier, the century bonus and the Decimator battle multiplier.
///         Activity score is in whole points; all three saturate at
///         ActivityCurveLib.ACTIVITY_EFFECTIVE_CAP_POINTS.
contract ConsumerPointEquivalenceTest is Test {
    uint256 private constant CAP = ActivityCurveLib.ACTIVITY_EFFECTIVE_CAP_POINTS; // 30000

    // =========================================================================
    // Golden waypoints (independently derived; integer-truncated)
    // =========================================================================

    function test_GoldenWaypoints_Multiplier() public pure {
        uint16[12] memory s = [uint16(0), 60, 75, 155, 235, 305, 400, 500, 1000, 2000, 10000, 30000];
        uint256[12] memory g = [
            uint256(10000), 11799, 12249, 14649, 17049, 17214, 17439, 17676, 17678, 17683, 17726, 17833
        ];
        for (uint256 i; i < s.length; i++) {
            assertEq(ActivityCurveLib.decMultBps(s[i]), g[i], "multiplier golden waypoint");
        }
    }

    function test_GoldenWaypoints_Century() public pure {
        uint16[12] memory s = [uint16(0), 60, 75, 155, 235, 305, 400, 500, 1000, 2000, 10000, 30000];
        uint256[12] memory g = [
            uint256(0), 1770, 2213, 4573, 6934, 9000, 9389, 9800, 9803, 9810, 9864, 10000
        ];
        for (uint256 i; i < s.length; i++) {
            assertEq(ActivityCurveLib.centuryBps(s[i]), g[i], "century golden waypoint");
        }
    }

    // =========================================================================
    // Shape properties: MIN/MAX, monotonic
    // =========================================================================

    /// @notice The multiplier and century curves hold MIN at score 0, MAX exactly at the effective cap and
    ///         are monotonic non-decreasing.
    function test_CurveInvariants() public pure {
        // MIN at 0, MAX at the cap.
        assertEq(ActivityCurveLib.decMultBps(0), 10000, "mult MIN");
        assertEq(ActivityCurveLib.decMultBps(CAP), 17833, "mult MAX");
        assertEq(ActivityCurveLib.decMultBps(CAP + 50000), 17833, "mult flat beyond cap");
        assertEq(ActivityCurveLib.centuryBps(0), 0, "century MIN");
        assertEq(ActivityCurveLib.centuryBps(CAP), 10000, "century MAX");

        // Monotonic non-decreasing across all knees and into the tail.
        uint256 pm = ActivityCurveLib.decMultBps(0);
        uint256 pc = ActivityCurveLib.centuryBps(0);
        for (uint256 s = 1; s <= 1200; s++) {
            uint256 m = ActivityCurveLib.decMultBps(s);
            uint256 c = ActivityCurveLib.centuryBps(s);
            assertGe(m, pm, "mult monotonic");
            assertGe(c, pc, "century monotonic");
            pm = m; pc = c;
        }
        // Tail stays monotonic up to and past the cap.
        uint16[5] memory hi = [uint16(2000), 5000, 10000, 30000, 60000];
        for (uint256 i = 1; i < hi.length; i++) {
            assertGe(ActivityCurveLib.decMultBps(hi[i]), ActivityCurveLib.decMultBps(hi[i - 1]), "mult tail monotonic");
        }
    }

    function test_BattleCurveAnchors() public pure {
        assertEq(ActivityCurveLib.decBattleMultBps(0), 10_000);
        assertEq(ActivityCurveLib.decBattleMultBps(235), 17_049);
        assertEq(ActivityCurveLib.decBattleMultBps(500), 19_000);
        assertEq(ActivityCurveLib.decBattleMultBps(30_000), 20_000);
        assertEq(ActivityCurveLib.decBattleMultBps(type(uint256).max), 20_000);
    }
}
