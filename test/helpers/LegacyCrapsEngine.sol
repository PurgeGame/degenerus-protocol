// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {RngTags} from "../../contracts/libraries/RngTags.sol";
import {EntropyLib} from "../../contracts/libraries/EntropyLib.sol";

import {Craps} from "../../contracts/Craps.sol";
import {FlipRoundLib} from "../../contracts/libraries/FlipRoundLib.sol";

/// @title LegacyCrapsEngine
/// @notice Test reference engine with the wide battle header: the owner field holds any
///         160-bit salt. Tests use it to settle a seat under an arbitrary salt (for example an
///         awarded entry's key) on the shared `Craps` slip code, and to check that the
///         production engine's compact header decodes to the same runs.
contract LegacyCrapsEngine is Craps {
    /// @notice Full normal battle settlement, shared by paid and awarded entries.
    /// @dev Inputs and returned money fields are whole FLIP. The simulation retains 10^18
    ///      sub-units through every hand; bankrollIn becomes the rounded payment and unitsPlayed
    ///      becomes the unscaled merit rank. Ranking precedes conversion of the receipt.
    ///      Every seat of a field throws the same dice. A paid entry salts its board scatter and
    ///      survival coin with the bet word's owner field. An awarded entry keys both to a 160-bit
    ///      hash of its own bet id rather than its wallet, so repeat awards to one wallet stay
    ///      separate runs. Every field uses the shared 600-roll
    ///      between-shooter budget and 1,111-roll absolute ceiling.
    function settleBattle(uint256 betId, uint256 header, uint256 chipFlip, uint256 bankroll,
        uint256 goal, uint48 bound, uint256 field, uint256 word) external pure returns (SlipResult memory r)
    {
        uint256 key = header >> 224 == 0
            ? uint160(header)
            : uint160(EntropyLib.hash3(RngTags.CRAPS_BET_KEY, word, betId));
        uint256 chips = (header >> 160) & 0x3fffffff;
        uint256 placed;
        for (uint256 i; i < 30; i += 3) placed += (chips >> i) & 7;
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
        r = _play(chips, chipFlip, EntropyLib.hash3(RngTags.CRAPS_BOARD, word, key),
            10 - placed, seed, bankroll * FLIP, goal * FLIP, key, boost);
        r.unitsPlayed = _rankOf(r);
        // The existing final-award policy discards sub-FLIP dust before its hundreds roll.
        // Retaining fractions above preserves affordability, goals and escalated payouts.
        r.bankrollOut /= FLIP;
        r.peakBankroll /= FLIP;
        uint256 paid = r.stop == SlipStop.Bust ? 0 : r.bankrollOut;
        r.bankrollIn = paid > FlipRoundLib.FLIP_ROUND_THRESHOLD
            ? FlipRoundLib.roundFlipToHundreds(paid, EntropyLib.hash3(RngTags.CRAPS_ROUND, word, betId))
            : paid;
    }

    function _play(
        uint256 packedChips,
        uint256 chipFlip,
        uint256 scatterHash,
        uint256 scatterCount,
        bytes32 seed,
        uint256 bankroll,
        uint256 goal,
        uint256 salt,
        uint256 boost
    ) private pure returns (SlipResult memory r) {
        Bets memory board = _boardFrom(packedChips, chipFlip);
        _scatterInto(board, scatterHash, chipFlip, scatterCount);
        r = _settleSlip(board, seed, bankroll, goal, _MAX_SLIP_HANDS, _SLIP_ROLL_BUDGET, salt, boost);
    }
}
