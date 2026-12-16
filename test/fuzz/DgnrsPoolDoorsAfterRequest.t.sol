// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {sDGNRS} from "../../contracts/sDGNRS.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {DegenerusGameDegeneretteModule} from "../../contracts/modules/DegenerusGameDegeneretteModule.sol";
import {EntropyLib} from "../../contracts/libraries/EntropyLib.sol";
import {RngTags} from "../../contracts/libraries/RngTags.sol";

/// @dev The module's own spin derivation (the spin seeds of `_rollBetSpin`), exposed so the test can
///      check its hard-coded word: a one-off search over words found it.
contract DegenSpinSearch is DegenerusGameDegeneretteModule {
    function score(uint256 word, uint8 symbol, uint8 spin) external pure returns (uint8) {
        uint256 resultSeed = EntropyLib.hash3(RngTags.BET_HOUSE, word, spin);
        uint256 spinSeed = EntropyLib.hash4(RngTags.BET_PLAYER, word, symbol, spin);
        return _rollSpin(spinSeed, resultSeed, symbol, 0).score;
    }
}


/// @title DgnrsPoolDoorsAfterRequest -- the DGNRS pools drawn by awards in a window with doors.
/// @notice A 10-spin ETH Degenerette bet is placed before a daily request. The fulfilment word is hard-coded
///         so that spin 9 of symbol 0 scores 7 (`DegenSpinSearch` re-derives it in the test). The bet's
///         settlement under that word draws the Reward pool through `_awardDegeneretteDgnrs`; the test
///         asserts the pool dropped in both twins. Twin B runs doors after the request, either before the
///         word arrives or after it and before it is consumed: a ticket and box order, a second
///         Degenerette bet, a FLIP stake, and a whale pass top-up. Each is asserted to have landed, and
///         every run drains its session to completion. The identity records of both twins match, with
///         the amount words of the daily snapshot, the ETH win amounts, and the capped spin's ETH share,
///         box amount and credit masked.
contract DgnrsPoolDoorsAfterRequest is DeployProtocol {
    uint256 private constant WORD = 110886797286410236826923094634442968356882812948796104763735715001506240525673;
    uint8 private constant SYMBOL = 0;
    uint8 private constant WIN_SPIN = 9;
    uint8 private constant SPINS = 10;
    bytes32 private constant MINER_WORK_SIG = keccak256("MinerWork(address,uint8,uint256,uint256)");

    address private bettor = address(0xB1);
    address private orderer = address(0xB2);
    address private bettor2 = address(0xB3);
    address private flipper = address(0xB4);
    address private whaler = address(0xB5);

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        mockVRF.fundSubscription(1, 1_000 ether);
        vm.deal(address(game), 1_000 ether);
        _complete();
        address[5] memory who = [bettor, orderer, bettor2, flipper, whaler];
        for (uint256 i; i < who.length; ++i) {
            _giveWalletId(who[i]);
            vm.deal(who[i], 1_000 ether);
        }
        // The whaler opens its far-future lanes first, so its later purchase is a top-up.
        vm.prank(whaler);
        game.purchaseWhalePass{value: 100 ether}(0, 1, bytes32(0));
        vm.prank(address(game));
        coin.mintForGame_g152734(flipper, 10_000);
    }

    function _identity(bytes32 topic0, bytes memory data) private pure returns (bytes memory kept) {
        kept = bytes.concat(data);
        uint256 mask;
        if (topic0 == keccak256("PrizePoolDailySnapshot(uint256,uint256,uint256,uint256,uint256,uint256,uint24)")) mask = 0x3f;
        else if (topic0 == keccak256("JackpotEthWin(uint32,uint24,uint16,uint256,uint256)")) mask = 0x1;
        // The winning spin's ETH share is capped at a tenth of the live future pool, which the doors
        // grow; the capped share, the box leg it spills into and the credited ETH follow that read.
        // The box seed binds the bet id, so the box's rolled fields stay in the fold.
        else if (topic0 == keccak256("PayoutCapped(uint32,uint256,uint256)")) mask = 0x3;
        else if (topic0 == keccak256("LootBoxOpened(uint32,uint48,uint256,uint24,uint32,uint256,bool)")) mask = 0x1;
        else if (topic0 == keccak256("LootBoxReward(uint32,uint8,uint256,uint256)")) mask = 0x1;
        else if (topic0 == keccak256("PlayerCredited(uint32,uint256)")) mask = 0x1;
        for (uint256 w; (w + 1) * 32 <= kept.length && w < 8; ++w) {
            if (mask & (uint256(1) << w) == 0) continue;
            assembly ("memory-safe") { mstore(add(add(kept, 32), mul(w, 32)), 0) }
        }
    }

    bytes32[] private _heads;

    /// @dev Logs are folded only while the known request is the live one: a later request drains the write
    ///      cohort the doors fed, under a word unknown at the doors, and is not part of the comparison.
    function _finish(uint256 knownReq) private returns (bytes32 digest, uint256 count) {
        delete _heads;
        bool finished;
        for (uint256 i; i < 300; ++i) {
            if (game.rngComplete() && !game.advanceDue() && !game.rngLocked()) {
                finished = true;
                break;
            }
            uint256 id = mockVRF.lastRequestId();
            (,, bool fulfilled) = mockVRF.pendingRequests(id);
            if (!fulfilled && !game.rngLocked()) mockVRF.fulfillRandomWords(id, uint256(keccak256(abi.encode(id, "later"))) | 2);
            bool known = mockVRF.lastRequestId() <= knownReq;
            vm.recordLogs();
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 j; j < logs.length; ++j) {
                if (logs[j].emitter != address(game) || logs[j].topics.length == 0) continue;
                if (logs[j].topics[0] == MINER_WORK_SIG || !known) continue;
                digest = keccak256(abi.encode(digest, logs[j].topics, _identity(logs[j].topics[0], logs[j].data)));
                _heads.push(logs[j].topics[0]);
                ++count;
            }
            if (!ok) break;
        }
        assertTrue(finished || (game.rngComplete() && !game.advanceDue() && !game.rngLocked()), "the session completed");
    }

    function _doors() private returns (uint256 landed) {
        (,,,, uint256 price) = game.purchaseInfo_g1027();
        uint256 balBefore = address(game).balance;
        vm.prank(orderer);
        try game.purchaseOrderFor{value: price * 2 + 1 ether}(
            0, 800, BoxOrderLib.boCustomFloor(1 ether), bytes32(0), MintPaymentKind.DirectEth, false
        ) {
            if (address(game).balance > balBefore) ++landed;
        } catch {}
        balBefore = address(game).balance;
        vm.prank(bettor2);
        try game.betDegenerette{value: 0.05 ether}(0, 0, 0.01 ether, 5, 3) {
            if (address(game).balance > balBefore) ++landed;
        } catch {}
        uint256 flipBefore = coin.balanceOf(flipper);
        vm.prank(flipper);
        try coinflip.playCoinflip(0, 1_000) {
            if (coin.balanceOf(flipper) < flipBefore) ++landed;
        } catch {}
        balBefore = address(game).balance;
        vm.prank(whaler);
        try game.purchaseWhalePass{value: 100 ether}(0, 1, bytes32(0)) {
            if (address(game).balance > balBefore) ++landed;
        } catch {}
    }

    function test_DegeneretteDgnrsAwardRunsInBothTwinsAndDoorsKeepIdentities() public {
        _witness(false);
    }

    function test_DoorsBeforeTheWordKeepTheAwardAndIdentities() public {
        _witness(true);
    }

    function _witness(bool beforeWord) private {
        DegenSpinSearch search = new DegenSpinSearch();
        assertGe(search.score(WORD, SYMBOL, WIN_SPIN), 7, "the hard-coded word gives spin 9 a 7-match");
        vm.prank(bettor);
        game.betDegenerette{value: 0.1 ether}(0, 0, 0.01 ether, SPINS, SYMBOL);

        vm.warp(vm.getBlockTimestamp() + 1 days);
        for (uint256 i; i < 300 && !game.rngLocked(); ++i) {
            uint256 id = mockVRF.lastRequestId();
            if (id != 0) {
                (,, bool fulfilled) = mockVRF.pendingRequests(id);
                if (!fulfilled && !game.rngLocked()) mockVRF.fulfillRandomWords(id, 777);
            }
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", type(uint32).max));
            if (!ok) break;
        }
        assertTrue(game.rngLocked(), "the daily request is out");
        uint256 knownReq = mockVRF.lastRequestId();
        if (!beforeWord) mockVRF.fulfillRandomWords(knownReq, WORD);
        uint256 rewardBefore = sdgnrs.poolBalance(sDGNRS.Pool.Reward);
        uint256 snap = vm.snapshotState();

        if (beforeWord) mockVRF.fulfillRandomWords(knownReq, WORD);
        (bytes32 quiet, uint256 quietLogs) = _finish(knownReq);
        bytes32[] memory quietHeads = _heads;
        uint256 dropA = rewardBefore - sdgnrs.poolBalance(sDGNRS.Pool.Reward);
        assertGt(dropA, 0, "twin A: the Degenerette DGNRS award drew the Reward pool");

        assertTrue(vm.revertToState(snap));
        uint256 landed = _doors();
        emit log_named_uint("doors landed in twin B (of 4)", landed);
        assertEq(landed, 4, "every door landed: order, bet, FLIP stake, whale top-up");
        if (beforeWord) mockVRF.fulfillRandomWords(knownReq, WORD);
        (bytes32 acted, uint256 actedLogs) = _finish(knownReq);
        uint256 dropB = rewardBefore - sdgnrs.poolBalance(sDGNRS.Pool.Reward);
        assertGt(dropB, 0, "twin B: the Degenerette DGNRS award drew the Reward pool");
        assertEq(dropB, dropA, "both twins pay the same award");
        for (uint256 i; i < _heads.length; ++i) {
            uint256 inActed;
            uint256 inQuiet;
            for (uint256 k; k < _heads.length; ++k) if (_heads[k] == _heads[i]) ++inActed;
            for (uint256 k; k < quietHeads.length; ++k) if (quietHeads[k] == _heads[i]) ++inQuiet;
            if (inActed != inQuiet) emit log_named_bytes32("event kind with a different count in twin B", _heads[i]);
        }
        assertEq(actedLogs, quietLogs, "the same number of Game logs");
        assertEq(acted, quiet, "the identity records match with amount words masked");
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
