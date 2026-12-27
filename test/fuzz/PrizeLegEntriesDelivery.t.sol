// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {DegenerusGameJackpotModule} from "../../contracts/modules/DegenerusGameJackpotModule.sol";

/// @title PrizeLegHarness -- exposes the whole-ticket to entries converter
/// @notice Adds an external pass-through to the internal converter the module inherits from
///         DegenerusGameStorage.
contract PrizeLegHarness is DegenerusGameJackpotModule {
    function exposedWholeTicketsToEntries(uint32 wholeTickets) external pure returns (uint32) {
        return wholeTicketsToEntries(wholeTickets);
    }
}

/// @title PrizeLegEntriesDelivery -- the converter behind the prize legs
/// @notice The Jackpot BAF roll and the Lootbox roll convert their post-Bernoulli whole-ticket
///         count with `wholeTicketsToEntries(w) = w << 2` before queueing into the entries-
///         denominated `entriesOwedPacked`. This suite checks, with no VRF:
///           1. the converter is exactly w*4 for representative and max-realistic w,
///              with no uint32 truncation at the upper edge;
///           2. the same over the whole realistic domain, fuzzed.
contract PrizeLegEntriesDelivery is Test {
    PrizeLegHarness internal h;

    /// @dev Max realistic whole-ticket count: scaledTickets is uint32-capped, so
    ///      whole = scaledTickets / TICKET_SCALE (=100) <= 4_294_967_295 / 100 = 42_949_672.
    uint32 internal constant MAX_REALISTIC_WHOLE = 42_949_672;

    function setUp() public {
        h = new PrizeLegHarness();
    }

    // =========================================================================
    // 1. Canonical converter: wholeTicketsToEntries(w) == w*4, no uint32 truncation
    // =========================================================================

    /// @notice The converter is exactly 4 entries per whole ticket across representative
    ///         counts and the max-realistic upper edge, which must not truncate at uint32.
    function testConverterEqualsTimesFourNoTruncation() public view {
        uint32[5] memory ws = [uint32(0), 1, 7, 1000, MAX_REALISTIC_WHOLE];
        for (uint256 i; i < ws.length; ++i) {
            uint32 w = ws[i];
            assertEq(
                h.exposedWholeTicketsToEntries(w),
                w * 4,
                "wholeTicketsToEntries(w) must equal w*4 (1 whole ticket = 4 entries)"
            );
        }
    }

    // =========================================================================
    // 2. Fuzz: no uint32 truncation across the whole realistic domain
    // =========================================================================

    /// @notice Over the entire realistic whole-ticket domain (<= 42_949_672) the converter
    ///         equals whole<<2 with no uint32 truncation.
    function testFuzz_ConverterNoTruncation(uint32 whole) public view {
        whole = uint32(bound(uint256(whole), 0, MAX_REALISTIC_WHOLE));
        uint256 entries = uint256(h.exposedWholeTicketsToEntries(whole));
        assertEq(
            entries,
            uint256(whole) << 2,
            "fuzz: converter == whole<<2 with no uint32 truncation"
        );
    }
}
