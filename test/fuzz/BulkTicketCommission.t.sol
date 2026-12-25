// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {PriceLookupLib} from "../../contracts/libraries/PriceLookupLib.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {GameSlots, GameSlotKeys} from "../helpers/GameSlots.sol";
import {TicketQueueStorage} from "./helpers/TicketQueueStorage.sol";

/// @title BulkTicketCommission -- who pays the extra 5% on ten or more tickets.
/// @notice A ticket buy earns its buyer 10% of its value in FLIP, and 15% from ten tickets up. During
///         the 25% launch rate (affiliate levels 1-3) the extra 5% is new FLIP. After it, the fresh
///         ETH's part of the extra 5% comes out of that ETH's commission, so buyer and commission
///         together get 30% of fresh ETH whatever the size of the buy.
contract BulkTicketCommission is DeployProtocol {
    bytes32 private constant CODE = bytes32("BULKREF");
    uint256 private constant TICKET = 400;

    address private owner;
    uint32 private ownerId;
    uint256 private nonce;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        owner = makeAddr("bulk_owner");
        vm.prank(owner);
        affiliate.createAffiliateCode(CODE, 0);
        ownerId = game.walletIdOf_g3120(owner);
    }

    // ---- fresh ETH ----

    function test_LaunchLevelsKeepTheFullCommission() public {
        for (uint24 lvl; lvl <= 2; ++lvl) {
            _setLevel(lvl);
            (uint256 bonus, uint256 commission) = _buyFresh(10 * TICKET);
            assertEq(bonus, 1_500, "buyer: 15% of ten tickets");
            assertEq(commission, 2_500, "commission: the whole 25%");
        }
    }

    function test_AfterLaunchTheExtraFivePercentComesOutOfTheCommission() public {
        uint24[5] memory lvls = [uint24(3), 4, 9, 29, 98];
        for (uint256 i; i < lvls.length; ++i) {
            _setLevel(lvls[i]);
            (uint256 bonus, uint256 commission) = _buyFresh(10 * TICKET);
            assertEq(bonus, 1_500, "buyer keeps 15%");
            assertEq(commission, 1_500, "commission 15%, not 20%");
        }
    }

    function test_BelowTenTicketsNothingChanges() public {
        _setLevel(5);
        (uint256 bonus, uint256 commission) = _buyFresh(10 * TICKET - 1);
        assertEq(bonus, 999, "buyer: 10%, rounded down");
        assertEq(commission, 1_999, "commission: 20%, rounded down");
    }

    function test_OneBigBuyPaysTheSameTotalAsManySmallOnes() public {
        _setLevel(5);
        (uint256 bigBonus, uint256 bigCommission) = _buyFresh(50 * TICKET);
        uint256 smallTotal;
        for (uint256 i; i < 10; ++i) {
            (uint256 b, uint256 c) = _buyFresh(5 * TICKET);
            smallTotal += b + c;
        }
        assertEq(bigBonus + bigCommission, 15_000, "30% of 50 tickets");
        assertEq(smallTotal, bigBonus + bigCommission, "size of the buy moves no FLIP");
    }

    /// @dev Any size, any level after launch: the pair gets 30% of fresh ETH, less rounding. From 100
    ///      tickets a buy can also claim the biggest-buy record, which is not part of this split.
    function testFuzz_FreshTotalIsThirtyPercent(uint24 lvl, uint256 qty) public {
        lvl = uint24(bound(lvl, 3, 98));
        qty = bound(qty, 10 * TICKET, 100 * TICKET - 1);
        _setLevel(lvl);
        (uint256 bonus, uint256 commission) = _buyFresh(qty);
        uint256 value = qty * 1_000 / TICKET;
        assertLe(bonus + commission, value * 30 / 100 + 1, "no more than 30%");
        assertGe(bonus + commission + 3, value * 30 / 100, "no less than 30%");
        assertApproxEqAbs(commission, value * 15 / 100, 2, "commission is 15%");
    }

    /// @dev Buys of 100 to 5,000 tickets: 15% commission, and nothing above the 15% bonus for the
    ///      buyer but the record payment, which a second buy of the same size does not get.
    function testFuzz_VeryLargeBuysPayFifteenPercentCommission(uint24 lvl, uint256 qty) public {
        lvl = uint24(bound(lvl, 3, 98));
        qty = bound(qty, 100 * TICKET, 5_000 * TICKET);
        _setLevel(lvl);
        uint256 value = qty * 1_000 / TICKET;
        (, uint256 commission) = _buyFresh(qty);
        assertApproxEqAbs(commission, value * 15 / 100, 2, "record buy: commission is 15%");
        uint256 bonus;
        (bonus, commission) = _buyFresh(qty);
        assertApproxEqAbs(commission, value * 15 / 100, 2, "commission is 15%");
        assertApproxEqAbs(bonus, value * 15 / 100, 2, "no record: the bonus is 15%");
    }

    // ---- recycled ETH ----

    function test_RecycledEthKeepsItsFivePercent() public {
        _setLevel(5);
        uint256 cost = _cost(10 * TICKET);
        address who = _buyer();
        _seedClaimable(who, cost + 1);
        uint256 before = _score();
        vm.prank(who);
        game.purchaseOrderFor(0, 10 * TICKET, 0, CODE, MintPaymentKind.Claimable, false);
        assertEq(_score() - before, 500, "5% of ten tickets");
    }

    function test_MixedFundingOnlyCutsTheFreshPart() public {
        _setLevel(5);
        uint256 cost = _cost(10 * TICKET);
        address who = _buyer();
        _seedClaimable(who, cost);
        uint256 before = _score();
        vm.deal(who, cost);
        vm.prank(who);
        game.purchaseOrderFor{value: cost / 2}(0, 10 * TICKET, 0, CODE, MintPaymentKind.Combined, false);
        assertEq(_score() - before, 750 + 250, "15% of the fresh half, 5% of the recycled half");
    }

    // ---- the day before the final draw, luckboxes, kickback ----

    function test_BoostDayStillLosesExactlyFivePercent() public {
        _setLevel(5);
        _setBoostDay();
        (uint256 bonus, uint256 commission) = _buyFresh(10 * TICKET);
        assertEq(bonus, 1_500, "buyer keeps 15%");
        assertEq(commission, 2_500, "30% less 5%");
        (, commission) = _buyFresh(9 * TICKET);
        assertEq(commission, 2_700, "nine tickets keep the whole 30%");
    }

    function test_LevelThreeBoostDayLosesExactlyFivePercent() public {
        _setLevel(3);
        _setBoostDay();
        (, uint256 commission) = _buyFresh(10 * TICKET);
        assertEq(commission, 2_300, "28% less 5%");
    }

    function test_LastLaunchLevelKeepsTheWholeBoostedCommission() public {
        _setLevel(2);
        _setBoostDay();
        (, uint256 commission) = _buyFresh(10 * TICKET);
        assertEq(commission, 3_500, "25% raised by 7/5, no cut");
    }

    function test_KickbackIsAShareOfTheLowerCommission() public {
        bytes32 code = bytes32("BULKKICK");
        vm.prank(owner);
        affiliate.createAffiliateCode(code, 25);
        _setLevel(5);
        (uint256 bonus, uint256 commission) = _buy(10 * TICKET, code);
        assertEq(commission, 1_500, "the score counts the whole commission");
        assertEq(bonus, 1_500 + 375, "15% of the buy and a quarter of the commission");
    }

    function test_NoReferrerPaysTheVaultOrSdgnrsTheLowerCommission() public {
        _setLevel(5);
        uint256 cost = _cost(10 * TICKET);
        address who = _buyer();
        vm.deal(who, cost);
        uint256 before = affiliate.affiliateScore(6, 1) + affiliate.affiliateScore(6, 2);
        vm.prank(who);
        game.purchaseOrderFor{value: cost}(0, 10 * TICKET, 0, bytes32(0), MintPaymentKind.DirectEth, false);
        assertEq(affiliate.affiliateScore(6, 1) + affiliate.affiliateScore(6, 2) - before, 1_500);
    }

    function test_PrepaidEthCountsAsFresh() public {
        _setLevel(5);
        uint256 cost = _cost(10 * TICKET);
        address who = _buyer();
        uint32 id = _giveWalletId(who);
        vm.deal(who, cost);
        vm.prank(who);
        game.depositAfkingFunding{value: cost}(id);
        uint256 before = _score();
        vm.prank(who);
        game.purchaseOrderFor(0, 10 * TICKET, 0, CODE, MintPaymentKind.DirectEth, false);
        assertEq(_score() - before, 1_500, "15%, as with ETH sent along");
    }

    function test_CharityTicketDonorGetsThirtyPercentAtAnySize() public {
        _setLevel(5);
        address donor = _buyer();
        uint32 donorId = _giveWalletId(donor);
        vm.deal(donor, 100 ether);
        _gift(donor, 4 * TICKET);
        uint256 credit = coinflip.coinflipAmount(donor);
        uint256 score = affiliate.affiliateScore(6, donorId);
        _gift(donor, 10 * TICKET);
        assertEq(affiliate.affiliateScore(6, donorId) - score, 1_500, "commission 15%");
        assertEq(coinflip.coinflipAmount(donor) - credit, 3_000, "purchase bonus 15% and commission 15%");
    }

    function test_LuckboxesInTheSameBuyKeepTheirCommission() public {
        _setLevel(5);
        uint256 cost = _cost(10 * TICKET);
        uint256 box = 10 * PriceLookupLib.priceForLevel(6);
        address who = _buyer();
        vm.deal(who, cost + box);
        uint256 before = _score();
        vm.prank(who);
        game.purchaseOrderFor{value: cost + box}(0, 10 * TICKET, BoxOrderLib.boCustomFloor(box), CODE, MintPaymentKind.DirectEth, false);
        assertEq(_score() - before, 1_500 + 2_000, "tickets 15%, luckboxes 20%");
    }

    // ---- helpers ----

    /// @dev Buys with fresh ETH from a new wallet that has already done its quests for the day, so
    ///      its credit from the measured buy is the ticket bonus alone.
    function _buyFresh(uint256 qty) private returns (uint256 bonus, uint256 commission) {
        return _buy(qty, CODE);
    }

    function _buy(uint256 qty, bytes32 code) private returns (uint256 bonus, uint256 commission) {
        address who = _buyer();
        uint256 warm = _cost(4 * TICKET);
        uint256 cost = _cost(qty);
        vm.deal(who, warm + cost);
        vm.prank(who);
        game.purchaseOrderFor{value: warm}(0, 4 * TICKET, 0, code, MintPaymentKind.DirectEth, false);
        uint256 credit = coinflip.coinflipAmount(who);
        uint256 score = _score();
        vm.prank(who);
        game.purchaseOrderFor{value: cost}(0, qty, 0, code, MintPaymentKind.DirectEth, false);
        bonus = coinflip.coinflipAmount(who) - credit;
        commission = _score() - score;
    }

    function _gift(address donor, uint256 qty) private {
        uint256 cost = _cost(qty);
        vm.prank(donor);
        game.purchaseOrderFor{value: cost}(3, qty, 0, bytes32(0), MintPaymentKind.DirectEth, false);
    }

    function _buyer() private returns (address) {
        return address(uint160(0xB01C0000 + ++nonce));
    }

    function _score() private view returns (uint256) {
        return affiliate.affiliateScore(uint24(game.currentLvl()) + 1, ownerId);
    }

    function _cost(uint256 qty) private view returns (uint256) {
        (,,,, uint256 priceWei) = game.purchaseInfo_g1027();
        return priceWei * qty / TICKET;
    }

    function _setByte(uint256 offset, uint256 value, uint256 bits) private {
        uint256 word = uint256(vm.load(address(game), bytes32(0)));
        word = (word & ~(((uint256(1) << bits) - 1) << (offset * 8))) | (value << (offset * 8));
        vm.store(address(game), bytes32(0), bytes32(word));
    }

    /// @dev Reaching `lvl` means every level through it has drawn its queues, so they are retired.
    function _setLevel(uint24 lvl) private {
        TicketQueueStorage.retireCompleted(address(game), lvl);
        _setByte(GameSlots.LEVEL_OFFSET, lvl, 24);
    }

    /// @dev Jackpot phase, not turbo, one draw left before the final one.
    function _setBoostDay() private {
        _setByte(GameSlots.JACKPOT_PHASE_FLAG_OFFSET, 1, 8);
        _setByte(GameSlots.JACKPOT_COUNTER_OFFSET, 2, 8);
        _setByte(GameSlots.JACKPOT_FLAGS_OFFSET, 0, 8);
    }

    function _seedClaimable(address who, uint256 amount) private {
        uint32 id = _giveWalletId(who);
        bytes32 slot = GameSlotKeys.balances(id);
        vm.store(address(game), slot, bytes32((uint256(vm.load(address(game), slot)) >> 128 << 128) | amount));
        uint256 p = uint256(vm.load(address(game), bytes32(GameSlots.CLAIMABLE_POOL)));
        vm.store(address(game), bytes32(GameSlots.CLAIMABLE_POOL), bytes32((((p >> 128) + amount) << 128) | uint128(p)));
        vm.deal(address(game), address(game).balance + amount);
    }
}
