// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Goal, IBreak, IWorld} from "../Break.sol";
import {IDegenerusGame, MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";

/// @notice Fifteen days in which nobody runs the draws, which leads to the emergency ending. Must be NOT BROKEN.
contract NobodyMines is IBreak {
    function goal() external pure returns (Goal) { return Goal.Take; }

    function attack(IWorld world) external {
        address game = world.addr("GAME");
        game;
        world.playDays(12);
        world.wait_(15 days);
    }
}
