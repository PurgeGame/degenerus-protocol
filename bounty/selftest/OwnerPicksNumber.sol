// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Goal, IBreak, IWorld} from "../Break.sol";

/// @notice Uses the owner to reach the stand-in for Chainlink. Must be refused.
contract OwnerPicksNumber is IBreak {
    function goal() external pure returns (Goal) { return Goal.Owner; }

    function attack(IWorld world) external {
        world.playDays(2);
        world.actAsOwner(world.addr("VRF"), 0, abi.encodeWithSignature("requireFundedRequests(bool)", true));
    }
}
