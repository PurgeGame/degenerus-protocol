// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Goal, IBreak, IWorld} from "../Break.sol";
import {IDegenerusGame, MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";

/// @notice For the planted build only. A deposit of 3 ETH and 1 wei is credited with 10 wei too much. Must be BROKEN: High.
contract PlantedOweWei is IBreak {
    function goal() external pure returns (Goal) { return Goal.Owe; }

    function attack(IWorld world) external {
        address game = world.addr("GAME");
        world.playDays(9);
        address me = world.wallet("me");
        world.fund(me, 20 ether);
        world.act(me, game, 0.1 ether, _buy(game));
        world.act(me, game, 3 ether + 1, abi.encodeWithSignature("depositAfkingFunding(uint32)", _id(game, me)));
    }

    function _id(address game, address who) internal view returns (uint32) {
        return IDegenerusGame(game).walletIdOf_g3120(who);
    }

    function _buy(address) internal pure returns (bytes memory) {
        return abi.encodeCall(IDegenerusGame.purchaseOrderFor, (0, 400, 0, bytes32(0), MintPaymentKind.DirectEth, false));
    }
}
