// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {RedemptionCloseTools} from "../fuzz/helpers/RedemptionCloseTools.sol";
import {sDGNRS} from "../../contracts/sDGNRS.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {claimableBalance} from "../helpers/ClaimableBalance.sol";

/// @title RedemptionLootboxReserveLeg -- live redemption legs settle from the Game reserve alone.
///
/// @notice Live redemption settlement (the Redemption-stage worker mineFlip dispatches) calls
///         `game.resolveRedemptionLootbox` and `game.creditRedemptionDirect` with no ETH. Both
///         Game stubs DELEGATECALL their module bodies, which draw the full amount from the
///         redemption reserve. The pinned set, run through the REAL module chain:
///
///         1. LootboxModule.resolveRedemptionLootbox -- the delegatecall target of the Game's
///            stub; it resolves the whole leg as one order of boxes.
///         2. BoonModule.rollBoxBoons -- a nested delegatecall after the order's boxes roll,
///            which also runs the expired-boon cleanup when the claimant has boon state.
///
///         The Game holds exactly the reserve; no ETH moves between the Game and sDGNRS.

contract RedemptionLootboxReserveLeg is RedemptionCloseTools {
    // =====================================================================
    //                          CONSTANTS / SLOTS
    // =====================================================================

    /// @dev boonPacked (DegenerusGame) mapping(uint32 => BoonPacked{slot0, slot1}).
    uint256 internal constant SLOT_BOON_PACKED = GameSlots.BOON_PACKED;
    /// @dev BoonPacked.slot0 bit layout (coinflip fields).
    uint256 internal constant BP_COINFLIP_DAY_SHIFT = 0;
    uint256 internal constant BP_COINFLIP_TIER_SHIFT = 48;

    /// @dev sDGNRS funding / burn sizing mirrors V62RedemptionReentrancy: large enough that the
    ///      175% MAX roll yields a multi-ETH lootbox half (so the order holds several boxes).
    uint256 internal constant PLAYER_FUNDING = 80_000_000_000e12;
    uint256 internal constant BURN_AMOUNT = 10_000_000_000e12;

    address internal player;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);

        player = makeAddr("redeemer");
        _giveWalletId(player);
        vm.deal(player, 1 ether);

        // The lootbox module delegatecall target stays real: that dispatch is the regression
        // under pin.
        _backSdgnrsWithoutFlip();

        // Fund the player with sDGNRS via the Reward pool (game is the authorized caller).
        vm.startPrank(address(game));
        sdgnrs.transferFromPool_g106128(sDGNRS.Pool.Reward, player, PLAYER_FUNDING);
        vm.stopPrank();
    }

    // =====================================================================
    //                       SEEDING / READER HELPERS
    // =====================================================================

    /// @dev The Redemption-stage worker, called as the Game the way mineFlip dispatches it,
    ///      settling the whole cohort. A refused claim would park instead of settling.
    function _settleCohort() internal {
        vm.prank(address(game));
        assertTrue(sdgnrs.runRedemptionWork(batchWord, 9_000_000).done, "fixture: keeper drained the cohort");
        assertFalse(sdgnrs.redemptionSettlementPending_g153837(), "fixture: cohort cleared");
    }

    /// @dev Give `who` live boon state: an unexpired coinflip boon (slot0). The boon draw inside
    ///      the nested BoonModule delegatecall then runs checkAndClearExpiredBoon (any-bits gate).
    function _injectBoonState(address who) internal {
        bytes32 base = keccak256(abi.encode(uint256(_giveWalletId(who)), SLOT_BOON_PACKED));
        uint24 day = game.currentDayView_g542950();
        uint256 s0 = (uint256(day) << BP_COINFLIP_DAY_SHIFT) | (uint256(1) << BP_COINFLIP_TIER_SHIFT);
        vm.store(address(game), base, bytes32(s0));
    }

    /// @dev Drive a full burn -> resolve cycle and return the claim's rolled halves. The Game
    ///      then holds exactly the reserve, so both legs spend only the protected reserve.
    function _burnResolveAndFundReserve()
        internal
        returns (uint32 dayD, uint256 ethDirect, uint256 lootboxEth)
    {
        dayD = _openBatch();
        _primeCurrentDayRng();
        vm.prank(player);
        sdgnrs.burn(BURN_AMOUNT);

        _closeFunded();
        uint256 owedBase = _batchBase(player, dayD);
        assertGt(uint256(owedBase), 0, "precondition: burn must record a positive claim base");

        vm.warp(block.timestamp + 1 days);
        _resolveTestBatch(dayD, 175);

        uint256 totalRolledEth = (uint256(owedBase) * 175) / 100;
        ethDirect = totalRolledEth / 2;
        lootboxEth = totalRolledEth - ethDirect;

        // The close moved the whole pull into the reserve; leave the Game holding exactly it.
        uint256 reserve = sdgnrs.pendingRedemptionEthValue();
        assertEq(game.redemptionReserve(), reserve, "the close funds the whole reserve");
        vm.deal(address(game), reserve);
        _setGameClaimableSdgnrs(0);
        _setGameClaimablePool(uint128(reserve));

        // Land the new day's word (the lootbox leg itself keys to the cohort's pinned session word).
        _primeCurrentDayRng();
    }

    // =====================================================================
    //                          THE REGRESSIONS
    // =====================================================================

    /// @notice HEADLINE: a live-game claim settles from the reserve with no ETH forwarded to the
    ///         lootbox or direct leg.
    function test_LiveClaimSettlesFromReserveOnly() public {
        (uint32 dayD, uint256 ethDirect, uint256 lootboxEth) = _burnResolveAndFundReserve();

        uint256 gameValueBefore = address(game).balance + mockStETH.balanceOf(address(game));
        uint256 sdgnrsEthBefore = address(sdgnrs).balance;
        _settleCohort();
        (uint128 owed,) = sdgnrs.pendingRedemptions(game.walletIdOf_g3120(player), dayD);
        assertEq(uint256(owed), 0, "the claim settled rather than parking");

        assertEq(
            claimableBalance(game, player),
            ethDirect,
            "direct half must credit the claimant's game claimable"
        );
        assertEq(address(game).balance + mockStETH.balanceOf(address(game)), gameValueBefore, "no ETH moves");
        assertEq(address(sdgnrs).balance, sdgnrsEthBefore, "sDGNRS sends no ETH");
        assertEq(game.redemptionReserve(), 0, "the reserve funds the whole rolled value");
        assertEq(sdgnrs.pendingRedemptionEthValue(), 0, "reservation must be fully released");
        assertGt(lootboxEth, 0);
    }

    /// @notice Same claim with the claimant holding live boon state. The nested
    ///         BoonModule.rollBoxBoons delegatecall then also runs checkAndClearExpiredBoon
    ///         (any-boon-bits gate) and the claim must still settle.
    function test_LiveClaimSettlesWithBoonStateFromReserve() public {
        (uint32 dayD, uint256 ethDirect,) = _burnResolveAndFundReserve();
        _injectBoonState(player);

        uint256 gameValueBefore = address(game).balance + mockStETH.balanceOf(address(game));
        _settleCohort();
        (uint128 owed,) = sdgnrs.pendingRedemptions(game.walletIdOf_g3120(player), dayD);
        assertEq(uint256(owed), 0, "the claim settled rather than parking");

        assertEq(
            claimableBalance(game, player),
            ethDirect,
            "direct half must credit the claimant's game claimable"
        );
        assertEq(address(game).balance + mockStETH.balanceOf(address(game)), gameValueBefore, "no ETH moves");
        assertEq(game.redemptionReserve(), 0, "the reserve funds the whole rolled value");
        assertEq(sdgnrs.pendingRedemptionEthValue(), 0, "reservation must be fully released");
    }
}
