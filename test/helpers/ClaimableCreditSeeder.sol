// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";

/// @dev Etched over the Game to add a claimable credit and its pool liability (the caller deals
///      any backing ETH); the real runtime is restored straight after.
contract ClaimableCreditSeeder is DegenerusGameStorage {
    function credit(uint32 id, uint256 amount) external {
        _creditClaimable(id, amount);
        claimablePool += uint128(amount);
    }
}
