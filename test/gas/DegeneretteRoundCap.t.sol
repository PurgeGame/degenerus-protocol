// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {RecyclingState} from "../helpers/RecyclingState.sol";
import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {DegeneretteReference as Ref} from "../helpers/DegeneretteReference.sol";
import {DegeneretteQueue as DQ} from "../helpers/DegeneretteQueue.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @title DegeneretteRoundCap -- what one word's placed bets can take from the future pool.
contract DegeneretteRoundCap is DeployProtocol {
    uint48 private constant IDX = 1;
    uint8 private constant SYMBOL = 9;
    address private bettor;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        bettor = makeAddr("roundCapBettor");
        vm.deal(bettor, 1_000_000 ether);
        vm.deal(address(game), 1_000_000 ether);
        RecyclingState.seedWriteBuffer(address(game), IDX);
        _setFuture(1_000_000 ether);
    }

    function _future() private view returns (uint256) {
        return uint256(vm.load(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED))) >> 128;
    }

    function _setFuture(uint256 v) private {
        uint256 p = uint256(vm.load(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED)));
        vm.store(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED), bytes32((p & type(uint128).max) | (v << 128)));
    }

    function _scoringWord(uint8 lo, uint8 hi) private pure returns (uint256 word) {
        for (uint256 k;; ++k) {
            word = uint256(keccak256(abi.encodePacked("round_cap", k)));
            (uint8 s,) = Ref.score(Ref.player(word, SYMBOL, 0), Ref.house(word, 0));
            if (s >= lo && s <= hi) return word;
        }
    }

    /// Every bet's result and every capped win of the last round, in order.
    bytes32 private outcome;

    function _round(uint256 bets, uint256 stake, uint256 pool, uint8 lo, uint8 hi, uint256 gasEach, uint256 topUp)
        private
        returns (uint256 taken, uint256 runs)
    {
        for (uint256 i; i < bets; ++i) {
            vm.prank(bettor);
            game.betDegenerette{value: stake}(0, 0, uint128(stake), 1, SYMBOL);
        }
        _setFuture(pool);
        (taken, runs) = _pay(bets, _scoringWord(lo, hi), gasEach, topUp);
        emit log_named_uint("future pool taken, bps of the opening pool", (taken * 10_000) / pool);
    }

    function _pay(uint256 bets, uint256 word, uint256 gasEach, uint256 topUp)
        private
        returns (uint256 taken, uint256 runs)
    {
        RecyclingState.seedWord(address(game), IDX, bytes32(word));
        uint256 slot0 = uint256(vm.load(address(game), bytes32(0)));
        slot0 = (slot0 & ~(uint256(0xFFFFFF) << 24)) | (uint256(game.currentDayView_g542950()) << 24) | (uint256(1) << 192);
        vm.store(address(game), bytes32(0), bytes32(slot0));
        uint256 resolved;
        uint256 paying;
        outcome = 0;
        // Zero asks for the smallest allowance that settles a bet.
        if (gasEach == 0) gasEach = DQ.oneBetAllowance(vm, address(game), address(this));
        // The smallest calls settle one bet each.
        while (resolved < bets && runs < 2 * bets + 200) {
            uint256 before = _future();
            vm.recordLogs();
            game.mineRun{gas: gasEach}(0);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 i; i < logs.length; ++i) {
                bytes32 sig = logs[i].topics[0];
                if (sig == DQ.RESOLVED_SIG) ++resolved;
                else if (sig != keccak256("PayoutCapped(uint32,uint256,uint256)")) continue;
                outcome = keccak256(abi.encode(outcome, logs[i].topics, logs[i].data));
            }
            if (before > _future()) {
                taken += before - _future();
                ++paying;
            }
            ++runs;
            // The first ETH win opens the round's allowance from the pool of that moment; a small call
            // before it may settle no bet, so money arrives only once the round is paying.
            if (topUp != 0 && paying != 0) _setFuture(_future() + topUp);
        }
        assertEq(resolved, bets, "every bet resolved");
        emit log_named_uint("payout runs", runs);
        emit log_named_uint("of them taking ETH", paying);
    }

    /// 30 bets on one symbol share a winning card.
    function test_OneRun() public {
        (uint256 taken,) = _round(30, 1_000 ether, 10_000 ether, 4, 6, 90_000_000, 0);
        assertLe(taken, 2_000 ether, "one round takes at most a fifth");
        assertGt(taken, 1_990 ether, "and uses its allowance");
    }

    function test_ManySmallRuns() public {
        (uint256 taken, uint256 runs) = _round(30, 1_000 ether, 10_000 ether, 4, 6, 2_600_000, 0);
        assertGt(runs, 1, "split over several runs");
        assertLe(taken, 2_000 ether, "splitting the round changes nothing");
    }

    /// A round that uses up its allowance over many transactions, against the same round paid in
    /// one: every bet gets exactly the same.
    function test_AllowanceUsedUpOverManyRuns() public {
        uint256 snap = vm.snapshotState();
        (uint256 whole,) = _round(260, 3 ether, 10_000 ether, 4, 4, 90_000_000, 0);
        bytes32 wholeOutcome = outcome;
        vm.revertToState(snap);
        (uint256 split, uint256 runs) = _round(260, 3 ether, 10_000 ether, 4, 4, 0, 0);
        assertLe(whole, 2_000 ether, "the round stays within its cap");
        assertGt(whole, 1_999 ether, "and reaches it");
        assertGe(runs, 8, "many transactions");
        assertEq(split, whole, "the same ETH");
        assertEq(outcome, wholeOutcome, "the same result for every bet");
    }

    /// Whoever pays the round out picks the gas, so the split. It must not change any result,
    /// also with stakes that are not whole units of the allowance count.
    function testFuzz_SplitChangesNothing(uint256 gasEach, uint256 stake) public {
        stake = bound(stake, 5 ether / 1 gwei, 40 ether / 1 gwei) * 1 gwei;
        uint256 snap = vm.snapshotState();
        (uint256 whole,) = _round(80, stake, 10_000 ether, 4, 6, 90_000_000, 0);
        bytes32 wholeOutcome = outcome;
        vm.revertToState(snap);
        gasEach = bound(gasEach, 2_600_000, 4_000_000);
        (uint256 split,) = _round(80, stake, 10_000 ether, 4, 6, gasEach, 0);
        assertEq(split, whole, "the same ETH");
        assertEq(outcome, wholeOutcome, "the same result for every bet");
    }

    /// Money arriving between payout transactions changes nothing either, even for wins at the cap.
    function test_PoolGrowsBetweenRuns() public {
        uint256 snap = vm.snapshotState();
        (uint256 plain,) = _round(260, 8 ether, 10_000 ether, 4, 6, 2_600_000, 0);
        bytes32 plainOutcome = outcome;
        vm.revertToState(snap);
        (uint256 taken, uint256 runs) = _round(260, 8 ether, 10_000 ether, 4, 6, 2_600_000, 500 ether);
        assertGt(runs, 1, "split over several runs");
        assertEq(taken, plain, "the same ETH");
        assertEq(outcome, plainOutcome, "the same result for every bet");
    }

    /// Ordinary stakes never reach the round cap.
    function test_OrdinaryRoundUnchanged() public {
        (uint256 taken,) = _round(30, 0.05 ether, 10_000 ether, 4, 4, 90_000_000, 0);
        emit log_named_uint("ordinary round took wei", taken);
        assertGt(taken, 0);
        assertLt(taken, 30 ether);
    }

    function test_BetGas() public {
        uint256[3] memory g;
        for (uint256 i; i < 3; ++i) {
            DQ.coolResolveAccounts(vm);
            vm.prank(bettor);
            uint256 a = gasleft();
            game.betDegenerette{value: 0.05 ether}(0, 0, 0.05 ether, 1, SYMBOL);
            g[i] = a - gasleft();
        }
        emit log_named_uint("BET_GAS first", g[0]);
        emit log_named_uint("BET_GAS second", g[1]);
        emit log_named_uint("BET_GAS third", g[2]);
    }

    function _storedLeft() private view returns (uint256) {
        return (uint256(vm.load(address(game), bytes32(GameSlots.DEGENERETTE_ROUND_LEFT)))
            >> (GameSlots.DEGENERETTE_ROUND_LEFT_OFFSET * 8)) & type(uint32).max;
    }

    /// The first ETH win opens the allowance from the pool of that moment, also when the pool has
    /// shrunk since the bets were placed (an x00 level pays out before the bets do).
    function test_AllowanceFollowsAShrunkPool() public {
        (uint256 taken,) = _round(30, 1_000 ether, 2_500 ether, 4, 6, 90_000_000, 0);
        assertLe(taken, 500 ether, "at most a fifth of what was left");
        assertGt(taken, 499 ether, "and close to it");
    }

    /// Odd wei are charged as a whole unit each: the round stops at or just under its fifth.
    function test_OddWeiAndTinyPools() public {
        uint256 snap = vm.snapshotState();
        (uint256 taken,) = _round(40, 0.005 ether + 1 gwei, 0.3 ether, 4, 4, 90_000_000, 0);
        assertLe(taken, 0.06 ether, "never above a fifth");
        assertGt(taken, 0.04 ether, "and close to it");
        vm.revertToState(snap);
        (taken,) = _round(3, 0.005 ether, 0.004 ether, 4, 4, 90_000_000, 0);
        assertEq(taken, 0, "a pool under 0.005 ETH pays lootboxes only");
    }

    /// Several spins, both currencies and several symbols and wallets draw on one allowance.
    function testFuzz_MixedRound(uint256 seed, uint256 gasEach) public {
        address other = makeAddr("roundCapOther");
        vm.deal(other, 100_000 ether);
        vm.prank(address(game));
        coin.mintForGame_g152734(other, 100_000_000 ether);
        vm.prank(address(game));
        coin.mintForGame_g152734(bettor, 100_000_000 ether);
        uint256 bets = 24;
        for (uint256 i; i < bets; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            vm.prank(r & 1 == 0 ? bettor : other);
            if (r % 5 == 0) game.betDegenerette(0, 1, 1_000, uint8(1 + (r >> 8) % 15), uint8((r >> 16) % 24));
            else {
                uint128 stake = uint128((1 ether / 1 gwei + (r >> 24) % (60 ether / 1 gwei)) * 1 gwei);
                uint8 spins = uint8(1 + (r >> 8) % 25);
                game.betDegenerette{value: uint256(stake) * spins}(0, 0, stake, spins, uint8((r >> 16) % 24));
            }
        }
        _setFuture(3_000 ether);
        bytes32 word = keccak256(abi.encode("mixed", seed));
        uint256 snap = vm.snapshotState();
        uint256 whole = _settle(bets, uint256(word), 200_000_000);
        bytes32 wholeOutcome = outcome;
        assertLe(whole, 600 ether, "one allowance for all of them");
        vm.revertToState(snap);
        uint256 split = _settle(bets, uint256(word), bound(gasEach, 3_500_000, 9_000_000));
        assertEq(split, whole, "the same ETH");
        assertEq(outcome, wholeOutcome, "the same result for every bet");
    }

    function _settle(uint256 bets, uint256 word, uint256 gasEach) private returns (uint256 taken) {
        (taken,) = _pay(bets, word, gasEach, 0);
    }

    /// The seal that starts a round closes the last one's allowance.
    function test_SealClearsTheAllowance() public {
        mockVRF.fundSubscription(1, 1_000 ether);
        _mineToIdle();
        vm.prank(bettor);
        game.betDegenerette{value: 5 ether}(0, 0, 5 ether, 1, SYMBOL);
        bytes32 slot = bytes32(GameSlots.DEGENERETTE_ROUND_LEFT);
        vm.store(address(game), slot, vm.load(address(game), slot)
            | bytes32(uint256(type(uint32).max) << (GameSlots.DEGENERETTE_ROUND_LEFT_OFFSET * 8)));
        uint256 prior = mockVRF.lastRequestId();
        vm.fee(1 gwei);
        game.mineRun(0);
        assertGt(mockVRF.lastRequestId(), prior, "the round was sealed");
        assertEq(_storedLeft(), 0, "no allowance until the first win");
    }
}
