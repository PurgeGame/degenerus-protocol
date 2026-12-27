// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {OwnerTargetCall} from "../helpers/OwnerTargetCall.sol";

import {DeployProtocol} from "./helpers/DeployProtocol.sol";

/// @dev A retired VRF coordinator that models the two behaviours the shared MockVRFCoordinator
///      does not: `cancelSubscription` reverting while the subscription still has an
///      outstanding request (Chainlink v2.5 `PendingRequestExists`), and refunding the balance
///      in native ETH. Both are load-bearing for retrySubCancel — without the
///      revert there is no retry to test, and without the native ETH refund nothing lands to forward.
contract RetiredCoordinator {
    error PendingRequestExists();

    bool public backlogPending = true;
    bool public cancelled;



    function clearBacklog() external {
        backlogPending = false;
    }

    function cancelSubscription(uint256, address to) external {
        if (backlogPending) revert PendingRequestExists();
        cancelled = true;
        uint256 bal = address(this).balance;
        (bool ok,) = to.call{value: bal}("");
        require(ok);
    }
}

/// @title RetrySubCancel — native ETH recovery from a retired VRF subscription must never be one-shot.
/// @notice A coordinator swap overwrites `coordinator`/`subscriptionId` but never transfers
///         subscription ownership, so DegenerusAdmin stays the retired subscription's owner and
///         can still cancel it. `cancelSubscription` reverts while a request is outstanding —
///         the normal state at swap time — so the recovery has to survive failing and being
///         retried later, on BOTH legs: the cancel and the forward.
contract RetrySubCancelTest is DeployProtocol {
    RetiredCoordinator private retired;
    address private outsider;

    uint256 private constant RETIRED_SUB = 4242;
    uint256 private constant STRANDED = 500 ether;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);

        outsider = makeAddr("retry_outsider");

        // A retired coordinator still holding the stranded native ETH balance.
        retired = new RetiredCoordinator();
        vm.deal(address(retired), STRANDED);
    }

    function _liveSubBalance() internal view returns (uint96 bal) {
        (, bal, , , ) = mockVRF.getSubscription(1);
    }

    // ──────────────────────────────────────────────────────────────────────
    // Access control and the live-pair guard
    // ──────────────────────────────────────────────────────────────────────

    function test_rejectsNonVaultOwner() public {
        vm.prank(outsider);
        vm.expectRevert(bytes4(keccak256("NotAuthorized()")));
        admin.retrySubCancel(address(retired), RETIRED_SUB);
    }

    /// @notice Cancelling the LIVE pair would delete the subscription the game points at.
    function test_rejectsLivePair() public {
        address liveCoord = admin.coordinator();
        uint256 liveSub = admin.subscriptionId();

        vm.expectRevert(bytes4(keccak256("SubscriptionActive()")));
        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retrySubCancel, (liveCoord, liveSub)), 0);
    }

    /// @notice The guard keys on the PAIR: the same id on a different coordinator is retired.
    function test_sameSubIdOnDifferentCoordinatorIsNotTheLivePair() public {
        retired.clearBacklog();
        uint256 liveId = admin.subscriptionId();

        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retrySubCancel, (address(retired), liveId)), 0); // must not revert
        assertTrue(retired.cancelled(), "retired cancel did not run");
    }

    // ──────────────────────────────────────────────────────────────────────
    // THE POINT: not one-shot
    // ──────────────────────────────────────────────────────────────────────

    /// @notice While the backlog is pending the cancel REVERTS — surfacing to the caller
    ///         rather than silently consuming the attempt — and the exact same call succeeds
    ///         once the old coordinator drains. Nothing is spent by the failed try.
    function test_revertsWhileBacklogPending_thenSucceedsOnRetry() public {
        vm.expectRevert(RetiredCoordinator.PendingRequestExists.selector);
        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retrySubCancel, (address(retired), RETIRED_SUB)), 0);

        assertEq(address(retired).balance, STRANDED, "failed attempt moved native ETH");
        assertFalse(retired.cancelled(), "cancel recorded despite revert");

        // The old coordinator finally drains its backlog.
        retired.clearBacklog();

        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retrySubCancel, (address(retired), RETIRED_SUB)), 0);

        assertEq(address(retired).balance, 0, "stranded native ETH not recovered on retry");
    }

    // ──────────────────────────────────────────────────────────────────────
    // Routing
    // ──────────────────────────────────────────────────────────────────────

    /// @notice While the game runs, recovered native ETH refuels the LIVE subscription.
    function test_refuelsLiveSubscriptionWhileGameRuns() public {
        retired.clearBacklog();
        uint96 before = _liveSubBalance();

        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retrySubCancel, (address(retired), RETIRED_SUB)), 0);

        assertEq(
            uint256(_liveSubBalance()),
            uint256(before) + STRANDED,
            "recovered native ETH did not refuel the live subscription"
        );
        assertEq(address(admin).balance, 0, "native ETH stalled in Admin");
    }

    /// @notice At game over the vault is the terminal destination, matching shutdownVrf.
    function test_routesToVaultAtGameOver() public {
        retired.clearBacklog();
        vm.mockCall(
            address(game),
            abi.encodeWithSignature("gameOver()"),
            abi.encode(true)
        );
        uint256 vaultBefore = address(vault).balance;

        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retrySubCancel, (address(retired), RETIRED_SUB)), 0);

        assertEq(
            address(vault).balance - vaultBefore,
            STRANDED,
            "recovered native ETH did not reach the vault at game over"
        );
    }

    // ──────────────────────────────────────────────────────────────────────
    // The second leg: a cancel that succeeded but whose forward failed
    // ──────────────────────────────────────────────────────────────────────

    /// @notice A failed forward rolls the cancel back with it: the whole call reverts, the
    ///         retired subscription is untouched, and no native ETH is left parked in Admin with the
    ///         handle already spent. The same call then succeeds once the forward recovers.
    function test_failedForwardRollsBackAtomically() public {
        retired.clearBacklog();

        vm.mockCallRevert(
            address(mockVRF),
            abi.encodeWithSelector(mockVRF.fundSubscriptionWithNative.selector),
            "forward down"
        );

        vm.expectRevert(bytes("forward down"));
        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retrySubCancel, (address(retired), RETIRED_SUB)), 0);

        // Cancel rolled back with the forward — nothing moved, nothing spent.
        assertEq(address(retired).balance, STRANDED, "cancel was not rolled back");
        assertEq(address(admin).balance, 0, "native ETH parked in Admin after a failed forward");
        assertFalse(retired.cancelled(), "cancel persisted through a reverted call");

        // Forward recovers; the identical call now completes.
        vm.clearMockedCalls();
        uint96 before = _liveSubBalance();

        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retrySubCancel, (address(retired), RETIRED_SUB)), 0);

        assertEq(address(admin).balance, 0, "native ETH stalled in Admin");
        assertEq(
            uint256(_liveSubBalance()),
            uint256(before) + STRANDED,
            "retried recovery did not reach the live subscription"
        );
    }
}
