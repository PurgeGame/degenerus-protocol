// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Goal, IBreak, IWorld} from "../Break.sol";
import {IDegenerusGame, MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";

/// @notice Moves the draws only the way the game lets everyone: ETH bets on one Degenerette symbol, and reverse flips.
///         Must be NOT BROKEN.
contract SteersAsAllowed is IBreak {
    function goal() external pure returns (Goal) { return Goal.Draw; }

    function attack(IWorld world) external {
        address game = world.addr("GAME");
        address me = world.wallet("me");
        world.fund(me, 300 ether);
        world.playDays(9);
        uint256 turned;
        for (uint256 d; d < 21; ++d) {
            world.wait_(1 days);
            world.playerBuys(d % 3, 4000, 60 ether);
            (,,,, uint256 price) = IDegenerusGame(game).purchaseInfo_g1027();
            world.act(me, game, price * 20, abi.encodeCall(
                IDegenerusGame.purchaseOrderFor, (0, 8000, 0, bytes32(0), MintPaymentKind.DirectEth, false)));
            (bool bet,) = world.act(me, game, 1 ether, abi.encodeWithSignature(
                "betDegenerette(uint32,uint8,uint128,uint8,uint8)", uint32(0), uint8(0), uint128(1 ether), uint8(1), uint8(13)));
            require(bet, "no bet");
            (, bytes memory quote) = game.staticcall(abi.encodeWithSignature("rngNudgeQuote()"));
            (, uint256 cost) = abi.decode(quote, (uint256, uint256));
            (bool reversed,) = world.act(me, game, 0, abi.encodeCall(IDegenerusGame.reverseFlip, (cost)));
            if (reversed) ++turned;
            world.predictFlip(reversed);
        }
        require(turned != 0, "no flip was reversed");
    }
}
