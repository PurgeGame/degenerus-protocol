// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "./DeployProtocol.sol";
import {DeadVrfSeeder} from "./DeadVrfSeeder.sol";

/// @dev Shared setup of the dead-VRF and terminal-ending suites.
abstract contract DeadVrfFixture is DeployProtocol {
    bytes internal realCode;

    function setUp() public virtual {
        _deployProtocol();
        mockVRF.fundSubscription(1, 100e18);
        vm.warp(block.timestamp + 200 days);
        vm.deal(address(game), 100 ether);
        realCode = address(game).code;
    }

    /// @dev Put the production runtime back and align Coinflip's stored day with the Game's.
    function _restore() internal virtual {
        vm.etch(address(game), realCode);
        uint256 packed = uint256(vm.load(address(coinflip), bytes32(uint256(4))));
        vm.store(
            address(coinflip),
            bytes32(uint256(4)),
            bytes32((packed & ~(uint256(0xffffff) << 176)) | (uint256(game.currentDayView_g542950()) << 176))
        );
    }

    function _endGame() internal {
        for (uint256 i; i < 20 && !game.gameOver(); ++i) game.mineRun(0);
        assertTrue(game.gameOver(), "dead ending reached game over");
    }

    function _state()
        internal
        returns (uint256 pot, uint256 total, uint256 created, uint256 uncreated, uint256 traits, uint256 left)
    {
        vm.etch(address(game), type(DeadVrfSeeder).runtimeCode);
        (pot, total, created, uncreated, traits, left) = DeadVrfSeeder(payable(address(game))).deadState();
        _restore();
    }
}
