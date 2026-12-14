// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {GameSlots, GameSlotKeys} from "../helpers/GameSlots.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {EntropyLib} from "../../contracts/libraries/EntropyLib.sol";
import {RngTags} from "../../contracts/libraries/RngTags.sol";
import {BitPackingLib} from "../../contracts/libraries/BitPackingLib.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";

/// @title WalletHalfPassLaneAfterWord -- half-pass lane writers cannot move a delivered word's selections.
/// @notice The wallet table element of an account holds its half-pass count in bits 192..255. Four
///         doors write it for an account other than the caller: `giveBoon` (a deity's whale-pass boon),
///         `claimFoilMatch` and `claimFoilMatchMany` (a tier-8 foil match) and `SDGNRS.claimRedemption`.
///         Four accounts hold tickets and a box in the cohort the daily word consumes; three also hold
///         a foil pack. A deity wallet is chosen so that one of its menu slots for the request day is a
///         whale pass. Each test delivers the day's word, takes one snapshot, finishes the session
///         (run A), reverts, lands the writers, and finishes the same session (run B). Mining runs in
///         small allowances so the session takes many calls. Asserted for both windows:
///         - every Game log of the session (full topics and data, in order) is the twin's; no amount
///           word is excluded;
///         - every account the writers act for appears in the session's logs (the session pays it);
///         - each writer lands (the call succeeds and the account's lane grows by the award, the lane
///           before and after is logged) and only bits 192..255 of an element move.
///         Window 1 holds the daily lock: `giveBoon` lands; the two foil claims are refused with
///         `RngLocked`. Window 2 is after the lock is released with the session still consuming (boxes
///         pending, the day's foil board sealed): `giveBoon`, `claimFoilMatch` and `claimFoilMatchMany`
///         land. The foil board of the day is set to the first pack's ticket-0 line and the other two
///         packs' ticket-0 lines are set to it before the snapshot, so each claim scores the full
///         eight and adds one half pass. `claimRedemption` is refused with `NotGameOver` in both windows:
///         a live game settles redemptions inside the mining chain, and the public claim is the
///         post-gameover door.
contract WalletHalfPassLaneAfterWord is DeployProtocol {
    bytes32 private constant MINER_WORK_SIG = keccak256("MinerWork(address,uint8,uint256,uint256)");
    bytes32 private constant DEITY_BOON = keccak256("DeityBoonIssued(uint32,uint32,uint24,uint8,uint8)");
    bytes32 private constant FOIL_MATCH = keccak256("FoilMatchClaimed(uint32,uint24,uint256,uint8,uint256)");
    uint256 private constant KNOWN_WORD = 0x4A1F;
    uint256 private constant N = 4;
    uint8 private constant BOON_WHALE_PASS = 28;

    address[N] private who;
    uint32[N] private ids;
    address private deityAddr;
    uint32 private deityId;
    uint8 private deitySlot;
    uint24 private requestDay;

    struct Session {
        bytes32[] logs;
        bytes32[] heads;
        uint256[N] subjectLogs;
        uint256[N] subjectAddrLogs;
        bytes32[] kinds;
        uint256[] kindCount;
        uint256 count;
        bool finished;
    }

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        mockVRF.fundSubscription(1, 1_000 ether);
        vm.deal(address(game), 1_000 ether);
        _complete();
        requestDay = game.currentDayView_g542950() + 1;
        _makeDeity();
        for (uint256 i; i < N; ++i) {
            who[i] = makeAddr(string(abi.encodePacked("lane", i)));
            ids[i] = _giveWalletId(who[i]);
            vm.deal(who[i], 10_000 ether);
        }
        (,,,, uint256 priceWei) = game.purchaseInfo_g1027();
        for (uint256 i; i < N; ++i) {
            if (i < 3) {
                vm.prank(who[i]);
                game.purchaseOrderFor{value: priceWei * 20}(0, 0, 0, bytes32(0), MintPaymentKind.DirectEth, true);
            }
            vm.prank(who[i]);
            game.purchaseOrderFor{value: priceWei * 4}(0, 1600, 0, bytes32(0), MintPaymentKind.DirectEth, false);
            vm.prank(who[i]);
            game.purchaseOrderFor{value: priceWei + 0.5 ether}(
                0, 400, BoxOrderLib.boCustomFloor(0.5 ether), bytes32(0), MintPaymentKind.DirectEth, false
            );
        }
    }

    // ------------------------------------------------------------------------------------------
    // Fixture
    // ------------------------------------------------------------------------------------------

    /// @dev A wallet that holds the deity-pass flag and whose menu for the request day carries a whale
    ///      pass in one slot: wallets are registered until the menu of the next one does. The menu is
    ///      fixed by the preceding day's word, the wallet id, the day and the slot.
    function _makeDeity() private {
        uint256 prev = game.rngWordForDay(requestDay - 1);
        for (uint256 k; k < 6000; ++k) {
            address a = address(uint160(0xDE170000 + k));
            uint32 id = _giveWalletId(a);
            for (uint8 slot; slot < 3; ++slot) {
                if (!_whaleSlot(prev, id, requestDay, slot)) continue;
                bytes32 packed = GameSlotKeys.mintPacked(id);
                vm.store(address(game), packed,
                    bytes32(uint256(vm.load(address(game), packed)) | (uint256(1) << BitPackingLib.HAS_DEITY_PASS_SHIFT)));
                deityAddr = a;
                deityId = id;
                deitySlot = slot;
                vm.deal(a, 1 ether);
                return;
            }
        }
        revert("fixture: no wallet id whose menu carries a whale pass");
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

    function _key(uint32 id) private view returns (uint256) {
        return uint256(vm.load(address(game), GameSlotKeys.walletElement(id))) & ((uint256(1) << 192) - 1);
    }

    function _lanes() private view returns (uint256[N] memory v) {
        for (uint256 i; i < N; ++i) v[i] = _lane(ids[i]);
    }

    function _keys() private view returns (uint256[N] memory v) {
        for (uint256 i; i < N; ++i) v[i] = _key(ids[i]);
    }

    /// @dev A daily request, answered with the known word and not applied.
    function _knownWord() private {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        for (uint256 i; i < 300 && !game.rngLocked(); ++i) {
            _answerStale(0);
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", type(uint32).max));
            if (!ok) break;
        }
        assertTrue(game.rngLocked(), "the daily request is out");
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), KNOWN_WORD);
        assertTrue(game.isRngFulfilled(), "the word is known");
        assertTrue(game.rngLocked(), "the daily lock is held");
        assertEq(game.currentDayView_g542950(), requestDay, "the request day is the fixture's");
    }

    /// @dev Mine until the daily lock is released with the session still unfinished and the foil draw of
    ///      the day sealed. Returns false when no such state occurs.
    function _toUnlockedWindow() private returns (bool) {
        for (uint256 i; i < 800; ++i) {
            if (!game.rngLocked() && !game.rngComplete() && _drawSealed()) return true;
            _answerStale(1);
            if (!_step()) return false;
        }
        return false;
    }

    /// @dev One mining call at the smallest allowance of a fixed ladder that makes progress, so the
    ///      session takes several calls and a writer can land between them.
    function _step() private returns (bool ok) {
        uint256[5] memory ladder = [uint256(2_000_000), 3_500_000, 6_000_000, 10_000_000, 16_700_000];
        for (uint256 r; r < ladder.length; ++r) {
            (ok,) = address(game).call{gas: ladder[r]}(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (ok) return true;
        }
    }

    function _drawSealed() private view returns (bool) {
        uint256 draw = uint256(vm.load(address(game), bytes32(GameSlots.DAILY_FOIL_DRAW + uint256(requestDay & 1))));
        return uint24(draw >> 217) == requestDay;
    }

    function _record(uint32 id, uint24 lvl) private view returns (bytes32 slot, uint256 rec) {
        slot = keccak256(abi.encode(uint256(id), bytes32(uint256(GameSlots.FOIL_RECORD) + uint256(lvl & 3))));
        rec = uint256(vm.load(address(game), slot));
    }

    /// @dev Give the first three accounts' tickets 0 the day's board: the sealed main set is set to the
    ///      line of the first account's ticket 0 and the other two accounts' ticket 0 lines are set to
    ///      the same line, so each scores the full eight. The same shaping precedes both twins.
    function _shapeFoilMatches() private {
        bytes32 dslot = bytes32(GameSlots.DAILY_FOIL_DRAW + uint256(requestDay & 1));
        uint256 draw = uint256(vm.load(address(game), dslot));
        uint24 lvl = uint24(draw >> 64);
        (, uint256 rec0) = _record(ids[0], lvl);
        assertTrue(rec0 >> 255 != 0 && uint24(rec0 >> 208) == lvl, "the first pack is generated at the draw's level");
        uint32 board = uint32(rec0 >> 56);
        vm.store(address(game), dslot, bytes32((draw & ~uint256(type(uint32).max)) | uint256(board)));
        for (uint256 i = 1; i < 3; ++i) {
            (bytes32 slot, uint256 rec) = _record(ids[i], lvl);
            assertTrue(rec >> 255 != 0 && uint24(rec >> 208) == lvl, "the pack is generated at the draw's level");
            vm.store(address(game), slot,
                bytes32((rec & ~(uint256(type(uint32).max) << 56)) | (uint256(board) << 56)));
        }
    }

    // ------------------------------------------------------------------------------------------
    // Writers
    // ------------------------------------------------------------------------------------------

    /// @dev Land the writers that can land in the window and assert the refusals of the others.
    ///      `unlocked` is whether the daily lock has been released.
    function _writers(bool unlocked) private returns (uint256 landed) {
        uint256[N] memory lanes0 = _lanes();
        uint256[N] memory keys0 = _keys();

        // giveBoon: the deity's whale-pass slot to the fourth account.
        vm.recordLogs();
        vm.prank(deityAddr);
        game.giveBoon(deityId, ids[3], deitySlot);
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
        assertEq(_lane(ids[3]), lanes0[3] + 2, "giveBoon: the recipient's half-pass lane grew by two");
        emit log_named_uint("giveBoon lane before", lanes0[3]);
        emit log_named_uint("giveBoon lane after", _lane(ids[3]));
        ++landed;

        if (unlocked) {
            vm.recordLogs();
            vm.prank(who[0]);
            game.claimFoilMatch(ids[0], requestDay, 0);
            logs = vm.getRecordedLogs();
            assertEq(_matchTier(logs, ids[0]), 8, "claimFoilMatch: a tier-8 match");
            assertEq(_lane(ids[0]), lanes0[0] + 1, "claimFoilMatch: the lane grew by one");
            emit log_named_uint("claimFoilMatch lane before", lanes0[0]);
            emit log_named_uint("claimFoilMatch lane after", _lane(ids[0]));
            ++landed;

            uint32[] memory pids = new uint32[](2);
            uint24[] memory dayList = new uint24[](2);
            uint8[] memory tix = new uint8[](2);
            pids[0] = ids[1];
            pids[1] = ids[2];
            dayList[0] = requestDay;
            dayList[1] = requestDay;
            vm.recordLogs();
            vm.prank(who[3]);
            game.claimFoilMatchMany(pids, dayList, tix);
            logs = vm.getRecordedLogs();
            assertEq(_matchTier(logs, ids[1]), 8, "claimFoilMatchMany: a tier-8 match (first)");
            assertEq(_matchTier(logs, ids[2]), 8, "claimFoilMatchMany: a tier-8 match (second)");
            assertEq(_lane(ids[1]), lanes0[1] + 1, "claimFoilMatchMany: the first lane grew by one");
            assertEq(_lane(ids[2]), lanes0[2] + 1, "claimFoilMatchMany: the second lane grew by one");
            emit log_named_uint("claimFoilMatchMany lanes before", lanes0[1] + lanes0[2]);
            emit log_named_uint("claimFoilMatchMany lanes after", _lane(ids[1]) + _lane(ids[2]));
            landed += 2;
        } else {
            vm.prank(who[0]);
            (bool ok, bytes memory err) = address(game).call(
                abi.encodeWithSignature("claimFoilMatch(uint32,uint256,uint256)", ids[0], uint256(requestDay), uint256(0))
            );
            assertFalse(ok, "claimFoilMatch is refused under the daily lock");
            assertEq(bytes4(err), bytes4(keccak256("RngLocked()")), "claimFoilMatch: RngLocked");
            uint32[] memory pids = new uint32[](1);
            uint24[] memory dayList = new uint24[](1);
            uint8[] memory tix = new uint8[](1);
            pids[0] = ids[1];
            dayList[0] = requestDay;
            vm.prank(who[3]);
            (ok, err) = address(game).call(abi.encodeCall(game.claimFoilMatchMany, (pids, dayList, tix)));
            assertFalse(ok, "claimFoilMatchMany is refused under the daily lock");
            assertEq(bytes4(err), bytes4(keccak256("RngLocked()")), "claimFoilMatchMany: RngLocked");
            assertEq(_lane(ids[0]), lanes0[0], "the refused claim left the lane");
            assertEq(_lane(ids[1]), lanes0[1], "the refused batch left the lane");
        }

        // claimRedemption: the open batch, while the game is live.
        uint256 laneBeforeRedemption = _lane(ids[1]);
        vm.prank(who[1]);
        (bool rok, bytes memory rerr) = address(sdgnrs).call(abi.encodeWithSignature("claimRedemption(uint32,uint32)", ids[1], uint32(1)));
        assertFalse(rok, "claimRedemption is refused while the game is live");
        assertEq(bytes4(rerr), bytes4(keccak256("NotGameOver()")), "claimRedemption: NotGameOver");
        assertEq(_lane(ids[1]), laneBeforeRedemption, "the refused redemption claim left the lane");

        // Only the half-pass lane moved.
        uint256[N] memory keys1 = _keys();
        for (uint256 i; i < N; ++i) assertEq(keys1[i], keys0[i], "the account key and owner bits did not move");
    }

    function _matchTier(Vm.Log[] memory logs, uint32 id) private pure returns (uint256 tier) {
        for (uint256 j; j < logs.length; ++j) {
            if (logs[j].topics.length == 3 && logs[j].topics[0] == FOIL_MATCH && uint32(uint256(logs[j].topics[1])) == id) {
                (, tier,) = abi.decode(logs[j].data, (uint256, uint8, uint256));
                return tier;
            }
        }
    }

    // ------------------------------------------------------------------------------------------
    // Session
    // ------------------------------------------------------------------------------------------

    /// @dev Mine the delivered session to completion. Every later request is answered with a word
    ///      derived from its id. Returns every Game log (the miner's payment record excluded) in order.
    function _finish() private returns (Session memory s) {
        bytes32[] memory logsAcc = new bytes32[](30000);
        bytes32[] memory headsAcc = new bytes32[](30000);
        uint256 n;
        s.kinds = new bytes32[](64);
        s.kindCount = new uint256[](64);
        for (uint256 i; i < 800; ++i) {
            if (game.rngComplete() && !game.advanceDue() && !game.rngLocked()) {
                s.finished = true;
                break;
            }
            _answerStale(1);
            vm.recordLogs();
            bool ok = _step();
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 j; j < logs.length; ++j) {
                if (logs[j].emitter != address(game) || logs[j].topics.length == 0) continue;
                if (logs[j].topics[0] == MINER_WORK_SIG) continue;
                logsAcc[n] = keccak256(abi.encode(logs[j].topics, logs[j].data));
                headsAcc[n] = logs[j].topics[0];
                ++n;
                for (uint256 k; k < 64; ++k) {
                    if (s.kinds[k] == bytes32(0)) s.kinds[k] = logs[j].topics[0];
                    if (s.kinds[k] == logs[j].topics[0]) {
                        ++s.kindCount[k];
                        break;
                    }
                }
                if (logs[j].topics.length > 1) {
                    for (uint256 k; k < N; ++k) {
                        if (uint256(logs[j].topics[1]) == ids[k]) ++s.subjectLogs[k];
                        if (uint256(logs[j].topics[1]) == uint256(uint160(who[k]))) ++s.subjectAddrLogs[k];
                    }
                }
            }
            if (!ok) break;
        }
        if (!s.finished) s.finished = game.rngComplete() && !game.advanceDue() && !game.rngLocked();
        s.count = n;
        s.logs = new bytes32[](n);
        s.heads = new bytes32[](n);
        for (uint256 i; i < n; ++i) {
            s.logs[i] = logsAcc[i];
            s.heads[i] = headsAcc[i];
        }
    }

    function _report(Session memory s, string memory tag) private {
        emit log_named_string("session", tag);
        emit log_named_uint("logs", s.count);
        for (uint256 k; k < N; ++k) {
            emit log_named_uint("account id logs", s.subjectLogs[k]);
            emit log_named_uint("account address logs", s.subjectAddrLogs[k]);
        }
        for (uint256 k; k < 64 && s.kinds[k] != bytes32(0); ++k) {
            emit log_named_bytes32("kind", s.kinds[k]);
            emit log_named_uint("count", s.kindCount[k]);
        }
    }

    function _assertSame(Session memory a, Session memory b, string memory tag) private {
        assertTrue(a.finished && b.finished, string.concat(tag, ": both runs completed their sessions"));
        assertGt(a.count, 0, string.concat(tag, ": the session logged its work"));
        uint256 m = a.count < b.count ? a.count : b.count;
        for (uint256 i; i < m; ++i) {
            if (a.logs[i] == b.logs[i]) continue;
            emit log_named_uint("first differing Game log index", i);
            emit log_named_bytes32("topic0 in run A", a.heads[i]);
            emit log_named_bytes32("topic0 in run B", b.heads[i]);
            fail(string.concat(tag, ": a Game log differs from the twin"));
        }
        assertEq(b.count, a.count, string.concat(tag, ": same number of Game logs"));
    }

    // ------------------------------------------------------------------------------------------
    // Tests
    // ------------------------------------------------------------------------------------------

    /// @notice Window 1: the word is delivered and the daily lock is held. The deity's boon lands and the
    ///         foil claims are refused by the lock.
    function test_LaneWritersWhileTheDailyLockIsHeldKeepTheSession() public {
        _knownWord();
        uint256 snap = vm.snapshotState();

        Session memory quiet = _finish();
        for (uint256 i; i < N; ++i) assertGt(quiet.subjectLogs[i], 0, "the account appears in the session's logs");

        assertTrue(vm.revertToState(snap));
        uint256[N] memory before_ = _lanes();
        uint256 landed = _writers(false);
        assertEq(landed, 1, "one writer landed under the lock");
        Session memory acted = _finish();
        uint256[N] memory after_ = _lanes();
        assertEq(after_[3], before_[3] + 2, "the boon's two half passes stay");
        _assertSame(quiet, acted, "lock held");
    }

    /// @notice Window 2: the lock is released and the session is still consuming the word. All three
    ///         lane writers land and the redemption claim is refused.
    function test_LaneWritersMidConsumptionKeepTheSession() public {
        _knownWord();
        assertTrue(_toUnlockedWindow(), "a window with the lock released and the session unfinished");
        _shapeFoilMatches();
        uint256 snap = vm.snapshotState();

        emit log_named_uint("boxes pending at the window", game.boxesPending() ? 1 : 0);
        Session memory quiet = _finish();
        _report(quiet, "mid-consumption quiet");
        for (uint256 i; i < N; ++i) {
            assertGt(quiet.subjectLogs[i] + quiet.subjectAddrLogs[i], 0, "the account appears in the session's logs");
        }

        assertTrue(vm.revertToState(snap));
        uint256[N] memory before_ = _lanes();
        uint256 landed = _writers(true);
        assertEq(landed, 4, "giveBoon, claimFoilMatch and two batch claims landed");
        Session memory acted = _finish();
        _report(acted, "mid-consumption acted");
        uint256[N] memory after_ = _lanes();
        assertEq(after_[0], before_[0] + 1, "the lane keeps the award (single claim)");
        assertEq(after_[1], before_[1] + 1, "the lane keeps the award (batch, first)");
        assertEq(after_[2], before_[2] + 1, "the lane keeps the award (batch, second)");
        assertEq(after_[3], before_[3] + 2, "the lane keeps the award (boon)");
        _assertSame(quiet, acted, "mid-consumption");
    }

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
