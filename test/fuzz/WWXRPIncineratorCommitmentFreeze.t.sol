// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {CenturyRequestFixture} from "./CenturyRefillCommitmentFreeze.t.sol";
import {EntropyLib} from "../../contracts/libraries/EntropyLib.sol";
import {RngTags} from "../../contracts/libraries/RngTags.sol";

/// @title WWXRPIncineratorCommitmentFreeze
/// @notice A WWXRP draw burn made during a level x99 also enters the century incinerator for the
///         x00 bracket. The daily request that ends level x99 promotes the level in the same
///         transaction, and its word decides both the BAF gate and, when the gate loses, the
///         incinerator's burn-weighted winner. These tests enter a cohort at level 99, drive
///         that real request and its delivery, act in the window, and show that an entry made
///         after the request does not join the bracket and that nothing done in the window
///         moves the resolved draw.
contract WWXRPIncineratorCommitmentFreezeTest is CenturyRequestFixture {
    uint24 private constant BRACKET = 100;
    bytes32 private constant RESOLVED = keccak256("IncineratorResolved(uint24,uint32,uint256,uint256,uint256)");

    uint256[4] private landedByKind;
    uint256 private lastActed;

    struct Draw {
        bool found;
        uint32 winnerId;
        uint256 roll;
        uint256 total;
        bytes32 record;
    }

    function setUp() public {
        _deployProtocol();
        _centuryFixture();
        _wallets();
        assertEq(game.currentLvl(), 99, "level x99: a draw burn also enters the century bracket");
        for (uint256 i; i < COHORT; ++i) {
            vm.prank(cohort[i]);
            wwxrp.enterDraw(0, 1_000 + 371 * i);
        }
        (, uint32 count) = wwxrp.incineratorInfo(BRACKET);
        assertEq(count, COHORT, "cohort recorded in the bracket");

        for (uint256 i; i < 512 && !game.rngLocked(); ++i) game.mineRun(0);
        assertTrue(game.rngLocked(), "daily request went out");
        assertEq(game.currentLvl(), 100, "the request promoted the level");
        assertFalse(_fulfilled(mockVRF.lastRequestId()), "request outstanding");
    }

    // ──────────────────────────────────────────────────────────────────────
    // Tests
    // ──────────────────────────────────────────────────────────────────────

    /// @notice Entries made while the request is outstanding and entries made after delivery are
    ///         accepted as daily-draw burns and leave the bracket byte-identical. The draw then
    ///         resolves over the sealed total, by the tagged roll of the delivered word, to an
    ///         entrant recorded before the request.
    function test_EntryAfterTheRequestCannotJoinTheBracket() public {
        bytes32 sealedBracket = _bracketState();
        (uint256 sealedTotal,) = wwxrp.incineratorInfo(BRACKET);

        // The late set enters with a thousand times the cohort's weight; the cohort enters again.
        for (uint256 i; i < LATE / 2; ++i) assertTrue(_enter(late[i], 2_000_000), "late entry accepted");
        assertTrue(_enter(cohort[0], 500_000), "repeat entry accepted");
        assertEq(_bracketState(), sealedBracket, "in-window entries left the bracket untouched");

        uint256 word = _skipWord(3);
        _deliver(word);
        for (uint256 i = LATE / 2; i < LATE; ++i) assertTrue(_enter(late[i], 2_000_000), "late entry accepted");
        assertEq(_bracketState(), sealedBracket, "entries after delivery left the bracket untouched");

        Draw memory d = _resolve(false, 0);
        assertTrue(d.found, "the skipped century BAF resolved its incinerator");
        assertEq(d.total, sealedTotal, "drawn over the sealed total");
        assertEq(d.roll, EntropyLib.hash2(RngTags.WWXRP_INCINERATOR, word) % sealedTotal, "roll is the word's");
        assertTrue(_inBracket(d.winnerId), "winner entered before the request");
        for (uint256 i; i < LATE; ++i) assertTrue(_fixtureId(late[i]) != d.winnerId, "a late entrant won");
        assertEq(_bracketState(), sealedBracket, "settlement left the bracket untouched");
    }

    /// @notice Twin runs from the same request for three words whose gate loses. One delivers the
    ///         word with no action. The other acts before delivery, after delivery and between
    ///         mining calls: late entries, repeat entries by the cohort, WWXRP transfers and
    ///         ticket purchases that move activity scores. The resolved record (winner, FLIP
    ///         award, roll, total) is equal in both.
    function test_InWindowActionsLeaveTheIncineratorDrawUnchanged() public {
        uint256 snap = vm.snapshotState();
        uint256 clock = vm.getBlockTimestamp();
        for (uint256 round; round < 3; ++round) _checkRound(snap, clock, round);
    }

    function _checkRound(uint256 snap, uint256 clock, uint256 round) private {
        _rewind(snap, clock);
        uint256 word = _skipWord(round);
        _deliver(word);
        Draw memory quiet = _resolve(false, 0);
        assertTrue(quiet.found, "resolved with no action");
        assertTrue(_inBracket(quiet.winnerId), "quiet winner entered before the request");

        _rewind(snap, clock);
        uint256 acted = _perturb(round + 1);
        _deliver(word);
        acted += _perturb(round + 11);
        Draw memory busy = _resolve(true, round + 1);
        uint256 between = lastActed;
        assertGt(landedByKind[0], 0, "vacuous: no late entry landed in the window");
        assertGt(acted + between, 0, "vacuous: no in-window action landed");
        assertTrue(busy.found, "resolved with the actions");
        assertEq(busy.winnerId, quiet.winnerId, "in-window actions moved the incinerator winner");
        assertEq(busy.record, quiet.record, "in-window actions moved the incinerator draw");
    }

    /// @notice Each kind of in-window action lands over a fixed set of seeds.
    function test_EveryPerturbationKindLandsInTheWindow() public {
        for (uint256 seed = 1; seed <= 4; ++seed) _perturb(seed);
        assertGt(landedByKind[0], 0, "late draw entries land");
        assertGt(landedByKind[1], 0, "repeat cohort entries land");
        assertGt(landedByKind[2], 0, "WWXRP transfers land");
        assertGt(landedByKind[3], 0, "ticket purchases land");
    }

    // ──────────────────────────────────────────────────────────────────────
    // Helpers
    // ──────────────────────────────────────────────────────────────────────

    function _enter(address who, uint256 amount) private returns (bool ok) {
        vm.prank(who);
        try wwxrp.enterDraw(0, amount) {
            ok = true;
        } catch {}
    }

    /// @dev The bracket's header and every entry.
    function _bracketState() private view returns (bytes32 acc) {
        (uint256 total, uint32 count) = wwxrp.incineratorInfo(BRACKET);
        acc = keccak256(abi.encode(total, count));
        for (uint32 i; i < count; ++i) {
            (uint32 id, uint256 cum) = wwxrp.incineratorEntryAt(BRACKET, i);
            acc = keccak256(abi.encode(acc, i, id, cum));
        }
    }

    function _inBracket(uint32 id) private view returns (bool) {
        (, uint32 count) = wwxrp.incineratorInfo(BRACKET);
        for (uint32 i; i < count; ++i) {
            (uint32 entrant,) = wwxrp.incineratorEntryAt(BRACKET, i);
            if (entrant == id) return true;
        }
        return false;
    }

    /// @dev A word whose BAF gate loses (the x00 consolidation fires the BAF on an odd
    ///      hash2(BAF_GATE, word)) and whose incinerator roll lands in the interval of bracket
    ///      entry `pick`.
    function _skipWord(uint256 pick) private view returns (uint256 w) {
        (uint256 total, uint32 count) = wwxrp.incineratorInfo(BRACKET);
        uint32 index = uint32(pick % count);
        (, uint256 hi) = wwxrp.incineratorEntryAt(BRACKET, index);
        uint256 lo;
        if (index != 0) (, lo) = wwxrp.incineratorEntryAt(BRACKET, index - 1);
        for (w = uint256(keccak256(abi.encode("incinerator", pick))) | 1;; ++w) {
            if (EntropyLib.hash2(RngTags.BAF_GATE, w) & 1 == 1) continue;
            uint256 roll = EntropyLib.hash2(RngTags.WWXRP_INCINERATOR, w) % total;
            if (roll >= lo && roll < hi) return w;
        }
    }

    /// @dev Mine the delivered word until the incinerator record appears. The busy run acts
    ///      before each of the first eight mining calls. Returns the record and the actions landed.
    function _resolve(bool busy, uint256 seed) private returns (Draw memory d) {
        vm.recordLogs();
        uint256 n;
        for (uint256 i; i < 600 && !d.found && game.rngLocked(); ++i) {
            if (busy && i < 8) n += _between(seed, i);
            _step();
            _drain(d);
        }
        lastActed = n;
    }

    /// @dev The early return keeps the optimizer from inlining this into `_resolve`'s loop, where the
    ///      log decoder runs the stack too deep.
    function _drain(Draw memory d) private {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (logs.length == 0) return;
        _scan(logs, d);
    }

    function _between(uint256 seed, uint256 i) private returns (uint256) {
        return _perturb(uint256(keccak256(abi.encode(seed, "between", i))));
    }

    /// @dev The incinerator record among `logs`, if one was emitted (kept out of `_resolve` to
    ///      leave its stack shallow).
    function _scan(Vm.Log[] memory logs, Draw memory d) private view {
        for (uint256 j; j < logs.length; ++j) {
            Vm.Log memory l = logs[j];
            if (l.emitter != address(wwxrp) || l.topics.length != 3 || l.topics[0] != RESOLVED) continue;
            d.found = true;
            d.winnerId = uint32(uint256(l.topics[2]));
            (, d.roll, d.total) = abi.decode(l.data, (uint256, uint256, uint256));
            d.record = keccak256(abi.encode(l.topics, l.data));
        }
    }

    /// @dev One seeded action of each kind through real doors. Returns how many landed.
    function _perturb(uint256 seed) private returns (uint256 landed) {
        for (uint256 k; k < 4; ++k) {
            uint256 s = uint256(keccak256(abi.encode(seed, k)));
            bool ok;
            if (k == 0) {
                // A late wallet enters the draw with far more weight than the cohort.
                ok = _enter(late[(s >> 8) % LATE], 25 + (s >> 16) % 10_000_000);
            } else if (k == 1) {
                // A cohort member enters again.
                ok = _enter(cohort[(s >> 8) % COHORT], 25 + (s >> 16) % 1_000_000);
            } else if (k == 2) {
                // WWXRP moves between a cohort member and a late wallet.
                address from = cohort[(s >> 8) % COHORT];
                address to = late[(s >> 16) % LATE];
                if ((s >> 24) & 1 == 1) (from, to) = (to, from);
                vm.prank(from);
                try wwxrp.transfer(to, 1 + (s >> 32) % 1_000_000) {
                    ok = true;
                } catch {}
            } else {
                // A cohort member buys tickets, which moves its activity score.
                ok = _buyTickets(cohort[(s >> 8) % COHORT], 400 * (1 + (s >> 16) % 8));
            }
            if (ok) {
                ++landed;
                ++landedByKind[k];
            }
        }
    }
}
