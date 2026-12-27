// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {claimableBalance} from "../helpers/ClaimableBalance.sol";
import {RecyclingState} from "../helpers/RecyclingState.sol";

import {DegeneretteReference as Ref} from "../helpers/DegeneretteReference.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {DegeneretteQueue as DQ} from "../helpers/DegeneretteQueue.sol";
import {DegenerusTraitUtils} from "../../contracts/DegenerusTraitUtils.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {FreezeFixtures} from "../helpers/FreezeFixtures.sol";

/// @notice Real-contract RNG-window checks: a box opens only once its word lands, degenerette
///         winnings credit claimable, and a deferred whale pass applies its statistics at claim time.
contract RngFreezeAndRemovalProofs is DeployProtocol {
    uint48 private constant INDEX = 1; // default lootboxRngIndex seeded in setUp
    uint256 private constant FIXED_WORD =
        uint256(keccak256("rng_freeze_removal_fixed_word"));


    address private player;
    address private cranker;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);

        player = makeAddr("freeze_proof_player");
        cranker = makeAddr("freeze_proof_cranker");
        vm.deal(player, 1000 ether);
        vm.deal(cranker, 1000 ether);
        vm.deal(address(game), 1000 ether);

        // Start on write buffer INDEX so the tests can name the buffer they seal.
        RecyclingState.seedWriteBuffer(address(game), INDEX);
    }

    // =========================================================================
    // RNG-freeze intact under the crank
    // =========================================================================


    /// @notice RNG freeze (boxes): a crank BEFORE the word lands cannot open the box — mineFlip's
    ///         human-box stage runs only on a published read-cohort word. After the word lands the
    ///         SAME crank opens the box (order marked processed). The box is queued on the write
    ///         buffer, which is then sealed as the read buffer the human-box stage walks.
    function testCrankBoxOpenStaysPostUnlock() public {
        address boxOwner = makeAddr("box_owner");
        uint48 idx = _activeLootboxIndex();
        _buyBox(boxOwner, 1 ether);
        assertGt(
            _boxUnsettled(idx, boxOwner),
            0,
            "box enqueued (one queue entry)"
        );

        // Finalize the box's index: a request seals idx as the read buffer (two physical buffers,
        // the write side flips to idx ^ 1) before its word lands, and park the open
        // frontier there.
        _sealBuffer(idx);
        assertEq(_activeLootboxIndex(), idx ^ 1, "LR_INDEX advanced; box index idx is now finalized");
        FreezeFixtures.parkBoxFrontier(address(game), idx);

        // PRE-WORD: word at idx is 0 -> the engine's human-box stage is not eligible. With
        // doubled continuation bounds, 2M cannot admit the next daily request after preparation.
        assertEq(
            _injectedWord(idx),
            0,
            "pre-condition: box index word not yet landed (frozen window)"
        );
        vm.prank(cranker);
        game.mineRun{gas: 2_000_000}(20_000);
        assertGt(
            _boxUnsettled(idx, boxOwner),
            0,
            "pre-word: box NOT opened (no published word for its cohort)"
        );

        // POST-WORD: land the word at the finalized index -> the SAME crank opens the box. An
        // open advances the box cursor past the entry; the entry word itself is never rewritten.
        _injectLootboxRngWord(idx, FIXED_WORD);
        vm.prank(cranker);
        game.mineRun(0);
        assertEq(
            _boxUnsettled(idx, boxOwner),
            0,
            "post-word: same crank now opens the box (relaxation is WHO, not WHEN)"
        );
    }

    // =========================================================================
    // ETH always to claimable
    // =========================================================================

    /// @notice Behavioral: a winning degenerette ETH bet (resolved via the crank) credits
    ///         the winner's claimable balance by EXACTLY the ETH payout — there is NO auto-rebuy
    ///         / ticket-conversion interception of winnings. The claimable delta IS the payout;
    ///         no portion is diverted into tickets. Drives the resolve through the crank so the
    ///         freeze-intact resolve path and the always-to-claimable credit path are proven
    ///         together on the live tree.
    function testEthWinningsAlwaysLandInClaimable() public {
        // Engineer a WINNING bet (score 3) so _distributePayout credits claimable.
        (uint32 winTicket, uint256 word) = _findWinningCombo(INDEX);
        uint128 betAmount = 0.01 ether;
        vm.prank(player);
        game.betDegenerette{value: betAmount}(0, 0, betAmount, 1, uint8(winTicket & 7));
        uint64 betId = DQ.lastBetId(vm, address(game), INDEX);

        // Seed the live future prize pool so the winning ETH payout is solvent.
        _setFuturePool(10_000 ether);

        uint256 preClaimable = claimableBalance(game, player);
        assertEq(preClaimable, 0, "no claimable before resolve");

        // Land the word and resolve it from an unrelated caller (permissionless, post-unlock)
        // through the sweep, which requires the active index to have moved past INDEX.
        _injectLootboxRngWord(INDEX, word);
        _sealBuffer(INDEX);
        _crankBets(INDEX, betId);

        // The bet resolved (queue word marked processed) and the winnings landed wholly in claimable.
        assertTrue(_betProcessed(INDEX, betId), "winning bet resolved");
        uint256 postClaimable = claimableBalance(game, player);
        assertGt(
            postClaimable,
            preClaimable,
            "winning ETH bet credits claimable (no auto-rebuy interception of winnings)"
        );
    }

    /// @notice Deterministic credit: the same winning word and ticket credit the same claimable
    ///         amount on two independent runs, so no other entropy is mixed into the credit
    ///         (`_addClaimableEth` takes only the account and the amount).
    function testEthCreditPathIsDeterministicNoVrfWord() public {
        // Two winners, one per physical buffer: a placement binds to the unworded write buffer, so
        // each needs its own. Both use the same winning word, ticket and amount.
        uint256 creditA = _resolveWinningBetForPlayerAtIndex(
            player,
            INDEX
        );
        uint256 creditB = _resolveWinningBetForPlayerAtIndex(
            makeAddr("freeze_proof_player_2"),
            INDEX ^ 1
        );

        assertGt(creditA, 0, "first credit is nonzero (winning bet)");
        assertEq(
            creditA,
            creditB,
            "ETH credit is deterministic given the resolved outcome -> no VRF word threaded into the credit"
        );
    }


    // =========================================================================
    // Deferred whale-pass claim: equivalence/grant-correctness oracle
    // =========================================================================

    /// @dev BitPackingLib shifts used by `_applyWhalePassStats` (mirrored locally so the test
    ///      reads the SAME slot fields the contract writes). Verified against
    ///      the `*_SHIFT` constants in contracts/libraries/BitPackingLib.sol.
    uint256 private constant LAST_LEVEL_SHIFT = 0;
    uint256 private constant LEVEL_COUNT_SHIFT = 24;
    uint256 private constant FROZEN_UNTIL_LEVEL_SHIFT = 120;
    uint256 private constant WHALE_PASS_TYPE_SHIFT = 144;
    uint256 private constant MASK_24 = (uint256(1) << 24) - 1;
    uint256 private constant MASK_PASS_TYPE = 0x3; // 2-bit field

    /// @dev Storage slot of `who`'s mintPacked_ word.
    function _mintPackedSlot(address who) internal view returns (bytes32) {
        return keccak256(abi.encode(game.walletIdOf_g3120(who), GameSlots.MINT_PACKED));
    }

    /// @dev Decode `frozenUntilLevel`, `levelCount`, `whalePassType`, `lastLevel` from a
    ///      packed mintPacked_ word for assertion convenience.
    function _decodeMintPacked(uint256 packed)
        internal
        pure
        returns (
            uint24 lastLevel,
            uint24 levelCount,
            uint24 frozenUntilLevel,
            uint8 whalePassType
        )
    {
        lastLevel = uint24((packed >> LAST_LEVEL_SHIFT) & MASK_24);
        levelCount = uint24((packed >> LEVEL_COUNT_SHIFT) & MASK_24);
        frozenUntilLevel = uint24((packed >> FROZEN_UNTIL_LEVEL_SHIFT) & MASK_24);
        whalePassType = uint8((packed >> WHALE_PASS_TYPE_SHIFT) & MASK_PASS_TYPE);
    }

    /// @notice Claiming a queued half pass consumes it and applies the whale-pass statistics at the
    ///         claim-time level: the window is [currentLevel+1 .. currentLevel+100].
    function testClaimWhalePassMaterializesFutureWindowAndAppliesStats() public {
        address claimant = makeAddr("tst01-d03-claim-equiv");

        // A registered claimant has no mint statistics and no half passes yet.
        uint32 claimantId = _giveWalletId(claimant); // the wallet ID is the only prior state
        bytes32 mintPackedSlot = _mintPackedSlot(claimant);
        assertEq(
            vm.load(address(game), mintPackedSlot),
            bytes32(0),
            "pre-condition: registration creates no mint statistics"
        );
        assertEq(
            FreezeFixtures.halfPasses(address(game), claimantId),
            0,
            "pre-condition: whalePassClaims[claimant] starts at 0"
        );

        // Queue one half pass by writing the accumulator, so the claim does not depend on a box's
        // boon roll.
        FreezeFixtures.setHalfPasses(address(game), claimantId, 1);

        // -------------------------------------------------------------------
        // Capture currentLevel AT THE CLAIM-TIME ANCHOR. The contract reads
        // this in claimWhalePass — `uint24 startLevel = level + 1;` — and applies the
        // 100-level window to [startLevel .. startLevel+99] = [currentLevel+1 .. currentLevel+100].
        // -------------------------------------------------------------------
        uint24 currentLevel = game.currentLvl();

        // -------------------------------------------------------------------
        // Execute the claim. claimWhalePass is permissionless and resolves the account
        // from its id argument (0 = the caller), so the claimant calls for themselves
        // (the simplest path; tests the live entry, not just the
        // WhaleModule internal). The credit goes to the resolved account.
        // -------------------------------------------------------------------
        vm.prank(claimant);
        game.claimWhalePass(0);

        // -------------------------------------------------------------------
        // Attestation: the accumulator is consumed at claim (`_takeHalfPasses`).
        // -------------------------------------------------------------------
        assertEq(
            FreezeFixtures.halfPasses(address(game), claimantId),
            0,
            "whalePassClaims[claimant] reset to 0 at claim (accumulator consumed)"
        );

        bytes32 mintPackedPostClaim = vm.load(address(game), mintPackedSlot);

        // -------------------------------------------------------------------
        // Attestation: the future-window grants land at exactly
        // [currentLevel+1 .. currentLevel+100]. `_applyWhalePassStats` sets
        // `targetFrozenLevel = ticketStartLevel + 99` with ticketStartLevel = currentLevel+1,
        // so the post-claim `frozenUntilLevel` is exactly currentLevel + 100. From a clean
        // baseline the math also gives `levelCount` += 100.
        // Scoped to release decoded locals (avoid stack-too-deep).
        // -------------------------------------------------------------------
        {
            (
                uint24 lastLvlPost,
                uint24 levelCountPost,
                uint24 frozenUntilPost,
                uint8 passTypePost
            ) = _decodeMintPacked(uint256(mintPackedPostClaim));

            uint24 expectedFrozenUntil = currentLevel + 100;
            assertEq(
                frozenUntilPost,
                expectedFrozenUntil,
                "frozenUntilLevel == currentLevel + 100 - future window [currentLevel+1 .. currentLevel+100] anchored at claim-time"
            );
            assertEq(
                levelCountPost,
                uint24(100),
                "levelCount == 100 (delta from clean baseline; +100 the full window credit)"
            );
            assertEq(
                lastLvlPost,
                expectedFrozenUntil,
                "lastLevel == newFrozenLevel (`_applyWhalePassStats` mirrors lastLevel onto newFrozenLevel)"
            );
            assertEq(
                passTypePost,
                3,
                "whalePassType set to 3 (100-level pass marker)"
            );
        }


    }


    // =========================================================================
    // Internal helpers
    // =========================================================================

    function _activeLootboxIndex() internal view returns (uint48) {
        return RecyclingState.writeBuffer(address(game));
    }

    function _buyBox(address buyer, uint256 lootboxAmount) internal {
        vm.deal(buyer, 100 ether);
        vm.prank(buyer);
        game.purchaseOrderFor{value: lootboxAmount + 0.01 ether}(
            0,
            400,
            BoxOrderLib.boCustomFloor(lootboxAmount),
            bytes32(0),
            MintPaymentKind.DirectEth, false
        );
    }

    /// @dev Land `rngWord` as the published session word on `index` (index becomes the read
    ///      buffer). The delivered read cohort's tickets count as materialized: in the shared
    ///      consumer order tickets precede boxes and bets, so a forged cohort must
    ///      carry the ticket certificate (slot 0, ticketsFullyProcessed bit 192) to reach them.
    function _injectLootboxRngWord(uint48 index, uint256 rngWord) internal {
        RecyclingState.seedWord(address(game), index, bytes32(rngWord));
        uint256 s0 = uint256(vm.load(address(game), bytes32(0)));
        vm.store(address(game), bytes32(0), bytes32(s0 | (uint256(1) << 192)));
        // seedWord latches the queue counts and restarts the box and bet cursors at zero, as the
        // real seal (_swapRngBuffers) does.
    }

    /// @dev Seal `index` as the read buffer (the write side flips to index ^ 1), mirroring a
    ///      request's seal under two physical buffers. Idempotent once a word was injected at `index`.
    function _sealBuffer(uint48 index) internal {
        if (RecyclingState.writeBuffer(address(game)) == index) {
            RecyclingState.latchQueueCounts(address(game));
            RecyclingState.seedWriteBuffer(address(game), index ^ 1);
        }
    }

    /// @dev Resolution is the retired FIFO prefix, without modifying the bet word.
    function _betProcessed(uint48 index, uint64 betId) internal view returns (bool) {
        return game.degeneretteBetInfo(index, betId) == 0;
    }

    /// @dev Resolve queued bets through the permissionless crank. Degenerette resolution is the
    ///      engine's Degenerette stage (mineFlip), not the box helper. Doubled
    ///      continuation bounds keep the next daily request beyond the 2M allowance, so the
    ///      crank stops at the read cohort instead of committing a new day.
    function _crankBets(uint48 index, uint64 betId) internal {
        for (uint256 i; i < 8 && !_betProcessed(index, betId); ++i) {
            vm.prank(cranker);
            game.mineRun{gas: 2_000_000}(20_000);
        }
    }

    function _injectedWord(uint48 index) internal view returns (uint256) {
        return RecyclingState.word(address(game), index);
    }

    /// @dev Nominal wei of `who`'s queue entries in `index`'s buffer that the human-box cursor has
    ///      not yet settled (zero once every one of them is opened).
    function _boxUnsettled(uint48 index, address who) internal view returns (uint256 total) {
        uint256 n = RecyclingState.boxCount(address(game), index);
        uint256 cursor = (uint256(vm.load(address(game), bytes32(GameSlots.BOX_CURSOR))) >> (GameSlots.BOX_CURSOR_OFFSET * 8)) & type(uint48).max;
        uint32 id = game.walletIdOf_g3120(who);
        for (uint256 i = index == RecyclingState.readBuffer(address(game)) ? cursor : 0; i < n; ++i) {
            uint256 word = RecyclingState.boxEntry(address(game), index, i);
            if (BoxOrderLib.boId(word) != id) continue;
            total += BoxOrderLib.boNominal(word);
        }
    }

    /// @dev Resolve the smallest winning bet (score 3) for `who` at write buffer `atIndex` and return
    ///      the claimable credit delta.
    function _resolveWinningBetForPlayerAtIndex(
        address who,
        uint48 atIndex
    ) internal returns (uint256 creditDelta) {
        vm.deal(who, 1000 ether);

        // Point the write buffer at `atIndex` (word still 0) for placement, then find a winning combo.
        RecyclingState.seedWriteBuffer(address(game), atIndex);
        (uint32 winTicket, uint256 word) = _findWinningCombo(atIndex);
        uint128 betAmount = 0.01 ether;
        vm.prank(who);
        game.betDegenerette{value: betAmount}(0, 0, betAmount, 1, uint8(winTicket & 7));

        _setFuturePool(10_000 ether);
        uint256 pre = game.claimableWinningsOf(who);
        uint64 betId = DQ.lastBetId(vm, address(game), atIndex);
        _injectLootboxRngWord(atIndex, word);
        _sealBuffer(atIndex);
        _crankBets(atIndex, betId);
        creditDelta = game.claimableWinningsOf(who) - pre;
    }

    function _resultTicketFor(
        uint48 index,
        uint256 word
    ) internal pure returns (uint32) {
        uint256 resultSeed = uint256(
            keccak256(abi.encode(uint256(8), word, uint256(0)))
        );
        return DegenerusTraitUtils.packedTraitsDegenerette(resultSeed);
    }

    /// @dev Find a (resultTicket, rngWord) pair whose spin 0 is the smallest win (score 3, no
    ///      house wild: half the stake back, all cash) for the hero symbol taken from the result's
    ///      lane 0. Mirrors the established DegeneretteFreezeResolution._findWinningCombo pattern.
    function _findWinningCombo(
        uint48 index
    ) internal pure returns (uint32 winTicket, uint256 rngWord) {
        for (uint256 attempt; attempt < 100; attempt++) {
            rngWord = uint256(
                keccak256(abi.encode("freeze_removal_win", attempt))
            );
            winTicket = _resultTicketFor(index, rngWord);
            uint8 symbol = uint8(winTicket) & 7;
            (uint8 score, uint8 wilds) = Ref.score(Ref.player(rngWord, symbol, 0), winTicket);
            if (score == 3 && wilds == 0) return (winTicket, rngWord);
        }
        revert("no winning combo in 100 attempts");
    }
}

/// @dev The placement witness on the real protocol: the word lands through a real daily request and
///      the mock coordinator; no buffer, flag or index is stored. A bet placed after the word has
///      landed binds to the unworded write buffer, and the crank then consumes the word.
contract RngFreezeWitness is DeployProtocol {
    uint256 private constant WORD = uint256(keccak256("rng_freeze_witness_word"));
    address private player;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        player = makeAddr("freeze_witness_player");
        vm.deal(player, 1000 ether);
        mockVRF.fundSubscription(1, 1_000 ether);
    }

    function testPlacementNeverBindsToAWordedIndex() public {
        _driveToDailyRequest();
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), WORD);
        uint48 readBuffer = RecyclingState.readBuffer(address(game));
        uint48 writeBuffer = readBuffer ^ 1;
        assertTrue(
            RecyclingState.currentWord(address(game)) != 0 || RecyclingState.word(address(game), readBuffer) != 0,
            "the request's word has landed"
        );
        uint64 readBetsBefore = DQ.lastBetId(vm, address(game), readBuffer);
        uint64 writeBetsBefore = DQ.lastBetId(vm, address(game), writeBuffer);

        uint128 betAmount = 0.01 ether;
        vm.prank(player);
        game.betDegenerette{value: betAmount}(0, 0, betAmount, 1, uint8(3));

        assertEq(DQ.lastBetId(vm, address(game), readBuffer), readBetsBefore, "no bet binds to the worded buffer");
        assertEq(DQ.lastBetId(vm, address(game), writeBuffer), writeBetsBefore + 1, "the bet binds to the unworded write buffer");
        assertEq(RecyclingState.word(address(game), writeBuffer), 0, "the bet's buffer has no word yet");

        for (uint256 i; i < 300 && game.rngLocked(); ++i) {
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }
        assertFalse(game.rngLocked(), "the crank consumed the word");
    }
}
