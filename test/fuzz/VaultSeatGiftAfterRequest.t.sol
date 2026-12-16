// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {LogicalDaysFixture} from "./helpers/LogicalDaysFixture.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {CrapsBattleStorage} from "../../contracts/storage/CrapsBattleStorage.sol";

/// @title VaultSeatGiftAfterRequest -- a FLIP gift to the Vault between a daily request and its apply.
/// @notice The Vault sits on a day's Craps lane when it holds a banked pass or can burn the day's
///         bill from its mint allowance, and a FLIP transfer to the Vault adds to that allowance.
///         Day D's request is out and its word W0 delivered but not applied. From one snapshot,
///         world A sends the Vault nothing, so it sits out of day D, and world B sends it exactly
///         the day's bill with a typed `FLIP.transfer`, so the apply seats it. World C sends the same
///         gift BEFORE day D's request. Every crank call is recorded with the request ids around
///         it, the session word it starts on and the write buffer it ends on. Every later request
///         is answered with a word that names its id, so each word maps back to its request.
///         The test proves:
///         1. Every record of every crank call that runs on W0 is the same in A and B, in order,
///            apart from the Vault's own entry in the seat call: its slip and allowance burn in B,
///            and in A the failed funding attempt's Coinflip claim-state and WWXRP consolation
///            logs, which the recorder keeps from the reverted burn. The Vault's balances right
///            after the seat call are equal in A and B. The only mask anywhere is MinerWork's
///            `executionGas`, the gas a crank call burned.
///         2. Every record that differs between A and B is a Craps record of day D; or a balance
///            or score record whose data words are amounts (an allowlist by emitter and event; any
///            other word must match), a Craps pot funding record or a later day's opening (same
///            terms, its quoted boost budgets aside) with a same-account (same-pot, same-day),
///            same-event counterpart in the matching call of the other world (the same request
///            count and session word before it, at the same position among such calls); or a
///            balance log of an account that a day-D Craps payout in the same call names. Each one
///            is emitted by a call that runs on a word
///            whose request was sent after the call that fixed the Vault's seat. When that request
///            is sent in the seat call itself, a window armed after the seat record whose buffer
///            has swapped by the end of the call shows that the request came later. Each of day D's
///            windows is armed after the seat and finalized on the word of the first request sent
///            after its arming. Day D's jackpot round locks after the seat and draws on a later
///            daily word.
///         3. World C, whose seat did not come from a post-request gift, logs exactly world B's
///            records and calls: day D's results depend on the field, not on when it was joined.
contract VaultSeatGiftAfterRequest is LogicalDaysFixture {
    uint32 internal constant VAULT_ID = 1;
    uint8 internal constant MODE_NONE = 0;
    uint8 internal constant MODE_GIFT = 1;
    uint8 internal constant MODE_PRE_GIFT = 2;
    uint256 internal constant MAX_RECS = 8000;
    uint256 internal constant MAX_CALLS = 4000;
    uint256 internal constant NONE = type(uint256).max;
    uint256 internal constant MAX_DAYS = 12;

    bytes32 private constant CLAIM_STATE_SIG = keccak256("CoinflipClaimState(uint32,uint128,uint128,uint24)");
    bytes32 private constant ALLOWANCE_SPENT_SIG = keccak256("VaultAllowanceSpent(address,uint256)");
    bytes32 private constant COIN_STAKE_SIG = keccak256("CoinflipStakeUpdated(uint32,uint24,uint256,uint256)");
    bytes32 private constant COMPS_ACCRUED_SIG = keccak256("CrapsCompsAccrued(uint256,uint256)");
    bytes32 private constant ADVANCE_SIG = keccak256("Advance(uint8,uint24)");
    bytes32 private constant MINER_WORK_SIG = keccak256("MinerWork(address,uint8,uint256,uint256)");
    bytes32 private constant BAF_FLIP_SIG = keccak256("BafFlipRecorded(uint32,uint24,uint256,uint256)");
    bytes32 private constant PRIZE_CREDITED_SIG = keccak256("PrizeCredited(uint32,uint256,uint256)");

    address internal gifter = address(0x61F7E4);
    address[3] internal seated;
    uint256 internal pendingWord = uint256(keccak256("vault-seat-gift-day"));

    struct Rec {
        bytes32 digest;
        bytes32 key;
        address emitter;
        bytes32 topic0;
        bytes32 topic1;
        bytes32 topic2;
        bytes32 topic3;
        bytes data;
        bool entry;
        uint256 call;
    }

    struct Call {
        uint256 reqBefore;
        uint256 reqAfter;
        uint256 wordBefore;
        uint256 writeBufAfter;
        uint256 first;
        uint256 end;
    }

    struct World {
        Rec[] recs;
        uint256 n;
        Call[] calls;
        uint256 nCalls;
        uint256 pendingId;
        uint256 seatCall;
        uint256 seatNumber;
        uint256 seatNumberEnd;
        uint256 allowanceAfterSeat;
        uint256 firstNewWordCall;
        uint256 entryRecs;
        uint256 wwxrpVaultAfterSeat;
        uint256 flipVaultAfterSeat;
        uint256 minerWorkMasked;
    }

    // ---------------------------------------------------------------------------------------
    // Words and requests
    // ---------------------------------------------------------------------------------------

    /// @dev Every request after the pending one is answered with a word that names its id.
    function _wordFor(uint256 pendingId, uint256 id) internal view returns (uint256) {
        return id == pendingId ? pendingWord : uint256(keccak256(abi.encode("vault-seat-request", id)));
    }

    /// @dev The request whose answer is `word`, or zero.
    function _idOfWord(World memory w, uint256 word) internal view returns (uint256) {
        if (word == pendingWord) return w.pendingId;
        for (uint256 id = w.pendingId + 1; id < w.pendingId + 400; ++id) {
            if (_wordFor(w.pendingId, id) == word) return id;
        }
        return 0;
    }

    /// @dev The request whose daily word the jackpot battle's draw word is derived from
    ///      (`hash2(FUTURE_BATTLE, word)`, tag 66), or zero.
    function _idOfBattleWord(World memory w, uint256 drawWord) internal view returns (uint256) {
        for (uint256 id = w.pendingId; id < w.pendingId + 400; ++id) {
            if (uint256(keccak256(abi.encode(uint256(66), _wordFor(w.pendingId, id)))) == drawWord) return id;
        }
        return 0;
    }

    /// @dev The last record of the seat call that belongs to the Vault's entry (its slip in a
    ///      seated world, the failed attempt's logs otherwise): the point the seat is decided.
    function _seatRec(World memory w) internal pure returns (uint256 last) {
        last = NONE;
        Call memory c = w.calls[w.seatCall];
        for (uint256 i = c.first; i < c.end; ++i) if (w.recs[i].entry) last = i;
        require(last != NONE, "no entry record in the seat call");
    }

    /// @dev True when request `id` was sent after the Vault's seat was decided. A request sent in
    ///      a later call is. One sent in the seat call itself is placed by a buffer witness: a
    ///      `CrapsBonusArmed` record after the seat record whose buffer index is no longer the write
    ///      buffer when the call ends. The arming took the write buffer of its moment, only a fresh
    ///      request swaps it, and a call sends at most one, so that request came after the arming.
    function _sentAfterSeat(World memory w, uint256 id) internal view returns (bool) {
        uint256 issued = _issueCall(w, id);
        if (issued == NONE || issued < w.seatCall) return false;
        if (issued > w.seatCall) return true;
        Call memory c = w.calls[issued];
        for (uint256 i = _seatRec(w) + 1; i < c.end; ++i) {
            if (w.recs[i].emitter != address(crapsBattle)) continue;
            if (w.recs[i].topic0 != CrapsBattleStorage.CrapsBonusArmed.selector) continue;
            if (uint256(w.recs[i].topic3) == c.writeBufAfter) continue;
            return true;
        }
        return false;
    }

    /// @dev The call that sent request `id`, or NONE.
    function _issueCall(World memory w, uint256 id) internal pure returns (uint256) {
        for (uint256 i; i < w.nCalls; ++i) {
            if (w.calls[i].reqBefore < id && w.calls[i].reqAfter >= id) return i;
        }
        return NONE;
    }

    // ---------------------------------------------------------------------------------------
    // The crank driver
    // ---------------------------------------------------------------------------------------

    function _isEntry(Vm.Log memory l, uint24 day, bool seatCall) internal view returns (bool) {
        if (l.topics.length < 2) return false;
        bytes32 t0 = l.topics[0];
        if (l.emitter == address(crapsBattle) && t0 == CrapsBattleStorage.CrapsSlipPlaced.selector) {
            if (uint32(uint256(l.topics[1])) != VAULT_ID) return false;
            uint256 bet = abi.decode(l.data, (uint256));
            return uint24((((bet >> 32) & ((uint256(1) << 128) - 1)) >> 64) >> 3) == day;
        }
        if (!seatCall) return false;
        // The seat's bill: the Vault's allowance burn, and in world A the failed attempt's
        // Coinflip claim walk (its claim-state log and the WWXRP consolation it credits), kept
        // by the recorder although the attempt reverted (`_probeFailedFunding` shows it).
        if (l.emitter == address(coin) && t0 == ALLOWANCE_SPENT_SIG) {
            return address(uint160(uint256(l.topics[1]))) == address(vault);
        }
        if (l.emitter == ContractAddresses.COINFLIP && t0 == CLAIM_STATE_SIG) {
            return uint32(uint256(l.topics[1])) == VAULT_ID;
        }
        if (l.emitter == ContractAddresses.WWXRP && t0 == PRIZE_CREDITED_SIG) {
            return uint32(uint256(l.topics[1])) == VAULT_ID;
        }
        return false;
    }

    function _crank(World memory w, uint24 day, bool seatPhase) internal {
        uint256 last = mockVRF.lastRequestId();
        if (last != 0) {
            (,, bool delivered) = mockVRF.pendingRequests(last);
            if (!delivered) mockVRF.fulfillRandomWords(last, _wordFor(w.pendingId, last));
        }
        require(w.nCalls < MAX_CALLS, "call buffer");
        Call memory c = w.calls[w.nCalls];
        c.reqBefore = mockVRF.lastRequestId();
        c.wordBefore = uint256(vm.load(address(game), bytes32(uint256(3))));
        c.first = w.n;
        vm.recordLogs();
        game.mineRun(0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        c.reqAfter = mockVRF.lastRequestId();
        c.writeBufAfter = (uint256(vm.load(address(game), bytes32(0))) >> 252) & 1;
        assertLe(c.reqAfter, c.reqBefore + 1, "at most one request per crank call");
        bool seatCall = seatPhase && crapsBattle.dailyWordAt(day) != 0;
        for (uint256 j; j < logs.length; ++j) {
            if (logs[j].topics.length == 0) continue;
            require(w.n < MAX_RECS, "record buffer");
            Vm.Log memory l = logs[j];
            Rec memory r = w.recs[w.n++];
            // The one mask: MinerWork's executionGas, the gas the miner's call burned (an amount
            // the twin-amount ruling names: it moves with the work a call does, never with a word).
            bytes memory hashed = l.data;
            if (l.topics[0] == MINER_WORK_SIG && l.emitter == address(game)) {
                (uint8 first,, uint256 reward) = abi.decode(l.data, (uint8, uint256, uint256));
                hashed = abi.encode(first, uint256(0), reward);
                ++w.minerWorkMasked;
            }
            r.digest = keccak256(abi.encode(l.emitter, l.topics, hashed));
            r.key = keccak256(abi.encode(l.emitter, l.topics));
            r.emitter = l.emitter;
            r.topic0 = l.topics[0];
            if (l.topics.length > 1) r.topic1 = l.topics[1];
            if (l.topics.length > 2) r.topic2 = l.topics[2];
            if (l.topics.length > 3) r.topic3 = l.topics[3];
            r.data = l.data;
            r.entry = _isEntry(l, day, seatCall);
            r.call = w.nCalls;
            if (r.entry) ++w.entryRecs;
        }
        c.end = w.n;
        if (w.firstNewWordCall == NONE && c.wordBefore != pendingWord) w.firstNewWordCall = w.nCalls;
        ++w.nCalls;
    }

    function _finish(World memory w, uint24 day) internal {
        uint24 requested = game.currentDayView_g542950();
        for (uint256 i; i < 500; ++i) {
            (bool complete,,) = game.dailySessionState();
            if (complete || game.currentDayView_g542950() > requested) return;
            _crank(w, day, false);
        }
        revert("daily certificate not reached");
    }

    function _drive(World memory w, uint24 day) internal {
        w.recs = new Rec[](MAX_RECS);
        w.calls = new Call[](MAX_CALLS);
        w.firstNewWordCall = NONE;
        w.seatCall = NONE;
        w.pendingId = mockVRF.lastRequestId();
        assertEq(uint256(vm.load(address(game), bytes32(uint256(3)))), pendingWord, "the pending word is delivered");
        // The apply: the call in which day D's word lands is the call that opens the day and
        // seats (or skips) the Vault.
        for (uint256 i; i < 500 && w.seatCall == NONE; ++i) {
            _crank(w, day, true);
            if (crapsBattle.dailyWordAt(day) != 0) w.seatCall = w.nCalls - 1;
        }
        assertTrue(w.seatCall != NONE, "day D's word was applied");
        w.seatNumber = crapsBattle.daySeatNumberOf(day, address(vault));
        w.allowanceAfterSeat = coin.vaultMintAllowance();
        w.wwxrpVaultAfterSeat = wwxrp.claimable(VAULT_ID);
        w.flipVaultAfterSeat = coin.balanceOfWithClaimable(address(vault));
        _finish(w, day);
        // Logical days until all six of day D's windows have finalized, then one more.
        bool settled;
        for (uint256 d; d < MAX_DAYS; ++d) {
            vm.warp(vm.getBlockTimestamp() + 1 days);
            for (uint256 i; i < 200 && !game.rngLocked(); ++i) _crank(w, day, false);
            assertTrue(game.rngLocked(), "daily request sent");
            _finish(w, day);
            if (settled) break;
            settled = _allFinalized(w, day);
        }
        assertTrue(settled, "all of day D's windows finalized");
        w.seatNumberEnd = crapsBattle.daySeatNumberOf(day, address(vault));
    }

    function _allFinalized(World memory w, uint24 day) internal pure returns (bool) {
        uint256 seen;
        for (uint256 i; i < w.n; ++i) {
            if (w.recs[i].topic0 != CrapsBattleStorage.CrapsBattleFinalized.selector) continue;
            uint256 slot = uint256(w.recs[i].topic1);
            if (slot >> 3 == day && slot % 8 >= 1 && slot % 8 <= 6) seen |= 1 << (slot % 8);
        }
        return seen == 0x7e;
    }

    // ---------------------------------------------------------------------------------------
    // Setup
    // ---------------------------------------------------------------------------------------

    /// @dev Two served days, three reserved seats on the next day, a Vault with no pass credit
    ///      and no FLIP. Returns the snapshot taken before day D's request (`pre`) and the one
    ///      taken after the request is sent and its word delivered but not applied (`post`).
    function _prepare() internal returns (uint24 day, uint256 pre, uint256 post, uint256 pendingId) {
        _nextLogical(777);
        _nextLogical(779);
        uint24 tomorrow = crapsBattle.currentDayIndex() + 1;
        for (uint256 i; i < 3; ++i) {
            seated[i] = address(uint160(0xA11CE00 + i));
            _giveWalletId(seated[i]);
            crapsBattle.setPassCredits(seated[i], 2, 1);
            vm.prank(seated[i]);
            crapsBattle.applyCrapsPasses(0, tomorrow, 1, i == 2, 0);
        }
        uint256 held = coin.balanceOfWithClaimable(address(vault));
        if (held != 0) {
            vm.prank(address(game));
            coin.burnCoin_g27673(address(vault), held);
        }
        assertEq(coin.balanceOfWithClaimable(address(vault)), 0, "fixture: the Vault holds no FLIP");
        crapsBattle.setPassCredits(address(vault), 0, 0);
        vm.prank(address(game));
        coin.mintForGame_g152734(gifter, 10_000_000 ether);

        vm.warp(vm.getBlockTimestamp() + 1 days);
        pre = vm.snapshotState();
        pendingId = _requestDay();
        day = crapsBattle.currentDayIndex();
        assertEq(uint256(day), uint256(tomorrow), "fixture: the requested day is the reserved one");
        assertTrue(game.rngLocked(), "fixture: daily lock held");
        assertEq(crapsBattle.dailyWordAt(day), 0, "fixture: word not applied");
        assertEq(crapsBattle.daySeatNumberOf(day, address(vault)), 0, "fixture: no Vault seat yet");
        post = vm.snapshotState();
    }

    function _requestDay() internal returns (uint256 id) {
        id = _requestLogical();
        mockVRF.fulfillRandomWords(id, pendingWord);
    }

    /// @dev The sum of the day's six window bills, read off the apply's own opening records.
    function _billOf(uint24 day) internal returns (uint256 cost) {
        bytes32 openedSig = CrapsBattleStorage.CrapsBonusOpened.selector;
        for (uint256 i; i < 500 && crapsBattle.dailyWordAt(day) == 0; ++i) {
            vm.recordLogs();
            game.mineRun(0);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 j; j < logs.length; ++j) {
                if (logs[j].emitter != address(crapsBattle) || logs[j].topics[0] != openedSig) continue;
                (, uint128 bankroll,,, uint256 battleStake) =
                    abi.decode(logs[j].data, (uint256, uint128, uint128, uint256, uint256));
                cost += uint256(bankroll) + battleStake;
            }
        }
    }

    /// @dev The Vault's seat funding attempt with no FLIP: the burn reverts with `Insufficient`,
    ///      which the table's try block swallows, and the recorder still holds the Coinflip
    ///      claim-state log the attempt wrote before it reverted. (At the seat call the same walk
    ///      also meets the Vault's lost day-D flip and logs its WWXRP consolation; the test checks
    ///      that neither survives by comparing the Vault's balances right after the seat call.)
    function _probeFailedFunding(uint256 cost) internal {
        assertEq(coin.balanceOfWithClaimable(address(vault)), 0, "probe: the Vault holds no FLIP");
        uint256 wwxrpBefore = wwxrp.claimable(VAULT_ID);
        vm.recordLogs();
        vm.prank(address(game));
        (bool ok, bytes memory err) =
            address(coin).call(abi.encodeCall(coin.burnCoin_g27673, (address(vault), cost)));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertFalse(ok, "probe: the unfunded burn reverts");
        assertEq(bytes4(err), bytes4(keccak256("Insufficient()")), "probe: the revert is Insufficient");
        uint256 claimStates;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length < 2 || uint32(uint256(logs[i].topics[1])) != VAULT_ID) continue;
            if (logs[i].emitter == ContractAddresses.COINFLIP && logs[i].topics[0] == CLAIM_STATE_SIG) ++claimStates;
        }
        assertEq(claimStates, 1, "probe: the reverted attempt left the Vault's claim-state log");
        assertEq(wwxrp.claimable(VAULT_ID), wwxrpBefore, "probe: the reverted attempt wrote nothing");
    }

    function _gift(uint256 cost) internal {
        uint256 before = coin.vaultMintAllowance();
        vm.prank(gifter);
        assertTrue(coin.transfer(address(vault), cost), "the gift transfer succeeded");
        assertEq(coin.vaultMintAllowance(), before + cost, "the gift landed in the Vault's allowance");
    }

    function _world(uint256 pre, uint256 post, uint256 pendingId, uint24 day, uint256 cost, uint8 mode)
        internal
        returns (World memory w)
    {
        if (mode == MODE_PRE_GIFT) {
            assertTrue(vm.revertToState(pre));
            _gift(cost);
            assertEq(_requestDay(), pendingId, "world C: the same request id carries day D's word");
            assertEq(uint256(crapsBattle.currentDayIndex()), uint256(day), "world C: same day");
        } else {
            assertTrue(vm.revertToState(post));
            // The gift lands after day D's request is sent and its word delivered.
            if (mode == MODE_GIFT) _gift(cost);
        }
        assertTrue(game.rngLocked(), "the gift (if any) found day D's request outstanding");
        _drive(w, day);
    }

    // ---------------------------------------------------------------------------------------
    // Comparison
    // ---------------------------------------------------------------------------------------

    function _name(bytes32 t) internal pure returns (string memory) {
        if (t == CrapsBattleStorage.CrapsBetSettled.selector) return "CrapsBetSettled";
        if (t == CrapsBattleStorage.CrapsBattlePaid.selector) return "CrapsBattlePaid";
        if (t == CrapsBattleStorage.CrapsHighRollerPaid.selector) return "CrapsHighRollerPaid";
        if (t == CrapsBattleStorage.CrapsHottestShooterPaid.selector) return "CrapsHottestShooterPaid";
        if (t == CrapsBattleStorage.CrapsProgressivePaid.selector) return "CrapsProgressivePaid";
        if (t == CrapsBattleStorage.CrapsBattleFinalized.selector) return "CrapsBattleFinalized";
        if (t == CrapsBattleStorage.HighRollerReserveDrawn.selector) return "HighRollerReserveDrawn";
        if (t == CrapsBattleStorage.JackpotBattleLocked.selector) return "JackpotBattleLocked";
        if (t == CrapsBattleStorage.JackpotBattleStarted.selector) return "JackpotBattleStarted";
        if (t == CrapsBattleStorage.CrapsSlipPlaced.selector) return "CrapsSlipPlaced";
        if (t == CrapsBattleStorage.CrapsBonusArmed.selector) return "CrapsBonusArmed";
        if (t == CLAIM_STATE_SIG) return "CoinflipClaimState";
        if (t == ALLOWANCE_SPENT_SIG) return "VaultAllowanceSpent";
        if (t == COMPS_ACCRUED_SIG) return "CrapsCompsAccrued";
        if (t == PRIZE_CREDITED_SIG) return "PrizeCredited";
        if (t == CrapsBattleStorage.HighRollerReserveFunded.selector) return "HighRollerReserveFunded";
        if (t == CrapsBattleStorage.CrapsProgressiveFunded.selector) return "CrapsProgressiveFunded";
        if (t == COIN_STAKE_SIG) return "CoinflipStakeUpdated";
        return "other";
    }

    /// @dev Marks, on each side, the records with no identical record on the other side
    ///      (multiset match on the full digest: emitter, topics and data).
    function _diffMarks(Rec[] memory a, uint256 aFrom, uint256 aEnd, Rec[] memory b, uint256 bFrom, uint256 bEnd)
        internal
        pure
        returns (bool[] memory da, bool[] memory db, uint256 na, uint256 nb)
    {
        da = new bool[](aEnd);
        db = new bool[](bEnd);
        bool[] memory used = new bool[](bEnd);
        for (uint256 i = aFrom; i < aEnd; ++i) {
            bool found;
            for (uint256 j = bFrom; j < bEnd; ++j) {
                if (used[j] || b[j].digest != a[i].digest) continue;
                used[j] = true;
                found = true;
                break;
            }
            if (!found) {
                da[i] = true;
                ++na;
            }
        }
        for (uint256 j = bFrom; j < bEnd; ++j) {
            if (!used[j]) {
                db[j] = true;
                ++nb;
            }
        }
    }

    /// @dev The records of the calls that run on W0 (before the first call whose session word is
    ///      another request's), without the Vault's own entry, as one ordered digest list.
    function _w0Records(World memory w) internal pure returns (bytes32[] memory out) {
        uint256 end = w.firstNewWordCall == NONE ? w.n : w.calls[w.firstNewWordCall].first;
        uint256 k;
        for (uint256 i; i < end; ++i) if (!w.recs[i].entry) ++k;
        out = new bytes32[](k);
        k = 0;
        for (uint256 i; i < end; ++i) if (!w.recs[i].entry) out[k++] = w.recs[i].digest;
    }

    /// @dev (1) The calls that run on W0 log the same records, in the same order.
    function _checkPendingWord(World memory a, World memory b) internal {
        assertTrue(a.firstNewWordCall != NONE && b.firstNewWordCall != NONE, "both worlds reached a later word");
        assertLt(a.seatCall, a.firstNewWordCall, "world A: the seat call runs on W0");
        assertLt(b.seatCall, b.firstNewWordCall, "world B: the seat call runs on W0");
        assertEq(a.firstNewWordCall, b.firstNewWordCall, "the same number of crank calls run on W0");
        bytes32[] memory ra = _w0Records(a);
        bytes32[] memory rb = _w0Records(b);
        emit log_named_uint("(1) crank calls on W0", a.firstNewWordCall);
        emit log_named_uint("(1) records on W0 without the Vault's entry, A", ra.length);
        emit log_named_uint("(1) records on W0 without the Vault's entry, B", rb.length);
        assertGt(ra.length, 0, "(1) the calls on W0 log records");
        uint256 m = ra.length < rb.length ? ra.length : rb.length;
        uint256 bad;
        for (uint256 i; i < m; ++i) {
            if (ra[i] == rb[i]) continue;
            if (++bad <= 20) emit log_named_uint("(1) differing W0 record index", i);
        }
        _logW0Diff(a, b);
        assertEq(ra.length, rb.length, "(1) the calls on W0 log as many records");
        assertEq(bad, 0, "(1) a record of a call on W0 differs between the worlds");
    }

    function _logW0Diff(World memory a, World memory b) internal {
        uint256 ea = a.calls[a.firstNewWordCall].first;
        uint256 eb = b.calls[b.firstNewWordCall].first;
        (bool[] memory da, bool[] memory db, uint256 na, uint256 nb) = _diffMarks(a.recs, 0, ea, b.recs, 0, eb);
        for (uint256 i; i < ea; ++i) {
            if (!da[i]) continue;
            emit log_named_string(a.recs[i].entry ? "(1) A-only, the Vault's entry" : "(1) A-only", _name(a.recs[i].topic0));
            _logRec(a.recs[i]);
        }
        for (uint256 j; j < eb; ++j) {
            if (!db[j]) continue;
            emit log_named_string(b.recs[j].entry ? "(1) B-only, the Vault's entry" : "(1) B-only", _name(b.recs[j].topic0));
            _logRec(b.recs[j]);
        }
        emit log_named_uint("(1) A-only records on W0 (entry included)", na);
        emit log_named_uint("(1) B-only records on W0 (entry included)", nb);
    }

    function _logRec(Rec memory r) internal {
        emit log_named_uint("      call", r.call);
        emit log_named_address("      emitter", r.emitter);
        emit log_named_bytes32("      topic0", r.topic0);
        emit log_named_bytes32("      topic1", r.topic1);
        emit log_named_bytes32("      topic2", r.topic2);
        emit log_named_bytes("      data", r.data);
    }

    /// @dev Day of a Craps record: from the bet id, the slot or the scheduled battle key in topic 1.
    function _crapsDay(Rec memory r) internal pure returns (bool known, uint256 day) {
        bytes32 t = r.topic0;
        if (
            t == CrapsBattleStorage.CrapsBetSettled.selector || t == CrapsBattleStorage.CrapsBattlePaid.selector
                || t == CrapsBattleStorage.CrapsHighRollerPaid.selector
                || t == CrapsBattleStorage.CrapsHottestShooterPaid.selector
                || t == CrapsBattleStorage.CrapsProgressivePaid.selector
        ) return (true, (uint256(r.topic1) >> 64) >> 3);
        if (
            t == CrapsBattleStorage.CrapsBattleFinalized.selector || t == CrapsBattleStorage.HighRollerReserveDrawn.selector
                || t == CrapsBattleStorage.JackpotBattleLocked.selector
                || t == CrapsBattleStorage.JackpotBattleStarted.selector
        ) return (true, uint256(r.topic1) >> 3);
        if (t == CrapsBattleStorage.CrapsSlipPlaced.selector) {
            uint256 bet = abi.decode(r.data, (uint256));
            return (true, (((bet >> 32) & ((uint256(1) << 128) - 1)) >> 64) >> 3);
        }
        return (false, 0);
    }

    /// @dev Where each of day D's windows was armed and which request's word it settles on.
    ///      Windows 0-4 (slots 8D+1..8D+5) take the write buffer at their arming, which the first
    ///      request sent after the arming seals; window 5 is the jackpot slot 8D+6, which settles on
    ///      the draw word its round started with.
    function _checkWindows(World memory w, uint24 day, string memory label) internal {
        for (uint256 p; p < 5; ++p) {
            uint256 slot = uint256(day) * 8 + 1 + p;
            uint256 armRec = NONE;
            for (uint256 i; i < w.n; ++i) {
                if (w.recs[i].emitter != address(crapsBattle)) continue;
                if (w.recs[i].topic0 != CrapsBattleStorage.CrapsBonusArmed.selector) continue;
                if (uint256(w.recs[i].topic2) != slot) continue;
                armRec = i;
                break;
            }
            assertTrue(armRec != NONE, string.concat(label, ": every day-D window was armed"));
            Rec memory arm = w.recs[armRec];
            uint256 index = uint256(arm.topic3);
            Call memory ac = w.calls[arm.call];
            uint256 serving;
            if (ac.writeBufAfter == index) {
                // Not sealed yet: the next request sent seals it.
                for (uint256 k = arm.call + 1; k < w.nCalls && serving == 0; ++k) {
                    if (w.calls[k].reqAfter > w.calls[k].reqBefore) serving = w.calls[k].reqAfter;
                }
            } else {
                assertEq(ac.reqAfter, ac.reqBefore + 1, "a buffer swap in the arming call is its request");
                serving = ac.reqAfter;
            }
            assertGt(serving, w.pendingId, string.concat(label, ": a window's word is a later request's"));
            uint256 issued = _issueCall(w, serving);
            assertGt(arm.call, w.seatCall, string.concat(label, ": the window is armed after the seat is fixed"));
            assertGe(issued, arm.call, string.concat(label, ": the window's request is sent at or after its arming"));
            emit log_named_uint(string.concat(label, " window slot"), slot);
            emit log_named_uint("    armed in call", arm.call);
            emit log_named_uint("    buffer index", index);
            emit log_named_uint("    settles on request", serving);
            emit log_named_uint("    request sent in call", issued);
            // The call that finalizes the window runs on that request's word.
            uint256 fin = NONE;
            for (uint256 i; i < w.n; ++i) {
                if (w.recs[i].topic0 == CrapsBattleStorage.CrapsBattleFinalized.selector && uint256(w.recs[i].topic1) == slot) {
                    fin = w.recs[i].call;
                    break;
                }
            }
            assertTrue(fin != NONE, string.concat(label, ": every day-D window finalized"));
            assertEq(_idOfWord(w, w.calls[fin].wordBefore), serving, string.concat(label, ": finalized on that word"));
            emit log_named_uint("    finalized in call", fin);
        }
        uint256 jslot = uint256(day) * 8 + 6;
        uint256 lockCall = NONE;
        uint256 startRec = NONE;
        for (uint256 i; i < w.n; ++i) {
            if (w.recs[i].emitter != address(crapsBattle) || uint256(w.recs[i].topic1) != jslot) continue;
            if (w.recs[i].topic0 == CrapsBattleStorage.JackpotBattleLocked.selector && lockCall == NONE) lockCall = w.recs[i].call;
            if (w.recs[i].topic0 == CrapsBattleStorage.JackpotBattleStarted.selector && startRec == NONE) startRec = i;
        }
        assertTrue(lockCall != NONE && startRec != NONE, string.concat(label, ": day D's jackpot round locked and started"));
        (,,, uint256 drawWord) = abi.decode(w.recs[startRec].data, (uint24, uint256, uint256, uint256));
        uint256 jid = _idOfBattleWord(w, drawWord);
        assertEq(_idOfWord(w, w.calls[w.recs[startRec].call].wordBefore), jid,
            string.concat(label, ": the jackpot round starts in a call on that request's word"));
        assertGt(jid, w.pendingId, string.concat(label, ": the jackpot window draws on a later request's word"));
        uint256 jissued = _issueCall(w, jid);
        assertGt(lockCall, w.seatCall, string.concat(label, ": the jackpot round locks after the seat is fixed"));
        assertTrue(_sentAfterSeat(w, jid), string.concat(label, ": the jackpot word's request is sent after the seat"));
        assertGe(jissued, lockCall, string.concat(label, ": the jackpot word's request is sent at or after the lock"));
        if (jissued == lockCall) {
            // Same call: the daily request's own Advance(STAGE_RNG_REQUESTED) follows the lock.
            bool follows;
            Call memory lc = w.calls[lockCall];
            bool lockSeen;
            for (uint256 i = lc.first; i < lc.end; ++i) {
                if (w.recs[i].topic0 == CrapsBattleStorage.JackpotBattleLocked.selector && uint256(w.recs[i].topic1) == jslot) lockSeen = true;
                if (lockSeen && w.recs[i].emitter == address(game) && w.recs[i].topic0 == ADVANCE_SIG) {
                    (uint8 stage,) = abi.decode(w.recs[i].data, (uint8, uint24));
                    if (stage == 1) follows = true;
                }
            }
            assertTrue(follows, string.concat(label, ": the jackpot word's request follows the lock in its call"));
        }
        emit log_named_uint(string.concat(label, " jackpot slot"), jslot);
        emit log_named_uint("    locked in call", lockCall);
        emit log_named_uint("    draws on request", jid);
        emit log_named_uint("    request sent in call", jissued);
        emit log_named_uint("    started in call", w.recs[startRec].call);
    }

    /// @dev (2) Every record that differs between A and B is a day-D record (or a Coinflip credit
    ///      written in the same call as day-D results), emitted by a call that runs on a word
    ///      whose request was sent after the seat call.
    function _checkDiffering(World memory a, World memory b, uint24 day) internal {
        (bool[] memory da, bool[] memory db, uint256 na, uint256 nb) = _diffMarks(a.recs, 0, a.n, b.recs, 0, b.n);
        emit log_named_uint("(2) records only in A (multiset)", na);
        emit log_named_uint("(2) records only in B (multiset)", nb);
        _checkSide(a, b, da, day, "A");
        _checkSide(b, a, db, day, "B");
    }

    function _checkSide(World memory w, World memory other, bool[] memory marks, uint24 day, string memory label)
        internal
    {
        uint256 shown;
        uint256 minCall = NONE;
        uint256 minReq = NONE;
        for (uint256 i; i < w.n; ++i) {
            if (!marks[i]) continue;
            Rec memory r = w.recs[i];
            if (r.entry) {
                // The Vault's own entry: its slip and bill in the seat call.
                assertEq(r.call, w.seatCall, "the Vault's entry records are in the seat call");
                continue;
            }
            (bool known, uint256 d) = _crapsDay(r);
            bool sameCallHasDayD = known || _sameIdentity(r, w, other) || _paidByDayD(w, r, day);
            if (++shown <= 12 || !(known ? d == day : sameCallHasDayD)) {
                emit log_named_string(string.concat("(2) differing, world ", label), _name(r.topic0));
                emit log_named_bytes32("      topic0", r.topic0);
                emit log_named_bytes("      data", r.data);
                emit log_named_address("      emitter", r.emitter);
                emit log_named_bytes32("      topic1", r.topic1);
                emit log_named_uint("      call", r.call);
            }
            if (known) assertEq(d, uint256(day), "(2) a differing Craps record belongs to day D");
            else assertTrue(sameCallHasDayD, "(2) a differing record outside day D is a balance or pot log with a counterpart");
            uint256 id = _idOfWord(w, w.calls[r.call].wordBefore);
            assertGt(id, w.pendingId, "(2) a differing record's call runs on a word requested after the gift");
            uint256 issued = _issueCall(w, id);
            assertTrue(issued != NONE, "(2) that word's request was sent by a recorded crank call");
            assertTrue(_sentAfterSeat(w, id), "(2) that word's request was sent after the seat was fixed");
            assertGt(r.call, issued, "(2) the differing record follows that request");
            if (r.call < minCall) minCall = r.call;
            if (id < minReq) minReq = id;
        }
        emit log_named_uint(string.concat("(2) world ", label, ": earliest call with a differing record"), minCall);
        emit log_named_uint(string.concat("(2) world ", label, ": earliest request among their words"), minReq);
    }

    /// @dev A balance or score record of `_amountOnly` (its other words equal), a Craps pot record (progressive or high-roller
    ///      reserve funding) or a later day's opening (a high-roller day or a window) with the same
    ///      terms, whose counterpart in the other world sits in the matching call with the
    ///      same emitter and topics: the same account or pot and event, so only its amounts differ,
    ///      carried from day D's payouts (running totals, claim balances, pot balances). Amount tier
    ///      only, as the twin-amount ruling names.
    function _sameIdentity(Rec memory r, World memory w, World memory other) internal view returns (bool) {
        (bool balanceLog, uint256 balanceAmounts) = _amountOnly(r);
        // The table's pot records: every data word is an amount, the day or slot is the topic.
        bool potLog = r.emitter == address(crapsBattle)
            && (r.topic0 == CrapsBattleStorage.CrapsProgressiveFunded.selector
                || r.topic0 == CrapsBattleStorage.HighRollerReserveFunded.selector);
        // A later day's openings: their terms are drawn from that day's word and must match; the
        // budgets they quote are pot amounts (a high-roller day's two boost budgets, words 1-2; a
        // window's boost, word 0).
        uint256 amountWords;
        if (balanceLog) amountWords = balanceAmounts;
        else if (r.emitter == address(crapsBattle) && r.topic0 == CrapsBattleStorage.CrapsHighRollerDayOpened.selector) amountWords = 0x6;
        else if (r.emitter == address(crapsBattle) && r.topic0 == CrapsBattleStorage.CrapsBonusOpened.selector) amountWords = 0x1;
        bool openLog = !balanceLog && amountWords != 0;
        if (!balanceLog && !potLog && !openLog) return false;
        uint256 k = _counterpartCall(w, r.call, other);
        if (k == NONE) return false;
        Call memory c = other.calls[k];
        for (uint256 i = c.first; i < c.end; ++i) {
            if (other.recs[i].key != r.key) continue;
            if (potLog || _sameTerms(other.recs[i].data, r.data, amountWords)) return true;
        }
        return false;
    }

    /// @dev The balance and score records whose data words are amounts, by emitter and event, and
    ///      the words that are amounts (every other word must match): Coinflip's stake update and
    ///      claim state (its claim cursor day is compared), FLIP's transfer, Vault allowance and
    ///      escrow records and Craps comp records, WWXRP's transfer and prize records, and the
    ///      Jackpots BAF flip score. Every other event of these contracts carries identity in its
    ///      data and must match exactly.
    function _amountOnly(Rec memory r) internal view returns (bool ok, uint256 amountWords) {
        bytes32 t = r.topic0;
        if (r.emitter == ContractAddresses.COINFLIP) {
            if (t == COIN_STAKE_SIG) return (true, 0x3);
            if (t == CLAIM_STATE_SIG) return (true, 0x3);
        } else if (r.emitter == address(coin)) {
            if (
                t == keccak256("Transfer(address,address,uint256)") || t == ALLOWANCE_SPENT_SIG
                    || t == keccak256("VaultEscrowRecorded(address,uint256)") || t == keccak256("CrapsCompSpent(uint32,uint256)")
            ) return (true, 0x1);
            if (t == COMPS_ACCRUED_SIG) return (true, 0x3);
        } else if (r.emitter == ContractAddresses.WWXRP) {
            if (t == keccak256("Transfer(address,address,uint256)") || t == keccak256("PrizeWithdrawn(uint32,address,uint256)")) {
                return (true, 0x1);
            }
            if (t == PRIZE_CREDITED_SIG || t == keccak256("PrizeConsumed(uint32,uint256,uint256)")) return (true, 0x3);
        } else if (r.emitter == ContractAddresses.JACKPOTS && t == BAF_FLIP_SIG) {
            return (true, 0x3);
        }
        return (false, 0);
    }

    /// @dev A balance log of an account that a day-D Craps payout record of the same call names
    ///      (its player topic): the credit that payout makes, whose presence follows day D's field.
    function _paidByDayD(World memory w, Rec memory r, uint24 day) internal view returns (bool) {
        (bool balanceLog,) = _amountOnly(r);
        if (!balanceLog || r.topic0 == BAF_FLIP_SIG) return false;
        uint32 id = uint32(uint256(r.topic1));
        Call memory c = w.calls[r.call];
        for (uint256 i = c.first; i < c.end; ++i) {
            Rec memory p = w.recs[i];
            if (p.emitter != address(crapsBattle)) continue;
            (bool known, uint256 d) = _crapsDay(p);
            if (!known || d != day) continue;
            bytes32 t = p.topic0;
            uint32 payee;
            if (t == CrapsBattleStorage.CrapsBetSettled.selector) payee = uint32(uint256(p.topic2));
            else if (
                t == CrapsBattleStorage.CrapsBattlePaid.selector || t == CrapsBattleStorage.CrapsHighRollerPaid.selector
                    || t == CrapsBattleStorage.CrapsHottestShooterPaid.selector
                    || t == CrapsBattleStorage.CrapsProgressivePaid.selector
            ) payee = uint32(uint256(p.topic3));
            else continue;
            if (payee == id) return true;
        }
        return false;
    }

    /// @dev Equal data apart from the words in `amountWords`.
    function _sameTerms(bytes memory a, bytes memory b, uint256 amountWords) internal pure returns (bool) {
        if (a.length != b.length) return false;
        for (uint256 k; (k + 1) * 32 <= a.length; ++k) {
            if (amountWords & (uint256(1) << k) != 0) continue;
            bytes32 x;
            bytes32 y;
            assembly ("memory-safe") {
                x := mload(add(add(a, 32), mul(k, 32)))
                y := mload(add(add(b, 32), mul(k, 32)))
            }
            if (x != y) return false;
        }
        return true;
    }

    /// @dev The call of `other` that matches call `call` of `w`: the same request count and session
    ///      word before it, at the same position among the calls that share them; NONE when there
    ///      is none.
    function _counterpartCall(World memory w, uint256 call, World memory other) internal pure returns (uint256) {
        Call memory c = w.calls[call];
        uint256 ord;
        for (uint256 k; k < call; ++k) {
            if (w.calls[k].reqBefore == c.reqBefore && w.calls[k].wordBefore == c.wordBefore) ++ord;
        }
        for (uint256 k; k < other.nCalls; ++k) {
            if (other.calls[k].reqBefore != c.reqBefore || other.calls[k].wordBefore != c.wordBefore) continue;
            if (ord == 0) return k;
            --ord;
        }
        return NONE;
    }

    /// @dev (3) Two worlds log the same records in the same order.
    function _checkSame(World memory x, World memory y, string memory label) internal {
        emit log_named_string("(3) comparing", label);
        emit log_named_uint("      records", x.n);
        assertEq(x.n, y.n, string.concat(label, ": as many records"));
        uint256 bad;
        for (uint256 i; i < x.n; ++i) {
            if (x.recs[i].digest == y.recs[i].digest) continue;
            if (++bad <= 20) {
                emit log_named_string("      differing", _name(x.recs[i].topic0));
                emit log_named_uint("      index", i);
                emit log_named_uint("      call", x.recs[i].call);
            }
        }
        assertEq(bad, 0, string.concat(label, ": every record identical"));
        assertEq(x.nCalls, y.nCalls, string.concat(label, ": as many crank calls"));
        for (uint256 k; k < x.nCalls; ++k) {
            assertEq(x.calls[k].reqAfter, y.calls[k].reqAfter, string.concat(label, ": same requests"));
            assertEq(x.calls[k].wordBefore, y.calls[k].wordBefore, string.concat(label, ": same words"));
        }
    }

    /// @dev The Vault's entry records: exactly `n`, all in the seat call. World A: the failed
    ///      attempt's claim-state and consolation logs. World B: its allowance burn and its slip.
    function _checkEntry(World memory w, uint256 n, string memory label) internal {
        assertEq(w.entryRecs, n, string.concat(label, ": the Vault's entry records"));
        for (uint256 i; i < w.n; ++i) {
            if (w.recs[i].entry) assertEq(w.recs[i].call, w.seatCall, string.concat(label, ": entry in the seat call"));
        }
    }

    function _logOrder(World memory w, string memory label) internal {
        emit log_named_string("order", label);
        emit log_named_uint("    pending request (W0)", w.pendingId);
        emit log_named_uint("    seat fixed in call", w.seatCall);
        emit log_named_uint("    first call on a later word", w.firstNewWordCall);
        emit log_named_uint("    crank calls", w.nCalls);
        for (uint256 k; k < w.nCalls; ++k) {
            if (w.calls[k].reqAfter == w.calls[k].reqBefore) continue;
            emit log_named_uint("    request sent", w.calls[k].reqAfter);
            emit log_named_uint("      in call", k);
        }
    }

    function test_vaultSeatGiftAfterTheRequestChangesOnlyLaterWords() public {
        (uint24 day, uint256 pre, uint256 post, uint256 pendingId) = _prepare();
        uint256 cost = _billOf(day);
        assertLt(0, cost, "the day opened with a bill");
        assertTrue(vm.revertToState(post));
        _probeFailedFunding(cost);

        World memory a = _world(pre, post, pendingId, day, cost, MODE_NONE);
        World memory b = _world(pre, post, pendingId, day, cost, MODE_GIFT);
        World memory c = _world(pre, post, pendingId, day, cost, MODE_PRE_GIFT);
        emit log_named_address("game", address(game));
        emit log_named_address("coin", address(coin));
        emit log_named_address("coinflip", ContractAddresses.COINFLIP);
        emit log_named_address("craps", address(crapsBattle));
        emit log_named_address("vault", address(vault));
        _logOrder(a, "world A");
        _logOrder(b, "world B");

        // Seats: A sits out, B and C are seated by the gift's FLIP, and nothing moves the seat later.
        assertEq(a.seatNumber, 0, "world A: the Vault sits out of day D");
        assertGt(b.seatNumber, 0, "world B: the Vault is seated on day D");
        assertEq(c.seatNumber, b.seatNumber, "world C: the Vault takes the same seat");
        assertEq(b.seatNumberEnd, b.seatNumber, "world B: the seat never moves after the seat call");
        assertEq(a.seatNumberEnd, 0, "world A: the Vault never sits later");
        assertEq(b.allowanceAfterSeat, 0, "world B: the gift paid the day's bill exactly");
        assertEq(c.allowanceAfterSeat, 0, "world C: the gift paid the day's bill exactly");
        assertEq(a.seatCall, b.seatCall, "the seat is fixed in the same crank call");
        assertEq(a.wwxrpVaultAfterSeat, b.wwxrpVaultAfterSeat, "world A's reverted consolation credit wrote nothing");
        assertEq(a.flipVaultAfterSeat, b.flipVaultAfterSeat, "world A's reverted claim walk wrote nothing");
        _checkEntry(a, 2, "world A");
        _checkEntry(b, 2, "world B");
        emit log_named_uint("MinerWork records with executionGas masked, A", a.minerWorkMasked);
        emit log_named_uint("MinerWork records with executionGas masked, B", b.minerWorkMasked);

        _checkPendingWord(a, b);
        _checkWindows(a, day, "world A");
        _checkWindows(b, day, "world B");
        _checkDiffering(a, b, day);
        _checkSame(b, c, "world C (gift before the request) against world B");
    }
}
