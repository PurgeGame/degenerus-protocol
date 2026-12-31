// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {LootboxDriveFixture} from "./helpers/LootboxDriveFixture.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {RecyclingState} from "../helpers/RecyclingState.sol";

/// @title LootboxOpenGoldens -- one fixed word, every reward figure a box open reports
/// @notice The box rewards are pure functions of the committed word: target level, ticket
///         variance tier, large-box FLIP variance and DGNRS pool tier. Their formulas live in
///         private functions no harness can call.
///         Under a fixed word every figure is fixed, so this opens one order on one word
///         and pins the exact figures it reports.
contract LootboxOpenGoldens is LootboxDriveFixture {
    bytes32 internal constant QUEUED = keccak256("EntriesQueued(uint32,uint24,uint32)");
    bytes32 internal constant DGNRS = keccak256("LootBoxDgnrsBatch(uint32,uint256,uint256)");
    bytes32 internal constant PASSES = keccak256("LootBoxCrapsPasses(uint32,uint32,uint32,uint24)");

    /// @dev Fulfil the pending mid-day request and run the engine once: it publishes the word and
    ///      resolves the whole read cohort, the human orders included, as read consumers.
    function _fulfilAndOpen(uint256 vrfWord) internal returns (Vm.Log[] memory logs) {
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), vrfWord);
        vm.recordLogs();
        vm.prank(actor);
        game.mineRun(0);
        logs = vm.getRecordedLogs();
    }

    struct Opened { uint256 amount; uint24 level; uint32 tickets; uint256 flip; bool up; }

    /// @dev Event tag of the fixture's entry: QUEUED_ENTRY_TAG | position << 1 | buffer.
    uint48 internal constant QUEUED_ENTRY_TAG = uint48(1) << 46;
    /// @dev The fixture's write buffer after the day's cycle (the daily cycle advances the index).
    uint48 internal gi;
    function _whaleRef() internal view returns (uint48) { return QUEUED_ENTRY_TAG | gi; } // position 0

    /// @dev The golden fixture: on the day's write buffer, the whale's order of twelve 0.15 ETH boxes is entry 0.
    ///      Every
    ///      queued seed is H(19, H(20, word, position), n), so the
    ///      pinned figures use the final domains and position; the fixture also asserts the owner. The
    ///      purchase falls on the first day after bootstrap, which has no prior word, so slot 1 is
    ///      the fixed LOOTBOX quest. The order completes both daily quests (streak 2, one point)
    ///      beside its one-level mint streak and freezes score 2: a 90.33% multiplier, below
    ///      neutral, so no EV allowance is drawn and every box scales by exactly 9033 bps.
    function _goldenFixture() internal returns (address whale) {
        _driveDailyCycleOnce();
        assertFalse(game.rngLocked(), "stage: mid-day path reachable");
        (, , , , uint256 priceWei) = game.purchaseInfo_g1027();
        assertEq(game.currentLvl(), 0, "golden fixture level");
        assertEq(priceWei, 0.01 ether, "golden fixture price");
        gi = _idx();
        assertEq(RecyclingState.boxCount(address(game), gi), 0, "golden fixture: empty buffer");
        whale = makeAddr("goldenBuyer");
        vm.deal(whale, 20 ether);
        vm.prank(whale);
        game.purchaseOrderFor{value: 12 * 0.15 ether + priceWei + 1 ether}(0, 400, BoxOrderLib.boCustoms(12, 0.15 ether), bytes32(0), MintPaymentKind.DirectEth, false);
        assertEq(RecyclingState.boxCount(address(game), gi), 1, "golden fixture: one entry");
        assertEq(BoxOrderLib.boId(RecyclingState.boxEntry(address(game), gi, 0)), 5, "golden fixture: whale wallet ID 5 at position 0");
        assertEq(BoxOrderLib.boScore(RecyclingState.boxEntry(address(game), gi, 0)), 2, "golden fixture: whale's frozen score");
    }

    /// @dev Fixed word ("golden_word", 28): nine plain boxes of twelve, seven
    ///      queued levels, one DGNRS batch. Values are pinned below.
    function test_goldensUnderOneWord() public {
        address whale = _goldenFixture();
        _mineMiddayRequestAs(actor);
        Vm.Log[] memory logs = _fulfilAndOpen(uint256(keccak256(abi.encode("golden_word", uint256(28)))) | 1);
        assertGt(_word(gi), 0, "the word landed");
        assertTrue(game.boxIndexComplete(gi), "opened");

        Opened[9] memory opened;
        uint256 nOpened;
        uint256[8] memory qLevel;
        uint256[8] memory qEntries;
        uint256 nQueued;
        uint256[8] memory dReq;
        uint256[8] memory dPaid;
        uint256 nDgnrs;
        uint256 nPasses;
        uint32 whaleId = game.walletIdOf_g3120(whale);
        for (uint256 i; i < logs.length; i++) {
            // The engine call also carries unindexed engine events (Advance, MinerWork, ...).
            if (logs[i].emitter != address(game) || logs[i].topics.length < 2) continue;
            bytes32 t = logs[i].topics[0];
            uint32 who = uint32(uint256(logs[i].topics[1]));
            if (t == OPENED) {
                assertEq(who, whaleId, "every plain box is the order's");
                assertEq(uint256(logs[i].topics[2]), _whaleRef(), "tagged with the order's buffer and position");
                (uint256 a, uint24 lvl, uint32 sc, uint256 fl, bool up) = abi.decode(logs[i].data, (uint256, uint24, uint32, uint256, bool));
                assertLt(nOpened, 9, "bounded");
                opened[nOpened++] = Opened(a, lvl, sc, fl, up);
            } else if (t == QUEUED && uint32(uint256(logs[i].topics[1])) == whaleId) {
                (uint24 lvl, uint32 e) = abi.decode(logs[i].data, (uint24, uint32));
                assertLt(nQueued, 8, "bounded");
                qLevel[nQueued] = lvl; qEntries[nQueued++] = e;
            } else if (t == DGNRS) {
                assertEq(who, whaleId, "the DGNRS batches are the order's");
                (uint256 r, uint256 pd) = abi.decode(logs[i].data, (uint256, uint256));
                assertLt(nDgnrs, 8, "bounded");
                dReq[nDgnrs] = r; dPaid[nDgnrs++] = pd;
            } else if (t == PASSES) {
                nPasses++;
            }
        }

        assertEq(nOpened, 9, "nine boxes opened plainly on this word");
        uint24[9] memory levels = [uint24(9), 3, 7, 2, 72, 37, 88, 4, 7];
        uint32[9] memory tickets = [uint32(990), 0, 552, 3251, 191, 492, 738, 1963, 612];
        uint256[9] memory flips = [uint256(0), 0, 0, 0, 0, 0, 0, 0, 0];
        for (uint256 k; k < 9; k++) {
            assertEq(opened[k].amount, 135_495e12, "box amount: 0.15 ETH at 9033 bps");
            assertEq(opened[k].level, levels[k], "target level");
            assertEq(opened[k].tickets, tickets[k], "ticket variance roll");
            assertEq(opened[k].flip, flips[k], "FLIP branch");
            assertEq(opened[k].up, k >= 3 && k <= 5, "Bernoulli round-up");
        }
        assertEq(nQueued, 7, "seven lanes queued");
        uint24[7] memory expectedLevels = [uint24(2), 4, 7, 9, 37, 72, 88];
        uint32[7] memory expectedEntries = [uint32(132), 76, 44, 36, 20, 8, 28];
        for (uint256 k; k < 7; ++k) {
            assertEq(qLevel[k], expectedLevels[k], "queued target");
            assertEq(qEntries[k], expectedEntries[k], "whole-ticket entries");
        }
        assertEq(nDgnrs, 1, "one DGNRS batch");
        assertEq(dReq[0], 243e15, "DGNRS requested");
        assertEq(dPaid[0], 243e15, "DGNRS paid in full");
        assertEq(nPasses, 0, "no craps passes rolled on this word");
    }

    /// @dev Word 68 was selected independently from the raw domain hashes to include
    ///      two flat FLIP rolls and eight plain parent boxes, with no recirculated child
    ///      box, and five flushed levels.
    function _checkWord68Box(uint256 k, uint256 a, uint24 lvl, uint32 sc, uint256 fl, bool u) internal pure {
        uint24[8] memory level = [uint24(6), 7, 9, 5, 4, 10, 37, 7];
        uint32[8] memory tickets = [uint32(1524), 605, 0, 1351, 0, 314, 315, 0];
        uint256[8] memory flip = [uint256(0), 0, 6200, 0, 9700, 0, 0, 0];
        assertEq(a, 135_495e12, "box amount");
        assertEq(lvl, level[k], "target level");
        assertEq(sc, tickets[k], "ticket variance roll");
        assertEq(fl, flip[k], "FLIP branch");
        assertFalse(u, "Bernoulli round-up");
    }

    function test_goldensUnderWord68() public {
        address whale = _goldenFixture();
        _mineMiddayRequestAs(actor);
        Vm.Log[] memory logs = _fulfilAndOpen(uint256(keccak256(abi.encode("golden_word", uint256(68)))) | 1);
        assertTrue(game.boxIndexComplete(gi), "opened");

        uint32 whaleId = game.walletIdOf_g3120(whale);
        uint256 nO; uint256 nQ; uint256 nP;
        for (uint256 i; i < logs.length; i++) {
            // The engine call also carries unindexed engine events (Advance, MinerWork, ...).
            if (logs[i].emitter != address(game) || logs[i].topics.length < 2) continue;
            bytes32 t = logs[i].topics[0];
            uint32 who = uint32(uint256(logs[i].topics[1]));
            if (t == OPENED) {
                assertEq(who, whaleId, "order's box");
                assertEq(uint256(logs[i].topics[2]), _whaleRef(), "a parent box, never a recirculated child");
                assertLt(nO, 8, "eight parent boxes");
                (uint256 a, uint24 lvl, uint32 sc, uint256 fl, bool u) = abi.decode(logs[i].data, (uint256, uint24, uint32, uint256, bool));
                _checkWord68Box(nO, a, lvl, sc, fl, u);
                nO++;
            } else if (t == QUEUED && uint32(uint256(logs[i].topics[1])) == whaleId) {
                assertLt(nQ, 5, "five lanes");
                (uint24 lvl, uint32 e) = abi.decode(logs[i].data, (uint24, uint32));
                uint24[5] memory lanes = [uint24(5), 6, 7, 10, 37];
                uint32[5] memory entries = [uint32(52), 60, 24, 12, 12];
                assertEq(lvl, lanes[nQ], "flushed lane level");
                assertEq(e, entries[nQ], "flushed lane entries");
                nQ++;
            } else if (t == PASSES) {
                nP++;
            }
        }
        assertEq(nO, 8, "eight plain parent boxes; no recirculated child");
        assertEq(nQ, 5, "five lanes flushed");
        assertEq(nP, 0, "no ordinary pass delivery");
    }
}
