// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {JackpotBucketLib} from "../../contracts/libraries/JackpotBucketLib.sol";
import {Vm} from "forge-std/Vm.sol";
import {GoldenTicketFixture} from "./GoldenTicketArmResolve.t.sol";

/// @notice The armed flag at bit 189 must resolve both even and odd winner IDs.
/// A parity mutation reading bit zero must not substitute for the independent flag.
contract GoldenTicketArmedBitParity is GoldenTicketFixture {
    /// @dev Odd base selects even IDs: reserve ID 1, then interleave one unused ID per holder.
    /// Even base starts at ID 1 and interleaves the same way, yielding only odd candidates.
    function _seedSingles(uint256 word, uint160 base) internal {
        if (base & 1 != 0) h.seedWallet(address(0xF00D));
        for (uint8 i; i < 4; ++i) {
            uint8 trait = JackpotBucketLib.getRandomTraits(word)[i];
            h.seedBucket(LVL, trait, 1, base + uint160(i) * 100);
            h.seedWallet(address(uint160(0xF000) + uint160(i)));
        }
    }

    function _resolves(uint160 base) internal returns (bool found, uint32 winner) {
        uint256 arm = wordFor([7, 7, 7, 7], [1, 2, 3, 4], 0xA11CE);
        _seedSingles(arm, base);
        h.runDailyJackpot(true, LVL, arm, gasleft());
        uint256 g = h.goldenTicketRaw();
        assertEq((g >> 189) & 1, 1, "armed");
        winner = uint32(g);

        h.setDailyIdx(ARM_IDX + 1);
        vm.recordLogs();
        h.runDailyJackpot(true, LVL, wordFor([1, 2, 3, 4], [1, 2, 3, 4], 0xBEEF), gasleft());
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == GOLDEN_TICKET_WIN) found = true;
        }
        assertEq((h.goldenTicketRaw() >> 189) & 1, 0, "the arm is spent by the resolve");
    }

    function test_evenIdWinnerStillResolves() public {
        (bool found, uint32 winner) = _resolves(0x1001);
        assertEq(winner & 1, 0, "fixture: the armed winner ID is even");
        assertTrue(found, "an even-ID winner's ticket resolves on the next board");
    }

    function test_oddIdWinnerResolves() public {
        (bool found, uint32 winner) = _resolves(0x1000);
        assertEq(winner & 1, 1, "fixture: the armed winner ID is odd");
        assertTrue(found, "an odd-ID winner's ticket resolves on the next board");
    }
}
