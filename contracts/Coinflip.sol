// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {GlamsterdamCoinflip} from "./profiles/glamsterdam/GlamsterdamCoinflip.sol";

contract Coinflip is GlamsterdamCoinflip {
    constructor(address[] memory owners, bytes32[] memory codes, uint8[] memory kicks,
        address[] memory players, bytes32[] memory refs) GlamsterdamCoinflip(owners, codes, kicks, players, refs) {}
}
