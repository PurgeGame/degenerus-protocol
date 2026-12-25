// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {GameJackpotEvents} from "./GameJackpotEvents.sol";

import {RngTags} from "../libraries/RngTags.sol";

import {GoldSixLib} from "../libraries/GoldSixLib.sol";

import {MineFlipGasBounds as GasBounds} from "../libraries/MineFlipGasBounds.sol";

import {ContractAddresses} from "../ContractAddresses.sol";
import {DegenerusTraitUtils} from "../DegenerusTraitUtils.sol";
import {MineFlipGas} from "../libraries/MineFlipGas.sol";
import {TicketEntropy} from "../libraries/TicketEntropy.sol";
import {EntropyLib} from "../libraries/EntropyLib.sol";
import {TicketWorkPlan} from "../libraries/JackpotTicketPlan.sol";
import {PackedTicketShuffle} from "../libraries/PackedTicketShuffle.sol";
import {PackedTicketSampleLib} from "../libraries/PackedTicketSampleLib.sol";
import {DegenerusGameJackpotDrawUtils} from "./DegenerusGameJackpotDrawUtils.sol";

import {IDegenerusGameFoilWorkerModule} from "../interfaces/IDegenerusGameModules.sol";

/// @notice Materializes a committed ticket/foil cohort under one immutable word.
/// @dev Available transaction gas selects a safe checkpoint. Owner streams and complete seated
///      rounds are independent of that partition. The miner dispatcher owns
///      admission/publication and must not replace the word before this work ends.
contract DegenerusGameTicketModule is GameJackpotEvents, DegenerusGameJackpotDrawUtils {
    // Each bound includes cold writes. TAIL covers all cursor/seat persistence,
    // queue release, completion flags and the return after the last admitted item.
    uint256 internal constant TAIL = GasBounds.TICKET_TAIL;
    uint256 internal constant SELECT_MAX = GasBounds.TICKET_SELECT_MAX;
    uint256 internal constant SEAT_MAX = GasBounds.TICKET_SEAT_MAX;
    uint256 internal constant RELOAD_MAX = GasBounds.TICKET_RELOAD_MAX;
    uint256 internal constant ROUND_MAX = GasBounds.TICKET_ROUND_MAX;
    uint256 internal constant SOLO_BASE = GasBounds.TICKET_SOLO_BASE;
    uint256 internal constant ENTRY_MAX = GasBounds.TICKET_ENTRY_MAX;
    uint256 internal constant SOLO_MAX_ENTRIES = GasBounds.TICKET_SOLO_MAX_ENTRIES;
    uint256 internal constant FOIL_CALL_MAX = GasBounds.TICKET_FOIL_CALL_MAX;
    uint256 internal constant CALL_OVERHEAD = GasBounds.TICKET_CALL_OVERHEAD;

    // Per group of eight: packed draws with padding redraws, cached deity ID, batch award
    // event and loop work. Trait writes have the round bound.
    uint256 internal constant DIRECT_GROUP_GAS = GasBounds.TICKET_DIRECT_GROUP_GAS;
    // Admits each further 32-winner round; a call's first round needs no estimate. Keep the
    // canonical 32-winner sampler/shuffle geometry so transaction boundaries cannot change outcomes.
    uint256 internal constant DIRECT_ROUND_GAS_MAX = GasBounds.TICKET_DIRECT_ROUND_GAS_MAX;

    /// @dev Packed owners are wallet IDs, eight per word. Source index uint32.max denotes a
    ///      virtual deity occurrence (a source-index sentinel, not a wallet ID).
    event JackpotTicketBatchWin(
        uint24 indexed sourceLvl, uint24 indexed targetLvl, uint16 indexed trait,
        uint16 firstWinner, uint8 count, uint32 entriesEach,
        uint256[4] owners, uint256[4] sourceIndices
    );
    /// @dev One whole-ticket reveal per valid lane. Each uint32 trait lane contains
    ///      the four trait bytes, low quadrant first, matching the owner lane.
    event JackpotTicketBatchTraits(uint24 indexed lvl, uint8 count, uint256[4] owners, uint256[4] traits);

    struct DirectTicketGroup {
        uint256[4] lanes;
        uint256 count;
        uint256[4] indices;
    }

    /// @dev Direct L -> L+1 delivery. The jackpot worker owns pricing, passes
    ///      and completion. Source buckets remain frozen; the target is already live.
    ///      Each checkpoint completes all four quadrants, with one reveal per ticket.
    struct DirectAwardWork {
        DirectTicketGroup group;
        uint8 q;
        uint256 i;
        uint32 round;
        uint256 rounds;
        uint256 count;
        uint256 n;
        uint256 roundBound;
    }

    function runJackpotTicketAwards(TicketWorkPlan calldata plan, uint256 allowance)
        external returns (MineFlipGas.Result memory result)
    {
        DirectAwardWork memory c;
        JackpotWork storage work = jackpotWork;
        MineFlipGas.Meter memory meter = MineFlipGas.start(allowance);
        // The direct lane needs a live target buffer and unscaled entries; otherwise the
        // queued path finishes the draw from the same cursor. Both
        // paths draw winner i of quadrant q from the same seed, so completed groups are not
        // drawn again. A group whose rounds were only partly materialized is skipped: its
        // winners keep the rounds they received and the rest stays as nextPrizePool backing.
        // Every input here is state, so caller gas never chooses the delivery mode.
        if (work.directTickets && (work.kind != 6 || plan.sourceLvl != work.lvl
            || plan.queueLvl != work.lvl + 1 || _ticketBufferLevel(plan.queueLvl) != plan.queueLvl
            || _snapShiftFor(plan.queueLvl) != 0)) {
            work.directTickets = false;
            if (work.directTicketRound != 0) {
                work.directTicketRound = 0;
                uint8 sq = work.quadrant;
                uint256 si = work.winner;
                uint256 scount = sq < 4 ? plan.counts[sq] : 0;
                if (si < scount) {
                    uint256 sn = scount - si;
                    if (sn > 32) sn = 32;
                    si += sn;
                    if (si >= scount) { si = 0; ++sq; }
                    work.quadrant = sq;
                    work.winner = uint16(si);
                }
            }
        }
        if (!work.directTickets) {
            _resumeQueuedJackpotTickets(work, plan, meter, result);
            result.done = work.quadrant == 4;
            MineFlipGas.finish(meter);
            return result;
        }
        c.q = work.quadrant;
        c.i = work.winner;
        c.round = work.directTicketRound;
        c.rounds = plan.entriesEach / 4;
        while (c.q < 4) {
            c.count = plan.counts[c.q];
            if (c.count == 0) {
                if (!MineFlipGas.canRun(meter, 10_000, TAIL)) break;
                ++c.q;
                result.progressed = true;
                MineFlipGas.markProgress(meter);
                continue;
            }
            while (c.i < c.count) {
                c.n = c.count - c.i;
                if (c.n > 32) c.n = 32;
                // Four source words at a time. Preserve fixed batch geometry across
                // checkpoints; caller gas never chooses how players are mixed.
                c.roundBound = DIRECT_ROUND_GAS_MAX + ((c.n + 7) / 8) * DIRECT_GROUP_GAS;
                if (!MineFlipGas.canRun(meter, c.roundBound, TAIL)) break;
                _assertReadableTicketLevel(plan.sourceLvl);
                c.group = _directTicketGroup(plan, c.q, c.i, c.n);
                // All randomness keys off the frozen word, source c.group and award round.
                // In particular neither the global queue round nor caller gas is an input.
                do {
                    uint256 seed = EntropyLib.hash4(RngTags.TICKET_DIRECT, plan.entropy, (uint256(c.q) << 32) | c.i, c.round);
                    // The round retains no allocated memory and makes no external calls.
                    uint256 free;
                    assembly ("memory-safe") { free := mload(0x40) }
                    _materializeJackpotRound(plan.queueLvl, c.group.lanes, c.group.count, seed);
                    assembly ("memory-safe") { mstore(0x40, free) }
                    ++c.round;
                    result.progressed = true;
                    MineFlipGas.markProgress(meter);
                } while (c.round < c.rounds && MineFlipGas.canRun(meter, c.roundBound, TAIL));
                if (c.round < c.rounds) break;
                emit JackpotTicketBatchWin(plan.sourceLvl, plan.queueLvl, plan.traits[c.q],
                    uint16(c.i), uint8(c.group.count), uint32(plan.entriesEach), c.group.lanes, c.group.indices);
                result.rewardBasis += c.n;
                c.round = 0;
                c.i += c.n;
            }
            if (c.i < c.count) break;
            c.i = 0;
            ++c.q;
        }
        if (c.q != work.quadrant) work.quadrant = c.q;
        if (c.i != work.winner) work.winner = uint16(c.i);
        if (c.round != work.directTicketRound) work.directTicketRound = c.round;
        result.done = c.q == 4;
        MineFlipGas.finish(meter);
    }

    /// @dev Winner `i` depends only on the frozen bucket, the quadrant seed and `i`, and each
    ///      group of eight positions reads one packed word, so a call draws only the groups it
    ///      awards and a resumed quadrant repeats no draw. Checkpoints sit on group starts.
    ///      Awarded tickets only enter a queue; they never mutate these source buckets.
    ///      Awards run in fixed groups: caller gas picks how many run, never their size.
    function _resumeQueuedJackpotTickets(JackpotWork storage work, TicketWorkPlan calldata plan,
        MineFlipGas.Meter memory meter, MineFlipGas.Result memory result) private
    {
        uint24 writeKey;
        uint8 q = work.quadrant;
        uint256 i = work.winner;
        while (q < 4) {
            uint256 count = plan.counts[q];
            if (count == 0) {
                if (!MineFlipGas.canRun(meter, 10_000, GasBounds.JACKPOT_TAIL_GAS)) break;
                ++q;
                result.progressed = true;
                MineFlipGas.markProgress(meter);
                continue;
            }
            uint8 trait = plan.traits[q];
            uint256 len = plan.lens[q];
            uint32 deity = plan.deities[q];
            uint256 effectiveLen = len + _deityVirtualCount(trait, len, deity);
            uint256 seed = EntropyLib.hash3(RngTags.JACKPOT_QUADRANT, plan.entropy, q);
            uint8 salt = uint8(plan.salt + q);
            PackedTicketSampleLib.Cursor memory cursor;
            while (i < count) {
                uint256 end = i + GasBounds.JACKPOT_TICKET_AWARD_CHUNK;
                if (end > count) end = count;
                if (!MineFlipGas.canRun(meter,
                    (end - i) * (GasBounds.JACKPOT_TICKET_DRAW_GAS_MAX + GasBounds.JACKPOT_TICKET_AWARD_GAS_MAX), GasBounds.JACKPOT_TAIL_GAS)) break;
                if (i == 0) _assertReadableTicketLevel(plan.sourceLvl);
                result.progressed = true;
                MineFlipGas.markProgress(meter);
                result.rewardBasis += end - i;
                for (; i < end; ++i) {
                    (uint32 winner, uint256 index) = _drawBucketEntry(
                        plan.sourceLvl, trait, len, effectiveLen, deity, seed, salt, i, cursor
                    );
                    if (winner != 0) {
                        if (uint32(plan.entriesEach) != 0) {
                            if (writeKey == 0) writeKey = plan.queueLvl > _mintCeiling()
                                ? _tqFarFutureKey(plan.queueLvl) : _tqWriteKey(plan.queueLvl);
                            _queueJackpotEntries(winner, plan.queueLvl, writeKey, uint32(plan.entriesEach));
                        }
                        emit JackpotTicketWin(winner, plan.queueLvl, trait, uint32(plan.entriesEach),
                            plan.sourceLvl, index, false);
                    }
                }
            }
            if (i < count) break;
            i = 0;
            ++q;
        }
        if (q != work.quadrant) work.quadrant = q;
        if (i != work.winner) work.winner = uint16(i);
    }

    /// @dev One award call keeps its queue route fixed; it has no external callbacks.
    function _queueJackpotEntries(uint32 id, uint24 targetLevel, uint24 key, uint32 entries) private {
        uint80 packed = _entryPacked(key, id);
        uint32 owed = uint32(packed >> 8);
        uint8 rem = uint8(packed);
        if (packed == 0) {
            packed = uint80(id) << OWNER_IDX_SHIFT;
            _tqAppend(key, id);
        }
        emit EntriesQueued(id, targetLevel, entries);
        owed = _addOwed(owed, entries, key & TICKET_FAR_FUTURE_BIT != 0);
        _setEntryOwed(key, id, (packed & OWNER_IDX_MASK) | (uint80(owed) << 8) | uint80(rem));
    }

    function _directTicketGroup(TicketWorkPlan calldata plan, uint8 q, uint256 start, uint256 n)
        private view returns (DirectTicketGroup memory group)
    {
        uint8 trait = plan.traits[q];
        uint256 len = plan.lens[q];
        uint32 deity = plan.deities[q];
        uint256 effectiveLen = len + _deityVirtualCount(trait, len, deity);
        uint256 seed = EntropyLib.hash3(RngTags.JACKPOT_QUADRANT, plan.entropy, q);
        PackedTicketSampleLib.Cursor memory cursor;
        for (uint256 j; j < n; ++j) {
            if (cursor.used == 0) {
                uint256 base = PackedTicketSampleLib.begin(cursor, effectiveLen,
                    EntropyLib.hash4(RngTags.BUCKET_SAMPLE, seed, uint8(plan.salt + q), start + j));
                if (base < len) cursor.word = _bucketWordAtUnchecked(plan.sourceLvl, trait, base);
            }
            (uint256 index, bool redrawn) = PackedTicketSampleLib.next(cursor, effectiveLen);
            uint256 ownerIdx;
            if (index >= len) {
                ownerIdx = deity;
                index = type(uint32).max;
            } else {
                uint256 word = redrawn ? _bucketWordAtUnchecked(plan.sourceLvl, trait, index) : cursor.word;
                ownerIdx = uint32(word >> ((index & 7) << 5));
            }
            uint256 position = group.count++;
            group.lanes[position >> 3] |= ownerIdx << (32 * (position & 7));
            group.indices[position >> 3] |= index << (32 * (position & 7));
        }
    }

    /// @dev Four packed writes per common quadrant, with cheap memory shuffles
    ///      between quadrants. Accumulate traits in original-player order and
    ///      emit each completed ticket once. No queue, per-quadrant owner lookup,
    ///      or per-quadrant checkpoint/event overhead.
    function _materializeJackpotRound(uint24 lvl, uint256[4] memory lanes, uint256 count, uint256 seed)
        internal
    {
        if (count == 0) return;
        uint256[4] memory mixed = [lanes[0], lanes[1], lanes[2], lanes[3]];
        uint256 order;
        for (uint256 j; j < count; ++j) order |= j << (8 * j);
        uint256[4] memory reveals;
        uint256 levelSlot = _traitBufferBase(lvl);
        uint256 live = _traitBitmap(lvl);
        for (uint256 q; q < 4; ++q) {
            if (q != 0) {
                uint256 entropy = EntropyLib.hash3(RngTags.TICKET_SHUFFLE, seed, q);
                if (count == 32) order = PackedTicketShuffle.shuffle(mixed, order, entropy);
                else {
                    // Shuffle only valid positions in a smaller final batch.
                    for (uint256 left = count; left > 1; --left) {
                        entropy = EntropyLib.hash3(RngTags.TICKET_SHUFFLE_STEP, entropy, left);
                        uint256 a = 8 * (left - 1);
                        uint256 b = 8 * (entropy % left);
                        uint256 diff = ((order >> a) ^ (order >> b)) & 0xff;
                        order ^= (diff << a) | (diff << b);
                    }
                    for (uint256 g; g < 4; ++g) mixed[g] = 0;
                    for (uint256 j; j < count; ++j) {
                        uint256 pos = uint8(order >> (8 * j));
                        mixed[j >> 3] |= uint256(uint32(lanes[pos >> 3] >> (32 * (pos & 7)))) << (32 * (j & 7));
                    }
                }
            }
            for (uint256 base; base < count; base += 8) {
                uint256 n = count - base;
                if (n > 8) n = 8;
                uint256 traits;
                (traits, live) = _directQuadrant(lvl, levelSlot, live, mixed[base >> 3], n,
                    EntropyLib.hash3(RngTags.TICKET_GROUP, seed, base / 8), q);
                for (uint256 j; j < n; ++j) {
                    uint256 pos = uint8(order >> (8 * (base + j)));
                    reveals[pos >> 3] |= uint256(uint32(traits >> (32 * j))) << (32 * (pos & 7));
                }
            }
        }
        emit JackpotTicketBatchTraits(lvl, uint8(count), lanes, reveals);
    }

    function _directQuadrant(uint24 lvl, uint256 levelSlot, uint256 live, uint256 lanes, uint256 count, uint256 seed, uint256 q)
        private returns (uint256 traits, uint256 nextLive)
    {
        (traits, nextLive) = _runQuadrant(levelSlot, lvl, live, seed, q, lanes, count);
        traits <<= 8 * q;
    }

    function runTicketWork_g1150(uint24 anchor, uint256 allowance) external returns (MineFlipGas.Result memory) {
        return _runTicketWork(anchor, allowance);
    }

    function _runTicketWork(uint24 anchor, uint256 allowance) private returns (MineFlipGas.Result memory result) {
        MineFlipGas.Meter memory meter = MineFlipGas.start(allowance);
        uint256 entropy = _lootboxWord(_rngReadBuffer());
        while (MineFlipGas.canRun(meter, SELECT_MAX, TAIL)) {
            (uint24 rk, bool foil, bool pending) = _selectProducer(anchor);
            if (!pending) {
                result.done = true;
                result.progressed = result.progressed || ticketCursor != 0 || ticketLevel != 0 || ticketSoloOffset != 0;
                ticketCursor = 0;
                ticketLevel = 0;
                ticketSoloOffset = 0;
                if (_lrRead(LR_MID_DAY_SHIFT, LR_MID_DAY_MASK) == MID_DAY_FUTURE_POOL) {
                    _lrWrite(LR_MID_DAY_SHIFT, LR_MID_DAY_MASK, 1);
                    result.progressed = true;
                    MineFlipGas.markProgress(meter);
                    // The isolated pool's word does not commit the ordinary write queue.
                    result.done = !rngLockedFlag && !_foilDrainPending();
                }
                break;
            }
            if (entropy == 0) break;
            if (foil) {
                if (!MineFlipGas.canRun(meter, FOIL_CALL_MAX, TAIL)) break;
                uint256 body = MineFlipGas.child(meter, TAIL + CALL_OVERHEAD);
                MineFlipGas.Result memory step = _ticketFoilWork(body);
                result.progressed = result.progressed || step.progressed;
                if (step.progressed) MineFlipGas.markProgress(meter);
                result.rewardBasis += step.rewardBasis;
                if (!step.progressed) break;
                continue;
            }
            uint24 lvl = rk & ~(TICKET_SLOT_BIT | TICKET_FAR_FUTURE_BIT);
            if (!_prepareTicketLevelAfterFoil(lvl)) revert E();
            (bool moved, bool done, uint256 emitted) = _drainQueue(rk, lvl, entropy, meter);
            result.progressed = result.progressed || moved;
            if (moved) MineFlipGas.markProgress(meter);
            result.rewardBasis += emitted;
            if (!done) break;
        }
        MineFlipGas.finish(meter);
    }

    /// @dev A started foil prerequisite has priority until its FIFO finishes.
    ///      The only allowed interruption is its exact parity-blocking old queue.
    ///      Readiness of a buffer prepared by the first pack cannot change priority.
    function _selectProducer(uint24 anchor) private view returns (uint24 rk, bool foil, bool pending) {
        bool terminal = anchor & TICKET_SLOT_BIT != 0;
        uint24 bareAnchor = anchor & ~TICKET_SLOT_BIT;
        if (_foilDrainPending() && foilGenerationDay != 0) return _foilProducer(terminal);
        if (!terminal && _lrRead(LR_MID_DAY_SHIFT, LR_MID_DAY_MASK) == MID_DAY_FUTURE_POOL) {
            rk = _tqFarFutureKey(earlyTicketLevel);
            if (_ticketQueueLength(rk) != 0) return _queueProducer(rk, terminal);
        } else {
            uint24 first = terminal || bareAnchor == 0 ? bareAnchor : bareAnchor - 1;
            uint24 last = terminal ? bareAnchor : _mintCeiling();
            for (uint24 lvl = first; lvl <= last; ++lvl) {
                rk = _tqReadKey(lvl);
                if (_ticketQueueLength(rk) != 0) return _queueProducer(rk, terminal);
            }
            if (!terminal && _frozenPoolDue()) {
                rk = _tqFarFutureKey(_mintCeiling());
                if (_ticketQueueLength(rk) != 0) return _queueProducer(rk, terminal);
            }
        }
        if (_foilDrainPending()) return _foilProducer(terminal);
        return (0, false, false);
    }

    function _queueProducer(uint24 rk, bool terminal) private view returns (uint24, bool, bool) {
        uint24 lvl = rk & ~(TICKET_SLOT_BIT | TICKET_FAR_FUTURE_BIT);
        uint24 old = _ticketBufferLevel(lvl);
        if (!terminal && old != 0 && old != lvl && _foilDrainPending()) return _foilProducer(false);
        return (rk, false, true);
    }

    function _foilProducer(bool terminal) private view returns (uint24, bool, bool) {
        uint256 cursor = foilCursor;
        if (cursor >= foilReadCount) return (0, false, false);
        uint256 slot = _foilSlot(_foilReadKey(), cursor);
        uint256 pack;
        assembly ("memory-safe") { pack := sload(slot) }
        uint24 lvl = uint24(pack >> 160);
        uint24 old = _ticketBufferLevel(lvl);
        if (!terminal && old != 0 && old < lvl) {
            uint24 readKey = _tqReadKey(old);
            if (_ticketQueueLength(readKey) != 0) return (readKey, false, true);
            uint24 futureKey = _tqFarFutureKey(old);
            if (_ticketQueueLength(futureKey) != 0) {
                // A future queue is consumable only if this request committed it. A pack's
                // level is at most level + 1, so `old` is below the mint ceiling and a
                // non-empty future queue here reverts.
                if (!_frozenPoolDue() || old != _mintCeiling()) revert E();
                return (futureKey, false, true);
            }
        }
        return (0, true, true);
    }

    struct QueueDrainWork {
        uint256 total;
        uint256 idx;
        uint8 shift;
        uint256 start;
    }

    function _drainQueue(uint24 rk, uint24 lvl, uint256 entropy, MineFlipGas.Meter memory meter)
        private returns (bool progressed, bool done, uint256 emitted)
    {
        QueueDrainWork memory c;
        uint24 marker = lvl | (rk & (TICKET_FAR_FUTURE_BIT | TICKET_SLOT_BIT));
        if (ticketLevel != marker) {
            // Terminal selection may intentionally abandon another level; never
            // reset a continuation of the same authenticated old read cohort.
            ticketLevel = marker;
            ticketCursor = 0;
            ticketSeats = 0;
            ticketSoloOffset = 0;
        }
        c.total = _ticketQueueLength(rk);
        c.idx = ticketCursor;
        c.shift = _snapShiftFor(lvl);
        if (ticketSeats != 0 || c.total - c.idx >= ROUND_MIN_SEATS) {
            (c.idx, progressed, emitted) = _roundPhase(rk, lvl, c.idx, c.total, entropy, c.shift, meter);
            if (c.idx != c.total || _seatCount(ticketSeats) >= ROUND_MIN_SEATS) {
                ticketCursor = uint32(c.idx);
                return (progressed, false, emitted);
            }
        }
        c.start = TicketEntropy.queueStart(rk, c.total, entropy);
        uint256[] storage queue = ticketQueue[_ticketQueueStorageKey(rk)];
        while (ticketSeats != 0 || c.idx < c.total) {
            uint256 seats = ticketSeats;
            uint256 qi = TicketEntropy.queueIndex(seats != 0 ? (seats & 0xffffffff) - 1 : c.idx, c.start, c.total);
            (bool moved, bool complete, uint256 count) = _solo(
                _tqPositionAt(queue, qi), rk, lvl, qi, entropy, c.shift, meter
            );
            if (!moved) break;
            progressed = true;
            MineFlipGas.markProgress(meter);
            emitted += count;
            if (complete) {
                if (seats != 0) ticketSeats = seats >> 32;
                else ++c.idx;
            }
        }
        done = c.idx == c.total && ticketSeats == 0;
        if (done) {
            _releaseTicketQueue(rk);
            ticketCursor = 0;
            ticketLevel = 0;
            ticketSoloOffset = 0;
        } else ticketCursor = uint32(c.idx);
    }

    function _seatCount(uint256 seats) private pure returns (uint256 n) {
        while (seats != 0) { ++n; seats >>= 32; }
    }

    struct SoloWork {
        uint80 packed;
        uint80 snapDone;
        uint32 owed;
        uint8 rem;
        uint256 stream;
        uint256 whole;
        bool finalTail;
        uint32 offset;
    }

    function _solo(uint32 ownerPos, uint24 rk, uint24 lvl, uint256 qi, uint256 entropy, uint8 shift,
        MineFlipGas.Meter memory meter) private returns (bool moved, bool complete, uint256 emitted)
    {
        SoloWork memory c;
        if (!MineFlipGas.canRun(meter, SOLO_BASE + ENTRY_MAX, TAIL)) return (false, false, 0);
        c.packed = _entryPacked(rk, ownerPos);
        c.snapDone = shift == 0 ? 0 : SNAP_DONE_BIT;

        (c.packed, c.owed, c.rem) = _readOwed(c.packed, c.snapDone, shift, rk, lvl, qi, ownerPos, entropy);
        c.stream = TicketEntropy.identity(rk, lvl, qi, ownerPos);
        {
        uint256 available = MineFlipGas.available(meter);
        // A low-gas miner may commit a shorter aligned prefix. Never consume
        // any of the reserve needed to write its complete continuation state.
        uint256 overhead = MineFlipGas.scale(meter, TAIL + SOLO_BASE + MineFlipGas.CHECK_RESERVE);
        uint256 entryGas = MineFlipGas.scale(meter, ENTRY_MAX);
        uint256 maxCount = available > overhead ? (available - overhead) / entryGas : 0;
        // Sixteen aligned entries, or the indivisible last group plus its fraction.
        // An obsolete estimate may reduce throughput but cannot refuse this unit.
        if (meter.mustProgress) {
            uint256 minimum = c.owed <= 16 ? uint256(c.owed) + (c.rem == 0 ? 0 : 1) : 16;
            if (maxCount < minimum) maxCount = minimum;
        }
        // Larger supplied gas resumes more aligned runs, never one larger chunk.
        if (maxCount > SOLO_MAX_ENTRIES) maxCount = SOLO_MAX_ENTRIES;
        c.whole = c.owed;
        c.finalTail = c.whole + (c.rem == 0 ? 0 : 1) <= maxCount;
        if (!c.finalTail) {
            c.whole = maxCount < c.whole ? maxCount : c.whole;
            c.whole &= ~uint256(15);
            if (c.whole == c.owed && c.rem != 0) c.whole = c.whole >= 16 ? c.whole - 16 : 0;
            if (c.whole == 0) return (false, false, 0);
        }
        }
        // Reserve the possible fractional occurrence before examining its result.
        uint256 maximum = c.whole + (c.finalTail && c.rem != 0 ? 1 : 0);
        if (!MineFlipGas.canRun(meter, SOLO_BASE + maximum * ENTRY_MAX, TAIL)) return (false, false, 0);
        emitted = c.whole;
        if (c.finalTail && c.rem != 0 && TicketEntropy.remainder(c.stream, entropy, c.rem)) ++emitted;
        c.offset = ticketSoloOffset;
        if (emitted != 0) {
            bool goldSixTaken = _goldSixTaken(lvl);
            uint256 replayFlag = goldSixTaken ? TicketEntropy.GOLD_SIX_TAKEN : 0;
            // The generator retains no memory references and makes no external calls.
            // Reclaim its hash preimages after the complete storage flush.
            uint256 free;
            assembly ("memory-safe") { free := mload(0x40) }
            _generateTraitRun(c.stream, c.offset, uint32(emitted), entropy, ownerPos, goldSixTaken);
            assembly ("memory-safe") { mstore(0x40, free) }
            emit TraitsGenerated(ownerPos, c.stream | uint256(c.offset) | replayFlag, uint32(emitted));
        }
        complete = c.finalTail;
        if (complete) {
            _setEntryOwed(rk, ownerPos, 0);
            ticketSoloOffset = 0;
        } else {
            uint80 remaining = (uint80(c.owed - uint32(c.whole)) << 8) | uint80(c.rem) | c.snapDone | (c.packed & OWNER_IDX_MASK);
            _setEntryOwed(rk, ownerPos, remaining);
            ticketSoloOffset = uint32(uint256(c.offset) + c.whole);
        }
        MineFlipGas.markProgress(meter);
        return (true, complete, emitted);
    }

    /// @dev The one read of an entry's owed balance for both drain paths: snap it once, then
    ///      resolve a far-future fraction to a whole entry so no far-future remainder survives.
    function _readOwed(uint80 packed, uint80 snapDone, uint8 shift, uint24 rk, uint24 lvl,
        uint256 qi, uint32 walletId, uint256 entropy) private pure returns (uint80, uint32 owed, uint8 rem)
    {
        if (snapDone != 0 && packed != 0 && packed & SNAP_DONE_BIT == 0) packed = _snapOwedPacked(packed, shift);
        owed = uint32(packed >> 8);
        rem = uint8(packed);
        if (rk & TICKET_FAR_FUTURE_BIT != 0 && rem != 0) {
            if (TicketEntropy.remainder(TicketEntropy.identity(rk, lvl, qi, walletId), entropy, rem)) ++owed;
            rem = 0;
        }
        return (packed, owed, rem);
    }

    function _ticketFoilWork(uint256 body) internal virtual returns (MineFlipGas.Result memory) {
        (bool ok, bytes memory data) = ContractAddresses.GAME_TICKET_MODULE.delegatecall(
            abi.encodeWithSelector(IDegenerusGameFoilWorkerModule.runFoilWork.selector, body)
        );
        if (!ok) _revertTicket(data);
        return abi.decode(data, (MineFlipGas.Result));
    }

    function _revertTicket(bytes memory data) private pure {
        if (data.length == 0) revert MineFlipGas.InsufficientExecutionGas();
        assembly ("memory-safe") { revert(add(data, 32), mload(data)) }
    }

    /// @dev Seats of the round drain, kept in queue order so a vacated seat is refilled by
    ///      the next entry and the seated set is always the first unexhausted entries from
    ///      the cursor — the property a budget-split resume rebuilds from storage alone.
    ///      The four seat words carry one uint32 lane per seat, seat j in bits 32j..32j+31;
    ///      lanes past `seated` are zero.
    struct RoundSeats {
        uint80 snapDone;
        uint32 round;
        uint256 queueIdx;
        uint256 owed;
        uint256 rem;
        uint256 owners;
        uint256 seated;
        uint256 cur;
        // Traits whose buckets already belong to this level; this call's appends keep it current.
        uint256 live;
        uint24 lvl;
        uint24 rk;
        // Queue lanes are read-only during the call; adjacent seats share this cached word.
        uint256 queueBase;
        uint256 queueWordIndex;
        uint256 queueWord;
        uint256 queueStart;
        uint256 queueTotal;
    }

    /// @dev The value 1 in each of the eight uint32 lanes.
    uint256 private constant LANE_ONES = 0x0000000100000001000000010000000100000001000000010000000100000001;

    uint64 private constant TICKET_LCG_MULT = 6364136223846793005;

    /// @dev The value 1, and the high bit, in each of a word's 32 bytes.
    uint256 private constant BYTE_ONES = 0x0101010101010101010101010101010101010101010101010101010101010101;
    uint256 private constant BYTE_HIGH = 0x8080808080808080808080808080808080808080808080808080808080808080;

    /// @dev Per-entry trait generation in the Game's storage context, called by the ticket worker.
    ///      The entry's immutable stream identity seeds each aligned group of sixteen. The caller
    ///      reserves generation plus the complete bucket flush, prepares the full level and
    ///      validates ownerIdx. A run is at most 32 entries (TICKET_SOLO_MAX_ENTRIES), so its
    ///      traits fit one word. This writer makes no external calls.
    function _generateTraitRun(
        uint256 baseKey,
        uint32 startIndex,
        uint32 count,
        uint256 entropyWord,
        uint256 ownerIdx,
        bool goldSixTaken
    ) private {
        unchecked {
            if (startIndex & 15 != 0) revert E();
            if (uint256(startIndex) + count > uint256(type(uint32).max) + 1) revert E();
            uint256 traits = _rollTraits(baseKey, startIndex, count, entropyWord, goldSixTaken);

            // One append per distinct trait, in first-occurrence order. `pending` holds the high
            // bit of every entry's byte that no append has covered yet.
            uint24 lvl = uint24(baseKey >> 224);
            uint256 levelSlot = _traitBufferBase(lvl);
            uint256 live = _traitBitmap(lvl);
            uint256 pending = BYTE_HIGH & (type(uint256).max >> (256 - 8 * uint256(count)));
            for (uint256 shift; pending != 0; shift += 8) {
                if ((pending >> shift) & 0x80 == 0) continue;
                uint256 traitId = uint8(traits >> shift);
                // A byte of `diff` is zero where the entry has this trait; adding 0x7f to its low
                // seven bits sets the high bit of every other byte and carries into no neighbor.
                uint256 diff = traits ^ (traitId * BYTE_ONES);
                uint256 same = pending & ~(((diff & ~BYTE_HIGH) + ~BYTE_HIGH) | diff);
                pending ^= same;
                uint256 occurrences = ((same >> 7) * BYTE_ONES) >> 248;
                if (occurrences <= 8 && (live >> traitId) & 1 != 0) {
                    _bucketAppendLive(levelSlot, traitId, ownerIdx * (LANE_ONES >> (256 - 32 * occurrences)), occurrences);
                } else {
                    _bucketAppendRun(levelSlot, uint8(traitId), ownerIdx, occurrences, lvl);
                }
            }
        }
    }

    /// @dev Roll up to 32 entries from an aligned start: entry j's trait in byte j, low first.
    function _rollTraits(uint256 baseKey, uint256 startIndex, uint256 count, uint256 entropyWord, bool goldSixTaken)
        private pure returns (uint256 traits)
    {
        unchecked {
            // Mask the wallet ID out of baseKey: the tag, committed word, wallet-free batch key
            // and group index fix the traits, whichever wallet receives the tickets.
            uint256 stream = baseKey & ~(uint256(type(uint32).max) << TicketEntropy.ID_SHIFT);
            uint256 j;
            while (j < count) {
                // The generator is modulo 2^64: only the low 64 bits of s are ever read.
                uint256 s = uint256(EntropyLib.hash4(RngTags.TICKET_TRAITS, entropyWord, stream, (startIndex + j) >> 4)) | 1;
                s *= TICKET_LCG_MULT;
                uint256 stop = j + 16;
                if (stop > count) stop = count;
                for (; j < stop; ++j) {
                    s = s * TICKET_LCG_MULT + 1; // LCG step
                    // Weighted color and uniform symbol; the quadrant is the entry's index mod 4.
                    uint256 traitId = DegenerusTraitUtils.traitFromWord(uint64(s)) | ((j & 3) << 6);
                    if (traitId == GoldSixLib.TRAIT) {
                        if (goldSixTaken) traitId = GoldSixLib.replacement(uint64(s));
                        else goldSixTaken = true;
                    }
                    traits |= traitId << (8 * j);
                }
            }
        }
    }

    function _roundPhase(uint24 rk, uint24 lvl, uint256 idx, uint256 total, uint256 entropy, uint8 shift,
        MineFlipGas.Meter memory meter) private returns (uint256 nextIdx, bool progressed, uint256 emitted)
    {
        if (ticketSoloOffset != 0) return (idx, false, 0);
        if (!MineFlipGas.canRun(meter, RELOAD_MAX, TAIL)) return (idx, false, 0);
        uint256[] storage queue = ticketQueue[_ticketQueueStorageKey(rk)];
        RoundSeats memory st;
        st.lvl = lvl;
        st.rk = rk;
        st.cur = idx;
        st.queueStart = TicketEntropy.queueStart(rk, total, entropy);
        st.queueTotal = total;
        uint256 queueBase;
        assembly ("memory-safe") {
            mstore(0, queue.slot)
            queueBase := keccak256(0, 32)
        }
        st.queueBase = queueBase;
        st.queueWordIndex = type(uint256).max;
        st.snapDone = shift == 0 ? 0 : SNAP_DONE_BIT;
        st.live = _traitBitmap(lvl);
        uint256 levelSlot = _traitBufferBase(lvl);
        st.round = ticketRound;
        uint256 seats = ticketSeats;
        while (seats != 0) {
            _seatEntry(st, (seats & 0xffffffff) - 1, lvl, entropy, st.snapDone, shift);
            seats >>= 32;
        }
        while (true) {
            while (st.seated < ROUND_SEATS && st.cur < total) {
                if (!MineFlipGas.canRun(meter, SEAT_MAX, TAIL)) break;
                _seatEntry(st, st.cur, lvl, entropy, st.snapDone, shift);
                ++st.cur;
                progressed = true;
                MineFlipGas.markProgress(meter);
            }
            // Complete canonical selection before rolling. A partial fill must
            // neither roll with four seats nor fall through to later solo owners.
            if (st.cur < total && st.seated < ROUND_SEATS) break;
            if (st.seated < ROUND_MIN_SEATS || !MineFlipGas.canRun(meter, ROUND_MAX, TAIL)) break;
            emitted += _runRound(st, lvl, levelSlot, st.round, entropy);
            unchecked { ++st.round; }
            progressed = true;
            MineFlipGas.markProgress(meter);
        }
        if (ticketRound != st.round) ticketRound = st.round;
        uint256 word;
        for (uint256 j; j < st.seated; ++j) {
            uint256 lane = 32 * j;
            uint32 owner = uint32(st.owners >> lane);
            _setEntryOwed(rk, owner, (uint80(owner) << uint80(OWNER_IDX_SHIFT)) |
                (uint80(uint32(st.owed >> lane)) << 8) | uint80(uint8(st.rem >> lane)) | st.snapDone);
            word |= (uint256(uint32(st.queueIdx >> lane)) + 1) << lane;
        }
        if (word != ticketSeats) ticketSeats = word;
        return (st.cur, progressed, emitted);
    }

    /// @dev Seat queue entry `qi` if it still owes anything. Zero-owed entries resolve their
    ///      remainder roll here (skipped or seated with one entry) exactly as the per-entry
    ///      path does; a fully drained entry is skipped without a write.
    function _seatEntry(
        RoundSeats memory st,
        uint256 qi,
        uint24 lvl,
        uint256 entropy,
        uint80 snapDone,
        uint8 shift
    ) private {
        uint256 physical = TicketEntropy.queueIndex(qi, st.queueStart, st.queueTotal);
        uint256 wordIndex = physical >> 3;
        if (wordIndex != st.queueWordIndex) {
            uint256 queueBase = st.queueBase;
            uint256 lanes;
            assembly ("memory-safe") { lanes := sload(add(queueBase, wordIndex)) }
            st.queueWord = lanes;
            st.queueWordIndex = wordIndex;
        }
        uint32 ownerPos = uint32(st.queueWord >> ((physical & 7) << 5));
        uint80 packed = _entryPacked(st.rk, ownerPos);
        uint32 owed;
        uint8 rem;
        (packed, owed, rem) = _readOwed(packed, snapDone, shift, st.rk, lvl, physical, ownerPos, entropy);
        if (owed == 0) {
            bool win = rem != 0 && TicketEntropy.remainder(
                TicketEntropy.identity(st.rk, lvl, physical, ownerPos), entropy, rem
            );
            if (!win) {
                if (packed != 0) _setEntryOwed(st.rk, ownerPos, 0);
                return;
            }
            owed = 1;
            rem = 0;
            _setEntryOwed(st.rk, ownerPos, (packed & OWNER_IDX_MASK) | snapDone | (uint80(1) << 8));
        }
        uint256 lane = 32 * st.seated;
        st.queueIdx |= uint256(uint32(qi)) << lane;
        st.owed |= uint256(owed) << lane;
        st.rem |= uint256(rem) << lane;
        st.owners |= uint256(ownerPos) << lane;
        ++st.seated;
    }

    /// @dev One quadrant for `n` packed owner lanes: roll its trait off the seed slice, write one
    ///      lane word (or `n` single lanes across the symbols for a rare color), returning each
    ///      owner's trait in the low byte of its lane and the updated live-trait bitmap.
    function _runQuadrant(
        uint256 levelSlot,
        uint24 lvl,
        uint256 live,
        uint256 seed,
        uint256 q,
        uint256 lanes,
        uint256 n
    ) private returns (uint256 traits, uint256 nextLive) {
        unchecked {
            uint64 slice = uint64(seed >> (64 * q));
            uint256 base = DegenerusTraitUtils.traitFromWord(slice) | (q << 6);
            if (((base >> 3) & 7) < ROUND_SPLIT_COLOR) {
                if (n != 0) live = _appendTrait(levelSlot, lvl, live, base, lanes, n);
                return (base * (LANE_ONES >> (256 - 32 * n)), live);
            }
            // Bits 40..42 of the slice are unused by traitFromWord: the split rotation.
            uint256 rot = (slice >> 40) & 7;
            for (uint256 k; k < n; ++k) {
                uint256 trait = (base & 0xF8) | ((k + rot) & 7);
                // Seated entries flush immediately: query the cap only for an
                // actual gold-six candidate, with no eager read on common rounds.
                if (trait == GoldSixLib.TRAIT && _goldSixTaken(lvl)) {
                    trait = GoldSixLib.replacement(seed);
                }
                live = _appendTrait(levelSlot, lvl, live, trait, uint32(lanes >> (32 * k)), 1);
                traits |= trait << (32 * k);
            }
            return (traits, live);
        }
    }

    /// @dev Append up to eight owner lanes. A trait's first append at this level claims its bucket
    ///      through the bitmap; later ones know the header is current.
    function _appendTrait(uint256 levelSlot, uint24 lvl, uint256 live, uint256 trait, uint256 lanes, uint256 n)
        private returns (uint256)
    {
        if ((live >> trait) & 1 != 0) {
            _bucketAppendLive(levelSlot, trait, lanes, n);
            return live;
        }
        _bucketAppendLanes(levelSlot, uint8(trait), lanes, n, lvl);
        return live | (uint256(1) << trait);
    }

    /// @dev Bit 31 of every nonzero uint32 lane; no lane carries into its neighbor.
    function _nonzeroLanes(uint256 lanes) private pure returns (uint256) {
        unchecked {
            uint256 low = LANE_ONES * 0x7fffffff;
            return (((lanes & low) + low) | lanes) & (LANE_ONES << 31);
        }
    }

    /// @dev One round: roll, write the four quadrant words, emit, consume, compact.
    ///      Returns the entries created: min(owed, 4) of every seat.
    function _runRound(
        RoundSeats memory st,
        uint24 lvl,
        uint256 levelSlot,
        uint32 round,
        uint256 entropy
    ) private returns (uint256 entries) {
        unchecked {
            uint256 seed = uint256(EntropyLib.hash4(RngTags.TICKET_ROUND, entropy, lvl, round));
            uint256 seated = st.seated;
            uint256 ones = LANE_ONES >> (256 - 32 * seated);
            uint256 owed = st.owed;
            // Every seat owes at least a whole ticket: no owed lane is below four.
            bool whole = _nonzeroLanes(owed & (LANE_ONES * 0xfffffffc)) == ones << 31;
            uint256 traits;
            uint256 mask;
            if (whole) {
                uint256 owners = st.owners;
                uint256 live = st.live;
                for (uint256 q; q < 4; ++q) {
                    uint256 quadrant;
                    (quadrant, live) = _runQuadrant(levelSlot, lvl, live, seed, q, owners, seated);
                    traits |= quadrant << (8 * q);
                }
                st.live = live;
                entries = 4 * seated;
                mask = (uint256(1) << entries) - 1;
            } else {
                (traits, mask, entries) = _runPartialRound(st, lvl, levelSlot, seed);
            }

            _emitEntryTraits(st, lvl, traits, mask, 0);
            if (seated > 4) _emitEntryTraits(st, lvl, traits >> 128, mask >> 16, 4);

            // Consume one ticket per seat. No lane borrows: each holds at least four.
            if (whole) {
                uint256 left = owed - (ones << 2);
                if (_nonzeroLanes(left) == ones << 31) {
                    st.owed = left;
                    return entries;
                }
            }
            _leaveSeats(st, lvl, entropy);
        }
    }

    /// @dev The quadrants of a round in which some seat owes fewer than four entries: quadrant q
    ///      takes only the seats owing more than q, in seat order.
    function _runPartialRound(RoundSeats memory st, uint24 lvl, uint256 levelSlot, uint256 seed)
        private returns (uint256 traits, uint256 mask, uint256 entries)
    {
        unchecked {
            uint256 seated = st.seated;
            uint256 owed = st.owed;
            uint256 owners = st.owners;
            for (uint256 q; q < 4; ++q) {
                uint256 lanes;
                uint256 n;
                for (uint256 j; j < seated; ++j) {
                    if (uint32(owed >> (32 * j)) > q) lanes |= uint256(uint32(owners >> (32 * j))) << (32 * n++);
                }
                uint256 quadrant;
                (quadrant, st.live) = _runQuadrant(levelSlot, lvl, st.live, seed, q, lanes, n);
                entries += n;
                for (uint256 j; j < seated; ++j) {
                    if (uint32(owed >> (32 * j)) > q) {
                        traits |= uint256(uint8(quadrant)) << (32 * j + 8 * q);
                        mask |= uint256(1) << (4 * j + q);
                        quadrant >>= 32;
                    }
                }
            }
        }
    }

    /// @dev Consume one ticket per seat; exhausted seats roll their remainder, then leave.
    function _leaveSeats(RoundSeats memory st, uint24 lvl, uint256 entropy) private {
        unchecked {
            uint256 end = 32 * st.seated;
            uint256 owedLanes = st.owed;
            uint256 remLanes = st.rem;
            uint256 ownerLanes = st.owners;
            uint256 queueLanes = st.queueIdx;
            st.owed = 0;
            st.rem = 0;
            st.owners = 0;
            st.queueIdx = 0;
            uint256 k;
            for (uint256 j; j < end; j += 32) {
                uint32 owed = uint32(owedLanes >> j);
                uint8 rem = uint8(remLanes >> j);
                uint32 owner = uint32(ownerLanes >> j);
                owed -= owed > 4 ? 4 : owed;
                if (owed == 0) {
                    if (rem != 0) {
                        uint256 stream = TicketEntropy.identity(st.rk, lvl,
                            TicketEntropy.queueIndex(uint32(queueLanes >> j), st.queueStart, st.queueTotal), owner);
                        if (TicketEntropy.remainder(stream, entropy, rem)) owed = 1;
                        rem = 0;
                    }
                    if (owed == 0) {
                        _setEntryOwed(st.rk, owner, 0);
                        continue;
                    }
                }
                st.owed |= uint256(owed) << k;
                st.rem |= uint256(rem) << k;
                st.owners |= uint256(owner) << k;
                st.queueIdx |= uint256(uint32(queueLanes >> j)) << k;
                k += 32;
            }
            st.seated = k / 32;
        }
    }

    /// @dev One ABI word carries sixteen trait bytes plus their sixteen presence bits.
    ///      Unused trailing seats have zero topics.
    function _emitEntryTraits(
        RoundSeats memory st,
        uint24 lvl,
        uint256 traits,
        uint256 mask,
        uint256 offset
    ) private {
        unchecked {
            uint256 prefix = uint256(lvl) << 160;
            uint256 seated = st.seated;
            uint256 owners = st.owners >> (32 * offset);
            uint256 p0 = prefix | uint32(owners);
            uint256 p1 = offset + 1 < seated ? prefix | uint32(owners >> 32) : 0;
            uint256 p2 = offset + 2 < seated ? prefix | uint32(owners >> 64) : 0;
            uint256 p3 = offset + 3 < seated ? prefix | uint32(owners >> 96) : 0;
            emit EntryTraitsRevealed(p0, p1, p2, p3, uint144(uint128(traits)) | (uint144(uint16(mask)) << 128));
        }
    }
}
