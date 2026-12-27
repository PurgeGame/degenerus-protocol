// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {GasLimitedCaller} from "../fuzz/GameExternalIsolation.t.sol";
import {DeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {MineFlipGas} from "../../contracts/libraries/MineFlipGas.sol";
import {DegenerusAdmin, IVRFCoordinatorV2_5Owner}
    from "../../contracts/DegenerusAdmin.sol";

contract AdminHostileTarget {
    bytes4 private immutable selected;
    uint256 private immutable mode;

    constructor(bytes4 selected_, uint256 mode_) { selected = selected_; mode = mode_; }

    fallback() external {
        uint256 action = msg.sig == selected ? mode : 100;
        bytes4 errorSelector = MineFlipGas.WorkGasBound.selector;
        assembly ("memory-safe") {
            switch action
            case 0 { revert(0, 0) }
            case 1 { invalid() }
            case 2 { return(0, 31) }
            case 4 {
                mstore(0, errorSelector)
                revert(0, 4)
            }
            case 5 {
                mstore(0, 2)
                return(0, 32)
            }
            case 8 {
                let start := gas()
                for {} lt(sub(start, gas()), 1200000) {} {}
                mstore(0, 1)
                return(0, 32)
            }
            case 9 { revert(0, 32) }
            case 10 { for {} 1 {} {} }
            default {
                let ptr := mload(64)
                mstore(ptr, 1)
                mstore(add(ptr, 32), 4000000000000000)
                mstore(add(ptr, 64), timestamp())
                mstore(add(ptr, 96), timestamp())
                mstore(add(ptr, 128), 1)
                if eq(action, 3) { return(ptr, 32768) }
                return(ptr, 160)
            }
        }
    }
}

contract AdminIsolationTest is DeployProtocol {
    function setUp() public { _deployProtocol(); }

    function _etch(address target, bytes4 selector, uint256 mode) private {
        vm.etch(target, address(new AdminHostileTarget(selector, mode)).code);
    }

    function test_NativeTrustedShutdownBoundaries() public {
        vm.etch(address(game), type(GasLimitedCaller).runtimeCode);
        GasLimitedCaller probe = GasLimitedCaller(address(game));
        uint256[9] memory modes = [uint256(0), 1, 2, 3, 4, 5, 8, 9, 10];
        for (uint256 i; i < modes.length; ++i) {
            uint256 snap = vm.snapshotState();
            _etch(address(mockVRF), IVRFCoordinatorV2_5Owner.cancelSubscription.selector, modes[i]);
            (bool ok,) = probe.invoke(address(admin), abi.encodeCall(admin.shutdownVrf, ()), 5_000_000);
            assertTrue(ok);
            assertEq(admin.subscriptionId(), 0);
            require(vm.revertToState(snap));
            vm.deleteStateSnapshot(snap);
        }
    }





}
