// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {QueueHost} from "../helpers/BoxQueueHost.sol";
import {BoxQueueFixture} from "../helpers/BoxQueueFixture.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @title A purchase of more than 50 boxes appends several queue entries in one transaction
/// @notice Every entry of one purchase carries the buyer's size, score, boost and distress; the entry
///         counts, the announced amounts and the pending ETH add up to the purchase; each entry rolls
///         from its own root; the queue reads back the same whichever lane the purchase starts at.
contract BoxOrderSplitTest is BoxQueueFixture {
    bytes32 private constant BUY = keccak256("LootBoxBuy(uint32,uint48,uint32,uint256)");
    uint256 private constant QTY_LANE = uint256(127) << 77;
    uint256 private constant WORD = uint256(keccak256("split order"));

    address private alice = address(0xA11CE);
    address private bob = address(0xB0B);

    function setUp() public {
        _deployProtocol();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.etch(address(game), type(QueueHost).runtimeCode);
        host = QueueHost(payable(address(game)));
        vm.deal(alice, 10_000_000 ether);
        vm.deal(bob, 10_000_000 ether);
        vm.deal(address(game), 100_000 ether);
    }

    /// @dev Buy `n` boxes and check every appended entry, its event and the pending ETH.
    function _checkedBuy(address who, uint256 input) private returns (uint48 b, uint256 p) {
        uint256 n = BoxOrderLib.boInputCount(input);
        uint256 cost = _cost(input);
        uint256 pending = host.pendingMilliEth();
        uint256 balance = who.balance;
        vm.recordLogs();
        (b, p) = _buy(who, input);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(balance - who.balance, cost, "charged once for the whole purchase");
        assertEq(host.pendingMilliEth() - pending, cost / 1e15, "pending ETH is the whole purchase");
        uint256 shared = host.entryAt(b, p) & ~QTY_LANE;
        uint256 left = n;
        uint256 at = p;
        uint256 announced;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != BUY) continue;
            assertEq(uint256(logs[i].topics[1]), _id(who), "buyer");
            assertEq(uint256(logs[i].topics[2]), b, "buffer");
            (uint256 position, uint256 amount) = abi.decode(logs[i].data, (uint256, uint256));
            uint256 entry = host.entryAt(b, at);
            uint256 qty = left > 50 ? 50 : left;
            assertEq(position, at++, "one event per entry, in order");
            assertEq(BoxOrderLib.boCount(entry), qty, "every entry but the last is full");
            assertEq(entry & ~QTY_LANE, shared, "entries differ only in their quantity");
            assertEq(amount, qty * cost / n, "each event names its entry's cost");
            announced += amount;
            left -= qty;
        }
        assertEq(left, 0, "every box is queued");
        assertEq(announced, cost, "announced amounts add up");
        assertEq(at, host.boxWriteCount(), "no other entry");
    }

    function test_SixtyBoxesAreFiftyPlusTen() public {
        (uint48 b, uint256 p) = _checkedBuy(alice, BoxOrderLib.boCustoms(60, 0.02 ether));
        assertEq(BoxOrderLib.boCount(host.entryAt(b, p)), 50);
        assertEq(BoxOrderLib.boCount(host.entryAt(b, p + 1)), 10);
    }

    function test_ThousandBoxesAreTwentyEntriesAndAllOpen() public {
        // 1 ETH boxes: large enough that every pass roll pays a pass (see `_rollOf`).
        (uint48 b, uint256 p) = _checkedBuy(alice, BoxOrderLib.boCustoms(1000, 1 ether));
        assertEq(host.boxWriteCount(), p + 20);
        host.sealAndPublish(WORD);
        vm.recordLogs();
        while (!host.work(ALLOWANCE).done) {}
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < 20; ++i) _assertSeeded(logs, _ref(b, p + i), _root(WORD, p + i), 50);
    }

    /// @notice Every purchase size at each of the three starting lanes; neighbours stay intact.
    function testFuzz_EverySizeAndLane(uint256 n, uint256 lane, uint256 units) public {
        n = bound(n, 1, 1000);
        units = bound(units, 10, 5_000);
        for (uint256 i = bound(lane, 0, 2); i != 0; --i) _buy(bob, BoxOrderLib.boSmalls(3));
        uint256 before = host.boxWriteCount();
        uint256[3] memory earlier;
        for (uint256 i; i < before; ++i) earlier[i] = host.entryAt(host.writeBuffer(), i);
        (uint48 b,) = _checkedBuy(alice, BoxOrderLib.boCustoms(n, units * 0.001 ether));
        uint256 end = host.boxWriteCount();
        for (uint256 i; i < before; ++i) assertEq(host.entryAt(b, i), earlier[i], "earlier entries intact");
        for (uint256 i = end; i % 3 != 0; ++i) assertEq(host.entryAt(b, i), 0, "later lanes empty");
    }

    /// @notice A reused buffer's stale entries never survive under a split purchase.
    function test_StaleWordsAreOverwritten() public {
        _checkedBuy(alice, BoxOrderLib.boCustoms(1000, 0.05 ether));
        host.sealAndPublish(WORD);
        while (!host.work(ALLOWANCE).done) {}
        _checkedBuy(bob, BoxOrderLib.boSmalls(1));
        host.sealAndPublish(WORD ^ 1);
        while (!host.work(ALLOWANCE).done) {}
        (uint48 b, uint256 p) = _checkedBuy(bob, BoxOrderLib.boCustoms(170, 0.03 ether));
        assertEq(p, 0, "the first buffer again");
        assertEq(host.entryAt(b, 4) | host.entryAt(b, 5), 0, "stale lanes of the last word are gone");
    }

    /// @notice A purchase that does not fit whole appends nothing; one that fits exactly fills the buffer
    ///         without touching the bet count above it.
    function test_NearlyFullBufferTakesAllOrNothing() public {
        _buy(alice, BoxOrderLib.boSmalls(1));
        uint256 full = type(uint32).max;
        bytes32 slot = bytes32(GameSlots.LOOTBOX_RNG_PACKED);
        uint256 word = uint256(vm.load(address(game), slot));
        vm.store(address(game), slot, bytes32((word & ~(full << 120)) | ((full - 3) << 120)));
        uint256 bets = host.betWriteCount();
        uint256 pending = host.pendingMilliEth();
        uint256 four = BoxOrderLib.boCustoms(151, 0.02 ether);
        uint256 cost = _cost(four);
        vm.prank(alice);
        vm.expectRevert(bytes4(keccak256("E()")));
        host.purchaseOrderFor{value: cost}(0, 0, four, bytes32(0), MintPaymentKind.DirectEth, false);
        host.grant(alice, 20 ether, 0, false, 200);
        assertEq(host.boxWriteCount(), full - 3, "a grant that does not fit appends nothing");
        assertEq(host.pendingMilliEth(), pending, "and adds no pending ETH");
        _checkedBuy(alice, BoxOrderLib.boCustoms(150, 0.02 ether));
        assertEq(host.boxWriteCount(), full, "three entries fit exactly");
        assertEq(host.betWriteCount(), bets, "the bet count is untouched");
    }

    /// @notice One live boost covers the whole purchase at the same rate in every entry.
    function test_BoostSpreadsOverEveryEntry() public {
        _buy(alice, BoxOrderLib.boSmalls(1));
        host.seedBoost(alice, 3);
        (uint48 b, uint256 p) = _checkedBuy(alice, BoxOrderLib.boCustoms(120, 0.2 ether));
        uint256 bps = uint256(2.5 ether) * 10_000 / 24 ether;
        for (uint256 i; i < 3; ++i) assertEq(BoxOrderLib.boBoostBps(host.entryAt(b, p + i)), bps, "boost rate");
        assertEq(host.boostTier(alice), 0, "one boost, consumed once");
    }

    /// @notice Inputs for 1 to 127 boxes never set the high quantity bits, so they read as before.
    function test_InputEncoding() public {
        uint24 lvl = host.activeLevel();
        for (uint256 n = 1; n <= 127; ++n) {
            uint256 old = n | (uint256(3) << 7) | (uint256(10) << 9);
            assertEq(BoxOrderLib.boCustoms(n, 0.01 ether), old, "unchanged encoding");
            (, uint256 cost) = host.decode(old, lvl);
            assertEq(cost, n * 0.01 ether);
        }
        bytes4 e = bytes4(keccak256("E()"));
        for (uint256 n = 1001; n < 1024; ++n) {
            vm.expectRevert(e);
            host.decode(BoxOrderLib.boInput(3, n, 10), lvl);
        }
        for (uint256 bit = 33; bit < 256; ++bit) {
            vm.expectRevert(e);
            host.decode(BoxOrderLib.boInput(3, 1, 10) | (uint256(1) << bit), lvl);
        }
    }
}
