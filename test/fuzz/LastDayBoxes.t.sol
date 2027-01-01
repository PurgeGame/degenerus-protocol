// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DegenerusGame} from "../../contracts/DegenerusGame.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {sDGNRS} from "../../contracts/sDGNRS.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";

/// @dev The live Game with fixture doors; etched only to seed or read, never for a tested call.
contract LastDayHost is DegenerusGame {
    /// @dev Level 2 is on sale, its thirtieth day is complete, and it needs `need` wei.
    function seed(uint256 need) external {
        level = 1;
        purchaseStartDay = 9;
        dailyIdx = 39;
        dailyComplete = true;
        lastDailyCompletedAt = uint48(block.timestamp);
        lastDailyRequestWallDay = _wallDayAt(lastDailyCompletedAt);
        _setRngComplete(true);
        _setLevelPrizePool(1, 10 ether);
        _setPrizePools(uint128(10 ether + 1 - need), 0);
        currentPrizePool = 0;
        _releaseTicketQueue(_tqWriteKey(1)); // level 1 is over, its tickets long drawn
        _releaseTicketQueue(_tqReadKey(1));
        _releaseTicketQueue(_tqFarFutureKey(1));
        _releaseTicketQueue(_tqFarFutureKey(2));
        earlyTicketLevel = 2;
        ticketsFullyProcessed = false;
        subsFullyProcessed = true;
        _afkingResetDay = 39;
        _recordDailyRng(39, uint256(keccak256("day 39")));
    }

    /// @dev Turn the seeded day back by one: day 39's request comes next. sDGNRS has these two balances.
    function eve(uint24 start, uint256 claimable, uint256 afking) external {
        purchaseStartDay = start;
        dailyIdx = 38;
        _afkingResetDay = 38;
        _sdgnrsBonusLevel = 1; // its whale passes of this level are bought
        _recordDailyRng(38, uint256(keccak256("day 38")));
        uint256 old = balancesPacked[SDGNRS_WALLET_ID];
        claimablePool = uint128(uint256(claimablePool) + claimable + afking - uint128(old) - (old >> 128));
        balancesPacked[SDGNRS_WALLET_ID] = claimable | (afking << 128);
    }

    function paySdgnrs(uint256 amount) external { balancesPacked[SDGNRS_WALLET_ID] += amount; claimablePool += uint128(amount); }

    /// @dev One ending step with plenty of gas, as the miner calls it.
    function endingStep() external {
        (bool ok, bytes memory reason) = ContractAddresses.GAME_ADVANCE_MODULE.delegatecall(
            abi.encodeWithSignature("runTerminalPhase(uint256)", uint256(12_000_000))
        );
        if (!ok) assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
    }

    /// @dev The ending's own swap went out, or it was decided without VRF.
    function endingMovedOn() external view returns (bool) {
        return _lrRead(LR_GO_SWAP_SHIFT, LR_GO_SWAP_MASK) != 0 || _lrRead(LR_GO_DEAD_SHIFT, LR_GO_DEAD_MASK) != 0;
    }

    /// @dev What waits beside the live pools while a day is being settled.
    function waiting() external view returns (uint256) {
        if (!prizePoolFrozen) return 0;
        uint256 p = prizePoolPendingPacked & ~POOL_PENDING_SENTINEL;
        return (p & POOL_HALF_MAX) + (p >> POOL_FUTURE_SHIFT);
    }

    /// @dev Entry `position` of the orders no request has sealed yet.
    function orderAt(uint256 position) external view returns (uint256) { return _boxEntryAt(_boxWriteBuffer(), position); }

    /// @dev Start with the box buffers the other way round, as after a last day with one request. Empty queues only.
    function turnBoxBuffers() external { lootboxRngPacked ^= uint256(1) << LR_BOX_OFFSET_SHIFT; }

    /// @dev Box orders no request has sealed yet, and sealed ones that aren't opened yet.
    function unopened() external view returns (uint256 open, uint256 sealed_) {
        open = (lootboxRngPacked >> LR_BOX_COUNT_SHIFT) & LR_COUNT_MASK;
        sealed_ = boxReadCount - boxCursor;
    }

    function need() external view returns (uint256) { return _distressNeed(); }
    function owed(uint24 lvl, uint32 id) external view returns (uint256 entries, uint256 hundredths) {
        uint80 w = _entryPacked(_tqWriteKey(lvl), id);
        uint80 r = _entryPacked(_tqReadKey(lvl), id);
        return (uint32(w >> 8) + uint32(r >> 8), uint8(w) + uint8(r));
    }
}

/// @notice On a level's last day no RNG request seals a luckbox order until the level is full, so it stays queued until the
///         level's fate is known: boxes if it fills, worth 10% more than they cost, tickets if the game ends. Bets and the
///         daily request go on as usual. An ordinary order still queued when the game ends becomes tickets too.
contract LastDayBoxesTest is DeployProtocol {
    address private constant ALICE = address(0xA11CE);
    address private constant BOB = address(0xB0B);
    address private constant CAROL = address(0xCA401);
    bytes32 private constant BUY_ID = keccak256("LootBoxBuy(uint32,uint48,uint32,uint256)");
    bytes32 private constant OPENED = keccak256("LootBoxOpened(uint32,uint48,uint256,uint24,uint32,uint256,bool)");
    bytes32 private constant APPLIED = keccak256("LootboxRngApplied(uint48,uint256,uint256)");
    bytes32 private constant TICKETS = keccak256("EntriesQueuedScaled(uint32,uint24,uint32)");

    bytes private hostCode;
    bytes private targetCode;

    function setUp() public {
        _deployProtocol();
        mockVRF.fundSubscription(1, 1_000 ether);
        vm.warp(_nextReset(block.timestamp + 500 days) + 2 hours);
        vm.deal(ALICE, 100_000 ether);
        vm.deal(BOB, 100_000 ether);
        vm.deal(address(game), 20 ether);
        hostCode = type(LastDayHost).runtimeCode; targetCode = type(LastDayTarget).runtimeCode;
    }

    // ---- The level fills ----

    /// @notice Boxes alone ask for no mid-day word until the level is full. Then they do, the same day.
    function test_BoxesAskForNoWordUntilTheLevelIsFull() public {
        _seed(3 ether);
        uint256 id = mockVRF.lastRequestId();
        _buy(ALICE, 1, 1 ether);
        _buy(BOB, 1, 1 ether);
        assertEq(_need(), 1 ether, "the ETH counts right away");
        _mine(60);
        assertEq(mockVRF.lastRequestId(), id, "no request");
        assertEq(_unopened(), 2, "short: the boxes wait");

        vm.recordLogs();
        _buy(ALICE, 20, 0.05 ether);
        assertEq(_need(), 0, "full");
        _mine(60);
        assertGt(mockVRF.lastRequestId(), id, "a request of the same day");
        assertEq(_unopened(), 0, "opened");
        assertGe(_count(vm.getRecordedLogs(), OPENED), 1);
        assertFalse(game.gameOver());
    }

    /// @notice Bets get their words all day, and the boxes keep their place through any number of them. Once the level is
    ///         full the next word opens every box, and later orders open as usual, whichever buffer the boxes are in.
    function test_BetsSettleWhileTheBoxesWait() public {
        for (uint256 words = 1; words <= 4; ++words) {
            uint256 s0 = vm.snapshotState();
            _seed(20 ether);
            vm.recordLogs();
            for (uint256 i; i < words; ++i) {
                uint256 id = mockVRF.lastRequestId();
                _buy(ALICE, 20, 0.05 ether);
                _bet(CAROL, 2 ether);
                _mine(60);
                assertEq(mockVRF.lastRequestId(), id + 1, "the bet got its word");
                assertEq(game.degeneretteBetInfo(uint48(0), 1) + game.degeneretteBetInfo(uint48(1), 1), 0, "and is settled");
                (uint256 open, uint256 sealed_) = _queues();
                assertEq(open, i + 1, "every box order still waits");
                assertEq(sealed_, 0);
            }
            Vm.Log[] memory logs = vm.getRecordedLogs();
            assertEq(_boxesOpened(logs, 0), 0, "no box opened");
            uint256[] memory refs = _boxRefs(logs, words);

            vm.recordLogs();
            _buy(BOB, 1, 20 ether - words * 1 ether);
            assertEq(_need(), 0);
            _mine(60);
            assertEq(_unopened(), 0);
            logs = vm.getRecordedLogs();
            for (uint256 i; i < words; ++i) {
                // A kept order opens at its own position, under the buffer of the word that opens it.
                assertGt(_boxesOpened(logs, (refs[i] & ~uint256(1)) | _appliedIndex(logs)), 0, "opened under its word's buffer");
            }

            for (uint256 i; i < 3; ++i) {
                vm.recordLogs();
                _buy(ALICE, 20, 0.05 ether);
                _mine(60);
                assertEq(_unopened(), 0, "an ordinary order opens with the next word");
                logs = vm.getRecordedLogs();
                uint256 ref = _boxRefs(logs, 1)[0];
                assertGt(_boxesOpened(logs, ref), 0, "under the tag it was bought with");
                assertEq(ref & 1, _appliedIndex(logs), "and its word's buffer");
            }
            vm.revertToState(s0);
        }
    }

    /// @dev The event tag of each box order bought in `logs`: its position and physical buffer.
    function _boxRefs(Vm.Log[] memory logs, uint256 n) private pure returns (uint256[] memory refs) {
        refs = new uint256[](n);
        uint256 k;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != BUY_ID) continue;
            (uint32 position,) = abi.decode(logs[i].data, (uint32, uint256));
            refs[k++] = (uint256(1) << 46) | (uint256(position) << 1) | uint256(logs[i].topics[2]);
        }
        assertEq(k, n);
    }

    /// @dev The buffer of the last word published in `logs`.
    function _appliedIndex(Vm.Log[] memory logs) private pure returns (uint256 index) {
        index = type(uint256).max;
        for (uint256 i; i < logs.length; ++i) if (logs[i].topics[0] == APPLIED) (index,,) = abi.decode(logs[i].data, (uint256, uint256, uint256));
        assertLt(index, 2);
    }

    /// @dev `LootBoxOpened` events of queued orders, of one tag if given.
    function _boxesOpened(Vm.Log[] memory logs, uint256 ref) private pure returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != OPENED) continue;
            uint256 tag = uint256(logs[i].topics[2]);
            if (ref == 0 ? tag >> 46 == 1 : tag == ref) ++n;
        }
    }

    function test_FilledLevelOpensBoxesWithTheDailyWord() public {
        _seed(1 ether);
        _buy(ALICE, 20, 0.05 ether);
        vm.warp(_nextReset(block.timestamp) + 1 minutes);
        _mineToDailyRequest();
        (uint256 open, uint256 sealed_) = _queues();
        assertEq(open, 0);
        assertEq(sealed_, 1, "the day's request sealed it");
        vm.recordLogs();
        _mine(400);
        assertEq(_unopened(), 0);
        assertGe(_count(vm.getRecordedLogs(), OPENED), 1);
        assertFalse(game.gameOver());
        assertEq(game.currentLvl(), 1, "the sealed level turns with the next day's request");
    }

    /// @notice The order that fills the level doesn't have to match it: up to 0.25 ETH more still goes in whole.
    function test_AnOrderMayEndAQuarterEthPastTheNeed() public {
        _seed(1 ether);
        uint256 next = game.nextPrizePoolView();
        uint256 future = game.futurePrizePoolView();
        uint256 s = vm.snapshotState();
        _buy(ALICE, 1, 1.25 ether);
        uint256 entry = _orderAt(0);
        assertEq(entry >> 84, 1, "last-day terms");
        assertEq(BoxOrderLib.boBoostBps(entry), 1000);
        assertEq(_need(), 0, "full");
        assertEq(game.nextPrizePoolView() - next, 1.25 ether, "all of it to the level");
        assertEq(game.futurePrizePoolView(), future);
        _mine(60);
        assertEq(_unopened(), 0, "opened");
        vm.revertToState(s);

        _buy(ALICE, 1, 1.251 ether);
        entry = _orderAt(0);
        assertEq(entry >> 84, 0, "one step more is an ordinary order");
        assertEq(BoxOrderLib.boBoostBps(entry), 0);
        assertEq(game.nextPrizePoolView() - next, 1 ether + 0.0251 ether, "the need plus 10% of the rest");
        assertEq(game.futurePrizePoolView() - future, 0.2259 ether);
    }

    function test_OneWeiShortTakesAnySmallBox() public {
        _seed(1);
        _buy(ALICE, 1, 0.24 ether);
        assertEq(_orderAt(0) >> 84, 1);
        assertEq(_need(), 0);
    }

    // ---- The game ends ----

    function test_DeadLevelTurnsBoxesIntoTicketsForTheEnding() public {
        _seed(8 ether);
        _buy(ALICE, 3, 1 ether);
        _buy(BOB, 1, 0.5 ether);
        uint256 price = game.mintPrice();
        uint32 alice = game.walletIdOf_g3120(ALICE);
        uint32 bob = game.walletIdOf_g3120(BOB);
        vm.warp(_nextReset(block.timestamp) + 1 minutes);
        assertTrue(game.livenessTriggered());
        uint256 a0 = game.claimableWinningsOf(ALICE);
        uint256 b0 = game.claimableWinningsOf(BOB);

        vm.recordLogs();
        _mine(600);
        assertTrue(game.gameOver());
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_count(logs, OPENED), 0, "never a box");
        assertEq(_scaled(logs, alice), 3 ether * 400 / price, "3 ETH of tickets");
        assertEq(_scaled(logs, bob), 0.5 ether * 400 / price, "0.5 ETH of tickets");
        assertEq(_unopened(), 0);
        assertGt(game.claimableWinningsOf(ALICE) + game.claimableWinningsOf(BOB), a0 + b0 + 3.5 ether, "they win more than they paid");
    }

    function test_DeadVrfCountsThemToo() public {
        _seed(8 ether);
        _buy(ALICE, 1, 1 ether);
        uint32 alice = game.walletIdOf_g3120(ALICE);
        uint256 price = game.mintPrice();
        vm.warp(block.timestamp + 31 days);
        vm.recordLogs();
        for (uint256 i; i < 300 && !game.gameOver(); ++i) { try game.mineRun(0) {} catch { break; } }
        assertTrue(game.gameOver(), "ended without a word");
        assertEq(_scaled(vm.getRecordedLogs(), alice), 1 ether * 400 / price);
        assertEq(_unopened(), 0);
    }

    /// @notice Ordinary orders too, when VRF dies on an ordinary day: the ones a request sealed and the ones bought after
    ///         it, each worth what it cost and no more.
    function test_OrdinaryBoxesBecomeTicketsToo() public {
        uint256 s0 = vm.snapshotState();
        _ordinaryBoxesBecomeTickets(false);
        vm.revertToState(s0);
        _ordinaryBoxesBecomeTickets(true);
    }

    function _ordinaryBoxesBecomeTickets(bool turned) private {
        _eve(8 ether, 30, 1, 0);
        if (turned) _turnBoxBuffers();
        _buy(ALICE, 70, 0.05 ether); // 50 + 20 boxes
        _buy(BOB, 1, 0.24 ether);
        _openLastDay();
        _buy(BOB, 1, 1.5 ether);
        _buy(CAROL, 2, 0.01 ether);
        (uint256 open, uint256 sealed_) = _queues();
        assertEq(open, 2);
        assertEq(sealed_, 3);
        assertEq(_orderAt(0) >> 84, 0, "ordinary");
        uint256 price = game.mintPrice();
        vm.warp(block.timestamp + 200 days);
        vm.recordLogs();
        for (uint256 i; i < 900 && !game.gameOver(); ++i) { try game.mineRun{gas: 2_500_000}(0) {} catch { break; } }
        assertTrue(game.gameOver(), "ended without a word");
        assertEq(_unopened(), 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_scaled(logs, game.walletIdOf_g3120(ALICE)), 3.5 ether * 400 / price);
        assertEq(_scaled(logs, game.walletIdOf_g3120(BOB)), 0.24 ether * 400 / price + 1.5 ether * 400 / price);
        assertEq(_scaled(logs, game.walletIdOf_g3120(CAROL)), 0.02 ether * 400 / price);
        assertEq(_count(logs, OPENED), 0);
    }

    /// @notice A big order keeps every box across its entries, and nothing of an opened cohort comes back.
    function test_BigOrdersKeepEveryBox() public {
        _seed(4 ether);
        for (uint256 i; i < 4; ++i) _buy(address(uint160(0x20000 + i)), 1, 1 ether);
        _mine(100);
        assertEq(_unopened(), 0);

        _seed(8 ether);
        uint256 price = game.mintPrice();
        _buy(ALICE, 120, 0.01 ether); // 50 + 50 + 20 boxes
        _buy(BOB, 1, 2 ether);
        assertEq(_unopened(), 4);
        uint32 alice = game.walletIdOf_g3120(ALICE);
        uint32 bob = game.walletIdOf_g3120(BOB);
        vm.warp(_nextReset(block.timestamp) + 1 minutes);
        vm.recordLogs();
        _mine(600);
        assertTrue(game.gameOver());
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_scaled(logs, alice), 1.2 ether * 400 / price);
        assertEq(_scaled(logs, bob), 2 ether * 400 / price);
        assertEq(_countFor(logs, TICKETS, 0x20000), 0, "nothing left of the first level");
    }

    /// @notice Gas of turning 90 orders of new wallets into tickets, for the bound.
    function test_GasOfTheConversion() public {
        _seed(200 ether);
        for (uint256 i; i < 90; ++i) _buy(address(uint160(0x10000 + i)), 1, 0.5 ether);
        vm.warp(_nextReset(block.timestamp) + 1 minutes);
        for (uint256 i; i < 50; ++i) {
            vm.cool(address(game));
            uint256 g = gasleft();
            game.mineRun(0);
            g -= gasleft();
            emit log_named_uint(string.concat("ending call, orders left ", vm.toString(_unopened())), g);
            if (_unopened() == 0) break;
        }
    }

    function _countFor(Vm.Log[] memory logs, bytes32 topic, uint256 wallet) private view returns (uint256 n) {
        uint256 id = game.walletIdOf_g3120(address(uint160(wallet)));
        for (uint256 i; i < logs.length; ++i) if (logs[i].topics[0] == topic && uint256(logs[i].topics[1]) == id) ++n;
    }

    // ---- Paid in stETH ----

    function test_StethPaysTheSaveBuy() public {
        _seed(3 ether);
        _skewShareRate();
        mockStETH.mint(ALICE, 10 ether);
        vm.prank(ALICE);
        mockStETH.approve(address(game), 2 ether);
        uint256 gameSteth = mockStETH.balanceOf(address(game));
        uint256 gameEth = address(game).balance;
        uint256 pool = game.claimablePoolView();

        vm.prank(ALICE);
        uint256 g = gasleft();
        game.saveLevelWithSteth(0, BoxOrderLib.boCustoms(2, 1 ether), bytes32(0));
        emit log_named_uint("stETH save buy", g - gasleft());
        assertEq(_orderAt(0) >> 84, 1, "on the same terms as an ETH order");
        assertEq(_need(), 1 ether, "counts right away");
        uint256 got = mockStETH.balanceOf(address(game)) - gameSteth;
        assertApproxEqAbs(got, 2 ether, 2, "at most two wei of Lido rounding");
        assertEq(address(game).balance, gameEth);
        assertEq(game.claimablePoolView(), pool, "nothing owed to anyone");
    }

    function test_StethCoversWhatTheEthLeavesOpen() public {
        _seed(3 ether);
        mockStETH.mint(ALICE, 10 ether);
        vm.startPrank(ALICE);
        mockStETH.approve(address(game), type(uint256).max);
        game.saveLevelWithSteth{value: 0.75 ether}(0, BoxOrderLib.boCustom(2 ether), bytes32(0));
        vm.stopPrank();
        assertApproxEqAbs(mockStETH.balanceOf(ALICE), 8.75 ether, 2);
        assertEq(_need(), 1 ether);
    }

    /// @notice stETH takes the same quarter ETH past the need, and nothing beyond it.
    function test_StethCanCompleteTheLevelAndThenTheDoorCloses() public {
        _seed(1 ether + 1);
        mockStETH.mint(ALICE, 10 ether);
        vm.startPrank(ALICE);
        mockStETH.approve(address(game), type(uint256).max);
        vm.expectRevert(bytes4(keccak256("E()")));
        game.saveLevelWithSteth(0, BoxOrderLib.boCustom(1.251 ether), bytes32(0));
        game.saveLevelWithSteth(0, BoxOrderLib.boCustom(1.25 ether), bytes32(0));
        vm.expectRevert(bytes4(keccak256("E()")));
        game.saveLevelWithSteth(0, BoxOrderLib.boCustom(1 ether), bytes32(0));
        vm.stopPrank();
        assertEq(_need(), 0);
        assertEq(_unopened(), 1);
        assertEq(_orderAt(0) >> 84, 1);
    }

    function test_StethRefusals() public {
        mockStETH.mint(ALICE, 10 ether);
        uint256 order = BoxOrderLib.boCustom(1 ether);
        vm.prank(ALICE);
        mockStETH.approve(address(game), type(uint256).max);
        vm.prank(ALICE);
        vm.expectRevert(bytes4(keccak256("E()")));
        game.saveLevelWithSteth(0, order, bytes32(0)); // an ordinary day

        _seed(3 ether);
        mockStETH.mint(BOB, 10 ether);
        vm.prank(BOB);
        vm.expectRevert();
        game.saveLevelWithSteth(0, order, bytes32(0)); // no allowance
        vm.prank(ALICE);
        vm.expectRevert();
        game.saveLevelWithSteth(0, BoxOrderLib.boCustoms(20, 1 ether), bytes32(0)); // more than they hold
        assertEq(_need(), 3 ether, "nothing counted");

        vm.warp(_nextReset(block.timestamp) + 1 minutes);
        vm.prank(ALICE);
        vm.expectRevert(bytes4(keccak256("E()")));
        game.saveLevelWithSteth(0, order, bytes32(0)); // the game is over
    }

    function test_StethOrderBecomesTicketsWhenTheLevelDies() public {
        _seed(8 ether);
        mockStETH.mint(ALICE, 10 ether);
        vm.startPrank(ALICE);
        mockStETH.approve(address(game), type(uint256).max);
        game.saveLevelWithSteth(0, BoxOrderLib.boCustom(3 ether), bytes32(0));
        vm.stopPrank();
        uint32 alice = game.walletIdOf_g3120(ALICE);
        uint256 price = game.mintPrice();
        vm.warp(_nextReset(block.timestamp) + 1 minutes);
        vm.recordLogs();
        _mine(600);
        assertTrue(game.gameOver());
        assertEq(_scaled(vm.getRecordedLogs(), alice), 3 ether * 400 / price);
        assertLe(game.claimablePoolView(), address(game).balance + mockStETH.balanceOf(address(game)), "covered");
    }

    /// @dev A share worth more than one wei and not a round number, as on mainnet.
    function _skewShareRate() private {
        mockStETH.mint(address(0xDEAD), 777 ether + 13);
        for (uint256 i; i < 9; ++i) mockStETH.rebase();
    }

    // ---- Many orders, small calls ----

    function test_ManyOrdersBecomeTicketsInChunks() public {
        _seed(200 ether);
        uint256 price = game.mintPrice();
        for (uint256 i; i < 240; ++i) _buy(address(uint160(0x10000 + i)), 1, 0.5 ether);
        vm.warp(_nextReset(block.timestamp) + 1 minutes);
        vm.recordLogs();
        _mineSmall(3_000_000);
        _mine(2000);
        assertTrue(game.gameOver());
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 total;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == TICKETS) total += _amount(logs[i]);
        }
        assertEq(total, 240 * (0.5 ether * 400 / price), "every order, once");
    }

    /// @notice Gas of a last-day purchase.
    function test_GasPerOrder() public {
        uint256 n = 90;
        _seed(45 ether);
        uint256 first;
        uint256 later;
        for (uint256 i; i < n; ++i) {
            uint256 g = _buy(address(uint160(0x10000 + i)), 1, 0.5 ether);
            if (i == 0) first = g; else later += g;
        }
        emit log_named_uint("last-day purchase, first", first);
        emit log_named_uint("last-day purchase, later ones", later / (n - 1));
    }

    // ---- Which word opens what ----

    /// @notice An order bought while the last day's word is in flight isn't opened by it, even if the level fills before
    ///         the word arrives: the next word opens it. Twenty boxes, because not every outcome emits `LootBoxOpened`.
    function test_AnOlderWordNeverOpensAnOrder() public {
        uint256 s0 = vm.snapshotState();
        bytes32 a = _openedWith(111, 777);
        vm.revertToState(s0);
        s0 = vm.snapshotState();
        bytes32 b = _openedWith(222, 777);
        vm.revertToState(s0);
        bytes32 c = _openedWith(111, 888);
        assertEq(a, b, "the older word changes nothing");
        assertTrue(a != c, "the next word decides");
    }

    function _openedWith(uint256 older, uint256 next) private returns (bytes32 result) {
        _eve(3 ether, 9, 1, 0);
        _openLastDay();
        uint256 id = mockVRF.lastRequestId();
        _buy(ALICE, 20, 0.05 ether);
        _buy(CAROL, 1, 2 ether);
        assertEq(_need(), 0, "full, with the older word still in flight");
        mockVRF.fulfillRandomWords(id, older);
        uint32 alice = game.walletIdOf_g3120(ALICE);
        vm.recordLogs();
        uint256 later;
        for (uint256 i; i < 400 && later == 0; ++i) {
            game.mineRun{gas: 3_000_000}(0);
            if (mockVRF.lastRequestId() != id) later = mockVRF.lastRequestId();
        }
        assertGt(later, id, "a second request");
        assertEq(_countFor(vm.getRecordedLogs(), OPENED, uint160(ALICE)), 0, "not opened by the older word");
        mockVRF.fulfillRandomWords(later, next);
        vm.recordLogs();
        for (uint256 i; i < 100; ++i) { try game.mineRun(0) {} catch { break; } if (mockVRF.lastRequestId() != later) break; }
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == OPENED && uint256(logs[i].topics[1]) == alice) {
                (, uint24 rolled, uint32 tickets, uint256 flip,) = abi.decode(logs[i].data, (uint256, uint24, uint32, uint256, bool));
                result = keccak256(abi.encode(result, rolled, tickets, flip));
            }
        }
        assertTrue(result != bytes32(0), "opened by the next word");
    }

    /// @notice A last day completed after the reset runs to the next one. The day after is requested as usual, without the
    ///         boxes: they still become tickets if nobody fills the level.
    function test_ALateLastDayKeepsItsOrdersQueued() public {
        uint256 id = _lateLastDay();
        uint256 price = game.mintPrice();
        vm.warp(_nextReset(block.timestamp) + 1 minutes);
        assertTrue(game.livenessTriggered());
        vm.recordLogs();
        _mine(900);
        assertTrue(game.gameOver());
        assertEq(mockVRF.lastRequestId(), id + 1, "the ending's own request only");
        assertEq(_scaled(vm.getRecordedLogs(), game.walletIdOf_g3120(ALICE)), 1 ether * 400 / price);
    }

    /// @notice And if somebody does, the next word opens them.
    function test_ALateLastDayCanStillBeFilled() public {
        uint256 id = _lateLastDay();
        _buy(BOB, 1, 2 ether);
        assertEq(_need(), 0);
        _mine(900);
        assertEq(mockVRF.lastRequestId(), id + 1, "a mid-day word");
        assertEq(_unopened(), 0, "opened");
        for (uint256 i; i < 2; ++i) {
            vm.warp(_nextReset(block.timestamp) + 1 minutes);
            assertFalse(game.livenessTriggered());
            _mine(900);
        }
        assertFalse(game.gameOver());
        assertGt(game.currentLvl(), 1, "the level turned");
    }

    /// @dev The last day's word comes after the next reset, and the day after is settled too. One 1 ETH order waits; the
    ///      level needs 2 ETH more.
    function _lateLastDay() private returns (uint256 id) {
        _eve(3 ether, 9, 1, 0);
        _openLastDay();
        _buy(ALICE, 1, 1 ether);
        id = mockVRF.lastRequestId();
        vm.warp(_nextReset(block.timestamp) + 1 minutes);
        _mine(900);
        assertFalse(game.gameOver());
        assertEq(mockVRF.lastRequestId(), id + 1, "the next day's request");
        id = mockVRF.lastRequestId();
        assertGt(game.rngWordForDay(40), 0, "and its word");
        assertEq(_need(), 2 ether);
        (uint256 open, uint256 sealed_) = _queues();
        assertEq(open, 1, "the order waits");
        assertEq(sealed_, 0);
    }

    /// @notice The ending asks for its word only once every order is a ticket.
    function test_TheEndingAsksForItsWordAfterTheTickets() public {
        _seed(200 ether);
        uint256 id = mockVRF.lastRequestId();
        uint256 price = game.mintPrice();
        for (uint256 i; i < 40; ++i) _buy(address(uint160(0x10000 + i)), 1, 0.5 ether);
        vm.warp(_nextReset(block.timestamp) + 1 minutes);
        assertTrue(game.livenessTriggered());
        vm.recordLogs();
        uint256 steps;
        for (uint256 i; i < 3000 && !game.gameOver(); ++i) {
            if (_unopened() != 0) { assertEq(mockVRF.lastRequestId(), id, "no word while orders wait"); ++steps; }
            (bool ok,) = address(game).call{gas: 2_500_000}(abi.encodeWithSignature("mineRun(uint32)", 0));
            if (mockVRF.lastRequestId() != id) _answer(); else assertTrue(ok);
        }
        assertTrue(game.gameOver());
        assertGt(steps, 2, "over several calls");
        assertGt(mockVRF.lastRequestId(), id, "the ending drew on its own word");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 total;
        for (uint256 i; i < logs.length; ++i) if (logs[i].topics[0] == TICKETS) total += _amount(logs[i]);
        assertEq(total, 40 * (0.5 ether * 400 / price), "every order, once");
    }

    /// @notice The step that turns the last order into tickets does nothing more: its gas limit covers only that.
    ///         The next step swaps and asks for the word, or latches the ending without one.
    function test_TheEndingStopsAfterTheLastOrder() public {
        uint256 s0 = vm.snapshotState();
        _stopsAfterTheLastOrder(1 minutes);
        vm.revertToState(s0);
        _stopsAfterTheLastOrder(200 days);
    }

    function _stopsAfterTheLastOrder(uint256 wait) private {
        _seed(200 ether);
        for (uint256 i; i < 5; ++i) _buy(address(uint160(0x10000 + i)), 1, 0.5 ether);
        vm.warp(_nextReset(block.timestamp) + wait);
        uint256 id = mockVRF.lastRequestId();
        for (uint256 i; i < 50 && _unopened() != 0; ++i) _endingStep();
        assertEq(_unopened(), 0, "all turned into tickets");
        assertFalse(_endingMovedOn(), "and nothing else in that step");
        assertEq(mockVRF.lastRequestId(), id);
        _endingStep();
        assertTrue(_endingMovedOn(), "the next step goes on");
        _mine(900);
        if (wait == 1 minutes) assertTrue(game.gameOver());
    }

    function _endingStep() private asHost { LastDayHost(payable(address(game))).endingStep(); }
    function _endingMovedOn() private asHost returns (bool) { return LastDayHost(payable(address(game))).endingMovedOn(); }

    // ---- Anything can fill the level ----

    function test_ATicketBuyFillsTheLevel() public {
        _seed(3 ether);
        _buy(ALICE, 1, 1 ether);
        uint256 price = game.mintPrice();
        uint256 tickets = 4 ether / price; // 90% of it goes to the level
        vm.deal(BOB, 100 ether);
        vm.prank(BOB);
        game.purchaseOrderFor{value: tickets * price}(0, tickets * 400, 0, bytes32(0), MintPaymentKind.DirectEth, false);
        assertEq(_need(), 0, "full");
        _mine(60);
        assertEq(_unopened(), 0, "opened");
    }

    // ---- sDGNRS buys first ----

    uint32 private constant SDGNRS = 2;

    /// @notice The request that opens the last day spends all sDGNRS has but 1 ETH of AFKing funding, before
    ///         anyone else can order.
    function test_SdgnrsPutsInAllButOneEth() public {
        _eve(200 ether, 9, 30 ether, 10 ether);
        int256 spare = _spare();
        uint256 pool = game.claimablePoolView();
        (uint256 amount, uint256 position) = _openLastDay();
        assertEq(position, 0, "first in line");
        assertGt(amount, 38.9 ether);
        assertEq(game.afkingFundingOf(address(sdgnrs)), 1 ether, "1 ETH stays");
        assertLt(game.claimableWinningsOf(address(sdgnrs)), 0.05 ether, "only rounding stays");
        assertApproxEqAbs(_need(), 200 ether - amount, 0.01 ether, "all of it counts for the level");
        assertApproxEqAbs(pool - game.claimablePoolView(), amount, 0.05 ether, "out of what it was owed");
        assertEq(_spare(), spare, "every wei once");

        uint256 entry = _orderAt(0);
        assertEq(uint32(entry), SDGNRS);
        assertEq(BoxOrderLib.boCount(entry), 39);
        assertEq(BoxOrderLib.boNominal(entry), amount);
        assertEq(BoxOrderLib.boBoostBps(entry), 1000, "the last-day 10%");
        assertGe(BoxOrderLib.boScore(entry), 75, "its own score");
        assertEq(entry >> 84, 1);

        _buy(ALICE, 1, 1 ether);
        assertEq(_orderAt(1) >> 84, 1);
        (uint256 open,) = _queues();
        assertEq(open, 2, "players queue up behind it");
    }

    /// @notice It stops at what the level needs, and AFKing funding goes first.
    function test_SdgnrsStopsWhenTheLevelIsFull() public {
        _eve(3 ether, 9, 30 ether, 10 ether);
        (uint256 amount,) = _openLastDay();
        assertEq(_need(), 0, "full");
        assertGt(amount, 2.9 ether);
        assertLt(amount, 3.05 ether);
        assertEq(game.afkingFundingOf(address(sdgnrs)), 10 ether - amount);
        assertGt(game.claimableWinningsOf(address(sdgnrs)), 29.9 ether, "claimable untouched");
        vm.recordLogs();
        _mine(600);
        vm.warp(_nextReset(block.timestamp) + 1 minutes);
        _mine(600);
        assertFalse(game.gameOver());
        assertEq(_countId(vm.getRecordedLogs(), BUY_ID, SDGNRS), 0, "no second order");
        assertEq(_unopened(), 0, "opened");
    }

    function test_SdgnrsGetsTicketsWhenTheGameEnds() public {
        _eve(200 ether, 9, 30 ether, 10 ether);
        uint256 price = game.mintPrice();
        (uint256 amount,) = _openLastDay();
        _mine(600);
        vm.warp(_nextReset(block.timestamp) + 1 minutes);
        vm.recordLogs();
        _mine(900);
        assertTrue(game.gameOver());
        assertEq(_scaled(vm.getRecordedLogs(), SDGNRS), amount * 400 / price);
    }

    function test_SdgnrsBuysOnlyOnTheLastDayAndOnlyWithMoney() public {
        uint256 s0 = vm.snapshotState();
        _eve(200 ether, 10, 30 ether, 10 ether); // day 39 isn't the last one
        (uint256 amount,) = _openLastDay();
        assertEq(amount, 0);
        assertEq(game.afkingFundingOf(address(sdgnrs)), 10 ether);
        vm.revertToState(s0);
        _eve(200 ether, 9, 1, 1 ether);
        (amount,) = _openLastDay();
        assertEq(amount, 0, "nothing to spend");
    }

    /// @notice A coordinator that refuses the request takes the order back with it; the next try places it once.
    function test_ARefusedRequestPlacesNoOrder() public {
        _eve(200 ether, 9, 30 ether, 10 ether);
        vm.warp(_nextReset(block.timestamp) + 1 minutes);
        vm.mockCallRevert(address(mockVRF), abi.encodeWithSelector(mockVRF.requestRandomWords.selector), "refused");
        for (uint256 i; i < 50; ++i) { try game.mineRun(0) {} catch { break; } }
        assertFalse(game.rngLocked(), "no request");
        assertEq(_unopened(), 0, "no order");
        assertEq(game.afkingFundingOf(address(sdgnrs)), 10 ether, "nothing spent");
        vm.clearMockedCalls();
        vm.recordLogs();
        _mineToDailyRequest();
        assertEq(_countId(vm.getRecordedLogs(), BUY_ID, SDGNRS), 1);
        assertEq(_unopened(), 1, "placed once");
        assertEq(game.afkingFundingOf(address(sdgnrs)), 1 ether);
    }

    /// @notice The day after a late last day opens with the level still short: no second order, though there is money again.
    function test_TheNextDayPlacesNoSecondOrder() public {
        _eve(200 ether, 9, 30 ether, 10 ether);
        (uint256 amount,) = _openLastDay();
        assertGt(amount, 0);
        uint256 id = mockVRF.lastRequestId();
        vm.deal(address(game), address(game).balance + 10 ether);
        _pay(10 ether);
        vm.recordLogs();
        vm.warp(_nextReset(block.timestamp) + 1 minutes);
        _mine(900);
        assertEq(mockVRF.lastRequestId(), id + 1, "the next day was opened");
        assertGt(_need(), 0);
        assertFalse(game.gameOver());
        assertEq(_countId(vm.getRecordedLogs(), BUY_ID, SDGNRS), 0, "no second order");
        assertGt(game.claimableWinningsOf(address(sdgnrs)), 10 ether, "the money is still there");
        assertEq(_unopened(), 1, "its order still waits");
    }

    /// @notice A burn handed in before that request is priced on everything, whether sDGNRS buys right after or not.
    function test_SdgnrsPaysEarlierBurnsInFull() public {
        uint256 s0 = vm.snapshotState();
        uint256 without = _reserveAfterBurn(10);
        vm.revertToState(s0);
        uint256 withBuy = _reserveAfterBurn(9);
        assertGt(withBuy, 1 ether);
        assertEq(withBuy, without);
    }

    function _reserveAfterBurn(uint24 start) private returns (uint256) {
        _eve(200 ether, start, 30 ether, 10 ether);
        uint256 tokens = sdgnrs.totalSupply() / 20;
        vm.prank(address(game));
        sdgnrs.transferFromPool_g106128(sDGNRS.Pool.Reward, CAROL, tokens);
        _buy(CAROL, 1, 0.01 ether);
        vm.prank(CAROL);
        sdgnrs.burn(tokens);
        (uint256 amount,) = _openLastDay();
        assertEq(amount != 0, start == 9);
        return game.redemptionReserve();
    }

    /// @dev What sDGNRS has, whatever the level needs: it never reverts the request and never overspends.
    /// forge-config: default.fuzz.runs = 24
    function testFuzz_SdgnrsNeverStopsTheDay(uint256 need, uint256 claimable, uint256 afking) public {
        need = bound(need, 1, 100_000 ether);
        claimable = bound(claimable, 1, 150_000 ether);
        afking = bound(afking, 0, 20 ether);
        _eve(need, 9, claimable, afking);
        int256 spare = _spare();
        (uint256 amount,) = _openLastDay();
        assertLe(amount, claimable + afking);
        assertLt(amount, need + 0.05 ether);
        assertEq(_spare(), spare, "every wei once");
        uint256 had = claimable - 1 + (afking > 1 ether ? afking - 1 ether : 0);
        if (had > need + 1 ether) assertEq(_need(), 0, "filled when it can");
        else if (had + 1 ether < need) assertGe(amount + 0.08 ether, had, "else everything");
    }

    function _eve(uint256 need, uint24 start, uint256 claimable, uint256 afking) private {
        _seed(need);
        _eveRaw(start, claimable, afking);
        uint256 packed = uint256(vm.load(address(coinflip), bytes32(uint256(4))));
        vm.store(address(coinflip), bytes32(uint256(4)), bytes32((packed & ~(uint256(0xffffff) << 176)) | (uint256(38) << 176)));
        vm.deal(address(game), address(game).balance + claimable + afking);
    }

    function _eveRaw(uint24 start, uint256 claimable, uint256 afking) private asHost {
        LastDayHost(payable(address(game))).eve(start, claimable, afking);
    }
    function _orderAt(uint256 position) private asHost returns (uint256) { return LastDayHost(payable(address(game))).orderAt(position); }
    function _turnBoxBuffers() private asHost { LastDayHost(payable(address(game))).turnBoxBuffers(); }
    function _pay(uint256 amount) private asHost { LastDayHost(payable(address(game))).paySdgnrs(amount); }

    /// @dev Mine to the request of day 39. What sDGNRS ordered in it, zero if nothing.
    function _openLastDay() private returns (uint256 amount, uint256 position) {
        vm.warp(_nextReset(block.timestamp) + 1 minutes);
        vm.recordLogs();
        _mineToDailyRequest();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != BUY_ID) continue;
            assertEq(uint256(logs[i].topics[1]), SDGNRS);
            assertEq(amount, 0, "one order");
            (position, amount) = abi.decode(logs[i].data, (uint32, uint256));
        }
    }

    function _countId(Vm.Log[] memory logs, bytes32 topic, uint256 id) private pure returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) if (logs[i].topics[0] == topic && uint256(logs[i].topics[1]) == id) ++n;
    }

    // ---- Every wei once ----

    /// @notice Whatever pays for it and however the level ends, a last-day order's ETH is in the books exactly once.
    /// forge-config: default.fuzz.runs = 24
    function testFuzz_LastDayEthIsCountedOnce(uint256 a, uint256 b, uint256 c, bool fills) public {
        a = bound(a, 10, 2_500) * 0.001 ether;
        b = bound(b, 10, 2_500) * 0.001 ether;
        c = bound(c, 10, 2_500) * 0.001 ether;
        _seed(8 ether);
        _buy(BOB, 1, 0.01 ether); // opens BOB's account
        int256 spare = _spare();
        _buy(ALICE, 1, a);
        assertEq(_spare(), spare, "paid in ETH");

        mockStETH.mint(ALICE, b + 1 ether);
        vm.startPrank(ALICE);
        mockStETH.approve(address(game), type(uint256).max);
        game.saveLevelWithSteth{value: b / 3}(0, BoxOrderLib.boCustom(b), bytes32(0));
        vm.stopPrank();
        int256 rounding = _spare() - spare;
        assertApproxEqAbs(_spare(), spare, 2, "paid in stETH, two wei of Lido rounding at most");

        uint32 bob = game.walletIdOf_g3120(BOB);
        vm.startPrank(BOB);
        game.depositAfkingFunding{value: c}(bob);
        assertEq(_spare(), spare + rounding);
        game.purchaseOrderFor(0, 0, BoxOrderLib.boCustom(c), bytes32(0), MintPaymentKind.DirectEth, false);
        vm.stopPrank();
        assertEq(_spare(), spare + rounding, "paid from the account");
        assertEq(_need(), 7.99 ether - a - b - c, "all of it counts for the level");

        if (fills) {
            _buy(CAROL, 1, _need() + 0.001 ether - (_need() % 0.001 ether));
            assertEq(_need(), 0);
            assertEq(_spare(), spare + rounding, "filled");
            _mine(60);
            assertEq(_unopened(), 0);
            assertGe(_spare(), spare + rounding, "opened");
        } else {
            vm.warp(_nextReset(block.timestamp) + 1 minutes);
            for (uint256 i; i < 50 && _unopened() != 0; ++i) game.mineRun{gas: 3_000_000}(0);
            assertEq(_unopened(), 0);
            assertEq(_spare(), spare + rounding, "turned into tickets");
            _mine(600);
            assertTrue(game.gameOver());
            assertGe(_spare(), 0, "covered");
        }
    }

    /// @dev What the Game holds beyond everything its books owe or hold in pools.
    function _spare() private returns (int256) {
        return int256(address(game).balance + mockStETH.balanceOf(address(game))) - int256(_waiting())
            - int256(game.nextPrizePoolView() + game.futurePrizePoolView() + game.currentPrizePoolView() + game.claimablePoolView());
    }

    // ---- Helpers ----

    function _nextReset(uint256 ts) private pure returns (uint256) {
        return ((ts - 82_620) / 1 days + 1) * 1 days + 82_620;
    }

    modifier asHost() {
        bytes memory original = address(game).code;
        vm.etch(address(game), hostCode);
        _;
        vm.etch(address(game), original);
    }

    function _seed(uint256 need) private {
        // A bigger need only takes a higher target: the pool starts at 10 ETH + 1 - need, never below zero.
        _seedRaw(need > 10 ether ? 10 ether : need);
        if (need > 10 ether) _raiseTarget(need);
        uint256 packed = uint256(vm.load(address(coinflip), bytes32(uint256(4))));
        vm.store(address(coinflip), bytes32(uint256(4)), bytes32((packed & ~(uint256(0xffffff) << 176)) | (uint256(39) << 176)));
        assertEq(_need(), need);
    }

    function _seedRaw(uint256 need) private asHost { LastDayHost(payable(address(game))).seed(need); }
    function _raiseTarget(uint256 need) private {
        bytes memory original = address(game).code;
        vm.etch(address(game), targetCode);
        LastDayTarget(payable(address(game))).raise(need);
        vm.etch(address(game), original);
    }
    function _queues() private asHost returns (uint256 open, uint256 sealed_) { return LastDayHost(payable(address(game))).unopened(); }
    function _unopened() private returns (uint256) { (uint256 open, uint256 sealed_) = _queues(); return open + sealed_; }
    function _waiting() private asHost returns (uint256) { return LastDayHost(payable(address(game))).waiting(); }
    function _need() private asHost returns (uint256) { return LastDayHost(payable(address(game))).need(); }

    function _buy(address who, uint256 boxes, uint256 size) private returns (uint256 used) {
        vm.deal(who, who.balance + boxes * size);
        vm.prank(who);
        uint256 g = gasleft();
        game.purchaseOrderFor{value: boxes * size}(0, 0, BoxOrderLib.boCustoms(boxes, size), bytes32(0), MintPaymentKind.DirectEth, false);
        used = g - gasleft();
    }

    /// @dev An ETH bet: on any other day it asks for a mid-day word at once.
    function _bet(address who, uint256 amount) private {
        vm.deal(who, who.balance + amount);
        vm.prank(who);
        game.betDegenerette{value: amount}(0, 0, uint128(amount / 25), 25, 3);
    }

    function _answer() private {
        uint256 id = mockVRF.lastRequestId();
        if (id == 0) return;
        (, , bool fulfilled) = mockVRF.pendingRequests(id);
        if (!fulfilled) mockVRF.fulfillRandomWords(id, uint256(keccak256(abi.encode(id))));
    }

    function _mine(uint256 most) private {
        for (uint256 i; i < most; ++i) {
            _answer();
            try game.mineRun(0) {} catch { break; }
        }
    }

    function _mineToDailyRequest() private {
        for (uint256 i; i < 1000 && !game.rngLocked(); ++i) { _answer(); game.mineRun(0); }
        assertTrue(game.rngLocked());
    }

    function _mineSmall(uint256 gasEach) private returns (uint256 calls) {
        for (; calls < 3000; ++calls) {
            _answer();
            (bool ok,) = address(game).call{gas: gasEach}(abi.encodeWithSignature("mineRun(uint32)", 0));
            if (!ok) break;
        }
    }

    function _amount(Vm.Log memory log) private pure returns (uint256 scaled) { (, scaled) = abi.decode(log.data, (uint24, uint32)); }

    function _count(Vm.Log[] memory logs, bytes32 topic) private pure returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) if (logs[i].topics[0] == topic) ++n;
    }

    function _scaled(Vm.Log[] memory logs, uint32 id) private pure returns (uint256 sum) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == TICKETS && uint256(logs[i].topics[1]) == id) sum += _amount(logs[i]);
        }
    }
}

contract LastDayTarget is DegenerusGame {
    function raise(uint256 need) external { _setLevelPrizePool(1, _getNextPrizePool() + need - 1); }
}
