// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {RngTags} from "../../contracts/libraries/RngTags.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";

// Mirror of the contract's private reward branches (`FlipRoundLib.coinflipRewardPercent`).
uint16 constant EXTRA_MIN_PERCENT = 78;
uint16 constant EXTRA_RANGE = 38;
uint16 constant FIXED_UNLUCKY = 50; // roll == 0
uint16 constant FIXED_LUCKY = 150; // roll == 1

/// @dev The day's reward percent, from the day bonus and the word alone.
function _expectedReward(uint8 bonus, uint256 rngWord) pure returns (uint16 reward) {
    uint256 seedWord = uint256(keccak256(abi.encode(RngTags.FLIP_REWARD, rngWord)));
    uint256 roll = seedWord % 20;
    if (roll == 0) {
        reward = FIXED_UNLUCKY;
    } else if (roll == 1) {
        reward = FIXED_LUCKY;
    } else {
        reward = uint16((seedWord % EXTRA_RANGE) + EXTRA_MIN_PERCENT);
    }
    unchecked {
        reward += bonus;
    }
}

/// @title CoinflipRngSpineBehavioral — RNG-spine behavioral net
///
/// @notice Drives the live `processCoinflipPayouts` with a known `rngWord` and pins the resolved
///         day-result as a PURE FUNCTION of the frozen `(bonus, rngWord)` pair, reconstructed by
///         an in-test mirror of the contract's exact arithmetic:
///
///           win        = (rngWord & 1) == 1                       (50/50 roll, bit 0)
///           seedWord   = keccak256(abi.encode(RngTags.FLIP_REWARD, rngWord))
///           roll       = seedWord % 20
///           reward     = roll==0 ? 50 : roll==1 ? 150 : (seedWord % 38) + 78
///           reward    += bonus                                    (unchecked add)
///           storedByte = win ? reward : 1                         (loss sentinel = 1)
///           readback   = (rewardPercent == storedByte, win == storedByte >= 50)
///
///         Each assertion pins the EXACT value the correct code produces, so a mutant
///         that swaps the win-bit source, alters the seedWord keccak, shifts the `% 20`
///         roll selection, or raises the `>= 50` packing threshold yields a different
///         value and FAILS the readback.
///
contract CoinflipRngSpineBehavioral is DeployProtocol {
    address internal constant GAME = ContractAddresses.GAME;

    function setUp() public {
        _deployProtocol();
    }

    // =====================================================================
    // In-test mirror of the day-result as a PURE FUNCTION of (bonus, rngWord).
    // This is the oracle the live contract is asserted against. It threads the SAME
    // inputs through the SAME arithmetic, so a divergence between mirror and live can
    // only come from the live code having been mutated off the spine.
    // =====================================================================

    /// @dev The win bit is the LOW bit of the raw rngWord (NOT of the keccak-mixed seedWord).
    function _expectedWin(uint256 rngWord) internal pure returns (bool) {
        return (rngWord & 1) == 1;
    }

    /// @dev Stored 8-bit lane: a win banks its reward (>= 50); a loss banks the sentinel 1.
    function _expectedStoredByte(uint8 bonus, uint256 rngWord)
        internal
        pure
        returns (uint16)
    {
        if (!_expectedWin(rngWord)) return 1;
        return _expectedReward(bonus, rngWord);
    }

    /// @dev Resolve `epoch` as the GAME with `(bonus, word)`, then read back the packed result.
    function _resolveAndRead(uint8 bonus, uint256 word, uint24 epoch)
        internal
        returns (uint16 rewardPercent, bool win)
    {
        vm.prank(GAME);
        coinflip.processCoinflipPayouts(bonus, word, epoch);
        (rewardPercent, win) = coinflip.getCoinflipDayResult(epoch);
    }

    // =====================================================================
    // day-result is the pure function of the frozen daily word.
    // =====================================================================

    /// @notice Behavioral: across every reward-roll branch and every day-bonus the advance
    ///         module emits ({0, 2, 6}), the live stored/reconstructed result equals the
    ///         pure-function mirror EXACTLY — both the win bit (= rngWord & 1) and the
    ///         reward byte (= keccak(FLIP_REWARD, rngWord)-derived). A callsite arg swap, a
    ///         seedWord mix change, or a roll-threshold shift diverges from the
    ///         mirror and fails here.
    function testDayResultIsPureFunctionOfWord() public {
        uint8[3] memory bonuses = [0, 2, 6];
        uint8[3] memory normalRolls = [2, 7, 19]; // the normal branch's edges and a middle roll
        // Pin a different roll branch per case via crafted words (win bit set), so the
        // 50-branch, 150-branch and normal [78,115] branch are all exercised live.
        for (uint256 b = 0; b < bonuses.length; b++) {
            uint8 bonus = bonuses[b];
            // roll == 0 branch (reward 50, the threshold floor)
            _assertMatchesMirror(bonus, _wordForRoll(0, true), uint24(30 + 4 * b));
            // roll == 1 branch (reward 150)
            _assertMatchesMirror(bonus, _wordForRoll(1, true), uint24(31 + 4 * b));
            // normal branch
            _assertMatchesMirror(bonus, _wordForRoll(normalRolls[b], true), uint24(32 + 4 * b));
            // a loss in each bonus class (win bit clear -> sentinel)
            _assertMatchesMirror(bonus, _wordForRoll(7, false), uint24(33 + 4 * b));
        }
    }

    /// @notice The win bit is sourced from the RAW rngWord, NOT the keccak-mixed seedWord.
    ///         Drives a word whose rngWord low bit and seedWord low bit DISAGREE in each
    ///         direction, and asserts the live win classification follows rngWord&1. A
    ///         mutant reading `(seedWord & 1)` (the most natural arg-swap) classifies these
    ///         days oppositely and fails.
    function testWinBitFollowsRawWordNotSeedWord() public {
        // Case A: rngWord&1 == 1 (win) but seedWord&1 == 0 — only the raw-word reading wins.
        uint24 epochA = 70;
        uint256 wordA = _wordWithBitDisagreement(true);
        (uint16 rA, bool winA) = _resolveAndRead(0, wordA, epochA);
        assertTrue(winA, "rngWord&1==1 -> WIN even though seedWord&1==0 (win bit is raw word)");
        assertEq(rA, _expectedStoredByte(0, wordA), "win byte == pure-function mirror");

        // Case B: rngWord&1 == 0 (loss) but seedWord&1 == 1 — only the raw-word reading loses.
        uint24 epochB = 71;
        uint256 wordB = _wordWithBitDisagreement(false);
        (uint16 rB, bool winB) = _resolveAndRead(0, wordB, epochB);
        assertFalse(winB, "rngWord&1==0 -> LOSS even though seedWord&1==1 (win bit is raw word)");
        assertEq(rB, 1, "loss banks the sentinel byte 1");
    }

    /// @notice A daily word defines the reward; epoch indexes storage, not entropy.
    function testRewardIgnoresRedundantEpoch() public {
        uint256 word = uint256(keccak256("mech03_fixed_raw_word")) | 1;
        uint16 expected = _expectedStoredByte(0, word);
        for (uint24 epoch = 80; epoch < 86; ++epoch) {
            (uint16 reward, bool win) = _resolveAndRead(0, word, epoch);
            assertTrue(win);
            assertEq(reward, expected, "same frozen word has the same reward across epochs");
        }
    }

    // =====================================================================
    // Internal helpers — word search + the per-case mirror assertion.
    // =====================================================================

    /// @dev Assert the live resolved result for `(bonus, word, epoch)` matches the mirror
    ///      EXACTLY on both legs (reward byte + win bit).
    function _assertMatchesMirror(uint8 bonus, uint256 word, uint24 epoch) internal {
        (uint16 rLive, bool winLive) = _resolveAndRead(bonus, word, epoch);
        assertEq(
            rLive,
            _expectedStoredByte(bonus, word),
            "live reward byte == pure-function mirror"
        );
        assertEq(
            winLive,
            _expectedWin(word),
            "live win bit == (rngWord & 1) (pure-function mirror)"
        );
    }

    /// @dev The reward roll the contract computes: roll = keccak(FLIP_REWARD, rngWord) % 20.
    function _rollOf(uint256 rngWord) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(RngTags.FLIP_REWARD, rngWord))) % 20;
    }

    /// @dev Find a word whose reward roll equals `targetRoll`, with the win bit
    ///      set to `win`. The low bit pins win/loss; the high bits are searched so the
    ///      roll branch is selected independently of the win bit.
    function _wordForRoll(uint256 targetRoll, bool win)
        internal
        pure
        returns (uint256 word)
    {
        for (uint256 i = 0; i < 200_000; i++) {
            uint256 candidate = (i << 1) | (win ? 1 : 0);
            if (_rollOf(candidate) == targetRoll) {
                return candidate;
            }
        }
        revert("no word found for target roll");
    }

    /// @dev Find a word where the RAW low bit and the SEEDWORD low bit DISAGREE:
    ///      - rawWins == true  : rngWord&1 == 1 AND seedWord&1 == 0 (raw says win, seed says loss)
    ///      - rawWins == false : rngWord&1 == 0 AND seedWord&1 == 1 (raw says loss, seed says win)
    ///      This isolates the win-bit SOURCE so a `(seedWord & 1)` arg-swap mutant diverges.
    function _wordWithBitDisagreement(bool rawWins)
        internal
        pure
        returns (uint256 word)
    {
        for (uint256 i = 0; i < 200_000; i++) {
            uint256 candidate = (i << 1) | (rawWins ? 1 : 0);
            uint256 seedLow = uint256(keccak256(abi.encode(RngTags.FLIP_REWARD, candidate))) & 1;
            // raw low bit is (rawWins ? 1 : 0); require seed low bit to be the OPPOSITE.
            if (seedLow == (rawWins ? 0 : 1)) {
                return candidate;
            }
        }
        revert("no bit-disagreement word found");
    }
}

/// @dev The independence witness on the real protocol: a real daily request, a player's purchase and
///      flip stake inside the request window, the word's delivery and the crank's consumption. The
///      day result the crank stores follows the word alone: the win bit is the word's low bit and
///      the reward is the mirror's, for the day bonus the advance module picked.
contract CoinflipSpineWitness is DeployProtocol {
    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        mockVRF.fundSubscription(1, 1_000 ether);
    }

    function testDayResultIndependentOfPlayerControllableState() public {
        _driveToDailyRequest();
        uint24 day = game.currentDayView_g542950();
        uint16[3] memory seenBefore;
        for (uint24 k; k < 3; ++k) (seenBefore[k],) = coinflip.getCoinflipDayResult(day + k - 1);

        // The player acts inside the window: a real purchase and a real flip stake.
        address player = makeAddr("mech03_player");
        vm.deal(player, 100 ether);
        vm.prank(player);
        game.purchaseOrderFor{value: 10 ether}(0, 400, 0, bytes32(0), MintPaymentKind.DirectEth, false);

        uint256 word = uint256(keccak256("coinflip_spine_witness_word")) | 1;
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), word);
        for (uint256 i; i < 300 && game.rngLocked(); ++i) {
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }
        assertFalse(game.rngLocked(), "the crank consumed the word");

        uint256 resolved;
        for (uint24 k; k < 3; ++k) {
            (uint16 r, bool win) = coinflip.getCoinflipDayResult(day + k - 1);
            if (seenBefore[k] != 0 || r == 0) continue;
            ++resolved;
            assertTrue(win, "the word's low bit is set: the flip wins");
            assertTrue(r == _expectedReward(0, word) || r == _expectedReward(2, word) || r == _expectedReward(6, word), "the reward is the mirror's");
        }
        assertEq(resolved, 1, "exactly one day resolved from the word");
    }
}
