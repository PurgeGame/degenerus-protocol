// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";
import {WalletSeed} from "../helpers/WalletSeed.sol";

/// @title TicketRoutingHarness -- Exposes internal queue functions and state for routing/guard tests
contract TicketRoutingHarness is DegenerusGameStorage, WalletSeed {
    // error RngLocked() — inherited from DegenerusGameStorage

    function queueTickets(address buyer, uint24 targetLevel, uint32 quantity) external {
        _queueEntries(_seedWallet(buyer), targetLevel, quantity, false);
    }

    function queueTicketsWithBypass(address buyer, uint24 targetLevel, uint32 quantity) external {
        _queueEntries(_seedWallet(buyer), targetLevel, quantity, true);
    }

    function queueTicketsScaled(address buyer, uint24 targetLevel, uint32 quantityScaled) external {
        _queueEntriesScaled(_seedWallet(buyer), targetLevel, quantityScaled);
    }

    function queueTicketRange(address buyer, uint24 startLevel, uint24 numLevels, uint32 ticketsPerLevel) external {
        _queueEntryRange(_seedWallet(buyer), startLevel, numLevels, ticketsPerLevel);
    }

    function setLevel(uint24 lvl) external {
        level = lvl;
    }

    function setRngLockedFlag(bool v) external {
        rngLockedFlag = v;
    }

    function getQueueLength(uint24 wk) external view returns (uint256) {
        return _ticketQueueLength(wk);
    }

    function getQueueEntry(uint24 wk, uint256 idx) external view returns (address) {
        return _walletKey(_tqPositionAt(ticketQueue[_ticketQueueStorageKey(wk)], idx));
    }

    function tqWriteKey(uint24 lvl) external view returns (uint24) {
        return _tqWriteKey(lvl);
    }

    function tqFarFutureKey(uint24 lvl) external pure returns (uint24) {
        return _tqFarFutureKey(lvl);
    }
}

/// @title TicketRoutingTest -- Proves far-future routing and RNG guard behaviors
contract TicketRoutingTest is Test {
    TicketRoutingHarness harness;
    address buyer = address(0xBEEF);

    function setUp() public {
        harness = new TicketRoutingHarness();
        harness.setLevel(10);
    }

    function test_MixedRangeAcrossThreeQueueWords() public {
        // level=10, mintCeiling=level+1=11 (lastPurchaseDay defaults false): levels
        // 10,11 route to the write key, 12,13,14,15 route to the FF key.
        for (uint160 i; i < 19; ++i) harness.queueTicketRange(address(0xBB00 + i), 10, 6, 3);
        for (uint24 lvl = 10; lvl <= 15; ++lvl) {
            uint24 key = lvl <= 11 ? harness.tqWriteKey(lvl) : harness.tqFarFutureKey(lvl);
            assertEq(harness.getQueueLength(key), 19);
            for (uint160 i; i < 19; ++i) assertEq(harness.getQueueEntry(key, i), address(0xBB00 + i));
        }
    }

    function testFarFutureRoutesToFFKey() public {
        // level=10, targetLevel=17 (17 > mintCeiling(10)=11, far-future)
        harness.queueTickets(buyer, 17, 1);
        uint24 ffKey = harness.tqFarFutureKey(17);
        uint24 writeKey = harness.tqWriteKey(17);
        assertEq(harness.getQueueLength(ffKey), 1, "FF key should have 1 entry");
        assertEq(harness.getQueueEntry(ffKey, 0), buyer, "FF key entry should be buyer");
        assertEq(harness.getQueueLength(writeKey), 0, "write key should be empty");
    }

    function testNearFutureRoutesToWriteKey() public {
        // level=10, targetLevel=11 (11 <= mintCeiling(10)=11, near-future)
        harness.queueTickets(buyer, 11, 1);
        uint24 ffKey = harness.tqFarFutureKey(11);
        uint24 writeKey = harness.tqWriteKey(11);
        assertEq(harness.getQueueLength(writeKey), 1, "write key should have 1 entry");
        assertEq(harness.getQueueEntry(writeKey, 0), buyer, "write key entry should be buyer");
        assertEq(harness.getQueueLength(ffKey), 0, "FF key should be empty");
    }

    function testScaledFarFutureRoutesToFFKey() public {
        // level=10, targetLevel=17 (17 > mintCeiling(10)=11, far-future), scaled quantity
        harness.queueTicketsScaled(buyer, 17, 100);
        uint24 ffKey = harness.tqFarFutureKey(17);
        assertEq(harness.getQueueLength(ffKey), 1, "scaled FF key should have 1 entry");
        assertEq(harness.getQueueEntry(ffKey, 0), buyer, "scaled FF key entry should be buyer");
    }

    function testScaledNearFutureRoutesToWriteKey() public {
        // level=10, targetLevel=11 (11 <= mintCeiling(10)=11, near-future), scaled quantity
        harness.queueTicketsScaled(buyer, 11, 100);
        uint24 writeKey = harness.tqWriteKey(11);
        assertEq(harness.getQueueLength(writeKey), 1, "scaled write key should have 1 entry");
        assertEq(harness.getQueueEntry(writeKey, 0), buyer, "scaled write key entry should be buyer");
    }

    function testRngGuardRevertsOnFFKey() public {
        // rngLocked=true, far-future target
        harness.setRngLockedFlag(true);
        vm.expectRevert(DegenerusGameStorage.RngLocked.selector);
        harness.queueTickets(buyer, 17, 1);
    }

    function testRngGuardAllowsWithBypass() public {
        // rngLocked=true, rngBypass=true (mineFlip passes true during phase transition)
        harness.setRngLockedFlag(true);
        harness.queueTicketsWithBypass(buyer, 17, 1);
        uint24 ffKey = harness.tqFarFutureKey(17);
        assertEq(harness.getQueueLength(ffKey), 1, "rngBypass should exempt from guard");
    }

    function testRngGuardIgnoresNearFuture() public {
        // rngLocked=true, near-future target
        // (level+1 = mintCeiling(10)=11) -> no revert
        harness.setRngLockedFlag(true);
        harness.queueTickets(buyer, 11, 1);
        uint24 writeKey = harness.tqWriteKey(11);
        assertEq(harness.getQueueLength(writeKey), 1, "near-future unaffected by rngLocked");
    }

    function testRngGuardScaledRevertsOnFFKey() public {
        // rngLocked=true, far-future scaled target
        harness.setRngLockedFlag(true);
        vm.expectRevert(DegenerusGameStorage.RngLocked.selector);
        harness.queueTicketsScaled(buyer, 17, 100);
    }

    function testRngGuardRangeRevertsOnFirstFFLevel() public {
        // rngLocked=true
        // range covers levels 14-19, all above mintCeiling(10)=11, so the first is FF
        harness.setRngLockedFlag(true);
        vm.expectRevert(DegenerusGameStorage.RngLocked.selector);
        harness.queueTicketRange(buyer, 14, 6, 1);
    }
}
