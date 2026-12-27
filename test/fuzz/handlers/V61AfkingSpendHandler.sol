// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {ChainCallJudge} from "../helpers/ChainCallJudge.sol";
import "forge-std/Test.sol";
import {DegenerusGame} from "../../../contracts/DegenerusGame.sol";
import {FLIP} from "../../../contracts/FLIP.sol";
import {DegenerusDeityPass} from "../../../contracts/DegenerusDeityPass.sol";
import {MockVRFCoordinator} from "../../../contracts/mocks/MockVRFCoordinator.sol";
import {ContractAddresses} from "../../../contracts/ContractAddresses.sol";
import {MintPaymentKind} from "../../../contracts/interfaces/IDegenerusGame.sol";
import {GameSlotKeys} from "../../helpers/GameSlots.sol";
import {TrackedActors} from "./SolvencyActionHandler.sol";
import {afkingSpentAmount} from "../../helpers/AfkingSpent.sol";

/// @title V61AfkingSpendHandler — invariant handler driving the afking spend paths for the solvency invariant
/// @notice Exercises the spend surfaces in a randomized sequence: (1) an afking-funded buy (the
///         msg.value -> claimable -> afking waterfall through the live _processMintPayment / _settleShortfall),
///         (2) a packed credit/debit (a real depositAfkingFunding credit + a subsequent draw), (3) a stale
///         cashout (claimClaimable -> _maybeCurse), (4) a deity smite (FLIP-only, off the ETH path), (5) a
///         decurse, and (6) an advance (drives jackpot claimable credits + fulfills VRF). Every ETH balance is
///         created ONLY through real paired contract entrypoints (depositAfkingFunding pairs claimablePool +=;
///         the waterfall debits pair claimablePool -=; jackpot wins pair the claimablePool credit) so the
///         `claimablePool == Σ(claimable + afking halves)` identity is a GENUINE end-to-end property — the
///         handler never vm.stores a balance into existence, which would test the seeder instead of the contract.
///
/// @dev All ETH credits flow to TRACKED addresses only: the bounded actor pool + the protocol addresses
///      (VAULT / SDGNRS / GNRUS, which self-subscribe at deploy and receive protocol jackpot quarter-shares).
///      Jackpot winners are always ticket holders, and the only ticket buyers are the actors — so the tracked
///      set is a complete cover for every balance mutation in the campaign. The invariant test reads the real
///      balancesPacked slot for each tracked address (no parallel mirror) and asserts the half-sum identity +
///      the bal+stETH backing bound. Ghost accounting tracks afking deposited / drawn and FLIP burned by
///      smites for the diagnostic invariants.
contract V61AfkingSpendHandler is Test, ChainCallJudge, TrackedActors {
    DegenerusGame public game;
    FLIP public coin;
    DegenerusDeityPass public deityPass;
    MockVRFCoordinator public vrf;

    // -------------------------------------------------------------------------
    // FLIP costs
    // -------------------------------------------------------------------------
    uint256 private constant PRICE_COIN_UNIT = 1000;
    uint256 private constant SMITE_BURN = PRICE_COIN_UNIT / 5; // 200 FLIP
    uint256 private constant DECURSE_BURN = PRICE_COIN_UNIT / 10; // 100 FLIP

    // --- Ghost accounting (deposits >= draws sanity) ---
    uint256 public ghost_afkingDeposited; // total ETH credited via depositAfkingFunding
    uint256 public ghost_afkingDrawn; // total afking drawn by the waterfall (AfkingSpent)
    uint256 public ghost_smiteBurned; // total FLIP burned by smites

    /// @dev Successful claimClaimable calls.
    uint256 public success_staleCashout;

    // --- Actors + the single deity (all tracked) ---
    address public deity;
    uint256 public deityId;
    address internal currentActor;

    modifier useActor(uint256 seed) {
        currentActor = actors[bound(seed, 0, actors.length - 1)];
        _;
    }

    constructor(
        DegenerusGame game_,
        FLIP coin_,
        DegenerusDeityPass deityPass_,
        MockVRFCoordinator vrf_,
        uint256 numActors
    ) {
        game = game_;
        coin = coin_;
        deityPass = deityPass_;
        vrf = vrf_;

        for (uint256 i = 0; i < numActors; i++) {
            address actor = address(uint160(0xAF000 + i));
            actors.push(actor);
            vm.deal(actor, 1_000 ether);
            // Register the actor, then set its HAS_DEITY_PASS score bit. The bit is a mintPacked_ FIELD-ISOLATED
            // seed and registration credits only the unpooled 1-wei sentinel, so neither moves the claimablePool Σ.
            vm.prank(ContractAddresses.AFFILIATE);
            GameSlotKeys.grantDeityBit(address(game), game.registerWallet_g9539(actor, true));
        }

        // A single deity (a real soulbound pass) drives the smite path; it is a tracked address too.
        deity = address(uint160(0xDE17A));
        actors.push(deity);
        vm.deal(deity, 1_000 ether);
        deityId = 31; // symbols 0 and 6 are the genesis deities; the focused ids start at 1
        vm.prank(address(game));
        deityPass.mint(deity, deityId);
    }

    // =========================================================================
    // Action 1: fund afking (real paired credit — depositAfkingFunding pairs claimablePool +=)
    // =========================================================================

    /// @notice Credit `currentActor`'s prepaid afking bucket via the real depositAfkingFunding entrypoint
    ///         (which pairs `claimablePool += msg.value`). This is the ONLY way the handler creates afking —
    ///         a genuine paired credit, so the Σ identity is tested end-to-end.
    function fundAfking(uint256 actorSeed, uint256 amtSeed) external useActor(actorSeed) {
        if (game.gameOver()) return;
        uint256 amt = bound(amtSeed, 0.01 ether, 100 ether);
        if (amt > currentActor.balance) return;
        uint32 actorId = game.walletIdOf_g3120(currentActor);
        vm.prank(currentActor);
        try game.depositAfkingFunding{value: amt}(actorId) {
            ghost_afkingDeposited += amt;
        } catch {}
    }

    // =========================================================================
    // Action 2: afking-funded buy (the waterfall draws afking; debits pair claimablePool -=)
    // =========================================================================

    /// @notice Buy tickets sending LESS fresh ETH than the cost so the shortfall is drawn from claimable then
    ///         afking through the live waterfall — each draw pairs a `claimablePool -=`. Cycles the pay-kind so
    ///         all three waterfall branches (DirectEth/Claimable/Combined) are exercised across the campaign.
    function afkingFundedBuy(uint256 actorSeed, uint256 qtySeed, uint8 kindSeed) external useActor(actorSeed) {
        if (game.gameOver()) return;

        uint256 qty = bound(qtySeed, 400, 4000); // whole-ticket multiples
        (, , , , uint256 priceWei) = game.purchaseInfo_g1027();
        uint256 cost = (priceWei * qty) / 400;
        if (cost == 0) return;

        MintPaymentKind kind = MintPaymentKind(kindSeed % 3);
        uint256 ethSent;
        if (kind == MintPaymentKind.Claimable) {
            ethSent = 0; // Claimable requires msg.value == 0
        } else {
            // Send a partial fresh-ETH amount so a shortfall remains for claimable/afking to cover.
            ethSent = cost / 4;
            if (ethSent > currentActor.balance) return;
        }

        vm.recordLogs();
        vm.prank(currentActor);
        try game.purchaseOrderFor{value: ethSent}(0, qty, 0, bytes32(0), kind, false) {
            ghost_afkingDrawn +=
                afkingSpentAmount(vm.getRecordedLogs(), address(game), game.walletIdOf_g3120(currentActor));
        } catch {}
    }

    // =========================================================================
    // Action 3: stale cashout (claimClaimable -> _maybeCurse; the claim debit is pool-paired)
    // =========================================================================

    /// @notice Cash out `currentActor`'s claimable via the public claimClaimable. If the actor is stale (>=5d
    ///         idle) and non-exempt this also sets the cashout curse. The claim's claimablePool debit is paired
    ///         (the actor's claimable half drops in tandem), so the Σ identity is preserved across the cashout.
    function staleCashout(uint256 actorSeed) external useActor(actorSeed) {
        vm.prank(currentActor);
        try game.claimClaimable(0) {
            success_staleCashout++;
        } catch {}
    }

    // =========================================================================
    // Action 4: smite (FLIP-only; off the ETH path ⇒ claimablePool unchanged)
    // =========================================================================

    /// @notice The deity smites a random actor for 200 FLIP. Pure curse-counter effect — no ETH, no
    ///         claimablePool touch — so the Σ identity is byte-unchanged by a smite. Funds the deity's FLIP
    ///         first (the GAME-gated mint) so a revert is the contract's validation, not insufficient balance.
    function smite(uint256 targetSeed) external {
        address smitee = actors[bound(targetSeed, 0, actors.length - 1)];
        vm.prank(address(game));
        try coin.mintForGame_g152734(deity, SMITE_BURN) {} catch {}
        uint256 flipBefore = coin.balanceOf(deity);
        uint32 smiteeId = game.walletIdOf_g3120(smitee);
        if (smiteeId == 0) return;
        vm.prank(deity);
        try game.smite(deityId, smiteeId) {
            if (flipBefore > coin.balanceOf(deity)) ghost_smiteBurned += flipBefore - coin.balanceOf(deity);
        } catch {}
    }

    // =========================================================================
    // Action 5: decurse (FLIP-only; off the ETH path)
    // =========================================================================

    /// @notice Clear a random actor's curse for 100 FLIP via the permissionless decurse. FLIP-only — the
    ///         claimablePool is untouched.
    function decurse(uint256 actorSeed, uint256 targetSeed) external useActor(actorSeed) {
        address target = actors[bound(targetSeed, 0, actors.length - 1)];
        vm.prank(address(game));
        try coin.mintForGame_g152734(currentActor, DECURSE_BURN) {} catch {}
        uint32 targetId = game.walletIdOf_g3120(target);
        if (targetId == 0) return;
        vm.prank(currentActor);
        try game.decurse(targetId) {} catch {}
    }

    // =========================================================================
    // Action 6: advance (drives jackpot claimable credits to actors; fulfills VRF)
    // =========================================================================

    /// @notice Satisfy the daily purchase gate with a small actor buy, then advance the state machine and
    ///         fulfill any pending VRF. Jackpot/decimator settlement credits claimable to ticket-holding actors
    ///         (and the protocol quarter-shares to VAULT/SDGNRS/GNRUS) — all TRACKED — each paired with the
    ///         claimablePool credit, so the Σ identity holds through a distribution.
    function advance(uint256 actorSeed, uint256 wordSeed) external useActor(actorSeed) {
        if (game.gameOver()) return;

        (, , , , uint256 priceWei) = game.purchaseInfo_g1027();
        uint256 small = priceWei; // one whole ticket to satisfy the daily gate
        if (small != 0 && small <= currentActor.balance) {
            vm.prank(currentActor);
            try game.purchaseOrderFor{value: small}(0, 400, 0, bytes32(0), MintPaymentKind.DirectEth, false) {} catch {}
        }

        for (uint256 i; i < 3; i++) {
            vm.prank(currentActor);
            _mine(address(game), 0, OK_IDLE_WAIT, 1);
            uint256 reqId = vrf.lastRequestId();
            if (reqId != 0) {
                (, , bool fulfilled) = vrf.pendingRequests(reqId);
                if (!fulfilled) {
                    try vrf.fulfillRandomWords(reqId, uint256(keccak256(abi.encode(wordSeed, i))) | 1) {} catch {}
                }
            }
        }
    }
}
