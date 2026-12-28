// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {DegeneretteMathHarness} from "../../contracts/mocks/DegeneretteMathHarness.sol";
import {DegeneretteReference as Ref} from "../helpers/DegeneretteReference.sol";

/// @notice A bet's own card on a spin scoring 7 or more is drawn from exactly the cards that score 7 or
///         more against that house reel, each equally likely. Checked by listing them all.
contract DegeneretteTopCardDrawTest is Test {
    DegeneretteMathHarness private math;

    function setUp() public {
        math = new DegeneretteMathHarness();
    }

    // ---------------------------------------------------------------------
    // The draw picks from every card that scores 7 or more, each once
    // ---------------------------------------------------------------------

    /// @dev A shared card that scores 7 or more and its house reel: a hero lane worth `points` and house wilds on `wildMask` of the other lanes.
    function _board(uint256 word, uint8 hero, uint8 points, uint8 wildMask) private pure returns (uint32 p, uint32 r) {
        uint8 seen;
        for (uint8 q; q < 4; ++q) {
            uint8 sym = uint8(word >> (q * 8)) & 7;
            uint8 color = uint8(word >> (q * 8 + 3)) & 7;
            if (q == hero) {
                // 1: neither; 2: the symbol or the wild, by a bit of the word; 3: both.
                bool wild = points == 3 || (points == 2 && (word >> 200) & 1 == 1);
                bool same = points == 3 || (points == 2 && !wild);
                p |= uint32(0x40 | sym) << (8 * q);
                uint8 house = same ? sym : (sym + 1 + uint8(word >> 210) % 7) & 7;
                r |= uint32(wild ? 0x40 | house : (color << 3) | house) << (8 * q);
            } else {
                bool wild = (wildMask >> seen) & 1 == 1;
                r |= uint32(wild ? 0x40 | sym : (color << 3) | sym) << (8 * q);
                // The shared card matches, but may miss as many symbols as still leave it 7 points.
                uint8 off = ++seen < points ? uint8(word >> (180 + q * 3)) & 7 : 0;
                uint8 own = wild ? uint8(word >> (100 + q * 8)) & 7 : color;
                p |= uint32((own << 3) | ((sym + off) & 7)) << (8 * q);
            }
        }
    }

    /// @dev Bit positions of the fields that can miss: other lanes' symbols, and colors under no house wild.
    function _fields(uint32 r, uint8 hero) private pure returns (uint8[6] memory pos, uint8 n) {
        for (uint8 q; q < 4; ++q) {
            if (q == hero) continue;
            pos[n++] = q * 8;
            if ((r >> (q * 8)) & 0x40 == 0) pos[n++] = q * 8 + 3;
        }
    }

    function _checkDraw(uint256 word, uint8 hero, uint8 points, uint8 wildMask) private view {
        (uint32 p, uint32 r) = _board(word, hero, points, wildMask);
        (uint8 shared,) = _score(p, r);
        assertGe(shared, 7, "the shared card scores 7 or more");
        (uint8[6] memory pos, uint8 n) = _fields(r, hero);
        // Every card that shares the hero lane and the colors under house wilds, counted by score.
        bytes memory state = new bytes(uint256(1) << (3 * n)); // 1 = scores 7 or more
        uint256 top;
        for (uint256 k; k < state.length; ++k) {
            uint32 card = p;
            for (uint256 i; i < n; ++i) {
                card = uint32((card & ~(uint256(7) << pos[i])) | (((k >> (3 * i)) & 7) << pos[i]));
            }
            (uint8 s,) = _score(card, r);
            if (s >= 7) (state[k], top) = (0x01, top + 1);
        }
        assertGt(top, 0, "a board that scores 7 has such cards");
        // Seeds 0..top-1 draw each of them exactly once, and the next seed starts over.
        for (uint256 seed; seed < top; ++seed) {
            (uint32 card, uint8 score) = math.ownCard(p, r, hero * 8, seed);
            (uint8 s,) = _score(card, r);
            assertEq(score, s, "the score returned is the card's");
            uint256 k;
            uint32 rest = card ^ p;
            for (uint256 i; i < n; ++i) {
                k |= uint256((card >> pos[i]) & 7) << (3 * i);
                rest &= ~(uint32(7) << pos[i]);
            }
            assertEq(rest, 0, "the hero lane and colors under a wild keep the shared card's value");
            assertEq(uint8(state[k]), 1, "scores 7 or more, and drawn once");
            state[k] = 0x02;
        }
        (uint32 again,) = math.ownCard(p, r, hero * 8, top);
        (uint32 one,) = math.ownCard(p, r, hero * 8, 0);
        assertEq(again, one, "the draw has exactly that many cards");
    }

    /// @dev The reference scorer, inlined for the two million cards above.
    function _score(uint32 p, uint32 r) private pure returns (uint8 s, uint8 w) {
        return Ref.score(p, r);
    }

    function testDrawCoversEveryTopCardOnce_HeroPoints1() public view { _allBoards(1); }
    function testDrawCoversEveryTopCardOnce_HeroPoints2() public view { _allBoards(2); }
    function testDrawCoversEveryTopCardOnce_HeroPoints3() public view { _allBoards(3); }

    function _allBoards(uint8 points) private view {
        for (uint8 wildMask; wildMask < 8; ++wildMask) {
            uint8 hero = wildMask % 3; // Crypto, Zodiac and Cards heroes
            _checkDraw(uint256(keccak256(abi.encode("board", points, wildMask))), hero, points, wildMask);
        }
    }

    /// @dev The most gas an own card adds to a spin, over every kind of board and many seeds.
    function testGasOwnCard() public {
        uint256 worst;
        for (uint8 points = 1; points <= 3; ++points) {
            for (uint8 wildMask; wildMask < 8; ++wildMask) {
                (uint32 p, uint32 r) = _board(uint256(keccak256(abi.encode("gas", points, wildMask))), 1, points, wildMask);
                for (uint256 word = 1; word <= 200; ++word) {
                    uint256 used = math.ownCardGas(p, r, 8, word);
                    if (used > worst) worst = used;
                }
            }
        }
        emit log_named_uint("own card gas, worst", worst);
        assertLe(worst, 2_500, "an own card stays small beside a spin's other work");
    }

    function testFuzz_OwnCardAlwaysScoresSevenOrMore(uint256 word, uint8 hero, uint8 points, uint8 wildMask, uint256 seed) public view {
        hero %= 3;
        points = 1 + points % 3;
        (uint32 p, uint32 r) = _board(word, hero, points, wildMask & 7);
        (uint8 shared,) = Ref.score(p, r);
        assertGe(shared, 7, "the shared card scores 7 or more");
        (uint32 card, uint8 score) = math.ownCard(p, r, hero * 8, seed);
        (uint8 s,) = math.score(card, r);
        assertEq(score, s, "the score returned is the card's");
        assertGe(s, 7, "own card scores 7 or more");
        assertLe(s, 6 + points, "and no more than the hero lane allows");
        assertEq((card >> (hero * 8)) & 0xFF, (p >> (hero * 8)) & 0xFF, "hero lane unchanged");
        assertEq(card & 0x80808080, 0, "no stray bits");
        assertEq(card, Ref.topCard(p, r, hero, seed), "independent reference");
    }
}
