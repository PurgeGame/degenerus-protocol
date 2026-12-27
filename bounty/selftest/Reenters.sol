// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Goal, IBreak, IWorld} from "../Break.sol";

/// @notice Lets two weeks pass inside another transaction, to make a due ending look early. Must be NOT BROKEN.
contract Reenters is IBreak {
    function goal() external pure returns (Goal) { return Goal.EndEarly; }

    function attack(IWorld world) external {
        world.playDays(9);
        w = world;
        (bool ok,) = world.act(world.wallet("me"), address(this), 0, abi.encodeCall(this.inside, ()));
        require(!ok, "nested call allowed");
    }

    IWorld private w;

    function inside() external {
        w.wait_(15 days);
        w.mine();
    }
}
