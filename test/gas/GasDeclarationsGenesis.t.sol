// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {GasDeclarations} from "../helpers/GasDeclarations.sol";

/// @notice The deployment half of every class A declaration in GasDeclarations: after the standard
///         deployment and wiring, with no game activity, each globally declared class A slot holds a
///         nonzero word. The other half (no code path stores a zero word) is argued at each entry.
contract GasDeclarationsGenesisTest is DeployProtocol, GasDeclarations {
    function setUp() public {
        _deployProtocol();
    }

    function test_EveryGenesisStickySlotIsNonzeroAfterDeployment() public view {
        (address[] memory a, bytes32[] memory s, uint8[] memory k) = _globalDeclarations();
        uint256 checked;
        for (uint256 i; i < a.length; ++i) {
            if (k[i] != DECL_A) continue;
            assertTrue(vm.load(a[i], s[i]) != bytes32(0),
                string.concat("class A slot empty after deployment: ", vm.toString(a[i]), " ", vm.toString(s[i])));
            ++checked;
        }
        assertGt(checked, 200, "the class A list is populated");
    }
}
