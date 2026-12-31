// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {IStETH} from "../interfaces/IStETH.sol";

/*
 * TERMS OF INTERACTION — submitting a transaction to this contract accepts them.
 *
 * THIS IS GAMBLING. Outcomes are decided by chance. You can lose everything you put in
 * simply by being unlucky. That is the software working exactly as intended. Do not
 * commit funds you are not prepared to lose entirely.
 *
 * The deployed bytecode is the entire agreement and the exclusive source of truth; any
 * comment, name, document or statement that disagrees with it is in error. It may
 * contain defects the author did not find, and by interacting with it you accept that
 * risk in full.
 *
 * Any state transition the code permits is authorised — including one that exploits a
 * defect, and including sequences the author did not intend or foresee. A bug is not a
 * breach of these terms. There is no unwritten rule behind the code for a permitted
 * transaction to violate, and no unauthorised access to this contract.
 *
 * You bear all resulting loss, whether it follows from chance or from a defect. There is
 * no refund, no rollback and no privileged party able to restore a position.
 *
 * Provided AS IS, without warranty of any kind. Full text: TERMS.md
 */

import {DegenerusGameStorage} from "../storage/DegenerusGameStorage.sol";
import {ContractAddresses} from "../ContractAddresses.sol";

interface IFlipWinPasses {
    function creditPasses(uint32 id, uint32 normal, uint32 high) external;
}

/// @dev Shared payout helpers for jackpot-related modules.
abstract contract DegenerusGamePayoutUtils is DegenerusGameStorage {
    /// @dev The most FLIP one golden ticket, foil grand, foil match, FLIP bet or record-bounty chain
    ///      pays, plus less than one pass's worth.
    uint256 internal constant FLIP_WIN_MAX = 50_000_000;

    /// @dev Bank whole high-roller passes for the part of a FLIP win above FLIP_WIN_MAX. Craps
    ///      never reverts this call for the Game.
    /// @return The FLIP still to pay: the limit plus what is left under one pass.
    function _flipWin(uint32 id, uint256 flip) internal returns (uint256) {
        if (flip <= FLIP_WIN_MAX) return flip;
        uint256 above = flip - FLIP_WIN_MAX;
        uint256 passes = above / HIGH_ROLLER_DAY_PASS_VALUE;
        if (passes == 0) return flip;
        if (passes > type(uint32).max) passes = type(uint32).max;
        IFlipWinPasses(ContractAddresses.CRAPS).creditPasses(id, 0, uint32(passes));
        return FLIP_WIN_MAX + above % HIGH_ROLLER_DAY_PASS_VALUE;
    }

    IStETH internal constant payoutSteth = IStETH(ContractAddresses.STETH_TOKEN);
    function _transferSteth(address to, uint256 amount) internal {
        if (amount == 0) return;
        if (to == ContractAddresses.SDGNRS) {
            if (!payoutSteth.approve(ContractAddresses.SDGNRS, amount)) revert TransferFailed();
            dgnrs.depositSteth(amount);
            return;
        }
        if (!payoutSteth.transfer(to, amount)) revert TransferFailed();
    }

    function _payoutWithStethFallback(address to, uint256 amount) internal {
        if (amount == 0) return;

        // ETH is preferred for player claims, but the untrusted ETH .call MUST run LAST (CEI):
        // _claimWinningsInternal has already debited claimablePool by the full payout, so sending
        // ETH while the stETH remainder is still held would let a reentrant distributeYieldSurplus
        // read that in-flight stETH as unreserved backing and over-distribute it. Mirrors the
        // stETH-before-ETH ordering of _payoutWithEthFallback and sDGNRS _payGameOverValue.
        uint256 ethBal = address(this).balance;
        uint256 ethSend = amount <= ethBal ? amount : ethBal;
        uint256 remaining = amount - ethSend;

        // Move the stETH leg out first (a stETH transfer hands no control to `to`); any stETH
        // shortfall is folded into the single ETH .call below.
        if (remaining != 0) {
            uint256 stBal = payoutSteth.balanceOf(address(this));
            uint256 stSend = remaining <= stBal ? remaining : stBal;
            _transferSteth(to, stSend);
            ethSend += remaining - stSend;
        }

        // Untrusted ETH .call LAST — all ledger debits and the stETH transfer have completed.
        // An insufficient self-balance fails the value transfer itself (callee never runs),
        // so the !ok revert below covers the shortfall case.
        if (ethSend != 0) {
            (bool ok, ) = payable(to).call{value: ethSend}("");
            if (!ok) revert TransferFailed();
        }
    }

    /// @dev Queue deferred whale pass claims for large payouts. Credits the sub-half-pass
    ///      remainder to the winner's claimable balance and returns it: the caller folds it into its claimableDelta so the single claimablePool bump and the
    ///      source-pool debit both cover it exactly once, preserving the solvency identity.
    /// @param winner Wallet ID credited with whole half-passes and any sub-half-pass remainder.
    /// @param amount Payout amount in wei to convert into half-passes plus remainder.
    /// @return remainderCredited Wei credited to the winner's claimable balance (0 if none) for the caller to fold.
    function _queueWhalePassClaimCore(
        uint32 winner,
        uint256 amount
    ) internal returns (uint256 remainderCredited) {
        if (winner == 0 || amount == 0) return 0;

        uint256 fullHalfPasses = amount / HALF_WHALE_PASS_PRICE;
        uint256 remainder = amount % HALF_WHALE_PASS_PRICE;

        if (fullHalfPasses != 0) {
            _addHalfPasses(winner, fullHalfPasses);
        }
        if (remainder != 0) {
            _creditClaimableLogged(winner, remainder);
        }
        return remainder;
    }
}
