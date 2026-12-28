// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {Test} from "forge-std/Test.sol";
import {DegenerusGame} from "../../contracts/DegenerusGame.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {TransientLivenessHarness} from "./TransientLiveness.t.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {MockVRFCoordinator} from "../../contracts/mocks/MockVRFCoordinator.sol";

contract PurchaseDeadlineTest is Test {
    TransientLivenessHarness private h;
    function setUp() public { vm.warp(1000 days + 12 hours); h = new TransientLivenessHarness(); }
    function test_BothLevelZeroAndLaterLevelsUseThirtyCompletedDays() public {
        for (uint24 lvl; lvl < 2; ++lvl) {
            h.seed(lvl, 29, true, uint48(vm.getBlockTimestamp() - 1 days));
            assertFalse(h.liveness()); assertFalse(h.distress());
            h.seed(lvl, 30, false, uint48(vm.getBlockTimestamp() - 1 days));
            assertFalse(h.liveness()); assertTrue(h.distress());
            h.seed(lvl, 30, true, uint48(vm.getBlockTimestamp()));
            assertFalse(h.liveness(), "completion window stays open for rescue");
            vm.warp(vm.getBlockTimestamp() + 1 days);
            assertTrue(h.liveness());
        }
    }
    /// @notice Distress credit is the ETH the level still needs: target - next + 1 while next <= target
    ///         (liveness's own test), counting a frozen pool's pending next credit; zero before the
    ///         deadline, once met, and once the level is past its purchase phase.
    function test_DistressNeedIsTheRemainingGap() public {
        h.seed(1, 29, true, uint48(vm.getBlockTimestamp() - 1 days));
        assertEq(h.need(), 0, "before the deadline day");
        h.seed(1, 30, false, uint48(vm.getBlockTimestamp() - 1 days));
        assertEq(h.need(), 1 ether + 1, "next 9, target 10");
        h.pool(10 ether);
        assertEq(h.need(), 1, "next == target is still short by one wei");
        h.pool(10 ether + 1);
        assertEq(h.need(), 0, "met: next > target");
        h.pool(9 ether);
        h.freeze(0.4 ether);
        assertEq(h.need(), 0.6 ether + 1, "pending credit of a frozen pool counts");
        h.freeze(2 ether);
        assertEq(h.need(), 0, "met through pending credit");
        h.seed(1, 30, false, uint48(vm.getBlockTimestamp() - 1 days));
        h.phase(1);
        assertEq(h.need(), 0, "lastPurchaseDay");
        h.phase(2);
        assertEq(h.need(), 0, "jackpot phase");
    }

    /// @notice The timeout and the distress need read the same money: credit waiting in a frozen pool counts for
    ///         both, so a level paid over its target while a late day is in flight goes on.
    function test_TimeoutCountsThePendingCreditOfAFrozenPool() public {
        h.seed(1, 31, false, uint48(vm.getBlockTimestamp() - 1 days));
        assertTrue(h.liveness(), "next 9, target 10");
        h.freeze(1 ether);
        assertEq(h.need(), 1, "exactly at the target is still short by one wei");
        assertTrue(h.liveness());
        h.freeze(1 ether + 1);
        assertEq(h.need(), 0, "met through pending credit");
        assertFalse(h.liveness());
        h.latch();
        assertTrue(h.liveness(), "nothing thaws an ending that has started");
    }

    function test_FundedPhasesOnlyFaceFourteenDayHardDeadline() public {
        uint48 nowTs = uint48(vm.getBlockTimestamp());
        for (uint8 phase = 1; phase <= 2; ++phase) {
            h.seed(5, 31, true, nowTs); h.phase(phase);
            vm.warp(uint256(nowTs) + 14 days - 1); assertFalse(h.liveness());
            vm.warp(uint256(nowTs) + 14 days); assertTrue(h.liveness());
        }
    }
}
contract PurchaseDeadlineSeeder is DegenerusGame {
    function seed(uint24 age) external {
        uint24 day = 9 + age;
        level = 1;
        purchaseStartDay = 9;
        dailyIdx = day;
        dailyComplete = true;
        lastDailyCompletedAt = uint48(block.timestamp - (age > 30 ? 1 days : 0));
        lastDailyRequestWallDay = _wallDayAt(lastDailyCompletedAt);
        _setRngComplete(true);
        _setLevelPrizePool(1, 10 ether);
        _setPrizePools(9 ether, 0);
        currentPrizePool = 0;
        _releaseTicketQueue(_tqFarFutureKey(2));
        earlyTicketLevel = 2;
        ticketsFullyProcessed = false;
        subsFullyProcessed = true;
        _afkingResetDay = day;
    }
}

contract PurchaseDeadlineIntegrationTest is DeployProtocol {
    address private constant BUYER = address(0xB077);
    bytes4 private constant GAME_OVER = bytes4(keccak256("GameOver()"));

    function setUp() public {
        _deployProtocol();
        mockVRF.fundSubscription(1, 1_000 ether);
        vm.warp(block.timestamp + 500 days);
        vm.deal(BUYER, 10 ether);
        vm.deal(address(game), 20 ether);
    }

    function _seed(uint24 age) private {
        bytes memory original = address(game).code;
        vm.etch(address(game), type(PurchaseDeadlineSeeder).runtimeCode);
        PurchaseDeadlineSeeder(payable(address(game))).seed(age);
        vm.etch(address(game), original);
        uint256 packed = uint256(vm.load(address(coinflip), bytes32(uint256(4))));
        vm.store(address(coinflip), bytes32(uint256(4)), bytes32((packed & ~(uint256(0xffffff) << 176)) | (uint256(9 + age) << 176)));
    }

    function _advanceWithVrf() private {
        game.mineRun(0);
        uint256 id = mockVRF.lastRequestId();
        if (id != 0) {
            (, , bool fulfilled) = mockVRF.pendingRequests(id);
            if (!fulfilled) mockVRF.fulfillRandomWords(id, uint256(keccak256(abi.encode(id))));
        }
    }

    function test_day30DistressLootboxRescuesLevel() public {
        _seed(30);
        uint256 nextBefore = game.nextPrizePoolView();
        uint256 futureBefore = game.futurePrizePoolView();
        // Next 9, target 10: the level needs 1 ETH + 1 wei. The 2 ETH box crosses it, so its part
        // within the need goes to next and the rest takes the ordinary split: 90% future (floored),
        // next everything else, so not a wei of the box is lost.
        uint256 need = 1 ether + 1;
        uint256 future = (2 ether - need) * 9000 / 10_000;
        vm.prank(BUYER);
        game.purchaseOrderFor{value: 2 ether}(0, 0, BoxOrderLib.boCustom(2 ether), bytes32(0), MintPaymentKind.DirectEth, false);
        assertEq(game.futurePrizePoolView() - futureBefore, future, "rest at 90% future");
        assertEq(game.nextPrizePoolView() - nextBefore, 2 ether - future, "need plus 10% of the rest to next");
        assertEq(game.nextPrizePoolView() - nextBefore + game.futurePrizePoolView() - futureBefore, 2 ether, "every wei lands");

        // Finish the funded level beyond its purchase deadline, across all three jackpot days.
        uint256 nextTimestamp = block.timestamp;
        // setUp's synthetic 500-day jump leaves expired scheduled Craps days that the engine
        // maintains one checkpoint per call before the day's request, so a day is driven until
        // the engine has nothing left to do (not merely until a call leaves the lock clear).
        for (uint256 day; day < 6; ++day) {
            for (uint256 step; step < 1000; ++step) {
                if (game.currentLvl() == 2 && !game.jackpotPhase() && !game.rngLocked()) return;
                if (!game.rngLocked() && !game.advanceDue()) break;
                _advanceWithVrf();
            }
            assertFalse(game.gameOver(), "funded level must not die at day 31");
            nextTimestamp += 1 days;
            vm.warp(nextTimestamp);
        }
        fail("rescued level did not finish its jackpot");
    }

    /// @notice The deadline day and the day after it both run past a reset. Buyers meet the target in between, while
    ///         the pools are frozen: the reset doesn't end the level, the late day folds the credit in and the next
    ///         day's seal closes the level.
    function test_levelPaidWhileFrozenSurvivesTheNextReset() public {
        _seed(29);
        uint256 nowTs = _nextReset(vm.getBlockTimestamp()) + 10 minutes;
        vm.warp(nowTs);
        _mineToOpenRequest();
        nowTs = _nextReset(nowTs) + 1 hours;
        vm.warp(nowTs);
        _answerAndUnlock();
        _mineToOpenRequest();

        vm.prank(BUYER);
        game.purchaseOrderFor{value: 4 ether}(0, 0, BoxOrderLib.boCustom(4 ether), bytes32(0), MintPaymentKind.DirectEth, false);
        assertLe(game.nextPrizePoolView(), 10 ether, "the credit waits in the frozen pool");

        vm.warp(_nextReset(nowTs));
        _answerAndUnlock();
        assertFalse(_terminalLatched(), "a level paid over its target goes on");
        assertGt(game.nextPrizePoolView(), 10 ether, "the credit folded in");
    }

    function _nextReset(uint256 ts) private pure returns (uint256) {
        return ((ts - 82_620) / 1 days + 1) * 1 days + 82_620;
    }

    function _openRequest() private view returns (uint256 id) {
        id = mockVRF.lastRequestId();
        if (id == 0) return 0;
        (, , bool fulfilled) = mockVRF.pendingRequests(id);
        if (fulfilled) id = 0;
    }

    function _mineToOpenRequest() private {
        for (uint256 step; step < 1000; ++step) {
            if (game.rngLocked() && _openRequest() != 0) return;
            _advanceWithVrfUnlessLocked();
        }
        fail("no daily request went out");
    }

    function _advanceWithVrfUnlessLocked() private {
        uint256 id = _openRequest();
        if (id != 0 && !game.rngLocked()) mockVRF.fulfillRandomWords(id, uint256(keccak256(abi.encode(id))));
        game.mineRun(0);
    }

    function _answerAndUnlock() private {
        uint256 id = _openRequest();
        if (id != 0) mockVRF.fulfillRandomWords(id, uint256(keccak256(abi.encode(id))));
        for (uint256 step; step < 1000 && game.rngLocked() && !game.gameOver(); ++step) game.mineRun(0);
        assertFalse(game.rngLocked(), "the day did not finish");
    }

    /// @dev Bit 13 of rngFlagsAndNudges: the terminal latch set on the ending's first step.
    function _terminalLatched() private view returns (bool) {
        uint256 word = uint256(vm.load(address(game), bytes32(GameSlots.RNG_FLAGS_AND_NUDGES)));
        return (word >> (GameSlots.RNG_FLAGS_AND_NUDGES_OFFSET * 8)) & (1 << 13) != 0;
    }

    /// @dev The selector a claim with empty slots reverts with: it can never succeed, so which
    ///      check stops it says whether the claim window is open.
    function _bingoRevert(uint32 id) private returns (bytes4 sel) {
        uint32[8] memory slots;
        try game.claimBingo(id, 1, 0, slots) {
            revert("an empty-slot claim cannot succeed");
        } catch (bytes memory err) {
            sel = bytes4(err);
        }
    }

    function test_bingoClaimsCloseWhenTheEndingStartsNotWhenItFinishes() public {
        uint32 id = _giveWalletId(BUYER);
        assertTrue(_bingoRevert(id) != GAME_OVER, "normal play: the claim window is open");

        _seed(31);
        bool closedBeforeGameOver;
        for (uint256 i; i < 30 && !game.gameOver(); ++i) {
            _advanceWithVrf();
            if (_terminalLatched() && !game.gameOver()) {
                assertEq(_bingoRevert(id), GAME_OVER, "ending started, not over: claims closed");
                closedBeforeGameOver = true;
            }
        }
        assertTrue(closedBeforeGameOver, "the ending exposed a started-not-over state");
        assertTrue(game.gameOver(), "the ending finished");
        assertEq(_bingoRevert(id), GAME_OVER, "game over: claims closed");
    }

    /// @notice A normal ending still needs its terminal word, so a coordinator swap stays open while that
    ///         word is awaited and re-sends the request. From the word's delivery on a swap reverts.
    function test_swapRescuesTheTerminalWordAndClosesOnDelivery() public {
        _seed(31);
        for (uint256 i; i < 40 && !(_terminalLatched() && game.rngLocked()); ++i) game.mineRun(0);
        assertTrue(_terminalLatched() && game.rngLocked(), "the terminal request is out");
        vm.warp(vm.getBlockTimestamp() + 3 days);
        vm.expectRevert(bytes4(keccak256("RngNotReady()")));
        game.mineRun(0);

        MockVRFCoordinator fresh = _rotateCoordinator(100e18);
        assertEq(fresh.lastRequestId(), 1, "the swap re-sent the terminal request");
        fresh.fulfillRandomWords(1, uint256(keccak256("terminal")));
        _swapRefused();
        for (uint256 i; i < 60 && !game.gameOver(); ++i) {
            game.mineRun(0);
            _swapRefused();
        }
        assertTrue(game.gameOver(), "the final draw ran on the new coordinator's word");
    }

    /// @notice The deadline day completes with the level short, then VRF refuses every request. The ending
    ///         starts at the next reset with no request out; a swap stays open, and the next call
    ///         asks the new coordinator for the terminal word.
    function test_swapRescuesAnEndingWhoseRequestWasRefused() public {
        _seed(31);
        vm.mockCallRevert(address(mockVRF), abi.encodeWithSelector(MockVRFCoordinator.requestRandomWords.selector), "dead");
        for (uint256 i; i < 40; ++i) {
            try game.mineRun(0) {} catch { break; }
        }
        assertTrue(_terminalLatched(), "the ending started");
        assertFalse(game.rngLocked(), "no request went out");
        assertFalse(game.gameOver());
        vm.warp(vm.getBlockTimestamp() + 3 days);

        MockVRFCoordinator fresh = _rotateCoordinator(100e18);
        for (uint256 i; i < 60 && fresh.lastRequestId() == 0; ++i) game.mineRun(0);
        assertEq(fresh.lastRequestId(), 1, "the terminal request went to the new coordinator");
        fresh.fulfillRandomWords(1, uint256(keccak256("terminal")));
        _swapRefused();
        for (uint256 i; i < 60 && !game.gameOver(); ++i) game.mineRun(0);
        assertTrue(game.gameOver(), "the final draw ran");
    }

    function _swapRefused() private {
        vm.prank(address(admin));
        vm.expectRevert(GAME_OVER);
        game.updateVrfCoordinatorAndSub(address(mockVRF), 1, bytes32(uint256(1)), 300_000);
    }

    function test_day31BlocksPurchaseAndSettlesGameOver() public {
        _seed(31);
        assertTrue(game.livenessTriggered());
        vm.prank(BUYER);
        vm.expectRevert(bytes4(keccak256("E()")));
        game.purchaseOrderFor{value: 1 ether}(0, 0, BoxOrderLib.boCustom(1 ether), bytes32(0), MintPaymentKind.DirectEth, false);
        for (uint256 i; i < 30 && !game.gameOver(); ++i) _advanceWithVrf();
        assertTrue(game.gameOver(), "unfunded level ends after the 30-day deadline");
    }
}
