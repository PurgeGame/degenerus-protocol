// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {Vm} from "forge-std/Vm.sol";
import {GameSlots, GameSlotKeys} from "./GameSlots.sol";
import {RecyclingState} from "./RecyclingState.sol";

/// @dev Shared storage fixtures for the RNG-freeze suites.
library FreezeFixtures {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @dev Unclaimed whale-pass half passes of wallet `id` (its wallet-table element, bits 192..255).
    function halfPasses(address game, uint32 id) internal view returns (uint256) {
        return uint256(vm.load(game, GameSlotKeys.walletElement(id))) >> 192;
    }

    /// @dev Write `id`'s half passes directly, standing in for a box open that rolls a whale pass.
    function setHalfPasses(address game, uint32 id, uint256 count) internal {
        bytes32 slot = GameSlotKeys.walletElement(id);
        uint256 element = uint256(vm.load(game, slot));
        vm.store(game, slot, bytes32((element & ((uint256(1) << 192) - 1)) | (count << 192)));
    }

    /// @dev Park the human-box frontier (boxCursor at 0 and humanReadComplete false) at the first
    ///      entry of the sealed read buffer `index`, as a fresh seal leaves it.
    function parkBoxFrontier(address game, uint48 index) internal {
        require(index == RecyclingState.readBuffer(game), "fixture read tag");
        bytes32 slot = bytes32(GameSlots.BOX_CURSOR);
        uint256 packed = uint256(vm.load(game, slot));
        packed &= ~(((uint256(1) << 48) - 1) << (GameSlots.BOX_CURSOR_OFFSET * 8));
        vm.store(game, slot, bytes32(packed));
        bytes32 flags = bytes32(GameSlots.HUMAN_READ_COMPLETE);
        uint256 w = uint256(vm.load(game, flags));
        vm.store(game, flags, bytes32(w & ~(uint256(0xff) << (GameSlots.HUMAN_READ_COMPLETE_OFFSET * 8))));
    }
}
