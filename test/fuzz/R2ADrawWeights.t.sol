// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {RngTags} from "../../contracts/libraries/RngTags.sol";
import {BitPackingLib} from "../../contracts/libraries/BitPackingLib.sol";
import {GameSlotKeys} from "../helpers/GameSlots.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";

/// @title R2ADrawWeights -- a draw weight is fixed when the entry is placed.
/// @notice The WWXRP daily draw stores each entry's winner weight, scaled by the entrant's
///         activity score, in the entry itself. A smite that lowers an entrant's live activity score
///         after the request cannot change the stored weights, the winning bucket, the winner or the
///         prize. Each prize word is chosen so the winning bucket holds two or more entries, so the
///         stored weights decide the winner inside it.
contract R2ADrawWeightsTest is DeployProtocol {
    uint256 private constant COHORT = 8;

    address[COHORT] private cohort;
    address private deity;

    struct Outcome {
        bool prize;
        bool big;
        uint8 bucket;
        uint256 roll;
        uint256 total;
        uint32 entryIndex;
        uint32 winnerId;
        uint256 paid;
        bytes32 dayState;
    }

    function setUp() public {
        _deployProtocol();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        for (uint256 i; i < COHORT; ++i) {
            cohort[i] = makeAddr(string(abi.encodePacked("weight_entrant", i)));
            _giveWalletId(cohort[i]);
            vm.prank(address(game));
            wwxrp.mintPrize(cohort[i], 100_000_000);
            vm.deal(cohort[i], 1_000 ether);
            // A purchase gives each entrant a live activity score to lose.
            vm.prank(cohort[i]);
            game.purchaseOrderFor{value: 1 ether}(
                0, 400, BoxOrderLib.boCustomFloor(0), bytes32(0), MintPaymentKind.DirectEth, false);
        }
        deity = makeAddr("weight_deity");
        vm.deal(deity, 500 ether);
        vm.prank(deity);
        game.purchaseDeityPass{value: 200 ether}(0, 7, bytes32(0));
        vm.prank(address(game));
        coin.mintForGame_g152734(deity, 10_000 ether);
        // One completed day: the next request is an ordinary daily request.
        _mineToRequest();
        _deliver(uint256(keccak256("boot")));
        _finishDay();
    }

    function test_SmiteAfterTheRequestLeavesTheDrawWeightsAndWinnerUnchanged() public {
        uint24 day = game.currentDayView_g542950();
        for (uint256 i; i < COHORT; ++i) {
            vm.prank(cohort[i]);
            wwxrp.enterDraw(0, 100 + 37 * i);
        }
        bytes32 placed = _dayState(day);
        uint256[COHORT] memory scoreBefore;
        for (uint256 i; i < COHORT; ++i) (scoreBefore[i],) = game.playerActivityScore(cohort[i]);
        assertGt(scoreBefore[0], 0, "fixture: the entrants carry an activity score");

        vm.warp(vm.getBlockTimestamp() + 1 days);
        _mineToRequest();
        assertEq(game.currentDayView_g542950(), day + 1, "the request advanced the logical day");
        uint256 word = _prizeWord(day, 1, _sharedPick(day));
        uint256 snap = vm.snapshotState();

        // Twin A: the word arrives with nothing in between.
        _deliver(word);
        _finishDay();
        Outcome memory quiet = _readAndClaim(day);
        assertTrue(quiet.prize && quiet.big, "BIG prize day");

        // Twin B: every entrant is smitten after the request, before and after the word.
        assertTrue(vm.revertToState(snap));
        for (uint256 i; i < COHORT; ++i) {
            uint32 victim = game.walletIdOf_g3120(cohort[i]);
            vm.prank(deity);
            game.smite(7, victim);
            (uint256 now_,) = game.playerActivityScore(cohort[i]);
            assertLt(now_, scoreBefore[i], "the smite lowered the live activity score");
        }
        assertEq(_dayState(day), placed, "the stored entry weights did not move");
        _deliver(word);
        uint32 first = game.walletIdOf_g3120(cohort[0]);
        vm.prank(deity);
        game.smite(7, first);
        _finishDay();
        Outcome memory smitten = _readAndClaim(day);

        assertEq(keccak256(abi.encode(smitten)), keccak256(abi.encode(quiet)), "the smite moved the draw");
    }

    uint8 private constant ACT_DECURSE = 1;
    uint8 private constant ACT_CACHE = 2;

    /// Entrants cursed before they enter are cured after the request, before the word, and (cursed
    /// again after the word) cured again: the stored weights, winning entry, winner and prize equal
    /// the twin without the cures.
    function test_DecurseAfterRequestLeavesDrawsUnchanged() public {
        _twinWith(ACT_DECURSE);
    }

    /// A third party refreshes each entrant's cached activity score after the request and after the
    /// word, through both cache doors (by address and by ID). Each entrant's cache is stale before
    /// every call, each call writes the cached level, and the cached read equals the live score.
    /// The draw equals the twin without the refreshes.
    function test_ActivityCacheRefreshAfterRequest() public {
        _twinWith(ACT_CACHE);
        // Both doors wrote for every entrant in both windows (after the request, after the word).
        for (uint256 w; w < 2; ++w) {
            assertEq(cacheWrites[w][0], COHORT, "playerActivityScoreCached(address) refreshed every entrant");
            assertEq(cacheWrites[w][1], COHORT, "playerActivityScoreCachedById refreshed every entrant");
        }
    }

    /// @dev Cache writes by window (0 = after the request, 1 = after the word) and door (0 =
    ///      by address, 1 = by ID).
    uint256[2][2] private cacheWrites;
    uint256 private cacheWindow;
    uint256[2] private decurses;

    function _twinWith(uint8 action) private {
        uint24 day = game.currentDayView_g542950();
        if (action == ACT_DECURSE) {
            for (uint256 i; i < COHORT; ++i) {
                uint32 victim = game.walletIdOf_g3120(cohort[i]);
                vm.prank(deity);
                game.smite(7, victim);
                assertGt(game.curseCountOf(cohort[i]), 0, "fixture: the entrant is cursed at entry");
            }
        }
        for (uint256 i; i < COHORT; ++i) {
            vm.prank(cohort[i]);
            wwxrp.enterDraw(0, 100 + 37 * i);
        }
        bytes32 placed = _dayState(day);

        vm.warp(vm.getBlockTimestamp() + 1 days);
        _mineToRequest();
        uint256 word = _prizeWord(day, 1, _sharedPick(day));
        uint256 snap = vm.snapshotState();

        _deliver(word);
        _finishDay();
        Outcome memory quiet = _readAndClaim(day);
        assertTrue(quiet.prize && quiet.big, "BIG prize day");

        assertTrue(vm.revertToState(snap));
        cacheWindow = 0;
        _act(action);
        assertEq(_dayState(day), placed, "the stored entry weights did not move");
        _deliver(word);
        if (action == ACT_DECURSE) {
            // Curse the entrants again after the word, so the cure lands in this window too.
            for (uint256 i; i < COHORT; ++i) {
                uint32 victim = game.walletIdOf_g3120(cohort[i]);
                vm.prank(deity);
                game.smite(7, victim);
            }
        }
        cacheWindow = 1;
        _act(action);
        if (action == ACT_DECURSE) {
            assertEq(decurses[0], COHORT, "every entrant was cured after the request");
            assertEq(decurses[1], COHORT, "every entrant was cured after the word");
        }
        _finishDay();
        Outcome memory acted = _readAndClaim(day);
        assertEq(keccak256(abi.encode(acted)), keccak256(abi.encode(quiet)), "the action moved the draw");
    }

    function _act(uint8 action) private {
        for (uint256 i; i < COHORT; ++i) {
            uint32 id = game.walletIdOf_g3120(cohort[i]);
            (uint256 before,) = game.playerActivityScore(cohort[i]);
            if (action == ACT_DECURSE) {
                assertGt(game.curseCountOf(cohort[i]), 0, "the entrant is cursed before the cure");
                vm.prank(deity);
                game.decurse(id);
                (uint256 cured,) = game.playerActivityScore(cohort[i]);
                assertGt(cured, before, "the cure raised the live activity score");
                assertEq(game.curseCountOf(cohort[i]), 0, "the cure cleared the curse");
                ++decurses[cacheWindow];
            } else {
                address stranger = address(uint160(0x57A7 + i));
                // By address: the stale cache is rewritten and the returned score is the live one.
                _staleCache(cohort[i]);
                assertTrue(_cachedLevel(id) != game.currentLvl(), "the cache is stale before the call");
                vm.prank(stranger);
                (uint256 byAddr, uint32 gotId) = game.playerActivityScoreCached(cohort[i]);
                assertEq(gotId, id, "the address door resolves the entrant's ID");
                assertEq(byAddr, before, "the cached value is the owner's own score");
                assertEq(_cachedLevel(id), game.currentLvl(), "the address door wrote the cached level");
                ++cacheWrites[cacheWindow][0];
                // By ID: the same, from a stale cache again.
                _staleCache(cohort[i]);
                assertTrue(_cachedLevel(id) != game.currentLvl(), "the cache is stale before the call");
                vm.prank(stranger);
                uint256 byId = game.playerActivityScoreCachedById_g975(id);
                assertEq(byId, before, "the cached value is the owner's own score");
                assertEq(_cachedLevel(id), game.currentLvl(), "the ID door wrote the cached level");
                ++cacheWrites[cacheWindow][1];
                (uint256 after_,) = game.playerActivityScore(cohort[i]);
                assertEq(after_, before, "the live score did not move");
            }
        }
    }

    /// @dev Points the entrant's cached affiliate level at a level the game is not on.
    function _staleCache(address who) private {
        bytes32 slot = GameSlotKeys.mintPacked(who);
        uint256 word = uint256(vm.load(address(game), slot));
        uint256 levelMask = BitPackingLib.MASK_24 << BitPackingLib.AFFILIATE_BONUS_LEVEL_SHIFT;
        vm.store(address(game), slot, bytes32((word & ~levelMask) | (uint256(77) << BitPackingLib.AFFILIATE_BONUS_LEVEL_SHIFT)));
    }

    function _cachedLevel(uint32 id) private view returns (uint24) {
        return uint24((game.mintPackedOfId_g5372(id) >> BitPackingLib.AFFILIATE_BONUS_LEVEL_SHIFT) & BitPackingLib.MASK_24);
    }

    // ---- helpers (the WWXRP draw twin harness) ----

    function _mineToRequest() private {
        uint24 beforeDay = game.currentDayView_g542950();
        for (uint256 i; i < 200 && game.currentDayView_g542950() == beforeDay; ++i) {
            uint256 old = mockVRF.lastRequestId();
            if (old != 0 && !_fulfilled(old)) mockVRF.fulfillRandomWords(old, 777);
            game.mineRun(type(uint32).max);
        }
        assertEq(game.currentDayView_g542950(), beforeDay + 1, "daily request went out");
        assertFalse(_fulfilled(mockVRF.lastRequestId()), "request outstanding");
    }

    function _deliver(uint256 word) private {
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), word);
    }

    function _finishDay() private {
        for (uint256 i; i < 200; ++i) {
            (bool complete,,) = game.dailySessionState();
            if (complete) return;
            game.mineRun(type(uint32).max);
        }
        fail("daily consumers did not complete");
    }

    function _fulfilled(uint256 id) private view returns (bool result) {
        (,, result) = mockVRF.pendingRequests(id);
    }

    function _h(uint256 tag, uint256 word) private pure returns (uint256) {
        return uint256(keccak256(abi.encode(tag, word)));
    }

    /// @dev A cohort member whose bucket for `day` holds another member's entry too.
    function _sharedPick(uint24 day) private view returns (uint256) {
        for (uint256 i; i < COHORT; ++i) {
            uint8 b = wwxrp.bucketOf(day, _fixtureId(cohort[i]));
            for (uint256 j; j < COHORT; ++j) {
                if (j != i && wwxrp.bucketOf(day, _fixtureId(cohort[j])) == b) return i;
            }
        }
        revert("fixture: no bucket holds two cohort entries on the day");
    }

    /// @dev A word whose BIG gate hits and whose winning bucket holds the entry of member `pick`.
    function _prizeWord(uint24 day, uint8 kind, uint256 pick) private view returns (uint256 w) {
        uint8 want = wwxrp.bucketOf(day, _fixtureId(cohort[pick % COHORT]));
        for (w = uint256(keccak256(abi.encode(day, kind, pick))) | 2; ; ++w) {
            bool big = _h(RngTags.WWXRP_BIG, w) % 365 == 0;
            if (!big) continue;
            if (_h(RngTags.WWXRP_BUCKET, w) % 10 == want) return w;
        }
    }

    function _dayState(uint24 day) private view returns (bytes32 acc) {
        for (uint8 b; b < 10; ++b) {
            (uint256 raw, uint256 total, uint32 count) = wwxrp.bucketInfo(day, b);
            acc = keccak256(abi.encode(acc, b, raw, total, count));
            for (uint32 i; i < count; ++i) {
                (uint32 id, uint256 cum) = wwxrp.entryAt(day, b, i);
                acc = keccak256(abi.encode(acc, i, id, cum));
            }
        }
    }

    function _readAndClaim(uint24 day) private returns (Outcome memory o) {
        bool available;
        (available, o.prize, o.big, o.bucket, o.roll, o.total,) = wwxrp.previewOutcome(day);
        assertTrue(available, "word recorded");
        o.dayState = _dayState(day);
        if (!o.prize) return o;
        (,, uint32 inBucket) = wwxrp.bucketInfo(day, o.bucket);
        assertGe(inBucket, 2, "the winning bucket holds two or more entries");
        bool found;
        (found, o.entryIndex, o.winnerId) = wwxrp.findWinningEntry(day);
        assertTrue(found, "winning entry");
        address winner = _fixturePayee(o.winnerId);
        uint256 before = coinflip.coinflipAmount(winner);
        wwxrp.claim(day, o.entryIndex);
        o.paid = coinflip.coinflipAmount(winner) - before;
    }
}
