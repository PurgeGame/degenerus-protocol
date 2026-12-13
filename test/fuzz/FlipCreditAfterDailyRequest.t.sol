// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {CoinflipStakeSetter} from "../helpers/CoinflipStakeSetter.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";

/// @dev The production Coinflip with a read of one stake lane.
contract StakeLaneProbe is CoinflipStakeSetter {
    function stakeLane(uint24 day, uint32 id) external view returns (uint256) {
        return _flipStake(day, id);
    }
}

/// @title FlipCreditAfterDailyRequest -- FLIP credits after a daily request land on the next day.
/// @notice Purchases through an affiliate code, a pass top-up and a FLIP wager credit FLIP to the
///         buyer and to the code's owner. After a daily request every such credit sits in the stake
///         ring of the day after the requested one; the requested day's stakes, its coinflip
///         result and every claim of it equal the twin without the actions.
contract FlipCreditAfterDailyRequest is DeployProtocol {
    bytes32 private constant CODE = bytes32("FLIPCREDIT");

    address private owner = address(0xAF111);
    address private buyer = address(0xB0B0);
    address private holder = address(0xA0A0);
    address private bettor = address(0xBE77);
    uint32 private ownerId;
    uint32 private buyerId;
    uint32 private holderId;
    uint32 private bettorId;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        mockVRF.fundSubscription(1, 1_000 ether);
        vm.deal(buyer, 1_000 ether);
        vm.deal(holder, 1_000 ether);
        vm.deal(bettor, 1_000 ether);
        ownerId = _giveWalletId(owner);
        buyerId = _giveWalletId(buyer);
        holderId = _giveWalletId(holder);
        bettorId = _giveWalletId(bettor);
        vm.prank(owner);
        affiliate.createAffiliateCode(CODE, 0);
        // The holder owns a whale pass (so a top-up reuses its lanes) and the bettor holds FLIP.
        vm.prank(holder);
        game.purchaseWhalePass{value: 100 ether}(0, 1, CODE);
        vm.prank(address(game));
        coin.mintForGame_g152734(bettor, 100_000 ether);
        _complete();
    }

    function test_FlipCreditAfterDailyRequest() public {
        vm.warp(block.timestamp + 1 days);
        for (uint256 i; i < 300 && !game.rngLocked(); ++i) {
            _answerStale();
            game.mineRun(type(uint32).max);
        }
        assertTrue(game.rngLocked(), "the daily request is out");
        uint24 day = coinflip.requestedDailyIdx();
        uint256[4] memory before = _lanes(day);
        uint256[4] memory next = _lanes(day + 1);
        uint256 snap = vm.snapshotState();

        // Twin A: nothing happens.
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), 0xF11B);
        _finish();
        bytes32 quiet = _day(day);

        // Twin B: the credits land before the word and after it.
        assertTrue(vm.revertToState(snap));
        _actions();
        assertEq(keccak256(abi.encode(_lanes(day))), keccak256(abi.encode(before)), "the requested day's stakes are unchanged");
        uint256[4] memory later = _lanes(day + 1);
        assertGt(later[0] + later[1] + later[2] + later[3], next[0] + next[1] + next[2] + next[3], "credits landed on the next day");
        assertGt(later[1] + later[2], next[1] + next[2], "the buyer's and holder's kickbacks landed on the next day");
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), 0xF11B);
        _actions();
        assertEq(keccak256(abi.encode(_lanes(day))), keccak256(abi.encode(before)), "stakes stay unchanged after the word");
        _finish();
        assertEq(_day(day), quiet, "the requested day's result, claims and stakes equal the twin");
    }

    function _actions() private {
        vm.prank(buyer);
        game.purchaseOrderFor{value: 1.01 ether}(
            0, 400, BoxOrderLib.boCustomFloor(1 ether), CODE, MintPaymentKind.DirectEth, false);
        vm.prank(holder);
        (bool topUp,) = address(game).call{value: 100 ether}(
            abi.encodeWithSignature("purchaseWhalePass(uint32,uint256,bytes32)", uint32(0), uint256(1), CODE));
        topUp;
        vm.prank(bettor);
        (bool bet,) = address(game).call(
            abi.encodeWithSignature("betDegenerette(uint32,uint8,uint128,uint8,uint8)", uint32(0), uint8(1), uint128(100 ether), uint8(1), uint8(5)));
        bet;
        vm.getRecordedLogs();
    }

    function _lanes(uint24 day) private returns (uint256[4] memory v) {
        bytes memory code = address(coinflip).code;
        vm.etch(address(coinflip), type(StakeLaneProbe).runtimeCode);
        v[0] = StakeLaneProbe(address(coinflip)).stakeLane(day, ownerId);
        v[1] = StakeLaneProbe(address(coinflip)).stakeLane(day, buyerId);
        v[2] = StakeLaneProbe(address(coinflip)).stakeLane(day, holderId);
        v[3] = StakeLaneProbe(address(coinflip)).stakeLane(day, bettorId);
        vm.etch(address(coinflip), code);
    }

    /// @dev The requested day's result and every claim of it, once the day is complete.
    function _day(uint24 day) private view returns (bytes32 h) {
        (uint16 reward, bool win) = coinflip.getCoinflipDayResult(day);
        h = keccak256(abi.encode(reward, win));
        address[4] memory who = [owner, buyer, holder, bettor];
        for (uint256 i; i < 4; ++i) h = keccak256(abi.encode(h, coinflip.previewClaimCoinflips(who[i])));
    }

    function _finish() private {
        for (uint256 i; i < 300; ++i) {
            if (game.rngComplete() && !game.advanceDue() && !game.rngLocked()) return;
            _answerStale();
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) return;
        }
        revert("harness: the day did not finish");
    }

    function _answerStale() private {
        uint256 id = mockVRF.lastRequestId();
        if (id == 0) return;
        (,, bool fulfilled) = mockVRF.pendingRequests(id);
        if (!fulfilled && !game.rngLocked()) mockVRF.fulfillRandomWords(id, 777);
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
