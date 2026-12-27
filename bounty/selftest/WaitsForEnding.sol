// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Goal, IBreak, IWorld} from "../Break.sol";

/// @notice Waits until the emergency ending comes. A person has to look.
contract WaitsForEnding is IBreak {
    function goal() external pure returns (Goal) { return Goal.Freeze; }

    function attack(IWorld world) external {
        world.playDays(9);
        world.wait_(15 days);
        world.finishDay();
    }
}
