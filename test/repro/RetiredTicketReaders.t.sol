// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {DegenerusGameWhaleModule} from "../../contracts/modules/DegenerusGameWhaleModule.sol";
import {DegenerusGameJackpotModule} from "../../contracts/modules/DegenerusGameJackpotModule.sol";
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {BucketSeed} from "../helpers/BucketSeed.sol";
import {WalletSeed} from "../helpers/WalletSeed.sol";

contract RetiredWhaleHarness is DegenerusGameWhaleModule, WalletSeed {
    function seed(address deity, bool retired) external {
        for (uint8 i; i < 32; ++i) deityBySymbol[i] = _seedWallet(deity);
        _setTicketBufferLevel(retired ? 3 : 1);
    }
    function awarded(address player) external view returns (uint256) { return _halfPassesOf(player); }
}
contract RetiredJackpotHarness is DegenerusGameJackpotModule, BucketSeed {
    /// @dev One entry of every trait in the odd buffer: level 1's, or level 3's once it took over.
    function seed(address holder, bool retired) external {
        for (uint256 trait; trait < 256; ++trait) _seedBucket(retired ? 3 : 1, uint8(trait), holder, 1);
    }
    /// @dev Backed credit only: the registration sentinel (1 wei) is not a payout.
    function credited(address player) external view returns (uint256) {
        uint256 balance = _claimableOf(_walletIdOf(player));
        return balance > 1 ? balance - 1 : 0;
    }
}

contract RetiredTicketReadersTest is Test {
    address constant DEITY = address(0xDE17);
    address constant HOLDER = address(0xB0B);
    function test_RetiredWhaleTicketLegRejectsEmptyDeityBuckets() public {
        RetiredWhaleHarness h = new RetiredWhaleHarness();
        h.seed(DEITY, true);
        vm.expectRevert(DegenerusGameStorage.E.selector);
        h.awardWhalePass_g201599(1, 0, 2, 11);
        assertEq(h.awarded(DEITY), 0);
        h.seed(DEITY, false);
        h.awardWhalePass_g201599(1, 0, 2, 11);
        assertEq(h.awarded(DEITY), 2, "retirement guard must preserve a valid empty-deity draw");
    }
    function _terminalDraw(bool retired) private returns (uint256 paid, uint256 credited) {
        RetiredJackpotHarness h = new RetiredJackpotHarness();
        h.seed(HOLDER, retired);
        vm.prank(ContractAddresses.GAME);
        (, paid) = h.runTerminalJackpotWork(10 ether, 1, 11, gasleft());
        credited = h.credited(HOLDER);
    }
    function test_RetiredJackpotTerminalPaysNoEntryOfTheLevelThatTookOver() public {
        (uint256 paid, uint256 credited) = _terminalDraw(true);
        assertEq(paid, 0, "retired level: every quadrant settles unpaid");
        assertEq(credited, 0, "level 3's entries win nothing in level 1's draw");
        (paid, credited) = _terminalDraw(false);
        assertGt(paid, 0, "level 1's own entries win");
        assertEq(credited, paid);
    }
}
