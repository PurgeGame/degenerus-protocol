// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {QaSlots} from "../helpers/QaSlots.sol";
import {DeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";

/// @notice The century high-water is a uint8, so the milestone shields end at century 255 (streak
///         25,500). The 255th milestone still grants its shield; past it, a shield a missed day
///         consumed is not granted again. Full protocol; the quest state is seeded with vm.store
///         as a player last active on an earlier day.
contract CenturyShieldSaturation is DeployProtocol {
    uint256 private constant QSTATE = QaSlots.STATE;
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
        _seed(id, _fixtureGameDay() - 2, 25_600, 255, 10);

        _buy(p);

        assertGt(_streak(id), 25_600, "non-vacuity: a shield kept the streak and the primary completed");
        assertEq(_shields(id), 9, "the missed day consumed one shield and no milestone refilled it");
        assertEq(_highWater(id), 255, "the high-water stays at its last tracked century");
    }

    function test_SecondCompletionPastTheLastCenturyGrantsNothing() public {
        address p = makeAddr("longStreakTwice");
        uint32 id = _giveWalletId(p);
        // Active yesterday with a shield already spent: nothing is missed, nothing is owed.
        _seed(id, _fixtureGameDay() - 1, 26_500, 255, 4);

        _buy(p);

        assertGt(_streak(id), 26_500, "non-vacuity: the primary completed");
        assertEq(_shields(id), 4, "a century past 255 grants no shield");
        assertEq(_highWater(id), 255);
    }

    function test_TheLastTrackedCenturyStillGrantsItsShield() public {
        address p = makeAddr("lastCentury");
        uint32 id = _giveWalletId(p);
        _seed(id, _fixtureGameDay() - 1, 25_499, 254, 3);

        _buy(p);

        assertGe(_streak(id), 25_500, "non-vacuity: the completion reached century 255");
        assertEq(_shields(id), 4, "the 255th milestone grants its shield");
        assertEq(_highWater(id), 255);
    }

    function test_AStreakAlreadyPastTheLastCenturyGrantsItOnce() public {
        address p = makeAddr("jump");
        uint32 id = _giveWalletId(p);
        _seed(id, _fixtureGameDay() - 1, 25_700, 254, 3);

        _buy(p);

        assertGt(_streak(id), 25_700, "non-vacuity: the primary completed");
        assertEq(_shields(id), 4, "one shield for the 255th century, none for the centuries past it");
        assertEq(_highWater(id), 255);
    }

    function test_AStreakBackUnderTheLastCenturyRearmsIt() public {
        address p = makeAddr("rearm");
        uint32 id = _giveWalletId(p);
        _seed(id, _fixtureGameDay() - 1, 25_450, 255, 3);

        _buy(p);

        assertGt(_streak(id), 25_450, "non-vacuity: the primary completed");
        assertEq(_shields(id), 3, "no grant below the high-water");
        assertEq(_highWater(id), 254, "the high-water follows the streak down, so 25,500 is earned again");
    }

    // ---- helpers ----

    /// @dev PlayerQuestState: the three day fields [0:72], streak [72:88], baseStreak [88:104],
    ///      century high-water [104:112], shields [200:208].
    function _seed(uint32 id, uint24 day, uint16 streak, uint8 highWater, uint8 shields) private {
        uint256 w = uint256(day) | (uint256(day) << 24) | (uint256(day) << 48)
            | (uint256(streak) << 72) | (uint256(streak) << 88)
            | (uint256(highWater) << 104) | (uint256(shields) << 200);
        vm.store(ContractAddresses.QUESTS, _qslot(id), bytes32(w));
    }

    function _buy(address p) private {
        vm.deal(p, p.balance + price);
        vm.prank(p);
        game.purchaseOrderFor{value: price}(0, 400, 0, bytes32(0), MintPaymentKind.DirectEth, false);
    }

    function _qslot(uint32 id) private pure returns (bytes32) {
        return keccak256(abi.encode(uint256(id), QSTATE));
    }

    function _q(uint32 id) private view returns (uint256) {
        return uint256(vm.load(ContractAddresses.QUESTS, _qslot(id)));
    }

    function _shields(uint32 id) private view returns (uint256) { return (_q(id) >> 200) & 0xff; }
    function _highWater(uint32 id) private view returns (uint256) { return (_q(id) >> 104) & 0xff; }
    function _streak(uint32 id) private view returns (uint256) { return (_q(id) >> 72) & 0xffff; }

    function _questDay() private view returns (uint24) {
        return uint24(uint256(vm.load(ContractAddresses.QUESTS, bytes32(QaSlots.ACTIVE))));
    }
}
