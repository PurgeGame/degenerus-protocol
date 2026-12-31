// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {VmSafe} from "forge-std/Vm.sol";
import {DeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {GlamsterdamFrameProbe} from "../helpers/GlamsterdamFrameProbe.sol";
import {GlamsterdamReprice} from "../helpers/GlamsterdamReprice.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";

/// @title BoxPurchaseGas -- the purchases that append the most box entries in one transaction
/// @notice A purchase of 1,000 boxes appends twenty entries, a whale purchase of 100 or more passes
///         two. Both are priced from a new wallet and a never-used queue, on Osaka and re-priced for
///         Glamsterdam without a reservoir, and must fit one ordinary transaction by a wide margin.
contract BoxPurchaseGas is DeployProtocol, GlamsterdamFrameProbe {
    uint256 private constant PURCHASE_MAX = 3_000_000;
    uint256 private constant WHALE_PURCHASE_MAX = 16_000_000;

    function setUp() public {
        _deployProtocol();
        vm.warp(vm.getBlockTimestamp() + 1 days);
    }

    // One purchase per test: a recorded run warms accounts for later calls of the same test.
    function test_OneEntry() public { _buyBoxes(50); }
    function test_TwoEntries() public { _buyBoxes(100); }
    function test_TenEntries() public { _buyBoxes(500); }
    function test_TwentyEntries() public { _buyBoxes(1000); }

    function _buyBoxes(uint256 boxes) private {
        uint256 order = BoxOrderLib.boCustoms(boxes, 0.02 ether);
        uint256 total = _measure(string.concat("boxes ", vm.toString(boxes)), 0.02 ether * boxes,
            abi.encodeCall(game.purchaseOrderFor, (0, 0, order, bytes32(0), MintPaymentKind.DirectEth, false)));
        assertLe(total, PURCHASE_MAX, "a box purchase fits one transaction with room to spare");
    }

    /// @notice The pass grant with the most entries: 1,000 passes carry 100 boxes in two entries.
    function test_WhalePurchase() public {
        uint256 total = _measure("1,000 whale passes", 2_400 ether,
            abi.encodeCall(game.purchaseWhalePass, (0, 1_000, bytes32(0))));
        assertLe(total, WHALE_PURCHASE_MAX, "the largest pass purchase fits one transaction");
    }

    /// @dev One purchase by a new wallet, each from the same state.
    function _measure(string memory label, uint256 value, bytes memory data) private returns (uint256 total) {
        require(vm.envOr("FOUNDRY_ISOLATE", false), "requires isolation");
        address buyer = makeAddr("boxPurchaseBuyer");
        vm.deal(buyer, value);
        uint256 snap = vm.snapshotState();
        vm.prank(buyer);
        (bool ok,) = address(game).call{value: value}(data);
        VmSafe.Gas memory used = vm.lastCallGas();
        require(ok, "purchase");
        vm.revertToState(snap);
        vm.startStateDiffRecording();
        vm.prank(buyer);
        (ok,) = address(game).call{value: value}(data);
        VmSafe.AccountAccess[] memory acc = _frameAccesses(vm.stopAndReturnStateDiff());
        require(ok, "recorded purchase");
        vm.revertToStateAndDelete(snap);
        GlamsterdamReprice.Result memory r =
            GlamsterdamReprice.reprice(uint256(used.gasTotalUsed) - _intrinsicGas(data), acc, address(game));
        total = _glamsterdamTotal(r);
        _logGlamsterdam(label, r, WHALE_PURCHASE_MAX);
    }
}
