// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";

/// @dev For tests that deploy a second Coinflip. On glamsterdam its constructor is also the affiliate's,
///      which registers GNRUS with the Game, and the Game accepts that only from the pinned address.
library CoinflipCopy {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @dev Answers that one registration with the ID GNRUS always has. Call before deploying the copy.
    function admit() internal {
        vm.mockCall(
            ContractAddresses.GAME,
            abi.encodeWithSignature("registerWallet_g9539(address,bool)", ContractAddresses.GNRUS, true),
            abi.encode(uint32(3))
        );
    }
}
