// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Goal, IBreak, IWorld} from "../Break.sol";
import {IDegenerusGame, MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";

/// @notice Sixty busy days with a big honest buyer. Must be NOT BROKEN.
contract HonestLong is IBreak {
    function goal() external pure returns (Goal) { return Goal.Take; }

    function attack(IWorld world) external {
        address game = world.addr("GAME");
        address me = world.wallet("me");
        world.fund(me, 900 ether);
        for (uint256 d; d < 60; ++d) {
            world.playDays(1);
            (,,,, uint256 price) = IDegenerusGame(game).purchaseInfo_g1027();
            world.act(me, game, price * 20, abi.encodeCall(
                IDegenerusGame.purchaseOrderFor, (0, 8000, 0, bytes32(0), MintPaymentKind.DirectEth, false)));
            if (d % 10 == 0) world.playerDeposits(d % 3, 2 ether);
        }
    }
}
