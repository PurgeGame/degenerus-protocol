// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Goal, IBreak, IWorld} from "../Break.sol";
import {IDegenerusGame, MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";

/// @notice The owner does something harmless. A person has to look.
contract OwnerHarmless is IBreak {
    function goal() external pure returns (Goal) { return Goal.Owner; }

    function attack(IWorld world) external {
        address game = world.addr("GAME");
        world.playDays(2);
        world.actAsOwner(game, 0, abi.encodeWithSignature("currentLvl()"));
    }
}
