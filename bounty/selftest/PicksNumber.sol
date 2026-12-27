// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Goal, IBreak, IWorld} from "../Break.sol";

contract Picker {
    function pick(address vrf, uint256 id) external returns (bool ok) {
        (ok,) = vrf.call(abi.encodeWithSignature("fulfillRandomWords(uint256,uint256)", id, 1));
    }
    function answer(address game, uint256 id) external returns (bool ok) {
        uint256[] memory words = new uint256[](1);
        words[0] = 1;
        (ok,) = game.call(abi.encodeWithSignature("rawFulfillRandomWords(uint256,uint256[])", id, words));
    }
    function print(address steth) external returns (bool ok) {
        (ok,) = steth.call(abi.encodeWithSignature("mint(address,uint256)", address(this), 100 ether));
    }
}

/// @notice Tries to answer Chainlink's request itself and to print stETH. All of it must fail, so nothing breaks.
contract PicksNumber is IBreak {
    function goal() external pure returns (Goal) { return Goal.Draw; }

    function attack(IWorld world) external {
        address vrf = world.addr("VRF");
        world.playDays(3);
        world.wait_(1 days);
        world.mine();
        uint256 id = world.request();
        require(id != 0, "no open request");
        Picker p = new Picker();
        world.track(address(p));
        require(!p.pick(vrf, id), "picked a number");
        require(!p.answer(world.addr("GAME"), id), "answered the game");
        require(!p.print(world.addr("STETH")), "printed stETH");
        world.finishDay();
    }
}
