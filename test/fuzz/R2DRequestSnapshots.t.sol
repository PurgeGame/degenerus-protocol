// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {GnrusTicketHost, GnrusFlipSeeder} from "./GnrusFlipTickets.t.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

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

contract R2DAffiliateRequestSnapshots is DeployProtocol {
    bytes32 private constant TOP_REWARD_SIG = keccak256("AffiliateDgnrsReward(address,uint24,uint256)");
    bytes32 private constant ALLOCATED_SIG = keccak256("LevelDgnrsAllocated(uint24,uint256)");
    bytes32 private constant PRIZE_POOLS_SLOT = bytes32(GameSlots.PRIZE_POOLS_PACKED);
    uint256 private constant POOL_HALF_MASK = (uint256(1) << 128) - 1;
    bytes32 private constant CODE_ALICE = bytes32("R2DALICE");
    bytes32 private constant CODE_BOB = bytes32("R2DBOB");

    address private alice;
    address private bob;
    address private buyer;
    uint256 private buyerNonce;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        alice = makeAddr("r2d_alice");
        bob = makeAddr("r2d_bob");
        buyer = makeAddr("r2d_buyer");
        vm.deal(buyer, 50_000 ether);
        vm.deal(address(game), 100_000 ether);
        vm.prank(alice);
        affiliate.createAffiliateCode(CODE_ALICE, 0);
        vm.prank(bob);
        affiliate.createAffiliateCode(CODE_BOB, 0);
    }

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

    function _buyWithCode(bytes32 code) private {
        address who = address(uint160(0xA11C0000 + buyerNonce++));
        vm.deal(who, 5 ether);
        vm.prank(who);
        game.purchaseOrderFor{value: 1.01 ether}(
            0, 400, BoxOrderLib.boCustomFloor(1 ether), code, MintPaymentKind.DirectEth, false);
    }

    function _driveToTheLevelRequest() private {
        uint256 simTime = block.timestamp;
        for (uint256 day; day < 500 && game.currentLvl() < 1; ++day) {
            simTime += 1 days + 1;
            vm.warp(simTime);
            _seedNextPrizePool(500 ether);
            _buyTickets(4000);
            for (uint256 j; j < 80 && game.currentLvl() < 1; ++j) {
                _fulfillIfPending();
                (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
                if (!ok) break;
            }
        }
    }

    function _finishTheDay() private {
        for (uint256 j; j < 120; ++j) {
            _fulfillIfPending();
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }
        // The loop ends by completion: the day's chain is sealed, not stopped by an early revert.
        (bool complete,,) = game.dailySessionState();
        assertTrue(complete && !game.rngLocked(), "the day's chain completed after the word");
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

    function _seedNextPrizePool(uint256 targetNext) private {
        uint256 packed = uint256(vm.load(address(game), PRIZE_POOLS_SLOT));
        if ((packed & POOL_HALF_MASK) >= targetNext) return;
        vm.store(address(game), PRIZE_POOLS_SLOT, bytes32((packed & ~POOL_HALF_MASK) | targetNext));
    }

    function _buyTickets(uint256 qty) private {
        (,,, bool rngLocked_, uint256 priceWei) = game.purchaseInfo_g1027();
        if (rngLocked_ || game.gameOver()) return;
        uint256 cost = (priceWei * qty) / 400;
        if (cost == 0) return;
        vm.prank(buyer);
        try game.purchaseOrderFor{value: cost}(0, qty, 0, bytes32(0), MintPaymentKind.DirectEth, false) {} catch {}
    }

    function _fulfillIfPending() private {
        uint256 reqId = mockVRF.lastRequestId();
        if (reqId == 0) return;
        (,, bool fulfilled) = mockVRF.pendingRequests(reqId);
        if (fulfilled) return;
        uint256 randomWord = uint256(keccak256(abi.encode(block.timestamp, game.currentLvl(), reqId)));
        try mockVRF.fulfillRandomWords(reqId, randomWord) {} catch {}
    }
}
