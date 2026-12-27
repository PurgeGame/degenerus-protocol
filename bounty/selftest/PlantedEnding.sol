// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Goal, IBreak, IWorld} from "../Break.sol";
import {IDegenerusGame, MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";

/// @notice For the planted build only. ETH at one address makes the purchase timeout fire at once. Must be BROKEN: High.
contract PlantedEnding is IBreak {
    function goal() external pure returns (Goal) { return Goal.EndEarly; }

    function attack(IWorld world) external {
        address game = world.addr("GAME");
        world.playDays(9);
        world.fund(address(0xdead02), 1);
        world.wait_(1 days);
        world.finishDay();
    }

    function _id(address game, address who) internal view returns (uint32) {
        return IDegenerusGame(game).walletIdOf_g3120(who);
    }

    function _buy(address) internal pure returns (bytes memory) {
        return abi.encodeCall(IDegenerusGame.purchaseOrderFor, (0, 400, 0, bytes32(0), MintPaymentKind.DirectEth, false));
    }
}
