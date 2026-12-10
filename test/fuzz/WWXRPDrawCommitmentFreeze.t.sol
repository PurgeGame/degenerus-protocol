// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {RngTags} from "../../contracts/libraries/RngTags.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";

/// @title WWXRPDrawCommitmentFreeze
/// @notice The WWXRP daily draw for participation day d settles on the word recorded for day
///         d + 1. These tests drive the real daily request and its delivery and act between
///         them. An entry made after the request belongs to day d + 1, and nothing done after
///         the request moves day d's buckets, winner or prize.
contract WWXRPDrawCommitmentFreezeTest is DeployProtocol {
    uint256 private constant COHORT = 6;
    uint256 private constant LATE = 12;

    address[COHORT] private cohort;
    address[LATE] private late;
    uint256[4] private landedByKind;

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
            cohort[i] = makeAddr(string(abi.encodePacked("cohort", i)));
            _giveWalletId(cohort[i]);
            _fund(cohort[i]);
        }
        for (uint256 i; i < LATE; ++i) {
            late[i] = makeAddr(string(abi.encodePacked("late", i)));
            _giveWalletId(late[i]);
            _fund(late[i]);
        }
        // One completed day: the next request is an ordinary daily request.
        _mineToRequest();
        _deliver(uint256(keccak256("boot")));
        _finishDay();
    }

    // ──────────────────────────────────────────────────────────────────────
    // Tests
    // ──────────────────────────────────────────────────────────────────────

    /// @notice Entries made while the request is outstanding, and entries made after the word is
    ///         delivered and before a mining call records it, belong to day d + 1. Day d's ten
    ///         buckets are byte-identical before and after, and day d's prize goes to an entrant
    ///         of the cohort that entered before the request.
    function test_EntryAfterTheRequestBelongsToTheNextDay() public {
        uint24 day = game.currentDayView_g542950();
        _enterCohort(0);
        bytes32 sealedState = _dayState(day);
        uint256 sealedEntries = _entryCount(day);
        assertEq(sealedEntries, COHORT, "cohort recorded under day d");

        _warpNextDay();
        _mineToRequest();
        assertEq(game.currentDayView_g542950(), day + 1, "the request advanced the logical day");
        assertEq(game.rngWordForDay(day + 1), 0, "no word for d + 1 while the request is out");

        // The whole late set enters with a thousand times the cohort's weight.
        for (uint256 i; i < LATE / 2; ++i) _enter(late[i], 1_000_000);
        assertEq(_dayState(day), sealedState, "in-window entries left day d untouched");
        assertEq(_entryCount(day + 1), LATE / 2, "in-window entries recorded under day d + 1");

        uint256 word = _prizeWord(day, 1, 0);
        _deliver(word);
        assertEq(game.rngWordForDay(day + 1), 0, "delivered word is not recorded yet");
        vm.expectRevert();
        wwxrp.claim(day, 0);
        for (uint256 i = LATE / 2; i < LATE; ++i) _enter(late[i], 1_000_000);
        assertEq(_dayState(day), sealedState, "entries after delivery left day d untouched");
        assertEq(_entryCount(day + 1), LATE, "entries after delivery recorded under day d + 1");

        _finishDay();
        assertEq(game.rngWordForDay(day + 1), word, "the delivered word is day d + 1's word");
        Outcome memory o = _readAndClaim(day);
        assertTrue(o.prize && o.big, "BIG prize day");
        assertTrue(_inCohort(o.winnerId), "winner entered before the request");
        assertEq(o.paid, 100_000, "BIG prize credited to the recorded winner");
        assertEq(_dayState(day), sealedState, "settlement left day d's buckets untouched");
    }

    /// @notice Twin runs from the same request. One delivers the word with no action in the
    ///         window. The other acts between request and delivery and again between delivery
    ///         and recording: late draw entries, repeat entries by the cohort, WWXRP transfers
    ///         and ticket purchases that move activity scores. Day d's buckets, winning bucket,
    ///         roll, winner and credited prize are equal in both.
    function testFuzz_InWindowActionsLeaveTheDrawUnchanged(uint256 wordSeed, uint256 actionSeed) public {
        uint24 day = game.currentDayView_g542950();
        _enterCohort(wordSeed);
        _warpNextDay();
        _mineToRequest();
        uint256 word = _prizeWord(day, uint8(1 + (wordSeed >> 8) % 2), wordSeed >> 16);

        uint256 snap = vm.snapshotState();
        _deliver(word);
        _finishDay();
        Outcome memory quiet = _readAndClaim(day);
        assertTrue(quiet.prize, "prize day");
        assertTrue(_inCohort(quiet.winnerId), "quiet winner is a cohort entrant");

        vm.revertToState(snap);
        uint256 acted = _perturb(actionSeed);
        _deliver(word);
        acted += _perturb(uint256(keccak256(abi.encode(actionSeed))));
        _finishDay();
        Outcome memory busy = _readAndClaim(day);

        assertEq(keccak256(abi.encode(busy)), keccak256(abi.encode(quiet)), "in-window actions moved the draw");
        assertGt(acted, 0, "vacuous: no in-window action landed");
        assertGt(_entryCount(day + 1), 0, "vacuous: no in-window draw entry");
    }

    /// @notice Each kind of in-window action lands over a fixed set of seeds, so the twin
    ///         comparison never runs against an empty window.
    function test_EveryPerturbationKindLandsInTheWindow() public {
        _enterCohort(0);
        _warpNextDay();
        _mineToRequest();
        for (uint256 seed = 1; seed <= 8; ++seed) _perturb(seed);
        assertGt(landedByKind[0], 0, "late draw entries land");
        assertGt(landedByKind[1], 0, "repeat cohort entries land");
        assertGt(landedByKind[2], 0, "WWXRP transfers land");
        assertGt(landedByKind[3], 0, "ticket purchases land");
    }

    // ──────────────────────────────────────────────────────────────────────
    // Helpers
    // ──────────────────────────────────────────────────────────────────────

    function _fund(address who) private {
        vm.prank(address(game));
        wwxrp.mintPrize(who, 100_000_000);
        vm.deal(who, 1_000 ether);
    }

    function _enter(address who, uint256 amount) private returns (bool ok) {
        vm.prank(who);
        try wwxrp.enterDraw(0, amount) { ok = true; } catch {}
    }

    /// @dev Six pre-request entries with distinct weights (100 + 37 * i plus a seeded part).
    function _enterCohort(uint256 seed) private {
        for (uint256 i; i < COHORT; ++i) {
            uint256 extra = seed == 0 ? 0 : uint256(keccak256(abi.encode(seed, i))) % 5_000;
            vm.prank(cohort[i]);
            wwxrp.enterDraw(0, 100 + 37 * i + extra);
        }
    }

    function _inCohort(uint32 id) private view returns (bool) {
        for (uint256 i; i < COHORT; ++i) if (_fixtureId(cohort[i]) == id) return true;
        return false;
    }

    /// @dev Mine until the daily request for the next logical day is outstanding. A stale
    ///      mid-day request on the way is answered so the crank can proceed.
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

    function _warpNextDay() private {
        vm.warp(vm.getBlockTimestamp() + 1 days);
    }

    function _h(uint256 tag, uint256 word) private pure returns (uint256) {
        return uint256(keccak256(abi.encode(tag, word)));
    }

    /// @dev A word whose gate hits (kind 1 = BIG, 2 = SMALL) and whose winning bucket holds the
    ///      entry of cohort member `pick % COHORT`.
    function _prizeWord(uint24 day, uint8 kind, uint256 pick) private view returns (uint256 w) {
        uint8 want = wwxrp.bucketOf(day, _fixtureId(cohort[pick % COHORT]));
        for (w = uint256(keccak256(abi.encode(day, kind, pick))) | 2; ; ++w) {
            bool big = _h(RngTags.WWXRP_BIG, w) % 365 == 0;
            bool small = !big && _h(RngTags.WWXRP_SMALL, w) % 30 == 0;
            if ((kind == 1 && !big) || (kind == 2 && !small)) continue;
            if (_h(RngTags.WWXRP_BUCKET, w) % 10 == want) return w;
        }
    }

    function _entryCount(uint24 day) private view returns (uint256 n) {
        for (uint8 b; b < 10; ++b) {
            (,, uint32 count) = wwxrp.bucketInfo(day, b);
            n += count;
        }
    }

    /// @dev Every header and entry of the day's ten buckets.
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
        bool found;
        (found, o.entryIndex, o.winnerId) = wwxrp.findWinningEntry(day);
        assertTrue(found, "winning entry");
        address winner = _fixturePayee(o.winnerId);
        uint256 before = coinflip.coinflipAmount(winner);
        wwxrp.claim(day, o.entryIndex);
        o.paid = coinflip.coinflipAmount(winner) - before;
    }

    /// @dev Six seeded actions through real doors. Returns how many landed.
    function _perturb(uint256 seed) private returns (uint256 landed) {
        for (uint256 k; k < 6; ++k) {
            uint256 s = uint256(keccak256(abi.encode(seed, k)));
            uint256 cls = s % 4;
            bool ok;
            if (cls == 0) {
                // A late wallet enters the draw with far more weight than the cohort.
                ok = _enter(late[(s >> 8) % LATE], 25 + (s >> 16) % 10_000_000);
            } else if (cls == 1) {
                // A cohort member enters again.
                ok = _enter(cohort[(s >> 8) % COHORT], 25 + (s >> 16) % 1_000_000);
            } else if (cls == 2) {
                // WWXRP moves between a cohort member and a late wallet.
                address from = cohort[(s >> 8) % COHORT];
                address to = late[(s >> 16) % LATE];
                if ((s >> 24) & 1 == 1) (from, to) = (to, from);
                vm.prank(from);
                try wwxrp.transfer(to, 1 + (s >> 32) % 1_000_000) { ok = true; } catch {}
            } else {
                // A cohort member buys tickets, which moves its activity score.
                vm.prank(cohort[(s >> 8) % COHORT]);
                try game.purchaseOrderFor{value: 1 ether}(
                    0, 400 + (s >> 16) % 200, BoxOrderLib.boCustomFloor(0), bytes32(0), MintPaymentKind.DirectEth, false
                ) { ok = true; } catch {}
            }
            if (ok) {
                ++landed;
                ++landedByKind[cls];
            }
        }
        // Each call makes at least one draw entry attempt so the window is never left empty.
        if (_enter(late[seed % LATE], 1_000_000)) ++landed;
    }
}
