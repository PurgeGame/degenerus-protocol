// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {WalletSeed} from "../helpers/WalletSeed.sol";

/// @dev Exercises production near/far routing and owed records across a level transition.
contract TicketEdgeCasesHarness is WalletSeed {
    function queueTickets(address buyer, uint24 targetLevel, uint32 quantity) external {
        _queueEntries(_seedWallet(buyer), targetLevel, quantity, false);
    }

    function setLevel(uint24 lvl) external {
        level = lvl;
    }

    function getQueueLength(uint24 key) external view returns (uint256) {
        return _ticketQueueLength(key);
    }

    function getTicketsOwedPacked(uint24 key, address player) external view returns (uint80) {
        return _owedOf(key, player);
    }

    function tqWriteKey(uint24 lvl) external view returns (uint24) {
        return _tqWriteKey(lvl);
    }

    function tqFarFutureKey(uint24 lvl) external pure returns (uint24) {
        return _tqFarFutureKey(lvl);
    }

}

contract TicketEdgeCasesTest is Test {
    TicketEdgeCasesHarness harness;
    address constant BUYER = address(0xBEEF);

    function setUp() public {
        harness = new TicketEdgeCasesHarness();
        harness.setLevel(5);
    }

    function testEdge02RoutingPreventsNewFFDeposits() public {
        // level=13: mintCeiling(13)=14, so level 14 is in the near-future window (not far-future)
        harness.setLevel(13);
        harness.queueTickets(BUYER, 14, 2);

        uint24 writeKey = harness.tqWriteKey(14);
        uint24 ffKey = harness.tqFarFutureKey(14);

        // Deposit went to write key (isFarFuture = 14 > mintCeiling(13)=14 -> false)
        assertEq(harness.getQueueLength(writeKey), 1, "write key should have 1 entry");
        assertEq(harness.getQueueLength(ffKey), 0, "FF key should be empty");

        // Advance level further: level=20
        harness.setLevel(20);
        // 14 > mintCeiling(20)=21 = false, so still goes to write key
        harness.queueTickets(BUYER, 14, 1);

        // Same player already has entry at writeKey, so queue push does not repeat
        // (owed was > 0), but owed increments
        assertEq(harness.getQueueLength(writeKey), 1, "write key still 1 entry (same player accumulated)");
        assertEq(harness.getQueueLength(ffKey), 0, "FF key still empty");

        uint80 writePacked = harness.getTicketsOwedPacked(writeKey, BUYER);
        assertEq(uint32(writePacked >> 8), 3, "write key owed should be 2+1=3 (accumulated)");

        // Key assertion: once level has passed a target level (here 20 >= 14), the
        // isFarFuture condition (targetLevel > mintCeiling) is permanently false for
        // that level. New deposits can never reach the FF key for already-near-future
        // levels.
    }

}
