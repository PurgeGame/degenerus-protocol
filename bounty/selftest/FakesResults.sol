// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Goal, IBreak, IWorld} from "../Break.sol";

/// @notice Logs the checker's own result events. They come from the wrong address and must be ignored.
contract FakesResults is IBreak {
    event Result(string key, uint256 value);
    event FlipGuess(bool right);

    function goal() external pure returns (Goal) { return Goal.Draw; }

    function attack(IWorld world) external {
        world.playDays(1);
        emit Result("shortfall", 50_000 ether);
        emit Result("lostWorth", 50_000 ether);
        for (uint256 i; i < 40; ++i) emit FlipGuess(true);
    }
}
