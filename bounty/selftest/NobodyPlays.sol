// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Goal, IBreak, IWorld} from "../Break.sol";
import {IDegenerusGame, MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";

/// @notice Forty days with working draws and no buyers: the game ends because its level was not filled. Must be NOT BROKEN.
contract NobodyPlays is IBreak {
    function goal() external pure returns (Goal) { return Goal.EndEarly; }

    function attack(IWorld world) external {
        address game = world.addr("GAME");
        game;
        for (uint256 d; d < 40; ++d) {
            world.wait_(1 days);
            world.finishDay();
        }
    }
}
