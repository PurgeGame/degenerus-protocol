// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {CrapsBattleCore} from "../../modules/CrapsBattleCore.sol";
import {JackpotBattle} from "../../JackpotBattle.sol";
import {CrapsEngine} from "../../CrapsEngine.sol";
import {Craps} from "../../Craps.sol";

/// @notice Combined table, lifecycle and dice-engine shell.
contract GlamsterdamCraps is JackpotBattle, CrapsBattleCore, CrapsEngine {
    /// @dev `field` carries the seat in bits 0..63, the entrants in bits 64..95 and the batch's dice table above.
    function _crapsSettleBattle(uint256 betId, uint256 header, uint256 chipFlip, uint256 bankroll, uint256 goal, uint48 bound, uint256 field, uint256 word) internal pure override returns (Craps.SlipResult memory) {
        return _settleBattle(betId, header, chipFlip, bankroll, goal, bound | ((field >> 96) << 48), uint96(field), word);
    }
    /// @dev The combined engine reads its caller's memory, so a batch rolls each shared hand once.
    function _crapsDiceTable() internal pure override returns (uint256 dice) {
        uint256[] memory table = new uint256[](_DICE_TABLE_HANDS);
        assembly ("memory-safe") { dice := add(table, 0x20) }
    }
    function _crapsCustomDefinition(uint32 played, uint8 bankMult, uint16 goalMult, uint24 stakeUnits,
        uint40 closeTime, bool multiEntry, uint16 highRollerMult) internal view override returns (uint256)
    {
        return _customDefinition(played, bankMult, goalMult, stakeUnits, closeTime, multiEntry, highRollerMult);
    }
}
