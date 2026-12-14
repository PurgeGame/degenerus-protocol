// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {TicketQueueStorage as TQ} from "./helpers/TicketQueueStorage.sol";
import {GameSlotKeys} from "../helpers/GameSlots.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {IDegenerusGame} from "../../contracts/interfaces/IDegenerusGame.sol";

/// @title HalfPassClaimAfterWord -- tickets added after a word is known cannot be rolled by that word.
/// @notice The rule: it is impossible to know what traits your tickets will roll if you add them after the
///         word is public. A daily request is answered and its word is known but not applied. A holder
///         then adds tickets by one of four routes: a half-pass claim, a whale pass top-up, a lazy pass
///         renewal, and a Vault purchase (the call `directAction` forwards). For each route the test
///         runs the day three times from one snapshot: a twin without the addition, and the addition
///         with every later request answered by a word derived from its request id and one of two salts.
///         Asserted for each route:
///         - every log rolled while the known request is the live one equals the twin's (only the six
///           pool balances of `PrizePoolDailySnapshot` are zeroed: a pass purchase's money), the holder's
///           `TraitsGenerated` runs included, and the addition adds none under the known request;
///         - every `TraitsGenerated` run for the holder happens under a request id greater than the one
///           live at the addition;
///         - the holder's trait profile at the end of the known session equals what it was before the
///           addition, in both runs and in the twin;
///         - every `TraitsGenerated` record the addition adds for the holder differs between the two salts,
///           so none was rolled by the known word;
///         - every run drains its sessions to completion;
///         - the holder's final trait profile changes with the later word, and differs from the twin's.
contract HalfPassClaimAfterWord is DeployProtocol {
    bytes32 private constant MINER_WORK_SIG = keccak256("MinerWork(address,uint8,uint256,uint256)");
    bytes32 private constant TRAITS = keccak256("TraitsGenerated(uint32,uint256,uint32)");
    bytes32 private constant QUEUED = keccak256("EntriesQueued(uint32,uint24,uint32)");
    bytes32 private constant QUEUED_RANGE = keccak256("EntriesQueuedRange(uint32,uint24,uint24,uint24,uint32)");
    uint24 private constant SLOT_BIT = uint24(1) << 23;
    uint24 private constant FAR_BIT = uint24(1) << 22;
    uint256 private constant HALF_PASSES = 6;
    uint256 private constant KNOWN_WORD = 0x4A1F;
    uint24 private constant SPAN = 4;

    uint8 private constant ROUTE_CLAIM = 0;
    uint8 private constant ROUTE_WHALE = 1;
    uint8 private constant ROUTE_LAZY = 2;
    uint8 private constant ROUTE_VAULT = 3;

    address private topUp = address(0xA11CE);
    address private fresh = address(0xB0B);
    address private whaler = address(0xCAFE01);
    address private lazier = address(0xCAFE02);
    uint32 private topUpId;
    uint32 private freshId;
    uint32 private whalerId;
    uint32 private lazierId;
    uint32 private vaultId;

    struct Run {
        bytes32 knownDigest;
        uint256 knownLogs;
        uint256 holderRunsUnderKnown;
        uint256 holderRunsLater;
        bytes32 profileBefore;
        bytes32 profileKnownEnd;
        bytes32 profileEnd;
        bytes32[] trail;
        bytes32[] heads;
        bytes32[] holderRecords;
        bool finished;
    }

    bytes32[] private _kt;
    bytes32[] private _kh;
    bytes32[] private _hr;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        mockVRF.fundSubscription(1, 1_000 ether);
        vm.deal(address(game), 1_000 ether);
        _complete();
        topUpId = _giveWalletId(topUp);
        freshId = _giveWalletId(fresh);
        whalerId = _giveWalletId(whaler);
        lazierId = _giveWalletId(lazier);
        vm.deal(whaler, 1_000 ether);
        vm.deal(lazier, 1_000 ether);
        vm.deal(address(vault), 600 ether);
        vaultId = game.walletIdOf_g3120(address(vault));
        // Every holder opens its lanes before the request, so a later addition is a top-up.
        _setHalfPasses(topUpId, HALF_PASSES);
        vm.prank(topUp);
        game.claimWhalePass(0);
        vm.prank(whaler);
        game.purchaseWhalePass{value: 100 ether}(0, 1, bytes32(0));
        vm.prank(lazier);
        game.purchaseLazyPass{value: 10 ether}(0, bytes32(0));
        bytes32 lazyPacked = GameSlotKeys.mintPacked(lazierId);
        vm.store(address(game), lazyPacked,
            bytes32(uint256(vm.load(address(game), lazyPacked)) & ~(uint256(0xffffff) << 120)));
        vm.prank(ContractAddresses.OWNER_GOVERNANCE);
        vault.playerAction(address(game), abi.encodeCall(IDegenerusGame.purchaseWhalePass, (0, 1, bytes32(0))), 100 ether);
    }

    function _setHalfPasses(uint32 id, uint256 n) private {
        bytes32 slot = GameSlotKeys.walletElement(id);
        uint256 element = uint256(vm.load(address(game), slot));
        vm.store(address(game), slot, bytes32((element & ((uint256(1) << 192) - 1)) | (n << 192)));
    }

    function _writeBit() private view returns (uint24) {
        return ((uint256(vm.load(address(game), bytes32(0))) >> 200) & 1) != 0 ? SLOT_BIT : 0;
    }

    /// @dev The holder's owed entries at every level 1..level+101 on the read key, the write key and
    ///      the far-future key.
    function _owed(uint32 id, uint24 lvl) private view returns (uint256[] memory out) {
        out = new uint256[]((uint256(lvl) + 101) * 3);
        uint24 wbit = _writeBit();
        for (uint24 l = 1; l <= lvl + 101; ++l) {
            out[(l - 1) * 3] = TQ.owedById(address(game), l | (wbit ^ SLOT_BIT), id); // read
            out[(l - 1) * 3 + 1] = TQ.owedById(address(game), l | wbit, id); // write
            out[(l - 1) * 3 + 2] = TQ.owedById(address(game), l | FAR_BIT, id); // far
        }
    }

    /// @dev The holder's entries per trait at the next SPAN levels, folded to one word: what its rolled
    ///      runs have put in its name so far. A `TraitsGenerated` record carries the run's identity and
    ///      size but not the word, so a run's outcome is read from the holder's entries after the call.
    function _profileSpan(uint32 id) private view returns (bytes32 h) {
        address who = _walletOf(id);
        uint24 base = game.currentLvl();
        for (uint24 l = 1; l <= SPAN; ++l) {
            for (uint256 trait; trait < 256; ++trait) {
                (uint24 count,,) = game.getEntries(uint8(trait), base + l, 0, type(uint32).max, who);
                if (count != 0) h = keccak256(abi.encode(h, l, trait, count));
            }
        }
    }

    /// @dev The holder's entries per trait at the level the first additions target, folded to one word.
    function _profile(uint32 id) private view returns (bytes32 h) {
        address who = _walletOf(id);
        uint24 target = game.currentLvl() + 1;
        for (uint256 trait; trait < 256; ++trait) {
            (uint24 count,,) = game.getEntries(uint8(trait), target, 0, type(uint32).max, who);
            if (count != 0) h = keccak256(abi.encode(h, trait, count));
        }
    }

    function _walletOf(uint32 id) private view returns (address) {
        return id == vaultId ? address(vault) : id == topUpId ? topUp : id == whalerId ? whaler : lazier;
    }

    function _holderId(uint8 route) private view returns (uint32) {
        return route == ROUTE_CLAIM ? topUpId : route == ROUTE_WHALE ? whalerId : route == ROUTE_LAZY ? lazierId : vaultId;
    }

    /// @dev A daily request, answered with the known word and not applied.
    function _knownWord() private returns (uint256 knownReq) {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        for (uint256 i; i < 300 && !game.rngLocked(); ++i) {
            _answerStale(0);
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", type(uint32).max));
            if (!ok) break;
        }
        assertTrue(game.rngLocked(), "the daily request is out");
        knownReq = mockVRF.lastRequestId();
        mockVRF.fulfillRandomWords(knownReq, KNOWN_WORD);
        assertTrue(game.isRngFulfilled(), "the word is known");
        assertTrue(game.rngLocked(), "the daily lock is held");
    }

    function _act(uint8 route) private {
        if (route == ROUTE_CLAIM) {
            vm.prank(topUp);
            game.claimWhalePass(0);
        } else if (route == ROUTE_WHALE) {
            vm.prank(whaler);
            game.purchaseWhalePass{value: 100 ether}(0, 1, bytes32(0));
        } else if (route == ROUTE_LAZY) {
            vm.prank(lazier);
            game.purchaseLazyPass{value: 10 ether}(0, bytes32(0));
        } else {
            vm.prank(ContractAddresses.OWNER_GOVERNANCE);
            vault.playerAction(address(game), abi.encodeCall(IDegenerusGame.purchaseWhalePass, (0, 1, bytes32(0))), 100 ether);
        }
    }

    function _strict(uint8 route) private {
        uint256 knownReq = _knownWord();
        uint32 holder = _holderId(route);
        if (route == ROUTE_CLAIM) _setHalfPasses(topUpId, HALF_PASSES);
        uint256 snap = vm.snapshotState();

        Run memory quiet1 = _finish(knownReq, 1, holder);
        assertTrue(vm.revertToState(snap));
        Run memory quiet2 = _finish(knownReq, 2, holder);

        assertTrue(vm.revertToState(snap));
        if (route == ROUTE_CLAIM) _assertClaimShape(holder);
        else _act(route);
        Run memory a1 = _finish(knownReq, 1, holder);
        assertTrue(vm.revertToState(snap));
        if (route == ROUTE_CLAIM) _assertClaimShape(holder);
        else _act(route);
        Run memory a2 = _finish(knownReq, 2, holder);

        assertGt(quiet1.knownLogs, 0, "the known session logged its work");
        _listDifferences(quiet1, a1);
        // Everything rolled under the known word is the twin's, in both runs, with nothing excluded.
        assertEq(a1.knownLogs, quiet1.knownLogs, "known word: same number of logs (salt 1)");
        assertEq(a2.knownLogs, quiet1.knownLogs, "known word: same number of logs (salt 2)");
        assertEq(a1.knownDigest, quiet1.knownDigest, "known word: same logs (salt 1)");
        assertEq(a2.knownDigest, quiet1.knownDigest, "known word: same logs (salt 2)");
        assertEq(quiet2.knownDigest, quiet1.knownDigest, "the later word does not reach the known session");
        // The holder's runs under the known word are the twin's own (entries it queued before the request);
        // the digests above already compare each of them in full, so the addition adds none.
        assertEq(a1.holderRunsUnderKnown, quiet1.holderRunsUnderKnown, "no added holder run under the known request (salt 1)");
        assertEq(a2.holderRunsUnderKnown, quiet1.holderRunsUnderKnown, "no added holder run under the known request (salt 2)");
        assertEq(a1.profileKnownEnd, quiet1.profileKnownEnd, "the holder's traits at the end of the known session equal the twin's (salt 1)");
        assertEq(a2.profileKnownEnd, quiet1.profileKnownEnd, "the holder's traits at the end of the known session equal the twin's (salt 2)");
        // The new entries are rolled under later requests, whose words differ between the runs.
        emit log_named_uint("holder runs under later requests (salt 1)", a1.holderRunsLater);
        emit log_named_uint("holder runs under later requests (salt 2)", a2.holderRunsLater);
        assertGt(a1.holderRunsLater, quiet1.holderRunsLater, "the addition is rolled under a later request (salt 1)");
        assertGt(a2.holderRunsLater, quiet2.holderRunsLater, "the addition is rolled under a later request (salt 2)");
        assertTrue(quiet1.finished && quiet2.finished && a1.finished && a2.finished, "every run completed its sessions");
        _assertAddedRecordsFollowTheLaterWord(quiet1, a1, quiet2, a2);
        assertTrue(a1.profileEnd != quiet1.profileEnd, "the new entries gave the holder traits (salt 1)");
        assertTrue(a1.profileEnd != a2.profileEnd, "the holder's new traits follow the later word");
    }

    /// @dev A holder record is a `TraitsGenerated` log together with the holder's entries right after the
    ///      call that rolled it. A record the addition adds (present in an addition run, absent from its
    ///      twin) is rolled by a request issued after the addition, so it differs between the two salts.
    ///      An added record identical under both salts was rolled by the known word.
    function _assertAddedRecordsFollowTheLaterWord(Run memory q1, Run memory a1, Run memory q2, Run memory a2)
        private
        pure
    {
        uint256 added1;
        for (uint256 i; i < a1.holderRecords.length; ++i) {
            bytes32 rec = a1.holderRecords[i];
            if (_has(q1.holderRecords, rec)) continue;
            ++added1;
            if (_has(a2.holderRecords, rec) && !_has(q2.holderRecords, rec)) {
                revert("a holder record added by the addition is identical under both salts: rolled by the known word");
            }
        }
        require(added1 > 0, "the addition added holder records");
        require(_hasAddedRecords(q2, a2), "the addition added holder records (salt 2)");
    }

    function _hasAddedRecords(Run memory q, Run memory a) private pure returns (bool) {
        for (uint256 i; i < a.holderRecords.length; ++i) if (!_has(q.holderRecords, a.holderRecords[i])) return true;
        return false;
    }

    function _has(bytes32[] memory set, bytes32 rec) private pure returns (bool) {
        for (uint256 i; i < set.length; ++i) if (set[i] == rec) return true;
        return false;
    }

    /// @dev The half-pass claim: queue events inside level+1 .. level+100, read keys unchanged, nothing at
    ///      or below the current level, and a holder opening new far lanes refused by the lock.
    function _assertClaimShape(uint32 id) private {
        uint24 lvl = game.currentLvl();
        uint256[] memory before_ = _owed(id, lvl);
        uint256[] memory freshBefore = _owed(freshId, lvl);
        vm.recordLogs();
        _act(ROUTE_CLAIM);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        _assertQueuedAboveLevel(logs, id, lvl);
        uint256[] memory after_ = _owed(id, lvl);
        uint256 raised;
        for (uint24 l = 1; l <= lvl + 101; ++l) {
            uint256 r = (l - 1) * 3;
            assertEq(after_[r], before_[r], "a read key is unchanged");
            if (l <= lvl || l > lvl + 100) {
                assertEq(after_[r + 1], before_[r + 1], "no write-key entry outside level + 1 .. level + 100");
                assertEq(after_[r + 2], before_[r + 2], "no far entry outside level + 1 .. level + 100");
            } else if (after_[r + 1] > before_[r + 1] || after_[r + 2] > before_[r + 2]) {
                ++raised;
            }
        }
        assertGt(raised, 0, "the top-up raised entries at future levels");
        _setHalfPasses(freshId, HALF_PASSES);
        vm.prank(fresh);
        (bool ok, bytes memory err) = address(game).call(abi.encodeWithSignature("claimWhalePass(uint32)", uint32(0)));
        assertFalse(ok, "a holder opening new far-future lanes is refused");
        assertEq(bytes4(err), bytes4(keccak256("RngLocked()")), "refused by the lock");
        uint256[] memory freshAfter = _owed(freshId, lvl);
        for (uint256 i; i < freshAfter.length; ++i) assertEq(freshAfter[i], freshBefore[i], "a refused claim wrote nothing");
    }

    function test_HalfPassClaimAfterWordLeavesTheWordsSelectionsUnchanged() public {
        _strict(ROUTE_CLAIM);
    }

    function test_WhalePassTopUpAfterWordCannotBeRolledByThatWord() public {
        _strict(ROUTE_WHALE);
    }

    function test_LazyPassRenewalAfterWordCannotBeRolledByThatWord() public {
        _strict(ROUTE_LAZY);
    }

    function test_VaultPassPurchaseAfterWordCannotBeRolledByThatWord() public {
        _strict(ROUTE_VAULT);
    }

    /// @dev Every queue event of the claim names `id` and levels inside level + 1 .. level + 100.
    function _assertQueuedAboveLevel(Vm.Log[] memory logs, uint32 id, uint24 lvl) private {
        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game) || logs[i].topics.length < 2) continue;
            if (logs[i].topics[0] == QUEUED && uint32(uint256(logs[i].topics[1])) == id) {
                (uint24 target,) = abi.decode(logs[i].data, (uint24, uint32));
                assertGt(target, lvl, "a queued level above the current one");
                assertLe(target, lvl + 100, "a queued level within 100");
                ++seen;
            } else if (logs[i].topics[0] == QUEUED_RANGE && uint32(uint256(logs[i].topics[1])) == id) {
                (uint24 start, uint24 n, uint24 stride,) = abi.decode(logs[i].data, (uint24, uint24, uint24, uint32));
                assertGt(start, lvl, "a range starts above the current level");
                assertLe(uint256(start) + uint256(n == 0 ? 0 : n - 1) * stride, uint256(lvl) + 100, "a range ends within level + 100");
                ++seen;
            }
        }
        assertGt(seen, 0, "the claim queued entries");
    }

    /// @dev Mine until the day and every later session it opens is complete. Every later request is
    ///      answered with a word derived from its own id and `salt`. A log is rolled under the known word
    ///      when the call began with the known request live; the holder's runs are attributed by the
    ///      request live at the start of the call that rolled them.
    function _finish(uint256 knownReq, uint256 salt, uint32 holder) private returns (Run memory r) {
        bool sawLater;
        delete _kt;
        delete _kh;
        delete _hr;
        for (uint256 i; i < 300; ++i) {
            if (game.rngComplete() && !game.advanceDue() && !game.rngLocked()) {
                r.finished = true;
                break;
            }
            _answerStale(salt);
            uint256 live = mockVRF.lastRequestId();
            if (live > knownReq && !sawLater) {
                sawLater = true;
                r.profileKnownEnd = _profile(holder);
            }
            vm.recordLogs();
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            Vm.Log[] memory logs = vm.getRecordedLogs();
            bytes32 span;
            bool spanRead;
            for (uint256 j; j < logs.length; ++j) {
                if (logs[j].emitter != address(game) || logs[j].topics.length == 0) continue;
                if (logs[j].topics[0] == MINER_WORK_SIG) continue;
                bool holderRun = logs[j].topics[0] == TRAITS && uint32(uint256(logs[j].topics[1])) == holder;
                if (holderRun) {
                    if (!spanRead) {
                        span = _profileSpan(holder);
                        spanRead = true;
                    }
                    _hr.push(keccak256(abi.encode(logs[j].topics, logs[j].data, span)));
                    if (live <= knownReq) ++r.holderRunsUnderKnown;
                    else ++r.holderRunsLater;
                }
                if (live <= knownReq) {
                    bytes memory shown = _amountsDropped(logs[j].topics[0], logs[j].data);
                    r.knownDigest = keccak256(abi.encode(r.knownDigest, logs[j].topics, shown));
                    _kt.push(keccak256(abi.encode(logs[j].topics, shown)));
                    _kh.push(logs[j].topics[0]);
                    ++r.knownLogs;
                }
            }
            if (!ok) break;
        }
        // The loop ends only on completion; a mineRun that fails leaves the work undone and fails here.
        if (!r.finished) r.finished = game.rngComplete() && !game.advanceDue() && !game.rngLocked();
        if (!sawLater) r.profileKnownEnd = _profile(holder);
        r.profileEnd = _profile(holder);
        r.trail = _kt;
        r.heads = _kh;
        r.holderRecords = _hr;
    }

    /// @dev The one amount record a pass purchase moves: the six pool balances of the daily snapshot are
    ///      zeroed (the day stays). The purchase's money is in those balances by design; every other word of
    ///      every other log is compared as emitted.
    function _amountsDropped(bytes32 topic0, bytes memory data) private pure returns (bytes memory kept) {
        kept = bytes.concat(data);
        if (topic0 != keccak256("PrizePoolDailySnapshot(uint256,uint256,uint256,uint256,uint256,uint256,uint24)")) return kept;
        for (uint256 w; w < 6 && (w + 1) * 32 <= kept.length; ++w) {
            assembly ("memory-safe") { mstore(add(add(kept, 32), mul(w, 32)), 0) }
        }
    }

    /// @dev Name every event kind whose data differs between two known-session trails (diagnostic).
    function _listDifferences(Run memory a, Run memory b) private {
        for (uint256 i; i < a.trail.length && i < b.trail.length; ++i) {
            if (a.trail[i] == b.trail[i]) continue;
            emit log_named_bytes32("known-session event kind whose data differs", a.heads[i]);
        }
    }

    /// @dev Answer the live request when it is unanswered and the daily lock is not held: with the word
    ///      derived from its id and `salt` (salt 0: the fixture's constant, used only before the known word).
    function _answerStale(uint256 salt) private {
        uint256 id = mockVRF.lastRequestId();
        if (id == 0) return;
        (,, bool fulfilled) = mockVRF.pendingRequests(id);
        if (fulfilled || game.rngLocked()) return;
        mockVRF.fulfillRandomWords(id, salt == 0 ? 777 : (uint256(keccak256(abi.encode(id, salt))) | 2));
    }

    function _complete() private {
        for (uint256 i; i < 500; ++i) {
            uint256 id = mockVRF.lastRequestId();
            if (id != 0) {
                (,, bool fulfilled) = mockVRF.pendingRequests(id);
                if (!fulfilled) mockVRF.fulfillRandomWords(id, 0xC0FFEE);
            }
            if (game.rngComplete() && !game.advanceDue() && !game.rngLocked()) return;
            game.mineRun{gas: 15_000_000}(0);
        }
        revert("fixture: engine did not reach idle");
    }
}
