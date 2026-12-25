// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {EntropyLib} from "./libraries/EntropyLib.sol";
import {RngTags} from "./libraries/RngTags.sol";

import {Craps} from "./Craps.sol";
import {FlipRoundLib} from "./libraries/FlipRoundLib.sol";
import {CrapsCustomTerms} from "./CrapsCustomTerms.sol";

/// @notice Stateless engine component: inherited by CrapsBattle in the combined (Glamsterdam) profile,
///         deployed separately in the default EIP-170 profile.
/// @dev External entry points remain pure/view for independent STATICCALL consumers.
contract CrapsEngine is Craps, CrapsCustomTerms {
    /// @notice Validate and pack a custom table's immutable definition.
    function customDefinition(uint32 played, uint8 bankMult, uint16 goalMult, uint24 stakeUnits, uint40 closeTime, bool multiEntry, uint16 highRollerMult) public view returns (uint256)
    {
        return _customDefinition(played, bankMult, goalMult, stakeUnits, closeTime, multiEntry, highRollerMult);
    }

    /// @notice Play one slip to its stop.
    /// @param packedChips  The slip's named chips, ten three-bit legs, the dark side last.
    /// @param chipFlip     Whole FLIP per chip at this slot.
    /// @param scatterHash  The seat-keyed draw that throws the unnamed chips.
    /// @param scatterCount How many of the ten chips the dice place.
    /// @param seed         The window's shooter seed.
    /// @param bankroll     Starting bankroll in internal sub-units (10^18 per whole FLIP).
    /// @param goal         Goal in the same internal sub-units.
    /// @param salt         The seat key, which seasons the survival coin.
    /// @param boost        The shooter-boost terms, zero for a custom battle.
    /// @return r The run; money fields retain internal sub-units for exact replay and scoring.
    function settleSlip(
        uint256 packedChips,
        uint256 chipFlip,
        uint256 scatterHash,
        uint256 scatterCount,
        bytes32 seed,
        uint256 bankroll,
        uint256 goal,
        uint256 salt,
        uint256 boost
    ) public pure returns (SlipResult memory r) {
        Bets memory board = _boardFrom(packedChips, chipFlip);
        _scatterInto(board, scatterHash, chipFlip, scatterCount);
        r = _settleSlip(board, seed, bankroll, goal, _MAX_SLIP_HANDS, _SLIP_ROLL_BUDGET, salt, boost);
    }

    /// @notice `settleSlip` with no goal, under the caller's shooter cap and roll budget. The
    ///         Decimator bounds its runs this way. Both are clamped to the engine's own limits.
    /// @param bounds The shooter cap in the low 16 bits and the roll budget above them. A budget
    ///        under `_MAX_ROLLS` is exact: the run stops at that many rolls, and chips still on
    ///        the table in the cut hand count at face value when the high point is sampled.
    function settleSlipBounded(
        uint256 packedChips,
        uint256 chipFlip,
        uint256 scatterHash,
        uint256 scatterCount,
        bytes32 seed,
        uint256 bankroll,
        uint256 salt,
        uint256 boost,
        uint256 bounds
    ) public pure returns (SlipResult memory r) {
        uint256 cap = bounds & 0xFFFF;
        uint256 rollBudget = bounds >> 16;
        if (cap > _MAX_SLIP_HANDS) cap = _MAX_SLIP_HANDS;
        if (rollBudget > _SLIP_ROLL_BUDGET) rollBudget = _SLIP_ROLL_BUDGET;
        Bets memory board = _boardFrom(packedChips, chipFlip);
        _scatterInto(board, scatterHash, chipFlip, scatterCount);
        r = _settleSlip(board, seed, bankroll, 0, cap, rollBudget, salt, boost);
    }

    /// @notice Full normal battle settlement, shared by paid and awarded entries.
    /// @dev Inputs and returned money fields are whole FLIP. The simulation retains 10^18
    ///      sub-units through every hand; bankrollIn becomes the rounded payment and unitsPlayed
    ///      becomes the unscaled merit rank. Ranking precedes conversion of the receipt.
    ///      Every seat of a field throws the same dice. A paid entry in a day-derived window
    ///      (`bound` below 2^40), where a wallet holds at most one paid seat, salts its board
    ///      scatter and survival coin with the bet word's owner field. An awarded entry, and any
    ///      entry in a custom battle, keys both to a 160-bit hash of its own bet id rather than
    ///      its wallet, so repeat seats of one wallet stay separate runs. Every field uses the
    ///      shared 600-roll between-shooter budget and 1,111-roll absolute ceiling.
    ///
    ///      Compact header: owner32, chips30, boon3, high6 (bit 71 unused), then the derived
    ///      awarded bit.
    function settleBattle(uint256 betId, uint256 header, uint256 chipFlip, uint256 bankroll,
        uint256 goal, uint48 bound, uint256 field, uint256 word) public pure returns (SlipResult memory r)
    {
        return _settleBattle(betId, header, chipFlip, bankroll, goal, bound, field, word);
    }

    /// @dev `settleBattle` off a dice table shared by the seats of one field (one word, one bound).
    /// @param table The bound in bits 0..47, above it the memory address of the table (`_settleSlip`), zero for none.
    function _settleBattle(uint256 betId, uint256 header, uint256 chipFlip, uint256 bankroll,
        uint256 goal, uint256 table, uint256 field, uint256 word) internal pure returns (SlipResult memory r)
    {
        uint256 bound = uint48(table);
        uint256 key = header >> 72 == 0 && bound < 1 << 40
            ? uint32(header)
            : uint160(EntropyLib.hash3(RngTags.CRAPS_BET_KEY, word, betId));
        uint256 chips = (header >> 32) & 0x3fffffff;
        // Ten three-bit counts, summed in pairs and then across the five six-bit sums.
        uint256 placed = (chips & 0x071C71C7) + ((chips >> 3) & 0x071C71C7);
        unchecked {
            placed = (placed & 63) + ((placed >> 6) & 63) + ((placed >> 12) & 63) + ((placed >> 18) & 63) + (placed >> 24);
        }
        bytes32 seed = bytes32(EntropyLib.hash3(RngTags.CRAPS_DICE, word, bound));
        uint256 boost;
        if (bound < 1 << 40) {
            boost = _shooterBoostTerms(placed);
            uint256 n = field >> 64;
            if (n != 0) {
                uint256 seat = uint64(field);
                if (seat == 0) seat = uint64(betId);
                uint256 offset = (seat + n - 1 - (EntropyLib.hash2(RngTags.CRAPS_SHOOTER, uint256(seed)) % n)) % n;
                if (offset < _MAX_SLIP_HANDS) boost |= (offset + 1) << _BOOST_TURN_SHIFT;
            }
        }
        Bets memory board = _boardFrom(chips, chipFlip);
        _scatterInto(board, EntropyLib.hash3(RngTags.CRAPS_BOARD, word, key), chipFlip, 10 - placed);
        r = _settleSlip(board, seed, bankroll * FLIP, goal * FLIP,
            _MAX_SLIP_HANDS | (_SLIP_ROLL_BUDGET << _LIM_ROLLS_SHIFT) | ((table >> 48) << _LIM_DICE_SHIFT), key, boost);
        r.unitsPlayed = _rankOf(r);
        // Sub-FLIP dust is dropped before the hundreds rounding; the run above keeps fractions so
        // affordability, goals and escalated payouts stay exact.
        r.bankrollOut /= FLIP;
        r.peakBankroll /= FLIP;
        uint256 paid = r.stop == SlipStop.Bust ? 0 : r.bankrollOut;
        r.bankrollIn = paid > FlipRoundLib.FLIP_ROUND_THRESHOLD
            ? FlipRoundLib.roundFlipToHundreds(paid, EntropyLib.hash3(RngTags.CRAPS_ROUND, word, betId))
            : paid;
    }

    /// @notice `settleBattle` reduced to the four words the table reads: the payment, the
    ///         scaled bankroll, the merit rank and the longest shared hand.
    function settleBattleCompact_g439244(uint256 betId, uint256 header, uint256 chipFlip, uint256 bankroll,
        uint256 goal, uint48 bound, uint256 field, uint256 word)
        external pure returns (uint256 paid, uint256 won, uint256 rank, uint256 hottestHand)
    {
        SlipResult memory r = settleBattle(betId, header, chipFlip, bankroll, goal, bound, field, word);
        return (r.bankrollIn, r.bankrollOut, r.unitsPlayed, r.hottestHand);
    }
}
