// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {OwnerTargetCall} from "../helpers/OwnerTargetCall.sol";

import {LastPurchaseDayDrive} from "../fuzz/helpers/LastPurchaseDayDrive.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {QuestInfo} from "../../contracts/interfaces/IDegenerusQuests.sol";
import {Vm} from "forge-std/Vm.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @title QuestRetryDoubleRoll -- a cross-midnight daily RETRY must not re-force a quest
/// @notice The foil daily is rolled for the final-jackpot day (`rollDailyQuest` with
///         `finalJackpotRun`) — the boundary where ticket routing flips to the next level. A 20h
///         VRF retry (`retryRng`) re-requests a word for a commitment that ALREADY exists, and if
///         it crosses the simulated-day boundary it carries the NEW wall day. The retry must not
///         roll a SECOND consecutive forced slot-1 quest — a foil daily whose one-per-cycle slot
///         the first day's quest may already have spent (uncompletable, FoilAlreadyBought), or on
///         a turbo arming day a forced decimator via the retry-preserved decDayOneActive. Either
///         bills a rolled miss.
///
/// @dev test_crossMidnightRetryDoesNotRerollQuest fails with the day-D+1 slot-1 stamp if the
///      retry rolls again. It first asserts that the fixture reached a final-jackpot request that
///      does roll the forced quest, so it cannot pass by never arming the roll.
contract QuestRetryDoubleRoll is LastPurchaseDayDrive {
    uint8 private constant QUEST_TYPE_MINT_ETH = 1;
    uint8 private constant QUEST_TYPE_FOIL = 4;
    uint8 private constant QUEST_TYPE_DECIMATOR = 5;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        buyer = makeAddr("questretry_buyer");
        vm.deal(buyer, 1_000_000 ether);
        vm.deal(address(game), 5_000 ether);
        mockVRF.fundSubscription(1, 1_000 ether);
    }

    // ==================== Tests ====================

    function _generationStart(uint24 lvl) private view returns (uint256) {
        uint256 word = uint256(game.extsload_g2807007(bytes32(GameSlots.TICKET_GENERATION_START_BLOCK)));
        return uint24(word) == lvl ? word >> 24 : 0;
    }

    function test_generationWindowBootstrapAndUnopenedLevel() public view {
        // Level 0 never holds tickets (every sink targets level + 1 or later) — its window
        // never opens.
        assertEq(_generationStart(0), 0, "level zero never holds tickets");
        // Level 1 is the ONLY level stamped by the constructor: the purchase phase sells
        // level-1 tickets from block one.
        assertEq(_generationStart(1), block.number, "bootstrap lower bound: level one only");
        // Every level above 1 stays unopened until its predecessor's purchase day seals
        // (or the same-day turbo latch fires) two levels ahead.
        for (uint24 lvl = 2; lvl <= 6; ++lvl) {
            assertEq(_generationStart(lvl), 0, "level has not entered its window");
        }
    }

    function test_generationWindowWrittenAtSealAndNeverRestamped() public {
        _driveToLastPurchaseDay();
        uint24 oldLevel = game.currentLvl();
        // _driveToLastPurchaseDay only returns once lastPurchaseDay is latched (and the
        // daily lock is not yet held), i.e. AFTER _sealPurchaseDay (or the same-day turbo
        // latch) has already fired for the active purchase level (oldLevel + 1). That seal
        // stamps the NEXT level's (oldLevel + 2) window — well before the level-promoting
        // RNG request below, and before any drain of that level.
        uint24 target = oldLevel + 2;
        uint256 sealBlock = _generationStart(target);
        assertTrue(sealBlock != 0, "seal already opened the next level's window");
        assertEq(_generationStart(target + 1), 0, "future window remains unopened");
        uint256 bootstrapStart = _generationStart(1);
        _finishReadConsumers();
        vm.roll(block.number + 100);
        vm.warp(block.timestamp + 1 days + 1);
        vm.recordLogs();
        game.mineRun(0);
        assertEq(game.currentLvl(), oldLevel + 1, "fresh request advances the level");
        assertTrue(game.rngLocked(), "request returns with word still pending");
        // The level-promoting RNG request (prepareRequestBoundary) does not re-stamp this
        // mapping — the window was opened earlier, at the seal. The stamp recorded
        // there must be untouched by the request.
        assertEq(_generationStart(target), sealBlock, "request does not re-stamp the sealed window");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game) || logs[i].topics.length == 0) continue;
            assertTrue(logs[i].topics[0] != keccak256("TraitsGenerated(uint32,uint256,uint32)"), "request generated no entries");
            if (logs[i].topics.length == 4) assertTrue(uint256(logs[i].topics[0]) >> 160 != target, "request emitted no seated reveal");
        }
        vm.roll(block.number + 17);
        vm.warp(block.timestamp + 21 hours);
        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retryGameRng, ()), 0);
        assertEq(game.currentLvl(), oldLevel + 1, "retry did not advance level");
        assertEq(_generationStart(target), sealBlock, "retry preserves the sealed bound (never re-stamps)");
        assertEq(_generationStart(1), bootstrapStart, "old levels retain their bounds");
        assertEq(_generationStart(target + 1), 0, "future window remains unopened");
    }

    /// @notice The 20h retry, fired on the NEXT wall day, must roll nothing: the standing
    ///         slot-1 quest keeps its day and type.
    function test_crossMidnightRetryDoesNotRerollQuest() public {
        _driveToLastPurchaseDay();
        (bool rolled, uint8 rolledType, uint24 rolledDay) = _driveToFinalJackpotRequest();
        assertTrue(rolled, "fixture never reached a rolling final-jackpot request");
        assertTrue(game.rngLocked(), "final-jackpot request should leave the daily lock held");

        // Cross midnight AND the 20h retry timeout with the word still unfulfilled, then let
        // the vault owner fire the retry through Admin. The daily request is still pending, so this is the retry
        // branch (rngRequestTime LSB still 0).
        vm.warp(block.timestamp + 1 days + 1 hours);
        vm.prank(ContractAddresses.OWNER_GOVERNANCE);
        (bool ok, ) = address(admin).call(abi.encodeWithSignature("retryGameRng()"));
        assertTrue(ok, "authorized Admin retry reverted");

        QuestInfo[2] memory after_ = quests.getActiveQuests();
        assertEq(
            uint256(after_[1].day),
            uint256(rolledDay),
            "retry rolled a NEW day's slot-1 quest (double-roll regression)"
        );
        assertEq(
            uint256(after_[1].questType),
            uint256(rolledType),
            "retry changed the standing slot-1 quest type"
        );
        assertEq(uint256(after_[0].questType), uint256(QUEST_TYPE_MINT_ETH), "slot 0 must stay MINT_ETH");
    }

    // ==================== Helpers ====================

    /// @dev From a last-purchase-day window, drive forward until the FINAL-jackpot RNG
    ///      request fires and leave its word UNFULFILLED (lock held), which is the only state
    ///      the 20h retry branch can be reached from. Note a plain transition request is NOT
    ///      final unless turbo is active; a standard phase's final request comes after
    ///      two completed jackpot draws.
    ///      Returns whether such a request rolled a forced slot-1 quest, plus its type/day.
    function _driveToFinalJackpotRequest()
        internal
        returns (bool rolled, uint8 rolledType, uint24 rolledDay)
    {
        uint256 simTime = block.timestamp;
        for (uint256 day = 0; day < 60; day++) {
            simTime += 1 days + 1;
            vm.warp(simTime);

            for (uint256 j = 0; j < 30; j++) {
                QuestInfo[2] memory pre = quests.getActiveQuests();
                (bool ok, ) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
                if (!ok) break;

                QuestInfo[2] memory post = quests.getActiveQuests();
                bool forced = post[1].questType == QUEST_TYPE_FOIL ||
                    post[1].questType == QUEST_TYPE_DECIMATOR;

                // The request-side roll: a forced slot-1 quest stamped with a NEW day while
                // the daily lock is held and this day's word is still unfulfilled.
                if (forced && post[1].day != pre[1].day && game.rngLocked()) {
                    uint256 rid = mockVRF.lastRequestId();
                    if (rid != 0) {
                        (, , bool fulfilled) = mockVRF.pendingRequests(rid);
                        if (!fulfilled) return (true, post[1].questType, post[1].day);
                    }
                }

                if (game.rngLocked()) _fulfillVrfIfPending();
                if (game.gameOver()) return (false, 0, 0);
            }
        }
        return (false, 0, 0);
    }
}
