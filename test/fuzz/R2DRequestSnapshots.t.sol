// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {AffiliateLevelFixture} from "./AffiliateLevelAllocation.t.sol";
import {GnrusTicketHost, GnrusFlipSeeder} from "./GnrusFlipTickets.t.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";

/// @title R2DRequestSnapshots -- decisions made inside a daily request read state that a later
///        player action cannot move.
/// @notice Two request-time decisions read live balances and scores inside the request
///         transaction: the GNRUS FLIP purchase of closing-level entries and the top-affiliate
///         reward. After the request each is a recorded fact: late FLIP, late coinflip credit and
///         late affiliate purchases change neither the entries bought, nor the reward paid, nor the
///         leader the reward named.
contract R2DGnrusRequestSnapshots is DeployProtocol {
    GnrusTicketHost internal host;
    uint32 private constant GNRUS_ID = 3;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 3 days);
        vm.etch(address(game), type(GnrusTicketHost).runtimeCode);
        host = GnrusTicketHost(payable(address(game)));
        vm.mockCall(ContractAddresses.CRAPS,
            abi.encodeWithSignature("minerMaintenancePending_g11976()"), abi.encode(false));
    }

    /// @dev The closing-request fixture of GnrusFlipTickets: level `next` closes on the next daily request.
    function _seed(uint24 next, uint8 mode, uint128 bank, uint128 carry, uint32 nextStake) private {
        uint24 day = host.prime(next, mode);
        bytes memory code = address(coinflip).code;
        vm.etch(address(coinflip), type(GnrusFlipSeeder).runtimeCode);
        GnrusFlipSeeder(address(coinflip)).seed(day - 1, bank, carry, nextStake);
        vm.etch(address(coinflip), code);
    }

    // ------------------------------------------------------------------------------------------
    // GNRUS FLIP purchase
    // ------------------------------------------------------------------------------------------

    /// FLIP and coinflip credit that reach GNRUS after the closing request are not spent by that
    /// request and not by its retry: the entries bought stay at the request's figure and the late
    /// FLIP waits in the wallet for the next closing request.
    function test_gnrusFlipBuyIsFixedAtTheRequest() public {
        _seed(4, 0, 0, 0, 0);
        vm.prank(address(game));
        coin.mintForGame_g152734(address(this), 10_000);
        coin.transfer(ContractAddresses.GNRUS, 10_000);
        assertEq(host.committedEntries(4), 0, "fixture: nothing bought before the request");

        host.request();

        // The request reached the purchase path: it spent the wallet FLIP on closing-level entries.
        uint256 entries = host.committedEntries(4);
        assertEq(entries, 4000, "the closing request buys from the FLIP held at the request");
        assertEq(coin.balanceOf(ContractAddresses.GNRUS), 0, "the held FLIP is spent");
        uint256 stakeAtRequest = coinflip.coinflipAmountById(GNRUS_ID);

        uint256 clean = vm.snapshotState();

        // Twin A: nothing happens between the request and its retry.
        _retry();
        assertEq(host.committedEntries(4), entries, "twin A: the retry buys nothing more");
        assertEq(coin.balanceOf(ContractAddresses.GNRUS), 0, "twin A: no FLIP appears");

        // Twin B: FLIP arrives in the wallet and a coinflip credit lands for GNRUS after the request.
        assertTrue(vm.revertToState(clean));
        vm.prank(address(game));
        coin.mintForGame_g152734(address(this), 5_000);
        coin.transfer(ContractAddresses.GNRUS, 5_000);
        vm.prank(address(game));
        coinflip.creditFlip_g317(GNRUS_ID, 5_000);
        assertEq(coin.balanceOf(ContractAddresses.GNRUS), 5_000, "the late FLIP sits in the wallet");
        assertGt(coinflip.coinflipAmountById(GNRUS_ID), stakeAtRequest,
            "the late credit changed the coinflip state the purchase reads");

        assertEq(host.committedEntries(4), entries, "twin B: the committed entries do not move");
        _retry();
        assertEq(host.committedEntries(4), entries, "twin B: the retry cannot spend the late FLIP");
        assertEq(coin.balanceOf(ContractAddresses.GNRUS), 5_000, "twin B: the late FLIP waits for the next request");
        assertEq(host.committedEntries(5), 0, "no entries appear at another level");
    }

    function _retry() private {
        vm.warp(block.timestamp + 20 hours);
        vm.prank(ContractAddresses.ADMIN);
        game.retryRng();
    }

}

contract R2DAffiliateRequestSnapshots is AffiliateLevelFixture {
    // ------------------------------------------------------------------------------------------
    // Top affiliate reward
    // ------------------------------------------------------------------------------------------

    /// Affiliate purchases and claims after the level-ending request leave the leader the request
    /// rewarded, its reward and the frozen level scores unchanged; the late score lands on the next
    /// level.
    function test_topAffiliateIsFixedAtTheRequest() public {
        for (uint256 i; i < 3; ++i) _buyWithCode(CODE_ALICE);
        _buyWithCode(CODE_BOB);
        uint32 aliceId = game.walletIdOf_g3120(alice);
        uint32 bobId = game.walletIdOf_g3120(bob);
        assertGt(affiliate.affiliateScore(1, aliceId), affiliate.affiliateScore(1, bobId), "fixture: alice leads");
        assertGt(affiliate.affiliateScore(1, bobId), 0, "fixture: bob scored");

        // Drive to the daily request that ends level 0 and stop before the word arrives.
        vm.recordLogs();
        _driveToTheLevelRequest();
        assertEq(game.currentLvl(), 1, "the request moved the level");
        assertTrue(game.rngLocked(), "the word is still outstanding");
        (address top, uint256 paid, uint256 allocation, uint256 rewards) = _readRewardEvents(1);
        assertEq(rewards, 1, "the request paid the level reward once");
        assertEq(top, alice, "the request named the leader at that moment");
        assertGt(paid, 0, "the reward is a real transfer from the funded pool");
        assertGt(allocation, 0, "the request recorded the claim pot");

        uint256 bobScoreOne = affiliate.affiliateScore(1, bobId);
        uint256 aliceScoreOne = affiliate.affiliateScore(1, aliceId);
        uint256 totalOne = affiliate.totalAffiliateScore(1);
        uint256 bobScoreTwo = affiliate.affiliateScore(2, bobId);
        (uint32 topBefore,) = affiliate.affiliateTop(1);
        assertEq(topBefore, aliceId, "the stored leader of level 1 is alice");
        uint256 aliceReceived = sdgnrs.balanceOf(alice);

        // After the request and before the word: purchases through bob's code that would beat
        // alice's lead, and bob's claim.
        for (uint256 i; i < 12; ++i) _buyWithCode(CODE_BOB);
        vm.prank(bob);
        game.claimAffiliateDgnrs(uint32(0));

        assertGt(affiliate.affiliateScore(2, bobId), bobScoreTwo, "the late purchases scored on the next level");
        assertGt(affiliate.affiliateScore(2, bobId), aliceScoreOne, "fixture: the late score would beat alice's lead");
        assertEq(affiliate.affiliateScore(1, bobId), bobScoreOne, "level 1 scores of bob are frozen");
        assertEq(affiliate.affiliateScore(1, aliceId), aliceScoreOne, "level 1 scores of alice are frozen");
        assertEq(affiliate.totalAffiliateScore(1), totalOne, "level 1 total is frozen");
        (uint32 topAfter,) = affiliate.affiliateTop(1);
        assertEq(topAfter, aliceId, "the leader of level 1 does not change");
        assertEq(sdgnrs.balanceOf(alice), aliceReceived, "alice's reward does not change");

        // The word arrives; no second reward is paid for level 1 and the leader stays alice.
        vm.recordLogs();
        _finishTheDay();
        (,,, uint256 laterRewards) = _readRewardEvents(1);
        assertEq(laterRewards, 0, "no second level 1 reward");
        (uint32 topFinal,) = affiliate.affiliateTop(1);
        assertEq(topFinal, aliceId, "the leader of level 1 is still alice after the word");
        assertEq(affiliate.affiliateScore(1, bobId), bobScoreOne, "level 1 scores of bob stay frozen through the day");
        assertEq(affiliate.totalAffiliateScore(1), totalOne, "level 1 total stays frozen through the day");
    }

    /// @dev Reward and pot events of `lvl` among the recorded logs (the log buffer is drained).
    function _readRewardEvents(uint24 lvl)
        private
        returns (address top, uint256 paid, uint256 allocation, uint256 rewards)
    {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == TOP_REWARD_SIG && uint256(logs[i].topics[2]) == lvl) {
                top = address(uint160(uint256(logs[i].topics[1])));
                paid = abi.decode(logs[i].data, (uint256));
                ++rewards;
            } else if (logs[i].topics[0] == ALLOCATED_SIG && uint256(logs[i].topics[1]) == lvl) {
                allocation = abi.decode(logs[i].data, (uint256));
            }
        }
    }
}
