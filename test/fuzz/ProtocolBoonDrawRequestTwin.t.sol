// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {DegenerusGameLens} from "../../contracts/DegenerusGameLens.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {DegenerusVaultShare} from "../../contracts/DegenerusVault.sol";
import {JackpotBattle} from "../../contracts/JackpotBattle.sol";

/// @dev The Craps table's player doors, by their account-keyed signatures.
interface ICrapsDoors {
    function applyCrapsPasses(uint32 id, uint24 startDay, uint8 count, bool high, uint32 chips) external;
    function buyFutureCrapsDays(uint32 id, uint24 startDay, uint8 count, bool high, uint32 chips) external;
    function donate(bool custom, uint256 index, uint24 granules) external returns (uint256);
    function enterBattle(uint32 id, uint64 slot, uint32 chips, uint16 multiple) external returns (uint256);
    function playCraps(uint32 id, uint32 chips, uint16 multiple) external returns (uint256);
    function throwCraps(uint32 id, uint256 period, uint32 chips, uint16 multiple) external returns (uint256);
    function upgradeDayWindows(uint32 id, uint24 day, uint8 periodMask) external returns (uint256);
}

/// @title ProtocolBoonDrawRequestTwin -- the Degenerette protocol boon draw is fixed at its request.
/// @notice A bet enters the protocol boon draw of its day with the bettor's activity score frozen
///         into the entry. After the next daily request, before and after its word, a smite on a
///         bettor, a FLIP deposit, a curse cure or one of the doors below changes no entry: the draw
///         awards the same boons to the same players and every protocol log of the session equals
///         the twin's. The order and the whale pass add entries; their records are rolled by later
///         words (a separate test varies the known and the later words). The two AFKing claims
///         (affiliate and FLIP) succeed and settle nothing, as no bettor holds a subscription;
///         they are pinned as calls without effect and witness nothing. The refusal-only doors,
///         each pinned to its selector: the Decimator burn (no window at level 0), the Craps
///         whole-day ticket, window throw and day-ticket upgrade (scheduled admissions are closed
///         from the day's reset until its word is applied), both foil claims, the deity pass, the
///         lazy pass, the subscription and the Vault's direct action (the daily lock, or an active
///         whale pass for the lazy pass), the FLIP redemption (its window is closed under the lock),
///         the growth bet (open only in a jackpot phase) and the sDGNRS redemption claim (only after
///         game over).
contract ProtocolBoonDrawRequestTwin is DeployProtocol {
    bytes32 private constant AWARDED = keccak256("ProtocolBoonDrawAwarded(uint32,uint32,uint24,uint8,uint32,uint8)");
    bytes32 private constant MINER_WORK = keccak256("MinerWork(address,uint8,uint256,uint256)");
    bytes32 private constant TRAITS_GENERATED = keccak256("TraitsGenerated(uint32,uint256,uint32)");
    bytes32 private constant PASSES_CREDITED = keccak256("CrapsPassesCredited(uint32,bool,uint256)");
    bytes32 private constant DAY_RESERVED = keccak256("CrapsDayReserved(uint32,uint24,bool)");
    bytes32 private constant BONUS_DONATED = keccak256("CrapsBonusDonated(bytes32,address,uint256,uint256)");
    bytes32 private constant SLIP_PLACED = keccak256("CrapsSlipPlaced(uint32,uint256)");
    uint256 private constant BETTORS = 5;

    DegenerusGameLens private lens;
    address[BETTORS] private bettors;
    address private deity;
    uint24 private ticketDay;
    uint64 private customSlot;
    uint256 private _round;

    function setUp() public {
        _deployProtocol();
        lens = new DegenerusGameLens();
        vm.warp(block.timestamp + 1 days);
        mockVRF.fundSubscription(1, 1_000 ether);
        deity = makeAddr("boon_deity");
        vm.deal(deity, 500 ether);
        vm.prank(deity);
        game.purchaseDeityPass{value: 200 ether}(0, 9, bytes32(0));
        vm.prank(ContractAddresses.GAME);
        coin.mintForGame_g152734(deity, 10_000 ether);
        for (uint256 i; i < BETTORS; ++i) {
            bettors[i] = makeAddr(string(abi.encodePacked("boon_bettor", i)));
            vm.deal(bettors[i], 1_000 ether);
            _giveWalletId(bettors[i]);
            // A purchase gives each bettor a live activity score.
            vm.prank(bettors[i]);
            game.purchaseOrderFor{value: 1 ether}(
                0, 400, BoxOrderLib.boCustomFloor(0), bytes32(0), MintPaymentKind.DirectEth, false);
        }
        _completeWork();
        _stageCraps();
        _completeWork();
    }

    /// @dev Craps state the doors act on: two normal pass credits for each of bettors 0..2 (a whale
    ///      pass below level 10 banks one per pass), a day ticket per bettor on the day the next
    ///      request is for, and a custom battle with one entrant that closes after the test.
    function _stageCraps() private {
        ticketDay = crapsBattle.currentDayIndex() + 1;
        for (uint256 i; i < BETTORS; ++i) {
            vm.prank(ContractAddresses.GAME);
            coin.mintForGame_g152734(bettors[i], 100_000 ether);
            vm.prank(bettors[i]);
            ICrapsDoors(address(crapsBattle)).buyFutureCrapsDays(0, ticketDay, 1, false, 0);
            if (i >= 3) continue;
            vm.recordLogs();
            vm.prank(bettors[i]);
            game.purchaseWhalePass{value: 4.8 ether}(0, 2, bytes32(0));
            assertTrue(_sawLog(vm.getRecordedLogs(), address(crapsBattle), PASSES_CREDITED), "fixture: pass credits");
        }
        vm.prank(ContractAddresses.OWNER_GOVERNANCE);
        customSlot = JackpotBattle(address(crapsBattle)).createBattle(
            600, 10, 5, 0, uint40(block.timestamp + 6 days), true, 0
        );
        vm.prank(deity);
        ICrapsDoors(address(crapsBattle)).enterBattle(0, customSlot, 0, 1);
    }

    function _sawLog(Vm.Log[] memory logs, address emitter, bytes32 topic0) private pure returns (bool) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics.length != 0 && logs[i].topics[0] == topic0) return true;
        }
        return false;
    }

    uint8 private constant MODE_SMITE = 1;
    uint8 private constant MODE_BUY = 2;
    uint8 private constant MODE_DECURSE = 3;
    uint8 private constant MODE_DOOR0 = 4;

    /// Smites and FLIP deposits for the bettors, and then one more writer of the
    /// bettors' quest and affiliate state per mode (the doors below), before and after the word.
    function testProtocolBoonDrawIgnoresPostRequestActivityChanges() public {
        _twin(false, MODE_SMITE, MODE_DOOR0 + DOORS - 1);
    }

    /// The bettors are cursed when they enter. After the request, a third party pays the cure for
    /// some of them before the word and for the rest after it, which raises their live scores.
    function testProtocolBoonDrawIgnoresPostRequestDecurse() public {
        _twin(true, MODE_DECURSE, MODE_DECURSE);
    }

    uint256 private constant KNOWN_WORD = 0xB00A;
    uint256 private constant OTHER_KNOWN_WORD = 0xB00B;

    /// @dev Entries for every bettor on both issuers' pools, then the next daily request.
    function _enterAndRequest(bool cursedAtEntry) private returns (uint24 day) {
        day = game.currentDayView_g542950();
        if (cursedAtEntry) {
            for (uint256 i; i < BETTORS; ++i) {
                uint32 id = game.walletIdOf_g3120(bettors[i]);
                vm.prank(deity);
                game.smite(9, id);
                assertGt(game.curseCountOf(bettors[i]), 0, "fixture: the bettor is cursed at entry");
            }
        }
        // Entries: every bettor bets on both issuers' pools (symbols 0 and 6).
        for (uint256 i; i < BETTORS; ++i) {
            vm.prank(bettors[i]);
            game.betDegenerette{value: 0.005 ether + i * 0.001 ether}(0, 0, uint128(0.005 ether + i * 0.001 ether), 1, 0);
            vm.prank(bettors[i]);
            game.betDegenerette{value: 0.005 ether}(0, 0, 0.005 ether, 1, 6);
        }
        assertEq(lens.protocolBoonPool(address(game), address(vault), day).entryCount, BETTORS, "entries are in the pool");
        for (uint256 i; i < BETTORS; ++i) (scoreAtEntry[i],) = game.playerActivityScore(bettors[i]);
        if (!cursedAtEntry) assertGt(scoreAtEntry[0], 0, "fixture: bettors carry a live score");

        // The next daily request.
        vm.warp(block.timestamp + 1 days);
        for (uint256 i; i < 200 && !game.rngLocked(); ++i) {
            _answerStale();
            game.mineRun(type(uint32).max);
        }
        assertTrue(game.rngLocked(), "the daily request is out");
        assertEq(crapsBattle.currentDayIndex(), ticketDay, "fixture: the day tickets are on the requested day");
        _knownReq = mockVRF.lastRequestId();
        _laterSalt = 1;
    }

    function _twin(bool cursedAtEntry, uint8 firstMode, uint8 lastMode) private {
        uint24 day = _enterAndRequest(cursedAtEntry);
        bytes32 entriesAtRequest = _entries(day);
        uint256 snap = vm.snapshotState();

        // Twin A: the word arrives with nothing in between.
        (bytes32 quiet, uint256 quietAwards) = _deliverAndFinish(KNOWN_WORD);
        bytes32 quietAwardDigest = _awardDigest;
        assertGt(quietAwards, 0, "the draw awarded boons");
        uint256 maskV = lens.protocolBoonPool(address(game), address(vault), day).awardedMask;
        uint256 maskS = lens.protocolBoonPool(address(game), address(sdgnrs), day).awardedMask;
        assertGt(maskV + maskS, 0, "pools recorded awards");
        Run memory quietRun = _takeRun();
        assertGt(quietRun.trail.length, 0, "the session has logs");
        // The twin runs on into a later request, so the records of entries a door adds can be
        // compared over the whole run.
        _driveLater();
        Run memory quietWhole = _takeRun();

        // Twin B: scores move after the request, before and after the word.
        bool pinned = true;
        for (uint8 mode = firstMode; mode <= lastMode; ++mode) {
            if (mode == MODE_DECURSE && !cursedAtEntry) continue;
            assertTrue(vm.revertToState(snap));
            _moveScores(mode, 0);
            assertEq(_entries(day), entriesAtRequest, "stored entries and scores are untouched before the word");
            mockVRF.fulfillRandomWords(_knownReq, KNOWN_WORD);
            _moveScores(mode, 1);
            assertEq(_entries(day), entriesAtRequest, "stored entries and scores are untouched after the word");
            for (uint256 i; i < BETTORS && mode < MODE_DOOR0; ++i) {
                (uint256 scoreNow,) = game.playerActivityScore(bettors[i]);
                if (mode == MODE_SMITE) assertLt(scoreNow, scoreAtEntry[i], "smites lowered the live score");
                else if (mode == MODE_DECURSE) assertGt(scoreNow, scoreAtEntry[i], "the cure raised the live score");
                else assertGe(scoreNow, scoreAtEntry[i], "the deposits did not lower the live score");
            }
            (bytes32 moved, uint256 movedAwards) = _finish();
            _logFirstDifference(mode, quietRun);
            assertEq(movedAwards, quietAwards, "same number of awards");
            assertEq(_awardDigest, quietAwardDigest, "the draw awards the same boons to the same players");
            if (mode >= MODE_DOOR0 && _addsEntries(mode - MODE_DOOR0)) {
                // A door that adds entries: every log under the known request equals the twin's,
                // and over the whole run the twin's logs are all present, every other one a
                // record of the entries the door added.
                assertEq(_knownDigest, quietRun.known, "the logs under the known request equal the twin's");
                _driveLater();
                _assertExtras(quietWhole, _takeRun(), mode - MODE_DOOR0);
            } else {
                assertEq(moved, quiet, "the session's protocol logs equal the twin's");
            }
            assertEq(lens.protocolBoonPool(address(game), address(vault), day).awardedMask, maskV, "same vault mask");
            assertEq(lens.protocolBoonPool(address(game), address(sdgnrs), day).awardedMask, maskS, "same sDGNRS mask");
            if (mode >= MODE_DOOR0 && !_doorOutcomesAsPinned(mode - MODE_DOOR0)) pinned = false;
        }
        assertTrue(pinned, "every door met its pinned outcome");
    }

    /// @dev The doors whose landed calls queue entries for the bettors.
    function _addsEntries(uint8 door) private pure returns (bool) {
        return door == D_ORDER || door == D_WHALE_PASS;
    }

    function _logFirstDifference(uint8 mode, Run memory q) private {
        emit log_named_uint("mode", mode);
        emit log_named_uint("protocol logs: quiet", q.trail.length);
        emit log_named_uint("protocol logs: moved", _trail.length);
        for (uint256 i; i < q.trail.length && i < _trail.length; ++i) {
            if (q.trail[i] == _trail[i]) continue;
            emit log_named_uint("first differing log", i);
            emit log_named_bytes32("quiet topic", q.heads[i]);
            emit log_named_bytes32("moved topic", _heads[i]);
            emit log_named_address("moved emitter", _emitters[i]);
            return;
        }
    }

    // ------------------------------------------------------------------------------------------
    // Records of the entries a door adds, by word
    // ------------------------------------------------------------------------------------------

    /// The order and the whale pass queue entries after the request. Each runs against its quiet
    /// twin under the known word K and later words S (run 1), under later words S' (run 2) and
    /// under another known word K' (run 3). The records the door adds over the whole run (the
    /// written run's logs less the quiet run's) are the same under K', so the known word selects
    /// none of them, and change under S', for entries added before the word and after it, so the
    /// later words roll them. Another known word changes the session's logs.
    function testEntryDoorRecordsFollowTheLaterWords() public {
        _enterAndRequest(false);
        uint256 snap = vm.snapshotState();
        uint8[2] memory doors = [D_ORDER, D_WHALE_PASS];
        bytes32 knownA;
        bytes32 knownB;
        for (uint256 d; d < 2; ++d) {
            Run memory q1 = _attrRun(snap, NO_DOOR, KNOWN_WORD, 1);
            Run memory w1 = _attrRun(snap, doors[d], KNOWN_WORD, 1);
            Run memory q2 = _attrRun(snap, NO_DOOR, KNOWN_WORD, 2);
            Run memory w2 = _attrRun(snap, doors[d], KNOWN_WORD, 2);
            Run memory q3 = _attrRun(snap, NO_DOOR, OTHER_KNOWN_WORD, 1);
            Run memory w3 = _attrRun(snap, doors[d], OTHER_KNOWN_WORD, 1);
            if (w1.known != q1.known) _logRunDiff(q1, w1);
            assertEq(w1.known, q1.known, "run 1: the logs under the known request equal the twin's");
            assertEq(w2.known, q2.known, "run 2: the logs under the known request equal the twin's");
            assertEq(w3.known, q3.known, "run 3: the logs under the known request equal the twin's");
            bytes32[] memory e1 = _assertExtras(q1, w1, doors[d]);
            bytes32[] memory e2 = _assertExtras(q2, w2, doors[d]);
            bytes32[] memory e3 = _assertExtras(q3, w3, doors[d]);
            emit log_named_uint("door", doors[d]);
            emit log_named_uint("added records", e1.length);
            assertTrue(_sameSet(e3, e1), "the added records are identical under another known word");
            assertGt(_missingFromGroup(w2, q2, e1, doors[d], true), 0, "a record of an entry added before the word changes with the later words");
            assertGt(_missingFromGroup(w2, q2, e1, doors[d], false), 0, "a record of an entry added after the word changes with the later words");
            knownA = q1.known;
            knownB = q3.known;
        }
        assertTrue(knownA != knownB, "another known word changes the session's logs");
    }

    uint8 private constant NO_DOOR = type(uint8).max;

    function _logRunDiff(Run memory a, Run memory b) private {
        uint256 ka;
        uint256 kb;
        for (uint256 i; i < a.live.length; ++i) if (a.live[i] <= _knownReq) ++ka;
        for (uint256 i; i < b.live.length; ++i) if (b.live[i] <= _knownReq) ++kb;
        emit log_named_uint("known logs, quiet", ka);
        emit log_named_uint("known logs, written", kb);
        emit log_named_uint("logs, quiet", a.live.length);
        emit log_named_uint("logs, written", b.live.length);
        for (uint256 i; i < a.trail.length && i < b.trail.length; ++i) {
            if (a.trail[i] == b.trail[i]) continue;
            emit log_named_uint("first differing log", i);
            for (uint256 k = i; k < i + 3 && k < a.trail.length && k < b.trail.length; ++k) {
                emit log_named_address("quiet emitter", a.emitters[k]);
                emit log_named_bytes("quiet topics", a.tops[k]);
                emit log_named_bytes("quiet data", a.datas[k]);
                emit log_named_uint("quiet live", a.live[k]);
                emit log_named_address("written emitter", b.emitters[k]);
                emit log_named_bytes("written topics", b.tops[k]);
                emit log_named_bytes("written data", b.datas[k]);
                emit log_named_uint("written live", b.live[k]);
            }
            return;
        }
    }

    function _attrRun(uint256 snap, uint8 door, uint256 knownWord, uint256 salt) private returns (Run memory r) {
        assertTrue(vm.revertToState(snap));
        _laterSalt = salt;
        if (door != NO_DOOR) _doors(door, 0);
        mockVRF.fulfillRandomWords(_knownReq, knownWord);
        if (door != NO_DOOR) _doors(door, 1);
        _finish(true);
        _driveLater();
        r = _takeRun();
        for (uint256 w; door != NO_DOOR && w < 2; ++w) {
            for (uint256 i; i < BETTORS; ++i) {
                assertEq(outcome[w][i], _expectedOutcome(door, w, i), "the door met its pinned outcome");
            }
        }
    }

    /// @dev Indexes of `w`'s logs that are not in `q`, by a multiset match on the masked record.
    ///      Every log of `q` must be in `w`.
    function _extraIdx(Run memory q, Run memory w) private returns (uint256[] memory idx) {
        bool[] memory used = new bool[](q.trail.length);
        uint256[] memory tmp = new uint256[](w.trail.length);
        uint256 n;
        for (uint256 k; k < w.trail.length; ++k) {
            bool found;
            for (uint256 j; j < q.trail.length; ++j) {
                if (!used[j] && q.trail[j] == w.trail[k]) {
                    used[j] = true;
                    found = true;
                    break;
                }
            }
            if (!found) tmp[n++] = k;
        }
        uint256 missing;
        for (uint256 j; j < used.length; ++j) {
            if (used[j]) continue;
            ++missing;
            emit log_named_address("missing quiet log emitter", q.emitters[j]);
            emit log_named_bytes("missing quiet log topics", q.tops[j]);
            emit log_named_bytes("missing quiet log data", q.datas[j]);
            emit log_named_uint("missing quiet log live", q.live[j]);
        }
        if (missing != 0) {
            for (uint256 k; k < n; ++k) {
                emit log_named_address("added log emitter", w.emitters[tmp[k]]);
                emit log_named_bytes("added log topics", w.tops[tmp[k]]);
                emit log_named_bytes("added log data", w.datas[tmp[k]]);
            }
        }
        assertEq(missing, 0, "every log of the quiet twin is in the written run");
        idx = new uint256[](n);
        for (uint256 k; k < n; ++k) idx[k] = tmp[k];
    }

    /// @dev The written run holds every log of its quiet twin, and every added log is an entry
    ///      reveal (the anonymous log whose topics are level << 160 | wallet id) or the trait batch
    ///      record of an account, rolled under a request after the known one, naming only accounts
    ///      that used the door, with one that used it before the word and one after it. Returns
    ///      the added records.
    function _assertExtras(Run memory q, Run memory w, uint8 door) private returns (bytes32[] memory added) {
        uint256[] memory idx = _extraIdx(q, w);
        assertGt(idx.length, 0, "the door's entries added records");
        added = new bytes32[](idx.length);
        bool[2] memory seen;
        for (uint256 k; k < idx.length; ++k) {
            added[k] = w.trail[idx[k]];
            bool[2] memory s1 = _checkAdded(w, idx[k], door);
            seen[0] = seen[0] || s1[0];
            seen[1] = seen[1] || s1[1];
        }
        assertTrue(seen[0], "an added record names an account that used the door before the word");
        assertTrue(seen[1], "an added record names an account that used the door after the word");
    }

    /// @dev One added record: which groups of door users it names.
    function _checkAdded(Run memory w, uint256 i, uint8 door) private returns (bool[2] memory seen) {
        bytes32[] memory topics = abi.decode(w.tops[i], (bytes32[]));
        assertGt(w.live[i], _knownReq, "an added record is rolled under a request after the known one");
        bool coinflipRecord = w.emitters[i] == ContractAddresses.COINFLIP && topics.length >= 2
            && (topics[0] == keccak256("CoinflipStakeUpdated(uint32,uint24,uint256,uint256)")
                || topics[0] == keccak256("CoinflipClaimState(uint32,uint128,uint128,uint24)"));
        if ((w.emitters[i] == address(game) && topics.length >= 2 && _entryRecord(topics[0])) || coinflipRecord) {
            // A record of the added entries (their trait batch, the box the door bought, its
            // opening and the FLIP it stakes): its player must have used the door.
            int256 tb = _bettorOf(uint32(uint256(topics[1])));
            assertTrue(tb >= 0 && _usedDoor(door, uint256(tb)), "an added trait batch is an account's that used the door");
            seen[_beforeWord(door, uint256(tb)) ? 0 : 1] = true;
            return seen;
        }
        if (
            w.emitters[i] == ContractAddresses.SDGNRS && topics.length == 3
                && (topics[0] == keccak256("Transfer(address,address,uint256)")
                    || topics[0] == keccak256("PoolTransfer(uint8,address,uint256)"))
        ) {
            // sDGNRS the door's box pays: its recipient must have used the door.
            int256 rb = -1;
            for (uint256 b; b < BETTORS; ++b) if (address(uint160(uint256(topics[2]))) == bettors[b]) rb = int256(b);
            assertTrue(rb >= 0 && _usedDoor(door, uint256(rb)), "an added sDGNRS transfer pays an account that used the door");
            seen[_beforeWord(door, uint256(rb)) ? 0 : 1] = true;
            return seen;
        }
        bool reveal = w.emitters[i] == address(game) && topics.length == 4 && uint256(topics[0]) < (uint256(1) << 184);
        if (!reveal) {
            emit log_named_address("added record emitter", w.emitters[i]);
            emit log_named_bytes32("added record topic", w.heads[i]);
            emit log_named_uint("added record live request", w.live[i]);
        }
        assertTrue(reveal, "every added record is an entry reveal or a record of the door's entries");
        for (uint256 t; t < 4; ++t) {
            uint256 topic = uint256(topics[t]);
            if (topic == 0) continue;
            int256 b = _bettorOf(uint32(topic));
            assertTrue(b >= 0 && _usedDoor(door, uint256(b)), "an added record names only accounts that used the door");
            seen[_beforeWord(door, uint256(b)) ? 0 : 1] = true;
        }
    }

    function _entryRecord(bytes32 t0) private pure returns (bool) {
        return t0 == TRAITS_GENERATED || t0 == keccak256("BoxSpin(uint32,uint64,uint256,uint256,uint256)")
            || t0 == keccak256("LootBoxOpened(uint32,uint48,uint256,uint24,uint32,uint256,bool)")
            || t0 == keccak256("LootBoxReward(uint32,uint8,uint256,uint256)")
            || t0 == keccak256("PlayerCredited(uint32,uint256)")
            || t0 == keccak256("LootBoxDgnrsBatch(uint32,uint256,uint256)")
            || t0 == keccak256("EntriesQueued(uint32,uint24,uint32)")
            || t0 == keccak256("EntriesQueuedScaled(uint32,uint24,uint32)");
    }

    function _bettorOf(uint32 id) private view returns (int256) {
        for (uint256 b; b < BETTORS; ++b) if (game.walletIdOf_g3120(bettors[b]) == id) return int256(b);
        return -1;
    }

    /// @dev The order: bettors 0..2 before the word and 3..4 after it. The whale pass: bettors 0..1
    ///      before and bettor 2 after (bettors 3..4 hold no pass and are refused).
    function _usedDoor(uint8 door, uint256 b) private pure returns (bool) {
        return door == D_ORDER || b < 3;
    }

    function _beforeWord(uint8 door, uint256 b) private pure returns (bool) {
        return door == D_ORDER ? b < 3 : b < 2;
    }

    function _sameSet(bytes32[] memory a, bytes32[] memory b) private pure returns (bool) {
        return a.length == b.length && _missing(a, b) == 0;
    }

    /// @dev How many of `a` have no unused match in `b`.
    function _missing(bytes32[] memory a, bytes32[] memory b) private pure returns (uint256 n) {
        bool[] memory used = new bool[](b.length);
        for (uint256 k; k < a.length; ++k) {
            bool found;
            for (uint256 j; j < b.length; ++j) {
                if (!used[j] && b[j] == a[k]) {
                    used[j] = true;
                    found = true;
                    break;
                }
            }
            if (!found) ++n;
        }
    }

    /// @dev How many records the door adds in run `w` over `q`, naming an account of the group
    ///      (before or after the word), are not among `base`.
    function _missingFromGroup(Run memory w, Run memory q, bytes32[] memory base, uint8 door, bool before)
        private
        returns (uint256 n)
    {
        uint256[] memory idx = _extraIdx(q, w);
        for (uint256 k; k < idx.length; ++k) {
            bytes32[] memory topics = abi.decode(w.tops[idx[k]], (bytes32[]));
            bool inGroup;
            for (uint256 t; t < topics.length; ++t) {
                if (uint256(topics[t]) == 0) continue;
                int256 b = _bettorOf(uint32(uint256(topics[t])));
                if (b >= 0 && _beforeWord(door, uint256(b)) == before) inGroup = true;
            }
            if (!inGroup) continue;
            bytes32[] memory one = new bytes32[](1);
            one[0] = w.trail[idx[k]];
            if (_missing(one, base) == 1) ++n;
        }
    }

    bytes32[] private _trail;
    bytes32[] private _heads;
    address[] private _emitters;
    bytes[] private _tops;
    uint256[] private _lives;
    bytes[] private _datas;
    bytes32 private _awardDigest;
    uint256 private _knownReq;
    bytes32 private _knownDigest;
    uint256 private _laterSalt;

    /// @dev A run's protocol logs: the masked record hash, the event, the emitter, the topics and
    ///      the request live at the start of the mining call that emitted it; and the digest of the
    ///      logs emitted while the known request was live.
    struct Run {
        bytes32[] trail;
        bytes32[] heads;
        address[] emitters;
        bytes[] tops;
        uint256[] live;
        bytes[] datas;
        bytes32 known;
    }

    function _takeRun() private view returns (Run memory r) {
        r.trail = _trail;
        r.heads = _heads;
        r.emitters = _emitters;
        r.tops = _tops;
        r.live = _lives;
        r.datas = _datas;
        r.known = _knownDigest;
    }

    /// @dev Every request after the known one is answered with a word of the run's later salt.
    function _laterWord(uint256 id) private view returns (uint256) {
        return uint256(keccak256(abi.encode(id, _laterSalt)));
    }

    /// @dev Warp to the next day, let its daily request go out, answer it with a later word and
    ///      mine the day to completion.
    function _driveLater() private {
        vm.warp(block.timestamp + 1 days);
        for (uint256 i; i < 200 && !game.rngLocked(); ++i) {
            _answerStale();
            game.mineRun(type(uint32).max);
        }
        assertTrue(game.rngLocked(), "a later daily request is out");
        uint256 later = mockVRF.lastRequestId();
        assertGt(later, _knownReq, "the later request is a new one");
        mockVRF.fulfillRandomWords(later, _laterWord(later));
        _finish(false);
    }

    uint256[BETTORS] private scoreAtEntry;

    /// @dev Round 0 is after the request and before the word, round 1 after the word. The decurse
    ///      cures bettors 0..2 in round 0 and bettors 3..4 in round 1.
    function _moveScores(uint8 mode, uint256 round) private {
        if (mode >= MODE_DOOR0) {
            _doors(mode - MODE_DOOR0, round);
            vm.getRecordedLogs();
            return;
        }
        for (uint256 i; i < BETTORS; ++i) {
            (uint256 before_,) = game.playerActivityScore(bettors[i]);
            if (mode == MODE_SMITE) {
                uint32 id = game.walletIdOf_g3120(bettors[i]);
                uint8 curses = game.curseCountOf(bettors[i]);
                vm.prank(deity);
                game.smite(9, id);
                assertGt(game.curseCountOf(bettors[i]), curses, "the smite cursed the bettor");
                (uint256 after_,) = game.playerActivityScore(bettors[i]);
                assertLe(after_, before_, "the smite did not raise the score");
            } else if (mode == MODE_DECURSE) {
                if ((i < 3) != (round == 0)) continue;
                assertGt(game.curseCountOf(bettors[i]), 0, "the bettor is cursed before the cure");
                uint32 id = game.walletIdOf_g3120(bettors[i]);
                vm.prank(deity);
                game.decurse(id);
                assertEq(game.curseCountOf(bettors[i]), 0, "the cure cleared the curse");
                (uint256 after_,) = game.playerActivityScore(bettors[i]);
                assertGt(after_, before_, "the cure raised the score");
            } else {
                // A FLIP deposit writes the bettor's coinflip stake and syncs its quest state (its
                // progress moves only on a day with a FLIP quest) without adding ETH to the prize
                // pools (a paid purchase would change the pool amounts the day reports).
                vm.prank(address(game));
                coin.mintForGame_g152734(bettors[i], 10_000);
                uint32 bid = game.walletIdOf_g3120(bettors[i]);
                uint256 stake = coinflip.coinflipAmountById(bid);
                vm.prank(bettors[i]);
                coinflip.playCoinflip(0, 1_000);
                assertGt(coinflip.coinflipAmountById(bid), stake, "the deposit staked the bettor's FLIP");
                (uint256 after_,) = game.playerActivityScore(bettors[i]);
                assertGe(after_, before_, "the deposit did not lower the score");
            }
        }
        vm.getRecordedLogs();
    }

    // ------------------------------------------------------------------------------------------
    // One writer of the bettors' quest and affiliate state per mode
    // ------------------------------------------------------------------------------------------

    uint8 private constant D_DECIMATOR_BURN = 0;
    uint8 private constant D_CRAPS_PASSES = 1;
    uint8 private constant D_CRAPS_FUTURE_DAYS = 2;
    uint8 private constant D_CRAPS_DONATE = 3;
    uint8 private constant D_CRAPS_ENTER_BATTLE = 4;
    uint8 private constant D_CRAPS_PLAY = 5;
    uint8 private constant D_CRAPS_THROW = 6;
    uint8 private constant D_CRAPS_UPGRADE = 7;
    uint8 private constant D_FOIL_MATCH = 8;
    uint8 private constant D_FOIL_MATCH_MANY = 9;
    uint8 private constant D_GIVE_BOON = 10;
    uint8 private constant D_DEITY_PASS = 11;
    uint8 private constant D_LAZY_PASS = 12;
    uint8 private constant D_WHALE_PASS = 13;
    uint8 private constant D_ORDER = 14;
    uint8 private constant D_REDEEM_FLIP = 15;
    uint8 private constant D_SUBSCRIBE = 16;
    uint8 private constant D_DIRECT_ACTION = 17;
    uint8 private constant D_PLACE_BET = 18;
    uint8 private constant D_CLAIM_REDEMPTION = 19;
    uint8 private constant D_CRAPS_COMP = 20;
    uint8 private constant D_CRAPS_COMP_DONATE = 21;
    uint8 private constant D_AFFILIATE_CLAIM = 22;
    uint8 private constant D_CLAIM_AFKING_FLIP = 23;
    uint8 private constant DOORS = 24;

    bytes4 private constant LANDED = bytes4(0);
    bytes4 private constant UNPINNED = bytes4(0xdeadbeef);
    bytes4 private constant SKIPPED = bytes4(0x00000002);
    bytes4 private constant NO_EFFECT = bytes4(0x00000003);

    // Per door and window (0: after the request, before the word; 1: after the word): the bettors'
    // outcomes of the current mode, a landed call or the selector it was refused with.
    bytes4[BETTORS][2] private outcome;
    bool private governanceEnrolled;

    function _try(address from, address to, uint256 value, bytes memory data) private returns (bytes4 sel) {
        vm.recordLogs();
        delete _callEmitters;
        delete _callTopics;
        vm.prank(from);
        (bool ok, bytes memory err) = to.call{value: value}(data);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 k; k < logs.length; ++k) {
            if (logs[k].topics.length == 0) continue;
            _callEmitters.push(logs[k].emitter);
            _callTopics.push(logs[k].topics[0]);
        }
        if (ok) return LANDED;
        sel = err.length >= 4 ? bytes4(err) : bytes4(0x00000001);
    }

    function _doors(uint8 door, uint256 round) private {
        _round = round;
        if (round == 0) {
            for (uint256 i; i < BETTORS; ++i) {
                vm.prank(address(game));
                coin.mintForGame_g152734(bettors[i], 100_000 ether);
            }
        }
        for (uint256 i; i < BETTORS; ++i) {
            // One boon slot per deity and day: bettors 0 and 1 take slots 0 and 1 before the word,
            // bettor 2 takes slot 2 after it.
            if (door == D_ORDER && (round == 0 ? i >= 3 : i < 3)) {
                outcome[round][i] = SKIPPED;
                continue;
            }
            if (door == D_GIVE_BOON && (round == 0 ? i >= 2 : i != 2)) {
                outcome[round][i] = SKIPPED;
                continue;
            }
            // Bettors 0..2 hold the pass credits and an earlier whale pass. The whale pass: 0..1
            // before the word, 2 after it; 3..4 in both windows.
            if (door == D_CRAPS_PASSES && i >= 3) {
                outcome[round][i] = SKIPPED;
                continue;
            }
            if (door == D_WHALE_PASS && i < 3 && (round == 0 ? i == 2 : i < 2)) {
                outcome[round][i] = SKIPPED;
                continue;
            }
            bytes4 got = _door(door, i);
            if (got == LANDED && !_effectSeen(door)) got = NO_EFFECT;
            outcome[round][i] = got;
        }
    }

    /// @dev The record a landed door must leave: the Craps doors their reservation, entry or
    ///      donation; every other landed call at least one log of a protocol contract.
    function _effectSeen(uint8 door) private view returns (bool) {
        bytes32 want;
        if (door == D_CRAPS_PASSES || door == D_CRAPS_FUTURE_DAYS || door == D_CRAPS_COMP) want = DAY_RESERVED;
        else if (door == D_CRAPS_DONATE || door == D_CRAPS_COMP_DONATE) want = BONUS_DONATED;
        else if (door == D_CRAPS_ENTER_BATTLE) want = SLIP_PLACED;
        for (uint256 k; k < _callTopics.length; ++k) {
            if (want == bytes32(0) ? _isProtocol(_callEmitters[k]) : (_callEmitters[k] == address(crapsBattle) && _callTopics[k] == want)) {
                return true;
            }
        }
        return false;
    }

    address[] private _callEmitters;
    bytes32[] private _callTopics;

    function _door(uint8 door, uint256 i) private returns (bytes4) {
        address b = bettors[i];
        uint32 id = game.walletIdOf_g3120(b);
        uint24 today = crapsBattle.currentDayIndex();
        if (door == D_DECIMATOR_BURN) {
            return _try(b, address(coin), 0, abi.encodeCall(coin.decimatorBurn, (id, 100 ether, uint32(0))));
        } else if (door == D_CRAPS_PASSES) {
            return _try(b, address(crapsBattle), 0, abi.encodeCall(ICrapsDoors(address(crapsBattle)).applyCrapsPasses, (id, uint24(today + 10 + _round), 1, false, uint32(0))));
        } else if (door == D_CRAPS_FUTURE_DAYS) {
            return _try(b, address(crapsBattle), 0, abi.encodeCall(ICrapsDoors(address(crapsBattle)).buyFutureCrapsDays, (id, uint24(today + 2 + _round), 1, false, uint32(0))));
        } else if (door == D_CRAPS_DONATE) {
            return _try(b, address(crapsBattle), 0, abi.encodeCall(ICrapsDoors(address(crapsBattle)).donate, (true, _customIndex(), uint24(1))));
        } else if (door == D_CRAPS_ENTER_BATTLE) {
            return _try(b, address(crapsBattle), 0, abi.encodeCall(ICrapsDoors(address(crapsBattle)).enterBattle, (id, customSlot, uint32(0), uint16(1))));
        } else if (door == D_CRAPS_PLAY) {
            return _try(b, address(crapsBattle), 0, abi.encodeCall(ICrapsDoors(address(crapsBattle)).playCraps, (id, uint32(0), uint16(1))));
        } else if (door == D_CRAPS_THROW) {
            return _try(b, address(crapsBattle), 0, abi.encodeCall(ICrapsDoors(address(crapsBattle)).throwCraps, (id, 0, uint32(0), uint16(1))));
        } else if (door == D_CRAPS_UPGRADE) {
            return _try(b, address(crapsBattle), 0, abi.encodeCall(ICrapsDoors(address(crapsBattle)).upgradeDayWindows, (id, ticketDay, uint8(1))));
        } else if (door == D_FOIL_MATCH) {
            return _try(b, address(game), 0, abi.encodeCall(game.claimFoilMatch, (id, uint256(today), 0)));
        } else if (door == D_FOIL_MATCH_MANY) {
            uint32[] memory ids = new uint32[](1);
            uint24[] memory days_ = new uint24[](1);
            uint8[] memory idx = new uint8[](1);
            ids[0] = id;
            days_[0] = today;
            return _try(b, address(game), 0, abi.encodeCall(game.claimFoilMatchMany, (ids, days_, idx)));
        } else if (door == D_GIVE_BOON) {
            return _try(deity, address(game), 0, abi.encodeCall(game.giveBoon, (game.walletIdOf_g3120(deity), id, uint8(i))));
        } else if (door == D_DEITY_PASS) {
            return _try(b, address(game), 200 ether, abi.encodeCall(game.purchaseDeityPass, (id, uint8(10 + i), bytes32(0))));
        } else if (door == D_LAZY_PASS) {
            return _try(b, address(game), 10 ether, abi.encodeCall(game.purchaseLazyPass, (id, bytes32(0))));
        } else if (door == D_WHALE_PASS) {
            return _try(b, address(game), 100 ether, abi.encodeCall(game.purchaseWhalePass, (id, 1, bytes32(0))));
        } else if (door == D_ORDER) {
            return _try(b, address(game), 1 ether, abi.encodeCall(
                game.purchaseOrderFor, (id, 400, BoxOrderLib.boCustomFloor(0), bytes32(0), MintPaymentKind.DirectEth, false)));
        } else if (door == D_REDEEM_FLIP) {
            return _try(b, address(game), 0, abi.encodeCall(game.redeemFlip, (id, 400)));
        } else if (door == D_SUBSCRIBE) {
            return _try(b, address(game), 0, abi.encodeCall(game.subscribe, (id, false, uint8(1), uint256(0))));
        } else if (door == D_DIRECT_ACTION) {
            return _directAction(id);
        } else if (door == D_PLACE_BET) {
            return _try(b, address(parimutuel), 0, abi.encodeCall(parimutuel.placeBet, (id, true)));
        } else if (door == D_CLAIM_REDEMPTION) {
            (uint32 openBatch,,,) = sdgnrs.redemptionBatchState();
            return _try(b, address(sdgnrs), 0, abi.encodeCall(sdgnrs.claimRedemption, (id, openBatch)));
        } else if (door == D_CRAPS_COMP) {
            uint256[] memory codes = new uint256[](1);
            codes[0] = uint256(id) | (uint256(2) << 160) | (uint256(today + 6 + _round) << 176) | (uint256(1) << 200);
            return _try(ContractAddresses.OWNER_GOVERNANCE, address(vault), 0, abi.encodeCall(vault.crapsComp, (codes)));
        } else if (door == D_CRAPS_COMP_DONATE) {
            return _try(ContractAddresses.OWNER_GOVERNANCE, address(vault), 0, abi.encodeCall(vault.crapsCompDonate, (true, _customIndex(), uint24(1))));
        } else if (door == D_AFFILIATE_CLAIM) {
            uint32[] memory subs = new uint32[](1);
            subs[0] = id;
            return _try(b, address(affiliate), 0, abi.encodeCall(affiliate.claim, (subs)));
        } else {
            uint32[] memory subs = new uint32[](1);
            subs[0] = id;
            return _try(b, address(game), 0, abi.encodeCall(game.claimAfkingFlip, (subs)));
        }
    }

    function _customIndex() private view returns (uint256) {
        return uint256(customSlot) - (uint256(1) << 40);
    }

    function _isProtocol(address a) private pure returns (bool) {
        address[40] memory set = [
            ContractAddresses.CRAPS_LIFECYCLE_MODULE, ContractAddresses.GAME_ACTIONS_MODULE,
            ContractAddresses.GAME_PURCHASE_MODULE, ContractAddresses.ICONS_32, ContractAddresses.GAME_MINT_MODULE,
            ContractAddresses.GAME_ADVANCE_MODULE, ContractAddresses.GAME_WHALE_MODULE,
            ContractAddresses.GAME_JACKPOT_MODULE, ContractAddresses.GAME_DECIMATOR_MODULE,
            ContractAddresses.GAME_GAMEOVER_MODULE, ContractAddresses.GAME_LOOTBOX_MODULE,
            ContractAddresses.GAME_BOON_MODULE, ContractAddresses.GAME_DEGENERETTE_MODULE,
            ContractAddresses.GAME_BINGO_MODULE, ContractAddresses.GAME_AFKING_MODULE, ContractAddresses.COIN,
            ContractAddresses.COINFLIP, ContractAddresses.VAULT, ContractAddresses.AFFILIATE,
            ContractAddresses.JACKPOTS, ContractAddresses.QUESTS, ContractAddresses.GAME, ContractAddresses.SDGNRS,
            ContractAddresses.DGNRS, ContractAddresses.ADMIN, ContractAddresses.DEITY_PASS, ContractAddresses.WWXRP,
            ContractAddresses.GNRUS, ContractAddresses.GAME_FOILPACK_MODULE, ContractAddresses.AFKING_SUB_TOKEN,
            ContractAddresses.PARIMUTUEL, ContractAddresses.RECORD_BOUNTY, ContractAddresses.CRAPS,
            ContractAddresses.CRAPS_ENGINE, ContractAddresses.JACKPOT_BATTLE, ContractAddresses.GAME_TICKET_MODULE,
            ContractAddresses.GAME_MINER_MODULE, ContractAddresses.GAME_RNG_MODULE,
            ContractAddresses.GAME_JACKPOT_DRAW_MODULE, ContractAddresses.GAME_DEGENESIS_MODULE
        ];
        for (uint256 i; i < set.length; ++i) if (set[i] == a) return true;
        return a == ContractAddresses.OWNER_GOVERNANCE;
    }

    /// @dev The Vault's own pause (subscribe with quantity zero) through the owner's direct route.
    function _directAction(uint32) private returns (bytes4) {
        address owner = ContractAddresses.CREATOR;
        DegenerusVaultShare token = ownerGovernance.dgve();
        if (!governanceEnrolled) {
            uint256 amount = token.balanceOf(owner);
            vm.startPrank(owner);
            token.approve(address(ownerGovernance), amount);
            ownerGovernance.deposit(amount, address(0));
            vm.stopPrank();
            vm.roll(vm.getBlockNumber() + 1);
            governanceEnrolled = true;
        }
        address[] memory owners = new address[](1);
        owners[0] = owner;
        bytes memory pause = abi.encodeCall(game.subscribe, (uint32(0), false, uint8(0), uint256(0)));
        bytes memory action = abi.encodeCall(vault.playerAction, (address(game), pause, 0));
        return _try(owner, address(ownerGovernance), 0, abi.encodeCall(ownerGovernance.directAction, (action, owners)));
    }

    /// @dev Every bettor meets the same outcome for a door in a window; the outcome is the door's
    ///      landed call or its refusal selector, pinned below.
    /// @dev Logs the outcome of the door for every bettor and window, and reports whether each met its
    ///      pinned outcome (a landed call, or the selector it was refused with).
    function _doorOutcomesAsPinned(uint8 door) private returns (bool pinned) {
        pinned = true;
        for (uint256 round; round < 2; ++round) {
            for (uint256 i; i < BETTORS; ++i) {
                bytes4 got = outcome[round][i];
                emit log_named_uint("door", door);
                emit log_named_uint("window", round);
                emit log_named_uint("bettor", i);
                emit log_named_bytes32("outcome (zero: landed)", bytes32(got));
                bytes4 want = _expectedOutcome(door, round, i);
                if (want == UNPINNED) continue;
                if (got != want) {
                    emit log_named_bytes32("MISMATCH, pinned", bytes32(want));
                    pinned = false;
                }
            }
        }
    }

    /// @dev The pinned outcome of a door for a bettor in a window (0: after the request and before the
    ///      word, 1: after the word); zero means the call landed, SKIPPED that the bettor did not call.
    function _expectedOutcome(uint8 door, uint256 round, uint256 i) private pure returns (bytes4) {
        if (door == D_CRAPS_PASSES && i >= 3) return SKIPPED;
        if (
            door == D_CRAPS_PASSES || door == D_CRAPS_FUTURE_DAYS || door == D_CRAPS_COMP || door == D_CRAPS_DONATE
                || door == D_CRAPS_ENTER_BATTLE || door == D_CRAPS_COMP_DONATE
        ) return LANDED;
        // The AFKing claims succeed and settle nothing: no bettor holds an AFKing subscription.
        if (door == D_AFFILIATE_CLAIM || door == D_CLAIM_AFKING_FLIP) return NO_EFFECT;
        if (door == D_GIVE_BOON) return (round == 0 ? i < 2 : i == 2) ? LANDED : SKIPPED;
        if (door == D_ORDER) return (round == 0 ? i < 3 : i >= 3) ? LANDED : SKIPPED;
        // A whale pass lands for a holder of an earlier one (its far-future entries are already
        // keyed); without one the award needs a new far-future key, which the daily lock refuses.
        if (door == D_WHALE_PASS) {
            if (i >= 3) return _sel("RngLocked()");
            return (round == 0 ? i < 2 : i == 2) ? LANDED : SKIPPED;
        }
        // A lazy pass: an active whale pass refuses it; otherwise the daily lock does.
        if (door == D_LAZY_PASS) return i < 3 ? _sel("PassNotExpired()") : _sel("RngLocked()");
        // Refusal-only doors. No Decimator window is open at level 0.
        if (door == D_DECIMATOR_BURN) return _sel("NotDecimatorWindow()");
        // Scheduled Craps admissions are closed from the day's reset until its word is applied:
        // the whole-day ticket needs that word, a window throw and a day-ticket upgrade need an
        // open window.
        if (door == D_CRAPS_PLAY) return _sel("RngNotReady()");
        if (door == D_CRAPS_THROW) return _sel("BonusPeriodSpent()");
        if (door == D_CRAPS_UPGRADE) return _sel("BonusPeriodSpent()");
        if (
            door == D_FOIL_MATCH || door == D_FOIL_MATCH_MANY || door == D_DEITY_PASS || door == D_SUBSCRIBE
                || door == D_DIRECT_ACTION
        ) return _sel("RngLocked()");
        // The FLIP redemption window is closed under the daily lock.
        if (door == D_REDEEM_FLIP) return _sel("E()");
        // The growth market opens only in a live jackpot phase.
        if (door == D_PLACE_BET) return _sel("MarketClosed()");
        // sDGNRS redemption claims open only once the game is over.
        return _sel("NotGameOver()");
    }

    function _sel(string memory sig) private pure returns (bytes4) {
        return bytes4(keccak256(bytes(sig)));
    }

    function _entries(uint24 day) private view returns (bytes32 acc) {
        address[2] memory issuers = [address(vault), address(sdgnrs)];
        for (uint256 k; k < 2; ++k) {
            uint32 count = lens.protocolBoonPool(address(game), issuers[k], day).entryCount;
            acc = keccak256(abi.encode(acc, count, lens.protocolBoonPool(address(game), issuers[k], day).totalWeight));
            for (uint32 i; i < count; ++i) {
                acc = keccak256(abi.encode(acc, lens.protocolBoonEntryAt(address(game), issuers[k], day, i)));
            }
        }
    }

    function _deliverAndFinish(uint256 word) private returns (bytes32 digest, uint256 awards) {
        mockVRF.fulfillRandomWords(_knownReq, word);
        return _finish(true);
    }

    function _finish() private returns (bytes32 digest, uint256 awards) {
        return _finish(true);
    }

    /// @dev Crank to idle, folding every protocol log of every mining call (the crank's own bounty
    ///      record aside), each under the request live at the start of its call.
    function _finish(bool fresh) private returns (bytes32 digest, uint256 awards) {
        if (fresh) {
            delete _trail;
            delete _heads;
            delete _emitters;
            delete _tops;
            delete _lives;
            delete _datas;
            _knownDigest = 0;
        }
        _awardDigest = 0;
        _awards = 0;
        for (uint256 i; i < 300; ++i) {
            if (game.rngComplete() && !game.advanceDue() && !game.rngLocked()) break;
            _answerStale();
            uint256 live = mockVRF.lastRequestId();
            vm.recordLogs();
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 j; j < logs.length; ++j) {
                bytes32 h = _foldOne(logs[j], live);
                if (h != bytes32(0)) digest = keccak256(abi.encode(digest, h));
            }
            if (!ok) break;
        }
        awards = _awards;
    }

    uint256 private _awards;

    /// @dev Folds one log of a protocol contract and returns its masked record hash; zero for a
    ///      log that is not folded.
    function _foldOne(Vm.Log memory l, uint256 live) private returns (bytes32 h) {
        if (!_isProtocol(l.emitter) || l.topics.length == 0) return bytes32(0);
        if (l.emitter == address(game) && l.topics[0] == MINER_WORK) return bytes32(0);
        if (l.emitter == address(game) && l.topics[0] == AWARDED) {
            ++_awards;
            _awardDigest = keccak256(abi.encode(_awardDigest, l.topics, l.data));
        }
        h = keccak256(abi.encode(l.emitter, l.topics, _amountsDropped(l.emitter, l.topics[0], l.data)));
        if (live <= _knownReq) _knownDigest = keccak256(abi.encode(_knownDigest, h));
        _trail.push(h);
        _heads.push(l.topics[0]);
        _emitters.push(l.emitter);
        _tops.push(abi.encode(l.topics));
        _lives.push(live);
        _datas.push(l.data);
    }

    /// @dev The one amount record a purchase moves: the six pool balances of the daily snapshot are zeroed
    ///      (the day stays). A purchase's money is in those balances by design; every other word of every
    ///      other log is compared as emitted, so the awards, their players and tiers are compared in full.
    function _amountsDropped(address emitter, bytes32 topic0, bytes memory data) private view returns (bytes memory kept) {
        if (emitter != address(game)) return _zeroWords(data, _otherAmountMask(emitter, topic0));
        kept = bytes.concat(data);
        if (topic0 != keccak256("PrizePoolDailySnapshot(uint256,uint256,uint256,uint256,uint256,uint256,uint24)")) return kept;
        for (uint256 w; w < 6 && (w + 1) * 32 <= kept.length; ++w) {
            assembly ("memory-safe") { mstore(add(add(kept, 32), mul(w, 32)), 0) }
        }
    }

    /// @dev Amount words of other contracts' records, keyed by emitter and event: a coinflip stake
    ///      update's credit and running total, a coinflip claim state's claimable and carry (its
    ///      cursor day is compared), the Craps comp lane's balance after an accrual (the accrual is
    ///      compared), and an sDGNRS transfer's amount. Their topics (the account, the day, the
    ///      pool) are compared.
    function _otherAmountMask(address emitter, bytes32 topic0) private pure returns (uint256) {
        if (emitter == ContractAddresses.COINFLIP && topic0 == keccak256("CoinflipClaimState(uint32,uint128,uint128,uint24)")) return 0x3;
        if (emitter == ContractAddresses.COIN && topic0 == keccak256("CrapsCompsAccrued(uint256,uint256)")) return 0x2;
        if (emitter == ContractAddresses.COINFLIP && topic0 == keccak256("CoinflipStakeUpdated(uint32,uint24,uint256,uint256)")) return 0x3;
        if (emitter == ContractAddresses.SDGNRS && topic0 == keccak256("Transfer(address,address,uint256)")) return 0x1;
        if (emitter == ContractAddresses.SDGNRS && topic0 == keccak256("PoolTransfer(uint8,address,uint256)")) return 0x1;
        return 0;
    }

    function _zeroWords(bytes memory data, uint256 mask) private pure returns (bytes memory kept) {
        kept = bytes.concat(data);
        for (uint256 w; (w + 1) * 32 <= kept.length && w < 8; ++w) {
            if (mask & (uint256(1) << w) == 0) continue;
            assembly ("memory-safe") { mstore(add(add(kept, 32), mul(w, 32)), 0) }
        }
    }

    function _answerStale() private {
        uint256 id = mockVRF.lastRequestId();
        if (id == 0) return;
        (,, bool fulfilled) = mockVRF.pendingRequests(id);
        if (!fulfilled && !game.rngLocked()) {
            mockVRF.fulfillRandomWords(id, _knownReq != 0 && id > _knownReq ? _laterWord(id) : 777);
        }
    }

    function _completeWork() private {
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
