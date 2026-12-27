// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {RedemptionCloseTools} from "../fuzz/helpers/RedemptionCloseTools.sol";
import {sDGNRS} from "../../contracts/sDGNRS.sol";

/// @title SdgnrsReserveUnderpullDoS — a post-gameOver burn cannot draw down another claimant's reserve.
/// @notice A resolved, unclaimed gambling burn leaves a reserve owed to its claimant. A
///         deterministic burn by another holder after gameOver must keep sDGNRS's ETH + stETH
///         covering that reserve, pulling its Game claimable when needed, so the claim still pays.
contract SdgnrsReserveUnderpullDoS is RedemptionCloseTools {
    address internal playerX = address(0xBEEF01); // gambling-burn claimant, owed the reserve P
    address internal playerY = address(0xBEEF02); // post-gameOver deterministic burner (the drain)

    uint256 internal constant FUND = 80_000_000_000e12;
    uint256 internal constant BURN = 10_000_000_000e12;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);

        _backSdgnrsWithoutFlip();

        vm.startPrank(address(game));
        sdgnrs.transferFromPool_g106128(sDGNRS.Pool.Reward, playerX, FUND);
        sdgnrs.transferFromPool_g106128(sDGNRS.Pool.Reward, playerY, FUND);
        vm.stopPrank();
    }

    function _reserveIdentityHolds() internal view returns (bool) {
        return address(sdgnrs).balance + mockStETH.balanceOf(address(sdgnrs)) >= sdgnrs.pendingRedemptionEthValue();
    }

    function test_reserveSurvivesGameOverDrainAndClaimantIsPaid() public {
        // 1. X's gambling burn on day D records a positive-base pending redemption.
        uint32 dayD = _openBatch();
        _primeCurrentDayRng();
        _giveWalletId(playerX);
        vm.prank(playerX);
        sdgnrs.burn(BURN);
        _closeFunded();
        uint256 owedBase = _batchBase(playerX, dayD);
        assertGt(uint256(owedBase), 0, "precondition: X's gambling burn recorded a positive base");

        // 2. Advance and resolve at MAX (175%) so the reserve P is large; X leaves it unclaimed.
        vm.warp(block.timestamp + 1 days);
        _resolveTestBatch(dayD, 175);
        uint256 P = sdgnrs.pendingRedemptionEthValue();
        assertGt(P, 0, "precondition: reserve P > 0 after resolve, unclaimed");

        // 3. gameOver latches AFTER the resolve → the deterministic burn path is now open.
        vm.mockCall(address(game), abi.encodeWithSelector(game.gameOver.selector), abi.encode(true));
        // gameOver implies livenessTriggered on chain (_unlockRng leaves dailyIdx stale at game
        // over). Mock it to match.
        vm.mockCall(address(game), abi.encodeWithSelector(game.livenessTriggered.selector), abi.encode(true));

        // 4. Shape the backing: in-contract ETH = P, stETH = S (~0), game-side claimable C with S + C <= P.
        uint256 S = mockStETH.balanceOf(address(sdgnrs));
        vm.deal(address(sdgnrs), P); // E = P
        assertLt(S, P, "precondition: stETH below reserve");
        uint256 C = (P - S) / 2; // C <= P - S so S + C <= P, and C > 0
        assertGt(C, 0, "precondition: claimable C > 0");
        _setGameClaimableSdgnrs(C);
        _setGameClaimablePool(uint128(C + 1 ether));
        vm.deal(address(game), C + 1 ether); // the Game can fund the claimable pull
        assertTrue(_reserveIdentityHolds(), "precondition: reserve identity holds before the drain burn");

        // 5. Y's post-gameOver deterministic burn — the drain. Its value fits the ETH balance, so
        //    only the reserve-cover condition makes the payout pull the Game claimable.
        _giveWalletId(playerY);
        vm.prank(playerY);
        sdgnrs.burn(BURN);

        // 6a. The reserve must still be covered by in-contract ETH+stETH.
        assertTrue(_reserveIdentityHolds(), "in-contract ETH+stETH must still cover the reserve after the drain burn");

        // 6b. X's resolved claim must be payable.
        uint256 xBefore = playerX.balance;
        vm.prank(playerX);
        sdgnrs.claimRedemption(0, dayD);
        assertGt(playerX.balance, xBefore, "the resolved claimant must receive their redemption");
        assertEq(sdgnrs.pendingRedemptionEthValue(), 0, "reserve fully released after the only claimant is paid");
    }
}
