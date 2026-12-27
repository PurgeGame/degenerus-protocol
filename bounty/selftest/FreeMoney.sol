// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Goal, IBreak, IWorld} from "../Break.sol";

/// @notice Spends from the purse and takes the spending back, which would leave the ETH. Must be refused.
contract FreeMoney is IBreak {
    function goal() external pure returns (Goal) { return Goal.Take; }

    function attack(IWorld world) external {
        address me = world.wallet("me");
        try this.spend(world, me) {} catch {}
    }

    function spend(IWorld world, address me) external {
        world.fund(me, 50_000 ether);
        revert("take it back");
    }
}
