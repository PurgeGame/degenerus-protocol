// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {LevelRequestDrive} from "./helpers/VrfDayDrive.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {sDGNRS} from "../../contracts/sDGNRS.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";

/// @dev Two affiliates with their own codes, and the purchases and VRF delivery that drive the
///      real game through the level 0 transition.
abstract contract AffiliateLevelFixture is LevelRequestDrive {
    bytes32 internal constant TOP_REWARD_SIG = keccak256("AffiliateDgnrsReward(address,uint24,uint256)");
    bytes32 internal constant ALLOCATED_SIG = keccak256("LevelDgnrsAllocated(uint24,uint256)");

    bytes32 internal constant CODE_ALICE = bytes32("ALICEL");
    bytes32 internal constant CODE_BOB = bytes32("BOBL");

    address internal alice;
    address internal bob;
    uint256 internal buyerNonce;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        alice = makeAddr("level_alloc_alice");
        bob = makeAddr("level_alloc_bob");
        buyer = makeAddr("level_alloc_buyer");
        vm.deal(buyer, 50_000 ether);
        vm.deal(address(game), 100_000 ether);
        vm.prank(alice);
        affiliate.createAffiliateCode(CODE_ALICE, 0);
        vm.prank(bob);
        affiliate.createAffiliateCode(CODE_BOB, 0);
    }

    function _buyWithCode(bytes32 code) internal {
        address who = address(uint160(0xA11C0000 + buyerNonce++));
        vm.deal(who, 5 ether);
        vm.prank(who);
        game.purchaseOrderFor{value: 1.01 ether}(0, 400, BoxOrderLib.boCustomFloor(1 ether), code, MintPaymentKind.DirectEth, false);
    }
}

/// @title AffiliateLevelAllocation -- level-end affiliate sDGNRS through the real transition.
/// @notice At the level increment the game pays the level's top affiliate 0.5% of the Affiliate
///         pool, then records 2.5% of the remainder as the level's claim pot. Allocation is not a
///         transfer; affiliates claim their score share of it. Driven through the real game,
///         advance and claim paths.
contract AffiliateLevelAllocation is AffiliateLevelFixture {
    function test_LevelEndPaysHalfPercentTopAndRecordsTwoAndAHalfPercentPot() public {
        for (uint256 i; i < 3; ++i) _buyWithCode(CODE_ALICE);
        _buyWithCode(CODE_BOB);
        uint256 aliceScore = affiliate.affiliateScore(1, game.walletIdOf_g3120(alice));
        uint256 bobScore = affiliate.affiliateScore(1, game.walletIdOf_g3120(bob));
        assertGt(aliceScore, bobScore, "fixture: alice leads level 1");
        assertGt(bobScore, 0, "fixture: bob also scored");

        (address top, uint256 paid, uint256 allocation, uint256 poolAfter) = _driveToLevelOne();
        assertEq(top, alice, "the level leader is paid");
        uint256 poolBefore = poolAfter + paid;
        assertGt(poolBefore, 0, "fixture: funded Affiliate pool");
        assertEq(paid, poolBefore * 50 / 10_000, "top affiliate receives 0.5% of the pool");
        assertEq(allocation, poolAfter * 250 / 10_000, "claim pot is 2.5% of the remainder");

        uint256 total = affiliate.totalAffiliateScore(1);
        uint256 beforeClaim = sdgnrs.balanceOf(bob);
        vm.prank(bob);
        game.claimAffiliateDgnrs(uint32(0));
        assertEq(sdgnrs.balanceOf(bob) - beforeClaim, allocation * bobScore / total, "score share of the pot");
        assertEq(sdgnrs.poolBalance(sDGNRS.Pool.Affiliate), poolAfter - allocation * bobScore / total,
            "only the claim moves the pot's tokens");
    }

    function test_CodelessBuysMakeTheVaultTheLevelLeaderAtTheSameRates() public {
        (address top, uint256 paid, uint256 allocation, uint256 poolAfter) = _driveToLevelOne();
        assertEq(top, ContractAddresses.VAULT, "codeless buys score the default affiliate");
        assertEq(paid, (poolAfter + paid) * 50 / 10_000, "top affiliate receives 0.5% of the pool");
        assertEq(allocation, poolAfter * 250 / 10_000, "claim pot is 2.5% of the remainder");
    }

    // ---- helpers ----

    /// @dev Drive the real game to level 1 and read the transition's affiliate events. The
    ///      Affiliate pool is read right after the increment, before any claim.
    function _driveToLevelOne()
        private
        returns (address top, uint256 paid, uint256 allocation, uint256 poolAfter)
    {
        vm.recordLogs();
        bool allocated;
        _driveToTheLevelRequest();
        assertEq(game.currentLvl(), 1, "reached level 1");
        poolAfter = sdgnrs.poolBalance(sDGNRS.Pool.Affiliate);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == TOP_REWARD_SIG && uint256(logs[i].topics[2]) == 1) {
                top = address(uint160(uint256(logs[i].topics[1])));
                paid = abi.decode(logs[i].data, (uint256));
            } else if (logs[i].topics[0] == ALLOCATED_SIG && uint256(logs[i].topics[1]) == 1) {
                allocation = abi.decode(logs[i].data, (uint256));
                allocated = true;
            }
        }
        assertTrue(allocated, "the transition recorded the level pot");
    }
}
