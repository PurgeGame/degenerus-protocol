// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {GameSlots} from "./GameSlots.sol";

library GamePoolSlots {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function read(address host, uint24 lvl) internal view returns (uint256) {
        uint256 word = uint256(VM.load(host, bytes32(GameSlots.LEVEL_PRIZE_POOL + uint256(lvl & 3))));
        return word >> 128 == uint256(lvl) + 1 ? uint128(word) : 0;
    }

    /// @dev The level's recorded prize pool, floored at 50 ether: the target the next level's pool
    ///      must exceed.
    function latchTarget(address host, uint24 lvl) internal view returns (uint256) {
        uint256 v = read(host, lvl);
        return v < 50 ether ? 50 ether : v;
    }

    function write(address host, uint24 lvl, uint256 amount) internal {
        VM.store(host, bytes32(GameSlots.LEVEL_PRIZE_POOL + uint256(lvl & 3)),
            bytes32(((uint256(lvl) + 1) << 128) | uint128(amount)));
    }
}
