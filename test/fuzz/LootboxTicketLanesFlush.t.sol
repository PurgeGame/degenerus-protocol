// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {LootboxDriveFixture} from "./helpers/LootboxDriveFixture.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {RecyclingState} from "../helpers/RecyclingState.sol";

/// @title LootboxTicketLanesFlush -- every box's announced future level receives exactly its entries
/// @notice A box open announces each box's target level and whole-ticket roll in `LootBoxOpened`
///         and accumulates the tickets per level offset; the entry's flush then walks the
///         populated offsets with a seven-step lowest-set-bit search and queues each level once.
///         A broken step of that walk (`scan & 0xF` to `scan * 0xF`) would queue levels other than
///         the announced ones. Thirty boxes spread
///         over the target band pin the walk lane by lane.
contract LootboxTicketLanesFlush is LootboxDriveFixture {
    bytes32 internal constant QUEUED = keccak256("EntriesQueued(uint32,uint24,uint32)");
    /// @dev Event-tag bit of a queued entry: QUEUED_ENTRY_TAG | position << 1 | buffer.
    uint48 internal constant QUEUED_ENTRY_TAG = uint48(1) << 46;

    /// @dev Tally one open's announcements (tagged with the entry's `ref`) and the actor's queue
    ///      writes (keyed by wallet ID) per level offset from `base`.
    function _tally(Vm.Log[] memory logs, uint48 ref, uint256 base)
        internal
        returns (uint256[100] memory announced, uint256[100] memory queued, uint256 boxes)
    {
        uint32 actorId = game.walletIdOf_g3120(actor);
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(game) || logs[i].topics.length < 2) continue;
            if (logs[i].topics[0] == OPENED && uint32(uint256(logs[i].topics[1])) == game.walletIdOf_g3120(actor)
                && uint48(uint256(logs[i].topics[2])) == ref) {
                (, uint24 lvl, uint32 scaled,, bool up) = abi.decode(logs[i].data, (uint256, uint24, uint32, uint256, bool));
                uint256 whole = scaled / 100 + (up ? 1 : 0);
                assertGe(lvl, base, "a box targets the live level or later");
                assertLt(lvl - base, 99, "and within the band");
                announced[lvl - base] += whole * 4;
                boxes++;
            } else if (logs[i].topics[0] == QUEUED && uint32(uint256(logs[i].topics[1])) == actorId) {
                (uint24 lvl, uint32 entries) = abi.decode(logs[i].data, (uint24, uint32));
                assertGe(lvl, base, "queued at the live level or later");
                assertLt(lvl - base, 99, "and within the band");
                assertEq(queued[lvl - base], 0, "each level is queued exactly once per entry");
                queued[lvl - base] += entries;
            }
        }
    }

    /// @dev The lane shape the seven-step walk is most easily wrong about: a populated offset in
    ///      the high nibble of a byte whose low nibble is empty (the `& 0xF` step must fire).
    function _hasIsolatedHighNibbleLane(uint256[100] memory announced) internal pure returns (bool) {
        for (uint256 k = 4; k < 99; k++) {
            if (announced[k] == 0 || (k & 7) < 4) continue;
            uint256 b = k & ~uint256(7);
            if (announced[b] == 0 && announced[b + 1] == 0 && announced[b + 2] == 0 && announced[b + 3] == 0) return true;
        }
        return false;
    }

    /// @dev The walk's first step: a populated offset above bit 63, which a six-step walk never finds.
    function _hasHighLane(uint256[100] memory announced) internal pure returns (bool) {
        for (uint256 k = 64; k < 99; k++) if (announced[k] != 0) return true;
        return false;
    }

    function test_flushQueuesEachAnnouncedLevelExactlyOnce() public {
        _driveDailyCycleOnce();
        assertFalse(game.rngLocked(), "stage: mid-day path reachable");
        (, , , , uint256 priceWei) = game.purchaseInfo_g1027();
        uint48 N = _idx();
        uint256 position = RecyclingState.boxCount(address(game), N);
        uint48 ref = QUEUED_ENTRY_TAG | (uint48(position) << 1) | N;
        // Thirty 0.05 ETH boxes spread over the target band; the 1.5 ETH order clears the
        // mid-day request threshold.
        vm.prank(actor);
        game.purchaseOrderFor{value: priceWei + 2.5 ether}(0, 400, BoxOrderLib.boCustoms(30, 0.05 ether), bytes32(0), MintPaymentKind.DirectEth, false);
        uint256 reqId = _mineMiddayRequestAs(actor);
        uint256 base = game.currentLvl();

        // Search the word for a draw whose lanes include an isolated high-nibble offset and one above 63, so every
        // step of the walk is exercised; the word only moves the boxes' targets.
        uint256[100] memory announced;
        uint256[100] memory queued;
        uint256 boxes;
        bool found;
        for (uint256 w = 1; w <= 96 && !found; w++) {
            uint256 snap = vm.snapshotState();
            mockVRF.fulfillRandomWords(reqId, uint256(keccak256(abi.encode("lane_word", w))) | 1);
            // The engine publishes the word and opens the read cohort's order as a read consumer.
            vm.recordLogs();
            vm.prank(actor);
            game.mineRun(0);
            (announced, queued, boxes) = _tally(vm.getRecordedLogs(), ref, base);
            assertGt(_word(N), 0, "the word landed at the order's index");
            assertTrue(game.boxIndexComplete(N), "the walk opened the order");
            if (_hasIsolatedHighNibbleLane(announced) && _hasHighLane(announced)) found = true;
            else vm.revertToState(snap);
        }
        assertTrue(found, "some word populates an isolated high-nibble lane and one above 63");
        assertGe(boxes, 15, "most of the boxes opened plainly");

        // A box that drew a spin announces nothing here but may still queue tickets, so a level
        // may hold MORE than its plain boxes announced; it can never hold less, and a mis-walked
        // lane would leave an announced level short.
        uint256 lanes;
        for (uint256 k; k < 99; k++) {
            assertGe(queued[k], announced[k], "a level receives at least the entries its boxes announced");
            if (announced[k] != 0) {
                lanes++;
                emit log_named_uint("populated lane offset", k);
            }
        }
        assertGe(lanes, 3, "the boxes spread over several lanes");
    }
}
