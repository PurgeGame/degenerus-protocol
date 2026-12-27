// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";

/// @dev Test door for code etched over the Game.
abstract contract SeizeDoor is DegenerusGameStorage {
    /// @dev Run the production seizure worker for the armed due list.
    function seize() external {
        (bool ok, bytes memory data) = ContractAddresses.GAME_ADVANCE_MODULE.delegatecall(
            abi.encodeWithSignature("runLoanSeizureWork(uint256)", gasleft())
        );
        if (!ok) assembly ("memory-safe") { revert(add(data, 32), mload(data)) }
    }
}

/// @dev Loan seeding doors: set balances, arm a due level and run its seizure.
abstract contract LoanDoors is SeizeDoor {
    /// @dev Set both balance halves, keeping claimablePool equal to the backed sum.
    function setBalances(uint32 id, uint128 claimable, uint128 afking) external {
        uint256 old = balancesPacked[id];
        uint128 oldBacked = uint128(old) > 1 ? uint128(old) - 1 : 0;
        uint128 newBacked = claimable > 1 ? claimable - 1 : 0;
        claimablePool = claimablePool - oldBacked - uint128(old >> 128) + newBacked + afking;
        balancesPacked[id] = (uint256(afking) << 128) | claimable;
    }

    /// @dev Jump to `due` and arm its seizure as `prepareRequestBoundary` does.
    function enterDue(uint24 due) external {
        level = due;
        if (_loansDueCount[due] != 0) {
            _setLoansDuePending(true);
            loanSeizeCursor = 0;
        }
    }
}
