// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {QuestProbe} from "../helpers/QuestProbe.sol";
import {PlayerQuestView} from "../../contracts/interfaces/IDegenerusQuests.sol";

/// @notice Quest-streak sync rules on the deployed DegenerusQuests, driven through its gated
///         entry points as each caller reaches them:
///         - a foil purchase scores a streak above the floor as it stands;
///         - an afking handback is what the streak readers show on a day already synced;
///         - a zero streak spends no shield on missed days.
///         Quest days and Game days are published through QuestProbe.
contract QuestStreakSyncRulesTest is QuestProbe {
    // PlayerQuestState byte offsets.
    uint256 private constant OFF_LAST_SYNC = 6;
    uint256 private constant OFF_STREAK = 9;
    uint256 private constant OFF_BASE_STREAK = 11;
    uint256 private constant OFF_SHIELD = 25;

    uint8 private constant QT_DEG_ETH = 7;

    bytes32 private constant E_SHIELD_USED = keccak256("QuestStreakShieldUsed(uint32,uint16,uint16,uint24)");
    bytes32 private constant E_RESET = keccak256("QuestStreakReset(uint32,uint24,uint24)");

    uint256 private price;

    function setUp() public {
        _deployProtocol();
        (,,,, price) = game.purchaseInfo_g1027();
    }

    // =====================================================================
    // Helpers
    // =====================================================================

    /// @dev A funded mint of one ticket price on the live quest day: completes the primary.
    function _primary(uint32 id) private {
        _as(
            address(game),
            abi.encodeCall(quests.handlePurchase_g23478, (_fixtureGameDay(), id, price, 0, 0, price, price))
        );
    }

    /// @dev A flip stake far below any target: runs the day's sync and completes nothing.
    function _touch(uint32 id) private {
        _as(address(coinflip), abi.encodeCall(quests.handleFlip_g217, (id, 1, _fixtureGameDay())));
    }

    function _bonus(uint32 id, uint16 amount) private {
        _as(address(game), abi.encodeCall(quests.awardQuestStreakBonus, (id, amount, _fixtureGameDay())));
    }

    /// @dev The foil handler as the Game calls it for a pack of ten ticket prices; returns the
    ///      score-basis streak, which is at least the foil floor of 12.
    function _foil(uint32 id) private returns (uint32 snapshot) {
        bytes memory ret =
            _as(address(game), abi.encodeCall(quests.handleFoilPurchase, (id, price * 10, 0, 0, price, price)));
        (,,, snapshot,) = abi.decode(ret, (uint256, uint8, bool, uint32, bool));
    }

    // =====================================================================
    // Foil score basis on a live quest day
    // =====================================================================

    /// @dev A streak below the floor scores the floor: the pack raises its score basis to 12.
    function test_FoilScoreBasisBelowTheFloorIsTheFloor() public {
        uint32 id = _giveWalletId(makeAddr("foilBelowFloor"));
        _setDaily(20, QT_DEG_ETH);
        _bonus(id, 3);

        assertEq(_foil(id), 12, "the score basis is the streak raised to the floor");
        assertGe(_field(id, OFF_STREAK, 16), 12, "floored");
    }

    /// @dev A streak above the floor is the score basis as it stands: the floor never lowers or
    ///      raises it, and the stored streak keeps its value.
    function test_FoilScoreBasisAboveTheFloorIsTheStreakItself() public {
        uint32 id = _giveWalletId(makeAddr("foilAboveFloor"));
        _setDaily(20, QT_DEG_ETH);
        _bonus(id, 20);
        _setDaily(21, QT_DEG_ETH); // the next day: day 21's snapshot carries the bonus

        assertEq(_foil(id), 20, "a streak above the floor is the score basis unchanged");
        assertGe(_field(id, OFF_STREAK, 16), 20, "the floor never lowers a higher streak");
    }

    // =====================================================================
    // Afking handback on a day already synced
    // =====================================================================

    /// @dev A run that ends on a day the account already synced hands its streak to the streak
    ///      readers at once, on a later day of the run and on its start day alike.
    function test_FinalizeAfkingHandsTheStreakToTheDaySnapshot() public {
        uint32 id = _giveWalletId(makeAddr("handbackLaterDay"));
        _setDaily(20, QT_DEG_ETH);
        _as(address(game), abi.encodeCall(quests.beginAfking, (id, 20)));
        _setDaily(21, QT_DEG_ETH);
        _touch(id); // syncs day 21 while the manual streak is dormant at zero
        assertEq(_field(id, OFF_LAST_SYNC, 24), 21);
        assertEq(_field(id, OFF_BASE_STREAK, 16), 0);

        _as(address(game), abi.encodeCall(quests.finalizeAfking, (id, 200, 21)));
        assertEq(_field(id, OFF_STREAK, 16), 200, "handed back");
        assertEq(quests.effectiveBaseStreak(id), 200, "readers see the handback the same day");
        (uint32 eff, bool afk) = quests.effectiveBaseStreakAndAfking_g1521(id, 21);
        assertEq(eff, 200, "the Game-side read agrees");
        assertFalse(afk);
        PlayerQuestView memory v = quests.getPlayerQuestView(id);
        assertEq(v.baseStreak, 200, "the view agrees");
        _setDaily(22, QT_DEG_ETH);
        assertEq(quests.effectiveBaseStreak(id), 200, "and the next day");

        // Start day: beginAfking syncs the day on the pre-run streak; the handback replaces it.
        uint32 sid = _giveWalletId(makeAddr("handbackStartDay"));
        _as(address(game), abi.encodeCall(quests.beginAfking, (sid, 22)));
        assertEq(_field(sid, OFF_LAST_SYNC, 24), 22);
        _as(address(game), abi.encodeCall(quests.finalizeAfking, (sid, 6, 22)));
        assertEq(quests.effectiveBaseStreak(sid), 6, "start-day handback shows at once");
    }

    // =====================================================================
    // Shields and a zero streak
    // =====================================================================

    /// @dev Missed days spend no shield while the streak is zero and are not billed again later;
    ///      once a streak exists, a miss spends one shield as before.
    function test_ZeroStreakSpendsNoShieldOnMissedDays() public {
        uint32 id = _giveWalletId(makeAddr("zeroStreakShields"));
        _setDaily(10, QT_DEG_ETH);
        _primary(id); // streak 1, anchor day 10
        _setDaily(13, QT_DEG_ETH);
        _touch(id); // days 11 and 12 missed with no shield: reset
        assertEq(_field(id, OFF_STREAK, 16), 0, "fixture: the streak lapsed");
        _as(address(game), abi.encodeCall(quests.awardQuestStreakShield, (id, 3)));
        _setDaily(16, QT_DEG_ETH);

        vm.recordLogs();
        _touch(id); // days 13 to 15 missed on a zero streak
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_field(id, OFF_LAST_SYNC, 24), 16, "synced");
        assertEq(_field(id, OFF_SHIELD, 8), 3, "a zero streak spends no shield");
        assertEq(_countTopic(logs, E_SHIELD_USED, id), 0);
        assertEq(_countTopic(logs, E_RESET, id), 0);

        _primary(id); // day 16: streak 1, anchor day 16
        assertEq(_field(id, OFF_STREAK, 16), 1);
        assertEq(_field(id, OFF_SHIELD, 8), 3, "the earlier misses are not billed again");
        _setDaily(18, QT_DEG_ETH);

        vm.recordLogs();
        _primary(id); // day 17 missed on a live streak
        logs = vm.getRecordedLogs();
        assertEq(_countTopic(logs, E_SHIELD_USED, id), 1, "one shield for the one miss");
        assertEq(_field(id, OFF_SHIELD, 8), 2);
        assertEq(_field(id, OFF_STREAK, 16), 2, "streak kept and credited");
    }
}
