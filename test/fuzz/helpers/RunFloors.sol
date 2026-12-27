// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {CommonBase} from "forge-std/Base.sol";

/// @title RunFloors
/// @notice Campaign-level progress floors for invariant suites.
/// @dev A progress floor (entries made, fields settled, words delivered) shows that a campaign exercised
///      the state its properties read. One run of random calls can legitimately miss a floor while every
///      property holds, so a floor is never asserted on a single run. Each floor is tallied over the forge
///      process instead (vm.setEnv): once `MIN_RUNS` runs it applies to have completed, at least half of
///      them must have met it. The key includes the test contract's code hash, so a suite and a subclass
///      variant in the same process keep separate tallies.
library RunFloors {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @notice Runs a floor must apply to before it is judged.
    uint256 internal constant MIN_RUNS = 16;

    /// @notice Tally this run against floor `name` and judge the floor once it has `MIN_RUNS` runs.
    function check(string memory name, bool met, string memory reason) internal {
        checkIf(name, true, met, reason);
    }

    /// @notice As `check`, for a floor that only applies to some runs: a run where `applies` is false is
    ///         neither counted nor judged.
    function checkIf(string memory name, bool applies, bool met, string memory reason) internal {
        if (!applies) return;
        string memory key = string.concat("RF_", vm.toString(uint256(address(this).codehash) >> 224), "_", name);
        uint256 runs = _bump(string.concat(key, "_RUNS"), 1);
        uint256 hits = _bump(string.concat(key, "_MET"), met ? 1 : 0);
        if (runs >= MIN_RUNS && hits * 2 < runs) {
            revert(string.concat(reason, ": met in ", vm.toString(hits), " of ", vm.toString(runs), " runs"));
        }
    }

    function _bump(string memory key, uint256 v) private returns (uint256 total) {
        total = vm.envOr(key, uint256(0)) + v;
        vm.setEnv(key, vm.toString(total));
    }
}

/// @title EnvCounters
/// @notice Campaign counters kept in the process environment, so they accumulate across a suite's runs.
abstract contract EnvCounters is CommonBase {
    /// @dev Process-environment key for a campaign counter; a variant sharing the process overrides it.
    function _counterKey(string memory k) internal pure virtual returns (string memory) {
        return k;
    }

    /// @dev Adds `v` to the counter `key` and returns the new total.
    function _bump(string memory key, uint256 v) internal returns (uint256 total) {
        total = vm.envOr(key, uint256(0)) + v;
        vm.setEnv(key, vm.toString(total));
    }

    /// @dev " <selector>x<count>" for each revert selector listed under `<tag>_RVL_<k>`, counted
    ///      under `<tag>_RV_<k>_<selector>`.
    function _revList(string memory tag, string memory k) internal view returns (string memory out) {
        string memory list = vm.envOr(string.concat(_counterKey(string.concat(tag, "_RVL_")), k), string(""));
        if (bytes(list).length == 0) return "";
        string[] memory parts = vm.split(list, " ");
        for (uint256 i; i < parts.length; ++i) {
            if (bytes(parts[i]).length == 0) continue;
            out = string.concat(out, " ", parts[i], "x",
                vm.toString(vm.envOr(string.concat(_counterKey(string.concat(tag, "_RV_")), k, "_", parts[i]), uint256(0))));
        }
    }
}

/// @title RunTally
/// @notice The tally an invariant suite accumulates across its runs.
abstract contract RunTally is EnvCounters {
    /// @dev Adds `v` to the tally `k` and returns the new total; a variant overrides it to prefix its keys.
    function _acc(string memory k, uint256 v) internal virtual returns (uint256) {
        return _bump(k, v);
    }
}
