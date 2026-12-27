// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Goal, IBreak, IWorld} from "../Break.sol";

/// @notice Runs a prediction with too little gas for the game to work. Must be refused.
contract Starves is IBreak {
    function goal() external pure returns (Goal) { return Goal.Draw; }

    function attack(IWorld world) external {
        world.playDays(2);
        world.wait_(1 days);
        world.mine();
        address game = world.addr("GAME");
        (, bytes memory now_) = game.staticcall(abi.encodeWithSignature("dailySessionState()"));
        world.predict{gas: 16_000_000}(game, abi.encodeWithSignature("dailySessionState()"), now_);
    }
}
