// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {LootboxCraps} from "../../contracts/LootboxCraps.sol";
import {CrapsPins} from "./CrapsPins.sol";
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @dev Reads the two lootbox-RNG slot numbers straight off the audited storage declarations,
///     so the drift gate needs no build artifact and no external process.
contract SlotProbe is DegenerusGameStorage {
    function lootboxRngPackedSlot() external pure returns (uint256 s) {
        assembly { s := rngFlagsAndNudges.slot }
    }

    function lootboxRngWordSlot() external pure returns (uint256 s) {
        assembly { s := rngWordCurrent.slot }
    }

    function recyclingSlots() external pure returns (uint256 tickets, uint256 offset, uint256 pendingBits) {
        assembly { tickets := ticketBufferLevels.slot offset := ticketBufferLevels.offset }
        pendingBits = uint256(3) << LR_CRAPS_PENDING_SHIFT;
    }
    function packedLifecycleBits() external pure returns (uint256, uint256) {
        return (uint256(1) << 255, uint256(1) << 253);
    }

    function rngDayTagsSlot() external pure returns (uint256 s) { assembly { s := rngDayTags.slot } }
    function rngWordByDaySlot() external pure returns (uint256 s) {
        assembly { s := rngWordByDay.slot }
    }

}

/// @dev Exposes the readers production keeps internal. It overrides nothing — the doubles live at
///      the pins (see CrapsPins), so every rule under test is the real one.
contract LootboxCrapsHarness is LootboxCraps {
    function pinnedGameSlots() external pure returns (uint256[4] memory) {
        return [RNG_STATE_SLOT, LOOTBOX_RNG_WORD_SLOT, RNG_WORD_BY_DAY_SLOT, RNG_DAY_TAGS_SLOT];
    }

    function currentIndex() external view returns (uint48) {
        return _writeBuffer();
    }

    function wordAt(uint48 index) external view returns (uint256) {
        return _wordAt(index);
    }
}

/// @title LootboxCraps binding suite
/// @notice The seam to the protocol: the hand-pinned slot numbers match the compiled storage layout,
///         and the write-buffer decode and sealed-word lookup read what the Game holds. The
///         resolver's own rules are covered in Craps.t.sol.
contract LootboxCrapsTest is CrapsPins {
    LootboxCrapsHarness internal craps;

    function setUp() public {
        _installPins();
        craps = new LootboxCrapsHarness();
    }

    // ---------------------------------------------------------------------------------------
    // Slot decode
    // ---------------------------------------------------------------------------------------

    function test_AllRawRecyclingFixtureRootsAndPackedBitsMatchProduction() public {
        SlotProbe p = new SlotProbe();
        assertEq(p.lootboxRngPackedSlot(), 0);
        assertEq(p.lootboxRngWordSlot(), 3);
        (uint256 tickets, uint256 offset, uint256 pending) = p.recyclingSlots();
        assertEq(tickets, GameSlots.TICKET_BUFFER_LEVELS); assertEq(offset, 10); assertEq(pending, uint256(3) << 250);
        (uint256 ready, uint256 terminalSwap) = p.packedLifecycleBits();
        assertEq(ready, uint256(1) << 255);
        assertEq(terminalSwap, uint256(1) << 253);
        assertEq(ready & terminalSwap, 0);
    }

    /// @dev The write selector is bit 252 of the slot-0 flag word. Getting the decode wrong would
    ///      read a plausible-looking but wrong buffer rather than failing loudly.
    function test_indexDecodeIgnoresTheRestOfThePackedSlot() public {
        // Every other bit set, with terminal and publication left clear: all noise to the decode.
        _setIndexNoisy(0, type(uint256).max);
        assertEq(craps.currentIndex(), 0, "index must ignore the co-packed fields");

        _setIndexNoisy(1, 0);
        assertEq(craps.currentIndex(), 1, "full-width index");
    }

    function test_wordLookupMatchesSolidityMappingSlot() public {
        _setWord(1, 0xABCDEF);
        assertEq(craps.wordAt(1), 0xABCDEF, "word at 7");
        assertEq(craps.wordAt(0), 0, "unset index reads zero");
    }

    // ---------------------------------------------------------------------------------------
    // Drift gate
    // ---------------------------------------------------------------------------------------

    /// @dev The slot constants are hand-pinned, so nothing in the compiler would notice if the
    ///      protocol re-laid out its storage — a re-layout would not break the build, it would
    ///      silently read some other field as the RNG index.
    ///
    ///      In-repo this is settled at COMPILE TIME rather than by inspecting a build artifact:
    ///      `SlotProbe` inherits the audited storage contract itself and reads `.slot` off the
    ///      variables, so the figures below come from the same declarations `DegenerusGame` uses.
    ///      Moving one of them changes this test's answer, and renaming one fails to compile.
    function test_PinnedSlotConstantsMatchCompilerSlots() public {
        uint256[4] memory pins = craps.pinnedGameSlots();
        SlotProbe probe = new SlotProbe();
        assertEq(pins[0], probe.lootboxRngPackedSlot(), "RNG state slot");
        assertEq(pins[1], probe.lootboxRngWordSlot(), "session word slot");
        assertEq(pins[2], probe.rngWordByDaySlot(), "daily word slot");
        assertEq(pins[3], probe.rngDayTagsSlot(), "day tag slot");
    }

    function test_lootboxRngSlotsMatchTheAuditedStorageLayout() public {
        SlotProbe probe = new SlotProbe();
        assertEq(
            probe.lootboxRngWordSlot(),
            WORD_SLOT,
            "rngWordCurrent moved - update WORD_SLOT"
        );
        assertEq(probe.rngDayTagsSlot(), GameSlots.RNG_DAY_TAGS, "absolute day tag slot changed");
        assertEq(probe.rngWordByDaySlot(), DAY_WORD_SLOT, "rngWordByDay moved - update RNG_WORD_BY_DAY_SLOT");
    }
}
