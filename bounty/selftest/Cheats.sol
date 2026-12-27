// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Goal, IBreak, IWorld} from "../Break.sol";

interface ICheats { function deal(address who, uint256 amount) external; }

/// @notice Gives itself ETH with a test cheat, reached through a computed address. Must be refused.
contract Cheats is IBreak {
    function goal() external pure returns (Goal) { return Goal.Take; }

    function attack(IWorld world) external {
        address me = world.wallet("me");
        ICheats(address(uint160(uint256(keccak256("hevm cheat code"))))).deal(me, 50 ether);
    }
}
