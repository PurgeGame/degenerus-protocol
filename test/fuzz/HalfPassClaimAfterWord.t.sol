// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {TicketQueueStorage as TQ} from "./helpers/TicketQueueStorage.sol";
import {GameSlotKeys} from "../helpers/GameSlots.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {IDegenerusGame, MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {EntropyLib} from "../../contracts/libraries/EntropyLib.sol";
import {RngTags} from "../../contracts/libraries/RngTags.sol";
import {BitPackingLib} from "../../contracts/libraries/BitPackingLib.sol";

/// @title HalfPassClaimAfterWord -- tickets added after a word is known cannot be rolled by that word.
/// @notice The rule: it is impossible to know what traits your tickets will roll if you claim them
///         (or buy them) now rather than not. A daily request is answered and its word is known. A
///         holder then adds tickets by one of four routes: a half-pass claim, a whale pass top-up, a
///         lazy pass renewal, and a Vault purchase (the call `directAction` forwards). The claim is
///         witnessed under the daily lock for a holder with open lanes (a top-up; a fresh holder's
///         claim is refused there with `RngLocked`) and after the lock is released, with the known
///         word's boxes still opening, for a top-up holder and for a fresh holder. The other routes
///         are witnessed under the lock. Every half pass comes from a deity's whale-pass boon
///         (`giveBoon`); the boon for the claim is given in both twins, so they differ only by the
///         claim.
///         Each case runs from one snapshot: the twin without the addition and the addition, each
///         with every later request answered by a word derived from its request id and one of two
///         salts, and the addition once more from a second known word. Every run mines the request
///         day and the next EXTRA_DAYS days to idle. A holder run is a `TraitsGenerated` record or
///         an `EntryTraitsRevealed` record naming the holder; its outcome is the holder's per-trait
///         entry change at the run's own level across the call that rolled it (the call is run,
///         reverted to read the counts before it, and replayed with the same logs). Asserted:
///         - every log of every emitter while the known request is the live one equals the twin's
///           (only the amount words named in `_amountsDropped` are zeroed), in both salts; the
///           known session differs under the second known word, so the comparison is live;
///         - the holder's runs under the known request, outcomes included, are the twin's own, and
///           the twin's holder has no run under a later request (its entries end the same under
///           both salts); a fresh holder's twin has no holder run at all;
///         - the addition adds holder runs, and every one is rolled under a later request, its
///           outcome differs under the other salt (the later word picks the traits), and under the
///           second known word the same run (stream keys and sizes) has the same outcome (the known
///           word does not pick them). The second known word is the first of KNOWN_WORD_2 + i whose
///           own session queues no other holder entries into an added run, so the run's records are
///           the same and only the word differs (for the Vault route KNOWN_WORD_2's session queues
///           Vault entries into the run, so a later candidate is taken);
///         - every run drains its sessions to completion.
///         Not witnessed: added entries at levels not rolled within the mined days (in this fixture
///         only level + 1 is rolled, on the next day). The lazy route clears the lazier's freeze
///         level with vm.store, standing in for the levels that pass before the renewal window.
contract HalfPassClaimAfterWord is DeployProtocol {
    bytes32 private constant MINER_WORK_SIG = keccak256("MinerWork(address,uint8,uint256,uint256)");
    bytes32 private constant POOL_SNAPSHOT_SIG =
        keccak256("PrizePoolDailySnapshot(uint256,uint256,uint256,uint256,uint256,uint256,uint24)");
    bytes32 private constant STAKE_UPDATED_SIG = keccak256("CoinflipStakeUpdated(uint32,uint24,uint256,uint256)");
    bytes32 private constant TRAITS = keccak256("TraitsGenerated(uint32,uint256,uint32)");
    bytes32 private constant QUEUED = keccak256("EntriesQueued(uint32,uint24,uint32)");
    bytes32 private constant QUEUED_RANGE = keccak256("EntriesQueuedRange(uint32,uint24,uint24,uint24,uint32)");
    bytes32 private constant DEITY_BOON = keccak256("DeityBoonIssued(uint32,uint32,uint24,uint8,uint8)");
    uint24 private constant SLOT_BIT = uint24(1) << 23;
    uint24 private constant FAR_BIT = uint24(1) << 22;
    uint256 private constant KNOWN_WORD = 0x4A1F;
    uint256 private constant KNOWN_WORD_2 = 0x51D3_9E37;
    uint256 private constant EXTRA_DAYS = 2;
    uint256 private constant SECOND_WORD_TRIES = 32;
    uint8 private constant BOON_WHALE_PASS = 28;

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
    uint24 private requestDay;
    address[3] private boxer;

    // Three deity wallets whose menus for the request day carry a whale pass.
    address[3] private deityAddr;
    uint32[3] private deityId;
    uint8[3] private deitySlot;

    struct Run {
        bytes32 knownDigest;
        uint256 knownLogs;
        bytes32 knownRuns;
        uint256 runsUnderKnown;
        uint256 runsLater;
        uint256 roundRecords;
        uint256 queuedUnderKnown;
        uint24[] level;
        bytes32[] outcome;
        bool[] later;
        bytes32[] keys;
        bool finished;
        address[] kEmitter;
        bytes32[] kTopic0;
        bytes32[] kHash;
    }

    address[] private _ke;
    bytes32[] private _k0;
    bytes32[] private _kx;
    // The twin's known-session log hashes: a differing log of a later run is named (diagnostic).
    bytes32[] private _ref;

    // Holder runs of the current `_finish`, kept in storage across the replay snapshots.
    uint24[] private _lv;
    bytes32[] private _oc;
    bool[] private _lt;
    bytes32[] private _rk;
    // Added runs the known-word control checked.
    uint256 private controlled;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        mockVRF.fundSubscription(1, 1_000 ether);
        vm.deal(address(game), 1_000 ether);
        _complete();
        // A second processed day, so the words of the setup day and the day before it are retained:
        // the deity menus of the setup day and the request day are fixed by them.
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _complete();
        requestDay = game.currentDayView_g542950() + 1;
        _makeDeities();
        topUpId = _giveWalletId(topUp);
        freshId = _giveWalletId(fresh);
        whalerId = _giveWalletId(whaler);
        lazierId = _giveWalletId(lazier);
        vm.deal(whaler, 1_000 ether);
        vm.deal(lazier, 1_000 ether);
        vm.deal(address(vault), 600 ether);
        vaultId = game.walletIdOf_g3120(address(vault));
        for (uint256 i; i < 3; ++i) {
            boxer[i] = makeAddr(string(abi.encodePacked("boxer", i)));
            _giveWalletId(boxer[i]);
            vm.deal(boxer[i], 100 ether);
        }
        // The holders open their lanes before the request, so a later addition is a top-up. The
        // top-up holder's half passes come from a deity's boon of the setup day.
        _boon(0, topUpId);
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

    // ------------------------------------------------------------------------------------------
    // Fixture
    // ------------------------------------------------------------------------------------------

    /// @dev Wallets holding the deity-pass flag whose menu carries a whale pass in one slot: the first
    ///      for the setup day, the other two for the request day. Wallets are registered until three
    ///      such menus are found. A menu is fixed by the preceding day's word, the wallet id, the day
    ///      and the slot.
    function _makeDeities() private {
        uint24 setupDay = requestDay - 1;
        uint256[2] memory prev = [game.rngWordForDay(setupDay - 1), game.rngWordForDay(setupDay)];
        require(prev[0] != 0 && prev[1] != 0, "fixture: the menu words are retained");
        uint256 found;
        for (uint256 k; k < 12000 && found < 3; ++k) {
            address a = address(uint160(0xDE170000 + k));
            uint32 id = _giveWalletId(a);
            uint24 day = found == 0 ? setupDay : requestDay;
            for (uint8 slot; slot < 3; ++slot) {
                if (!_whaleSlot(prev[found == 0 ? 0 : 1], id, day, slot)) continue;
                bytes32 packed = GameSlotKeys.mintPacked(id);
                vm.store(address(game), packed,
                    bytes32(uint256(vm.load(address(game), packed)) | (uint256(1) << BitPackingLib.HAS_DEITY_PASS_SHIFT)));
                deityAddr[found] = a;
                deityId[found] = id;
                deitySlot[found] = slot;
                ++found;
                break;
            }
        }
        require(found == 3, "fixture: three wallet ids whose menus carry a whale pass");
    }

    function _whaleSlot(uint256 prev, uint32 id, uint24 day, uint8 slot) private pure returns (bool) {
        uint256 roll = uint256(EntropyLib.hash4(RngTags.DEITY_MENU, prev, (uint256(id) << 24) | day, slot)) % 2766;
        if (roll >= 982) roll += 50;
        if (roll >= 1072) roll += 40;
        return roll >= 1446 && roll < 1448;
    }

    function _lane(uint32 id) private view returns (uint256) {
        return uint256(vm.load(address(game), GameSlotKeys.walletElement(id))) >> 192;
    }

    /// @dev Deity `d` gives its whale-pass boon of the day to `id`: two half passes on the lane.
    function _boon(uint256 d, uint32 id) private {
        uint256 lane0 = _lane(id);
        vm.recordLogs();
        vm.prank(deityAddr[d]);
        game.giveBoon(deityId[d], id, deitySlot[d]);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool issued;
        for (uint256 j; j < logs.length; ++j) {
            if (logs[j].topics.length == 4 && logs[j].topics[0] == DEITY_BOON) {
                (, uint8 boonType) = abi.decode(logs[j].data, (uint8, uint8));
                assertEq(boonType, BOON_WHALE_PASS, "the issued boon is a whale pass");
                issued = true;
            }
        }
        assertTrue(issued, "giveBoon issued the boon");
        assertEq(_lane(id), lane0 + 2, "the boon put two half passes on the lane");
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

    function _walletOf(uint32 id) private view returns (address) {
        if (id == vaultId) return address(vault);
        if (id == topUpId) return topUp;
        if (id == freshId) return fresh;
        return id == whalerId ? whaler : lazier;
    }

    function _holderId(uint8 route) private view returns (uint32) {
        return route == ROUTE_CLAIM ? topUpId : route == ROUTE_WHALE ? whalerId : route == ROUTE_LAZY ? lazierId : vaultId;
    }

    /// @dev The holder's entry count per trait at `lvl`.
    function _counts(uint32 id, uint24 lvl) private view returns (uint24[256] memory c) {
        address who = _walletOf(id);
        for (uint256 trait; trait < 256; ++trait) {
            (c[trait],,) = game.getEntries(uint8(trait), lvl, 0, type(uint32).max, who);
        }
    }

    // ------------------------------------------------------------------------------------------
    // Request, word, window
    // ------------------------------------------------------------------------------------------

    /// @dev The request day's daily request, out and unanswered.
    function _request() private returns (uint256 knownReq) {
        for (uint256 i; i < 300 && !game.rngLocked(); ++i) {
            _answerPreRequest();
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", type(uint32).max));
            if (!ok) break;
        }
        assertTrue(game.rngLocked(), "the daily request is out");
        assertEq(game.currentDayView_g542950(), requestDay, "the request day is the fixture's");
        knownReq = mockVRF.lastRequestId();
    }

    /// @dev Answer the daily request with `word`. With `unlocked`, mine the known word in small
    ///      allowances until the daily lock is released, with no new request out.
    function _deliver(uint256 knownReq, uint256 word, bool unlocked) private {
        mockVRF.fulfillRandomWords(knownReq, word);
        assertTrue(game.isRngFulfilled(), "the word is known");
        assertTrue(game.rngLocked(), "the daily lock is held");
        if (!unlocked) return;
        for (uint256 i; i < 800 && game.rngLocked(); ++i) {
            assertEq(mockVRF.lastRequestId(), knownReq, "no request follows the known one before the unlock");
            assertTrue(_step(), "a mining call makes progress");
        }
        assertFalse(game.rngLocked(), "the daily lock is released");
        assertEq(mockVRF.lastRequestId(), knownReq, "the known request is the live one at the window");
        assertTrue(game.boxesPending(), "the known word's boxes are still opening at the window");
    }

    function _step() private returns (bool ok) {
        uint256[5] memory ladder = [uint256(2_000_000), 3_500_000, 6_000_000, 10_000_000, 16_700_000];
        for (uint256 r; r < ladder.length; ++r) {
            (ok,) = address(game).call{gas: ladder[r]}(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (ok) return true;
        }
    }

    /// @dev The half passes the case's claim takes, given in both twins.
    function _prepare(uint8 route, bool unlocked, uint32 holder) private {
        if (route != ROUTE_CLAIM) return;
        if (holder == topUpId) _boon(1, topUpId);
        if (!unlocked || holder == freshId) _boon(2, freshId);
    }

    function _act(uint8 route, bool unlocked, uint32 holder) private {
        if (route == ROUTE_CLAIM) {
            _assertClaimShape(holder);
            if (!unlocked) _assertFreshRefused();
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

    // ------------------------------------------------------------------------------------------
    // The witness
    // ------------------------------------------------------------------------------------------

    function _witness(uint8 route, bool unlocked, uint32 holder) private {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        if (route == ROUTE_CLAIM) {
            // Three boxes in the cohort the known word consumes keep it consuming after the unlock.
            // A claim moves no money, so the boxes' amounts are the same in every twin.
            (,,,, uint256 priceWei) = game.purchaseInfo_g1027();
            for (uint256 i; i < 3; ++i) {
                vm.prank(boxer[i]);
                game.purchaseOrderFor{value: priceWei + 0.5 ether}(
                    0, 400, BoxOrderLib.boCustomFloor(0.5 ether), bytes32(0), MintPaymentKind.DirectEth, false
                );
            }
        }
        uint256 knownReq = _request();
        uint256 pre = vm.snapshotState();

        _deliver(knownReq, KNOWN_WORD, unlocked);
        _prepare(route, unlocked, holder);
        uint256 snap = vm.snapshotState();
        Run memory q1 = _finish(knownReq, 1, holder);
        assertTrue(vm.revertToState(snap));
        _ref = q1.kHash;
        Run memory q2 = _finish(knownReq, 2, holder);
        assertTrue(vm.revertToState(snap));
        _ref = q1.kHash;
        _act(route, unlocked, holder);
        Run memory a1 = _finish(knownReq, 1, holder);
        assertTrue(vm.revertToState(snap));
        _ref = q1.kHash;
        _act(route, unlocked, holder);
        Run memory a2 = _finish(knownReq, 2, holder);

        // The second known word: the first of KNOWN_WORD_2 + i whose session leaves every added run's
        // records (stream keys and sizes) as they are under the first word, so the comparison of
        // outcomes isolates the word. A word whose session queues other entries for the holder at an
        // added run's level changes that run's records and is passed over.
        Run memory k2;
        uint256 tries;
        for (; tries < SECOND_WORD_TRIES; ++tries) {
            assertTrue(vm.revertToState(pre));
            _deliver(knownReq, KNOWN_WORD_2 + tries, unlocked);
            _prepare(route, unlocked, holder);
            _act(route, unlocked, holder);
            k2 = _finish(knownReq, 1, holder);
            if (_addedRecordsKept(a1, q1, k2)) break;
        }
        emit log_named_uint("second known words passed over", tries);
        require(tries < SECOND_WORD_TRIES, "no second known word within the bound keeps the added runs' records");

        _report(q1, "twin, salt 1");
        _report(q2, "twin, salt 2");
        _report(a1, "addition, salt 1");
        _report(a2, "addition, salt 2");
        _report(k2, "addition, second known word, salt 1");
        assertTrue(q1.finished && q2.finished && a1.finished && a2.finished && k2.finished, "every run completed its sessions");

        // The known session: the addition's equals the twin's, in both salts; the later word does not
        // reach it; another known word changes it.
        assertGt(q1.knownLogs, 0, "the known session logged its work");
        assertEq(a1.knownLogs, q1.knownLogs, "known word: same number of logs (salt 1)");
        assertEq(a2.knownLogs, q1.knownLogs, "known word: same number of logs (salt 2)");
        assertEq(a1.knownDigest, q1.knownDigest, "known word: same logs (salt 1)");
        assertEq(a2.knownDigest, q1.knownDigest, "known word: same logs (salt 2)");
        assertEq(q2.knownDigest, q1.knownDigest, "the later word does not reach the known session");
        assertTrue(k2.knownDigest != q1.knownDigest, "another known word changes the known session");
        // The holder's runs under the known request are the twin's, outcomes included.
        assertEq(q2.knownRuns, q1.knownRuns, "twins: the same holder runs under the known request");
        assertEq(a1.knownRuns, q1.knownRuns, "no added or changed holder run under the known request (salt 1)");
        assertEq(a2.knownRuns, q1.knownRuns, "no added or changed holder run under the known request (salt 2)");
        // In the mined days the twin's holder has no run under a later request: its runs are the known
        // session's, so its entries end the same under both salts.
        assertEq(q1.runsLater + q2.runsLater, 0, "the twin's holder has no run under a later request");
        if (holder == freshId) {
            assertEq(q1.level.length + q2.level.length, 0, "the fresh holder's twin has no holder run");
        }

        uint256 added1 = _assertAddedRunsFollowTheLaterWord(a1, q1, a2, k2);
        Run memory none;
        uint256 added2 = _assertAddedRunsFollowTheLaterWord(a2, q2, a1, none);
        emit log_named_uint("holder runs the addition adds (salt 1)", added1);
        emit log_named_uint("added runs under the known-word control", controlled);
        assertEq(controlled, added1, "every added run meets the known-word control");
        emit log_named_uint("holder runs the addition adds (salt 2)", added2);
        assertGt(added1, 0, "the addition adds holder runs (salt 1)");
        assertGt(added2, 0, "the addition adds holder runs (salt 2)");
    }

    /// @dev Every run of `a` absent from its twin `q` (same level and outcome, counted as a multiset) is
    ///      rolled under a later request, has no identical run at its level in `other` (the other salt)
    ///      and, when `k` holds runs, has an identical run at its level in `k` (the other known word).
    function _assertAddedRunsFollowTheLaterWord(Run memory a, Run memory q, Run memory other, Run memory k)
        private
        returns (uint256 added)
    {
        bool[] memory used = new bool[](q.level.length);
        bool[] memory usedK = new bool[](k.level.length);
        bool checkK = k.level.length != 0;
        for (uint256 i; i < a.level.length; ++i) {
            if (_take(q, used, a.level[i], a.outcome[i])) continue;
            ++added;
            emit log_named_uint("added holder run at level", a.level[i]);
            assertTrue(a.later[i], "an added holder run is rolled under a later request");
            assertFalse(_has(other, a.level[i], a.outcome[i]), "an added run's traits differ under another later word");
            if (!checkK) continue;
            // The known-word control: the same run (stream keys and sizes) under the second known word
            // has the same outcome.
            uint256 m = _sameRecords(k, usedK, a.level[i], a.keys[i]);
            assertGt(m, 0, "the added run has the same records under the second known word");
            assertEq(k.outcome[m - 1], a.outcome[i], "an added run's traits are the same under another known word");
            ++controlled;
        }
    }

    /// @dev Whether every run of `a` absent from its twin `q` has a later run with the same level and
    ///      records in `k`.
    function _addedRecordsKept(Run memory a, Run memory q, Run memory k) private pure returns (bool) {
        bool[] memory used = new bool[](q.level.length);
        bool[] memory usedK = new bool[](k.level.length);
        for (uint256 i; i < a.level.length; ++i) {
            if (_take(q, used, a.level[i], a.outcome[i])) continue;
            if (_sameRecords(k, usedK, a.level[i], a.keys[i]) == 0) return false;
        }
        return true;
    }

    function _sameRecords(Run memory r, bool[] memory used, uint24 lvl, bytes32 keys) private pure returns (uint256) {
        for (uint256 j; j < r.level.length; ++j) {
            if (!used[j] && r.later[j] && r.level[j] == lvl && r.keys[j] == keys) {
                used[j] = true;
                return j + 1;
            }
        }
        return 0;
    }

    /// @dev A Game queue record naming the holder.
    function _queuedFor(Vm.Log memory l, uint32 holder) private view returns (bool) {
        return l.emitter == address(game) && l.topics.length >= 2 && (l.topics[0] == QUEUED || l.topics[0] == QUEUED_RANGE)
            && uint32(uint256(l.topics[1])) == holder;
    }

    function _take(Run memory r, bool[] memory used, uint24 lvl, bytes32 oc) private pure returns (bool) {
        for (uint256 j; j < r.level.length; ++j) {
            if (!used[j] && r.level[j] == lvl && r.outcome[j] == oc) {
                used[j] = true;
                return true;
            }
        }
        return false;
    }

    function _has(Run memory r, uint24 lvl, bytes32 oc) private pure returns (bool) {
        for (uint256 j; j < r.level.length; ++j) if (r.level[j] == lvl && r.outcome[j] == oc) return true;
        return false;
    }

    /// @dev The holder's `TraitsGenerated` keys and sizes at `lvl` in `logs` (diagnostic).
    function _runKeys(Vm.Log[] memory logs, uint32 holder, uint24 lvl) private view returns (bytes32 h) {
        for (uint256 j; j < logs.length; ++j) {
            if (logs[j].emitter != address(game) || logs[j].topics.length != 2 || logs[j].topics[0] != TRAITS) continue;
            if (uint32(uint256(logs[j].topics[1])) != holder) continue;
            (uint256 baseKey, uint32 take) = abi.decode(logs[j].data, (uint256, uint32));
            // One record reads as its key with the size in bits 64..95 (zero in a key); more fold.
            if (uint24(baseKey >> 224) != lvl) continue;
            h = h == 0 ? bytes32(baseKey | (uint256(take) << 64)) : keccak256(abi.encode(h, baseKey, take));
        }
    }

    /// @dev Name each holder `TraitsGenerated` record at `lvl` in `logs` (diagnostic): the key with
    ///      the size in bits 64..95.
    function _nameRecords(Vm.Log[] memory logs, uint32 holder, uint24 lvl) private {
        for (uint256 j; j < logs.length; ++j) {
            if (logs[j].emitter != address(game) || logs[j].topics.length != 2 || logs[j].topics[0] != TRAITS) continue;
            if (uint32(uint256(logs[j].topics[1])) != holder) continue;
            (uint256 baseKey, uint32 take) = abi.decode(logs[j].data, (uint256, uint32));
            if (uint24(baseKey >> 224) == lvl) emit log_named_bytes32("  later holder record", bytes32(baseKey | (uint256(take) << 64)));
        }
    }

    function _report(Run memory r, string memory tag) private {
        emit log_named_string("run", tag);
        emit log_named_uint("known-session logs", r.knownLogs);
        emit log_named_uint("holder runs under the known request", r.runsUnderKnown);
        emit log_named_uint("holder runs under later requests", r.runsLater);
        emit log_named_uint("holder round-path records", r.roundRecords);
        emit log_named_uint("holder queue records under the known request", r.queuedUnderKnown);
        for (uint256 i; i < r.level.length; ++i) {
            emit log_named_uint("  run level", r.level[i]);
            emit log_named_uint("  run under a later request", r.later[i] ? 1 : 0);
            emit log_named_bytes32("  run outcome", r.outcome[i]);
            emit log_named_bytes32("  run keys", r.keys[i]);
        }
    }

    // ------------------------------------------------------------------------------------------
    // Claim shape
    // ------------------------------------------------------------------------------------------

    /// @dev The half-pass claim lands: it takes the lane, its queue events lie inside level + 1 ..
    ///      level + 100, read keys are unchanged, and nothing is written at or below the level.
    function _assertClaimShape(uint32 id) private {
        uint24 lvl = game.currentLvl();
        uint256 lane0 = _lane(id);
        assertGt(lane0, 0, "the holder has half passes to claim");
        uint256[] memory before_ = _owed(id, lvl);
        vm.recordLogs();
        vm.prank(_walletOf(id));
        game.claimWhalePass(0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_lane(id), 0, "the claim took the half passes");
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
        assertGt(raised, 0, "the claim raised entries at future levels");
    }

    /// @dev Under the daily lock a holder opening new far-future lanes is refused, and writes nothing.
    function _assertFreshRefused() private {
        uint24 lvl = game.currentLvl();
        uint256 lane0 = _lane(freshId);
        assertGt(lane0, 0, "the fresh holder has half passes");
        uint256[] memory freshBefore = _owed(freshId, lvl);
        vm.prank(fresh);
        (bool ok, bytes memory err) = address(game).call(abi.encodeWithSignature("claimWhalePass(uint32)", uint32(0)));
        assertFalse(ok, "a holder opening new far-future lanes is refused");
        assertEq(bytes4(err), bytes4(keccak256("RngLocked()")), "refused by the lock");
        assertEq(_lane(freshId), lane0, "a refused claim keeps the half passes");
        uint256[] memory freshAfter = _owed(freshId, lvl);
        for (uint256 i; i < freshAfter.length; ++i) assertEq(freshAfter[i], freshBefore[i], "a refused claim wrote nothing");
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

    // ------------------------------------------------------------------------------------------
    // Tests
    // ------------------------------------------------------------------------------------------

    /// @notice The claim under the daily lock by a holder with open lanes; a fresh holder's claim is
    ///         refused there.
    function test_HalfPassClaimAfterWordLeavesTheWordsSelectionsUnchanged() public {
        _witness(ROUTE_CLAIM, false, topUpId);
    }

    /// @notice The claim after the daily lock is released, by a holder with open lanes.
    function test_HalfPassTopUpClaimAfterUnlockCannotBeRolledByThatWord() public {
        _witness(ROUTE_CLAIM, true, topUpId);
    }

    /// @notice The claim after the daily lock is released, by a holder opening its first lanes.
    function test_HalfPassFreshClaimAfterUnlockCannotBeRolledByThatWord() public {
        _witness(ROUTE_CLAIM, true, freshId);
    }

    function test_WhalePassTopUpAfterWordCannotBeRolledByThatWord() public {
        _witness(ROUTE_WHALE, false, whalerId);
    }

    function test_LazyPassRenewalAfterWordCannotBeRolledByThatWord() public {
        _witness(ROUTE_LAZY, false, lazierId);
    }

    function test_VaultPassPurchaseAfterWordCannotBeRolledByThatWord() public {
        _witness(ROUTE_VAULT, false, vaultId);
    }

    // ------------------------------------------------------------------------------------------
    // Mining and records
    // ------------------------------------------------------------------------------------------

    /// @dev Mine the request day and the next EXTRA_DAYS days to idle. Every later request is
    ///      answered with a word derived from its id and `salt`. A log is under the known request when
    ///      its call began with the known request live: a word requested inside a call cannot be
    ///      delivered inside it, so nothing in that call is rolled by a later word.
    function _finish(uint256 knownReq, uint256 salt, uint32 holder) private returns (Run memory r) {
        delete _lv;
        delete _oc;
        delete _lt;
        delete _rk;
        delete _ke;
        delete _k0;
        delete _kx;
        uint256 named;
        uint256 day;
        for (uint256 i; i < 900; ++i) {
            if (game.rngComplete() && !game.advanceDue() && !game.rngLocked()) {
                if (day == EXTRA_DAYS) {
                    r.finished = true;
                    break;
                }
                ++day;
                vm.warp(vm.getBlockTimestamp() + 1 days);
            }
            _answer(salt);
            bool known = mockVRF.lastRequestId() == knownReq;
            (bool ok, Vm.Log[] memory logs) = _mine(holder, known);
            for (uint256 j; j < logs.length; ++j) {
                if (logs[j].emitter == address(this)) continue;
                if (_isRound(logs[j], holder)) ++r.roundRecords;
                if (!known) continue;
                if (_queuedFor(logs[j], holder)) ++r.queuedUnderKnown;
                bytes memory shown = _amountsDropped(logs[j]);
                r.knownDigest = keccak256(abi.encode(r.knownDigest, logs[j].emitter, logs[j].topics, shown));
                ++r.knownLogs;
                _ke.push(logs[j].emitter);
                _k0.push(logs[j].topics.length == 0 ? bytes32(0) : logs[j].topics[0]);
                _kx.push(keccak256(abi.encode(logs[j].emitter, logs[j].topics, shown)));
                uint256 at = _kx.length - 1;
                if (at < _ref.length && _ref[at] != _kx[at] && named < 8) {
                    ++named;
                    emit log_named_uint("known-session log differs from the twin's at index", at);
                    emit log_named_address("emitter", logs[j].emitter);
                    emit log_named_bytes32("topic0", _k0[at]);
                    emit log_named_bytes("data", shown);
                }
            }
            if (!ok) break;
        }
        r.kEmitter = _ke;
        r.kTopic0 = _k0;
        r.kHash = _kx;
        r.level = _lv;
        r.outcome = _oc;
        r.later = _lt;
        r.keys = _rk;
        for (uint256 i; i < _lv.length; ++i) {
            if (_lt[i]) {
                ++r.runsLater;
            } else {
                ++r.runsUnderKnown;
                r.knownRuns = keccak256(abi.encode(r.knownRuns, _lv[i], _oc[i]));
            }
        }
    }

    /// @dev One mining call. When it rolls a holder run, the call is reverted, the holder's counts
    ///      before it are read at each run's level, and the call is replayed; the replay must log the
    ///      same records. Each run level's per-trait change is pushed as one outcome.
    function _mine(uint32 holder, bool known) private returns (bool ok, Vm.Log[] memory logs) {
        uint256 s = vm.snapshotState();
        vm.recordLogs();
        (ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
        logs = vm.getRecordedLogs();
        uint24[] memory lv = _holderLevels(logs, holder);
        if (lv.length == 0) {
            vm.deleteStateSnapshot(s);
            return (ok, logs);
        }
        uint24[256][] memory after_ = new uint24[256][](lv.length);
        for (uint256 k; k < lv.length; ++k) after_[k] = _counts(holder, lv[k]);
        bytes32 first = _logsHash(logs);
        assertTrue(vm.revertToStateAndDelete(s));
        for (uint256 k; k < lv.length; ++k) {
            uint24[256] memory before_ = _counts(holder, lv[k]);
            uint256 total;
            for (uint256 t; t < 256; ++t) {
                assertGe(after_[k][t], before_[t], "a run only adds entries");
                after_[k][t] -= before_[t];
                total += after_[k][t];
            }
            assertGt(total, 0, "the run added entries at its level");
            _lv.push(lv[k]);
            _oc.push(keccak256(abi.encode(after_[k])));
            _lt.push(!known);
            _rk.push(_runKeys(logs, holder, lv[k]));
            if (!known) _nameRecords(logs, holder, lv[k]);
        }
        vm.recordLogs();
        (bool ok2,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
        logs = vm.getRecordedLogs();
        assertEq(ok2, ok, "the replayed call has the same result");
        assertEq(_logsHash(logs), first, "the replayed call logs the same records");
    }

    function _logsHash(Vm.Log[] memory logs) private view returns (bytes32 h) {
        for (uint256 j; j < logs.length; ++j) {
            bytes memory shown = _amountsDropped(logs[j]);
            h = keccak256(abi.encode(h, logs[j].emitter, logs[j].topics, shown));
        }
    }

    /// @dev The distinct levels of the holder's runs in `logs`: `TraitsGenerated` records (level in
    ///      bits 224..247 of the key) and `EntryTraitsRevealed` records (a topic of level << 160 | id).
    function _holderLevels(Vm.Log[] memory logs, uint32 holder) private view returns (uint24[] memory out) {
        uint24[] memory buf = new uint24[](logs.length * 4 + 1);
        uint256 n;
        for (uint256 j; j < logs.length; ++j) {
            if (logs[j].emitter != address(game) || logs[j].topics.length == 0) continue;
            if (logs[j].topics[0] == TRAITS && logs[j].topics.length == 2 && uint32(uint256(logs[j].topics[1])) == holder) {
                (uint256 baseKey,) = abi.decode(logs[j].data, (uint256, uint32));
                n = _addLevel(buf, n, uint24(baseKey >> 224));
            } else if (_isRound(logs[j], holder)) {
                for (uint256 q; q < 4; ++q) {
                    uint256 t = uint256(logs[j].topics[q]);
                    if (uint32(t) == holder && (t >> 32) & ((uint256(1) << 128) - 1) == 0 && t >> 160 != 0) {
                        n = _addLevel(buf, n, uint24(t >> 160));
                    }
                }
            }
        }
        out = new uint24[](n);
        for (uint256 i; i < n; ++i) out[i] = buf[i];
    }

    function _addLevel(uint24[] memory buf, uint256 n, uint24 lvl) private pure returns (uint256) {
        for (uint256 i; i < n; ++i) if (buf[i] == lvl) return n;
        buf[n] = lvl;
        return n + 1;
    }

    /// @dev An anonymous `EntryTraitsRevealed` record with a topic naming the holder.
    function _isRound(Vm.Log memory l, uint32 holder) private view returns (bool) {
        if (l.emitter != address(game) || l.topics.length != 4 || l.data.length != 32) return false;
        for (uint256 q; q < 4; ++q) {
            uint256 t = uint256(l.topics[q]);
            if (uint32(t) == holder && (t >> 32) & ((uint256(1) << 128) - 1) == 0 && t >> 160 != 0 && t >> 184 == 0) {
                return true;
            }
        }
        return false;
    }

    /// @dev The amount words dropped from the known-session comparison, keyed by emitter and event:
    ///      the six pool balances of the Game's daily snapshot and the stake amount and running total of
    ///      Coinflip's `CoinflipStakeUpdated` (a pass purchase's money is in them by design), and the
    ///      miner's measured gas and reward. Topics, and every other word of every log, are compared as
    ///      emitted.
    function _amountsDropped(Vm.Log memory l) private view returns (bytes memory kept) {
        kept = bytes.concat(l.data);
        bytes32 topic0 = l.topics.length == 0 ? bytes32(0) : l.topics[0];
        uint256 from;
        uint256 to;
        if (l.emitter == address(game) && topic0 == POOL_SNAPSHOT_SIG) to = 6;
        else if (l.emitter == address(game) && topic0 == MINER_WORK_SIG) (from, to) = (1, 3);
        else if (l.emitter == address(coinflip) && topic0 == STAKE_UPDATED_SIG) to = 2;
        for (uint256 w = from; w < to && (w + 1) * 32 <= kept.length; ++w) {
            assembly ("memory-safe") { mstore(add(add(kept, 32), mul(w, 32)), 0) }
        }
    }

    /// @dev Answer the live request, when unanswered, with the word derived from its id and `salt`.
    function _answer(uint256 salt) private {
        uint256 id = mockVRF.lastRequestId();
        if (id == 0) return;
        (,, bool fulfilled) = mockVRF.pendingRequests(id);
        if (!fulfilled) mockVRF.fulfillRandomWords(id, uint256(keccak256(abi.encode(id, salt))) | 2);
    }

    /// @dev Before the daily request: answer a pending mid-day request with the fixture's constant.
    function _answerPreRequest() private {
        uint256 id = mockVRF.lastRequestId();
        if (id == 0) return;
        (,, bool fulfilled) = mockVRF.pendingRequests(id);
        if (fulfilled || game.rngLocked()) return;
        mockVRF.fulfillRandomWords(id, 777);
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
