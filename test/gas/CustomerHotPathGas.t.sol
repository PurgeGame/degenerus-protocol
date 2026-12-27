// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {CoinflipStorage} from "../helpers/CoinflipStorage.sol";
import {DeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";
import {CrapsBattle} from "../../contracts/CrapsBattle.sol";
import {RecyclingState} from "../helpers/RecyclingState.sol";
import {Vm} from "forge-std/Vm.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {CrapsBattleStorage} from "../../contracts/storage/CrapsBattleStorage.sol";
import {FLIP} from "../../contracts/FLIP.sol";
import {WalletSeed} from "../helpers/WalletSeed.sol";

contract CustomerHotPathSeeder is DegenerusGameStorage, WalletSeed {
    function seed(address player) external {
        level = 24;
        dailyIdx = _wallDay();
        purchaseStartDay = dailyIdx;
        dailyComplete = true;
        lastDailyRequestWallDay = _wallDay();
        lastDailyCompletedAt = uint48(block.timestamp);
        rngRequestTime = uint48(block.timestamp);
        lastPurchaseDay = false;
        jackpotPhaseFlag = false;
        degenesisClosed = 7;
        _setPrizePools(10 ether, 10 ether);
        balancesPacked[_seedWallet(player)] = uint256(10 ether) | (uint256(10 ether) << 128);
        claimablePool = 20 ether;
    }
}

/// @dev Customer calls against the Coinflip claim cache, future craps days and zero-amount FLIP burns.
contract CustomerHotPathGasTest is DeployProtocol {
    address private constant PLAYER = address(0xA11CE);
    uint32 private constant BOARD = 3 | (uint32(3) << 9) | (uint32(1) << 12);

    function setUp() public {
        _deployProtocol();
        vm.etch(address(crapsBattle), type(CrapsBattle).runtimeCode);
        vm.warp(block.timestamp + 20 days);
        bytes memory code = address(game).code;
        vm.etch(address(game), type(CustomerHotPathSeeder).runtimeCode);
        CustomerHotPathSeeder(address(game)).seed(PLAYER);
        vm.etch(address(game), code);
        _syncCoinflipFixtureDay(game.currentDayView_g542950());
        vm.deal(PLAYER, 1_000 ether);
        vm.deal(address(game), 1_000 ether);
        vm.prank(address(game)); coin.mintForGame_g152734(PLAYER, 10_000_000);
        uint24 day = uint24(game.currentDayView_g542950());
        vm.prank(address(game)); quests.rollDailyQuest(day, 123, false, false, false);
        RecyclingState.seedWriteBuffer(address(game), 1);
        _seedCrapsFixtureCursor(day);
    }

    function _claims(uint24 days_) private {
        uint24 start = 31;
        uint24 last = start + days_;
        bytes32 state = keccak256(abi.encode(game.walletIdOf_g3120(PLAYER), uint256(2)));
        vm.store(address(coinflip), state, bytes32((uint256(start) << 128)
            | (uint256(start) << 152)));
        vm.store(address(coinflip), bytes32(uint256(state) + 1), bytes32(uint256(5000)));
        uint256 global = uint256(vm.load(address(coinflip), bytes32(uint256(4))));
        vm.store(address(coinflip), bytes32(uint256(4)), bytes32((global & ~uint256(0xffffff)) | last));
        for (uint256 d = start + 1; d <= last; ++d) {
            bytes32 slot = keccak256(abi.encode(d >> 5, uint256(1)));
            uint256 word = uint256(vm.load(address(coinflip), slot));
            vm.store(address(coinflip), slot, bytes32(word | ((d % 3 == 0 ? uint256(1) : 100) << ((d & 31) * 8))));
            CoinflipStorage.set(address(coinflip), game.walletIdOf_g3120(PLAYER), uint24(d), 1000);
        }
        vm.warp((uint256(last - 1) + ContractAddresses.DEPLOY_DAY_BOUNDARY) * 1 days + 82_621);
    }

    function test_ClaimCachePreservesUnresolvedAndFutureLanes() public {
        _claims(3); // Resolved prefix: days 32..34, all in one stake word.
        bytes32 resultSlot = keccak256(abi.encode(uint256(1), uint256(1)));
        uint256 results = uint256(vm.load(address(coinflip), resultSlot));
        vm.store(address(coinflip), resultSlot, bytes32(results & ~(uint256(255) << 8))); // gap day 33
        uint32 id = game.walletIdOf_g3120(PLAYER);
        bytes32 stakeSlot = CoinflipStorage.ringSlot(id, uint24(32) / 7);
        bytes32 futureSlot = CoinflipStorage.ringSlot(id, 35 / 7);
        uint256 stakes = uint256(vm.load(address(coinflip), stakeSlot));
        CoinflipStorage.set(address(coinflip), id, 35, 777);
        uint256 future = uint256(vm.load(address(coinflip), futureSlot));
        vm.startStateDiffRecording();
        vm.prank(PLAYER); coinflip.claimCoinflips(0, type(uint256).max);
        Vm.AccountAccess[] memory calls = vm.stopAndReturnStateDiff();
        uint256 writes;
        for (uint256 i; i < calls.length; ++i) for (uint256 j; j < calls[i].storageAccesses.length; ++j) {
            Vm.StorageAccess memory a = calls[i].storageAccesses[j];
            if (a.account == address(coinflip) && (a.slot == stakeSlot || a.slot == futureSlot) && a.isWrite) ++writes;
        }
        assertEq(writes, 0, "claims retain all stake pages");
        assertEq(uint256(vm.load(address(coinflip), stakeSlot)), stakes);
        assertEq(uint256(vm.load(address(coinflip), futureSlot)), future);
        assertEq(CoinflipStorage.read(address(coinflip), id, 35), 777);
        uint256 balance = coin.balanceOf(PLAYER);
        vm.prank(PLAYER); coinflip.claimCoinflips(0, type(uint256).max);
        assertEq(coin.balanceOf(PLAYER), balance, "no replay payout");
    }

    function test_FutureWordRejectsWholeRunAndRollsBackFunding() public {
        uint24 day = uint24(game.currentDayView_g542950()) + 1;
        RecyclingState.seedDailyWord(address(game), day + 1, 12345);
        uint256 balance = coin.balanceOf(PLAYER);
        vm.expectRevert(CrapsBattleStorage.DayNotReservable.selector);
        vm.prank(PLAYER); crapsBattle.buyFutureCrapsDays(0, day, 3, false, BOARD);
        assertEq(coin.balanceOf(PLAYER), balance);
        // The first day's seat also rolled back and can still be bought alone.
        vm.prank(PLAYER); crapsBattle.buyFutureCrapsDays(0, day, 1, false, BOARD);
    }

    function test_ZeroBurnKeepsEventsAndRejectsZeroAddressWithoutStorageWrites() public {
        vm.recordLogs(); vm.record();
        vm.prank(address(game)); coin.burnCoin_g27673(PLAYER, 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (bytes32[] memory reads, bytes32[] memory writes) = vm.accesses(address(coin));
        assertEq(reads.length, 0); assertEq(writes.length, 0);
        assertEq(logs.length, 1);
        assertEq(logs[0].topics[0], keccak256("Transfer(address,address,uint256)"));
        assertEq(abi.decode(logs[0].data, (uint256)), 0);
        vm.recordLogs(); vm.record();
        vm.prank(address(game)); coin.burnCoin_g27673(ContractAddresses.VAULT, 0);
        logs = vm.getRecordedLogs();
        (reads, writes) = vm.accesses(address(coin));
        assertEq(reads.length, 0); assertEq(writes.length, 0);
        assertEq(logs.length, 1);
        assertEq(logs[0].topics[0], keccak256("VaultAllowanceSpent(address,uint256)"));
        vm.expectRevert(FLIP.ZeroAddress.selector);
        vm.prank(address(game)); coin.burnCoin_g27673(address(0), 0);
    }
}
