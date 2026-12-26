// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {JackpotBattle} from "../../contracts/JackpotBattle.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {RecyclingState} from "../helpers/RecyclingState.sol";

/// @title CustomBattleAutoClose -- custom battles close with the scheduled windows.
/// @notice The mining step that arms the next closed scheduled window also arms every custom battle
///         whose entry time is over. They settle on the one word requested for that window, so a
///         custom battle never adds a request, and nobody sends a closing transaction.
contract CustomBattleAutoClose is DeployProtocol {
    uint256 private constant RESET = 82_620;
    address private constant CREATOR = address(0xC4EA);
    address private constant ALICE = address(0xA11CE);

    /// @dev Seconds after the daily reset at which the five ordinary windows stop taking entries.
    uint256[5] private closes = [uint256(20 minutes), 6 hours + 3 minutes, 12 hours + 3 minutes,
        18 hours + 3 minutes, 23 hours + 40 minutes];

    function setUp() public {
        vm.fee(1 gwei);
        _deployProtocol();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        mockVRF.fundSubscription(1, 1_000 ether);
        vm.deal(address(game), 5_000 ether);
        vm.prank(ContractAddresses.OWNER_GOVERNANCE);
        JackpotBattle(address(crapsBattle)).setBattleCreator(CREATOR, true);
        _giveWalletId(CREATOR);
        _giveWalletId(ALICE);
        _settle();
        vm.warp(_dayStart() + 1 days + 60);
        _settle();
    }

    function _dayStart() private view returns (uint256) {
        uint256 t = vm.getBlockTimestamp();
        return t - ((t - RESET) % 1 days);
    }

    function _windowSlot(uint256 period) private view returns (uint64) {
        return uint64(uint256(crapsBattle.currentDayIndex()) * 8 + period + 1);
    }

    function _create(uint256 closeTime) private returns (uint64) {
        vm.prank(CREATOR);
        return JackpotBattle(address(crapsBattle)).createBattle(100, 3, 5, 0, uint40(closeTime), false, 0);
    }

    function _enter(uint64 slot, address player) private {
        vm.prank(ContractAddresses.GAME);
        coin.mintForGame_g152734(player, 1_000_000);
        vm.prank(player);
        crapsBattle.enterBattle(slot, 1, 1);
    }

    function _funded(uint256 closeTime) private returns (uint64 slot) {
        slot = _create(closeTime);
        _enter(slot, ALICE);
    }

    function _open() private view returns (bool) {
        uint256 id = mockVRF.lastRequestId();
        if (id == 0) return false;
        (,, bool fulfilled) = mockVRF.pendingRequests(id);
        return !fulfilled;
    }

    /// @dev Mine until nothing is left before an answer.
    function _mine() private {
        for (uint256 i; i < 300; ++i) {
            (bool ok,) = address(game).call{gas: 15_000_000}(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) return;
        }
        revert("harness: mining did not stop");
    }

    /// @dev Mine and answer until nothing is left at all.
    function _settle() private {
        for (uint256 i; i < 60; ++i) {
            _mine();
            if (!_open()) return;
            uint256 id = mockVRF.lastRequestId();
            mockVRF.fulfillRandomWords(id, uint256(keccak256(abi.encode("word", id))));
        }
        revert("harness: requests did not stop");
    }

    function _finalized(uint64 slot) private view returns (bool) {
        (bytes32 key,,) = crapsBattle.customBattleOf(slot);
        return crapsBattle.battleOf(key).finalized;
    }

    /// The usual case: entry ends exactly with the first ordinary window's. One mining call arms
    /// both and sends one request; its word settles both; no further request follows.
    function test_ClosesWithTheScheduledWindowOnOneRequest() public {
        uint256 close = _dayStart() + closes[0];
        uint64 slot = _funded(close);
        vm.warp(close - 1);
        _settle();
        assertEq(crapsBattle.slotIndexOf(slot), 0, "still open a second before");
        uint256 before = mockVRF.lastRequestId();
        vm.warp(close);
        vm.prank(address(0xBEEF));
        game.mineRun(0);
        assertEq(mockVRF.lastRequestId(), before + 1, "one mining call closes and requests");
        assertGt(crapsBattle.slotIndexOf(slot), 0, "the custom battle is closed");
        assertEq(crapsBattle.slotIndexOf(slot), crapsBattle.slotIndexOf(_windowSlot(0)), "both wait for one word");
        assertEq(crapsBattle.slotIndexOf(slot), RecyclingState.readBuffer(address(game)) + 1, "and that request seals it");
        _settle();
        assertTrue(_finalized(slot), "the custom battle settled");
        assertTrue(crapsBattle.battleOf(bytes32(uint256(_windowSlot(0)))).finalized, "the scheduled battle settled");
        assertEq(mockVRF.lastRequestId(), before + 1, "nothing asked for another word");
    }

    /// An entry end between two windows waits for the later one, and the wait takes no entries.
    function test_AnEndBetweenWindowsWaitsForTheNextClose() public {
        uint256 close = _dayStart() + closes[0] + 1;
        uint64 slot = _funded(close);
        vm.warp(_dayStart() + closes[0]);
        _settle();
        assertEq(crapsBattle.slotIndexOf(slot), 0, "one second short of its end: not taken along");
        uint256 before = mockVRF.lastRequestId();
        for (uint256 t = close; t < _dayStart() + closes[1]; t += 1 hours) {
            vm.warp(t);
            _settle();
            assertEq(crapsBattle.slotIndexOf(slot), 0, "no window closes, so nothing closes it");
        }
        vm.prank(ContractAddresses.GAME);
        coin.mintForGame_g152734(CREATOR, 1_000_000);
        vm.prank(CREATOR);
        vm.expectRevert();
        crapsBattle.enterBattle(slot, 1, 1);
        assertEq(mockVRF.lastRequestId(), before, "and it asks for nothing");
        vm.warp(_dayStart() + closes[1]);
        _settle();
        assertTrue(_finalized(slot), "the next window took it along");
        assertEq(mockVRF.lastRequestId(), before + 1, "on that window's request");
    }

    /// All four places closed at once; a running battle and one without entrants stay untouched.
    function test_FourAtOnceLeaveOpenAndEmptyBattlesAlone() public {
        uint256 close = _dayStart() + closes[0];
        uint64 empty = _create(close);
        uint64[4] memory slots;
        for (uint256 i; i < 3; ++i) slots[i] = _funded(close - i * 60);
        slots[3] = _funded(_dayStart() + closes[2]);
        uint256 before = mockVRF.lastRequestId();
        vm.warp(close);
        _settle();
        for (uint256 i; i < 3; ++i) assertTrue(_finalized(slots[i]), "closed with the window");
        assertEq(crapsBattle.slotIndexOf(slots[3]), 0, "still taking entries");
        assertEq(crapsBattle.slotIndexOf(empty), 0, "no entrants, nothing to close");
        assertEq(mockVRF.lastRequestId(), before + 1, "one request for the four fields");
        // The three places are free again, and the full set closes together.
        for (uint256 i; i < 3; ++i) slots[i] = _funded(_dayStart() + closes[1] + i);
        vm.warp(_dayStart() + closes[2]);
        _settle();
        for (uint256 i; i < 4; ++i) assertTrue(_finalized(slots[i]), "all four settled");
    }

    /// Nothing closes while another request is out. Its word settles neither battle; once that
    /// session is mined, one later request settles both.
    function test_AClosingDuringARequestWaitsForTheNextWord() public {
        vm.warp(_dayStart() + closes[0]);
        _settle();
        uint256 close = _dayStart() + closes[1];
        uint64 slot = _funded(close - 60);
        vm.warp(close - 30);
        _settle();
        assertEq(crapsBattle.slotIndexOf(slot), 0, "ended, with no window closing yet");
        vm.deal(ALICE, 3 ether);
        vm.prank(ALICE);
        game.purchaseOrderFor{value: 1.01 ether}(
            0, 400, BoxOrderLib.boCustomFloor(1 ether), bytes32(0), MintPaymentKind.DirectEth, false
        );
        _mine();
        assertTrue(_open(), "a mid-day request is out");
        uint256 request = mockVRF.lastRequestId();
        vm.warp(close + 1 hours);
        _mine();
        assertEq(mockVRF.lastRequestId(), request, "no second request beside the open one");
        assertEq(crapsBattle.slotIndexOf(_windowSlot(1)), 0, "the scheduled window waits");
        assertEq(crapsBattle.slotIndexOf(slot), 0, "and so does the custom battle");
        mockVRF.fulfillRandomWords(request, 0x51D);
        _mine();
        assertEq(mockVRF.lastRequestId(), request + 1, "a later request seals both");
        assertEq(crapsBattle.slotIndexOf(slot), crapsBattle.slotIndexOf(_windowSlot(1)), "closed together");
        assertEq(crapsBattle.slotIndexOf(slot), RecyclingState.readBuffer(address(game)) + 1, "on that request's buffer");
        assertFalse(_finalized(slot), "the earlier word did not settle it");
        _settle();
        assertTrue(_finalized(slot), "the later one did");
        assertEq(mockVRF.lastRequestId(), request + 1, "and nothing else was asked for");
    }

    /// Two days with as many custom battles as the table admits, at random times, send exactly the
    /// requests of the same two days without any; every battle that took an entry is settled.
    /// forge-config: default.fuzz.runs = 12
    function testFuzz_CustomBattlesAddNoRequest(uint256 seed) public {
        uint256 snap = vm.snapshotState();
        (uint256 quiet,) = _twoDays(seed, false);
        assertTrue(vm.revertToState(snap));
        (uint256 busy, uint256 battles) = _twoDays(seed, true);
        assertGt(battles, 8, "fixture: many battles");
        assertEq(busy, quiet, "custom battles add no request");
    }

    function _twoDays(uint256 seed, bool customs) private returns (uint256 requests, uint256 battles) {
        uint256 end = _dayStart() + 2 days + closes[1];
        uint256 before = mockVRF.lastRequestId();
        uint64[] memory opened = new uint64[](64);
        while (vm.getBlockTimestamp() < end) {
            seed = uint256(keccak256(abi.encode(seed)));
            if (customs && battles < 64 && vm.getBlockTimestamp() + 9 hours < end) {
                uint64 slot = _create(vm.getBlockTimestamp() + 1 + (seed >> 128) % 8 hours);
                vm.prank(ContractAddresses.GAME);
                coin.mintForGame_g152734(ALICE, 1_000_000);
                vm.prank(ALICE);
                try crapsBattle.enterBattle(slot, 1, 1) { opened[battles++] = slot; } catch {}
            }
            uint256 next = vm.getBlockTimestamp() + 1 + seed % 50 minutes;
            vm.warp(next > end ? end : next);
            _settle();
        }
        for (uint256 i; i < battles; ++i) assertTrue(_finalized(opened[i]), "every battle settled");
        requests = mockVRF.lastRequestId() - before;
        emit log_named_uint(customs ? "requests with custom battles" : "requests without", requests);
        emit log_named_uint("custom battles", battles);
    }
}
