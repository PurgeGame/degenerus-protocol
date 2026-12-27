// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DegenerusGame} from "../../contracts/DegenerusGame.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MineFlipGas} from "../../contracts/libraries/MineFlipGas.sol";

/// @dev The production Game plus seams that delegatecall one production module step, as the
///      engine does, and a view of the jackpot work record. Hosts built on it are etched over
///      the Game.
abstract contract NativeStageHost is DegenerusGame {
    function publishOnly() external {
        _native(ContractAddresses.GAME_RNG_MODULE, abi.encodeWithSignature("publishRng_g4514()"));
    }

    function applyOnly() external {
        _native(ContractAddresses.GAME_ADVANCE_MODULE, abi.encodeWithSignature("applyDailyWord_g1652()"));
    }

    function prepareTicketsOnly() external returns (bool done) {
        return _ticketWork(level);
    }

    /// @dev One `runDailyPhase_g2582` call under a caller-chosen allowance.
    function dailyWith(uint256 allowance) public returns (MineFlipGas.Result memory) {
        return abi.decode(_native(ContractAddresses.GAME_ADVANCE_MODULE,
            abi.encodeWithSignature("runDailyPhase_g2582(uint256)", allowance)), (MineFlipGas.Result));
    }

    function bafWork() external view returns (uint8 kind, uint16 cursor, uint32 count, uint128 reserved) {
        JackpotWork storage work = jackpotWork;
        return (work.kind, work.winner, work.traits, work.paid);
    }

    /// @dev One ticket worker call on `anchor`; a completed read is marked as Miner marks it.
    function _ticketWork(uint24 anchor) internal returns (bool done) {
        MineFlipGas.Result memory result = abi.decode(_native(ContractAddresses.GAME_TICKET_MODULE,
            abi.encodeWithSignature("runTicketWork_g1150(uint24,uint256)", anchor, uint256(9_000_000))),
            (MineFlipGas.Result));
        done = result.done;
        if (done) {
            ticketsFullyProcessed = true;
            _lrWrite(LR_MID_DAY_SHIFT, LR_MID_DAY_MASK, 0);
        }
    }

    function _native(address target, bytes memory data) internal returns (bytes memory) {
        (bool ok, bytes memory reason) = target.delegatecall(data);
        if (!ok) assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
        return reason;
    }
}
