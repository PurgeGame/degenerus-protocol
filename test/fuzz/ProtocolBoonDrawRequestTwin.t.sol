// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {DegenerusGameLens} from "../../contracts/DegenerusGameLens.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";

/// @title ProtocolBoonDrawRequestTwin -- the Degenerette protocol boon draw is fixed at its request.
/// @notice A bet enters the protocol boon draw of its day with the bettor's activity score frozen
///         into the entry. After the next daily request, a smite on a bettor, a purchase that moves
///         its live score, or a curse cure changes no entry: the draw awards the same boons to the
///         same players.
contract ProtocolBoonDrawRequestTwin is DeployProtocol {
    bytes32 private constant AWARDED = keccak256("ProtocolBoonDrawAwarded(uint32,uint32,uint24,uint8,uint32,uint8)");
    bytes32 private constant MINER_WORK = keccak256("MinerWork(address,uint8,uint256,uint256)");
    uint256 private constant BETTORS = 5;

    DegenerusGameLens private lens;
    address[BETTORS] private bettors;
    address private deity;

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
    }

    function testProtocolBoonDrawIgnoresPostRequestActivityChanges() public {
        uint24 day = game.currentDayView_g542950();
        // Entries: every bettor bets on both issuers' pools (symbols 0 and 6).
        for (uint256 i; i < BETTORS; ++i) {
            vm.prank(bettors[i]);
            game.betDegenerette{value: 0.005 ether + i * 0.001 ether}(0, 0, uint128(0.005 ether + i * 0.001 ether), 1, 0);
            vm.prank(bettors[i]);
            game.betDegenerette{value: 0.005 ether}(0, 0, 0.005 ether, 1, 6);
        }
        assertEq(lens.protocolBoonPool(address(game), address(vault), day).entryCount, BETTORS, "entries are in the pool");
        uint256[BETTORS] memory scoreBefore;
        for (uint256 i; i < BETTORS; ++i) (scoreBefore[i],) = game.playerActivityScore(bettors[i]);
        assertGt(scoreBefore[0], 0, "fixture: bettors carry a live score");

        // The next daily request.
        vm.warp(block.timestamp + 1 days);
        for (uint256 i; i < 200 && !game.rngLocked(); ++i) {
            _answerStale();
            game.mineRun(type(uint32).max);
        }
        assertTrue(game.rngLocked(), "the daily request is out");
        bytes32 entriesAtRequest = _entries(day);
        uint256 snap = vm.snapshotState();

        // Twin A: the word arrives with nothing in between.
        (bytes32 quiet, uint256 quietAwards) = _deliverAndFinish(0xB00A);
        assertGt(quietAwards, 0, "the draw awarded boons");
        uint256 maskV = lens.protocolBoonPool(address(game), address(vault), day).awardedMask;
        uint256 maskS = lens.protocolBoonPool(address(game), address(sdgnrs), day).awardedMask;
        assertGt(maskV + maskS, 0, "pools recorded awards");

        bytes32[] memory quietTrail = _trail;
        bytes32[] memory quietHeads = _heads;

        // Twin B: scores move after the request, before and after the word. Mode 1 smites the
        // bettors, mode 2 buys for them.
        for (uint8 mode = 1; mode <= 2; ++mode) {
            assertTrue(vm.revertToState(snap));
            _moveScores(mode);
            assertEq(_entries(day), entriesAtRequest, "stored entries and scores are untouched");
            mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), 0xB00A);
            _moveScores(mode);
            (bytes32 moved, uint256 movedAwards) = _finish();
            for (uint256 i; i < quietTrail.length && i < _trail.length; ++i) {
                if (quietTrail[i] != _trail[i]) {
                    emit log_named_uint("mode", mode);
                    emit log_named_uint("first differing log", i);
                    emit log_named_bytes32("quiet topic", quietHeads[i]);
                    emit log_named_bytes32("moved topic", _heads[i]);
                    break;
                }
            }
            assertEq(movedAwards, quietAwards, "same number of awards");
            assertEq(moved, quiet, "the draw awards the same boons to the same players");
            assertEq(lens.protocolBoonPool(address(game), address(vault), day).awardedMask, maskV, "same vault mask");
            assertEq(lens.protocolBoonPool(address(game), address(sdgnrs), day).awardedMask, maskS, "same sDGNRS mask");
        }
    }

    bytes32[] private _trail;
    bytes32[] private _heads;

    function _moveScores(uint8 mode) private {
        for (uint256 i; i < BETTORS; ++i) {
            if (mode == 1) {
                uint32 id = game.walletIdOf_g3120(bettors[i]);
                uint8 curses = game.curseCountOf(bettors[i]);
                vm.prank(deity);
                game.smite(9, id);
                assertGt(game.curseCountOf(bettors[i]), curses, "the smite cursed the bettor");
            } else {
                // A FLIP coinflip deposit moves quest progress and activity without adding ETH to the
                // prize pools (a paid purchase would change the pool amounts the day reports).
                vm.prank(address(game));
                coin.mintForGame_g152734(bettors[i], 10_000);
                vm.prank(bettors[i]);
                coinflip.playCoinflip(0, 1_000);
            }
        }
        vm.getRecordedLogs();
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
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), word);
        return _finish();
    }

    function _finish() private returns (bytes32 digest, uint256 awards) {
        delete _trail;
        delete _heads;
        for (uint256 i; i < 300; ++i) {
            if (game.rngComplete() && !game.advanceDue() && !game.rngLocked()) break;
            _answerStale();
            vm.recordLogs();
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 j; j < logs.length; ++j) {
                if (logs[j].emitter != address(game) || logs[j].topics.length == 0) continue;
                if (logs[j].topics[0] == MINER_WORK) continue;
                if (logs[j].topics[0] == AWARDED) ++awards;
                digest = keccak256(abi.encode(digest, logs[j].topics, logs[j].data));
                _trail.push(keccak256(abi.encode(logs[j].topics, logs[j].data)));
                _heads.push(logs[j].topics[0]);
            }
            if (!ok) break;
        }
    }

    function _answerStale() private {
        uint256 id = mockVRF.lastRequestId();
        if (id == 0) return;
        (,, bool fulfilled) = mockVRF.pendingRequests(id);
        if (!fulfilled && !game.rngLocked()) mockVRF.fulfillRandomWords(id, 777);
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
