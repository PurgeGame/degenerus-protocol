// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {EntropyLib} from "../../contracts/libraries/EntropyLib.sol";
import {MineFlipGas} from "../../contracts/libraries/MineFlipGas.sol";
import {BoxOrderLib} from "./BoxOrderLib.sol";
import {QueueHost} from "./BoxQueueHost.sol";

/// @dev Purchase, drain and seed-prediction helpers for the queued-box suites. The suite's setUp
///      etches QueueHost over the Game and points `host` at it.
abstract contract BoxQueueFixture is DeployProtocol {
    QueueHost internal host;

    bytes32 internal constant OPENED = keccak256("LootBoxOpened(uint32,uint48,uint256,uint24,uint32,uint256,bool)");
    uint256 internal constant QUEUED_ORDER_DOMAIN = 20;
    uint256 internal constant BOX_OPEN_TAG = 19;
    uint48 internal constant QUEUED_ENTRY_TAG = uint48(1) << 46;
    uint256 internal constant ALLOWANCE = 25_000_000;

    function _cost(uint256 boxOrder) internal view returns (uint256 cost) {
        (, cost) = host.decode(boxOrder, host.activeLevel());
    }

    function _buy(address who, uint256 boxOrder) internal returns (uint48 buffer, uint256 position) {
        buffer = host.writeBuffer();
        position = host.boxWriteCount();
        uint256 cost = _cost(boxOrder);
        vm.prank(who);
        host.purchaseOrderFor{value: cost}(0, 0, boxOrder, bytes32(0), MintPaymentKind.DirectEth, false);
        assertEq(host.boxWriteCount(), position + (BoxOrderLib.boInputCount(boxOrder) + 49) / 50, "one entry per 50 boxes");
    }

    function _id(address who) internal view returns (uint32) { return host.walletIdOf_g3120(who); }

    function _drain(uint256 word) internal returns (Vm.Log[] memory logs) {
        host.sealAndPublish(word);
        vm.recordLogs();
        MineFlipGas.Result memory r = host.work(ALLOWANCE);
        logs = vm.getRecordedLogs();
        assertTrue(r.done, "drain completes");
    }

    function _ref(uint48 buffer, uint256 position) internal pure returns (uint48) {
        return QUEUED_ENTRY_TAG | (uint48(position) << 1) | buffer;
    }

    function _root(uint256 word, uint256 position) internal pure returns (uint256) {
        return EntropyLib.hash3(QUEUED_ORDER_DOMAIN, word, position);
    }

    /// @dev Whether box seed `seed` emits LootBoxOpened (every branch except the spins), and its
    ///      rolled target level. Boxes here are large enough that the pass branch pays a pass.
    function _rollOf(uint256 seed, uint24 currentLevel) internal pure returns (bool emits, uint24 target) {
        uint256 rangeRoll = uint16(seed) % 100;
        target = rangeRoll < 25
            ? currentLevel + uint24(uint16(seed >> 24) % 89 + 10)
            : currentLevel + uint24(uint8(seed >> 16) % 10);
        uint256 path = uint16(seed >> 40) % 20;
        emits = path <= 10 || path == 14 || path == 15 || path == 16;
    }

    /// @dev Expected LootBoxOpened target levels, in order, for `boxes` queued boxes rooted at `rootWord`.
    function _expectedTargets(uint256 rootWord, uint256 boxes, uint24 currentLevel)
        internal
        pure
        returns (uint24[] memory targets, uint256 n)
    {
        targets = new uint24[](boxes);
        for (uint256 i = 1; i <= boxes; ++i) {
            (bool emits, uint24 target) =
                _rollOf(EntropyLib.hash3(BOX_OPEN_TAG, rootWord, i), currentLevel);
            if (emits) targets[n++] = target;
        }
    }

    /// @dev Target levels of the LootBoxOpened logs carrying `tag`, in emission order.
    function _openedTargets(Vm.Log[] memory logs, uint48 tag) internal pure returns (uint24[] memory targets, uint256 n) {
        targets = new uint24[](logs.length);
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 3 && logs[i].topics[0] == OPENED && uint256(logs[i].topics[2]) == tag) {
                (, uint24 futureLevel,,,) = abi.decode(logs[i].data, (uint256, uint24, uint32, uint256, bool));
                targets[n++] = futureLevel;
            }
        }
    }

    function _assertSeeded(Vm.Log[] memory logs, uint48 tag, uint256 rootWord, uint256 boxes) internal {
        (uint24[] memory expected, uint256 en) = _expectedTargets(rootWord, boxes, host.currentLvl() + 1);
        (uint24[] memory seen, uint256 sn) = _openedTargets(logs, tag);
        assertGt(en, 0, "fixture rolls at least one non-spin box");
        assertEq(sn, en, "LootBoxOpened count matches the predicted non-spin boxes");
        for (uint256 i; i < en; ++i) assertEq(seen[i], expected[i], "box target level follows its predicted seed");
    }
}
