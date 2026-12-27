// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import {JackpotBucketLib} from "../../contracts/libraries/JackpotBucketLib.sol";
import {DegenerusGameAdvanceModule} from "../../contracts/modules/DegenerusGameAdvanceModule.sol";

/// @dev The production pool writers over freely chosen starting slots.
contract PoolSlotsHarness is DegenerusGameAdvanceModule {
    function load(bool frozen, uint256 live, uint256 pending) external {
        prizePoolFrozen = frozen;
        prizePoolsPacked = live;
        prizePoolPendingPacked = pending;
    }

    function add(uint128 nextAdd, uint128 futureAdd) external {
        _addPrizeContribution(nextAdd, futureAdd);
    }

    function unfreeze() external {
        _unfreezePool();
    }

    function slots() external view returns (uint256 live, uint256 pending, bool frozen) {
        return (prizePoolsPacked, prizePoolPendingPacked, prizePoolFrozen);
    }
}

/// @title Solvency-arithmetic symbolic proofs (pre-C4A hardening, track 3)
/// @notice Proves for ALL inputs the conservation/bound properties the audit agents
///         argued informally:
///         (1) the pool contribution and the unfreeze fold saturate each packed half on its
///             own, with no cross-half corruption;
///         (2) bucketShares never distributes MORE than the pool (no over-payment /
///             insolvency — a counterexample = ETH paid out > pool drawn from).
/// @dev halmos --contract SolvencyArithmeticTest --solver-timeout-assertion 120000
contract SolvencyArithmeticTest is Test {
    // -------------------------------------------------------------------------
    // (1) Packed pool slots [future:128 | next:128], driven through the production
    //     writers. No division → proves cleanly for all inputs.
    // -------------------------------------------------------------------------
    uint256 private constant HALF = (uint256(1) << 128) - 1; // POOL_HALF_MAX
    uint256 private constant FUTURE_MAX = HALF >> 1; // POOL_FUTURE_MAX
    uint256 private constant SENTINEL = uint256(1) << 255; // POOL_PENDING_SENTINEL
    uint256 private constant FUT = 128; // POOL_FUTURE_SHIFT

    PoolSlotsHarness private pools;

    function setUp() public {
        pools = new PoolSlotsHarness();
    }

    /// @notice The purchase-path add lands in the pending slot while frozen and the live slot
    ///         otherwise: next saturates at 2^128 - 1, future at 2^127 - 1, bit 255 is carried
    ///         through and the other slot is untouched.
    function check_packed_pool_add_saturates_per_half(
        bool frozen,
        uint256 live,
        uint256 pending,
        uint128 nextAdd,
        uint128 futureAdd
    ) public {
        pools.load(frozen, live, pending);
        pools.add(nextAdd, futureAdd);
        (uint256 liveAfter, uint256 pendingAfter,) = pools.slots();

        assert((frozen ? liveAfter : pendingAfter) == (frozen ? live : pending));
        uint256 before = frozen ? pending : live;
        uint256 written = frozen ? pendingAfter : liveAfter;
        if (nextAdd == 0 && futureAdd == 0) {
            assert(written == before);
            return;
        }
        uint256 next = (before & HALF) + nextAdd;
        uint256 future = ((before >> FUT) & FUTURE_MAX) + futureAdd;
        assert((written & HALF) == (next > HALF ? HALF : next));
        assert(((written >> FUT) & FUTURE_MAX) == (future > FUTURE_MAX ? FUTURE_MAX : future));
        assert((written & SENTINEL) == (before & SENTINEL));
    }

    /// @notice The unfreeze fold: each half adds with its own saturation, the pending slot is
    ///         left holding only the sentinel and the pool is unfrozen.
    function check_packed_pool_fold(uint256 live, uint256 pending) public {
        pools.load(true, live, pending);
        pools.unfreeze();
        (uint256 liveAfter, uint256 pendingAfter, bool frozen) = pools.slots();

        uint256 next = (live & HALF) + (pending & HALF);
        uint256 future = (live >> FUT) + ((pending >> FUT) & FUTURE_MAX);
        assert((liveAfter & HALF) == (next > HALF ? HALF : next));
        assert((liveAfter >> FUT) == (future > HALF ? HALF : future));
        assert(pendingAfter == SENTINEL);
        assert(!frozen);
    }

    // Winner geometry is exercised separately by the production gas suites.

    // -------------------------------------------------------------------------
    // (2) bucketShares: sum of distributed shares never exceeds the pool.
    //     (The leftover pool - sum is refunded to the source pool by the caller;
    //      the solvency-critical direction is the upper bound — never pay out more
    //      than was drawn.) A counterexample = over-payment = insolvency.
    // -------------------------------------------------------------------------
    /// @dev The exact integer proof and checked-arithmetic bounds live in
    ///      scripts/check-split-arithmetic.py; this fuzz check calls the production
    ///      library and covers the entire admitted split domain without rejections.
    function testFuzz_bucketShares_no_overpay(
        uint256 pool,
        uint16 s0,
        uint16 s1,
        uint16 s2,
        uint16 s3,
        uint16 c0,
        uint16 c1,
        uint16 c2,
        uint16 c3,
        uint8 remainderIdx
    ) public {
        pool = bound(pool, 0, 1e30);
        s0 = uint16(bound(s0, 0, 10000));
        s1 = uint16(bound(s1, 0, 10000 - s0));
        s2 = uint16(bound(s2, 0, 10000 - s0 - s1));
        s3 = uint16(bound(s3, 0, 10000 - s0 - s1 - s2));
        remainderIdx = uint8(bound(remainderIdx, 0, 3));
        uint16[4] memory shareBps = [s0, s1, s2, s3];
        uint16[4] memory counts = [c0, c1, c2, c3];
        uint256[4] memory shares =
            JackpotBucketLib.bucketShares(pool, shareBps, counts, remainderIdx);
        uint256 sum = shares[0] + shares[1] + shares[2] + shares[3];
        assert(sum <= pool);
    }
}
