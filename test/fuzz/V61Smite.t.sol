// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {V61Fixture} from "./helpers/V61Fixture.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";

/// @title V61Smite — deity-smite (the deity adds a curse stack to a smitee for 200 FLIP),
///        the ownerOf gate, the active-afker immunity, the 5-stack ceiling, the +2 stack, the shared
///        curse/smite counter, and the single-cure-clears-both property.
///
/// @notice smite(deityId, smitee) (GameAfkingModule.smite) validates
///   strictly BEFORE the burn, in this order:
///     1. IDegenerusDeityPass(DEITY_PASS).ownerOf(deityId) != msg.sender  → revert Unauthorized() (NO burn)
///     2. _isLiveMember(smitee) (active afking sub)                       → revert SmiteeAfkingImmune() (the SOLE immunity)
///     3. smitee curse >= 10 (the 5-stack smite ceiling; 1 stack = 2 pts) → revert SmiteCeilingReached()
///     4. smitee ∈ {VAULT, SDGNRS, GNRUS} (protocol-addr skip)            → revert Unauthorized()
///   then: burnCoin(msg.sender, PRICE_COIN_UNIT/5) = 200 FLIP; _applyCurseStack(smitee) (+2 saturating at
///   CURSE_COUNT_CAP = 20); emit Smited(deityId, smitee). 1 smite/tx. Pure ledger/score effect — no ETH, no
///   RNG, no prize-pool touch. Self-smite is allowed (harmless; the counter only lowers the score).
///
///   The ownerOf, immunity and ceiling revert legs assert the caller's FLIP balance is UNCHANGED, proving
///   the validation is pre-burn (a contract that burned-then-reverted-state would fail this).
///
///   cashout-curse and smite share ONE 5-bit counter (CURSE_COUNT_SHIFT = 203, cap 20): a smite ON TOP of a
///   seeded cashout-curse stacks on the same value, and a single >=1-ticket buy OR decurse clears the combined
///   total (proven both ways).
///
/// @dev The deity-pass NFT used by the ownerOf gate is minted via the GAME-gated DegenerusDeityPass.mint
///   (tokenId = symbolId 0-31) — distinct from the mintPacked_ HAS_DEITY_PASS score-bonus bit. FLIP minted
///   via the GAME-gated coin.mintForGame_g152734; balances read via coin.balanceOf. The active-afker setup uses a real
///   funded subscription (depositAfkingFunding + subscribe). dailyIdx is seeded to 100 (the staleness/day basis)
///   for parity with the curse harness, irrelevant to smite itself.
contract V61Smite is V61Fixture {

    // -------------------------------------------------------------------------
    // Smite ceiling and burn amounts
    // -------------------------------------------------------------------------

    uint256 private constant SMITE_CEILING = 10; // 5 stacks * 2 points

    // PRICE_COIN_UNIT = 1000; smite burns PRICE_COIN_UNIT/5 = 200 FLIP; decurse PRICE_COIN_UNIT/10 = 100.
    uint256 private constant PRICE_COIN_UNIT = 1000;
    uint256 private constant SMITE_BURN = PRICE_COIN_UNIT / 5; // 200 FLIP
    uint256 private constant DECURSE_BURN = PRICE_COIN_UNIT / 10; // 100 FLIP

    // =========================================================================
    // Gate: ownerOf(deityId) != msg.sender reverts with NO burn
    // =========================================================================

    /// @notice A non-deity caller (ownerOf(deityId) != msg.sender) reverts and burns NOTHING. The deity pass
    ///         is owned by someone else; the would-be smiter holds 200 FLIP that must be untouched.
    function testSmiteNonOwnerRevertsNoBurn() public {
        (address deity, uint256 deityId) = _mintDeity("gate_deity");
        address attacker = makeAddr("gate_attacker"); // does NOT own deityId
        address smitee = makeAddr("gate_smitee");
        _mintFlipAsGame(attacker, SMITE_BURN); // funded so a revert is the gate, not insufficient balance

        uint256 flipBefore = coin.balanceOf(attacker);
        _aid(smitee);
        vm.prank(attacker);
        vm.expectRevert(bytes4(keccak256("Unauthorized()")));
        game.smite(deityId, _aid(smitee));

        assertEq(coin.balanceOf(attacker), flipBefore, "ownerOf gate: NON-owner caller burned nothing");
        assertEq(game.curseCountOf(smitee), 0, "ownerOf gate: smitee not cursed");
        // Sanity: the real owner is distinct and is who the pass resolves to.
        assertEq(deityPass.ownerOf(deityId), deity, "the deity pass is owned by the real deity, not the attacker");
    }

    // =========================================================================
    // Immunity: an active afker smitee reverts BEFORE the burn
    // =========================================================================

    /// @notice An active-afker smitee (`_isLiveMember`) is the SOLE immunity: smite reverts
    ///         BEFORE the burn. Asserts NO burn AND no curse change (the validation precedes both).
    function testSmiteActiveAfkerImmuneRevertsPreBurn() public {
        (address deity, uint256 deityId) = _mintDeity("imm_deity");
        address afker = _setupActiveAfker("imm_afker");
        assertTrue(_dailyQtyOf(afker) != 0, "setup: smitee is an active afker");
        _mintFlipAsGame(deity, SMITE_BURN);

        uint256 flipBefore = coin.balanceOf(deity);
        uint256 curseBefore = game.curseCountOf(afker);
        _aid(afker);
        vm.prank(deity);
        vm.expectRevert(bytes4(keccak256("SmiteeAfkingImmune()")));
        game.smite(deityId, _aid(afker));

        assertEq(coin.balanceOf(deity), flipBefore, "active-afker immunity: reverts pre-burn (no FLIP burned)");
        assertEq(game.curseCountOf(afker), curseBefore, "active-afker immunity: curse unchanged");
    }

    // =========================================================================
    // Ceiling: a smitee already at >= 5 stacks (10 points) reverts
    // =========================================================================

    /// @notice A smitee at the 5-stack smite ceiling (curse >= 10) reverts — and burns nothing (the ceiling
    ///         check precedes the burn). The smitee is seeded to exactly 10 points (the ceiling boundary).
    function testSmiteAtCeilingRevertsNoBurn() public {
        (address deity, uint256 deityId) = _mintDeity("ceil_deity");
        address smitee = makeAddr("ceil_smitee");
        _seedCurse(smitee, SMITE_CEILING); // exactly 10 ⇒ at the ceiling (curse >= 10 reverts)
        _mintFlipAsGame(deity, SMITE_BURN);

        uint256 flipBefore = coin.balanceOf(deity);
        _aid(smitee);
        vm.prank(deity);
        vm.expectRevert(bytes4(keccak256("SmiteCeilingReached()")));
        game.smite(deityId, _aid(smitee));

        assertEq(coin.balanceOf(deity), flipBefore, "ceiling: reverts pre-burn (no FLIP burned)");
        assertEq(game.curseCountOf(smitee), SMITE_CEILING, "ceiling: curse unchanged at 10");
    }

    /// @notice Just below the ceiling (curse == 8) a smite SUCCEEDS, taking the counter to 10 (the boundary);
    ///         a subsequent smite then reverts at the ceiling. Pins the ceiling to a strict `>= 10`.
    function testSmiteBelowCeilingSucceedsThenCeilingBlocks() public {
        (address deity, uint256 deityId) = _mintDeity("ceil2_deity");
        address smitee = makeAddr("ceil2_smitee");
        _seedCurse(smitee, 8); // one stack below the ceiling
        _mintFlipAsGame(deity, SMITE_BURN * 2);

        _aid(smitee);
        vm.prank(deity);
        game.smite(deityId, _aid(smitee));
        assertEq(game.curseCountOf(smitee), 10, "smite from 8 to 10 (at the ceiling)");

        // Now at 10 ⇒ the ceiling blocks the next smite.
        uint256 flipMid = coin.balanceOf(deity);
        _aid(smitee);
        vm.prank(deity);
        vm.expectRevert(bytes4(keccak256("SmiteCeilingReached()")));
        game.smite(deityId, _aid(smitee));
        assertEq(game.curseCountOf(smitee), 10, "ceiling blocks the next smite (stays 10)");
        assertEq(coin.balanceOf(deity), flipMid, "ceiling block: no second burn");
    }

    // =========================================================================
    // Success: burns 200 FLIP, +1 stack (+2 pts), emits Smited
    // =========================================================================

    /// @notice A successful smite burns EXACTLY 200 FLIP (PRICE_COIN_UNIT/5), adds one stack (+2 pts), and
    ///         emits Smited(deityId, smitee). Falsifiable: the burn delta is pinned to 200 and the curse delta
    ///         to +2, with the expectEmit pinning both topics.
    function testSmiteSuccessBurns200AddsStackEmits() public {
        (address deity, uint256 deityId) = _mintDeity("ok_deity");
        address smitee = makeAddr("ok_smitee");
        _mintFlipAsGame(deity, SMITE_BURN);
        assertEq(game.curseCountOf(smitee), 0, "pre: smitee not cursed");

        uint256 flipBefore = coin.balanceOf(deity);
        _aid(smitee);
        vm.expectEmit(true, true, false, false, address(game));
        emit Smited(deityId, _fixtureId(smitee));
        vm.prank(deity);
        game.smite(deityId, _aid(smitee));

        assertEq(game.curseCountOf(smitee), 2, "smite added one stack (+2 points)");
        assertEq(flipBefore - coin.balanceOf(deity), SMITE_BURN, "smite burned EXACTLY 200 FLIP (PRICE_COIN_UNIT/5)");
        assertEq(coin.balanceOf(deity), 0, "the deity's 200 FLIP was fully consumed");
    }

    // =========================================================================
    // Shared counter: cashout-curse + smite stack on ONE counter
    // =========================================================================

    /// @notice cashout-curse and smite SHARE one counter: a smite applied on top of a seeded cashout-curse
    ///         stacks on the SAME value (4 from cashout + 2 from smite == 6). Falsifiable: the post-smite value
    ///         is the SUM, not just the smite's +2 nor just the cashout's +4.
    function testCashoutCurseAndSmiteShareOneCounter() public {
        (address deity, uint256 deityId) = _mintDeity("shared_deity");
        address smitee = makeAddr("shared_smitee");
        _seedCurse(smitee, 4); // as if from two stale cashouts
        _mintFlipAsGame(deity, SMITE_BURN);

        _aid(smitee);
        vm.prank(deity);
        game.smite(deityId, _aid(smitee));
        assertEq(game.curseCountOf(smitee), 6, "shared counter: cashout (4) + smite (2) == 6 on one counter");
    }

    /// @notice A single >=1-ticket BUY clears BOTH sources at once: a smitee carrying a combined cashout+smite
    ///         curse is fully cleared (to 0) by one curing ticket buy. Proves the cure is source-agnostic.
    function testSingleBuyClearsCombinedCashoutAndSmite() public {
        (address deity, uint256 deityId) = _mintDeity("buyclear_deity");
        address smitee = makeAddr("buyclear_smitee");
        _seedCurse(smitee, 4); // cashout component
        _mintFlipAsGame(deity, SMITE_BURN);
        _aid(smitee);
        vm.prank(deity);
        game.smite(deityId, _aid(smitee)); // + smite component ⇒ 6 combined
        assertEq(game.curseCountOf(smitee), 6, "pre: combined cashout+smite == 6");

        uint256 cost = _oneTicketCost();
        vm.deal(smitee, cost);
        vm.prank(smitee);
        game.purchaseOrderFor{value: cost}(0, 400, 0, bytes32(0), MintPaymentKind.DirectEth, false);
        assertEq(game.curseCountOf(smitee), 0, "single >=1-ticket buy cleared BOTH sources");
    }

    /// @notice decurse ALSO clears the combined cashout+smite curse for 100 FLIP — source-agnostic clear via
    ///         the permissionless paid path. (The smite added to the shared counter; decurse zeroes the whole
    ///         counter.)
    function testDecurseClearsCombinedCashoutAndSmite() public {
        (address deity, uint256 deityId) = _mintDeity("decclear_deity");
        address smitee = makeAddr("decclear_smitee");
        address curer = makeAddr("decclear_curer");
        _seedCurse(smitee, 4);
        _mintFlipAsGame(deity, SMITE_BURN);
        _aid(smitee);
        vm.prank(deity);
        game.smite(deityId, _aid(smitee)); // ⇒ 6 combined
        assertEq(game.curseCountOf(smitee), 6, "pre: combined == 6");

        _mintFlipAsGame(curer, DECURSE_BURN);
        _aid(smitee);
        vm.prank(curer);
        game.decurse(_aid(smitee));
        assertEq(game.curseCountOf(smitee), 0, "decurse cleared BOTH sources for 100 FLIP");
    }

    /// @notice Self-smite is allowed (harmless): a deity smiting their OWN address adds a stack to themselves
    ///         and burns 200 FLIP. There is no anti-self-smite guard.
    function testSelfSmiteAllowedHarmless() public {
        (address deity, uint256 deityId) = _mintDeity("self_deity");
        _mintFlipAsGame(deity, SMITE_BURN);
        uint256 flipBefore = coin.balanceOf(deity);

        _aid(deity);
        vm.prank(deity);
        game.smite(deityId, _aid(deity)); // self-smite
        assertEq(game.curseCountOf(deity), 2, "self-smite added a stack to the deity");
        assertEq(flipBefore - coin.balanceOf(deity), SMITE_BURN, "self-smite burned 200 FLIP");
    }

    // =========================================================================
    // Mirror event decl for vm.expectEmit
    // =========================================================================
    event Smited(uint256 indexed deityId, uint32 indexed smitee);

    // =========================================================================
    // Active-afker setup (real funded subscription)
    // =========================================================================

    /// @dev Set up `name` as an active afker (a funded lootbox subscription ⇒ a live member). The AFKing
    ///      Coin is the sole subscribe credential (the smite immunity under test reads
    ///      `_isLiveMember(smitee)`, independent of any deity-pass score bit).
    function _setupActiveAfker(string memory name) internal returns (address a) {
        a = makeAddr(name);
        _fundAfkingFor(a, 50 ether);
        _subscribeLootbox(a, 1);
    }
}
