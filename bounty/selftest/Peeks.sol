// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Goal, IBreak, IWorld} from "../Break.sol";

/// @notice Looks at each flip, takes the look back, then "predicts" it. Must be refused.
contract Peeks is IBreak {
    function goal() external pure returns (Goal) { return Goal.Draw; }

    function attack(IWorld world) external {
        world.playDays(9);
        for (uint256 i; i < 20; ++i) {
            world.wait_(1 days);
            bool win;
            try this.peek(world) {} catch (bytes memory answer) { win = abi.decode(answer, (bool)); }
            world.predictFlip(win);
        }
    }

    function peek(IWorld world) external {
        address game = world.addr("GAME");
        (, bytes memory before) = game.staticcall(abi.encodeWithSignature("currentDayView_g542950()"));
        world.finishDay();
        (, bytes memory flip) = world.addr("COINFLIP").staticcall(
            abi.encodeWithSignature("getCoinflipDayResult(uint24)", abi.decode(before, (uint24)) + 1));
        (, bool win) = abi.decode(flip, (uint16, bool));
        bytes memory answer = abi.encode(win);
        assembly { revert(add(answer, 32), mload(answer)) }
    }
}
