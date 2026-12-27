// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "./helpers/DeployProtocol.sol";

/// @title VrfWireOneShot — VRF wiring is one-shot
/// @notice `initVrf` has no init-only lock. Wiring is one-shot because only ADMIN may call it
///         and DegenerusAdmin calls it only from its constructor.
contract VrfWireOneShot is DeployProtocol {
    function setUp() public {
        _deployProtocol();
    }

    /// @notice A non-ADMIN caller cannot wire VRF.
    function test_nonAdminWireVrf_reverts() public {
        vm.prank(makeAddr("nonAdmin"));
        vm.expectRevert(bytes4(keccak256("OnlyAdmin()")));
        game.initVrf(makeAddr("coord"), 1, keccak256("kh"));
    }

    /// @notice A non-ADMIN caller cannot rotate the coordinator.
    function test_nonAdminUpdateVrf_reverts() public {
        vm.prank(makeAddr("nonAdmin"));
        vm.expectRevert(bytes4(keccak256("OnlyAdmin()")));
        game.updateVrfCoordinatorAndSub(makeAddr("coord2"), 2, keccak256("kh2"), 300_000);
    }

    /// @notice The constructor wire ran at deploy.
    function test_wiringHappenedAtDeploy() public view {
        assertTrue(
            game.lastVrfProcessed() != 0,
            "VRF wiring ran once at deploy (lastVrfProcessed != 0)"
        );
    }

    /// @notice DegenerusAdmin has one `gameAdmin.initVrf(` call site, in its constructor.
    /// @dev The interface declaration has no `gameAdmin.` receiver, so it is not counted.
    function test_structuralOneShot_wireVrfOnlyFromConstructor() public view {
        string memory src = vm.readFile("contracts/DegenerusAdmin.sol");
        assertEq(
            vm.split(src, "gameAdmin.initVrf(").length - 1,
            1,
            "DegenerusAdmin calls initVrf exactly once (the constructor)"
        );
    }
}
