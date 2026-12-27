// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {RngTags} from "../../contracts/libraries/RngTags.sol";

import {WwxrpRequestFixture} from "./helpers/WwxrpDrawFixture.sol";

/// @title WWXRPDailyDraw -- Behavioral tests for the WWXRP daily burn draw
/// @notice Drives the REAL advance/VRF pipeline (no planted words on happy
///         paths): entries burn on day d, the ground VRF word for day d+1 is
///         delivered through MockVRFCoordinator, and claims recompute the
///         outcome from rngWordForDay(d+1).
contract WWXRPDailyDrawTest is WwxrpRequestFixture {
    // Mirror of the contract's domain tags (compile-time constants there).
    uint256 private constant DOM_BIG = RngTags.WWXRP_BIG;
    uint256 private constant DOM_SMALL = RngTags.WWXRP_SMALL;
    uint256 private constant DOM_WIN_BUCKET = RngTags.WWXRP_BUCKET;
    uint256 private constant DOM_WINNER = RngTags.WWXRP_WINNER;

    address internal alice;
    uint32 internal aliceId;

    mapping(uint32 => address) private _entrants;

    function setUp() public {
        _deployProtocol();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        alice = makeAddr("alice");
        aliceId = _giveWalletId(alice);
    }

    // ──────────────────────────────────────────────────────────────────────
    // Helpers
    // ──────────────────────────────────────────────────────────────────────

    /// @dev Complete a full day: mineFlip -> VRF fulfill -> drain to unlock.
    function _completeDay(uint256 vrfWord) internal {
        _mineToRequest();
        _deliver(vrfWord);
        _finishDay();
    }

    /// @dev Seal the current day (fresh lastVrfProcessed) and fund players.
    function _bootstrap() internal {
        _completeDay(uint256(keccak256("boot")));
        vm.startPrank(address(game));
        wwxrp.mintPrize(alice, 1_000_000);
        vm.stopPrank();
    }

    function _warpNextDay() internal {
        vm.warp(vm.getBlockTimestamp() + 1 days);
    }

    /// @dev Grind a VRF word whose recorded value (nudges are zero in these
    ///      tests) produces the requested gates/bucket for participation day.
    ///      kind: 0 = no prize, 1 = BIG in wantBucket, 2 = SMALL in wantBucket.
    function _grindWord(
        uint24 day,
        uint8 kind,
        uint8 wantBucket
    ) internal pure returns (uint256 w) {
        for (w = uint256(keccak256(abi.encode(day, kind, wantBucket))); ; w++) {
            bool big = _h(DOM_BIG, w) % 365 == 0;
            bool small = !big && _h(DOM_SMALL, w) % 30 == 0;
            if (kind == 0) {
                if (!big && !small) return w;
                continue;
            }
            if ((kind == 1 && !big) || (kind == 2 && !small)) continue;
            if (_h(DOM_WIN_BUCKET, w) % 10 == wantBucket) return w;
        }
    }

    /// @dev Register fresh wallets until one's (day, wallet ID) bucket equals
    ///      `wantBucket`; returns that wallet's address.
    function _addrInBucket(
        uint24 day,
        uint8 wantBucket,
        string memory tag
    ) internal returns (address a) {
        for (uint256 i = 0; ; i++) {
            a = makeAddr(string(abi.encodePacked(tag, i)));
            if (wwxrp.bucketOf(day, _giveWalletId(a)) == wantBucket) return a;
        }
    }

    // ──────────────────────────────────────────────────────────────────────
    // Entry
    // ──────────────────────────────────────────────────────────────────────

    function test_EnterBelowMinBurnReverts() public {
        _bootstrap();
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSignature("BelowMinBurn()"));
        wwxrp.enterDraw(0, 0);
        vm.expectRevert(abi.encodeWithSignature("BelowMinBurn()"));
        wwxrp.enterDraw(0, 25 - 1);
        // Exactly the minimum is accepted.
        wwxrp.enterDraw(0, 25);
        vm.stopPrank();
    }

    function test_EnterAtGenesisNoDayCompleted() public {
        // No day sealed yet: entry is open immediately (same model as flip
        // deposits — day-1 entries settle on day 2's fresh VRF word).
        vm.prank(address(game));
        wwxrp.mintPrize(alice, 200);
        vm.prank(alice);
        wwxrp.enterDraw(0, 100);
        uint24 day = game.currentDayView_g542950();
        (, , uint32 count) = wwxrp.bucketInfo(day, wwxrp.bucketOf(day, aliceId));
        assertEq(count, 1, "genesis entry recorded");
    }

    function test_EnterRegistersWalletWithoutId() public {
        _bootstrap();
        address carol = makeAddr("carol");
        assertEq(game.walletIdOf_g3120(carol), 0, "no id yet");
        vm.prank(address(game));
        wwxrp.mintPrize(carol, 100);
        vm.prank(carol);
        wwxrp.enterDraw(0, 100);
        uint32 id = game.walletIdOf_g3120(carol);
        assertGt(id, 0, "enter registered the burner");
        uint24 day = game.currentDayView_g542950();
        (uint32 entrant, uint256 cum) = wwxrp.entryAt(
            day,
            wwxrp.bucketOf(day, id),
            0
        );
        assertEq(entrant, id, "entry stores the new id");
        assertEq(cum, 100, "cum endpoint");
    }

    function test_EnterRecordsEntryAndBurns() public {
        _bootstrap();
        uint24 day = game.currentDayView_g542950();
        uint8 bucket = wwxrp.bucketOf(day, aliceId);
        uint256 balBefore = wwxrp.balanceOf(alice);
        uint256 supplyBefore = wwxrp.totalSupply();

        vm.prank(alice);
        wwxrp.enterDraw(0, 500);

        assertEq(wwxrp.balanceOf(alice), balBefore - 500, "burned");
        assertEq(wwxrp.totalSupply(), supplyBefore - 500, "supply");

        (uint256 raw, uint256 total, uint32 count) = wwxrp.bucketInfo(
            day,
            bucket
        );
        assertEq(raw, 500, "raw (whole WWXRP)");
        // Fresh address: activity 0 -> 1.0x -> effective == whole tokens.
        assertEq(total, 500, "total");
        assertEq(count, 1, "count");

        (uint32 player, uint256 cum) = wwxrp.entryAt(day, bucket, 0);
        assertEq(player, aliceId, "player id");
        assertEq(cum, 500, "cum endpoint");
    }

    function test_EnterMultipleCumulativeIntervals() public {
        _bootstrap();
        uint24 day = game.currentDayView_g542950();
        // Force both players into the SAME bucket to test interval stacking.
        uint8 bucket = wwxrp.bucketOf(day, aliceId);
        address bob2 = _addrInBucket(day, bucket, "bobSameBucket");

        vm.prank(alice);
        wwxrp.enterDraw(0, 200);
        _enterAs(bob2, 300);
        vm.prank(alice);
        wwxrp.enterDraw(0, 100);

        (uint256 raw, uint256 total, uint32 count) = wwxrp.bucketInfo(
            day,
            bucket
        );
        assertEq(raw, 600, "raw (whole WWXRP)");
        assertEq(total, 600, "total");
        assertEq(count, 3, "count");

        (uint32 p0, uint256 c0) = wwxrp.entryAt(day, bucket, 0);
        (uint32 p1, uint256 c1) = wwxrp.entryAt(day, bucket, 1);
        (uint32 p2, uint256 c2) = wwxrp.entryAt(day, bucket, 2);
        assertEq(p0, aliceId);
        assertEq(c0, 200);
        assertEq(p1, game.walletIdOf_g3120(bob2));
        assertEq(c1, 500);
        assertEq(p2, aliceId);
        assertEq(c2, 600);
    }

    function test_ScoreSaturatesAtUint96() public {
        _bootstrap();
        // Accumulators are whole-WWXRP units and saturate at uint96.max: the
        // burn still succeeds, the bucket caps, and a follow-up entry records
        // a zero-width interval (no winner weight, no revert).
        uint24 day = game.currentDayView_g542950();
        uint256 huge = (uint256(type(uint96).max) + 1) * 1;
        vm.prank(address(game));
        wwxrp.mintPrize(alice, huge);
        vm.prank(alice);
        wwxrp.enterDraw(0, huge);

        uint8 bucketA = wwxrp.bucketOf(day, aliceId);
        (uint256 raw, uint256 total, ) = wwxrp.bucketInfo(day, bucketA);
        assertEq(raw, type(uint96).max, "raw saturated");
        assertEq(total, type(uint96).max, "weight saturated");

        // Same-bucket follow-up burn: accepted, zero additional weight.
        address mate = _addrInBucket(day, bucketA, "sat_mate");
        _enterAs(mate, 25);
        (, uint256 totalAfter, uint32 count) = wwxrp.bucketInfo(day, bucketA);
        assertEq(totalAfter, type(uint96).max, "weight unchanged post-cap");
        assertEq(count, 2, "post-cap entry recorded");
    }

    // ──────────────────────────────────────────────────────────────────────
    // Multiplier rescale
    // ──────────────────────────────────────────────────────────────────────

    function test_DrawMultBpsEndpointsAndShape() public view {
        assertEq(wwxrp.drawMultBps(0), 10_000, "1.0x at zero activity");
        assertEq(wwxrp.drawMultBps(30_000), 30_000, "3.0x at cap");
        assertEq(wwxrp.drawMultBps(1_000_000), 30_000, "saturates past cap");
        // Segment-A knee (235 pts): base 17_049 -> 10_000 + 7_049*20_000/7_833.
        assertEq(wwxrp.drawMultBps(235), 27_998, "seg-A knee");
        // Monotonic through the knees.
        uint256 prev = wwxrp.drawMultBps(0);
        uint16[7] memory pts = [100, 235, 400, 500, 5_000, 29_999, 30_000];
        for (uint256 i = 0; i < pts.length; i++) {
            uint256 cur = wwxrp.drawMultBps(pts[i]);
            assertGe(cur, prev, "monotonic");
            prev = cur;
        }
    }

    // ──────────────────────────────────────────────────────────────────────
    // Claim
    // ──────────────────────────────────────────────────────────────────────

    function test_ClaimBigHappyPath() public {
        _bootstrap();
        uint24 day = game.currentDayView_g542950();
        uint8 bucket = wwxrp.bucketOf(day, aliceId);

        vm.prank(alice);
        wwxrp.enterDraw(0, 500);

        _warpNextDay();
        _completeDay(_grindWord(day, 1, bucket));
        assertTrue(game.rngWordForDay(day + 1) != 0, "word recorded");

        (
            bool wordAvailable,
            bool prize,
            bool big,
            uint8 winningBucket,
            uint256 roll,
            uint256 totalScore,

        ) = wwxrp.previewOutcome(day);
        assertTrue(wordAvailable && prize && big, "BIG preview");
        assertEq(winningBucket, bucket, "bucket");
        assertEq(totalScore, 500, "total (whole WWXRP)");
        assertLt(roll, totalScore, "roll range");

        uint256 flipBalBefore = coin.balanceOf(alice);
        uint256 stakeBefore = coinflip.coinflipAmount(alice);
        wwxrp.claim(day, 0);
        assertEq(
            coinflip.coinflipAmount(alice) - stakeBefore,
            100_000,
            "BIG prize credited as coinflip stake"
        );
        assertEq(coin.balanceOf(alice), flipBalBefore, "no direct FLIP mint");
        assertTrue(wwxrp.dayClaimed(day), "claimed flag");
    }

    function test_ClaimSmallHappyPath() public {
        _bootstrap();
        uint24 day = game.currentDayView_g542950();
        uint8 bucket = wwxrp.bucketOf(day, aliceId);
        vm.prank(alice);
        wwxrp.enterDraw(0, 500);

        _warpNextDay();
        _completeDay(_grindWord(day, 2, bucket));

        (, bool prize, bool big, , , , ) = wwxrp.previewOutcome(day);
        assertTrue(prize && !big, "SMALL preview");

        uint256 stakeBefore = coinflip.coinflipAmount(alice);
        wwxrp.claim(day, 0);
        assertEq(
            coinflip.coinflipAmount(alice) - stakeBefore,
            10_000,
            "SMALL prize"
        );
    }

    function test_ClaimNoPrizeReverts() public {
        _bootstrap();
        uint24 day = game.currentDayView_g542950();
        vm.prank(alice);
        wwxrp.enterDraw(0, 500);

        _warpNextDay();
        _completeDay(_grindWord(day, 0, 0));

        (, bool prize, , , , , ) = wwxrp.previewOutcome(day);
        assertFalse(prize, "no prize preview");
        vm.expectRevert(abi.encodeWithSignature("NoPrize()"));
        wwxrp.claim(day, 0);
    }

    function test_ClaimGraceUsesPublishedLogicalResults() public {
        _bootstrap();
        uint24 day = game.currentDayView_g542950();
        vm.prank(alice);
        wwxrp.enterDraw(0, 500);
        _warpNextDay();
        _completeDay(_grindWord(day, 1, wwxrp.bucketOf(day, aliceId)));
        (bool available,,,,,,) = wwxrp.previewOutcome(day);
        assertTrue(available);
        _warpNextDay();
        (available,,,,,,) = wwxrp.previewOutcome(day);
        assertTrue(available, "D+1 grace");
        _warpNextDay();
        (available,,,,,,) = wwxrp.previewOutcome(day);
        assertTrue(available, "calendar delay does not expire a published result");
        _completeDay(777);
        (available,,,,,,) = wwxrp.previewOutcome(day);
        assertTrue(available, "one later logical result preserves grace");
        _warpNextDay();
        _completeDay(779);
        (available,,,,,,) = wwxrp.previewOutcome(day);
        assertFalse(available, "two later results expire the claim");
        vm.expectRevert(abi.encodeWithSignature("WordUnavailable()"));
        wwxrp.claim(day, 0);
        assertFalse(wwxrp.dayClaimed(day));
    }

    function test_ClaimEmptyBucketDudNoReroll() public {
        _bootstrap();
        uint24 day = game.currentDayView_g542950();
        uint8 aliceBucket = wwxrp.bucketOf(day, aliceId);
        vm.prank(alice);
        wwxrp.enterDraw(0, 500);

        // Gate hits but the winning bucket is a DIFFERENT (empty) one.
        uint8 emptyBucket = aliceBucket == 9 ? 0 : aliceBucket + 1;
        _warpNextDay();
        _completeDay(_grindWord(day, 1, emptyBucket));

        (, bool prize, bool big, uint8 winningBucket, , uint256 total, ) = wwxrp
            .previewOutcome(day);
        assertTrue(big, "gate hit");
        assertFalse(prize, "dud: no prize despite other bucket entries");
        assertEq(winningBucket, emptyBucket, "no reroll to occupied bucket");
        assertEq(total, 0, "empty");

        vm.expectRevert(abi.encodeWithSignature("EmptyWinningBucket()"));
        wwxrp.claim(day, 0);
        assertFalse(wwxrp.dayClaimed(day), "no resolution state");
    }

    function test_ClaimIntervalVerification() public {
        _bootstrap();
        uint24 day = game.currentDayView_g542950();
        uint8 bucket = wwxrp.bucketOf(day, aliceId);
        address bob2 = _addrInBucket(day, bucket, "bobInterval");

        // Alice [0, 200), Bob [200, 500) — whole-WWXRP units.
        vm.prank(alice);
        wwxrp.enterDraw(0, 200);
        _enterAs(bob2, 300);

        _warpNextDay();
        _completeDay(_grindWord(day, 1, bucket));

        (, , , , uint256 roll, , ) = wwxrp.previewOutcome(day);
        uint32 winIdx = roll < 200 ? 0 : 1;
        uint32 loseIdx = 1 - winIdx;
        address winner = winIdx == 0 ? alice : bob2;
        address loser = winIdx == 0 ? bob2 : alice;

        // Wrong index rejected even though that entry exists.
        vm.expectRevert(abi.encodeWithSignature("NotWinningEntry()"));
        wwxrp.claim(day, loseIdx);
        // Nonexistent index rejected.
        vm.expectRevert(abi.encodeWithSignature("EntryMissing()"));
        wwxrp.claim(day, 7);

        uint256 winnerBefore = coinflip.coinflipAmount(winner);
        uint256 loserBefore = coinflip.coinflipAmount(loser);
        wwxrp.claim(day, winIdx);
        assertEq(
            coinflip.coinflipAmount(winner) - winnerBefore,
            100_000,
            "winner paid"
        );
        assertEq(coinflip.coinflipAmount(loser), loserBefore, "loser unpaid");

        // Double claim rejected.
        vm.expectRevert(abi.encodeWithSignature("AlreadyClaimed()"));
        wwxrp.claim(day, winIdx);
    }

    function test_ClaimWordUnavailableReverts() public {
        _bootstrap();
        uint24 day = game.currentDayView_g542950();
        vm.prank(alice);
        wwxrp.enterDraw(0, 500);
        // Tomorrow's word does not exist yet.
        vm.expectRevert(abi.encodeWithSignature("WordUnavailable()"));
        wwxrp.claim(day, 0);
    }

    function test_FindWinningEntryMatchesLinearScan() public {
        _bootstrap();
        uint24 day = game.currentDayView_g542950();
        uint8 bucket = wwxrp.bucketOf(day, aliceId);

        // 6 entries in one bucket with varied sizes.
        vm.prank(alice);
        wwxrp.enterDraw(0, 50);
        for (uint256 i = 0; i < 4; i++) {
            address m = _addrInBucket(
                day,
                bucket,
                string(abi.encodePacked("m", i))
            );
            _entrants[game.walletIdOf_g3120(m)] = m;
            _enterAs(m, (i + 1) * 75);
        }
        vm.prank(alice);
        wwxrp.enterDraw(0, 30);

        _warpNextDay();
        _completeDay(_grindWord(day, 2, bucket));

        (, , , , uint256 roll, , ) = wwxrp.previewOutcome(day);
        (bool found, uint32 idx, uint32 playerId) = wwxrp.findWinningEntry(day);
        assertTrue(found, "found");

        // Linear reference scan.
        uint256 prevCum = 0;
        (, , uint32 count) = wwxrp.bucketInfo(day, bucket);
        for (uint32 i = 0; i < count; i++) {
            (uint32 p, uint256 cum) = wwxrp.entryAt(day, bucket, i);
            if (roll >= prevCum && roll < cum) {
                assertEq(idx, i, "binary == linear index");
                assertEq(playerId, p, "binary == linear player");
                break;
            }
            prevCum = cum;
        }

        // The located entry claims successfully.
        address player = playerId == aliceId ? alice : _entrants[playerId];
        uint256 before = coinflip.coinflipAmount(player);
        wwxrp.claim(day, idx);
        assertEq(
            coinflip.coinflipAmount(player) - before,
            10_000,
            "paid"
        );
    }

    // ──────────────────────────────────────────────────────────────────────
    // Returns: derivation equivalence and activity weighting
    // ──────────────────────────────────────────────────────────────────────

    /// @notice Pin the contract's outcome derivation to the mirrored formula
    ///         across no-prize, BIG and SMALL words delivered through the REAL
    ///         pipeline.
    function test_PreviewMatchesMirroredDerivationAcrossDays() public {
        _bootstrap();
        uint256 prizeDays;
        for (uint256 i = 0; i < 10; i++) {
            uint24 day = game.currentDayView_g542950();
            vm.prank(alice);
            wwxrp.enterDraw(0, 100);
            _warpNextDay();
            // Cycle no-prize, BIG and SMALL days; prize words land in alice's bucket.
            _completeDay(_grindWord(day, uint8(i % 3), wwxrp.bucketOf(day, aliceId)));
            uint256 recorded = game.rngWordForDay(day + 1);
            assertTrue(recorded != 0, "word recorded");

            (
                bool wordAvailable,
                bool prize,
                bool big,
                uint8 winningBucket,
                uint256 roll,
                uint256 total,

            ) = wwxrp.previewOutcome(day);
            assertTrue(wordAvailable, "available");

            bool mBig = _h(DOM_BIG, recorded) % 365 == 0;
            bool mSmall = !mBig && _h(DOM_SMALL, recorded) % 30 == 0;
            assertEq(big, mBig, "BIG gate mirror");
            if (!mBig && !mSmall) {
                assertFalse(prize, "no-gate day pays nothing");
                continue;
            }
            assertEq(
                winningBucket,
                uint8(_h(DOM_WIN_BUCKET, recorded) % 10),
                "bucket mirror"
            );
            assertGt(total, 0, "entry in the winning bucket");
            assertTrue(prize, "gate + entries = prize");
            assertEq(roll, _h(DOM_WINNER, recorded) % total, "roll mirror");
            prizeDays++;
        }
        assertEq(prizeDays, 6, "BIG and SMALL days reached");
    }

    /// @notice enter() applies the activity multiplier to recorded weight:
    ///         capped score triples it; a mid-curve score matches drawMultBps
    ///         exactly. (Every other test runs fresh addresses at 1.0x.)
    function test_EnterAppliesActivityMultiplier() public {
        _bootstrap();
        uint24 day = game.currentDayView_g542950();
        uint8 bucket = wwxrp.bucketOf(day, aliceId);

        vm.mockCall(
            address(game),
            abi.encodeWithSignature("playerActivityScoreCachedById_g975(uint32)", aliceId),
            abi.encode(uint256(30_000))
        );
        vm.prank(alice);
        wwxrp.enterDraw(0, 100);
        (, uint256 cum0) = wwxrp.entryAt(day, bucket, 0);
        assertEq(cum0, 300, "capped activity = 3x weight");

        vm.mockCall(
            address(game),
            abi.encodeWithSignature("playerActivityScoreCachedById_g975(uint32)", aliceId),
            abi.encode(uint256(235))
        );
        vm.prank(alice);
        wwxrp.enterDraw(0, 100);
        (, uint256 cum1) = wwxrp.entryAt(day, bucket, 1);
        assertEq(
            cum1 - cum0,
            (100 * wwxrp.drawMultBps(235)) / (10_000 * 1),
            "seg-A knee weight matches drawMultBps"
        );
        vm.clearMockedCalls();
    }

    // ──────────────────────────────────────────────────────────────────────
    // Access control blast radius
    // ──────────────────────────────────────────────────────────────────────

    function test_MintForGameStillRejectsArbitraryCallers() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSignature("OnlyGame()"));
        coin.mintForGame_g152734(alice, 1);
        // Prizes flow through creditFlip_g317 — WWXRP holds NO FLIP mint authority.
        vm.prank(address(wwxrp));
        vm.expectRevert(abi.encodeWithSignature("OnlyGame()"));
        coin.mintForGame_g152734(alice, 1);
    }
}
