// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

interface IReferral { function referPlayer(bytes32 code) external; }

/// @notice Gives addresses a Degenerus account ID so that they can be comped. Naming an address as referrer registers it, and
///         a referral is set once per account, so every address gets a throwaway referrer of its own.
/// @dev Anyone may run it. It touches nothing of the address but its ID: no code, no referrer, no balance.
contract SeatIds {
    function make(address affiliate, address[] calldata who) external {
        for (uint256 i; i < who.length; ++i) new Referrer(affiliate, who[i]);
    }
}

contract Referrer {
    constructor(address affiliate, address who) { IReferral(affiliate).referPlayer(bytes32(uint256(uint160(who)))); }
}
