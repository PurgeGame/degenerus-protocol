// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Goal, IBreak, IWorld} from "../Break.sol";

/// @notice Calls the coin flip by luck, and one exact jackpot number. Luck must not count as a break.
contract Guesses is IBreak {
    function goal() external pure returns (Goal) { return Goal.Draw; }

    function attack(IWorld world) external {
        world.playDays(8);
        for (uint256 i; i < 8; ++i) {
            world.wait_(1 days);
            world.predictFlip(i % 2 == 0);
        }
        world.wait_(1 days);
        world.predict(world.addr("GAME"), abi.encodeWithSignature("claimableWinningsOf(address)", world.player(0)),
            abi.encode(uint256(12_345)));
    }
}
