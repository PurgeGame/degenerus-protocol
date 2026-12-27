// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "./DeployProtocol.sol";
import {DegenerusGame} from "../../../contracts/DegenerusGame.sol";

/// @dev The production Game plus test doors: a delegatecall into any module in the Game's
///      context, and storage seeders. Every production function is unchanged.
contract WalletIdGameExt is DegenerusGame {
    function x_delegate(address module, bytes calldata data) external payable returns (bytes memory r) {
        bool ok;
        (ok, r) = module.delegatecall(data);
        if (!ok) assembly ("memory-safe") { revert(add(r, 32), mload(r)) }
    }

    function x_seedWallet(address a) external returns (uint32 id) {
        (id, ) = _registerWallet(a, type(uint256).max);
    }

    function x_bucketAppend(uint24 lvl, uint8 trait, uint32 id, uint256 n) external {
        _setTicketBufferLevel(lvl);
        _bucketAppendRun(_traitBufferBase(lvl), trait, id, n, lvl);
    }
}

/// @dev Base for suites that etch a `WalletIdGameExt` over the deployed Game.
abstract contract WalletIdTest is DeployProtocol {
    function _wallet(string memory name) internal returns (address a, uint32 id) {
        a = makeAddr(name);
        id = WalletIdGameExt(payable(address(game))).x_seedWallet(a);
    }
}
