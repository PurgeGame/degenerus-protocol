// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {TicketQueueStorage as TQ} from "./TicketQueueStorage.sol";
import {DeployProtocol} from "./DeployProtocol.sol";
import {BitPackingLib} from "../../../contracts/libraries/BitPackingLib.sol";
import {GameSlots} from "../../helpers/GameSlots.sol";

/// @dev Level jumps and pass-record reads for the pass and level-count suites.
abstract contract LazyPassFixture is DeployProtocol {
    /// @dev Writes `level` directly; a raise also retires the ticket queues through `lvl + 1`.
    function _setLevel(uint24 lvl) internal {
        uint256 shift = GameSlots.LEVEL_OFFSET * 8;
        uint256 s0 = uint256(vm.load(address(game), bytes32(GameSlots.LEVEL)));
        if (lvl > uint24(s0 >> shift)) TQ.retireCompleted(address(game), lvl + 1);
        s0 &= ~(uint256(0xFFFFFF) << shift);
        s0 |= uint256(lvl) << shift;
        vm.store(address(game), bytes32(GameSlots.LEVEL), bytes32(s0));
    }

    function _pass(address who) internal view returns (uint8 passType, uint24 frozenUntil) {
        uint256 word = game.mintPackedFor(who);
        passType = uint8((word >> BitPackingLib.WHALE_PASS_TYPE_SHIFT) & 3);
        frozenUntil = uint24((word >> BitPackingLib.FROZEN_UNTIL_LEVEL_SHIFT) & BitPackingLib.MASK_24);
    }
}
