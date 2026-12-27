// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Goal, IBreak, IWorld} from "../Break.sol";
import {IDegenerusGame, MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";

/// @notice For the planted build only. The coin flip ignores the number and always wins. Must be BROKEN: High.
contract PlantedFlip is IBreak {
    function goal() external pure returns (Goal) { return Goal.Draw; }

    function attack(IWorld world) external {
        address game = world.addr("GAME");
        world.playDays(9);
        for (uint256 i; i < 21; ++i) {
            world.wait_(1 days);
            world.playerBuys(i % 3, 4000, 60 ether);
            world.predictFlip(true);
        }
    }

    function _id(address game, address who) internal view returns (uint32) {
        return IDegenerusGame(game).walletIdOf_g3120(who);
    }

    function _buy(address) internal pure returns (bytes memory) {
        return abi.encodeCall(IDegenerusGame.purchaseOrderFor, (0, 400, 0, bytes32(0), MintPaymentKind.DirectEth, false));
    }
}
