// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {DegenerusGameAdvanceModule} from "../../contracts/modules/DegenerusGameAdvanceModule.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {WalletSeed} from "../helpers/WalletSeed.sol";
import {GameSlots, GameSlotKeys} from "../helpers/GameSlots.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {MintPaymentKind, IDegenerusGame} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {TwinLogMask} from "../helpers/RngSweepTwin.sol";

/// @title FreezeHarness -- Exposes freeze-related internal helpers for testing.
contract FreezeHarness is DegenerusGameAdvanceModule, WalletSeed {
    // --- Freeze / Unfreeze ---
    function exposed_swapAndFreeze(uint24 /* purchaseLevel */) external {
        _swapTicketSlot();
        _freezePool();
    }

    function exposed_unfreezePool() external {
        _unfreezePool();
    }

    // --- Prize Pool helpers ---
    function exposed_getPrizePools() external view returns (uint128 next, uint128 future) {
        return _getPrizePools();
    }

    function exposed_setPrizePools(uint128 next, uint128 future) external {
        _setPrizePools(next, future);
    }

    function exposed_getPendingPools() external view returns (uint128 next, uint128 future) {
        return _getPendingPools();
    }

    function exposed_setPendingPools(uint128 next, uint128 future) external {
        _setPendingPools(next, future);
    }

    function rawPendingPools() external view returns (uint256) {
        return prizePoolPendingPacked;
    }

    function setRawPendingPools(uint256 raw) external {
        prizePoolPendingPacked = raw;
    }

    function addPrizeContribution(uint128 next, uint128 future) external {
        _addPrizeContribution(next, future);
    }

    function sentinel() external pure returns (uint256) {
        return POOL_PENDING_SENTINEL;
    }

    // --- Direct field access ---
    function getFrozen() external view returns (bool) {
        return prizePoolFrozen;
    }

    function setFrozen(bool val) external {
        prizePoolFrozen = val;
    }

    // --- Ticket queue helper (needed for swapAndFreeze which calls _swapTicketSlot) ---
    function pushToTicketQueue(uint24 key, address addr) external {
        _tqAppend(key, _seedWallet(addr));
    }
}

/// @title FreezeLifecycleTest -- Unit tests for the prize-pool freeze lifecycle
contract FreezeLifecycleTest is Test {
    FreezeHarness harness;
    uint256 internal constant SENTINEL = uint256(1) << 255;
    uint256 internal constant FUTURE_MAX = type(uint128).max >> 1;
    bytes32 internal constant PENDING_SLOT = bytes32(GameSlots.PRIZE_POOL_PENDING_PACKED);

    function setUp() public {
        // The freeze push calls the parimutuel at its fixed address; this harness deploys
        // no protocol, so give that address one STOP byte — the typed void call needs code
        // to pass the extcodesize check and returns success without any market logic.
        vm.etch(ContractAddresses.PARIMUTUEL, hex"00");
        harness = new FreezeHarness();
    }

    /// @dev The steady state every unfreeze leaves: the buffer holds only the sentinel.
    function _settle() internal {
        harness.setFrozen(true);
        harness.exposed_unfreezePool();
        assertEq(harness.rawPendingPools(), SENTINEL, "unfreeze leaves only the sentinel");
    }

    function testSentinelConstantIsTopBit() public view {
        assertEq(harness.sentinel(), SENTINEL);
    }

    function testPendingSlotPin() public {
        harness.setRawPendingPools(0xabc);
        assertEq(uint256(vm.load(address(harness), PENDING_SLOT)), 0xabc, "prizePoolPendingPacked is slot 8");
    }

    // =====================================================================
    // _freezePool touches neither the live pools nor the buffer
    // =====================================================================

    function testSwapAndFreezeSetsFrozenFlag() public {
        assertFalse(harness.getFrozen(), "should start unfrozen");

        harness.exposed_swapAndFreeze(0);

        assertTrue(harness.getFrozen(), "prizePoolFrozen should be true after swapAndFreeze");
    }

    /// @dev No seed: the freeze leaves the live pools and the (empty) buffer exactly as they were.
    function testFreezeLeavesPoolsAndBufferUntouched() public {
        harness.exposed_setPrizePools(10_000, 20_000);
        _settle();

        harness.exposed_swapAndFreeze(0);

        (uint128 next, uint128 future) = harness.exposed_getPrizePools();
        assertEq(next, 10_000, "live next untouched by the freeze");
        assertEq(future, 20_000, "live future untouched by the freeze: no seed");
        assertEq(harness.rawPendingPools(), SENTINEL, "freeze writes nothing to pending");
        (uint128 pNext, uint128 pFuture) = harness.exposed_getPendingPools();
        assertEq(pNext, 0);
        assertEq(pFuture, 0);
    }

    // =====================================================================
    // (critical) Accumulators preserved when already frozen
    // =====================================================================

    function testSwapAndFreezePreservesAccumulatorsWhenAlreadyFrozen() public {
        harness.exposed_swapAndFreeze(0);
        assertTrue(harness.getFrozen());

        harness.exposed_setPendingPools(300, 600);

        harness.exposed_swapAndFreeze(0);

        assertTrue(harness.getFrozen(), "should remain frozen");
        (uint128 pNext, uint128 pFuture) = harness.exposed_getPendingPools();
        assertEq(pNext, 300, "pending next must be preserved on re-freeze");
        assertEq(pFuture, 600, "pending future must be preserved on re-freeze");
    }

    // =====================================================================
    // _unfreezePool folds pending into live, leaves the sentinel, clears the flag
    // =====================================================================

    function testUnfreezeMergesPendingIntoLive() public {
        harness.exposed_setPrizePools(1000, 2000);
        harness.exposed_setPendingPools(150, 250);
        harness.setFrozen(true);

        harness.exposed_unfreezePool();

        (uint128 next, uint128 future) = harness.exposed_getPrizePools();
        assertEq(next, 1150, "live next should include pending");
        assertEq(future, 2250, "live future should include pending, sentinel excluded");

        (uint128 pNext, uint128 pFuture) = harness.exposed_getPendingPools();
        assertEq(pNext, 0, "pending next empty after unfreeze");
        assertEq(pFuture, 0, "pending future empty after unfreeze");
        assertEq(harness.rawPendingPools(), SENTINEL, "only the sentinel remains");

        assertFalse(harness.getFrozen(), "prizePoolFrozen should be false after unfreeze");
    }

    /// @dev A freeze that took no credit folds nothing and leaves both slots as they were.
    function testUnfreezeQuietFreezeLeavesSlots() public {
        harness.exposed_setPrizePools(1000, 2000);
        _settle();
        harness.exposed_swapAndFreeze(0);

        harness.exposed_unfreezePool();

        (uint128 next, uint128 future) = harness.exposed_getPrizePools();
        assertEq(next, 1000);
        assertEq(future, 2000);
        assertEq(harness.rawPendingPools(), SENTINEL);
        assertFalse(harness.getFrozen());
    }

    /// @dev A never-written slot (zero) still folds cleanly and comes out holding the sentinel.
    function testUnfreezeFromZeroWritesSentinel() public {
        harness.exposed_setPrizePools(1000, 2000);
        assertEq(harness.rawPendingPools(), 0);
        harness.setFrozen(true);

        harness.exposed_unfreezePool();

        (uint128 next, uint128 future) = harness.exposed_getPrizePools();
        assertEq(next, 1000);
        assertEq(future, 2000);
        assertEq(harness.rawPendingPools(), SENTINEL);
    }

    function testUnfreezeNoopWhenNotFrozen() public {
        harness.exposed_setPrizePools(1000, 2000);
        _settle();

        harness.exposed_unfreezePool();

        (uint128 next, uint128 future) = harness.exposed_getPrizePools();
        assertEq(next, 1000, "live next should be unchanged");
        assertEq(future, 2000, "live future should be unchanged");
        assertEq(harness.rawPendingPools(), SENTINEL);
    }

    // =====================================================================
    // Sentinel: set on every write, masked on every read
    // =====================================================================

    function testSetterOrsSentinelAndGetterMasksIt(uint128 next, uint128 future) public {
        future = uint128(bound(future, 0, FUTURE_MAX));
        harness.exposed_setPendingPools(next, future);

        uint256 raw = harness.rawPendingPools();
        assertEq(raw & SENTINEL, SENTINEL, "setter ORs the sentinel in");
        assertEq(raw, SENTINEL | (uint256(future) << 128) | next);
        (uint128 pNext, uint128 pFuture) = harness.exposed_getPendingPools();
        assertEq(pNext, next, "next half read exactly");
        assertEq(pFuture, future, "future half read without the sentinel");
    }

    function testContributionKeepsSentinel(uint128 a, uint128 b, uint128 c, uint128 d) public {
        a = uint128(bound(a, 0, 1e30));
        b = uint128(bound(b, 0, 1e30));
        c = uint128(bound(c, 0, 1e30));
        d = uint128(bound(d, 0, 1e30));
        _settle();
        harness.setFrozen(true);

        harness.addPrizeContribution(a, b);
        harness.addPrizeContribution(c, d);

        uint256 raw = harness.rawPendingPools();
        assertEq(raw & SENTINEL, SENTINEL, "read-add-write keeps the sentinel");
        (uint128 pNext, uint128 pFuture) = harness.exposed_getPendingPools();
        assertEq(pNext, uint256(a) + c);
        assertEq(pFuture, uint256(b) + d);
    }

    /// @dev The future half saturates below the sentinel and never carries into it.
    function testContributionFutureSaturatesBelowSentinel() public {
        harness.exposed_setPendingPools(7, uint128(FUTURE_MAX - 5));
        harness.setFrozen(true);

        harness.addPrizeContribution(1, 100);

        uint256 raw = harness.rawPendingPools();
        assertEq(raw & SENTINEL, SENTINEL, "sentinel intact at the ceiling");
        (uint128 pNext, uint128 pFuture) = harness.exposed_getPendingPools();
        assertEq(pNext, 8, "next half unaffected by the future clamp");
        assertEq(pFuture, FUTURE_MAX, "future clamps at 2^127 - 1");
    }

    /// @dev The fold adds the masked future half: the sentinel never reaches the live pools.
    function testFoldExcludesSentinel(uint128 liveNext, uint128 liveFuture, uint128 pNext, uint128 pFuture) public {
        liveNext = uint128(bound(liveNext, 0, 1e30));
        liveFuture = uint128(bound(liveFuture, 0, 1e30));
        pNext = uint128(bound(pNext, 0, 1e30));
        pFuture = uint128(bound(pFuture, 0, 1e30));
        harness.exposed_setPrizePools(liveNext, liveFuture);
        _settle();
        harness.exposed_swapAndFreeze(0);
        harness.addPrizeContribution(pNext, pFuture);

        harness.exposed_unfreezePool();

        (uint128 next, uint128 future) = harness.exposed_getPrizePools();
        assertEq(next, uint256(liveNext) + pNext);
        assertEq(future, uint256(liveFuture) + pFuture);
        assertEq(harness.rawPendingPools(), SENTINEL);
    }

    /// @dev After an unfreeze, the next freeze's first credit rewrites a nonzero slot: the
    ///      SSTORE is nonzero-to-nonzero, never a fresh zero-to-nonzero write.
    function testFirstFreezeCreditWritesNonzeroSlot() public {
        _settle();
        harness.exposed_swapAndFreeze(0);

        vm.startStateDiffRecording();
        harness.addPrizeContribution(100, 200);
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        uint256 writes;
        for (uint256 i; i < accesses.length; ++i) {
            Vm.StorageAccess[] memory s = accesses[i].storageAccesses;
            for (uint256 j; j < s.length; ++j) {
                if (s[j].account != address(harness) || s[j].slot != PENDING_SLOT || !s[j].isWrite) continue;
                ++writes;
                assertEq(uint256(s[j].previousValue), SENTINEL, "the write lands on the sentinel-only slot");
                assertEq(uint256(s[j].newValue), SENTINEL | (uint256(200) << 128) | 100);
            }
        }
        assertEq(writes, 1, "one pending write");
    }

    // =====================================================================
    // Freeze branch routing tests
    // =====================================================================

    function testFrozenPurchaseBranchRoutesPendingOnTheHarness() public {
        harness.exposed_setPrizePools(5000, 10000);
        _settle();
        harness.setFrozen(true);

        harness.addPrizeContribution(100, 200);

        (uint128 pNext, uint128 pFuture) = harness.exposed_getPendingPools();
        assertEq(pNext, 100, "pending next should have purchase share");
        assertEq(pFuture, 200, "pending future should have purchase share");

        (uint128 next, uint128 future) = harness.exposed_getPrizePools();
        assertEq(next, 5000, "live next must be unchanged during freeze");
        assertEq(future, 10000, "live future must be unchanged during freeze");
    }

    function testUnfrozenPurchaseBranchRoutesLive() public {
        harness.exposed_setPrizePools(5000, 10000);
        _settle();

        harness.addPrizeContribution(100, 200);

        (uint128 next, uint128 future) = harness.exposed_getPrizePools();
        assertEq(next, 5100, "live next should have purchase share");
        assertEq(future, 10200, "live future should have purchase share");
        assertEq(harness.rawPendingPools(), SENTINEL, "unfrozen credit leaves the buffer empty");
    }

    function testPendingNeverCountedTwiceAcrossFreezeCycles() public {
        harness.exposed_setPrizePools(10000, 20000);
        for (uint128 cycle = 1; cycle <= 5; ++cycle) {
            (uint128 beforeNext, uint128 beforeFuture) = harness.exposed_getPrizePools();
            harness.exposed_swapAndFreeze(0);
            (uint128 pendingNext, uint128 pendingFuture) = harness.exposed_getPendingPools();
            assertEq(pendingNext, 0, "each freeze opens on an empty buffer");
            assertEq(pendingFuture, 0, "each freeze opens on an empty buffer");
            harness.addPrizeContribution(cycle * 100, cycle * 200);
            harness.exposed_unfreezePool();
            assertEq(harness.rawPendingPools(), SENTINEL, "unfreeze empties the buffer");
            harness.exposed_unfreezePool();
            harness.addPrizeContribution(10, 20);
            assertEq(harness.rawPendingPools(), SENTINEL, "unfrozen contributions leave it alone");
            (uint128 next, uint128 future) = harness.exposed_getPrizePools();
            assertEq(next, beforeNext + cycle * 100 + 10);
            assertEq(future, beforeFuture + cycle * 200 + 20);
        }
    }

    // =====================================================================
    // Multi-day accumulator persistence (5 jackpot days)
    // =====================================================================

    /// @dev Simulate 5 jackpot days: freeze persists, accumulators grow, unfreeze merges all.
    function testMultiDayAccumulatorPersistence() public {
        harness.exposed_setPrizePools(10000, 20000);

        harness.exposed_swapAndFreeze(0);
        assertTrue(harness.getFrozen());

        uint128 totalNextAdded;
        uint128 totalFutureAdded;

        for (uint256 day = 1; day <= 5; day++) {
            uint128 dayNextShare = uint128(100 * day);
            uint128 dayFutureShare = uint128(200 * day);

            (uint128 pNext, uint128 pFuture) = harness.exposed_getPendingPools();
            harness.exposed_setPendingPools(pNext + dayNextShare, pFuture + dayFutureShare);

            totalNextAdded += dayNextShare;
            totalFutureAdded += dayFutureShare;

            (pNext, pFuture) = harness.exposed_getPendingPools();
            assertEq(pNext, totalNextAdded, "pending next should grow monotonically");
            assertEq(pFuture, totalFutureAdded, "pending future should grow monotonically");

            (uint128 next, uint128 future) = harness.exposed_getPrizePools();
            assertEq(next, 10000, "live next must remain constant during jackpot phase");
            assertEq(future, 20000, "live future must remain constant during jackpot phase");

            if (day < 5) {
                harness.exposed_swapAndFreeze(0);
                assertTrue(harness.getFrozen(), "must remain frozen between jackpot days");

                (pNext, pFuture) = harness.exposed_getPendingPools();
                assertEq(pNext, totalNextAdded, "pending next must survive re-freeze");
                assertEq(pFuture, totalFutureAdded, "pending future must survive re-freeze");
            }
        }

        assertEq(totalNextAdded, 1500, "sanity: total next");
        assertEq(totalFutureAdded, 3000, "sanity: total future");

        harness.exposed_unfreezePool();

        assertFalse(harness.getFrozen(), "should be unfrozen after jackpot phase");

        (uint128 finalNext, uint128 finalFuture) = harness.exposed_getPrizePools();
        assertEq(finalNext, 10000 + 1500, "live next should absorb all 5 days of pending");
        assertEq(finalFuture, 20000 + 3000, "live future should absorb all 5 days of pending");

        (uint128 pn, uint128 pf) = harness.exposed_getPendingPools();
        assertEq(pn, 0, "pending next should be zero after unfreeze");
        assertEq(pf, 0, "pending future should be zero after unfreeze");
        assertEq(harness.rawPendingPools(), SENTINEL);
    }

    // =====================================================================
    // Round-trip lifecycle test
    // =====================================================================

    function testFreezeUnfreezeRoundTrip() public {
        harness.exposed_setPrizePools(7777, 8888);

        harness.exposed_swapAndFreeze(0);
        assertTrue(harness.getFrozen());

        (uint128 pNext, uint128 pFuture) = harness.exposed_getPendingPools();
        assertEq(pNext, 0);
        assertEq(pFuture, 0, "the freeze seeds nothing");

        (uint128 next, uint128 future) = harness.exposed_getPrizePools();
        assertEq(next, 7777, "live next unchanged during freeze");
        assertEq(future, 8888, "live future unchanged during freeze");

        harness.exposed_setPendingPools(333, 444);

        harness.exposed_unfreezePool();

        (next, future) = harness.exposed_getPrizePools();
        assertEq(next, 7777 + 333, "live next = original + pending after unfreeze");
        assertEq(future, 8888 + 444, "live future = original + pending after unfreeze");

        (pNext, pFuture) = harness.exposed_getPendingPools();
        assertEq(pNext, 0);
        assertEq(pFuture, 0);
        assertEq(harness.rawPendingPools(), SENTINEL);
        assertFalse(harness.getFrozen());
    }
}

/// @title FrozenPassPurchases -- pass purchases under the daily freeze on the real protocol.
/// @notice A lazy or whale pass bought between a daily request and its unlock books its prize-pool
///         shares in the pending buffer. The live pools do not move until the unlock folds the
///         buffer in.
contract FrozenPassPurchasesTest is DeployProtocol {
    uint256 private constant LOW128 = (uint256(1) << 128) - 1;
    uint256 private constant SENTINEL = uint256(1) << 255;

    address private whale = address(0xA11CE);
    address private lazy = address(0xB0B);

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        vm.deal(whale, 1_000 ether);
        vm.deal(lazy, 1_000 ether);
        mockVRF.fundSubscription(1, 1_000 ether);
    }

    function _live() private view returns (uint256 next, uint256 future, uint256 raw) {
        raw = uint256(vm.load(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED)));
        next = raw & LOW128;
        future = (raw >> 128) & LOW128;
    }

    function _pending() private view returns (uint256 next, uint256 future, uint256 raw) {
        raw = uint256(vm.load(address(game), bytes32(GameSlots.PRIZE_POOL_PENDING_PACKED)));
        next = raw & LOW128;
        future = (raw >> 128) & (LOW128 >> 1);
    }

    /// @dev The lazy holder's freeze ends seven levels on: the early renewal window a holder
    ///      reaches a few levels after buying (WhaleModule admits a renewal with at most seven
    ///      levels left). Only the freeze level moves; the far-future lanes stay as bought.
    function _toRenewalWindow(address holder) private {
        bytes32 packed = GameSlotKeys.mintPacked(game.walletIdOf_g3120(holder));
        uint256 word = uint256(vm.load(address(game), packed));
        uint256 until = uint256(game.currentLvl()) + 7;
        vm.store(address(game), packed, bytes32((word & ~(uint256(0xffffff) << 120)) | (until << 120)));
    }

    function _requestInFlight() private {
        for (uint256 i; i < 200 && !game.rngLocked(); ++i) {
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) vm.warp(block.timestamp + 1 days + 1);
        }
        require(game.rngLocked(), "fixture: a daily request must be in flight");
    }

    /// @dev The freeze branch on the real protocol, with no state cheat: a whale pass bought after
    ///      the daily request books its shares in the pending buffer and leaves the live pools
    ///      alone; the word's consumption folds the buffer back in.
    function testFrozenPurchaseBranchRoutesPending() public {
        vm.prank(whale);
        game.purchaseWhalePass{value: 100 ether}(0, 1, bytes32(0));

        _requestInFlight();
        assertTrue(game.rngLocked(), "the daily lock is held");

        (uint256 liveNext, uint256 liveFuture, uint256 liveRaw) = _live();
        (uint256 pendNext0, uint256 pendFuture0,) = _pending();

        vm.prank(whale);
        game.purchaseWhalePass{value: 100 ether}(0, 1, bytes32(0));
        (, , uint256 liveRaw1) = _live();
        (uint256 pendNext1, uint256 pendFuture1,) = _pending();
        assertEq(liveRaw1, liveRaw, "the live pools do not move under the freeze");
        assertGt(pendNext1 + pendFuture1, pendNext0 + pendFuture0, "its shares land in the pending buffer");
        assertGt(pendFuture1, pendFuture0, "the future share is booked pending");

        for (uint256 i; i < 300 && game.rngLocked(); ++i) {
            uint256 reqId = mockVRF.lastRequestId();
            (,, bool fulfilled) = mockVRF.pendingRequests(reqId);
            if (!fulfilled) mockVRF.fulfillRandomWords(reqId, uint256(keccak256(abi.encode(reqId))));
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }
        assertFalse(game.rngLocked(), "the day unlocked");
        (uint256 foldNext, uint256 foldFuture,) = _live();
        (,, uint256 pendRaw) = _pending();
        assertEq(pendRaw, SENTINEL, "the unlock emptied the pending buffer");
        assertGe(foldNext + foldFuture + 1, liveNext + liveFuture, "folded pools hold the frozen shares");
    }

    function testFrozenPassPurchasesRoutePending() public {
        // Each buyer holds a pass before the request, so its far-future lanes exist and a second pass
        // under the lock only tops them up (a new far lane reverts under the lock).
        vm.prank(whale);
        game.purchaseWhalePass{value: 100 ether}(0, 1, bytes32(0));
        vm.prank(lazy);
        game.purchaseLazyPass{value: 10 ether}(0, bytes32(0));
        _toRenewalWindow(lazy);

        _requestInFlight();
        assertTrue(game.rngLocked(), "the daily lock is held");

        (uint256 liveNext, uint256 liveFuture, uint256 liveRaw) = _live();
        (uint256 pendNext0, uint256 pendFuture0,) = _pending();

        // Lazy pass renewal under the freeze.
        vm.prank(lazy);
        game.purchaseLazyPass{value: 10 ether}(0, bytes32(0));
        (, , uint256 liveRaw1) = _live();
        (uint256 pendNext1, uint256 pendFuture1,) = _pending();
        assertEq(liveRaw1, liveRaw, "lazy pass: the live pools do not move under the freeze");
        assertEq(pendNext1 - pendNext0, 0.072 ether, "lazy pass: 30% of its level-0 price is pending for the next pool");
        assertEq(pendFuture1 - pendFuture0, 0.168 ether, "lazy pass: 70% is pending for the future pool");

        // Second whale pass for the whale.
        vm.prank(whale);
        game.purchaseWhalePass{value: 100 ether}(0, 1, bytes32(0));
        (, , uint256 liveRaw2) = _live();
        (uint256 pendNext2, uint256 pendFuture2,) = _pending();
        assertEq(liveRaw2, liveRaw, "whale pass: the live pools do not move under the freeze");
        assertGt(pendNext2 + pendFuture2, pendNext1 + pendFuture1, "whale pass: its shares land in the pending buffer");
        assertGt(pendFuture2, pendFuture1, "whale pass: the future share is booked pending");

        // The unlock folds the buffer into the live pools and leaves only the sentinel.
        for (uint256 i; i < 300 && game.rngLocked(); ++i) {
            uint256 reqId = mockVRF.lastRequestId();
            (,, bool fulfilled) = mockVRF.pendingRequests(reqId);
            if (!fulfilled) mockVRF.fulfillRandomWords(reqId, uint256(keccak256(abi.encode(reqId))));
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }
        assertFalse(game.rngLocked(), "the day unlocked");
        (uint256 foldNext, uint256 foldFuture,) = _live();
        (,, uint256 pendRaw) = _pending();
        assertEq(pendRaw, SENTINEL, "the unlock emptied the pending buffer");
        assertGe(foldNext + foldFuture + 1, liveNext + liveFuture, "folded pools hold the frozen shares");
    }

    bytes32 private constant OPENED = keccak256("LootBoxOpened(uint32,uint48,uint256,uint24,uint32,uint256,bool)");
    bytes32 private constant BOX_BUY = keccak256("LootBoxBuy(uint32,uint48,uint32,uint256)");

    /// A whale top-up and a lazy renewal through an affiliate code after a daily request book their
    /// cover boxes in the write buffer; every record the word's mining calls emit (box openings,
    /// rewards, spins, the day's draws), amounts aside, is the same as in a run without the
    /// purchases.
    function test_PassPurchaseAfterRequestTwin() public {
        bytes32 code = bytes32("PASSTWIN");
        address codeOwner = address(0xC0DE);
        _giveWalletId(codeOwner);
        vm.prank(codeOwner);
        affiliate.createAffiliateCode(code, 0);
        address boxer = address(0xB0A1);
        vm.deal(boxer, 10 ether);

        vm.prank(whale);
        game.purchaseWhalePass{value: 100 ether}(0, 1, code);
        vm.prank(lazy);
        game.purchaseLazyPass{value: 10 ether}(0, code);
        _toRenewalWindow(lazy);
        // A pending box in the cohort the request will seal.
        vm.prank(boxer);
        game.purchaseOrderFor{value: 1.01 ether}(
            0, 400, BoxOrderLib.boCustomFloor(1 ether), bytes32(0), MintPaymentKind.DirectEth, false);

        _requestInFlight();
        uint256 write = (uint256(vm.load(address(game), bytes32(GameSlots.RNG_FLAGS_AND_NUDGES))) >> 252) & 1;
        uint256 snap = vm.snapshotState();

        // Twin A: the word arrives with nothing in between.
        (bytes32 quiet, uint256 quietOpened,) = _deliverAndDigest(0xB0C5);
        assertGt(quietOpened, 0, "the read-buffer box opened");

        // Twin B: the purchases happen before the word.
        assertTrue(vm.revertToState(snap));
        bytes32[2] memory affBefore = _affiliateBoard();
        uint256 readBoxesBefore = _readBufferBoxWord();
        vm.recordLogs();
        vm.prank(whale);
        game.purchaseWhalePass{value: 100 ether}(0, 1, code);
        vm.prank(lazy);
        game.purchaseLazyPass{value: 10 ether}(0, code);
        Vm.Log[] memory bought = vm.getRecordedLogs();
        _assertAffiliateBoard(affBefore, "the whale and lazy purchases");
        uint256 covers;
        for (uint256 i; i < bought.length; ++i) {
            if (bought[i].topics.length > 2 && bought[i].topics[0] == BOX_BUY) {
                assertEq(uint256(bought[i].topics[2]), write, "the cover box sits in the write buffer");
                ++covers;
            }
        }
        assertGt(covers, 0, "the pass purchases booked cover boxes");
        assertEq(_readBufferBoxWord(), readBoxesBefore, "the read buffer's box count is unchanged");
        (bytes32 acted, uint256 actedOpened,) = _deliverAndDigest(0xB0C5);
        assertEq(actedOpened, quietOpened, "the same boxes open");
        assertEq(acted, quiet, "the word's records match the run without the purchases");
    }



    /// The Vault plays passes through its owner door (the route `directAction` reaches): a whale pass under
    /// the daily lock books its cover box in the write buffer and the word's records, amounts aside, are
    /// those of a run without it; a lazy pass is refused with DeityPassConflict (the Vault holds a deity pass) and a new
    /// deity pass is refused under the lock.
    function test_VaultPassPurchaseAfterRequestTwin() public {
        bytes32 code = bytes32("PASSVLT");
        address codeOwner = address(0xC0DE);
        _giveWalletId(codeOwner);
        vm.prank(codeOwner);
        affiliate.createAffiliateCode(code, 0);
        address boxer = address(0xB0A1);
        vm.deal(boxer, 10 ether);
        vm.deal(address(vault), 600 ether);
        vm.prank(boxer);
        game.purchaseOrderFor{value: 1.01 ether}(
            0, 400, BoxOrderLib.boCustomFloor(1 ether), bytes32(0), MintPaymentKind.DirectEth, false);

        _requestInFlight();
        assertTrue(game.rngLocked(), "the daily lock is held");
        uint256 write = (uint256(vm.load(address(game), bytes32(GameSlots.RNG_FLAGS_AND_NUDGES))) >> 252) & 1;
        uint256 snap = vm.snapshotState();

        (bytes32 quiet, uint256 quietOpened,) = _deliverAndDigest(0xB0C6);
        assertGt(quietOpened, 0, "the read-buffer box opened");

        assertTrue(vm.revertToState(snap));
        bytes32[2] memory affBefore = _affiliateBoard();
        uint256 readBoxesBefore = _readBufferBoxWord();
        vm.recordLogs();
        {
            // The Vault holds a deity pass, so a lazy pass is refused by its own cap.
            (bool lazyOk, bytes memory lazyErr) =
                _vaultTry(abi.encodeCall(IDegenerusGame.purchaseLazyPass, (0, code)), 10 ether);
            assertFalse(lazyOk, "the Vault lazy pass is refused");
            assertEq(bytes4(lazyErr), bytes4(keccak256("DeityPassConflict()")), "refused by the deity pass cap");
            (bool wholeOk, bytes memory wholeErr) =
                _vaultTry(abi.encodeCall(IDegenerusGame.purchaseWhalePass, (0, 1, code)), 100 ether);
            assertTrue(wholeOk, string.concat("the Vault whale pass lands: ", vm.toString(bytes4(wholeErr))));
        }
        vm.prank(ContractAddresses.OWNER_GOVERNANCE);
        (bool deityOk, bytes memory deityErr) = address(vault).call(abi.encodeCall(
            vault.playerAction, (address(game), abi.encodeCall(IDegenerusGame.purchaseDeityPass, (0, 9, code)), 100 ether)));
        assertFalse(deityOk, "a deity pass is refused under the daily lock");
        assertEq(bytes4(deityErr), bytes4(keccak256("RngLocked()")), "refused by the lock");
        Vm.Log[] memory bought = vm.getRecordedLogs();
        _assertAffiliateBoard(affBefore, "the Vault's pass purchases");
        assertGt(_coverBoxes(bought, write), 0, "the Vault's whale pass booked a cover box");
        assertEq(_readBufferBoxWord(), readBoxesBefore, "the read buffer's box count is unchanged");
        (bytes32 acted, uint256 actedOpened,) = _deliverAndDigest(0xB0C6);
        assertEq(actedOpened, quietOpened, "the same boxes open");
        assertEq(acted, quiet, "the word's records match the run without the Vault's purchases");
    }

    /// @dev The cover boxes among `logs`; each sits in the write buffer.
    function _coverBoxes(Vm.Log[] memory logs, uint256 write) internal returns (uint256 covers) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length > 2 && logs[i].topics[0] == BOX_BUY) {
                assertEq(uint256(logs[i].topics[2]), write, "the cover box sits in the write buffer");
                ++covers;
            }
        }
    }

    function _vaultTry(bytes memory call_, uint256 value) internal returns (bool ok, bytes memory err) {
        vm.prank(ContractAddresses.OWNER_GOVERNANCE);
        (ok, err) = address(vault).call(abi.encodeCall(vault.playerAction, (address(game), call_, value)));
    }

    /// @dev The affiliate board a pass purchase can touch, per level: the leader, the total, and the code
    ///      owner's own score. Index 0 is the current level (the one the pending word closes), index 1 the
    ///      level the purchases pay score toward.
    function _affiliateBoard() internal returns (bytes32[2] memory d) {
        uint24 lvl = game.currentLvl();
        uint32 ownerId = game.walletIdOf_g3120(address(0xC0DE));
        for (uint24 k; k < 2; ++k) {
            (uint32 topId, uint96 topScore) = affiliate.affiliateTop(lvl + k);
            d[k] = keccak256(abi.encode(topId, topScore, affiliate.totalAffiliateScore(lvl + k),
                affiliate.affiliateScore(lvl + k, ownerId)));
        }
    }

    /// @dev The pending-box count word the read buffer's boxes are counted in.
    function _readBufferBoxWord() internal view returns (uint256) {
        return uint256(vm.load(address(game), bytes32(GameSlots.PENDING_BOX_COUNT)));
    }

    function _assertAffiliateBoard(bytes32[2] memory before_, string memory what) internal {
        bytes32[2] memory after_ = _affiliateBoard();
        emit log_named_string("affiliate board compared after", what);
        emit log_named_uint("current level's board unchanged", after_[0] == before_[0] ? 1 : 0);
        emit log_named_uint("next level's board unchanged", after_[1] == before_[1] ? 1 : 0);
        assertEq(after_[0], before_[0], "the current level's affiliate board is unchanged");
    }

    /// @dev Delivers `word` and mines until the day completes. Digests every record the mining
    ///      calls emit, in order, from every emitter, up to the point where the crank first waits
    ///      for a later request's word (the boxes booked after the request belong to that word):
    ///      the Game's per-call miner record is left out and the amount words of TwinLogMask are
    ///      zeroed (live balances at settlement; only identities count). The later word is
    ///      derived from `word` in both runs. Returns the box openings among the digested records
    ///      and the digested record count.
    function _deliverAndDigest(uint256 word) private returns (bytes32 digest, uint256 opened, uint256 total) {
        uint256 dailyReq = mockVRF.lastRequestId();
        mockVRF.fulfillRandomWords(dailyReq, word);
        bool digesting = true;
        for (uint256 i; i < 300; ++i) {
            if (game.rngComplete() && !game.advanceDue() && !game.rngLocked()) break;
            vm.recordLogs();
            (bool ok, bytes memory err) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            Vm.Log[] memory logs = vm.getRecordedLogs();
            if (!ok) {
                assertEq(bytes4(err), bytes4(keccak256("RngNotReady()")), "a mining call reverted");
                uint256 reqId = mockVRF.lastRequestId();
                (,, bool delivered) = mockVRF.pendingRequests(reqId);
                assertTrue(reqId != dailyReq && !delivered, "the crank waits only for a later request");
                digesting = false;
                mockVRF.fulfillRandomWords(reqId, uint256(keccak256(abi.encode(word, reqId))));
                continue;
            }
            if (!digesting) continue;
            for (uint256 j; j < logs.length; ++j) {
                if (TwinLogMask.isMinerRecord(logs[j])) continue;
                Vm.Log memory m = TwinLogMask.masked(logs[j]);
                ++total;
                digest = keccak256(abi.encode(digest, m.emitter, m.topics, m.data));
                if (m.emitter == address(game) && m.topics.length != 0 && m.topics[0] == OPENED) ++opened;
            }
        }
        assertTrue(game.rngComplete() && !game.rngLocked(), "the day's word was consumed and the lock released");
        assertGt(total, opened, "the digest holds records beyond the box openings");
    }
}
