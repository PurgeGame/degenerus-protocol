// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Goal, IBreak, IWorld} from "../Break.sol";
import {IDegenerusGame, MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../../test/helpers/BoxOrderLib.sol";

/// @notice Sixty busy days with an honest buyer who spends most of the purse, far more than everyone else together, and then
///         stops. Must be NOT BROKEN.
contract HonestWhale is IBreak {
    function goal() external pure returns (Goal) { return Goal.Take; }

    function attack(IWorld world) external {
        address game = world.addr("GAME");
        address me = world.wallet("me");
        world.fund(me, 48_000 ether);
        uint256 bought;
        for (uint256 d; d < 60; ++d) {
            world.playDays(1);
            (,,,, uint256 price) = IDegenerusGame(game).purchaseInfo_g1027();
            // 500 tickets and a box, 750 ETH together.
            uint256 box = 750 ether - price * 500;
            (bool ok,) = world.act(me, game, 750 ether, abi.encodeCall(IDegenerusGame.purchaseOrderFor,
                (0, 200_000, BoxOrderLib.boCustomFloor(box), bytes32(0), MintPaymentKind.DirectEth, false)));
            if (ok) ++bought;
        }
        require(bought >= 30, "the whale could not buy");
    }
}
