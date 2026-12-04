// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {PromotionIntervalFixture} from "./helpers/PromotionIntervalFixture.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {QaSlots} from "../helpers/QaSlots.sol";
import {GameSlotKeys} from "../helpers/GameSlots.sol";
import {BitPackingLib} from "../../contracts/libraries/BitPackingLib.sol";

/// @notice The level-quest streak gate uses the Game's reader rule at the level the account's
///         units were recorded at: a stored streak of 5 or more that has lapsed for the Game's
///         readers does not complete the level quest. Full protocol on a real last purchase day
///         (PromotionIntervalFixture); the account's streak pair and the level-quest type are set
///         directly.
contract LevelQuestGateTest is PromotionIntervalFixture {
    /// @dev An account with stored streak 10 through `lastCompleted` buys the MINT_ETH level
    ///      quest's whole target (ten tickets at level + 1's price) on the last purchase day.
    function _buyLevelQuestTarget(uint24 lastCompleted, uint24 readerStreak) private returns (uint32 id) {
        _seedStandard();
        address p = _newActor("levelQuest");
        id = _giveWalletId(p);
        _setStreak(id, lastCompleted, 10);
        _toLastPurchaseDay();
        _setLevelQuest(QT_MINT_ETH);
        assertEq(_routed(), CLOSING, "non-vacuity: purchase phase, buys route to level + 1");
        (,, uint24 shown) = game.ethMintStats(p);
        assertEq(shown, readerStreak, "non-vacuity: the Game's readers at the routed level");
        _buyTickets(p, 10);
        uint256 packed = game.mintPackedOfId_g5372(id);
        assertEq((packed >> BitPackingLib.LEVEL_UNITS_LEVEL_SHIFT) & BitPackingLib.MASK_24, CLOSING,
            "non-vacuity: the units were recorded at the routed level");
        assertGe(uint128(_levelQuestState(id) >> 24), 10 * _price(CLOSING),
            "non-vacuity: the level-quest progress reached its target");
    }

    function test_LapsedStreakDoesNotCompleteTheLevelQuestInAPurchasePhase() public {
        // Last completed level 127: the readers' run lapsed once level 129 is the routed level.
        uint32 id = _buyLevelQuestTarget(BASE - 1, 0);
        assertEq((_levelQuestState(id) >> LQ_COMPLETED_BIT) & 1, 0, "a lapsed run does not complete the level quest");
    }

    function test_LiveStreakCompletesTheLevelQuestInAPurchasePhase() public {
        uint32 id = _buyLevelQuestTarget(BASE, 10);
        assertEq((_levelQuestState(id) >> LQ_COMPLETED_BIT) & 1, 1, "a live run completes the level quest");
    }

    /// @notice In the interval a buy is charged at the promoted level's price, but the level
    ///         quest in force is level + 1's: ten tickets of the promoted level are half its
    ///         MINT_ETH target and ten more complete it.
    function test_IntervalPurchaseLevelQuestPricesAtTheNextLevel() public {
        _seedStandard();
        address p = _newActor("intervalLevelQuest");
        uint32 id = _giveWalletId(p);
        _setStreak(id, BASE, 10);
        _toInterval();
        _setLevelQuest(QT_MINT_ETH);
        assertEq(game.mintPrice(), _price(CLOSING), "non-vacuity: buys are charged at the promoted level");
        _buyTickets(p, 10);
        uint256 lq = _levelQuestState(id);
        assertEq(uint128(lq >> 24), 10 * _price(CLOSING), "non-vacuity: the buy's spend is the level-quest progress");
        assertEq((lq >> LQ_COMPLETED_BIT) & 1, 0, "the target is ten tickets at level + 1's price");
        _buyTickets(p, 10);
        lq = _levelQuestState(id);
        assertEq(uint128(lq >> 24), 10 * _price(NEXT), "non-vacuity: progress reached ten tickets at level + 1's price");
        assertEq((lq >> LQ_COMPLETED_BIT) & 1, 1, "the level quest completes at that target");
    }
}

/// @notice The purchase quest handler returns the streak after the action: a purchase that
///         completes the level quest when that day's primary is already complete returns the
///         streak including the level-quest bonus. Called at the quests contract as the Game.
contract PurchaseQuestStreakReturnTest is DeployProtocol {
    uint8 private constant QT_MINT_ETH = 1;
    uint8 private constant QT_DEG_ETH = 7;
    uint256 private constant OFF_STREAK = 9;
    uint256 private price;

    function setUp() public {
        _deployProtocol();
        (,,,, price) = game.purchaseInfo_g1027();
    }

    /// @dev Switch the level quest type and bump its version, as a roll does.
    function _setLevelQuest(uint8 qt) private {
        uint256 w = uint256(vm.load(address(quests), bytes32(QaSlots.ACTIVE)));
        uint256 version = uint24(w >> 136) + 1;
        w = (w & ~(uint256(0xffffffff) << 128)) | (uint256(qt) << 128) | ((version & 0xffffff) << 136);
        vm.store(address(quests), bytes32(QaSlots.ACTIVE), bytes32(w));
    }

    /// @dev Publish `day` with slot 0 MINT_ETH and slot 1 `slot1Type`, and move the logical day.
    function _setDaily(uint24 day, uint8 slot1Type) private {
        uint256 w = uint256(vm.load(address(quests), bytes32(QaSlots.ACTIVE)));
        uint256 rec0 = uint256(day) | (uint256(QT_MINT_ETH) << 24);
        uint256 rec1 = uint256(day) | (uint256(slot1Type) << 24);
        w = (w & ~uint256(type(uint128).max)) | rec0 | (rec1 << 64);
        vm.store(address(quests), bytes32(QaSlots.ACTIVE), bytes32(w));
        _setRequestedFixtureDay(day);
    }

    /// @dev A mint word passing the level-quest gates: 400 units at level + 1, a live streak of
    ///      `streak` through level + 1.
    function _eligible(address key, uint24 streak) private {
        uint24 next = game.currentLvl() + 1;
        uint256 w = (uint256(next) << BitPackingLib.LEVEL_UNITS_LEVEL_SHIFT)
            | (uint256(400) << BitPackingLib.LEVEL_UNITS_SHIFT)
            | (uint256(streak) << BitPackingLib.LEVEL_STREAK_SHIFT)
            | (uint256(next) << BitPackingLib.MINT_STREAK_LAST_COMPLETED_SHIFT);
        vm.store(address(game), GameSlotKeys.mintPacked(key), bytes32(w));
    }

    function _questStreak(uint32 id) private view returns (uint256) {
        uint256 word = uint256(vm.load(address(quests), keccak256(abi.encode(uint256(id), QaSlots.STATE))));
        return (word >> (OFF_STREAK * 8)) & 0xffff;
    }

    function _levelQuestCompleted(uint32 id) private view returns (bool) {
        uint256 word = uint256(vm.load(address(quests), keccak256(abi.encode(uint256(id), QaSlots.LEVEL))));
        return (word >> 152) & 1 == 1;
    }

    function _purchase(uint32 id, uint256 spend) private returns (uint32 streak, bool completed) {
        uint24 day = _fixtureGameDay();
        vm.prank(address(game));
        (,, streak, completed,) = quests.handlePurchase_g23478(day, id, spend, 0, 0, price, price);
    }

    function test_PurchaseCompletingTheLevelQuestAfterThePrimaryReturnsTheBonusStreak() public {
        address o = makeAddr("levelQuestReturn");
        uint32 id = _giveWalletId(o);
        _eligible(o, 5);
        _setLevelQuest(QT_MINT_ETH);
        _setDaily(20, QT_DEG_ETH);

        (uint32 afterPrimary, bool primaryDone) = _purchase(id, price);
        assertTrue(primaryDone, "non-vacuity: the first purchase completed the day's primary");
        assertFalse(_levelQuestCompleted(id), "non-vacuity: the level quest is still open");
        assertEq(afterPrimary, _questStreak(id));

        (uint32 returned, bool completed) = _purchase(id, 10 * price);
        assertFalse(completed, "non-vacuity: no daily quest completed in this call");
        assertTrue(_levelQuestCompleted(id), "non-vacuity: this purchase completed the level quest");
        assertEq(_questStreak(id), uint256(afterPrimary) + 5, "non-vacuity: the level-quest bonus was credited");
        assertEq(returned, _questStreak(id), "the returned streak includes the level-quest bonus");
    }
}
