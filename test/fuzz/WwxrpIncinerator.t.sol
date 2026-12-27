// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {claimableBalance} from "../helpers/ClaimableBalance.sol";

import {Vm} from "forge-std/Vm.sol";
import {WwxrpDrawFixture} from "./helpers/WwxrpDrawFixture.sol";
import {TicketQueueStorage} from "./helpers/TicketQueueStorage.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {RecyclingState} from "../helpers/RecyclingState.sol";

/// @title WwxrpIncineratorTest -- Century BAF-incinerator draw.
///
/// @notice A daily-draw enterDraw() burn made during a level x99 also arms the
///         upcoming x00 bracket: if that century's BAF skips (daily flip
///         lost), WWXRP credits one burn-weighted winner, drawn over the
///         bracket's cumulative intervals, with 10% of the FLIP that day's
///         direct depositors burned and lost (flip credit, never ETH).
///         Incinerator scores are activity-weighted whole WWXRP and
///         saturate at uint192 instead of reverting.
///
/// @dev Two layers:
///      1. Unit tests: force the game level via vm.store (slot 0, confirmed
///         via `forge inspect DegenerusGame storageLayout`), enter via real
///         burns, resolve via a pranked game caller.
///      2. Driven e2e: force level 98, then run the game organically across
///         the 99 -> 100 transition with VRF words parity-forced, covering
///         both the skip (payout) and fire (entries die) branches.
contract WwxrpIncineratorTest is WwxrpDrawFixture {
    uint256 private constant SLOT_0 = 0;

    uint256 private constant BPS = 10_000;

    event IncineratorEntered(
        uint24 indexed bracket,
        uint32 indexed player,
        uint32 entryIndex,
        uint256 burnAmount,
        uint256 effectiveScore,
        uint256 cumulativeScore
    );

    event IncineratorResolved(
        uint24 indexed bracket,
        uint32 indexed winnerId,
        uint256 flipAward,
        uint256 roll,
        uint256 totalScore
    );

    address private alice;
    address private bob;
    address private buyer;
    address private depositor;
    uint32 private aliceId;
    uint32 private bobId;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);

        alice = makeAddr("incin_alice");
        bob = makeAddr("incin_bob");
        buyer = makeAddr("incin_buyer");
        depositor = makeAddr("incin_depositor");
        aliceId = _giveWalletId(alice);
        bobId = _giveWalletId(bob);
        vm.deal(buyer, 100_000 ether);
        vm.deal(address(game), 2_000 ether);
    }

    // ==================== Helpers ====================

    /// @dev The driven test's teleport from a live early level to `lvl` (the same fixture as
    ///      test/repro/IncineratorStallAwardGuard.t.sol). Besides the level it moves the two retained
    ///      trait-buffer level stamps (slot 5 bits 112..159) and retires every skipped level's queues:
    ///      queue slots and pending lanes recycle under a level tag, so an
    ///      unretired bootstrap cohort would refuse level 99's binding with E() and freeze every
    ///      purchase and keeper call after the jump. The century cohorts already queued are kept.
    function _jumpLevel(uint24 lvl) internal {
        _writeLevel(lvl);
        uint256 s5 = uint256(vm.load(address(game), bytes32(GameSlots.RNG_REQUEST_DAY)));
        uint48 stamps = uint48(uint256(lvl) << ((lvl & 1) * 24) | uint256(lvl + 1) << (((lvl + 1) & 1) * 24));
        vm.store(address(game), bytes32(GameSlots.RNG_REQUEST_DAY), bytes32((s5 & ~(uint256(type(uint48).max) << 80)) | (uint256(stamps) << 80)));
        uint24 ff = 1 << 22;
        uint256 kept100 = TicketQueueStorage.length(address(game), (lvl + 2) | ff);
        uint256 kept101 = TicketQueueStorage.length(address(game), (lvl + 3) | ff);
        TicketQueueStorage.retireCompleted(address(game), lvl + 1);
        assertEq(TicketQueueStorage.length(address(game), (lvl + 2) | ff), kept100, "preserve century cohort");
        assertEq(TicketQueueStorage.length(address(game), (lvl + 3) | ff), kept101, "preserve next-century cohort");
    }

    /// @dev Mirror of the contract's winner-roll derivation.
    function _roll(uint256 word, uint256 total) internal pure returns (uint256) {
        return
            uint256(
                keccak256(
                    abi.encode(uint256(110), word)
                )
            ) % total;
    }

    /// @dev `id`'s bucket of the current day holds exactly its own burn of `amount` at 1.0x.
    function _assertSoleDailyEntry(uint32 id, uint256 amount) internal view {
        uint24 day = uint24(uint256(vm.load(address(game), bytes32(SLOT_0))) >> 24);
        uint8 bucket = wwxrp.bucketOf(day, id);
        (uint256 rawBurned, uint256 score, uint32 entries) = wwxrp.bucketInfo(day, bucket);
        assertEq(rawBurned, amount, "daily draw burn");
        assertEq(score, amount, "daily draw score");
        assertEq(entries, 1, "one daily entry");
        (uint32 entrant, ) = wwxrp.entryAt(day, bucket, 0);
        assertEq(entrant, id, "daily entry player");
    }

    // ==================== Unit: entry recording ====================

    function testEnterOutsideX99RecordsNoIncineratorEntry() public {
        // Default level (not an x99) and an explicit x00.
        _enterAs(alice, 100);
        _writeLevel(100);
        _enterAs(alice, 100);

        (uint256 total100, uint32 count100) = wwxrp.incineratorInfo(100);
        (uint256 total101, uint32 count101) = wwxrp.incineratorInfo(101);
        (uint256 total200, uint32 count200) = wwxrp.incineratorInfo(200);
        assertEq(total100 + total101 + total200, 0, "no incinerator score");
        assertEq(uint256(count100) + count101 + count200, 0, "no entries");
    }

    function testEnterAtX99RecordsDualEntryFullPrecision() public {
        _writeLevel(99);

        // Both draws record the same integer amount at 1x activity.
        uint256 amt = 26;
        vm.prank(address(game));
        wwxrp.mintPrize(alice, amt);
        vm.expectEmit(true, true, false, true, address(wwxrp));
        emit IncineratorEntered(100, aliceId, 0, amt, amt, amt);
        vm.prank(alice);
        wwxrp.enterDraw(0, amt);

        (uint256 total, uint32 count) = wwxrp.incineratorInfo(100);
        assertEq(total, amt, "whole-token score at 1.0x activity");
        assertEq(count, 1, "one entry");

        (uint32 p0, uint256 cum0) = wwxrp.incineratorEntryAt(100, 0);
        assertEq(p0, aliceId, "entry player");
        assertEq(cum0, amt, "entry endpoint");

        _assertSoleDailyEntry(aliceId, amt);

        // Second entrant appends a cumulative interval.
        _enterAs(bob, 100);
        (total, count) = wwxrp.incineratorInfo(100);
        assertEq(total, amt + 100, "cumulative total");
        assertEq(count, 2, "two entries");
        (uint32 p1, uint256 cum1) = wwxrp.incineratorEntryAt(100, 1);
        assertEq(p1, bobId, "second player");
        assertEq(cum1, amt + 100, "second endpoint");
    }

    function testEnterAtLaterCenturyUsesItsBracket() public {
        _writeLevel(199);
        _enterAs(alice, 50);

        (uint256 total, uint32 count) = wwxrp.incineratorInfo(200);
        assertEq(total, 50, "bracket 200 armed");
        assertEq(count, 1, "one entry");
        (uint256 total100, ) = wwxrp.incineratorInfo(100);
        assertEq(total100, 0, "bracket 100 untouched");
    }

    function testActivityMultiplierWeighsIncineratorScore() public {
        _writeLevel(99);

        uint256 score = 500;
        vm.mockCall(
            address(game),
            abi.encodeWithSignature("playerActivityScoreCachedById_g975(uint32)", aliceId),
            abi.encode(score)
        );
        uint256 mult = wwxrp.drawMultBps(score);
        assertGt(mult, BPS, "mocked score maps above 1.0x");

        _enterAs(alice, 100);
        vm.clearMockedCalls();

        (uint256 total, ) = wwxrp.incineratorInfo(100);
        assertEq(total, (100 * mult) / BPS, "activity-weighted whole-token score");
    }

    function testScoreSaturatesInsteadOfReverting() public {
        _writeLevel(99);

        // First burn saturates the uint192 bracket accumulator (and the daily
        // draw's uint96 bucket accumulator) without reverting.
        uint256 mega = uint256(type(uint192).max);
        _enterAs(alice, mega);
        (uint256 total, uint32 count) = wwxrp.incineratorInfo(100);
        assertEq(total, type(uint192).max, "saturated at uint192.max");
        assertEq(count, 1, "entry recorded");

        // Post-cap entry: accepted, zero-width interval.
        _enterAs(bob, 100);
        (total, count) = wwxrp.incineratorInfo(100);
        assertEq(total, type(uint192).max, "total unchanged");
        assertEq(count, 2, "post-cap entry recorded");
        (uint32 p1, uint256 cum1) = wwxrp.incineratorEntryAt(100, 1);
        assertEq(p1, bobId, "post-cap player recorded");
        assertEq(cum1, type(uint192).max, "zero-width endpoint");

        // Any roll lands in alice's interval; bob can never win.
        vm.prank(address(game));
        uint32 winner = wwxrp.resolveIncinerator(100, uint256(keccak256("sat_word")));
        assertEq(winner, aliceId, "zero-width entry cannot win");
    }

    // ==================== Unit: resolution ====================

    function testResolveOnlyGame() public {
        vm.expectRevert(abi.encodeWithSignature("OnlyMinter()"));
        vm.prank(alice);
        wwxrp.resolveIncinerator(100, 1);
    }

    function testResolveEmptyBracketReturnsZero() public {
        vm.prank(address(game));
        uint32 winner = wwxrp.resolveIncinerator(100, uint256(keccak256("w")));
        assertEq(winner, 0, "empty bracket resolves to zero");
    }

    function testResolveWinnerMatchesIntervalRoll() public {
        _writeLevel(99);
        _enterAs(alice, 100); // interval [0, 100)
        _enterAs(bob, 300); // interval [100, 400)

        uint256 word = uint256(keccak256("incin_resolve_word"));
        uint256 roll = _roll(word, 400);
        uint32 expected = roll < 100 ? aliceId : bobId;

        vm.expectEmit(true, true, false, true, address(wwxrp));
        emit IncineratorResolved(100, expected, 0, roll, 400); // no armed-day book -> zero award, winner still drawn
        vm.prank(address(game));
        uint32 winner = wwxrp.resolveIncinerator(100, word);
        assertEq(winner, expected, "winner matches mirrored interval roll");
    }

    function testResolveBothIntervalsReachable() public {
        _writeLevel(99);
        _enterAs(alice, 100);
        _enterAs(bob, 300);

        // Grind one word per side to prove both intervals are hittable.
        uint256 wordAlice;
        uint256 wordBob;
        for (uint256 w = 1; wordAlice == 0 || wordBob == 0; w++) {
            uint256 roll = _roll(w, 400);
            if (roll < 100) {
                if (wordAlice == 0) wordAlice = w;
            } else if (wordBob == 0) {
                wordBob = w;
            }
        }

        vm.prank(address(game));
        assertEq(wwxrp.resolveIncinerator(100, wordAlice), aliceId, "alice side");
        vm.prank(address(game));
        assertEq(wwxrp.resolveIncinerator(100, wordBob), bobId, "bob side");
    }

    // ==================== Driven e2e across the century transition ====================

    /// @dev When set, one reverse flip is queued for every driven day and its word takes the other
    ///      parity: the coin, and with it the century BAF, comes out the same.
    bool private reversed;

    /// @dev Drive the real game from a forced level 98 across the 99 -> 100
    ///      transition with every VRF word steered. wins=false loses every flip, so the BAF
    ///      skips (incinerator payout); wins=true wins it (BAF fires, entries die).
    /// @return entered True once the level-99 burns were made.
    function _driveCentury(bool wins) internal returns (bool entered) {
        uint256 simTime = block.timestamp;

        // Organic bootstrap to a live daily cadence before forcing the level:
        // a cold-forced level leaves the advance state machine without a
        // running day cursor and the drive stalls.
        for (uint256 day = 0; day < 100; day++) {
            if (game.currentLvl() >= 2) break;
            _finishReadConsumers();
            if (reversed) RecyclingState.seedNudges(address(game), 1);
            simTime += 1 days + 1;
            vm.warp(simTime);
            _raiseNextPool(49.9 ether);
            _raiseFuturePool(100 ether);
            _tryBuyTickets(buyer, 4000, 10 ether);
            for (uint256 j = 0; j < 80; j++) {
                _fulfillVrf(wins);
                (bool ok, ) = address(game).call(
                    abi.encodeWithSignature("mineRun(uint32)", uint32(0))
                );
                if (!ok) break;
            }
        }
        assertGe(game.currentLvl(), 2, "bootstrap reached a live cadence");

        // Charity governance tracks its own sequential level and rejects the
        // forced jump; mock it out for the driven transition.
        vm.mockCall(
            ContractAddresses.GNRUS,
            abi.encodeWithSignature("pickCharity(uint24)"),
            abi.encode()
        );
        _jumpLevel(98);

        for (uint256 day = 0; day < 600; day++) {
            uint24 currentLevel = game.currentLvl();
            if (game.gameOver()) break;
            if (currentLevel > 100) break;

            if (currentLevel == 99 && !entered) {
                _enterAs(alice, 100);
                _enterAs(bob, 300);
                entered = true;
            }
            // A third party burns wallet FLIP into the coinflip every day from level 99
            // on, so the armed x00 day's draw book is non-empty and its loss funds the
            // incinerator award. Neither entrant deposits.
            if (currentLevel >= 99) _selfDeposit(depositor, 1_000);

            _finishReadConsumers();
            if (reversed) RecyclingState.seedNudges(address(game), 1);
            simTime += 1 days + 1;
            vm.warp(simTime);

            // Growing seed: the forced century records a ~116 ETH pool for
            // level 100, so the next level's target needs an outgrowing seed.
            _raiseNextPool(49.9 ether + day * 10 ether);
            _raiseFuturePool(100 ether);
            _tryBuyTickets(buyer, 4000, 10 ether);

            for (uint256 j = 0; j < 80; j++) {
                _fulfillVrf(wins);
                (bool ok, ) = address(game).call(
                    abi.encodeWithSignature("mineRun(uint32)", uint32(0))
                );
                if (!ok) break;
            }
        }
    }

    function testDrivenCenturySkipPaysIncineratorWinner() public {
        _checkSkipPays();
    }

    function testDrivenCenturyReverseFlipIntoSkipPaysIncineratorWinner() public {
        reversed = true;
        _checkSkipPays();
    }

    function _checkSkipPays() private {
        vm.recordLogs();
        bool entered = _driveCentury(false);

        assertTrue(entered, "level-99 burns were made");
        assertGt(game.currentLvl(), 100, "game advanced past level 100");

        // Exactly one IncineratorResolved for bracket 100.
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256(
            "IncineratorResolved(uint24,uint32,uint256,uint256,uint256)"
        );
        uint256 found;
        uint32 winnerId;
        uint256 flipAward;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter != address(wwxrp)) continue;
            if (logs[i].topics[0] != topic) continue;
            assertEq(uint256(logs[i].topics[1]), 100, "bracket 100");
            winnerId = uint32(uint256(logs[i].topics[2]));
            (flipAward, , ) = abi.decode(logs[i].data, (uint256, uint256, uint256));
            found++;
        }
        assertEq(found, 1, "exactly one incinerator resolution");
        assertTrue(winnerId == aliceId || winnerId == bobId, "winner is an entrant");
        address winner = winnerId == aliceId ? alice : bob;
        assertGt(flipAward, 0, "non-zero award");

        // The award is 10% of the armed day's lost direct deposits (whole FLIP), paid as
        // flip credit: exactly one CoinflipStakeUpdated for the winner carries it, the
        // loser is never credited, and no ETH moved claimable-side for either.
        (, uint96 bookTotal, ) = coinflip.bafDrawInfo();
        assertEq(flipAward, (uint256(bookTotal) * 1) / 10, "award is 10% of the lost book");
        bytes32 stakeTopic = keccak256("CoinflipStakeUpdated(uint32,uint24,uint256,uint256)");
        uint32 loserId = winnerId == aliceId ? bobId : aliceId;
        uint256 credits;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter != address(coinflip) || logs[i].topics[0] != stakeTopic) continue;
            uint32 who = uint32(uint256(logs[i].topics[1]));
            assertTrue(who != loserId, "loser never credited");
            if (who != winnerId) continue;
            (uint256 amount, ) = abi.decode(logs[i].data, (uint256, uint256));
            assertEq(amount, flipAward, "winner credited the award");
            credits++;
        }
        assertEq(credits, 1, "exactly one flip credit for the winner");
        assertEq(claimableBalance(game, winner), 0, "no ETH for the winner");
        assertEq(claimableBalance(game, winner == alice ? bob : alice), 0, "no ETH for the loser");
    }

    function testDrivenCenturyFireLeavesIncineratorUnresolved() public {
        _checkFireLeavesUnresolved();
    }

    function testDrivenCenturyReverseFlipIntoFireLeavesIncineratorUnresolved() public {
        reversed = true;
        _checkFireLeavesUnresolved();
    }

    function _checkFireLeavesUnresolved() private {
        vm.recordLogs();
        bool entered = _driveCentury(true);

        assertTrue(entered, "level-99 burns were made");
        assertGt(game.currentLvl(), 100, "game advanced past level 100");

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256(
            "IncineratorResolved(uint24,uint32,uint256,uint256,uint256)"
        );
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(wwxrp) && logs[i].topics[0] == topic) {
                fail("incinerator must not resolve on a fired BAF");
            }
        }

        // Entries remain recorded (dead), and nothing was credited.
        (uint256 total, uint32 count) = wwxrp.incineratorInfo(100);
        assertEq(total, 400, "entries persist unresolved");
        assertEq(count, 2, "both entries persist");
        assertEq(claimableBalance(game, alice), 0, "alice uncredited");
        assertEq(claimableBalance(game, bob), 0, "bob uncredited");
    }

    // ==================== Driven-loop internals ====================

    /// @dev Fulfill any pending VRF request with a parity-forced word: an odd coin word (the raw
    ///      word plus its reverse flips) wins the day's coinflip and its BAF, an even one loses both.
    function _fulfillVrf(bool wins) internal {
        uint256 reqId = mockVRF.lastRequestId();
        if (reqId == 0) return;

        (, , bool fulfilled) = mockVRF.pendingRequests(reqId);
        if (fulfilled) return;

        // One coin: a losing flip skips the BAF and loses the armed day's draw book, which funds
        // the incinerator award.
        uint256 randomWord = uint256(
            keccak256(abi.encode("incin_word", block.timestamp, game.currentLvl(), reqId))
        );
        randomWord = wins != reversed ? (randomWord | 1) : (randomWord & ~uint256(1));
        if (randomWord < 2) randomWord += 2; // the callback refuses raw words 0 and 1
        try mockVRF.fulfillRandomWords(reqId, randomWord) {} catch {}
    }
}
