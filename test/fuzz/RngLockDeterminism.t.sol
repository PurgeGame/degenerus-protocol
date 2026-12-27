// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";
import {RecyclingState} from "../helpers/RecyclingState.sol";

// Covers redemption perturbations, purchases and whale claims during the RNG lock, and the
// auto-open lock/unlock boundary. Broader commitment-window coverage lives in RngWindowFreeze
// and the binding suites.

import {sDGNRS} from "../../contracts/sDGNRS.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {Vm} from "forge-std/Vm.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {GameFunding} from "../helpers/GameFunding.sol";
import {FreezeFixtures} from "../helpers/FreezeFixtures.sol";

/// @title RngLockDeterminism -- Foundry fuzz harness asserting byte-identical
///        VRF-derived outputs under mid-rngLock-window state perturbations.
contract RngLockDeterminism is DeployProtocol {

    // ────────────────────────────────────────────────────────────────────
    // Storage-slot constants (verified via `forge inspect DegenerusGame
    // storage-layout`; mirrors LootboxRngLifecycle.t.sol precedent).
    // ────────────────────────────────────────────────────────────────────
    uint256 constant SLOT_PACKED_0 = 0;
    uint256 private _lastFulfilledReqId;
    uint256 constant DRAIN_MAX_ITERATIONS = 50;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        mockVRF.fundSubscription(1, 100e18);
    }

    // ────────────────────────────────────────────────────────────────────
    // Shared helpers
    // ────────────────────────────────────────────────────────────────────

    function _completeDay(uint256 vrfWord) internal {
        _finishReadConsumers();
        game.mineRun(0);
        uint256 reqId = mockVRF.lastRequestId();
        if (reqId != _lastFulfilledReqId && reqId > 0) {
            mockVRF.fulfillRandomWords(reqId, vrfWord);
            _lastFulfilledReqId = reqId;
        }
        for (uint256 i = 0; i < DRAIN_MAX_ITERATIONS; i++) {
            if (!game.rngLocked()) break;
            game.mineRun(0);
        }
            _finishReadConsumers();
        _settleMidday();
    }

    /// @dev Answer and drain the mid-day work the state engine requests on its own once a day
    ///      is sealed (a closed Craps window rides a mid-day request whenever the subscription
    ///      covers it), until the engine is idle with nothing in flight. Never
    ///      crosses into a daily request.
    function _settleMidday() internal {
        uint256 id = _answerMiddayWork(mockVRF, "midday");
        if (id != 0) _lastFulfilledReqId = id;
    }

    /// @dev The session word published for `index` (LootboxRngApplied). The drain that releases
    ///      the daily lock can continue in the same call into a mid-day request for a closed
    ///      Craps window, which retires the published word from the two physical buffers, so the
    ///      consumed per-index word is read from the publication event.
    function _publishedWord(Vm.Log[] memory logs, uint48 index) internal view returns (uint256) {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(game) && logs[i].topics.length != 0
                && logs[i].topics[0] == keccak256("LootboxRngApplied(uint48,uint256,uint256)")) {
                (uint48 at, uint256 word,) = abi.decode(logs[i].data, (uint48, uint256, uint256));
                if (at == index) return word;
            }
        }
        return 0;
    }

    function _readLootboxRngIndex() internal view returns (uint48) {
        return RecyclingState.writeBuffer(address(game));
    }

    function _lootboxRngWord(uint48 index) internal view returns (uint256) {
        return uint256(bytes32(RecyclingState.word(address(game), uint48(index))));
    }

    /// @dev Advances state to the next VRF-request boundary. Used by all
    ///      6-phase template fuzz functions that follow the daily-RNG cycle.
    function _advanceToVrfRequestBoundary() internal returns (uint256 reqId) {
        vm.warp(block.timestamp + 1 days);
        game.mineRun(0);
        reqId = mockVRF.lastRequestId();
        require(reqId != 0, "harness: VRF request must be pending");
        require(game.rngLocked(), "harness: rngLock must engage");
        (, , bool fulfilled) = mockVRF.pendingRequests(reqId);
        require(!fulfilled, "harness: VRF request already fulfilled");
    }

    function _deliverMockVrf(uint256 reqId, uint256 word) internal {
        // Defensive: if the mock already auto-marked this request fulfilled
        // (some test paths may have triggered fulfillment via cross-call),
        // skip the fulfill to avoid the "already fulfilled" revert.
        (, , bool fulfilled) = mockVRF.pendingRequests(reqId);
        if (!fulfilled) {
            mockVRF.fulfillRandomWords(reqId, word);
            _lastFulfilledReqId = reqId;
        }
        // Drain until the delivered request's day seals. When a perturbation moved the wall day,
        // the call that seals it goes straight on to the new day's request (the engine selects the
        // next action in the same flow), so the lock alone cannot end this loop.
        uint24 sealedBefore = uint24(uint256(vm.load(address(game), bytes32(uint256(SLOT_PACKED_0)))) >> 24);
        for (uint256 i = 0; i < DRAIN_MAX_ITERATIONS; i++) {
            if (!game.rngLocked()) break;
            if (uint24(uint256(vm.load(address(game), bytes32(uint256(SLOT_PACKED_0)))) >> 24) > sealedBefore) break;
            game.mineRun(0);
        }
    }

    function _snapshotPreLock() internal returns (uint256 snapshotId) {
        return vm.snapshot();
    }

    function _revertToPreLock(uint256 snapshotId) internal {
        vm.revertTo(snapshotId);
    }

    function _assertVrfOutputByteIdentity(
        bytes32 perturbed,
        bytes32 baseline,
        string memory label
    ) internal pure {
        assertEq(perturbed, baseline, label);
    }

    // ────────────────────────────────────────────────────────────────────
    // Perturbation action library
    // ────────────────────────────────────────────────────────────────────

    // Perturbation classes: 0..8 player, router and time actions (7 does nothing), 9 and 10 engine
    // steps, 11 a whale-pass claim. Each branch says what it fires.
    uint256 constant N_PERTURB_ACTIONS = 12;

    /// @dev An eight-letter affiliate code derived from the seed.
    function _seedCode(uint256 seed) internal pure returns (bytes32) {
        bytes memory letters = new bytes(8);
        for (uint256 i; i < 8; ++i) {
            letters[i] = bytes1(uint8(0x41 + seed % 26));
            seed /= 26;
        }
        return bytes32(letters);
    }

    function _perturb(uint256 seed) internal {
        uint256 cls = seed % N_PERTURB_ACTIONS;
        address actor = address(uint160(uint256(keccak256(abi.encode("perturb-actor", seed)))));

        if (cls == 0) {
            vm.deal(actor, 1 ether);
            uint8 currency = 0;
            uint128 amount = uint128(0.001 ether);
            uint8 ticketCount = uint8(1 + (seed >> 8) % 10);
            uint32 customTraits = 0;
            uint8 heroQuadrant = uint8((seed >> 16) % 4);
            vm.prank(actor);
            try game.betDegenerette{value: uint256(amount) * ticketCount}(0, currency, amount, ticketCount, (uint8((uint32(customTraits) >> (uint256(heroQuadrant) * 8)) & 7) | (uint8(heroQuadrant) << 3))) {} catch { return; }
        } else if (cls == 1) {
            vm.deal(actor, 100 ether);
            uint256 numCoins = 400 + (seed >> 8) % 200;
            uint256 lootboxAmount = 0;
            vm.prank(actor);
            try game.purchaseOrderFor{value: 1 ether}(
                0, numCoins, BoxOrderLib.boCustomFloor(lootboxAmount), bytes32(0), MintPaymentKind.DirectEth, false
            ) {} catch { return; }
        } else if (cls == 2) {
            vm.prank(actor);
            try game.claimClaimable(0) {} catch { return; }
        } else if (cls == 3) {
            address recipient = address(uint160(uint256(keccak256(abi.encode("recipient", seed)))));
            uint256 amt = (seed >> 24) % 1e18;
            vm.prank(actor);
            try coin.transfer(recipient, amt) {} catch { return; }
        } else if (cls == 4) {
            uint256 tokenId = (seed >> 32) % 32;
            address recipient = address(uint160(uint256(keccak256(abi.encode("nft-recipient", seed)))));
            vm.prank(actor);
            try dgnrs.transferFrom(actor, recipient, tokenId) {} catch { return; }
        } else if (cls == 5) {
            address spender = address(uint160(uint256(keccak256(abi.encode("spender", seed)))));
            uint256 amt = (seed >> 40) % 1e21;
            vm.prank(actor);
            try coin.approve(spender, amt) {} catch { return; }
        } else if (cls == 6) {
            vm.prank(actor);
            try affiliate.createAffiliateCode(_seedCode(seed), uint8((seed >> 48) % 50)) {} catch { return; }
        } else if (cls == 8) {
            // Mid-day stall recovery is now folded into the daily advance: warp past the
            // stall timeout + a day boundary and crank mineFlip (the takeover path).
            vm.warp(block.timestamp + 1 days + 4 hours + 1);
            try game.mineRun(0) {} catch { return; }
        } else if (cls == 9) {
            // Game-resident router (mineFlip): fire the one-category router
            // same-tx inside the locked window. mineFlip routes advance → afking-box open by
            // priority; every leg targets a pinned ContractAddresses.* (GAME self-call /
            // LootboxModule delegatecall / COINFLIP) and the advance-consume reads only FROZEN
            // state. May revert NoWork() depending on the routed leg — the try/catch absorbs
            // that (the freeze proof is the byte-identity of the consumed word, not whether
            // mineFlip found work).
            vm.prank(actor);
            try game.mineRun(0) {} catch { return; }
        } else if (cls == 10) {
            // A bounded-allowance engine step inside the locked window: box stages are read
            // consumers that never run under the daily lock, so the step can only wait for the
            // word or take the lock's own next checkpoint. It must never abort the lock nor
            // alter the consumed VRF-derived output.
            vm.prank(actor);
            try game.mineRun{gas: 1_500_000}(0) {} catch { return; }
        } else if (cls == 11) {
            // Whale-pass freeze leg: a claim holding one queued half pass, fired inside the locked
            // window. Its far-future levels revert under the lock; the try/catch absorbs that.
            FreezeFixtures.setHalfPasses(address(game), _giveWalletId(actor), 1);
            vm.prank(actor);
            try game.claimWhalePass(0) {} catch { return; }
        }
    }

    // ════════════════════════════════════════════════════════════════════
    // StakedStonk redemption under mid-window perturbation
    // ════════════════════════════════════════════════════════════════════

    function testFuzz_RngLockDeterminism_StakedStonkRedemption(
        uint256 vrfWord,
        uint256 perturbSeed,
        uint256 burnAmountSeed
    ) public {
        // A redemption batch is keyed by its batch id, so a later burn cannot re-roll it.
        vm.assume(vrfWord > 1);

        // Burn on the day _completeDay just drew (the gate needs the current day's word recorded);
        // the single warp to the next wall-day is deferred to AFTER the burn so its pool resolves there.
        _completeDay(0xDEAD0012);

        address holder = makeAddr("sStonkHolder");
        vm.deal(holder, 100 ether);

        vm.prank(holder);
        game.purchaseOrderFor{value: 1.01 ether}(0, 400, 0, bytes32(0), MintPaymentKind.DirectEth, false);

        // Transfer existing pool tokens and back the original entire burn range.
        // Failed admission is a fixture failure, never an assumed-away fuzz input.
        vm.prank(address(game));
        sdgnrs.transferFromPool_g106128(sDGNRS.Pool.Reward, holder, 100 ether);
        GameFunding.credit(2, 20_000 ether);
        uint256 burnAmount = bound(burnAmountSeed, 1e18, 100e18);
        (uint256 preview,) = sdgnrs.previewBurnValue(burnAmount);
        assertGe(preview, 0.01 ether, "fixture meets the burn admission minimum");
        vm.recordLogs();
        vm.prank(holder);
        sdgnrs.burn(burnAmount);
        uint32 holderId = game.walletIdOf_g3120(holder);
        uint32 batchId;
        Vm.Log[] memory submitted = vm.getRecordedLogs();
        for (uint256 i; i < submitted.length; ++i) {
            if (submitted[i].emitter == address(sdgnrs) && submitted[i].topics.length == 3
                && submitted[i].topics[0] == keccak256("RedemptionSubmitted(uint32,uint256,uint32)")
                && uint32(uint256(submitted[i].topics[1])) == holderId) {
                batchId = uint32(uint256(submitted[i].topics[2]));
            }
        }
        assertGt(batchId, 0, "fixture admitted a real redemption batch");

        // Advance to the next wall-day so the upcoming mineFlip requests a fresh VRF — the word
        // that resolves this burn's pool — instead of replaying the now-recorded current-day word.
        vm.warp(block.timestamp + 1 days);

        uint256 preLockSnap = _snapshotPreLock();

        vm.recordLogs();
        game.mineRun(0);
        uint256 reqId = mockVRF.lastRequestId();
        assertTrue(game.rngLocked(), "StakedStonkRedemption: rngLock must engage");
        assertTrue(reqId != 0, "StakedStonkRedemption: VRF request must be pending");

        _perturb(perturbSeed);

        if (perturbSeed % 7 == 0) {
            vm.prank(holder);
            // MIN_BURN_AMOUNT: minimum legal perturbation burn
            try sdgnrs.burn(1e18) returns (uint256, uint256, uint256) {} catch {}
        }

        assertTrue(game.rngLocked(), "StakedStonkRedemption: lock must not lift under perturbation");

        // Deliver to the id live NOW: a stalled daily >= 12h old is retried by the first
        // advance (drain-gate retry), so the pre-perturbation capture can be superseded.
        // The determinism claim rides the WORD, not the request id.
        _deliverMockVrf(mockVRF.lastRequestId(), vrfWord);

        bytes32 perturbedOutputs = _captureStonkRedemptionOutputs(batchId, holderId);

        _revertToPreLock(preLockSnap);
        vm.recordLogs();
        game.mineRun(0);
        uint256 reqIdBaseline = mockVRF.lastRequestId();
        _deliverMockVrf(reqIdBaseline, vrfWord);
        bytes32 baselineOutputs = _captureStonkRedemptionOutputs(batchId, holderId);

        _assertVrfOutputByteIdentity(
            perturbedOutputs,
            baselineOutputs,
            "StakedStonkRedemption: VRF-derived redemption outputs must be byte-identical under mid-window perturbation"
        );
    }

    function test_StakedRedemptionCommitmentSurvivesNextDayBurn_regression() public {
        testFuzz_RngLockDeterminism_StakedStonkRedemption(
            14316, 35000, 80940301956449715265555514883629269286580728405949583951092367079218117361617
        );
    }

    function _captureStonkRedemptionOutputs(uint32 batchId, uint32 holderId) internal returns (bytes32) {
        // Compare the committed batch after its actual consumer runs. Global reserve
        // and custody can also include a later batch closed after a wall-day warp.
        _finishReadConsumers();
        (uint80 tokens, uint96 payout, uint96 base, uint96 escrow, uint16 roll, uint16 reward) =
            sdgnrs.redemptionBatches(batchId);
        assertGt(tokens, 0, "the committed batch is nonempty");
        assertGt(roll, 0, "the committed batch actually resolved");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 claims;
        bytes32 claim;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(sdgnrs) && logs[i].topics.length == 3
                && logs[i].topics[0] == keccak256("RedemptionClaimed(uint32,uint32,uint16,uint256,uint256,uint256)")
                && uint32(uint256(logs[i].topics[1])) == holderId
                && uint32(uint256(logs[i].topics[2])) == batchId) {
                ++claims;
                claim = keccak256(logs[i].data);
            }
        }
        assertEq(claims, 1, "the original claim settled exactly once");
        (uint80 pending,) = sdgnrs.pendingRedemptions(holderId, batchId);
        assertEq(pending, 0, "the original claim is consumed");
        return keccak256(abi.encode(tokens, payout, base, escrow, roll, reward, claim));
    }


    // ════════════════════════════════════════════════════════════════════
    // The router same-tx FREEZE proofs
    //
    // Nudges (`reverseFlip`) are frozen at the request and move only the coinflip:
    // `_applyDailyRng` returns word + `_nudgeCount()` as the coin word, while the per-index
    // lootbox word is derived from the delivered VRF word alone. A same-tx router or
    // box-open call inside the locked window must leave both the nudge count and the
    // consumed per-index word unchanged.
    //
    // The consumed VRF-derived output is captured as the per-index lootbox word published for
    // `purchaseIndex` (`_publishedWord`).
    // ════════════════════════════════════════════════════════════════════

    function _readTotalFlipReversals() internal view returns (uint256) {
        // The frozen nudge count lives in the RNG flags word.
        return RecyclingState.nudgeCount(address(game));
    }

    /// @dev Zero the frozen nudge count, preserving the rest of its word.
    function _zeroTotalFlipReversals() internal {
        RecyclingState.seedNudges(address(game), 0);
    }

    /// @dev Mint FLIP to `who` via the GAME-gated mintForGame_g152734 (the project idiom,
    ///      AfKingConcurrency.t.sol) so they can pay the reverseFlip nudge cost.
    function _fundFlip(address who, uint256 amount) internal {
        if (amount == 0) return;
        vm.prank(ContractAddresses.GAME);
        coin.mintForGame_g152734(who, amount);
    }

    /// @dev Seal a day, queue a lootbox at the next day's write buffer (its word is the one the
    ///      drain consumes) and raise the nudge count before the lock: reverseFlip reverts under it.
    function _stageFreezeRun(address buyer, uint256 seed, uint256 dayWord)
        internal
        returns (uint48 purchaseIndex, uint256 movedReversals)
    {
        vm.deal(buyer, 100 ether);
        _completeDay(dayWord);
        vm.warp(block.timestamp + 1 days); // roll the wall day so the next advance is due

        purchaseIndex = _readLootboxRngIndex();
        vm.prank(buyer);
        game.purchaseOrderFor{value: 1.01 ether}(
            0, 400, BoxOrderLib.boCustomFloor(1 ether), bytes32(0), MintPaymentKind.DirectEth, false
        );

        uint256 nudges = 1 + (seed % 3);
        _fundFlip(buyer, 100_000 ether); // ample FLIP for the compounding nudge cost
        for (uint256 n = 0; n < nudges; n++) {
            (, uint256 cost) = game.rngNudgeQuote();
            vm.prank(buyer);
            try game.reverseFlip(cost) {} catch { break; }
        }
        movedReversals = _readTotalFlipReversals();
        // NON-VACUITY (A): the nudges are staged pre-lock.
        assertGt(movedReversals, 0, "non-vacuity: reverseFlip must move _nudgeCount() pre-lock");
    }

    /// @dev Cross the VRF boundary: the daily lock is held and the per-index word is still unset.
    function _lockForFreezeRun(uint48 purchaseIndex) internal returns (uint256 reqId) {
        game.mineRun(0);
        reqId = mockVRF.lastRequestId();
        assertTrue(game.rngLocked(), "rngLock must engage at the VRF boundary");
        assertTrue(reqId != 0, "VRF request must be pending");
        assertEq(_lootboxRngWord(purchaseIndex), 0, "per-index word must be 0 pre-VRF");
    }

    /// @dev Deliver `vrfWord` to `reqId` and return the word published for `purchaseIndex`.
    function _publishFor(uint256 reqId, uint256 vrfWord, uint48 purchaseIndex) internal returns (uint256) {
        vm.recordLogs();
        _deliverMockVrf(reqId, vrfWord);
        return _publishedWord(vm.getRecordedLogs(), purchaseIndex);
    }

    /// @dev After a perturbation inside the locked window: the lock and nudge count are unchanged,
    ///      and the consumed per-index word matches an unperturbed run from `preLockSnap`. A
    ///      zero-nudge control consumes the same word (nudges reach only the coinflip), and a
    ///      different VRF word consumes a different one, so the identity is not vacuous.
    function _assertFrozenWord(
        uint256 preLockSnap,
        uint256 reqId,
        uint256 vrfWord,
        uint48 purchaseIndex,
        uint256 movedReversals
    ) internal {
        assertTrue(game.rngLocked(), "the perturbation must not abort the freeze");
        assertEq(
            _readTotalFlipReversals(), movedReversals,
            "the perturbation must NOT move _nudgeCount() (frozen request->consume)"
        );
        uint256 perturbedWord = _publishFor(reqId, vrfWord, purchaseIndex);
        assertTrue(perturbedWord != 0, "per-index word must be set post-VRF");

        // ---- baseline run: SAME word, SAME reversals, NO perturbation ----
        _revertToPreLock(preLockSnap);
        game.mineRun(0);
        uint256 baselineWord = _publishFor(mockVRF.lastRequestId(), vrfWord, purchaseIndex);
        _assertVrfOutputByteIdentity(
            bytes32(perturbedWord),
            bytes32(baselineWord),
            "the advance-consumed per-index word must be byte-identical with vs without the same-tx perturbation (freeze)"
        );

        _revertToPreLock(preLockSnap);
        _zeroTotalFlipReversals();
        assertEq(_readTotalFlipReversals(), 0, "control: reversals zeroed");
        game.mineRun(0);
        uint256 controlWord = _publishFor(mockVRF.lastRequestId(), vrfWord, purchaseIndex);
        assertEq(controlWord, baselineWord, "nudges never reach the consumed word");

        _revertToPreLock(preLockSnap);
        game.mineRun(0);
        uint256 otherWord = _publishFor(mockVRF.lastRequestId(), vrfWord ^ 2, purchaseIndex);
        assertTrue(otherWord != baselineWord, "non-vacuity: the consumed word follows the VRF word");
    }

    /// @notice Engine calls during the lock: a mineFlip inside the locked window leaves the nudge
    ///         count and the consumed per-index word unchanged.
    function testFuzz_RngLockDeterminism_AutoBuyDuringLockSafe(uint256 seed) public {
        uint256 vrfWord = uint256(keccak256(abi.encode("tst01-autobuy-word", seed)));
        // Bias the perturbation to the two engine classes (9 full call / 10 bounded step); the
        // freeze must hold for ANY seed though.
        uint256 perturbSeed = 9 + (seed % 2);

        (uint48 purchaseIndex, uint256 movedReversals) =
            _stageFreezeRun(makeAddr("tst01-autobuy-lootbox-buyer"), seed, 0xDEAD0901);

        uint256 preLockSnap = _snapshotPreLock();
        uint256 reqId = _lockForFreezeRun(purchaseIndex);
        _perturb(perturbSeed);
        _assertFrozenWord(preLockSnap, reqId, vrfWord, purchaseIndex, movedReversals);
    }

    /// @notice Freeze leg: `claimWhalePass()` during the lock is refused with RngLocked, keeps the
    ///         pending half passes, and leaves the consumed per-index word unchanged.
    /// @dev The claimant is registered and holds 1..5 half passes (written directly; a box open
    ///      would need a whale-pass roll), so the call reaches the queueing body, whose far-future
    ///      levels the lock refuses.
    function testFuzz_RngLockDeterminism_ClaimWhalePassDuringLockSafe(uint256 seed) public {
        uint256 vrfWord = uint256(keccak256(abi.encode("tst01-claim-word", seed)));
        address claimant = makeAddr("tst01-claim-claimant");

        (uint48 purchaseIndex, uint256 movedReversals) =
            _stageFreezeRun(makeAddr("tst01-claim-lootbox-buyer"), seed, 0xDEAD0904);

        uint32 claimantId = _giveWalletId(claimant);
        uint256 preloadedClaims = 1 + (seed % 5);
        FreezeFixtures.setHalfPasses(address(game), claimantId, preloadedClaims);
        assertEq(
            FreezeFixtures.halfPasses(address(game), claimantId), preloadedClaims,
            "claim: pre-load whalePassClaims[claimant] must take effect (vm.store oracle)"
        );

        uint256 preLockSnap = _snapshotPreLock();
        uint256 reqId = _lockForFreezeRun(purchaseIndex);

        vm.prank(claimant);
        vm.expectRevert(DegenerusGameStorage.RngLocked.selector);
        game.claimWhalePass(0);
        assertEq(
            FreezeFixtures.halfPasses(address(game), claimantId), preloadedClaims,
            "claim: whalePassClaims[claimant] must survive the locked-window claim attempt"
        );

        _assertFrozenWord(preLockSnap, reqId, vrfWord, purchaseIndex, movedReversals);
    }

    /// @dev Position of `who`'s first queue entry in physical buffer `index` (within that buffer's
    ///      write count or sealed read count); (false, 0) when it holds none.
    function _boxPosition(uint48 index, address who) internal view returns (bool found, uint256 pos) {
        uint32 id = game.walletIdOf_g3120(who);
        uint256 n = RecyclingState.boxCount(address(game), index);
        for (; pos < n; ++pos) {
            if (id != 0 && BoxOrderLib.boId(RecyclingState.boxEntry(address(game), index, pos)) == id) return (true, pos);
        }
        return (false, 0);
    }

    /// @dev The box-owed signal: `who` has an entry queued in buffer `index`.
    function _boxQueued(uint48 index, address who) internal view returns (bool found) {
        (found,) = _boxPosition(index, who);
    }

    /// @dev The opened oracle over a log window that starts after the box was queued: the game emitted
    ///      an event indexed by `who` (the entry's resolution reports rewards, spins or the open
    ///      itself to its wallet; the keeper's calls emit nothing else for that wallet). Not state
    ///      based: the same call that completes the cohort may seal the next one and reset the cursor.
    function _boxOpened(Vm.Log[] memory logs, address who) internal view returns (bool) {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(game) && logs[i].topics.length > 1
                && (logs[i].topics[0] == keccak256("LootBoxOpened(uint32,uint48,uint256,uint24,uint32,uint256,bool)")
                    || logs[i].topics[0] == keccak256("BoxSpin(uint32,uint64,uint256,uint256,uint256)"))
                && uint32(uint256(logs[i].topics[1])) == game.walletIdOf_g3120(who)) return true;
        }
        return false;
    }

    /// @dev State oracle: `index` is the sealed read buffer and its cursor has moved past `who`'s entry.
    function _boxSettled(uint48 index, address who) internal view returns (bool) {
        (bool found, uint256 pos) = _boxPosition(index, who);
        if (!found || index != RecyclingState.readBuffer(address(game))) return false;
        uint256 cursor = (uint256(vm.load(address(game), bytes32(GameSlots.BOX_CURSOR))) >> (GameSlots.BOX_CURSOR_OFFSET * 8))
            & type(uint48).max;
        return cursor > pos;
    }

    /// @notice No marooned boxes (no open during the lock + post-unlock engine open).
    /// @dev Two faithful sub-proofs, NO storage forging of the lock state:
    ///   (1) DURING a genuine daily rngLock: boxesPending()==false, a keeper mineFlip cannot open
    ///       the box, and the queued box is NOT consumed by the lock — it is preserved (openable)
    ///       at its index, so nothing is stranded.
    ///   (2) AFTER the lock clears: the box's per-index word landed (not orphaned), and the SAME
    ///       box opens — the engine's human-box stage materializes it (order marked processed).
    ///       The human-box frontier + boxesPending are exercised on a word-ready read buffer via
    ///       the word-inject idiom so the stage walks a word-ready box.
    /// (1)+(2) prove the freeze defers — never drops — the queued box.
    function testAutoOpenNoMaroonedBoxesAfterUnlock() public {
        address boxOwner = makeAddr("tst01-no-maroon-owner");
        address keeper = makeAddr("tst01-no-maroon-keeper");
        vm.deal(boxOwner, 100 ether);
        vm.deal(keeper, 100 ether);
        vm.deal(address(game), 1_000 ether);

        _completeDay(0xDEAD0903);
        vm.warp(block.timestamp + 1 days);

        // Queue a real lootbox-mode box (first-deposit enqueue) at the round's index.
        uint48 boxIndex = _readLootboxRngIndex();
        vm.prank(boxOwner);
        game.purchaseOrderFor{value: 1.01 ether}(
            0, 400, BoxOrderLib.boCustomFloor(1 ether), bytes32(0), MintPaymentKind.DirectEth, false
        );
        assertTrue(
            _boxQueued(boxIndex, boxOwner),
            "no-maroon: box queued + un-opened (first-deposit signal present)"
        );

        // ---- (1) DURING a genuine daily rngLock: no box opens, the box is not consumed ----
        uint256 reqId = _advanceToVrfRequestBoundary();
        assertTrue(game.rngLocked(), "no-maroon: rngLock engaged");
        assertFalse(game.boxesPending(), "no-maroon: boxesPending() false during lock");
        vm.prank(keeper);
        // The engine: must not abort the lock (box stages never run under it); it either finds
        // other work or waits on the word — any other failure is a bug.
        try game.mineRun(0) {} catch (bytes memory reason) {
            assertEq(bytes4(reason), bytes4(keccak256("RngNotReady()")), "no-maroon: only a word wait stops the call");
        }
        assertTrue(
            _boxQueued(boxIndex, boxOwner),
            "no-maroon: the queued box is NOT consumed by the lock (deferred, not dropped)"
        );
        assertTrue(game.rngLocked(), "no-maroon: the keeper call does not abort the lock");
        assertFalse(_boxSettled(boxIndex, boxOwner), "no-maroon: no box opens during rngLock");

        // ---- (2) AFTER the lock clears: the box's word landed (not orphaned), the box opens ----
        vm.recordLogs();
        _deliverMockVrf(reqId, uint256(keccak256("tst01-no-maroon-word")));
        Vm.Log[] memory deliverLogs = vm.getRecordedLogs();
        assertFalse(game.rngLocked(), "no-maroon: lock cleared post-VRF");
        assertTrue(
            _publishedWord(deliverLogs, boxIndex) != 0,
            "no-maroon: the box index's per-index word landed (not orphaned/zeroed by the lock)"
        );
        // The box is openable at its index — it materializes post-unlock; none stranded. The
        // keeper's own human-box stage opens the read cohort before any later request may
        // retire the buffer, and further mining must not revert unexpectedly on the drained
        // cohort. An open advances boxCursor past the entry.
        vm.recordLogs();
        vm.startPrank(boxOwner);
        _mineAll(16);
        vm.stopPrank();
        assertTrue(
            _boxOpened(deliverLogs, boxOwner) || _boxOpened(vm.getRecordedLogs(), boxOwner),
            "no-maroon: the deferred box materializes post-unlock (first-deposit signal zeroed)"
        );
        _settleMidday();

        // ---- human-box frontier + boxesPending on a word-ready read buffer (cursor-intact open) ----
        // A fresh box at the then-active index with its word present: boxesPending() flips true
        // (unlocked) and the engine's human-box stage opens it — the SAME-boxes-open guarantee.
        address boxOwner2 = makeAddr("tst01-no-maroon-owner2");
        vm.deal(boxOwner2, 100 ether);
        uint48 queuedIndex = _readLootboxRngIndex();
        vm.prank(boxOwner2);
        game.purchaseOrderFor{value: 1.01 ether}(
            0, 400, BoxOrderLib.boCustomFloor(1 ether), bytes32(0), MintPaymentKind.DirectEth, false
        );
        assertTrue(_boxQueued(queuedIndex, boxOwner2), "no-maroon: 2nd box queued at the round's index");
        // Two physical buffers: the seeded session makes queuedIndex the read side (the write
        // side flips to queuedIndex ^ 1), with its word landed there.
        RecyclingState.seedWord(address(game), queuedIndex, keccak256("tst01-no-maroon-word2"));
        assertGt(RecyclingState.currentWord(address(game)), 1);
        assertEq(_readLootboxRngIndex(), queuedIndex ^ 1, "no-maroon: LR_INDEX advanced past the queued box (now finalized)");
        FreezeFixtures.parkBoxFrontier(address(game), queuedIndex); // start the human-box stage at this buffer's first entry
        assertFalse(game.rngLocked(), "no-maroon: unlocked for the cursor-open");
        assertTrue(game.boxesPending(), "no-maroon: boxesPending() true once the finalized-index word lands");
        vm.recordLogs();
        vm.prank(keeper);
        game.mineRun(0);
        assertTrue(
            _boxOpened(vm.getRecordedLogs(), boxOwner2),
            "no-maroon: the cursor-opened box materialized (signal zeroed) - none marooned"
        );
    }
}
