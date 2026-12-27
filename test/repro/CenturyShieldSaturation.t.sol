// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {QuestStateSeed} from "../helpers/QuestStateSeed.sol";

/// @notice The century high-water is a uint8, so the milestone shields end at century 255 (streak
///         25,500). The 255th milestone still grants its shield; past it, a shield a missed day
///         consumed is not granted again. Full protocol; the quest state is seeded with vm.store
///         as a player last active on an earlier day.
contract CenturyShieldSaturation is QuestStateSeed {
    uint256 private price;

    function setUp() public {
        _deployProtocol();
        (,,,, price) = game.purchaseInfo_g1027();
        vm.warp(block.timestamp + 1 days);
        vm.deal(address(game), 5_000_000 ether);
        _finishSubscriptionWindow();
        assertEq(_questDay(), _fixtureGameDay(), "non-vacuity: today's quests are rolled");
    }

    function test_ConsumedShieldIsNotRefilledPastTheLastTrackedCentury() public {
        address p = makeAddr("longStreak");
        uint32 id = _giveWalletId(p);
        // Last active two days ago: exactly one missed day for a shield to absorb.
        _seedQuestState(id, _fixtureGameDay() - 2, 25_600, 255, 10);

        _buyOneTicket(p, price);

        assertGt(_streak(id), 25_600, "non-vacuity: a shield kept the streak and the primary completed");
        assertEq(_shields(id), 9, "the missed day consumed one shield and no milestone refilled it");
        assertEq(_highWater(id), 255, "the high-water stays at its last tracked century");
    }

    function test_SecondCompletionPastTheLastCenturyGrantsNothing() public {
        address p = makeAddr("longStreakTwice");
        uint32 id = _giveWalletId(p);
        // Active yesterday with a shield already spent: nothing is missed, nothing is owed.
        _seedQuestState(id, _fixtureGameDay() - 1, 26_500, 255, 4);

        _buyOneTicket(p, price);

        assertGt(_streak(id), 26_500, "non-vacuity: the primary completed");
        assertEq(_shields(id), 4, "a century past 255 grants no shield");
        assertEq(_highWater(id), 255);
    }

    function test_TheLastTrackedCenturyStillGrantsItsShield() public {
        address p = makeAddr("lastCentury");
        uint32 id = _giveWalletId(p);
        _seedQuestState(id, _fixtureGameDay() - 1, 25_499, 254, 3);

        _buyOneTicket(p, price);

        assertGe(_streak(id), 25_500, "non-vacuity: the completion reached century 255");
        assertEq(_shields(id), 4, "the 255th milestone grants its shield");
        assertEq(_highWater(id), 255);
    }

    function test_AStreakAlreadyPastTheLastCenturyGrantsItOnce() public {
        address p = makeAddr("jump");
        uint32 id = _giveWalletId(p);
        _seedQuestState(id, _fixtureGameDay() - 1, 25_700, 254, 3);

        _buyOneTicket(p, price);

        assertGt(_streak(id), 25_700, "non-vacuity: the primary completed");
        assertEq(_shields(id), 4, "one shield for the 255th century, none for the centuries past it");
        assertEq(_highWater(id), 255);
    }

    function test_AStreakBackUnderTheLastCenturyRearmsIt() public {
        address p = makeAddr("rearm");
        uint32 id = _giveWalletId(p);
        _seedQuestState(id, _fixtureGameDay() - 1, 25_450, 255, 3);

        _buyOneTicket(p, price);

        assertGt(_streak(id), 25_450, "non-vacuity: the primary completed");
        assertEq(_shields(id), 3, "no grant below the high-water");
        assertEq(_highWater(id), 254, "the high-water follows the streak down, so 25,500 is earned again");
    }
}
