// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DegenerusGameTicketModule} from "../../contracts/modules/DegenerusGameTicketModule.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MineFlipGas} from "../../contracts/libraries/MineFlipGas.sol";
import {BucketSeed} from "./BucketSeed.sol";

/// @dev Base for ticket-drain harnesses: bucket seeding plus the metered ticket worker.
abstract contract TicketWorkHost is BucketSeed {
    /// @dev The ticket worker as the miner dispatches it: a delegatecall into the production
    ///      ticket module (etched at its pinned address) in this contract's storage. `allowance`
    ///      bounds the admitted steps and their complete checkpoint tail.
    function runTicketWork_g1150(uint24 anchor, uint256 allowance) external returns (MineFlipGas.Result memory) {
        (bool ok, bytes memory data) = ContractAddresses.GAME_TICKET_MODULE.delegatecall(
            abi.encodeWithSelector(DegenerusGameTicketModule.runTicketWork_g1150.selector, anchor, allowance)
        );
        if (!ok) assembly ("memory-safe") { revert(add(data, 32), mload(data)) }
        return abi.decode(data, (MineFlipGas.Result));
    }
}
