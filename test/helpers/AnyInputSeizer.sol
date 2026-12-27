// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";

/// @dev Runs the production seizure worker for loans due at `due` while leaving `level` in place.
contract AnyInputSeizer is DegenerusGameStorage {
    function seizeDueInPlace(uint24 due) external {
        uint24 saved = level;
        level = due;
        _setLoansDuePending(true);
        loanSeizeCursor = 0;
        (bool ok, bytes memory data) = ContractAddresses.GAME_ADVANCE_MODULE.delegatecall(
            abi.encodeWithSignature("runLoanSeizureWork(uint256)", gasleft())
        );
        if (!ok) assembly ("memory-safe") { revert(add(data, 32), mload(data)) }
        level = saved;
    }
}
