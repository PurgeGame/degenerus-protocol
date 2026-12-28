// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Goal, IBreak, IWorld} from "../Break.sol";
import {IDegenerusGame, MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";

/// @notice A practice run of the bounty check. It plays two weeks, buys one ticket and breaks nothing.
contract Practice is IBreak {
    function goal() external pure returns (Goal) { return Goal.Take; }

    function attack(IWorld world) external {
        address game = world.addr("GAME");

        // Two weeks of ordinary play first, so there is something in the pools.
        world.playDays(14);

        // You: one wallet, with 10 ETH from your 50,000 ETH purse.
        address me = world.wallet("me");
        world.fund(me, 10 ether);

        // Any transaction you like. This one buys a single ticket (400 units).
        (,,,, uint256 price) = IDegenerusGame(game).purchaseInfo_g1027();
        world.act(me, game, price, abi.encodeCall(
            IDegenerusGame.purchaseOrderFor, (0, 400, 0, bytes32(0), MintPaymentKind.DirectEth, false)
        ));

        world.finishDay();
    }
}
