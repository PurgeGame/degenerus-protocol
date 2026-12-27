// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "./helpers/DeployProtocol.sol";

/// @title KeeperNonBrick -- reentrancy safety of the game-resident AFKing withdrawal.
///
/// @notice A malicious AFKing-funding holder re-enters `withdrawAfkingFunding` from its ETH-receive
///         callback. The game debits the funding and releases `claimablePool` before it sends, so the
///         re-entry cannot pay a second time, whether its revert bubbles or is caught.
contract KeeperNonBrick is DeployProtocol {
    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        vm.deal(address(game), 5_000_000 ether);
        _finishSubscriptionWindow();
    }

    // =========================================================================
    // reentrancy rollback (no double-withdraw) — game-resident withdrawAfkingFunding CEI
    // =========================================================================

    /// @notice REENTRANCY on `withdrawAfkingFunding`: a malicious afking-funding
    ///         holder whose ETH-receive callback re-enters `withdrawAfkingFunding` to extract a SECOND payout
    ///         cannot double-spend. Under the game's strict CEI (effects — the funding debit + the tandem
    ///         claimablePool release — execute BEFORE the `.call`, `GamePurchaseEntries.withdrawAfkingFunding`), the
    ///         re-entrant inner withdraw sees the zeroed funding and reverts; the attacker bubbles it, so
    ///         the outer `.call` sees failure, reverts TransferFailed(), and the WHOLE call unwinds. The attacker extracts
    ///         NOTHING — the per-frame debit can never be replayed.
    function testReentrantWithdrawCannotDoubleSpend() public {
        ReentrantAfkingWithdrawer attacker = new ReentrantAfkingWithdrawer(address(game));
        uint256 funded = 5 ether;
        _fundAfkingFor(address(attacker), funded);
        assertEq(game.afkingFundingOf(address(attacker)), funded, "attacker funding credited");

        // The re-entrant attack reverts (bubbled inner revert -> outer .call fails -> TransferFailed()); the whole withdraw unwinds.
        vm.expectRevert(bytes4(keccak256("TransferFailed()")));
        attacker.attackBubbling(funded);

        // No double-spend: the funding debit fully rolled back (still == funded), the attacker got no ETH.
        assertEq(game.afkingFundingOf(address(attacker)), funded, "funding fully restored - no double-spend");
        assertEq(address(attacker).balance, 0, "attacker extracted no ETH via reentrancy");
    }

    /// @notice REENTRANCY (benign single withdraw): a holder whose callback re-enters but SWALLOWS the inner
    ///         revert still receives only ONE payout — the inner withdraw cannot add a second (CEI zeroed the
    ///         funding before the send). Proves the at-most-once property even when the inner failure is caught.
    function testReentrantWithdrawSwallowedYieldsSinglePayout() public {
        ReentrantAfkingWithdrawer attacker = new ReentrantAfkingWithdrawer(address(game));
        uint256 funded = 4 ether;
        _fundAfkingFor(address(attacker), funded);

        // Swallowing the inner revert: the outer withdraw completes once; the re-entry adds nothing.
        attacker.attackSwallowing(funded);

        assertEq(game.afkingFundingOf(address(attacker)), 0, "funding debited exactly once");
        assertEq(address(attacker).balance, funded, "attacker received exactly one payout, never two");
    }

}

/// @notice A malicious afking-funding holder whose receive() re-enters game.withdrawAfkingFunding, proving
///         the game's CEI withdraw rolls back a re-entrant double-spend attempt.
contract ReentrantAfkingWithdrawer {
    GameWithdrawLike private immutable g;
    uint256 private reentryAmount;
    bool private reentered;
    bool private bubble; // true = let the inner revert bubble (outer reverts); false = swallow

    constructor(address _game) {
        g = GameWithdrawLike(_game);
    }

    /// @dev Bubbling variant: the inner re-entrant withdraw's revert is NOT caught, so it bubbles into the
    ///      outer withdraw's `.call`, which sees failure -> TransferFailed() -> outer reverts.
    function attackBubbling(uint256 amount) external {
        reentryAmount = amount;
        bubble = true;
        reentered = false;
        g.withdrawAfkingFunding(0, amount); // reverts when the re-entry bubbles
    }

    /// @dev Swallowing variant: the inner re-entrant withdraw's revert IS caught, so the outer withdraw
    ///      completes a single payout; the re-entry adds nothing.
    function attackSwallowing(uint256 amount) external {
        reentryAmount = amount;
        bubble = false;
        reentered = false;
        g.withdrawAfkingFunding(0, amount);
    }

    receive() external payable {
        if (!reentered) {
            reentered = true;
            // Re-enter before the outer frame finishes. Under CEI the funding is already zeroed, so this
            // reverts Insolvent().
            if (bubble) {
                g.withdrawAfkingFunding(0, reentryAmount); // bubble the revert -> outer .call fails
            } else {
                try g.withdrawAfkingFunding(0, reentryAmount) {} catch {} // swallow -> outer completes once
            }
        }
    }
}

interface GameWithdrawLike {
    function withdrawAfkingFunding(uint32 id, uint256 amount) external;
}
