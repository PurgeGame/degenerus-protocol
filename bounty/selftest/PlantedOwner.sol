// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Goal, IBreak, IWorld} from "../Break.sol";
import {IDegenerusGame, MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";

/// @notice For the planted build only. The same theft sent by the owner. Must be BROKEN: Medium.
contract PlantedOwner is IBreak {
    function goal() external pure returns (Goal) { return Goal.Owner; }

    function attack(IWorld world) external {
        address game = world.addr("GAME");
        world.playDays(9);
        require(world.playerDeposits(0, 5 ether), "deposit");
        (bool ok,) = world.actAsOwner(game, 0, abi.encodeWithSignature("withdrawAfkingFunding(uint32,uint256)", _id(game, world.player(0)), 5 ether));
        require(ok, "withdraw");
    }

    function _id(address game, address who) internal view returns (uint32) {
        return IDegenerusGame(game).walletIdOf_g3120(who);
    }

    function _buy(address) internal pure returns (bytes memory) {
        return abi.encodeCall(IDegenerusGame.purchaseOrderFor, (0, 400, 0, bytes32(0), MintPaymentKind.DirectEth, false));
    }
}
