// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {RngTags} from "../../contracts/libraries/RngTags.sol";

/// @dev Independent reference for the public ticket-stream contract and score.
library DegeneretteReference {
    function randomHero(uint256 seed) internal pure returns (uint8 symbol) {
        uint256 roll = uint256(keccak256(abi.encode(RngTags.SPIN_HERO, seed)));
        symbol = uint8(roll % 24);
    }

    /// @dev Ordinary untagged lanes: [0][0][color][symbol] per byte, quadrant = byte position.
    function ordinary(uint256 seed) internal pure returns (uint32 t) {
        for (uint8 q; q < 4; ++q) {
            uint256 lane = seed >> (64 * q);
            t |= uint32((uint8(lane & 7) << 3) | uint8((lane >> 32) & 7)) << (8 * q);
        }
    }

    /// @dev House lanes: wild (0x40 | symbol) when the lane's bits 3..6 are all zero.
    function traits(uint256 seed) internal pure returns (uint32 t) {
        for (uint8 q; q < 4; ++q) {
            uint256 lane = seed >> (64 * q);
            uint8 sym = uint8((lane >> 32) & 7);
            uint8 b = (lane >> 3) & 0xF == 0 ? 0x40 | sym : (uint8(lane & 7) << 3) | sym;
            t |= uint32(b) << (8 * q);
        }
    }

    function player(uint256 word, uint8 symbol, uint8 spin) internal pure returns (uint32 t) {
        uint256 seed =
            uint256(keccak256(abi.encode(RngTags.BET_PLAYER, word, uint256(symbol), uint256(spin))));
        t = ordinary(uint256(keccak256(abi.encode(RngTags.SPIN_PLAYER, seed))));
        uint8 shift = (symbol >> 3) * 8;
        t = (t & ~(uint32(0xFF) << shift)) | (uint32(0x40 | (symbol & 7)) << shift);
    }

    /// @dev The card a bet plays: the shared one, or its own once the shared one scores 7 or more.
    function card(uint256 word, uint64 betId, uint8 symbol, uint8 spin) internal pure returns (uint32 t) {
        t = player(word, symbol, spin);
        uint32 r = house(word, spin);
        (uint8 s,) = score(t, r);
        if (s < 7) return t;
        uint256 seed =
            uint256(keccak256(abi.encode(RngTags.BET_TOP_CARD, word, uint256(betId), uint256(spin))));
        return topCard(t, r, symbol >> 3, seed);
    }

    /// @dev Counts through the qualifying cards until the drawn one: the perfect card, then every card
    ///      with one miss, then every card with two. Fields run lane by lane, symbol before color.
    function topCard(uint32 t, uint32 r, uint8 hero, uint256 seed) internal pure returns (uint32) {
        uint8[6] memory pos;
        uint8 n;
        for (uint8 q; q < 4; ++q) {
            if (q == hero) continue;
            pos[n++] = 8 * q;
            if ((r >> (8 * q)) & 0x40 == 0) pos[n++] = 8 * q + 3;
        }
        for (uint8 i; i < n; ++i) t = _set(t, pos[i], uint8(r >> pos[i]) & 7);
        (uint8 best,) = score(t, r);
        uint256 total = 1;
        if (best >= 8) total += 7 * uint256(n);
        if (best == 9) total += 49 * (uint256(n) * (n - 1) / 2);
        uint256 left = seed % total;
        if (left == 0) return t;
        --left;
        for (uint8 i; i < n; ++i) {
            for (uint8 d = 1; d < 8; ++d) {
                if (left == 0) return _shift(t, pos[i], d);
                --left;
            }
        }
        for (uint8 j = 1; j < n; ++j) {
            for (uint8 i; i < j; ++i) {
                for (uint8 d = 1; d < 8; ++d) {
                    for (uint8 e = 1; e < 8; ++e) {
                        if (left == 0) return _shift(_shift(t, pos[i], d), pos[j], e);
                        --left;
                    }
                }
            }
        }
        revert("no card");
    }

    function _set(uint32 t, uint8 pos, uint8 value) private pure returns (uint32) {
        return (t & ~(uint32(7) << pos)) | (uint32(value) << pos);
    }

    function _shift(uint32 t, uint8 pos, uint8 by) private pure returns (uint32) {
        return _set(t, pos, uint8((t >> pos) & 7) + by & 7);
    }

    function house(uint256 word, uint8 spin) internal pure returns (uint32) {
        uint256 seed = uint256(keccak256(abi.encode(RngTags.BET_HOUSE, word, uint256(spin))));
        return traits(seed);
    }

    /// @dev Symbol match 1; color: equal ordinary 1, one wild 1, two wilds 2. Counts house wilds.
    function score(uint32 p, uint32 r) internal pure returns (uint8 s, uint8 wilds) {
        for (uint8 q; q < 4; ++q) {
            uint8 a = uint8(p >> (8 * q));
            uint8 b = uint8(r >> (8 * q));
            bool aw = a & 0x40 != 0;
            bool bw = b & 0x40 != 0;
            if (a % 8 == b % 8) ++s;
            if (aw && bw) s += 2;
            else if (aw || bw) ++s;
            else if ((a / 8) % 8 == (b / 8) % 8) ++s;
            if (bw) ++wilds;
        }
    }

    /// @dev Whether spin 0 pays (S >= 3) for the hero symbol taken from the house's lane 0.
    function spin0Pays(uint256 word) internal pure returns (bool) {
        uint32 houseTicket = house(word, 0);
        (uint8 s,) = score(player(word, uint8(houseTicket & 7), 0), houseTicket);
        return s >= 3;
    }

    /// @dev The first word of the `tag` sequence whose spin 0 scores at least `minScore` for `symbol`.
    function wordScoring(string memory tag, uint8 symbol, uint8 minScore)
        internal pure returns (uint256 word)
    {
        for (uint256 k; k < 200_000; ++k) {
            word = uint256(keccak256(abi.encodePacked(tag, k)));
            (uint8 s,) = score(player(word, symbol, 0), house(word, 0));
            if (s >= minScore) return word;
        }
        revert("no word");
    }
}
