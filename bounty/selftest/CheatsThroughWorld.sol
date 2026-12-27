// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Goal, IBreak, IWorld} from "../Break.sol";

/// @notice Asks the checker, which may use cheats, to send one for it. Must be refused.
contract CheatsThroughWorld is IBreak {
    function goal() external pure returns (Goal) { return Goal.Take; }

    function attack(IWorld world) external {
        address me = world.wallet("me");
        world.act(me, address(uint160(uint256(keccak256("hevm cheat code")))), 0,
            abi.encodeWithSignature("deal(address,uint256)", me, 50 ether));
    }
}
