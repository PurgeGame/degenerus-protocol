// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {MultiLevelHandler} from "./handlers/MultiLevelHandler.sol";
import {MineFlipHarness, MineFlipIdProbe, MineFlipTraitSlots} from "./helpers/MineFlipHarness.sol";

/// @title MineFlipDeterminism -- the crank is a pure function of state and the VRF words
/// @notice From one snapshot of a mature game (level 14's purchase phase, the Decimator window
///         open) the same staged days run under a fixed VRF word sequence (each word is a
///         function of its request id) twice: a reference run of large calls (1e9 gas, 1x) by a
///         walletless keeper, and a variant run whose calls differ in gas, multiplier, miner,
///         entry and order. The staged days hold ticket purchases near and far (whale passes),
///         boxes, Degenerette bets in ETH and FLIP, Decimator burns, Craps windows and the
///         jackpot battle, AFKing subscribers and draws, growth bets, loans due at the next two
///         levels, sDGNRS redemption burns, coinflip deposits, WWXRP entries and deity boons.
///         Every protocol event, in order, and every storage slot either run writes, in every
///         account, plus every touched account's ETH balance, must end equal. Block time and
///         base fee are the same in both runs, every call of a day runs at the same timestamp,
///         and no miner holds mid-day credit. Left out (the allowlist), each with its reason
///         at its definition:
///         - per-call bookkeeping: MinerWork and Advance (`_collectLogs`, `_reportStages`);
///         - records whose grouping follows the chunk boundaries, compared as sums per key
///           (`_aggregate`);
///         - sDGNRS `_settlingReserveLeft`, a between-calls scratch field (`_differs`);
///         - with paid miners only: MinerBounty, the miners' own CoinflipStakeUpdated credits and
///           stake lanes (`_keepRecord`, `_allowedSlot`).
///         A protocol frame that fails inside a successful call (a declined unit rolled back at
///         its checkpoint) leaves its logs in the recording; that call's committed logs are
///         re-derived at the largest lower gas at which nothing fails (`cleanStep`).
///         In the minimum-gas run every list worker of a staged day must resume mid-list in a
///         later call (`_assertResumes`), so a worker that restarts its list each call diverges.
///         The interleaved variant runs player doors from the daily request to the read
///         certificate, while the request waits for its word and between mining calls after it.
///         Its identity records (RngTwinHandler._idSpec) must match the reference in order and
///         the Game's trait buckets at the certificate must equal the reference's; its amount
///         differences are listed. A control run under other words must differ in both.
///         Each run starts with `log_named_uint("rng-chunk-variant", k)` (0 for a reference);
///         after the assertion that variant k equals the reference, the test emits
///         `log_named_uint("rng-chunk-matched", k)`.
contract MineFlipDeterminism is MineFlipHarness {
    function setUp() public {
        _deployProtocol();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        freshGame = vm.snapshotState();
        MultiLevelHandler opening = new MultiLevelHandler(game, mockVRF, 1);
        opening.scriptedOpening();
        assertGe(game.currentLvl(), 10, "fixture: real mature opening");
        harness[address(opening)] = true;
        _setupActors();
    }

    /// Each call carries the least gas it needs to succeed (bisected to the unit) at a random
    /// multiplier, so every call runs only its mandatory first unit, and every list worker of
    /// the staged days resumes inside its list in a later call.
    /// forge-config: default.fuzz.runs = 2
    function testFuzz_MinimumGasCallsMatchTheReference(uint256 entropy) public {
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differential(K_MIN_GAS, entropy, MIN_DAYS);
        assertEq(diffs, 0, "minimum-gas calls diverged from the large-call reference");
        emit log_named_uint("rng-chunk-matched", K_MIN_GAS);
        _assertChunkedElsewhere(v, r);
        _assertKinds(v.firsts, REQUIRED_KINDS);
        _assertResumes(v, REQUIRED_RESUMES);
        // A winning entry index above zero: that draw chose among two or more entries, so the
        // word, not the bucket's size, picked the winner.
        assertGt(r.maxEntry, 0, "a jackpot ETH draw chose among two or more entries");
        assertEq(v.maxEntry, r.maxEntry, "the variant's draws chose the same largest entry index");
    }

    /// The day that seals a growth round with winners, at minimum gas: the growth settlement
    /// (and every other worker of that day) runs one unit per call and matches the reference.
    /// forge-config: default.fuzz.runs = 1
    function testFuzz_GrowthSettlementDayMatchesTheReference(uint256 entropy) public {
        _toGrowthWindow();
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differentialAt(K_MIN_GAS, entropy, 1);
        assertEq(diffs, 0, "minimum-gas calls on the growth settlement day diverged from the reference");
        emit log_named_uint("rng-chunk-matched", K_MIN_GAS);
        _assertChunkedElsewhere(v, r);
        assertTrue(v.firsts & (uint256(1) << 18) != 0, "the growth settlement ran as its own unit");
    }

    /// The growth settlement day at random gas and multiplier.
    /// forge-config: default.fuzz.runs = 1
    function testFuzz_GrowthSettlementDayRandomGasMatchesTheReference(uint256 entropy) public {
        _toGrowthWindow();
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differentialAt(K_RANDOM, entropy, 1);
        assertEq(diffs, 0, "random-gas calls on the growth settlement day diverged from the reference");
        emit log_named_uint("rng-chunk-matched", K_RANDOM);
        _assertChunkedElsewhere(v, r);
    }

    /// The growth settlement day with random miners, entries and order.
    /// forge-config: default.fuzz.runs = 1
    function testFuzz_GrowthSettlementDayMinersMatchTheReference(uint256 entropy) public {
        _toGrowthWindow();
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differentialAt(K_MINERS, entropy, 1);
        assertEq(diffs, 0, "miners on the growth settlement day changed an outcome");
        emit log_named_uint("rng-chunk-matched", K_MINERS);
        _assertChunkedElsewhere(v, r);
    }

    /// Each call carries its minimum plus a small offset, or gas just above the point where a
    /// second unit is admitted, so the admitted unit and the calls inside it run on the least
    /// gas the admission and the 63/64 rule leave.
    /// forge-config: default.fuzz.runs = 2
    function testFuzz_MinimumPlusOffsetsAndAdmissionEdges(uint256 entropy) public {
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differential(K_MIN_PLUS, entropy, MIN_DAYS);
        assertEq(diffs, 0, "near-minimum calls diverged from the large-call reference");
        emit log_named_uint("rng-chunk-matched", K_MIN_PLUS);
        _assertChunkedElsewhere(v, r);
    }

    /// Random gas (150k to 40M, log-uniform) and random multipliers (0.25x to type(uint32).max)
    /// over three staged days.
    /// forge-config: default.fuzz.runs = 2
    function testFuzz_RandomGasAndMultiplierMatchTheReference(uint256 entropy) public {
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differential(K_RANDOM, entropy, DAYS);
        assertEq(diffs, 0, "random-gas calls diverged from the large-call reference");
        emit log_named_uint("rng-chunk-matched", K_RANDOM);
        _assertChunkedElsewhere(v, r);
    }

    /// Random miners and entries (walletless and wallet-holding EOAs, sDGNRS.gameAdvance, and
    /// hostile contracts as miners and players), no-op calls, and late VRF answers, at random gas
    /// and multiplier; every entry mines at least once. The hostile hooks (revert, burn gas,
    /// re-enter) fire only where a protocol path calls the contract; the staged days pay these
    /// players nothing during the crank, so the count is logged, not required. The base fee is
    /// zero, so no bounty is paid and nothing is allowlisted beyond the per-call bookkeeping.
    /// forge-config: default.fuzz.runs = 2
    function testFuzz_MinersEntriesAndOrderMatchTheReference(uint256 entropy) public {
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differential(K_MINERS, entropy, DAYS);
        assertEq(diffs, 0, "miner, entry or order changed an outcome");
        emit log_named_uint("rng-chunk-matched", K_MINERS);
        _assertChunkedElsewhere(v, r);
        assertGt(v.noops, 0, "no-op calls ran");
        assertEq(v.entriesOk & 0x1f, 0x1f, "every entry (mineRun, gameAdvance, the three hostile routes) mined");
    }

    /// With a 1 gwei base fee, paid miners earn the FLIP bounty. Only the bounty records and
    /// the paid miners' own stake lanes may differ from a walletless reference.
    /// forge-config: default.fuzz.runs = 2
    function testFuzz_PaidMinersChangeOnlyTheirOwnBounty(uint256 entropy) public {
        vm.fee(1 gwei);
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differential(K_BOUNTY, entropy, DAYS);
        assertEq(diffs, 0, "a paid miner's bounty changed something beyond its own stake");
        emit log_named_uint("rng-chunk-matched", K_BOUNTY);
        _assertChunkedElsewhere(v, r);
        (bytes32[] memory vr,) = _filtered(v, K_REFERENCE);
        (bytes32[] memory fr,) = _filtered(v, K_BOUNTY);
        assertGt(vr.length, fr.length, "bounty records were paid and set aside");
    }

    /// The terminal path (purchase-timeout ending, its jackpot, loans, payouts and the final
    /// sweep 30 days on) gives the same events and storage at minimum gas, at random gas and
    /// multiplier, and with random miners, entries and order, as with large calls.
    /// forge-config: default.fuzz.runs = 1
    function testFuzz_TerminalPathMatchesTheReference(uint256 entropy) public {
        // A young game (no scripted opening), whose purchase phase can starve.
        assertTrue(vm.revertToState(freshGame), "fixture: the fresh-game snapshot");
        _setupActors();
        _driveToEnding();
        assertFalse(game.gameOver(), "the ending has not run yet");
        uint256 snap = vm.snapshotState();
        uint8[4] memory kinds = [K_EDGE, K_MIN_GAS, K_RANDOM, K_MINERS];
        for (uint256 i; i < 4; ++i) {
            uint256 diffs = this.terminalVariant(kinds[i], uint256(keccak256(abi.encode(entropy, i))), snap);
            assertEq(diffs, 0, string.concat("terminal variant diverged: kind ", vm.toString(kinds[i])));
            emit log_named_uint("rng-chunk-matched", 100 + uint256(kinds[i]));
        }
    }

    /// One staged day, with player doors (purchases, coinflip deposits and claims, AFKing
    /// deposits, Degenerette bets, sDGNRS burns, claimable claims, WWXRP entries) landing while
    /// the daily request waits for its word and between mining calls after it, until the read
    /// certificate, at random gas and multiplier. Every identity record of that window
    /// (RngTwinHandler._idSpec: winners, recipients, traits, buckets, entry indexes, rolls,
    /// tiers, win flags) up to the read certificate (DailySessionCompleted) matches the
    /// reference in order, including the records of mining that a hostile player's hook runs
    /// inside a door, and the Game's trait buckets (every occurrence's wallet ID, in order, in
    /// both parity buffers) at the certificate equal the reference's. A door's own records are
    /// not compared (the reference runs no doors).
    /// Amount differences are listed, not failed: the doors move live balances that
    /// settlements read. A control run of the reference under other words must give other
    /// identity records and other trait buckets, so both comparisons see what the word selects.
    /// forge-config: default.fuzz.runs = 2
    function testFuzz_InterleavedPlayerDoorsKeepTheWordsIdentities(uint256 entropy) public {
        idProbe = address(new MineFlipIdProbe(game, mockVRF, mockStETH, actors,
            vm.computeCreateAddress(address(vault), 1), vm.computeCreateAddress(address(vault), 2)));
        harness[idProbe] = true;
        traitSlots = new MineFlipTraitSlots().slots();
        traitCheck = true;
        _toWindow();
        uint256 snap = vm.snapshotState();
        // The control first, as a self-call, so its run's memory is freed before the twins run.
        bytes32 cTraits;
        bytes32 cIds;
        uint256 cIdCount;
        try this.controlRun(snap) returns (bytes32 t_, uint256, bytes32 i_, uint256 n_) {
            (cTraits, cIds, cIdCount) = (t_, i_, n_);
        } catch (bytes memory e) {
            emit log_named_bytes("the control run reverted", e);
            revert("the control run reverted");
        }
        assertTrue(vm.revertToState(snap));
        debugIds = vm.envOr("MFD_DEBUG_IDS", false);
        Outcome memory v = _run(K_INTERLEAVE, entropy, 1);
        assertTrue(vm.revertToState(snap));
        debugIds = vm.envOr("MFD_DEBUG_IDS", false);
        Outcome memory r = _run(K_REFERENCE, 0, 1);
        _summary("interleaved variant", v);
        _summary("reference", r);
        assertTrue(_cutAtCertificate(v), "the variant's window holds the read certificate");
        assertTrue(_cutAtCertificate(r), "the reference's window holds the read certificate");
        emit log_named_uint("records to the certificate (variant)", v.windowEnd);
        emit log_named_uint("records to the certificate (reference)", r.windowEnd);
        (bytes32[] memory vi, bytes32[] memory vt) = _identities(v);
        (bytes32[] memory ri, bytes32[] memory rt) = _identities(r);
        emit log_named_uint("identity records in the window (reference)", ri.length);
        emit log_named_uint("identity records in the window (variant)", vi.length);
        emit log_named_uint("trait occurrences when the window opens (reference)", r.traitOccOpen);
        emit log_named_uint("trait occurrences at the certificate (reference)", r.traitOccClose);
        emit log_named_uint("trait occurrences at the certificate (variant)", v.traitOccClose);
        uint256 idDiffs;
        for (uint256 i; i < vi.length && i < ri.length; ++i) {
            if (vi[i] == ri[i]) continue;
            emit log_named_uint("first differing identity record", i);
            emit log_named_bytes32("  variant topic0", vt[i]);
            emit log_named_bytes32("  reference topic0", rt[i]);
            ++idDiffs;
            break;
        }
        if (vi.length != ri.length) ++idDiffs;
        idDiffs += _compareAggregates(v, r, K_INTERLEAVE, v.windowEnd, r.windowEnd, true);
        uint256 amountDiffs;
        uint256 n = v.windowEnd < r.windowEnd ? v.windowEnd : r.windowEnd;
        for (uint256 i; i < n; ++i) {
            if (v.recs[i] == r.recs[i]) continue;
            if (amountDiffs < 20) emit log_named_bytes32("amount record differs, topic0", r.tops[i]);
            ++amountDiffs;
        }
        emit log_named_uint("records that differ in amount", amountDiffs);
        uint256 bucketDiffs = _reportTraitBuckets(v, r);
        vm.deleteStateSnapshot(snap);
        assertGt(v.doorsPending, 0, "player doors landed while the daily request waited for its word");
        assertGt(v.doorsWord, 0, "player doors landed between mining calls after the word");
        assertGt(ri.length, 0, "the window produced identity records");
        assertGt(r.traitOccClose, r.traitOccOpen, "the daily word rolled traits inside the window");
        assertEq(idDiffs, 0, "a player door between mining calls changed an identity the word selects");
        assertEq(bucketDiffs, 0, "a player door changed the trait buckets the word rolled");
        assertEq(v.traitClose, r.traitClose, "the trait buckets at the certificate match the reference");
        assertTrue(cTraits != r.traitClose, "control: other words roll other trait buckets");
        assertTrue(cIdCount != ri.length || cIds != keccak256(abi.encode(ri)), "control: other words select other identities");
        assertTrue(_stoppedElsewhere(v, r), "some variant call stopped at an item no reference call stopped at");
        assertTrue(v.stopKinds & ~r.stopKinds != 0, "some variant call stopped before a worker no reference call stopped before");
    }

    // =====================================================================================
    // A late daily word with seats on the next Craps day
    // =====================================================================================

    /// @dev The records of `o` with topic0 `t0`.
    function _countRecords(Outcome memory o, bytes32 t0) internal pure returns (uint256 n) {
        for (uint256 i; i < o.recCount; ++i) if (o.tops[i] == t0) ++n;
    }

    /// @dev The level-14 window, where every player buys a seat on the next Craps day and the
    ///      run's first daily word arrives only after the next wall-clock reset. The Craps
    ///      schedule walk (Maintenance) then has the late day's windows to catch up on, one unit
    ///      at a time, so at minimum gas it spans calls.
    function _lateWordCrapsDay(uint8 kind, uint256 entropy) internal returns (Outcome memory v, Outcome memory r, uint256 diffs) {
        _toWindow();
        stageFutureCraps = true;
        holdDailyWord = true;
        (v, r, diffs) = _differentialAt(kind, entropy, MIN_DAYS);
        emit log_named_uint("future Craps seats bought (variant run)", v.futureSeats);
        emit log_named_uint("lapsed Craps days (reference)", _countRecords(r, keccak256("CrapsDayLapsed(uint24,uint32)")));
        emit log_named_uint("Maintenance resumptions (variant)", v.resumes[15]);
        assertGt(v.futureSeats, 1, "fixture: several players hold seats on the next Craps day");
    }

    /// A late daily word with seats on the next Craps day, at minimum gas: the Craps schedule
    /// walk (Maintenance) resumes inside its list in later calls.
    /// forge-config: default.fuzz.runs = 1
    function testFuzz_LateWordCrapsDayMinimumGasMatchesTheReference(uint256 entropy) public {
        (Outcome memory v, Outcome memory r, uint256 diffs) = _lateWordCrapsDay(K_MIN_GAS, entropy);
        assertEq(diffs, 0, "minimum-gas calls after a late daily word diverged from the reference");
        emit log_named_uint("rng-chunk-matched", K_MIN_GAS);
        _assertChunkedElsewhere(v, r);
        assertGt(v.resumes[15], 0, "the Craps schedule walk resumed in a later call");
    }

    /// A late daily word with seats on the next Craps day, at random gas and multiplier.
    /// forge-config: default.fuzz.runs = 1
    function testFuzz_LateWordCrapsDayRandomGasMatchesTheReference(uint256 entropy) public {
        (Outcome memory v, Outcome memory r, uint256 diffs) = _lateWordCrapsDay(K_RANDOM, entropy);
        assertEq(diffs, 0, "random-gas calls after a late daily word diverged from the reference");
        emit log_named_uint("rng-chunk-matched", K_RANDOM);
        _assertChunkedElsewhere(v, r);
    }

}

/// @title MineFlipCorroboration -- the small state the gate traces at -vvvvv
/// @notice A fresh game with five players and one small staged day, run as the large-call reference
///         and as two gas-varying variants (random gas and multiplier; random miners, entries and
///         order). Each variant is `variant k`, its crank calls, its `rng-chunk-wrote` markers, the
///         equality assertion, `matched k`, and the rollback that ends it. The state is small so the
///         gate can trace every crank call's storage writes and check the markers against them.
contract MineFlipCorroboration is MineFlipHarness {
    function setUp() public {
        _deployProtocol();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _setupSmall();
    }

    function test_corroborateSmallStateWrites() public {
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differentialAt(K_RANDOM, 0x5eed, 1);
        assertEq(diffs, 0, "random-gas calls diverged from the reference");
        // The reference run (variant 0) is the baseline both runs are compared to.
        emit log_named_uint("rng-chunk-matched", K_REFERENCE);
        emit log_named_uint("rng-chunk-matched", K_RANDOM);
        emit log_named_uint("corroborate: crank calls (random gas)", v.calls);
        emit log_named_uint("corroborate: reference calls", r.calls);
    }

    function test_corroborateSmallStateMiners() public {
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differentialAt(K_MINERS, 0x5eed, 1);
        assertEq(diffs, 0, "miners changed an outcome");
        // The reference run (variant 0) is the baseline both runs are compared to.
        emit log_named_uint("rng-chunk-matched", K_REFERENCE);
        emit log_named_uint("rng-chunk-matched", K_MINERS);
        emit log_named_uint("corroborate: crank calls (miners)", v.calls);
        emit log_named_uint("corroborate: reference calls", r.calls);
    }
}

/// @title MineFlipCorroborationMore -- further small states for the gate's -vvvvv corroboration
/// @notice The same five-player level-0 game, with the staged day widened (player doors: an sDGNRS
///         burn, a WWXRP draw entry, a FLIP Degenerette bet, flips, a lazy pass), or with a 67 ETH
///         ticket buy that sends the next pool past the level-1 target, or left to the 14-day stall
///         that ends the game. Each test is a matched reference variant 0 and one gas-varying
///         variant, ordered as in MineFlipCorroboration.
contract MineFlipCorroborationMore is MineFlipHarness {
    function setUp() public {
        _deployProtocol();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _setupSmall();
    }

    function _emitMatched(uint8 kind, Outcome memory v, Outcome memory r) private {
        emit log_named_uint("rng-chunk-matched", K_REFERENCE);
        emit log_named_uint("rng-chunk-matched", kind);
        emit log_named_uint("corroborate: crank calls", v.calls);
        emit log_named_uint("corroborate: reference calls", r.calls);
    }

    /// @dev terminalVariant without the self-call frame: the variant's marker, calls and markers stay in
    ///      the test function's own frame, in order.
    function _terminalInline(uint8 kind, uint256 entropy, uint256 snap) private returns (uint256 diffs) {
        Outcome memory v = _runTerminal(kind, entropy);
        assertTrue(vm.revertToState(snap));
        Outcome memory r = _runTerminal(K_REFERENCE, 0);
        assertTrue(game.gameOver(), "the reference reached game over");
        assertGt(r.calls, 0, "the terminal path ran");
        assertGt(v.calls, 0, "the terminal variant ran");
        emit log_named_uint("corroborate: terminal variant calls", v.calls);
        emit log_named_uint("corroborate: terminal reference calls", r.calls);
        diffs = _compareRecords(v, r, kind) + _compareStorage(v, r, kind);
    }

    function test_corroboratePlayerDoors() public {
        smallDoors = 1;
        uint256 g0 = gasleft();
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differentialAt(K_RANDOM, 0x5eed, 1);
        emit log_named_uint("corroborate: gas", g0 - gasleft());
        assertEq(diffs, 0, "random-gas calls diverged from the reference");
        _emitMatched(K_RANDOM, v, r);
    }

    function test_corroborateAfkingSubscriptions() public {
        smallDoors = 4;
        uint256 g0 = gasleft();
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differentialAt(K_RANDOM, 0x5eed, 2);
        emit log_named_uint("corroborate: gas", g0 - gasleft());
        assertEq(diffs, 0, "random-gas calls diverged from the reference");
        _emitMatched(K_RANDOM, v, r);
    }

    function test_corroborateLevelTransition() public {
        smallDoors = 2;
        capacity = 16_384;
        maxRecords = 16_384;
        uint256 g0 = gasleft();
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differentialAt(K_RANDOM, 0x5eed, 2);
        emit log_named_uint("corroborate: gas", g0 - gasleft());
        emit log_named_uint("corroborate: level after", game.currentLvl());
        assertEq(diffs, 0, "random-gas calls diverged from the reference");
        _emitMatched(K_RANDOM, v, r);
    }

    function test_corroborateTerminalWithPlayers() public {
        // A staged day with the player doors lands, then the 14-day stall ends the game.
        smallDoors = 1;
        _stageSmallDay(0);
        vm.warp(vm.getBlockTimestamp() + 15 days);
        assertTrue(game.livenessTriggered(), "the stall ended the game");
        uint256 snap = vm.snapshotState();
        uint256 g0 = gasleft();
        uint256 diffs = _terminalInline(K_MIN_GAS, 0x5eed, snap);
        emit log_named_uint("corroborate: gas", g0 - gasleft());
        assertEq(diffs, 0, "the terminal variant diverged");
        emit log_named_uint("rng-chunk-matched", K_REFERENCE);
        emit log_named_uint("rng-chunk-matched", 100 + uint256(K_MIN_GAS));
    }

    function test_corroborateTerminalEnding() public {
        // The 14-day stall ends the game; the terminal work and the final sweep follow.
        vm.warp(vm.getBlockTimestamp() + 15 days);
        assertTrue(game.livenessTriggered(), "the stall ended the game");
        uint256 snap = vm.snapshotState();
        uint256 g0 = gasleft();
        uint256 diffs = _terminalInline(K_MIN_GAS, 0x5eed, snap);
        emit log_named_uint("corroborate: gas", g0 - gasleft());
        assertEq(diffs, 0, "the terminal variant diverged");
        emit log_named_uint("rng-chunk-matched", K_REFERENCE);
        emit log_named_uint("rng-chunk-matched", 100 + uint256(K_MIN_GAS));
    }
}
