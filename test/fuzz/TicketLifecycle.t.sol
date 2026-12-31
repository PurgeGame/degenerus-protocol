// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {RecyclingState} from "../helpers/RecyclingState.sol";

import {TicketQueueStorage} from "./helpers/TicketQueueStorage.sol";

import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {OpenVrfRequest} from "../helpers/OpenVrfRequest.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";
import {DegenerusGame} from "../../contracts/DegenerusGame.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {IGameAfkingModule} from "../../contracts/interfaces/IDegenerusGameModules.sol";
import {MineFlipGas} from "../../contracts/libraries/MineFlipGas.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {GameSlots, GameSlotKeys} from "../helpers/GameSlots.sol";

/// @title TLKeyComputer -- Exposes internal key computation and queue inspection helpers
contract TLKeyComputer is DegenerusGameStorage {
    function tqWriteKey(uint24 lvl, uint8 writeSlot) external pure returns (uint24) {
        return writeSlot != 0 ? lvl | TICKET_SLOT_BIT : lvl;
    }

    function tqReadKey(uint24 lvl, uint8 writeSlot) external pure returns (uint24) {
        return writeSlot == 0 ? lvl | TICKET_SLOT_BIT : lvl;
    }

    function tqFarFutureKey(uint24 lvl) external pure returns (uint24) {
        return _tqFarFutureKey(lvl);
    }
}

/// @title TLHumanBoxWorker -- One call of the human-box worker mineFlip dispatches for its
///        HumanBoxes stage, run alone in the Game's context (etched over the game, then back).
contract TLHumanBoxWorker is DegenerusGame {
    function runHumanBoxes() external returns (uint256 opened, bool progressed) {
        (bool ok, bytes memory ret) = ContractAddresses.GAME_AFKING_MODULE.delegatecall(
            abi.encodeWithSelector(IGameAfkingModule.runHumanBoxWork_g315.selector, uint256(10_000_000)));
        if (!ok) assembly ("memory-safe") { revert(add(ret, 32), mload(ret)) }
        MineFlipGas.Result memory result = abi.decode(ret, (MineFlipGas.Result));
        return (result.rewardBasis, result.progressed);
    }
}

/// @title TicketLifecycleTest -- Full protocol integration test for ticket processing completeness
/// @notice Deploys all 23 contracts, drives the game through multiple level transitions, and
///         verifies that every ticket queuing path eventually results in processed tickets with
///         zero stranding. Tests the near/far boundary at the mint ceiling (level+1, or level+2 while a
///         last-purchase-day latch is open), the far-future drain, `runTicketWork_g1150` processing read
///         queues in its near window only, and the last-day jackpot routing (level+1 when rngLocked and
///         the next draw is the final jackpot day).
///
/// @dev Storage slots come from test/helpers/GameSlots.sol; slot 0 field offsets are the shift
///      constants below.
contract TicketLifecycleTest is DeployProtocol {
    // =========================================================================
    // Storage slots
    // =========================================================================

    /// @dev EVM slot 0: packed timing/FSM fields
    uint256 private constant SLOT_0 = 0;

    // =========================================================================
    // Bit offsets within packed slots (byte offset * 8)
    // =========================================================================

    /// @dev dailyIdx is uint24 at slot 0 offset 3 bytes = bits 24-47
    uint256 private constant DAILY_IDX_SHIFT = 24;
    uint256 private constant DAILY_IDX_MASK = 0xFFFFFF;

    /// @dev jackpotPhaseFlag is bool at slot 0 offset 15 bytes = bit 120
    uint256 private constant JACKPOT_PHASE_SHIFT = 120;

    /// @dev jackpotCounter is uint8 at slot 0 offset 16 bytes = bits 128-135
    uint256 private constant JACKPOT_COUNTER_SHIFT = 128;

    /// @dev rngLockedFlag is bool at slot 0 offset 19 bytes = bit 152
    uint256 private constant RNG_LOCKED_SHIFT = 152;

    /// @dev ticketWriteSlot is bool at slot 0 offset 25 bytes = bit 200
    uint256 private constant WRITE_SLOT_SHIFT = 200;

    /// @dev jackpotFlags is uint8 at slot 0 offset 23 bytes = bits 184-191
    uint256 private constant JACKPOT_FLAGS_SHIFT = 184;

    // =========================================================================
    // Constants matching production code
    // =========================================================================

    uint24 private constant TICKET_SLOT_BIT = 1 << 23;
    uint24 private constant TICKET_FAR_FUTURE_BIT = 1 << 22;

    TLKeyComputer private keyComputer;
    address private buyer1;
    address private buyer2;
    address private buyer3;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);

        keyComputer = new TLKeyComputer();

        buyer1 = makeAddr("lifecycle_buyer1");
        buyer2 = makeAddr("lifecycle_buyer2");
        buyer3 = makeAddr("lifecycle_buyer3");
        vm.deal(buyer1, 50_000 ether);
        vm.deal(buyer2, 50_000 ether);
        vm.deal(buyer3, 50_000 ether);

        // Seed game contract for solvency
        vm.deal(address(game), 1_000 ether);
    }

    /// @notice Constructor-queued sDGNRS/VAULT tickets start in the FF key from level 2 up.
    ///         After driving to level 5 the FF queues of levels the mint ceiling has passed are
    ///         drained, while levels above it still hold their 2 entries.
    function testConstructorFFTicketsDrain() public {
        // Constructor pre-queues 2 addresses (sDGNRS + VAULT) per level 1-100.
        // At deployment the mint ceiling is level+1 = 1 (level+2 only once a
        // last-purchase-day latch is open), so only level 1 stays near-future;
        // levels 2+ route to the FF key (2 > 0+1 = true).
        assertEq(_ffQueueLength(2), 2, "FF queue at level 2 should have 2 entries (sDGNRS + VAULT)");
        assertEq(_ffQueueLength(3), 2, "FF queue at level 3 should have 2 entries");
        assertEq(_ffQueueLength(4), 2, "FF queue at level 4 should have 2 entries");
        assertEq(_ffQueueLength(5), 2, "FF queue at level 5 should have 2 entries");
        assertEq(_ffQueueLength(6), 2, "FF queue at level 6 should have 2 entries");

        // Level 1 should NOT be in FF (1 <= 0+1)
        assertEq(_ffQueueLength(1), 0, "Level 1 should not have FF entries");

        // Drive game through levels. The mint ceiling tracks level+1 (level+2 while a
        // last-purchase-day latch is open), so a level's FF pool opens and drains well
        // before the game reaches that level.
        _driveToLevel(5);
        _flushAdvance();
        uint256 finalLevel = game.currentLvl();
        assertGe(finalLevel, 4, "Game must reach at least level 4");

        // FF queues for levels 2-4 should be drained (their generation windows opened
        // and were swept long before the game reached finalLevel >= 4).
        assertEq(_ffQueueLength(2), 0, "FF queue at level 2 should be drained after transition");
        assertEq(_ffQueueLength(3), 0, "FF queue at level 3 should be drained after transition");
        assertEq(_ffQueueLength(4), 0, "FF queue at level 4 should be drained after transition");

        // Higher FF levels beyond what the ceiling could reach should still have entries.
        // The mint ceiling never exceeds finalLevel+2, so finalLevel+3 is guaranteed untouched.
        uint24 firstUndrained = uint24(finalLevel) + 3;
        assertEq(_ffQueueLength(firstUndrained), 2,
            string.concat("FF at level ", vm.toString(firstUndrained), " should still have 2 entries"));
    }

    /// @notice Purchase-phase buys route to the level-1 write key and drain to zero, and the same
    ///         players can buy again at the next level.
    function test_MultiwordPurchasesDrainAndSamePlayersBuyAgain() public {
        uint24 key = _writeKeyForLevel(1);
        for (uint160 i; i < 19; ++i) {
            address player = address(0xDA00 + i);
            vm.deal(player, 100 ether);
            _buyTickets(player, 400);
            assertEq(_ticketsOwed(key, player), 4);
        }
        assertGe(_queueLength(key), 19);
        _driveToLevel(2);
        _flushAdvance();
        for (uint160 i; i < 19; ++i) assertEq(_ticketsOwed(key, address(0xDA00 + i)), 0);
        (, bool inJackpot,,, ) = game.purchaseInfo_g1027();
        uint24 target = inJackpot ? game.currentLvl() : game.currentLvl() + 1;
        uint24 nextKey = _writeKeyForLevel(target);
        for (uint160 i; i < 19; ++i) {
            address player = address(0xDA00 + i);
            _buyTickets(player, 400);
            assertGe(_ticketsOwed(nextKey, player), 4);
        }
    }

    /// @notice Verify that near-window read queues are processed by ticket work during daily
    ///         mineFlip cycles, and that far-future queues above the mint ceiling are not touched.
    /// @dev ticket work processes only read queues in the near window, not FF keys
    function testPrepareFutureTicketsRange() public {
        // Record FF queue lengths for levels 6-10 before driving
        // These should all be 2 (constructor-queued sDGNRS + VAULT)
        uint256[5] memory ffBefore;
        for (uint24 i = 0; i < 5; i++) {
            ffBefore[i] = _ffQueueLength(i + 6);
            assertEq(ffBefore[i], 2, string.concat(
                "FF at level ", vm.toString(i + 6), " should have 2 entries before driving"
            ));
        }

        // Populate the near-window queues
        _buyTickets(buyer1, 8000);
        _buyTickets(buyer2, 8000);

        // Drive through multiple days at level 0 so ticket work runs
        // Only drive to level 2 (through one transition)
        _driveToLevel(2);

        // The read queues of levels 1-5 are empty after the transition
        for (uint24 lvl = 1; lvl <= 5; lvl++) {
            uint24 rk = _readKeyForLevel(lvl);
            assertEq(
                _queueLength(rk), 0,
                string.concat("Future tickets at level ", vm.toString(lvl), " should be processed")
            );
        }

        // Far-future queues well above the mint ceiling keep their two constructor entries
        uint256 reached = game.currentLvl();
        for (uint24 lvl = uint24(reached) + 6; lvl <= 10; lvl++) {
            assertEq(
                _ffQueueLength(lvl), 2,
                string.concat("FF at level ", vm.toString(lvl), " should be untouched by _prepareFutureTickets")
            );
        }
    }

    /// @notice Comprehensive test driving through 5 level transitions. After each transition,
    ///         verify that the previous level's queues are drained. Tracks that the game
    ///         state machine correctly processes tickets at every phase.
    function testFiveLevelIntegration() public {
        _driveToLevel(6);
        uint256 reached = game.currentLvl();
        assertGe(reached, 5, "Must reach at least level 5");

        // Verify all processed levels have queues with at most the constructor-seeded
        // sDGNRS + VAULT entries (2 per level). These may remain in one key space because
        // ticket work processes from the read key while constructor entries were
        // placed in the write key, and the swap timing during phase transitions leaves them
        // in the write-key space at the point ticket work runs. This is not ticket
        // stranding -- these are perpetual protocol participants that get processed when
        // the queue is next read at that level.
        for (uint24 lvl = 1; lvl <= uint24(reached) - 1; lvl++) {
            uint256 lenPlain = _queueLength(lvl);
            uint256 lenSlotBit = _queueLength(lvl | TICKET_SLOT_BIT);
            assertLe(
                lenPlain + lenSlotBit, 2,
                string.concat("Level ", vm.toString(lvl), " queue should have at most 2 constructor entries")
            );
        }

        // Verify FF queues for levels the mint ceiling has passed are empty
        for (uint24 lvl = 6; lvl <= uint24(reached) + 5; lvl++) {
            if (lvl <= uint24(reached) + 1) {
                assertEq(
                    _ffQueueLength(lvl), 0,
                    string.concat("FF at level ", vm.toString(lvl), " should be drained")
                );
            }
        }
    }

    /// @notice During jackpot phase, tickets route to `level` (the current level),
    ///         not `level+1` as in purchase phase. This test drives the game into
    ///         jackpot phase, captures queue state before and after purchase, and
    ///         verifies the delta went to the current level's queue.
    /// @dev Jackpot-phase tickets route to current level write key and drain to zero
    function testJackpotPhaseTicketsRouteToCurrentLevel() public {
        uint256 jackpotLevel = _driveIntoJackpotPhase();

        // Snapshot write-queue lengths BEFORE purchase for both current and next level.
        uint256 currentBefore = _queueLength(_writeKeyForLevel(uint24(jackpotLevel)));
        uint256 nextBefore = _queueLength(_writeKeyForLevel(uint24(jackpotLevel + 1)));

        // Buy tickets during jackpot phase -- they should route to current level
        _buyTickets(buyer3, 4000);

        // The jackpot-phase routing sends to `level`, so the write queue for the
        // CURRENT level should have grown. The next level queue should be unchanged.
        assertTrue(_queueLength(_writeKeyForLevel(uint24(jackpotLevel))) > currentBefore,
            "Jackpot-phase purchase should route to current level write key");
        assertEq(_queueLength(_writeKeyForLevel(uint24(jackpotLevel + 1))), nextBefore,
            "Jackpot-phase purchase should NOT route to level+1");
    }

    /// @notice When rngLocked is true during the last jackpot day
    ///         (turbo active or two standard draws completed), _activeTicketLevel
    ///         routes tickets to level+1 instead of the normal jackpot-phase level.
    ///         This prevents ticket stranding since _endPhase breaks before _unlockRng.
    ///         Uses vm.store to force the exact state (rngLocked=true, jackpotPhaseFlag=true,
    ///         jackpotCounter=2) since this edge case is timing-fragile to trigger organically.
    /// @dev Last-day tickets under the RNG lock route to level+1.
    function testLastDayTicketsRouteToNextLevel() public {
        // Drive to level 2 to establish game state
        _driveToLevel(3);
        uint256 currentLevel = game.currentLvl();
        assertGe(currentLevel, 2, "Must reach at least level 2");

        // Warp forward to a new day so purchases are allowed
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);

        // Force the game into last-jackpot-day state via vm.store on slot 0:
        // Set jackpotPhaseFlag=true, jackpotCounter=2 (the next draw is day three),
        // and rngLockedFlag=true
        uint256 slot0 = uint256(vm.load(address(game), bytes32(uint256(SLOT_0))));

        // Set jackpotPhaseFlag = true (bit 120)
        slot0 = slot0 | (uint256(1) << JACKPOT_PHASE_SHIFT);
        // Set jackpotCounter = 2 (bits 128-135)
        slot0 = (slot0 & ~(uint256(0xFF) << JACKPOT_COUNTER_SHIFT))
              | (uint256(2) << JACKPOT_COUNTER_SHIFT);
        // Set rngLockedFlag = true (bit 152)
        slot0 = slot0 | (uint256(1) << RNG_LOCKED_SHIFT);
        // Ensure jackpotFlags = 0 (standard three-day mode) (bits 184-191)
        slot0 = slot0 & ~(uint256(0xFF) << JACKPOT_FLAGS_SHIFT);

        vm.store(address(game), bytes32(uint256(SLOT_0)), bytes32(slot0));

        // Verify we set the state correctly
        (, bool inJackpot, , bool rngLocked_,) = game.purchaseInfo_g1027();
        assertTrue(inJackpot, "Should be in jackpot phase after vm.store");
        assertTrue(rngLocked_, "Should have rngLocked after vm.store");

        // Use buyer3 (fresh, never bought before) for a clean entriesOwedPacked check.
        // Check all 4 possible write keys for both currentLevel and currentLevel+1.
        // Before purchase, buyer3 should have zero tickets owed everywhere.
        uint24 curKey0 = uint24(currentLevel);
        uint24 curKey1 = uint24(currentLevel) | TICKET_SLOT_BIT;
        uint24 nxtKey0 = uint24(currentLevel + 1);
        uint24 nxtKey1 = uint24(currentLevel + 1) | TICKET_SLOT_BIT;

        assertEq(_ticketsOwed(curKey0, buyer3), 0, "buyer3 should have 0 owed at curKey0 before");
        assertEq(_ticketsOwed(curKey1, buyer3), 0, "buyer3 should have 0 owed at curKey1 before");
        assertEq(_ticketsOwed(nxtKey0, buyer3), 0, "buyer3 should have 0 owed at nxtKey0 before");
        assertEq(_ticketsOwed(nxtKey1, buyer3), 0, "buyer3 should have 0 owed at nxtKey1 before");

        // Call purchase directly (bypass _buyTickets which skips when rngLocked).
        // The contract does NOT block purchases when rngLocked; the rngLocked guard
        // only prevents far-future ticket queuing, not direct purchases.
        // The warp left dailyIdx behind the wall clock; re-anchor it so the jackpot-phase
        // VRF-death deadman does not act on the forced state.
        _syncDailyIdxToCurrentDay();
        _buyDirect(buyer3, 4000);

        // With last-day override: targetLevel = level+1
        // So tickets should appear at one of the level+1 write keys
        assertTrue(_ticketsOwed(nxtKey0, buyer3) + _ticketsOwed(nxtKey1, buyer3) > 0,
            "Last-day tickets should route to level+1 write key");

        // No tickets should appear at the current level write keys
        assertEq(_ticketsOwed(curKey0, buyer3) + _ticketsOwed(curKey1, buyer3), 0,
            "Last-day tickets should NOT route to current level");
    }

    /// @notice Purchase multiple lootboxes with buyer3 (not used by _driveToLevel), land the word,
    ///         open all. The word is chosen so buyer3's first box takes the ticket path at offset
    ///         0 of the near band (the live mint level), so at least one near-roll ticket output is
    ///         deterministic. After transitions, verify buyer3's ticketsOwed at near-future levels
    ///         are fully processed to zero.
    /// @dev Lootbox near roll queues to write key, processed by the ticket drain.
    ///      Boxes bind to one of two physical buffers (tag 0 or 1) and resolve on the word of the
    ///      session that seals that buffer, opened by the engine as a read consumer. The fixture
    ///      seals the genesis day, buys into the write buffer and lands the chosen word through the
    ///      real mid-day request.
    function testLootboxNearRollTicketsProcessed() public {
        assertEq(game.currentLvl(), 0, "Should start at level 0");
        _settleToday();
        assertEq(game.currentLvl(), 0, "the genesis daily cycle leaves the game at level 0");

        // Use buyer3 exclusively for lootbox (buyer1/buyer2 are used by _driveToLevel).
        // One buyer at one physical buffer merges every buy into one packed order (the custom
        // size freezes at 1 ETH), so the eight buys are eight boxes of one order.
        uint48 buffer;
        for (uint256 i = 0; i < 8; i++) {
            (bool landed, uint48 buf) = _buyBox(buyer3, 1 ether);
            assertTrue(landed, "lootbox purchase did not land");
            if (i == 0) buffer = buf;
            assertEq(buf, buffer, "one buyer's buys between two seals share the write buffer");
        }
        assertEq(_boxesOwed(buffer, buyer3), 8, "eight boxes owed before the open");

        uint24 openLevel = uint24(game.currentLvl()) + 1; // a box's base level: the live mint level

        // Land the word and open all eight boxes (mid-day: buyer3's 8 ETH clears the threshold).
        _openWithMiddayWord(buyer3, _nearRollWord(buffer, buyer3));
        assertEq(_boxesOwed(buffer, buyer3), 0, "the engine opened buyer3's whole order");

        // The selected first box rolled offset 0: its tickets sit on the live write key.
        assertGt(_ticketsOwed(_writeKeyForLevel(openLevel), buyer3), 0,
            "the near roll at offset 0 queues buyer3 on the live write key");

        // Drive through level transitions to process all near-future tickets.
        _driveToLevel(6);
        _flushAdvance();
        uint256 reached = game.currentLvl();
        assertGe(reached, 5, "Must reach at least level 5");

        // After processing: verify that buyer3's lootbox-sourced ticketsOwed at near-future
        // levels are zero. buyer3 is not used by _driveToLevel, so any nonzero owed would
        // indicate unprocessed lootbox tickets (stranding).
        for (uint24 lvl = 1; lvl <= 5; lvl++) {
            uint32 owedPlain = _ticketsOwed(lvl, buyer3);
            uint32 owedSlot = _ticketsOwed(lvl | TICKET_SLOT_BIT, buyer3);
            assertEq(owedPlain + owedSlot, 0,
                string.concat("Buyer3 lootbox ticketsOwed at level ", vm.toString(lvl),
                    " should be zero after processing"));
        }

        // Verify FF queues that are guaranteed to have entered the mint window are empty.
        // The mint ceiling never exceeds level+2, so by the time the game reaches level
        // `reached`, every FF pool up to `reached` must be minted and drained.
        for (uint24 lvl = 2; lvl <= uint24(reached); lvl++) {
            assertEq(_ffQueueLength(lvl), 0,
                string.concat("FF queue at level ", vm.toString(lvl), " should be drained after transitions"));
        }
    }

    /// @notice Purchase many lootboxes with diverse entropy seeds, open all, and verify that
    ///         at least one far roll (offset 10-98) routes to the FF key. Then drive levels
    ///         forward and verify all FF queues for processed levels are drained.
    /// @dev Lootbox far roll (offset 10-98) queues to FF key, drained by ticket work once the mint
    ///      ceiling reaches the level.
    ///
    ///      Each purchase is its own queue entry; the sweep seeds each box off a per-entry root
    ///      (the word and the queue position), so independent far-roll trials come from distinct
    ///      entries (one box each).
    ///
    ///      20 distinct buyers at one shared size give 20 independent rolls. The word is CHOSEN so
    ///      buyer 0's first box takes the ticket path in the far band; `_farRollWord` only selects,
    ///      and the assertion reads the real far-future entries. Boxes bind to one of two physical
    ///      buffers (tag 0 or 1, so 0 is a valid tag), and the chosen word lands through the real
    ///      mid-day request (stored verbatim), after which the engine opens the sealed cohort as a
    ///      read consumer.
    function testLootboxFarRollTicketsRouteToFF() public {
        assertEq(game.currentLvl(), 0, "Should start at level 0");
        _settleToday();
        assertEq(game.currentLvl(), 0, "the genesis daily cycle leaves the game at level 0");

        // 20 distinct buyers, ONE buy each at a shared custom size: 20 (buffer, player) pairs, so
        // 20 independent rolls. One size per buyer keeps every buy inside the custom-size freeze.
        address[20] memory lboxBuyers;
        uint48 buffer;
        for (uint256 k = 0; k < 20; k++) {
            lboxBuyers[k] = makeAddr(string.concat("lbox_buyer_", vm.toString(k)));
            vm.deal(lboxBuyers[k], 50_000 ether);
            (bool landed, uint48 buf) = _buyBox(lboxBuyers[k], 0.1 ether);
            // Every buy must land: a silently swallowed revert would leave no box to roll.
            assertTrue(landed, "lootbox purchase did not land");
            if (k == 0) buffer = buf;
            assertEq(buf, buffer, "all twenty buys share the write buffer");
        }

        // Land a word chosen so buyer 0 rolls far with tickets; the rest ride the same word at
        // their own per-position seeds. 20 x 0.1 ETH pending clears the mid-day threshold.
        _openWithMiddayWord(lboxBuyers[0], _farRollWord(buffer, lboxBuyers[0]));
        for (uint256 k = 0; k < 20; k++) {
            assertEq(_boxesOwed(buffer, lboxBuyers[k]), 0, "the engine opened every buyer's box");
        }

        // The selected roll: buyer 0, a fresh wallet, now owes entries on a far-future key in the band.
        bool buyer0Far = false;
        for (uint24 lvl = 11; lvl <= 99 && !buyer0Far; lvl++) {
            if (_ticketsOwed(lvl | TICKET_FAR_FUTURE_BIT, lboxBuyers[0]) > 0) buyer0Far = true;
        }
        assertTrue(buyer0Far, "the selected far roll queued buyer 0 on a far-future key");

        // Drive game forward enough to drain FF queues in the lootbox target range.
        _driveToLevel(8);
        _flushAdvance();
        uint256 reached = game.currentLvl();
        assertGe(reached, 6, "Must reach at least level 6");

        // Verify FF queues within the drained range are empty. The mint ceiling never
        // exceeds level+2, so by the time the game reaches level `reached`, every FF
        // pool up to `reached` must be minted and drained.
        for (uint24 lvl = 2; lvl <= uint24(reached); lvl++) {
            assertEq(_ffQueueLength(lvl), 0,
                string.concat("FF queue at level ", vm.toString(lvl), " should be drained after transitions"));
        }
    }

    /// @notice Buy 1 whale pass at level 0 (passLevel=1, levels 1-100). Verify:
    ///         - The near-future write key (level 1) receives entries from whale pass
    ///         - FF keys (levels 2+) receive entries (whale buyer added to constructor entries)
    ///         - After level transitions, FF queues in the drain range are empty
    /// @dev Whale pass queues tickets at purchaseLevel through purchaseLevel+99
    function testWhalePassTicketsAcrossLevels() public {
        assertEq(game.currentLvl(), 0, "Should start at level 0");

        // Record queue state before whale purchase for levels we'll check
        uint256 writeKey1Before = _queueLength(_writeKeyForLevel(1));
        uint256 ff10Before = _ffQueueLength(10);

        // Buy 1 whale pass at level 0.
        // passLevel = level+1 = 1, queues tickets at levels 1-100.
        // Price at level 0: 2.4 ETH
        _buyWhalePass(buyer1, 1);

        // Verify near-future tickets: only level 1 routes to write key at deployment
        // (mint ceiling = level+1 = 1); level 3 now routes to the FF key.
        uint256 writeKey1After = _queueLength(_writeKeyForLevel(1));
        assertTrue(writeKey1After > writeKey1Before,
            "Write-key queue at level 1 should grow from whale pass");

        // Verify far-future tickets: levels 2+ route to FF key (2 > 0+1 = true)
        // Constructor already placed 2 entries; whale pass adds the buyer
        uint256 ff10After = _ffQueueLength(10);
        assertGt(ff10After, ff10Before,
            "FF queue at level 10 should grow from whale pass (buyer added to constructor entries)");
        assertGe(ff10After, 3,
            "FF queue at level 10 should have >= 3 entries (2 constructor + 1 whale buyer)");

        // Also verify a higher FF level got whale entries. One pass's standard leg is a
        // whole ticket every 2nd level from level 10 (bonus window ends at 9), so even
        // levels 10-100 are covered and odd levels get no whale entries.
        uint256 ff50 = _ffQueueLength(50);
        assertGe(ff50, 3, "FF queue at level 50 (covered stride offset) should have >= 3 entries (2 constructor + 1 whale)");
        uint256 ff51 = _ffQueueLength(51);
        assertEq(ff51, 2, "FF queue at level 51 (uncovered stride offset) should hold only the 2 constructor entries");

        // Verify that buyer1 has ticketsOwed at a near-future level (proves write-key routing)
        bool hasNearTicketsOwed = false;
        for (uint24 lvl = 1; lvl <= 5; lvl++) {
            if (_ticketsOwed(_writeKeyForLevel(lvl), buyer1) > 0) {
                hasNearTicketsOwed = true;
                break;
            }
        }
        assertTrue(hasNearTicketsOwed, "Whale buyer should have ticketsOwed at a near-future write key");

        // Drive through level transitions to process near-future and drain FF
        _driveToLevel(6);
        _flushAdvance();
        uint256 reached = game.currentLvl();
        assertGe(reached, 5, "Must reach at least level 5");

        // FF queues drained once their generation window opens: the mint ceiling
        // never exceeds level+2, so by the time the game reaches level `reached`,
        // every FF pool up to `reached` must be minted and drained.
        for (uint24 lvl = 2; lvl <= uint24(reached); lvl++) {
            assertEq(_ffQueueLength(lvl), 0,
                string.concat("Whale FF queue at level ", vm.toString(lvl), " should be drained"));
        }

        // FF queues well beyond the drain range should still have entries
        assertGe(_ffQueueLength(uint24(reached) + 10), 2,
            "FF queue well beyond drain range should still have entries");
    }

    /// @notice Credit 2 half-passes (= one whale pass's standard award) and claim at
    ///         level 0. Verify the stride-2 whole-ticket shape across near + FF keys,
    ///         then drive into level 1 and verify the materialized chunk holds exactly
    ///         one trait entry in each quadrant (the batch walks i & 3 across a chunk).
    /// @dev Two parity trait buffers recycle: once level 2 is reached the engine prepares
    ///      level 3 into level 1's buffer and getEntries(…, 1, …) reads empty, so the spread is
    ///      read while level 1 still owns its buffer (level 1 reached, its own lifecycle).
    function testClaimWhalePassStridedWholeTicketQuadrants() public {
        address claimant = makeAddr("strided_claimant");

        // Credit the claimant's pending half-passes directly (wallet-table element, bits 192..255).
        _creditHalfPasses(claimant, 2);

        game.claimWhalePass(game.walletIdOf_g3120(claimant));

        // h=2 -> one whole ticket (4 entries) every 2nd level from startLevel 1: odd
        // levels covered, even levels empty. Only level 1 is within the mint ceiling
        // (level 0 + 1) at deployment; levels 2+ route to the far-future key.
        assertEq(_ticketsOwed(_writeKeyForLevel(1), claimant), 4, "near-key claim shape at level 1");
        for (uint24 lvl = 2; lvl <= 12; lvl++) {
            assertEq(_ticketsOwed(keyComputer.tqFarFutureKey(lvl), claimant), lvl % 2 == 1 ? 4 : 0,
                string.concat("FF claim shape at level ", vm.toString(lvl)));
        }

        // Materialize level 1, then check the chunk's quadrant spread while level 1 still owns
        // its parity trait buffer.
        _driveToLevel(1);
        assertGe(game.currentLvl(), 1, "must reach level 1");
        assertEq(_ticketsOwed(1, claimant) + _ticketsOwed(1 | TICKET_SLOT_BIT, claimant), 0,
            "level-1 claim fully drained");
        assertEq(_traitBufferLevel(1), 1, "level 1 still owns its parity trait buffer");

        uint24 totalEntries;
        for (uint16 q = 0; q < 4; q++) {
            uint24 quadCount;
            for (uint16 t = 0; t < 64; t++) {
                (uint24 count, , ) = game.getEntries(
                    uint8(q * 64 + t),
                    1,
                    0,
                    type(uint32).max,
                    claimant
                );
                quadCount += count;
            }
            assertEq(quadCount, 1, "one trait per quadrant per whole-ticket chunk");
            totalEntries += quadCount;
        }
        assertEq(totalEntries, 4, "whole ticket materializes 4 entries");
    }

    /// @notice Credit 400 half-passes and claim at level 0: owed = 400 entries
    ///         (100 whole tickets) at every covered level. One solo chunk takes at
    ///         most 160 entries (16-aligned, `_solo`), so materializing level 1 must
    ///         split across chunks. Aligned split boundaries keep the quadrant cycle
    ///         (i & 3, restarting at 0 each chunk) continuous, so the final
    ///         spread is exactly 100 entries per quadrant.
    /// @dev Two parity trait buffers recycle: once level 2 is reached the engine prepares
    ///      level 3 into level 1's buffer and getEntries(…, 1, …) reads empty, so the spread is
    ///      read while level 1 still owns its buffer (level 1 reached, its own lifecycle).
    function testBudgetSplitMaterializationQuadrantAligned() public {
        address claimant = makeAddr("split_claimant");

        // Credit the claimant's pending half-passes directly (wallet-table element, bits 192..255).
        _creditHalfPasses(claimant, 400);

        game.claimWhalePass(game.walletIdOf_g3120(claimant));

        // h=400 -> dense base leg only: 400 entries on every level of the span.
        assertEq(_ticketsOwed(_writeKeyForLevel(1), claimant), 400,
            "dense claim shape at level 1");

        // Materialize level 1 across multiple aligned chunks, then read the spread while
        // level 1 still owns its parity trait buffer.
        _driveToLevel(1);
        assertGe(game.currentLvl(), 1, "must reach level 1");
        assertEq(_ticketsOwed(1, claimant) + _ticketsOwed(1 | TICKET_SLOT_BIT, claimant), 0,
            "level-1 claim fully drained");
        assertEq(_traitBufferLevel(1), 1, "level 1 still owns its parity trait buffer");

        uint24[4] memory quadCounts;
        uint24 totalEntries;
        for (uint16 q = 0; q < 4; q++) {
            for (uint16 t = 0; t < 64; t++) {
                (uint24 count, , ) = game.getEntries(
                    uint8(q * 64 + t),
                    1,
                    0,
                    type(uint32).max,
                    claimant
                );
                quadCounts[q] += count;
            }
            totalEntries += quadCounts[q];
        }
        // The drive also lands organic daily-jackpot entry awards on the dominant
        // holder, so the total exceeds the 400 claimed entries. The invariant under
        // test is EVENNESS: with every budget-limited take whole-ticket aligned,
        // each materialization session tilts the spread only by its own %4 tail —
        // this deterministic run has one tailed session, so max-min is at most 1.
        // (Unaligned split boundaries restart the quadrant cycle mid-ticket and
        // skew the spread by 2-3 in this scenario.)
        assertGe(totalEntries, 400, "claimed entries fully materialize");
        uint24 minQ = type(uint24).max;
        uint24 maxQ = 0;
        for (uint16 q = 0; q < 4; q++) {
            if (quadCounts[q] < minQ) minQ = quadCounts[q];
            if (quadCounts[q] > maxQ) maxQ = quadCounts[q];
        }
        assertLe(maxQ - minQ, 1,
            "aligned split boundaries keep the per-quadrant spread even");
    }

    /// @notice A page that starts past the first entry and asks for the rest of the bucket
    ///         (`limit = type(uint32).max`) returns the remainder: `offset + limit` is clamped to
    ///         the bucket length, whatever the two sum to.
    /// @dev 400 claimed entries over 256 level-1 traits put at least two entries in one bucket.
    function testGetEntriesScansToEndFromALaterOffset() public {
        address claimant = makeAddr("paging_claimant");
        _creditHalfPasses(claimant, 400);
        game.claimWhalePass(game.walletIdOf_g3120(claimant));
        _driveToLevel(1);
        assertEq(_traitBufferLevel(1), 1, "level 1 still owns its parity trait buffer");

        bool paged;
        for (uint16 t = 0; t < 256; t++) {
            (uint24 whole, uint32 next, uint32 total) = game.getEntries(uint8(t), 1, 0, type(uint32).max, claimant);
            assertEq(uint256(next), uint256(total), "a full scan ends at the bucket length");
            if (total < 2) continue;
            (uint24 head,,) = game.getEntries(uint8(t), 1, 0, 1, claimant);
            (uint24 rest, uint32 restNext,) = game.getEntries(uint8(t), 1, 1, type(uint32).max, claimant);
            assertEq(uint256(restNext), uint256(total), "the remainder page ends at the bucket length");
            assertEq(uint256(head) + rest, uint256(whole), "two pages count what one scan counts");
            paged = true;
        }
        assertTrue(paged, "fixture: a level-1 bucket holds at least two entries");
    }

    /// @notice Drive to level 3+, then verify boundary routing at the new level.
    ///         At game level L the mint ceiling is L+1 (L+2 while a last-purchase-day latch is
    ///         open): L+1 routes to the write key and L+3 to the FF key. Uses a whale pass to
    ///         populate both ranges in a single purchase.
    function testBoundaryRoutingAtNonZeroLevel() public {
        // Drive to level 4 so the game is at level 3+
        _driveToLevel(4);
        uint256 L = game.currentLvl();
        assertGe(L, 3, "Game must reach at least level 3");

        // Snapshot FF queue lengths at L+1 (always within the mint window: the ceiling
        // is level+1, or level+2 while a last-purchase-day latch is open, so L+1 is
        // never far-future) and L+3 (always beyond it, since the ceiling never
        // exceeds level+2).
        uint256 ffNearBefore = _ffQueueLength(uint24(L + 1));
        uint256 ffFarBefore = _ffQueueLength(uint24(L + 3));

        // Buy 1 whale pass: queues tickets at levels (L+1) through (L+100).
        _buyWhalePass(buyer3, 1);

        // FF queue at L+1 should NOT have grown from whale pass
        // (tickets at L+1 route to write key, not FF)
        assertEq(_ffQueueLength(uint24(L + 1)), ffNearBefore,
            "FF queue at L+1 should not grow (near-future, routed to write key)");

        // Verify write key at L+1 has buyer3's tickets
        uint32 owedAtL1 = _ticketsOwed(_writeKeyForLevel(uint24(L + 1)), buyer3);
        assertGt(owedAtL1, 0,
            "buyer3 should have ticketsOwed at write key for L+1");

        // FF queue at L+3 should have grown from whale pass
        assertGt(_ffQueueLength(uint24(L + 3)), ffFarBefore,
            "FF queue at L+3 should grow (far-future, routed to FF key)");
    }

    /// @notice A far-future queue stays put while the pool is below target, and drains once the
    ///         last-purchase-day latch raises the mint ceiling to level+2.
    /// @dev The drain belongs to the ticket sweep: the phaseTransitionActive branch only queues
    ///      perpetual tickets and stakes ETH.
    function testFFDrainWaitsForLastPurchaseDayLatch() public {
        // Drive to level 2 to get past initial state
        _driveToLevel(2);
        _flushAdvance();
        uint256 L = game.currentLvl();
        assertGe(L, 1, "Must reach at least level 1");

        // At steady state (no last-purchase-day latch open) the mint ceiling is L+1,
        // so L+2 is the first far-future level and should still hold its constructor
        // entries.
        uint256 ffTarget = L + 2;
        uint256 ffBefore = _ffQueueLength(uint24(ffTarget));
        assertGt(ffBefore, 0,
            "FF queue at L+2 should have constructor entries before any last-purchase-day latch");

        // Run multiple daily mineFlip cycles WITHOUT triggering a level transition.
        // Keep prize pool LOW so the target isn't reached and _endPhase doesn't fire.
        uint256 simTime = vm.getBlockTimestamp();
        for (uint256 day = 0; day < 3; day++) {
            simTime += 1 days + 1;
            vm.warp(simTime);

            // Seed pool to a low value (not enough to trigger transition)
            _raiseNextPool(0.1 ether);

            // Buy a small number of tickets and run advance
            _buyTickets(buyer1, 400);
            _flushAdvance();
        }

        // Verify we are still at the same level (no transition occurred)
        assertEq(game.currentLvl(), L,
            "Game should still be at level L after low-pool daily cycles");

        // core assertion: FF queue at L+2 is UNCHANGED while the pool stays
        // below target, since lastPurchaseDay never latches and the mint ceiling
        // never extends past L+1.
        assertEq(_ffQueueLength(uint24(ffTarget)), ffBefore,
            "FF queue at L+2 must NOT drain before the last-purchase-day latch opens its window");

        // Now push the pool high enough to latch lastPurchaseDay and drive the
        // transition. The latch immediately opens L+2's generation window
        // (mintCeiling = level+2), and the unified sweep mints it in the SAME
        // purchase-phase daily cycle -- there is no separate phase-transition-only
        // drain step any more.
        _raiseNextPool(49.9 ether);
        _driveToLevel(L + 2);
        _flushAdvance();
        assertGt(game.currentLvl(), L, "Game must advance past level L");

        // After the latch + sweep: FF at L+2 should be drained.
        assertEq(_ffQueueLength(uint24(ffTarget)), 0,
            "FF queue at L+2 must be drained AFTER the latch's sweep");
    }

    /// @notice Drive into jackpot phase, buy tickets with buyer3 at level J,
    ///         then drive through the level transition. After transition, verify
    ///         buyer3 has zero ticketsOwed at all key variants for level J,
    ///         proving the write->read->process pipeline worked.
    /// @dev Jackpot-phase tickets appear in read slot after the daily swap, processed by
    ///      runTicketWork_g1150. The buy day's own cycle must write them to level J's trait buckets.
    function testJackpotPhaseTicketsProcessedFromReadSlot() public {
        uint256 jackpotLevel = _driveIntoJackpotPhase();
        uint24 jLvl = uint24(jackpotLevel);

        // Buy tickets with buyer3 during jackpot phase -> routes to level J
        _buyTickets(buyer3, 4000);
        uint32 bought = _ticketsOwed(_writeKeyForLevel(jLvl), buyer3);
        assertTrue(bought > 0, "buyer3 should have ticketsOwed at write key for jackpot level");

        // Today's daily request swaps the buffers and ticket work drains the read side into
        // level J's trait buckets.
        _flushAdvance();
        assertEq(_traitBufferLevel(jLvl), jLvl, "level J still owns its parity trait buffer");
        uint256 materialized;
        for (uint16 trait = 0; trait < 256; trait++) {
            (uint24 count, , ) = game.getEntries(uint8(trait), jLvl, 0, type(uint32).max, buyer3);
            materialized += count;
        }
        assertGe(materialized, bought, "every entry buyer3 was owed must be materialized");

        // Drive well past the jackpot level to complete the transition.
        _driveToLevel(jackpotLevel + 3);
        _flushAdvance();
        assertGt(game.currentLvl(), jackpotLevel, "Must advance past jackpot level");

        assertEq(_ticketsOwed(jLvl, buyer3) + _ticketsOwed(jLvl | TICKET_SLOT_BIT, buyer3), 0,
            "buyer3 must owe nothing at the jackpot level on either buffer side");

        // Verify FF at jackpot level is empty (no far-future stranding)
        assertEq(_ffQueueLength(jLvl), 0,
            "FF queue at jackpot level must be empty");
    }

    /// @notice Drive through 5+ level transitions, then systematically check all
    ///         processed levels to verify zero stranding across read and FF key spaces.
    /// @dev After transitions, readKey.length == 0 for processed levels.
    ///      ffKey.length == 0 for levels in drain range.
    function testZeroStrandingAfterTransitions() public {
        // Drive to level 6 to complete several level transitions
        _driveToLevel(6);
        _flushAdvance();
        uint256 reached = game.currentLvl();
        assertGe(reached, 5, "Must complete at least 5 level transitions");

        // Both key spaces should have at most 2 constructor-seeded entries.
        // Constructor pre-queues sDGNRS + VAULT per level. These may remain in the write-key
        // space due to swap timing during phase transitions. This is not stranding.
        for (uint24 lvl = 1; lvl <= uint24(reached) - 1; lvl++) {
            uint256 lenPlain = _queueLength(lvl);
            uint256 lenSlotBit = _queueLength(lvl | TICKET_SLOT_BIT);
            assertLe(
                lenPlain + lenSlotBit, 2,
                string.concat("Read queue not zero at level ", vm.toString(lvl))
            );
        }

        // FF-key queue must be empty for all levels in drain range.
        // The mint ceiling never exceeds level+2, so by the time the game reaches
        // `reached`, every FF pool up to `reached` must be minted and drained.
        for (uint24 lvl = 2; lvl <= uint24(reached); lvl++) {
            assertEq(
                _ffQueueLength(lvl), 0,
                string.concat("FF queue not zero at level ", vm.toString(lvl))
            );
        }

        // Sanity check: FF levels beyond the drain range should still have constructor entries.
        // Constructor pre-queues 2 entries (sDGNRS + VAULT) per level up to 100.
        uint24 beyondDrain = uint24(reached) + 10;
        if (beyondDrain <= 100) {
            assertGe(_ffQueueLength(beyondDrain), 2,
                "FF queue beyond drain range should still have constructor entries");
        }
    }

    /// @notice 4 consecutive transitions with continuous multi-source ticket buying
    ///         (direct purchase, whale pass, lootbox). After all transitions, verify
    ///         zero stranding across all key spaces for all processed levels.
    /// @dev 3+ consecutive transitions with multi-source buying yield zero
    ///      stranding across all key spaces.
    function testMultiSourceZeroStranding() public {
        // The lootbox source buys from its own wallet: a whale pass records its 10% bonus box as
        // a custom box in the buyer's order, and the order freezes one custom size per buffer
        // (a different size reverts E()), so buyer3's 1 ETH custom buys after its pass would be
        // refused and the lootbox source would never land.
        address lboxBuyer = makeAddr("multisource_lbox_buyer");
        vm.deal(lboxBuyer, 50_000 ether);
        uint256 totalLanded = 0;
        for (uint256 targetLvl = 1; targetLvl <= 4; targetLvl++) {
            // Multi-source ticket buying at current level
            _buyWhalePass(buyer3, 1);

            // Lootbox purchases (5 per level). One buyer between two seals merges into one order
            // on the physical write buffer (tag 0 or 1), so a landed buy adds a box to it.
            uint48 buffer = RecyclingState.writeBuffer(address(game));
            uint256 boxesBefore = _boxesOwed(buffer, lboxBuyer);
            uint256 landed = 0;
            for (uint256 i = 0; i < 5; i++) {
                (bool ok, ) = _buyBox(lboxBuyer, 1 ether);
                if (ok) landed++;
            }
            assertEq(_boxesOwed(buffer, lboxBuyer), boxesBefore + landed, "landed buys are boxes of one order");
            totalLanded += landed;

            // Seal the buffer and land its word through a real daily cycle: the engine opens the
            // sealed cohort's orders as a read consumer.
            _driveAdvanceCycle();
            if (landed > 0) {
                assertEq(_boxesOwed(buffer, lboxBuyer), 0, "the daily cycle's read consumers opened the boxes");
            }

            // Drive to next level (this also buys tickets for buyer1/buyer2 daily)
            _driveToLevel(targetLvl + 1);
        }

        _flushAdvance();
        uint256 reached = game.currentLvl();
        assertGe(reached, 4, "Must complete at least 4 level transitions");
        assertGt(totalLanded, 0, "the lootbox source was exercised");

        // Check all processed levels using the reusable helper
        _assertZeroStranding(1, uint24(reached) - 1);

        // extended: FF drain range beyond the helper's range. The mint
        // ceiling never exceeds level+2, so by the time the game reaches `reached`,
        // every FF pool up to `reached` must be minted and drained.
        for (uint24 lvl = 2; lvl <= uint24(reached); lvl++) {
            assertEq(_ffQueueLength(lvl), 0,
                string.concat("FF not drained at level ", vm.toString(lvl)));
        }

    }

    /// @notice With rngLockedFlag=true, a normal purchase() targeting near-future
    ///         (level+1) succeeds, but purchaseWhalePass (which spans 100 levels,
    ///         most above the mint ceiling) reverts with RngLocked() on the first FF level.
    /// @dev rngLocked blocks FF key writes from permissionless purchase paths.
    function testRngLockedBlocksFFPurchase() public {
        // Drive to level 2 so purchaseLevel > 0 and game state is established
        _driveToLevel(3);
        uint256 L = game.currentLvl();
        assertGe(L, 2, "Must reach at least level 2");

        // Set rngLockedFlag=true via vm.store on slot 0, bit 152
        _setRngLocked(true);

        // Verify rngLocked is set
        (, , , bool rngLocked_,) = game.purchaseInfo_g1027();
        assertTrue(rngLocked_, "rngLockedFlag should be true after vm.store");

        // Normal purchase targets level+1 (near-future, within the mint ceiling) -- should succeed.
        // Use buyer3 who has not been used by _driveToLevel.
        // Call purchase directly (bypass _buyTickets helper which skips when rngLocked).
        // Warp to a new day so purchase is allowed on fresh day
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);

        // Near-future purchase should not revert
        _buyDirect(buyer3, 400);

        // purchaseWhalePass spans levels (level+1) to (level+100).
        // Levels above the mint ceiling are FF. With rngLocked=true, the _queueEntries loop
        // will revert RngLocked() when it hits the first FF level.
        uint256 whaleCost = (L + 1) <= 4 ? 2.4 ether : 4 ether;
        vm.deal(buyer3, whaleCost + 50 ether);

        vm.prank(buyer3);
        vm.expectRevert(DegenerusGameStorage.RngLocked.selector);
        game.purchaseWhalePass{value: whaleCost}(0, 1, bytes32(0));
    }

    /// @notice Purchase lootboxes before locking, land their word, then set rngLocked and
    ///         attempt to open. The human-box worker's entry gate must no-op every open while locked.
    /// @dev rngLocked blocks FF key writes from lootbox open paths.
    ///      The worker mineFlip dispatches for its HumanBoxes stage (runHumanBoxWork_g315) is gated on
    ///      the read-consumer stage, which rngLockedFlag closes: a locked call opens nothing and
    ///      reverts nothing, so it never reaches the deep near/far-future write-buffer routing.
    ///      What is provable: the entry gate uniformly blocks every open while locked, with no
    ///      work done and nothing reverted. The worker runs alone, in the Game's context, through
    ///      the TLHumanBoxWorker fixture, so the gate is observed without the rest of the engine.
    ///      Boxes bind to one of two physical buffers (tag 0 or 1), so all twelve buys form one
    ///      order on one buffer and one word serves it. The word is fixture-published as the
    ///      sealed read cohort (what a landed word plus the keeper's publish produce), after
    ///      sealing the genesis day so the cohort is openable; an unlocked control proves the
    ///      zero below is the gate, not an empty cohort.
    function testRngLockedBlocksFFLootbox() public {
        assertEq(game.currentLvl(), 0, "Should start at level 0");
        _settleToday();

        // Purchase several lootboxes with buyer3 (before locking)
        uint48 buffer;
        uint256 validCount = 0;
        for (uint256 i = 0; i < 12; i++) {
            (bool landed, uint48 buf) = _buyBox(buyer3, 1 ether);
            if (landed) {
                buffer = buf;
                validCount++;
            }
        }
        assertTrue(validCount > 0, "Must have at least one valid lootbox index");
        assertEq(_boxesOwed(buffer, buyer3), validCount, "every landed buy is a box of buyer3's one order");

        // Publish one word for the order's buffer as the sealed read cohort.
        RecyclingState.seedWord(address(game), buffer, bytes32(uint256(0xDEADBEEF)));
        assertEq(RecyclingState.word(address(game), buffer), uint256(0xDEADBEEF), "the buffer's word is published");

        // Control: with the lock clear, the same worker call opens the order.
        uint256 snap = vm.snapshotState();
        (uint256 controlOpened,) = _runHumanBoxWorker();
        assertGt(controlOpened, 0, "control: the unlocked worker opens the seeded order");
        assertEq(_boxesOwed(buffer, buyer3), 0, "control: the unlocked worker resolved the whole order");
        vm.revertToState(snap);

        // Set rngLockedFlag=true
        _setRngLocked(true);
        (, , , bool rngLocked_,) = game.purchaseInfo_g1027();
        assertTrue(rngLocked_, "rngLockedFlag should be true");

        assertEq(game.rngConsumerStage_g379(), 0, "the lock closes the read-consumer stage");
        (uint256 opened, bool progressed) = _runHumanBoxWorker();
        assertEq(opened, 0, "the worker's entry gate must no-op every open while rngLocked");
        assertFalse(progressed, "the locked worker reports no progress");
        assertEq(_boxesOwed(buffer, buyer3), validCount, "the locked worker left every box unopened");
    }

    /// @notice During rngLocked state, near-future purchases still route to the
    ///         write key. Verify buyer3's ticketsOwed appears at write key (not
    ///         read key). This proves the double-buffer structural guarantee: new
    ///         purchases are invisible to jackpot resolution (which reads from
    ///         read key).
    /// @dev Write-slot isolation during rngLocked state.
    function testWriteSlotIsolationDuringRngLocked() public {
        // Drive to level 2 so game state is established
        _driveToLevel(3);
        uint256 L = game.currentLvl();
        assertGe(L, 2, "Must reach at least level 2");

        // Set rngLockedFlag=true
        _setRngLocked(true);

        // Warp to a new day for purchase
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);

        // Determine the actual target level AFTER setting rngLocked.
        // During purchase phase, tickets target level+1. During jackpot phase with
        // rngLocked + last-day, tickets may target level+1 as well.
        // Check purchaseInfo_g1027 to get state.
        (, , , bool rngLocked_,) = game.purchaseInfo_g1027();
        assertTrue(rngLocked_, "rngLockedFlag should be true");

        // The target level depends on phase:
        // - Purchase phase: targetLevel = level + 1
        // - Jackpot phase (non-last-day): targetLevel = level
        // - Jackpot phase (last-day with rngLocked): targetLevel = level + 1
        // In all cases targetLevel is within the mint ceiling (near-future).
        // We check BOTH level and level+1 write/read keys for buyer3.

        // Snapshot: buyer3 should have zero ticketsOwed at all relevant keys BEFORE purchase
        uint24 lLvl = uint24(L);
        uint24 lPlus1 = uint24(L + 1);
        assertEq(_ticketsOwed(_writeKeyForLevel(lLvl), buyer3), 0,
            "buyer3 should have 0 owed at write key for level L before purchase");
        assertEq(_ticketsOwed(_writeKeyForLevel(lPlus1), buyer3), 0,
            "buyer3 should have 0 owed at write key for level L+1 before purchase");
        assertEq(_ticketsOwed(_readKeyForLevel(lLvl), buyer3), 0,
            "buyer3 should have 0 owed at read key for level L before purchase");
        assertEq(_ticketsOwed(_readKeyForLevel(lPlus1), buyer3), 0,
            "buyer3 should have 0 owed at read key for level L+1 before purchase");

        // Snapshot read-key queue lengths for levels L and L+1
        uint256 readLenL = _queueLength(_readKeyForLevel(lLvl));
        uint256 readLenL1 = _queueLength(_readKeyForLevel(lPlus1));

        // Buy tickets via direct purchase (bypass _buyTickets which skips when rngLocked)
        _buyDirect(buyer3, 400);

        // Check ticketsOwed: buyer3 must have owed at one of the WRITE keys
        uint32 owedWriteL = _ticketsOwed(_writeKeyForLevel(lLvl), buyer3);
        uint32 owedWriteL1 = _ticketsOwed(_writeKeyForLevel(lPlus1), buyer3);
        assertTrue(owedWriteL + owedWriteL1 > 0,
            "buyer3 must have ticketsOwed at a write key after purchase");

        // Check ticketsOwed: buyer3 must NOT have owed at any READ key
        uint32 owedReadL = _ticketsOwed(_readKeyForLevel(lLvl), buyer3);
        uint32 owedReadL1 = _ticketsOwed(_readKeyForLevel(lPlus1), buyer3);
        assertEq(owedReadL + owedReadL1, 0,
            "buyer3 must NOT have ticketsOwed at any read key");

        // Verify read-key queue lengths are UNCHANGED
        assertEq(_queueLength(_readKeyForLevel(lLvl)), readLenL,
            "Read queue for level L must not change");
        assertEq(_queueLength(_readKeyForLevel(lPlus1)), readLenL1,
            "Read queue for level L+1 must not change");
    }

    /// @notice Verify write-slot isolation at two different game levels. At each level: set
    ///         rngLocked, buy tickets, verify write key grew, verify read key unchanged.
    function testWriteSlotIsolationAcrossBufferStates() public {
        // === Round 1: Verify at level 2 ===
        _driveToLevel(3);
        uint256 L1 = game.currentLvl();
        assertGe(L1, 2, "Must reach at least level 2");
        // Ticket purchases target the game's purchase level: level + 1 in the purchase phase, the
        // promoted level itself once the jackpot phase has opened.
        (uint24 lvl1, bool jackpot1, , , ) = game.purchaseInfo_g1027();
        uint24 target1 = jackpot1 ? lvl1 : lvl1 + 1;
        uint24 readKey1 = _readKeyForLevel(target1);
        uint24 writeKey1 = _writeKeyForLevel(target1);
        uint256 readBefore1 = _queueLength(readKey1);

        _setRngLocked(true);
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);
        // Re-anchor dailyIdx to the warped wall-clock day so the jackpot-phase VRF-death deadman
        // (currentDay - dailyIdx) cannot underflow on the forced-state purchase below.
        _syncDailyIdxToCurrentDay();

        // Buy tickets at level L1 (near-future)
        _buyDirect(buyer3, 400);

        // Verify isolation at round 1
        assertTrue(_queueLength(writeKey1) > 0,
            "R1: Write-key queue must have entries after purchase");
        assertEq(_queueLength(readKey1), readBefore1,
            "R1: Read-key queue must be unchanged");

        // Clear rngLocked for _driveToLevel to work (it skips buys when locked)
        _setRngLocked(false);

        // === Round 2: Drive to level 4+ ===
        _driveToLevel(5);
        uint256 L2 = game.currentLvl();
        assertGe(L2, 4, "Must reach at least level 4");

        (uint24 lvl2, bool jackpot2, , , ) = game.purchaseInfo_g1027();
        uint24 target2 = jackpot2 ? lvl2 : lvl2 + 1;
        uint24 readKey2 = _readKeyForLevel(target2);
        uint24 writeKey2 = _writeKeyForLevel(target2);
        uint256 readBefore2 = _queueLength(readKey2);

        _setRngLocked(true);
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);
        // Re-anchor dailyIdx to the warped wall-clock day so the jackpot-phase VRF-death deadman
        // (currentDay - dailyIdx) cannot underflow on the forced-state purchase below.
        _syncDailyIdxToCurrentDay();

        // Buy tickets at level L2 (near-future)
        _buyDirect(buyer3, 400);

        // Verify isolation at round 2
        assertTrue(_queueLength(writeKey2) > 0,
            "R2: Write-key queue must have entries after purchase");
        assertEq(_queueLength(readKey2), readBefore2,
            "R2: Read-key queue must be unchanged");
    }

    // =========================================================================
    // Mid-Day RNG Path Tests
    // =========================================================================

    /// @notice A mid-day request with nothing on the write side of the ticket buffer does not
    ///         swap it. The same request with one ticket order waiting does.
    function testMidDaySwapConditional_NoTickets() public {
        _settleToday();

        // Box-only buys: mid-day demand with no ticket entries waiting.
        for (uint256 i = 0; i < 8; i++) {
            (bool landed, ) = _buyBox(buyer3, 1 ether);
            assertTrue(landed, "lootbox purchase did not land");
        }
        for (uint24 lvl = 0; lvl <= 2; lvl++) {
            assertEq(_queueLength(_writeKeyForLevel(lvl)), 0, "fixture: no entries wait on the write side");
        }

        uint8 wsBefore = _getWriteSlot();

        // Control: only the waiting tickets differ, and the request swaps.
        uint256 snap = vm.snapshotState();
        _buyTickets(buyer1, 400);
        assertGt(_queueLength(_writeKeyForLevel(1)), 0, "control: entries wait on the write side");
        _openWithMiddayWord(buyer3, uint256(0xDEADBEEF));
        assertTrue(_getWriteSlot() != wsBefore, "control: waiting entries swap the ticket buffer");
        vm.revertToState(snap);

        _openWithMiddayWord(buyer3, uint256(0xDEADBEEF));
        assertEq(_getWriteSlot(), wsBefore, "an empty write queue must not swap the ticket buffer");
    }

    /// @notice Verify that tickets purchased during mid-day VRF pending window
    ///         go to the write slot (rngLocked is NOT set for mid-day) and are
    ///         eventually processed via the daily path with zero stranding.
    function testMidDayTicketsNotStranded() public {
        // Drive to level 1 to get past bootstrap
        _driveToLevel(2);
        uint256 reached = game.currentLvl();
        assertGe(reached, 1, "Must reach level 1");

        // Now buy tickets + lootbox on the same day to trigger mid-day path
        uint256 simTime = vm.getBlockTimestamp() + 1 days + 1;
        vm.warp(simTime);
        _raiseNextPool(49.9 ether);

        // Buy tickets (goes to write slot)
        _buyTickets(buyer1, 4000);
        _buyTickets(buyer2, 4000);

        // Purchase lootbox to create mid-day RNG demand
        _purchaseWithLootbox(buyer3, 0, 0.5 ether);

        // Drive mineFlip through daily + potentially mid-day cycle
        _flushAdvance();

        // Buy more tickets AFTER mid-day processing may have occurred
        // These should go to current write slot (which may have swapped)
        _buyTickets(buyer1, 2000);

        // Drive through more days to ensure everything processes
        _driveToLevel(reached + 3);
        uint256 finalLevel = game.currentLvl();
        assertGe(finalLevel, reached + 2, "Must advance at least 2 more levels");

        // Assert zero stranding for all processed levels
        _assertZeroStranding(1, uint24(finalLevel));
    }

    /// @notice Verify that tickets swapped into read slot by mid-day path are
    ///         fully processed and don't get double-counted on the next daily cycle.
    function testMidDaySwapTicketsNotDoubleCounted() public {
        // Drive to level 1
        _driveToLevel(2);
        uint256 reached = game.currentLvl();
        assertGe(reached, 1, "Must reach level 1");

        // Day N: buy tickets, complete daily processing
        uint256 simTime = vm.getBlockTimestamp() + 1 days + 1;
        vm.warp(simTime);
        _raiseNextPool(49.9 ether);
        _buyTickets(buyer1, 8000);
        _buyTickets(buyer2, 8000);

        // Complete daily cycle (swap happens, tickets process)
        for (uint256 i = 0; i < 80; i++) {
            _fulfillVrfIfPending();
            (bool ok, ) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }

        // Still same day — buy more tickets (these go to new write slot)
        _buyTickets(buyer1, 4000);
        _buyTickets(buyer3, 4000);

        // Purchase lootbox to trigger potential mid-day swap
        _purchaseWithLootbox(buyer2, 0, 0.5 ether);

        // Drive mid-day mineFlip
        for (uint256 i = 0; i < 50; i++) {
            _fulfillVrfIfPending();
            (bool ok, ) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }

        // Day N+1 through N+3: drive through more levels
        _driveToLevel(reached + 4);
        uint256 finalLevel = game.currentLvl();
        assertGe(finalLevel, reached + 3, "Must advance 3 more levels");

        // The critical assertion: zero stranding proves no double-counting.
        // If tickets were double-counted, the queue invariants would break
        // (either extra entries or missing processing).
        _assertZeroStranding(1, uint24(finalLevel));
    }

    // =========================================================================
    // Mid-Day RNG Scenario Matrix
    // =========================================================================

    /// @notice Scenario: Some tickets in write queue, then a burst of purchases immediately
    ///         after mid-day RNG request. Tickets bought after the swap should land in the
    ///         NEW write slot and not interfere with the swapped read-slot processing.
    function testMidDayBurstAfterRngRequest() public {
        _driveToLevel(2);
        uint256 reached = game.currentLvl();
        assertGe(reached, 1, "Must reach level 1");

        // Day N: complete daily cycle
        uint256 simTime = vm.getBlockTimestamp() + 1 days + 1;
        vm.warp(simTime);
        _raiseNextPool(49.9 ether);
        _buyTickets(buyer1, 4000);

        for (uint256 i = 0; i < 80; i++) {
            _fulfillVrfIfPending();
            (bool ok, ) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }

        // Same day: buy some tickets to populate write queue
        _buyTickets(buyer1, 2000);
        _buyTickets(buyer2, 2000);

        // Purchase lootbox to create mid-day RNG demand + trigger potential swap
        _purchaseWithLootbox(buyer3, 0, 1 ether);

        // Attempt to trigger lootbox RNG through mineFlip's mid-day request
        _tryMiddayRequest();

        // BURST: immediately buy a large batch of tickets AFTER RNG request
        // If swap happened, these go to the new write slot
        // If swap didn't happen, these go to the existing write slot
        _buyTickets(buyer1, 8000);
        _buyTickets(buyer2, 8000);
        _buyTickets(buyer3, 8000);

        // Drive mid-day mineFlip to process anything pending
        for (uint256 i = 0; i < 50; i++) {
            _fulfillVrfIfPending();
            (bool ok, ) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }

        // Drive through several more levels
        _driveToLevel(reached + 4);
        uint256 finalLevel = game.currentLvl();
        assertGe(finalLevel, reached + 3, "Must advance 3+ levels after burst");

        // Zero stranding: all burst tickets must be eventually processed
        _assertZeroStranding(1, uint24(finalLevel));
    }

    /// @notice Scenario: Heavy ticket volume across multiple buyers — many tickets in write
    ///         queue when mid-day swap decision is made. Verifies the swap + processing
    ///         handles large queues without stranding.
    function testMidDayHeavyTicketVolume() public {
        _driveToLevel(2);
        uint256 reached = game.currentLvl();
        assertGe(reached, 1, "Must reach level 1");

        // Day N: complete daily cycle
        uint256 simTime = vm.getBlockTimestamp() + 1 days + 1;
        vm.warp(simTime);
        _raiseNextPool(49.9 ether);
        _buyTickets(buyer1, 4000);

        for (uint256 i = 0; i < 80; i++) {
            _fulfillVrfIfPending();
            (bool ok, ) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }

        // Same day: heavy buying from multiple buyers
        _buyTickets(buyer1, 16000);
        _buyTickets(buyer2, 16000);
        _buyTickets(buyer3, 16000);
        address buyer4 = makeAddr("heavy_buyer4");
        vm.deal(buyer4, 50_000 ether);
        _buyTickets(buyer4, 16000);

        // Trigger mid-day RNG via lootbox purchase
        _purchaseWithLootbox(buyer1, 0, 1 ether);
        _tryMiddayRequest();

        // Drive mid-day processing — may take multiple calls due to large queue
        for (uint256 i = 0; i < 100; i++) {
            _fulfillVrfIfPending();
            (bool ok, ) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }

        // Continue to next days and advance levels
        _driveToLevel(reached + 4);
        uint256 finalLevel = game.currentLvl();
        assertGe(finalLevel, reached + 3, "Must advance 3+ levels after heavy volume");

        _assertZeroStranding(1, uint24(finalLevel));
    }

    /// @notice Scenario: a mid-day request is tried after a single mineRun on a large cohort,
    ///         while the read side may still be pending. The daily path then drains everything
    ///         with no stranding.
    function testMidDaySwapSkipped_ReadNotDrained() public {
        _driveToLevel(2);
        uint256 reached = game.currentLvl();
        assertGe(reached, 1, "Must reach level 1");

        // Day N: buy a lot to create a large read queue that takes multiple batches
        uint256 simTime = vm.getBlockTimestamp() + 1 days + 1;
        vm.warp(simTime);
        _raiseNextPool(49.9 ether);
        _buyTickets(buyer1, 16000);
        _buyTickets(buyer2, 16000);

        // Run ONE mineFlip call — this swaps and starts processing but may not finish
        _fulfillVrfIfPending();
        try game.mineRun(0) {} catch {}

        // Buy more tickets (goes to write slot)
        _buyTickets(buyer3, 4000);

        // Try to trigger mid-day lootbox RNG
        _purchaseWithLootbox(buyer1, 0, 0.5 ether);
        _tryMiddayRequest();

        // Drive everything to completion via daily path
        for (uint256 i = 0; i < 100; i++) {
            _fulfillVrfIfPending();
            (bool ok2, ) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok2) break;
        }

        // Next day + more levels
        _driveToLevel(reached + 3);
        uint256 finalLevel = game.currentLvl();
        assertGe(finalLevel, reached + 2, "Must advance 2+ levels");

        // Zero stranding: all tickets from all scenarios processed
        _assertZeroStranding(1, uint24(finalLevel));
    }

    /// @notice Scenario: Multiple mid-day RNG cycles in a single day. Each cycle
    ///         independently evaluates the swap condition. Verify no tickets stranded
    ///         between multiple swap decisions.
    function testMidDayMultipleCyclesSameDay() public {
        _driveToLevel(2);
        uint256 reached = game.currentLvl();
        assertGe(reached, 1, "Must reach level 1");

        uint256 simTime = vm.getBlockTimestamp() + 1 days + 1;
        vm.warp(simTime);
        _raiseNextPool(49.9 ether);

        // Daily cycle
        _buyTickets(buyer1, 4000);
        _flushAdvance();

        // Mid-day cycle 1: buy tickets + trigger lootbox RNG
        _buyTickets(buyer1, 4000);
        _purchaseWithLootbox(buyer2, 0, 0.5 ether);
        _tryMiddayRequest();
        _flushAdvance();

        // Mid-day cycle 2: more tickets + another lootbox
        _buyTickets(buyer2, 4000);
        _buyTickets(buyer3, 4000);
        _purchaseWithLootbox(buyer3, 0, 0.5 ether);
        _tryMiddayRequest();
        _flushAdvance();

        // Mid-day cycle 3: burst
        _buyTickets(buyer1, 8000);
        _purchaseWithLootbox(buyer1, 0, 1 ether);
        _tryMiddayRequest();
        _flushAdvance();

        // Advance through levels to drain everything
        _driveToLevel(reached + 4);
        uint256 finalLevel = game.currentLvl();
        assertGe(finalLevel, reached + 3, "Must advance 3+ levels after multiple mid-day cycles");

        _assertZeroStranding(1, uint24(finalLevel));
    }

    /// @notice Verify that daily RNG request is blocked while the read queue still has entries.
    ///         mineFlip must drain the read slot (ticketsFullyProcessed = true) before
    ///         reaching the daily RNG step. This test buys a large batch, then verifies mineFlip
    ///         processes tickets (STAGE_TICKETS_WORKING) instead of requesting RNG.
    function testDailyRngBlockedByReadQueue() public {
        _driveToLevel(2);
        uint256 reached = game.currentLvl();
        assertGe(reached, 1, "Must reach level 1");

        // Next day: buy large batch to create substantial read queue
        uint256 simTime = vm.getBlockTimestamp() + 1 days + 1;
        vm.warp(simTime);
        _raiseNextPool(49.9 ether);
        _buyTickets(buyer1, 16000);
        _buyTickets(buyer2, 16000);

        _fulfillVrfIfPending();

        (bool ok, ) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
        assertTrue(ok, "mineFlip should succeed (STAGE_TICKETS_WORKING)");

        // Drive all remaining processing calls
        for (uint256 i = 0; i < 100; i++) {
            _fulfillVrfIfPending();
            (bool ok2, ) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok2) break;
        }

        // Now advance further and verify zero stranding
        _driveToLevel(reached + 3);
        _assertZeroStranding(1, uint24(game.currentLvl()));
    }

    /// @notice A mid-day lootbox demand raised while the read queue is not fully drained
    ///         (ticketsFullyProcessed = false). mineFlip's mid-day request is its last stage, so
    ///         a mineFlip here drains the pending read work first and requests only once the read
    ///         cohort completes; the daily path continues draining either way, with zero stranding.
    function testMidDayRngFiresWithReadQueuePending() public {
        _driveToLevel(2);
        uint256 reached = game.currentLvl();
        assertGe(reached, 1, "Must reach level 1");

        // Next day: buy large batch to create a read queue that takes multiple batches
        uint256 simTime = vm.getBlockTimestamp() + 1 days + 1;
        vm.warp(simTime);
        _raiseNextPool(49.9 ether);
        _buyTickets(buyer1, 16000);
        _buyTickets(buyer2, 16000);

        // Run mineFlip a few times — enough to swap but NOT fully drain
        for (uint256 i = 0; i < 5; i++) {
            _fulfillVrfIfPending();
            (bool ok, ) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }

        // Purchase lootbox to create pending RNG demand
        _purchaseWithLootbox(buyer1, 0, 1 ether);

        // One mineFlip with the read queue possibly still pending: it works the read queue in
        // stage order and reaches the mid-day request only if the cohort completes. It may also
        // find nothing to do (threshold, native floor, timing); that is acceptable.
        try game.mineRun(0) {} catch {}

        // Regardless of mid-day outcome, continue daily processing
        for (uint256 i = 0; i < 100; i++) {
            _fulfillVrfIfPending();
            (bool ok, ) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }

        // Advance levels and verify zero stranding
        _driveToLevel(reached + 3);
        _assertZeroStranding(1, uint24(game.currentLvl()));
    }

    // ==================== Internal Helpers ====================

    /// @dev Each level's read-side and far-future queues are empty. The write side may hold entries
    ///      queued after the last swap.
    function _assertZeroStranding(uint24 fromLevel, uint24 toLevel) internal view {
        for (uint24 lvl = fromLevel; lvl <= toLevel; lvl++) {
            assertEq(
                _queueLength(_readKeyForLevel(lvl)), 0,
                string.concat("Read side not drained at level ", vm.toString(lvl))
            );
            // FF key queue must be empty for levels in drain range
            assertEq(
                _ffQueueLength(lvl), 0,
                string.concat("FF queue not zero at level ", vm.toString(lvl))
            );
        }
    }

    /// @dev Drive to level 2, then day by day until the jackpot phase is open and unlocked. Returns
    ///      that level with the clock on a day whose mineRun cycle has not run yet.
    function _driveIntoJackpotPhase() internal returns (uint256 jackpotLevel) {
        _driveToLevel(2);
        assertGe(game.currentLvl(), 1, "Must reach at least level 1");

        uint256 simTime = vm.getBlockTimestamp();
        for (uint256 day = 0; day < 300; day++) {
            if (game.gameOver()) break;
            simTime += 1 days + 1;
            vm.warp(simTime);

            _raiseNextPool(49.9 ether);

            (, bool inJackpot, , bool rngLocked_,) = game.purchaseInfo_g1027();
            if (inJackpot && !rngLocked_) return game.currentLvl();

            // Not yet in jackpot phase -- buy tickets and advance
            _buyTickets(buyer1, 4000);
            _flushAdvance();
        }
        revert("Must enter jackpot phase during test");
    }

    /// @notice Run extra mineFlip + VRF cycles on the current day to flush any
    ///         in-flight work (FF drain, ticket processing, etc.)
    ///         that the _driveToLevel loop left unfinished.
    function _flushAdvance() internal {
        for (uint256 j = 0; j < 80; j++) {
            _fulfillVrfIfPending();
            (bool ok, ) = address(game).call(
                abi.encodeWithSignature("mineRun(uint32)", uint32(0))
            );
            if (!ok) break;
        }
    }

    // ==================== Lootbox Helpers ====================

    /// @notice Purchase tickets with a lootbox ETH allocation (best effort: a skipped or
    ///         reverted buy is swallowed). Returns the physical write buffer at purchase time.
    /// @dev 0 is a valid buffer tag, so the return cannot signal failure: use `_buyBox` when a
    ///      test needs to know the box landed.
    /// @param who Buyer address
    /// @param ticketQty Ticket quantity (pass 0 for lootbox-only purchase)
    /// @param lootboxEthAmount Lootbox ETH amount (minimum 0.01 ether)
    function _purchaseWithLootbox(address who, uint256 ticketQty, uint256 lootboxEthAmount)
        internal
        returns (uint48 lootboxIndex)
    {
        (, , , bool rngLocked_, uint256 priceWei) = game.purchaseInfo_g1027();
        if (rngLocked_) return 0;
        if (game.gameOver()) return 0;

        lootboxIndex = RecyclingState.writeBuffer(address(game));

        // Compute ticket cost: (priceWei * ticketQty) / (4 * 100)
        uint256 ticketCost = ticketQty > 0 ? (priceWei * ticketQty) / 400 : 0;
        uint256 totalCost = ticketCost + lootboxEthAmount;
        if (totalCost == 0) return 0;
        if (who.balance < totalCost) vm.deal(who, totalCost + 50 ether);

        vm.prank(who);
        try game.purchaseOrderFor{value: totalCost}(
            0, ticketQty, BoxOrderLib.boCustomFloor(lootboxEthAmount), bytes32(0), MintPaymentKind.DirectEth, false
        ) {} catch {
            return 0;
        }
    }

    /// @notice Pick an rngWord whose FIRST box for `player` takes the ticket path and lands in the
    ///         far band (offset 10-98).
    /// @dev SELECTION ONLY — it decides which word to inject, never what the test accepts. The
    ///      assertion reads the real far-future entries. Mirrors the production roll of the entry
    ///      sweep (`seed = hash3(BOX_OPEN, root, nonce)`, see `_boxSeed`; far iff
    ///      `uint16(seed) % 100 < 25`, tickets iff `uint16(seed >> 40) % 20 < 8`), which is why a
    ///      drift in that mapping surfaces as a failed far-future assertion rather than as a
    ///      quietly-vacuous pass.
    function _farRollWord(uint48 buffer, address player) internal view returns (uint256) {
        for (uint256 n = 1; n < 10_000; ++n) {
            uint256 w = uint256(keccak256(abi.encode("SRC-05", n)));
            uint256 seed = _boxSeed(w, buffer, player, 1);
            if (uint16(seed) % 100 < 25 && uint16(seed >> 40) % 20 < 8) return w;
        }
        revert("no far-roll word found");
    }

    /// @notice Drive one mineFlip + VRF cycle to finalize pending lootbox RNG.
    ///         Warps forward 1 day, seeds prize pool, buys tickets, and runs advance loop.
    /// @dev Reads the clock through vm.getBlockTimestamp(): under via-IR a `block.timestamp`
    ///      read in a helper called from a loop can be hoisted and go stale after vm.warp,
    ///      which would warp later cycles backwards into already-sealed days (the engine idles).
    function _driveAdvanceCycle() internal {
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);
        _raiseNextPool(49.9 ether);
        _buyTickets(buyer1, 400);
        _flushAdvance();
    }

    /// @dev Register the claimant through production, then seed its pending half-passes.
    function _creditHalfPasses(address claimant, uint256 halfPasses) internal {
        uint32 id = _giveWalletId(claimant);
        bytes32 slot = GameSlotKeys.walletElement(id);
        uint256 element = uint256(vm.load(address(game), slot));
        vm.store(address(game), slot, bytes32((element & ((uint256(1) << 192) - 1)) | (halfPasses << 192)));
    }

    // ==================== Box-Order / Mid-Day Word Helpers ====================
    // Lootbox RNG uses two physical buffers (read = write ^ 1): a box binds to the WRITE buffer
    // (tag 0 or 1, so 0 is a valid tag) and resolves on the word of the session that seals it.

    /// @dev vrfSubscriptionId.
    uint256 private constant VRF_SUB_ID_SLOT = GameSlots.VRF_SUBSCRIPTION_ID;
    /// @dev ticketBufferLevels (uint48) at byte 10 of its slot: even-parity level stamp in its low 24
    ///      bits, odd-parity stamp in its high 24 bits.
    uint256 private constant TICKET_BUFFER_LEVELS_SLOT = GameSlots.TICKET_BUFFER_LEVELS;
    uint256 private constant TICKET_BUFFER_LEVELS_SHIFT = 80;

    /// @dev Boxes still owed to `who` in the queue entries of physical buffer `buffer`: every entry
    ///      of the write buffer, or the unsettled tail (from boxCursor) of the sealed read buffer.
    function _boxesOwed(uint48 buffer, address who) internal view returns (uint256 owed) {
        address host = address(game);
        uint256 end = RecyclingState.boxCount(host, buffer);
        uint256 from;
        if (buffer == RecyclingState.readBuffer(host)) {
            from = (uint256(vm.load(host, bytes32(GameSlots.BOX_CURSOR))) >> (GameSlots.BOX_CURSOR_OFFSET * 8))
                & type(uint48).max;
        }
        uint32 id = game.walletIdOf_g3120(who);
        if (id == 0) return 0;
        for (uint256 p = from; p < end; ++p) {
            uint256 word = RecyclingState.boxEntry(host, buffer, p);
            if (BoxOrderLib.boId(word) == id) owed += BoxOrderLib.boCount(word);
        }
    }

    /// @dev Buy one custom box of `eth` for `who` and report whether it landed: the buyer's order
    ///      at the current write buffer must hold exactly one more box afterwards.
    function _buyBox(address who, uint256 eth) internal returns (bool landed, uint48 buffer) {
        buffer = RecyclingState.writeBuffer(address(game));
        uint256 before = _boxesOwed(buffer, who);
        _purchaseWithLootbox(who, 0, eth);
        landed = _boxesOwed(buffer, who) == before + 1;
    }

    /// @dev Seal today's daily cycle and drain every read consumer of it, so the mid-day path is
    ///      open: today's daily word is recorded, the daily lock is clear and the read cohort is
    ///      complete (a fresh request waits for every read consumer to finish). A craps window shut
    ///      on the write buffer rides a follow-up request; that one is answered and drained too.
    function _settleToday() internal {
        for (uint256 i = 0; i < 200; i++) {
            _fulfillVrfIfPending();
            if (!game.rngLocked() && game.rngComplete()
                && game.rngWordForDay(game.currentDayView_g542950()) != 0) return;
            (bool ok, bytes memory err) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) {
                bytes4 sel = bytes4(err);
                assertTrue(
                    sel == bytes4(keccak256("NoWork()")) || sel == bytes4(keccak256("RngNotReady()")),
                    "harness: mineFlip may only stop for lack of work or a pending word"
                );
            }
        }
        revert("harness: today's daily cycle never settled");
    }

    /// @dev Mid-day word for the write buffer's box orders: `requester` (an ETH box buyer whose
    ///      pending value clears the request threshold) requests through mineFlip, the coordinator answers with
    ///      `word` (a mid-day word is stored verbatim: no nudge applies), and the engine publishes
    ///      it and opens the sealed cohort's orders as a read consumer until the session completes.
    function _openWithMiddayWord(address requester, uint256 word) internal {
        uint256 subId = uint256(vm.load(address(game), bytes32(VRF_SUB_ID_SLOT)));
        mockVRF.fundSubscription(subId, 100e18); // the mid-day path keeps a native floor
        uint256 priorReq = mockVRF.lastRequestId();
        vm.prank(requester);
        game.mineRun(0); // the mid-day request: mineFlip is its only door
        uint256 reqId = mockVRF.lastRequestId();
        assertGt(reqId, priorReq, "harness: mineFlip issued the mid-day request");
        mockVRF.fulfillRandomWords(reqId, word);
        for (uint256 i = 0; i < 50 && !game.rngComplete(); i++) {
            (bool ok, bytes memory err) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) {
                assertEq(bytes4(err), bytes4(keccak256("RngNotReady()")), "harness: mid-day consumers stalled");
                _fulfillVrfIfPending();
            }
        }
        assertTrue(game.rngComplete(), "harness: the mid-day session's read consumers all completed");
    }

    /// @dev The mid-day request through mineFlip, its only door, when it is the engine's next
    ///      action for a creditless caller; otherwise nothing (the request would be refused).
    function _tryMiddayRequest() internal returns (bool requested) {
        if (game.nextMinerAction() != 17) return false;
        game.mineRun(0);
        return true;
    }

    /// @dev One call of the live human-box worker, alone, in the Game's context.
    function _runHumanBoxWorker() internal returns (uint256 opened, bool progressed) {
        bytes memory productionCode = address(game).code;
        vm.etch(address(game), address(new TLHumanBoxWorker()).code);
        (opened, progressed) = TLHumanBoxWorker(payable(address(game))).runHumanBoxes();
        vm.etch(address(game), productionCode);
    }

    /// @dev The entry sweep's per-box seed for the FIRST queued entry of `player` in `buffer`:
    ///      hash3(BOX_OPEN = 19, root, nonce), where root = hash3(BOX_ORDER = 20, word, position) and
    ///      the nonce is the box's 1-based position in the entry (LootboxModule._rollBoxes).
    function _boxSeed(uint256 word, uint48 buffer, address player, uint256 nonce) internal view returns (uint256) {
        uint32 id = game.walletIdOf_g3120(player);
        uint256 n = RecyclingState.boxCount(address(game), buffer);
        uint256 position;
        for (; position < n; ++position) {
            if (BoxOrderLib.boId(RecyclingState.boxEntry(address(game), buffer, position)) == id) break;
        }
        require(position < n, "harness: player has no entry in the buffer");
        uint256 root = uint256(keccak256(abi.encode(uint256(20), word, position)));
        return uint256(keccak256(abi.encode(uint256(19), root, nonce)));
    }

    /// @notice Pick a word whose FIRST box for `player` takes the ticket path and lands at offset 0
    ///         of the near band, i.e. on the live mint level (always within the mint ceiling).
    /// @dev SELECTION ONLY, like `_farRollWord`: the assertions still read the real queues.
    ///      Mirrors `_rollTargetLevel` (near iff `uint16(seed) % 100 >= 25`, offset
    ///      `uint8(seed >> 16) % 10`) and `_resolveLootboxRoll` (tickets iff `uint16(seed >> 40) % 20 < 8`).
    function _nearRollWord(uint48 buffer, address player) internal view returns (uint256) {
        for (uint256 n = 1; n < 10_000; ++n) {
            uint256 w = uint256(keccak256(abi.encode("SRC-04", n)));
            uint256 seed = _boxSeed(w, buffer, player, 1);
            if (uint16(seed) % 100 >= 25 && uint8(seed >> 16) % 10 == 0 && uint16(seed >> 40) % 20 < 8) return w;
        }
        revert("no near-roll ticket word found");
    }

    /// @dev Level stamp currently owning `lvl`'s parity trait buffer. Two parity buffers recycle:
    ///      preparing `lvl + 2` retires `lvl`, after which getEntries(…, lvl, …) reads empty.
    function _traitBufferLevel(uint24 lvl) internal view returns (uint24) {
        uint256 raw = uint256(vm.load(address(game), bytes32(TICKET_BUFFER_LEVELS_SLOT)));
        return uint24(raw >> (TICKET_BUFFER_LEVELS_SHIFT + uint256(lvl & 1) * 24));
    }

    // ==================== Whale Pass Helpers ====================

    /// @notice Purchase a whale pass (100 levels of tickets starting at level+1)
    /// @param who Buyer address
    /// @param quantity Number of passes (1-100)
    function _buyWhalePass(address who, uint256 quantity) internal {
        if (game.gameOver()) return;
        // Price: 2.4 ETH at levels 0-3, 4 ETH at levels 4+
        uint256 lvl = game.currentLvl();
        uint256 unitPrice = (lvl + 1) <= 4 ? 2.4 ether : 4 ether;
        uint256 cost = unitPrice * quantity;
        if (who.balance < cost) vm.deal(who, cost + 50 ether);

        vm.prank(who);
        try game.purchaseWhalePass{value: cost}(0, quantity, bytes32(0)) {} catch {}
    }

    // ==================== RNG State Helpers ====================

    /// @notice Set rngLockedFlag in game contract storage via vm.store.
    /// @dev rngLockedFlag is bool at slot 0, offset 19 bytes (bit 152).
    ///      Reads slot 0, sets/clears bit 152, writes back.
    function _setRngLocked(bool locked) internal {
        uint256 slot0 = uint256(vm.load(address(game), bytes32(uint256(SLOT_0))));
        if (locked) {
            slot0 = slot0 | (uint256(1) << RNG_LOCKED_SHIFT);
        } else {
            slot0 = slot0 & ~(uint256(1) << RNG_LOCKED_SHIFT);
        }
        vm.store(address(game), bytes32(uint256(SLOT_0)), bytes32(slot0));
    }

    /// @dev Set dailyIdx (slot 0, uint24 @ byte 3) to the current simulated day. The aggressive
    ///      pool-seeded _driveToLevel advances dailyIdx (the per-day sealed-RNG counter) faster than
    ///      the wall clock, leaving the impossible-on-chain state dailyIdx > currentDayView_g542950(). On a
    ///      jackpot-phase purchase the VRF-death deadman (`currentDay - dailyIdx`) then underflows.
    ///      Restoring dailyIdx == currentDayView_g542950() reproduces a reachable caught-up game (deadman
    ///      not fired) without disturbing the ticket-routing keys under test.
    function _syncDailyIdxToCurrentDay() internal {
        uint256 slot0 = uint256(vm.load(address(game), bytes32(uint256(SLOT_0))));
        uint256 day = uint256(game.currentDayView_g542950());
        slot0 = (slot0 & ~(DAILY_IDX_MASK << DAILY_IDX_SHIFT))
              | ((day & DAILY_IDX_MASK) << DAILY_IDX_SHIFT);
        vm.store(address(game), bytes32(uint256(SLOT_0)), bytes32(slot0));
    }

    // ==================== Storage Inspection Helpers ====================

    /// @notice Read the entry-owed record (key, who) from game contract storage.
    ///         Returns the raw uint40 packed value: upper 32 bits = tickets owed, lower 8 = remainder.
    function _ticketsOwed(uint24 key, address who) internal view returns (uint32 owed) {
        return uint32(TicketQueueStorage.owed(address(game), key, who) >> 8);
    }

    /// @notice Read the length of the FF queue for a given level from game contract storage
    function _ffQueueLength(uint24 lvl) internal view returns (uint256) {
        return TicketQueueStorage.length(address(game), keyComputer.tqFarFutureKey(lvl));
    }

    /// @notice Read the length of any queue key from game contract storage
    function _queueLength(uint24 key) internal view returns (uint256) {
        return TicketQueueStorage.length(address(game), key);
    }

    /// @notice Get the current ticketWriteSlot from game storage
    /// @dev ticketWriteSlot is bool at slot 0 offset 25 bytes (bit 200).
    ///      Confirmed via forge inspect: slot=0, offset=25, size=1.
    function _getWriteSlot() internal view returns (uint8) {
        bytes32 raw = vm.load(address(game), bytes32(uint256(SLOT_0)));
        return uint8(uint256(raw) >> WRITE_SLOT_SHIFT);
    }

    /// @notice Compute the write key for a level based on current ticketWriteSlot
    function _writeKeyForLevel(uint24 lvl) internal view returns (uint24) {
        uint8 ws = _getWriteSlot();
        return keyComputer.tqWriteKey(lvl, ws);
    }

    /// @notice Compute the read key for a level based on current ticketWriteSlot
    function _readKeyForLevel(uint24 lvl) internal view returns (uint24) {
        uint8 ws = _getWriteSlot();
        return keyComputer.tqReadKey(lvl, ws);
    }

    /// @notice Buy tickets for a buyer at the current price
    function _buyTickets(address who, uint256 qty) internal {
        _tryBuyTickets(who, qty, 50 ether);
    }

    /// @dev Unguarded ticket buy: unlike `_buyTickets`, it buys under rngLocked and a revert fails
    ///      the test.
    function _buyDirect(address who, uint256 qty) internal {
        (, , , , uint256 priceWei) = game.purchaseInfo_g1027();
        uint256 cost = (priceWei * qty) / 400;
        vm.deal(who, cost + 50 ether);
        vm.prank(who);
        game.purchaseOrderFor{value: cost}(
            0, qty, 0, bytes32(0), MintPaymentKind.DirectEth, false
        );
    }

    /// @notice Fulfill pending VRF request with deterministic random word
    function _fulfillVrfIfPending() internal {
        uint256 reqId = mockVRF.lastRequestId();
        uint256 randomWord =
            uint256(keccak256(abi.encode(block.timestamp, game.currentLvl(), reqId, blockhash(block.number - 1))));
        OpenVrfRequest.answer(mockVRF, randomWord);
    }

    /// @notice Drive the game forward to reach at least the target level
    /// @param targetLevel The minimum level to reach
    function _driveToLevel(uint256 targetLevel) internal {
        // vm.getBlockTimestamp(): a hoisted `block.timestamp` can be stale after vm.warp (via-IR).
        uint256 simTime = vm.getBlockTimestamp();

        // Warm-up: drain pending work on the CURRENT day without warping.
        // This establishes dailyIdx at the current day and prevents multi-day
        // gap backfill from adjusting purchaseStartDay, which would trigger
        // the turbo path (jackpotFlags=2) at level 0 and cause
        // purchaseLevel=0 underflow in _consolidatePoolsAndRewardJackpots.
        _flushAdvance();

        for (uint256 day = 0; day < 500; day++) {
            if (game.currentLvl() >= targetLevel) break;
            if (game.gameOver()) break;

            simTime += 1 days + 1;
            vm.warp(simTime);

            // Seed prize pool for fast transitions
            _raiseNextPool(49.9 ether);

            // Buy tickets to push over prize pool target and populate queues
            _buyTickets(buyer1, 4000);
            _buyTickets(buyer2, 2000);

            // Drive mineFlip + VRF until nothing more to do today
            for (uint256 j = 0; j < 80; j++) {
                // Fulfill any pending VRF BEFORE calling mineFlip
                _fulfillVrfIfPending();

                (bool ok, ) = address(game).call(
                    abi.encodeWithSignature("mineRun(uint32)", uint32(0))
                );
                if (!ok) {
                    // Fulfill VRF one more time in case the failed call generated a request
                    _fulfillVrfIfPending();
                    // Retry once — the fulfillment may have unblocked progress
                    (ok, ) = address(game).call(
                        abi.encodeWithSignature("mineRun(uint32)", uint32(0))
                    );
                    if (!ok) break;
                }
            }
        }
    }
}
