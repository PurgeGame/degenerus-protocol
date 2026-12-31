// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

/// @dev Test-side encoders/decoders for the box purchase input that `purchase()`'s third
///      parameter carries — [quantity:7][kind:2][customUnits:21][quantityHigh:3], every bit at
///      or above 33 zero, kind 0 small / 1 medium / 2 large / 3 custom, custom units in 0.001 ETH — and for the
///      stored 85-bit queue entry (LB_* layout in DegenerusGameStorage), three per storage word.
///      One box type per purchase; a purchase appends entries of at most 50 boxes.
library BoxOrderLib {
    uint256 internal constant SCALE = 0.001 ether; // LB_VALUE_UNIT
    uint256 internal constant UNITS_MIN = 10; // BOX_CUSTOM_MIN_UNITS
    uint256 internal constant UNITS_MAX = 2_000_000; // LB_UNITS_MAX
    uint256 internal constant KIND_SMALL = 0;
    uint256 internal constant KIND_MED = 1;
    uint256 internal constant KIND_LARGE = 2;
    uint256 internal constant KIND_CUSTOM = 3;
    uint256 internal constant ENTRY_MASK = (uint256(1) << 85) - 1;
    uint256 internal constant SCORE_CODE_EXACT = 2042;
    uint256 internal constant SCORE_CODE_STEP = 14;
    uint256 internal constant SCORE_CAP = 30_000;

    // ---- purchase input ----

    /// @dev Raw input: `qty` boxes of `kind`, `units` per box for a custom (zero for presets).
    function boInput(uint256 kind, uint256 qty, uint256 units) internal pure returns (uint256) {
        return (qty & 127) | (kind << 7) | (units << 9) | ((qty >> 7) << 30);
    }

    /// @dev Boxes a raw input asks for.
    function boInputCount(uint256 input) internal pure returns (uint256) {
        return (input & 127) | ((input >> 30) << 7);
    }

    /// @dev One custom box of `wei_` (a whole number of 0.001 ETH, 0.01..2,000 ETH).
    function boCustom(uint256 wei_) internal pure returns (uint256) {
        return boCustoms(1, wei_);
    }

    /// @dev One custom box of `wei_` FLOORED to 0.001 ETH — for fuzz handlers whose generated
    ///      amounts are not aligned. Purchase overpay auto-credits to afking, so sending the
    ///      un-floored wei as value stays safe. Returns 0 (no box) below one unit; the contract
    ///      rejects a custom below 10 units like any other undersized input.
    function boCustomFloor(uint256 wei_) internal pure returns (uint256) {
        uint256 units = wei_ / SCALE;
        if (units == 0) return 0;
        return boInput(KIND_CUSTOM, 1, units);
    }

    /// @dev `n` custom boxes of `wei_` each.
    function boCustoms(uint256 n, uint256 wei_) internal pure returns (uint256) {
        require(wei_ % SCALE == 0 && wei_ / SCALE >= UNITS_MIN && wei_ / SCALE <= UNITS_MAX, "boCustoms: size");
        require(n != 0 && n <= 1000, "boCustoms: count");
        return boInput(KIND_CUSTOM, n, wei_ / SCALE);
    }

    /// @dev `n` small boxes (1x the purchase level's ticket price each).
    function boSmalls(uint256 n) internal pure returns (uint256) {
        require(n != 0 && n <= 1000, "boSmalls: count");
        return boInput(KIND_SMALL, n, 0);
    }

    /// @dev `n` medium boxes (5x).
    function boMeds(uint256 n) internal pure returns (uint256) {
        require(n != 0 && n <= 1000, "boMeds: count");
        return boInput(KIND_MED, n, 0);
    }

    /// @dev `n` large boxes (25x).
    function boLarges(uint256 n) internal pure returns (uint256) {
        require(n != 0 && n <= 1000, "boLarges: count");
        return boInput(KIND_LARGE, n, 0);
    }

    // ---- stored entry decoders (LB_* layout in DegenerusGameStorage) ----

    function boId(uint256 entry) internal pure returns (uint32) {
        return uint32(entry);
    }

    /// @dev Per-box value in 0.001 ETH units.
    function boUnits(uint256 entry) internal pure returns (uint256) {
        return (entry >> 32) & 0x1FFFFF;
    }

    /// @dev Per-box value in wei.
    function boSizeWei(uint256 entry) internal pure returns (uint256) {
        return boUnits(entry) * SCALE;
    }

    function boScoreCode(uint256 entry) internal pure returns (uint256) {
        return (entry >> 53) & 0xFFF;
    }

    /// @dev The frozen whole-point score the resolver decodes.
    function boScore(uint256 entry) internal pure returns (uint256) {
        return scoreFromCode(boScoreCode(entry));
    }

    function boBoostBps(uint256 entry) internal pure returns (uint256) {
        return (entry >> 65) & 0xFFF;
    }

    /// @dev Boxes the entry resolves.
    function boCount(uint256 entry) internal pure returns (uint256) {
        return (entry >> 77) & 0x7F;
    }

    function boDistress(uint256 entry) internal pure returns (bool) {
        return (entry >> 84) & 1 == 1;
    }

    /// @dev Entry bits 85..255, which every decoded entry leaves zero.
    function boHighBits(uint256 entry) internal pure returns (uint256) {
        return entry >> 85;
    }

    /// @dev Nominal wei the entry represents (quantity x per-box value).
    function boNominal(uint256 entry) internal pure returns (uint256) {
        return boCount(entry) * boSizeWei(entry);
    }

    /// @dev Assemble an entry from its fields (for seeding raw storage).
    function boEntry(uint32 id, uint256 units, uint256 scoreCode, uint256 boostBps, uint256 qty, bool distress)
        internal
        pure
        returns (uint256)
    {
        return uint256(id) | (units << 32) | (scoreCode << 53) | (boostBps << 65) | (qty << 77)
            | (distress ? uint256(1) << 84 : 0);
    }

    // ---- activity score code (mirrors the Lootbox module's _scoreCode/_scoreFromCode) ----

    function scoreCode(uint256 score) internal pure returns (uint256) {
        if (score > SCORE_CAP) score = SCORE_CAP;
        return score <= SCORE_CODE_EXACT ? score : SCORE_CODE_EXACT + (score - SCORE_CODE_EXACT) / SCORE_CODE_STEP;
    }

    function scoreFromCode(uint256 code) internal pure returns (uint256) {
        return code <= SCORE_CODE_EXACT ? code : SCORE_CODE_EXACT + (code - SCORE_CODE_EXACT) * SCORE_CODE_STEP;
    }
}
