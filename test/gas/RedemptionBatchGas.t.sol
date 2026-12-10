// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {AutomaticRedemptionSettlementTest} from "../fuzz/AutomaticRedemptionSettlement.t.sol";
import {sDGNRS} from "../../contracts/sDGNRS.sol";
import {Vm} from "forge-std/Vm.sol";
import {GameFunding} from "../helpers/GameFunding.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MineFlipGasBounds as GasBounds} from "../../contracts/libraries/MineFlipGasBounds.sol";
import {MineFlipGas} from "../../contracts/libraries/MineFlipGas.sol";
import {GlamsterdamReprice} from "../helpers/GlamsterdamReprice.sol";
import {ColdFirstReprice} from "../helpers/ColdFirstReprice.sol";

contract RedemptionBatchGasTest is AutomaticRedemptionSettlementTest, ColdFirstReprice {
    function _coolSettlementState() internal {
        vm.cool(address(game));
        vm.cool(address(sdgnrs));
        vm.cool(address(coinflip));
        vm.cool(address(mockStETH));
        vm.cool(ContractAddresses.GAME_AFKING_MODULE);
        vm.cool(ContractAddresses.GAME_LOOTBOX_MODULE);
        vm.cool(ContractAddresses.GAME_MINT_MODULE);
        vm.cool(ContractAddresses.GAME_FOILPACK_MODULE);
        vm.cool(ContractAddresses.GAME_BOON_MODULE);
        vm.cool(ContractAddresses.GAME_DEGENERETTE_MODULE);
    }

    /// @dev Redemption amounts can span the full available backing.
    /// The full custom order stays bounded by twenty boxes even at aggregate ETH scale.
    function testFuzz_ColdLargeLootboxFitsOrderBound(uint256 seed, uint128 size) public {
        uint256 amount = bound(size, 20 ether, 120_000_000 ether);
        GameFunding.reserve(amount);
        uint256 word = uint256(keccak256(abi.encode(seed))) | 2;
        uint32 aliceId = game.walletIdOf_g3120(alice);
        _coolSettlementState();
        uint256 before = gasleft();
        vm.prank(address(sdgnrs));
        game.resolveRedemptionLootbox(aliceId, amount, word, 30_000, 1);
        uint256 used = before - gasleft() + 21_000;
        assertLe(used, GasBounds.HUMAN_ENTRY_GAS + GasBounds.REDEMPTION_BOXES_MAX * GasBounds.HUMAN_BOX_GAS);
        // The beneficiary checkpoint that carries this leg (sDGNRS._runRedemptionWork admission)
        // stays under 10M as declared.
        assertLt(GasBounds.REDEMPTION_BASE_GAS + GasBounds.HUMAN_ENTRY_GAS
            + GasBounds.REDEMPTION_BOXES_MAX * GasBounds.HUMAN_BOX_GAS + GasBounds.REDEMPTION_TAIL_GAS
            + MineFlipGas.CHECK_RESERVE, 10_000_000, "declared redemption beneficiary checkpoint under 10M");
    }

    function testFuzz_ColdWholeClaimFitsItsReservation(uint256 word, uint16 rollSeed, uint128 backingSeed) public {
        // The retired 160 ETH cap no longer limits a beneficiary.
        GameFunding.credit(2, bound(backingSeed, 10_000 ether, 120_000_000 ether));
        uint32 day = _openBatchId();
        _burnAtMaximumActivity(sdgnrs.totalSupply() * 16 / 1000);
        uint16 roll = uint16(21 + uint256(rollSeed) % 155);
        _resolve(day, roll, word > 1 ? word : 99);
        uint256 rolled = _claimBase(alice, day) * roll / 100;
        uint256 chunks = _boxes(rolled - rolled / 2);
        uint256 beneficiaryBefore = game.claimableWinningsOf(alice);
        _coolSettlementState();
        vm.recordLogs();
        vm.prank(address(game));
        uint256 beforeGas = gasleft();
        bool done = sdgnrs.runRedemptionWork(settlementWord, 9_000_000).done;
        uint256 used = beforeGas - gasleft() + 21_000;
        assertTrue(done);
        _assertPaid(day, rolled, beneficiaryBefore, false);
        assertEq(sdgnrs.pendingRedemptionEthValue(), 0);
        assertLe(used, _declared(chunks), "whole beneficiary fits admission bound");
    }

    function _burnAtMaximumActivity(uint256 amount) private {
        vm.mockCall(address(game), abi.encodeWithSelector(game.playerActivityScore.selector, alice),
            abi.encode(uint256(30_000), game.walletIdOf_g3120(alice)));
        _burn(alice, amount);
        vm.clearMockedCalls();
    }

    function _assertPaid(uint32 batch, uint256 rolled, uint256 beforeCredit, bool withEscrow) private {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (bool found, uint256 direct,) = _claimedLegs(logs, alice, batch);
        assertTrue(found, "claim must emit its committed payout");
        assertEq(direct, rolled / 2);
        assertGe(game.claimableWinningsOf(alice), beforeCredit + direct, "beneficiary receives fixed-budget credit");
        if (withEscrow) {
            bool flipPaid;
            for (uint256 i; i < logs.length; ++i) {
                if (logs[i].emitter == address(sdgnrs) && logs[i].topics[0] == CLAIMED_TOPIC) {
                    (,,,uint256 flip) = abi.decode(logs[i].data, (uint16,uint256,uint256,uint256));
                    flipPaid = flip != 0;
                }
            }
            assertTrue(flipPaid, "winning escrow executes creditFlip_g317");
        }
    }

    function _boxes(uint256 lootbox) private pure returns (uint256 count) {
        if (lootbox < 0.01 ether) return 0;
        count = (lootbox - 1) / 1 ether + 1;
        if (count > 20) count = 20;
    }
    function _declared(uint256 boxes) private pure returns (uint256) {
        return GasBounds.REDEMPTION_BASE_GAS + GasBounds.REDEMPTION_TAIL_GAS
            + (boxes == 0 ? 0 : GasBounds.HUMAN_ENTRY_GAS + boxes * GasBounds.HUMAN_BOX_GAS);
    }
    function _singleClaim(uint256 base, uint16 roll, uint256 word, bool withEscrow)
        private returns (uint32 day, uint256 rolled, uint256 boxes)
    {
        day = _openBatchId();
        uint256 supply = sdgnrs.totalSupply();
        if (withEscrow) {
            _seedFlipBacking(1_000_000);
        }
        _burnAtMaximumActivity(base * supply / 10_000 ether);
        if (withEscrow) {
            word = _wordForRollFrom(roll, word);
            while (_synthReward(word, day) == 0) word = _wordForRollFrom(roll, word + 1);
        }
        _resolve(day, roll, word);
        if (withEscrow) {
            (,,,uint96 escrow,,) = sdgnrs.redemptionBatches(day);
            assertGt(escrow, 0);
        }
        rolled = _claimBase(alice, day) * roll / 100;
        boxes = _boxes(rolled - rolled / 2);
    }

    function coldSingleClaim(uint256 base, uint16 roll, uint256 word, bool withEscrow)
        external returns (uint256 used, uint256 boxes)
    {
        require(msg.sender == address(this), "calibration self-call");
        uint32 day;
        uint256 rolled;
        (day, rolled, boxes) = _singleClaim(base, roll, word, withEscrow);
        uint256 beneficiaryBefore = game.claimableWinningsOf(alice);
        _coolSettlementState();
        vm.recordLogs();
        vm.prank(address(game));
        uint256 beforeGas = gasleft();
        assertTrue(sdgnrs.runRedemptionWork(settlementWord, 9_000_000).done);
        used = beforeGas - gasleft() + 21_000;
        _assertPaid(day, rolled, beneficiaryBefore, withEscrow);
        assertEq(sdgnrs.pendingRedemptionEthValue(), 0);
    }

    /// @dev Per-order calibration: the cold maximum over words and the won-escrow
    ///      leg for beneficiaries with 0, 5, 10 and 20 custom boxes. Each stays inside its
    ///      admission, and the largest beneficiary's admission stays inside one 10M chunk.
    function test_ColdSingleBeneficiaryOrderShapes() public {
        uint256[5] memory bases = [uint256(0.01 ether), 5.7 ether, 11.4 ether, 28.5 ether, 160 ether];
        uint256[5] memory expect = [uint256(0), 5, 10, 20, 20];
        for (uint256 s; s < 5; ++s) {
            uint256 worst;
            uint256 words = s == 4 ? 12 : s == 3 ? 24 : 48;
            for (uint256 w; w < words; ++w) {
                for (uint256 e; e < 2; ++e) {
                    uint256 snap = vm.snapshotState();
                    (uint256 used, uint256 chunks) = this.coldSingleClaim(
                        bases[s], 175, uint256(keccak256(abi.encode("chunk shape", s, w))), e == 1
                    );
                    assertEq(chunks, expect[s], "shape box count");
                    assertLe(used, _declared(chunks), "cold beneficiary fits its admission");
                    if (used > worst) worst = used;
                    vm.revertToStateAndDelete(snap);
                }
            }
            emit log_named_uint(string.concat("REDEEM cold max, boxes=", vm.toString(expect[s])), worst);
            uint256 fixedBudget = _declared(expect[s]) - GasBounds.REDEMPTION_TAIL_GAS;
            assertLt(worst, fixedBudget, "whole-worker cost is below even the self-call budget");
            emit log_named_uint(string.concat("REDEEM fixed budget, boxes=", vm.toString(expect[s])), fixedBudget);
            emit log_named_uint(string.concat("REDEEM conservative headroom, boxes=", vm.toString(expect[s])), fixedBudget - worst);
        }
        // The admitted self-call keeps its whole bound after EIP-150 retention.
        uint256 head = GasBounds.REDEMPTION_BASE_GAS + GasBounds.HUMAN_ENTRY_GAS + 20 * GasBounds.HUMAN_BOX_GAS;
        assertLe(head + head / 63 + 12_000 + GasBounds.REDEMPTION_TAIL_GAS + 2_000, 10_000_000,
            "maximum beneficiary admission is one realistic chunk");
    }

    /// @dev Glamsterdam, the beneficiary without a lootbox leg over the Osaka sweep's words: its
    ///      claim and the batch finish run under canRun(REDEMPTION_BASE_GAS, REDEMPTION_TAIL_GAS).
    ///      The won escrow adds the FLIP credit. Every case is measured cold before any is recorded.
    function test_GlamsterdamColdNoBoxBeneficiary() public {
        bytes memory data;
        uint256[96] memory cold;
        uint256 maxCold;
        bytes32[96] memory results;
        uint256 base = vm.snapshotState();
        for (uint256 c; c < 96; ++c) {
            (, uint256 rolled, uint256 boxes) = _singleClaim(0.01 ether, 175,
                uint256(keccak256(abi.encode("chunk shape", uint256(0), c >> 1))), c & 1 == 1);
            assertEq(boxes, 0, "no lootbox leg");
            uint256 beneficiaryBefore = game.claimableWinningsOf(alice);
            data = abi.encodeCall(sdgnrs.runRedemptionWork, (settlementWord, uint256(9_000_000)));
            bytes memory result;
            (cold[c], result) = _coldFrame(address(sdgnrs), address(game), data, 9_500_000);
            results[c] = keccak256(result);
            if (cold[c] > maxCold) maxCold = cold[c];
            assertTrue(abi.decode(result, (MineFlipGas.Result)).done);
            assertGe(game.claimableWinningsOf(alice), beneficiaryBefore + rolled / 2, "direct half credited");
            assertEq(sdgnrs.pendingRedemptionEthValue(), 0);
            assertTrue(vm.revertToState(base));
        }
        GlamsterdamReprice.Result memory worst;
        uint256 mostSlots;
        for (uint256 c; c < 96; ++c) {
            // B: the batch words of the settling batch, and the beneficiary's claimable word (a
            // redemption needs a wallet id, _submitGamblingClaimFrom; registration seeds the 1-wei
            // sentinel, _registerWallet, which no debit removes). Declared in every case: the
            // revert to `base` also reverts this contract's storage.
            _declareRedemptionBatches();
            _declare(address(game), _balancesSlot(game.walletIdOf_g3120(alice)), DECL_B);
            _singleClaim(0.01 ether, 175, uint256(keccak256(abi.encode("chunk shape", uint256(0), c >> 1))), c & 1 == 1);
            data = abi.encodeCall(sdgnrs.runRedemptionWork, (settlementWord, uint256(9_000_000)));
            GlamsterdamReprice.Result memory r =
                this.coldFirstReplay(address(sdgnrs), address(game), data, 9_500_000, cold[c], results[c]);
            uint256 total = r.glamsterdamExec + r.stateGas;
            assertLe(total, GasBounds.REDEMPTION_BASE_GAS + GasBounds.REDEMPTION_TAIL_GAS,
                "REDEMPTION_BASE_GAS + REDEMPTION_TAIL_GAS");
            _assertPessimal(r, GasBounds.REDEMPTION_BASE_GAS + GasBounds.REDEMPTION_TAIL_GAS);
            assertLt(total, 10_000_000, "Glamsterdam redemption checkpoint under 10M");
            if (total > worst.glamsterdamExec + worst.stateGas) worst = r;
            if (r.newSlots > mostSlots) mostSlots = r.newSlots;
            assertTrue(vm.revertToState(base));
        }
        vm.deleteStateSnapshot(base);
        _report("no_box_beneficiary_claim_and_finish", worst, GasBounds.REDEMPTION_BASE_GAS + GasBounds.REDEMPTION_TAIL_GAS);
        emit log_named_uint("worst_new_slots", worst.newSlots);
        emit log_named_uint("most_new_slots", mostSlots);
        emit log_named_uint("osaka_max_cold_frame", maxCold);
    }

    function test_ColdTwentyBoxBeneficiaryThroughRouter() public {
        uint32 day = _openBatchId();
        _burn(alice, sdgnrs.totalSupply() * 16 / 1000);
        _resolve(day, 175, 99);
        assertEq(_claimBase(alice, day), 160 ether);
        uint256 used = _coldRouterGas();
        emit log_named_uint("cold_maximum_redemption_router_gas", used);
        // Per-chunk: the twenty-box beneficiary is one indivisible chunk whose declared admission
        // bound stays inside the 10M realistic chunk limit (its actual cost is pinned against the
        // bound by testFuzz_ColdWholeClaimFitsItsReservation).
        assertLe(
            GasBounds.REDEMPTION_BASE_GAS + GasBounds.HUMAN_ENTRY_GAS + 20 * GasBounds.HUMAN_BOX_GAS + GasBounds.REDEMPTION_TAIL_GAS,
            uint256(10_000_000),
            "maximum beneficiary chunk bound"
        );
        assertEq(sdgnrs.pendingRedemptionEthValue(), 0, "the twenty-box claim settled");
    }
    uint256 private cohortSize;

    function _queueBurners(uint256 n, uint256 amount) private returns (address[] memory players) {
        (uint256 preview,) = sdgnrs.previewBurnValue(amount);
        assertGe(preview, sdgnrs.MIN_REDEMPTION_VALUE(), "cohort burns meet admission");
        cohortSize = n;
        players = new address[](n);
        for (uint256 i; i < n; ++i) {
            players[i] = address(uint160(0xC01000 + i));
            vm.prank(address(game));
            assertEq(sdgnrs.transferFromPool_g106128(sDGNRS.Pool.Whale, players[i], amount), amount);
            _burn(players[i], amount);
        }
    }

    /// @dev One cold keeper call with a realistic 10M allowance: it must succeed and make progress.
    ///      The engine keeps admitting chunks while the allowance covers the next declared bound, so
    ///      the whole call's gas is reported, not bounded; per-chunk bounds are asserted separately.
    function _coldRouterGas() private returns (uint256 used) {
        used = _coldRouterGasWith(10_000_000);
    }

    function _coldRouterGasWith(uint256 allowance) private returns (uint256 used) {
        _coolSettlementState();
        uint256 beforeGas = gasleft();
        game.mineRun{gas: allowance}(0);
        used = beforeGas - gasleft() + 21_000;
    }

    function test_ColdMultipleTwentyBoxBeneficiariesAndContinuation() public {
        uint32 day = _openBatchId();
        address[] memory players = _queueBurners(3, sdgnrs.totalSupply() * 16 / 1000);
        _resolve(day, 175, 99);
        // A 7M call admits its mandatory first beneficiary, then defers the remaining orders.
        emit log_named_uint("cold_two_maximum_router_gas", _coldRouterGasWith(7_000_000));
        (uint128 base,) = sdgnrs.pendingRedemptions(game.walletIdOf_g3120(players[2]), day);
        assertGt(base, 0, "next beneficiary remains whole");
        assertTrue(sdgnrs.redemptionSettlementPending_g153837());
        emit log_named_uint("cold_maximum_continuation_router_gas", _coldRouterGas());
        if (sdgnrs.redemptionSettlementPending_g153837()) _coldRouterGas();
        assertEq(sdgnrs.pendingRedemptionEthValue(), 0);
    }

    function test_ColdManyMinimumBeneficiaries() public {
        uint32 day = _openBatchId();
        _queueBurners(45, _minimumLiveBurn());
        _resolve(day, 175, 99);
        emit log_named_uint("cold_45_dust_router_gas", _coldRouterGas());
        assertEq(sdgnrs.pendingRedemptionEthValue(), 0);
        assertFalse(sdgnrs.redemptionSettlementPending_g153837());
    }

    function test_ColdTwentyBoxBeneficiaryMiddleOfMixedBatch() public {
        uint32 day = _openBatchId();
        uint256 minimum = _minimumLiveBurn();
        address[] memory players = _queueBurners(3, minimum);
        uint256 topup = (sdgnrs.totalSupply() + _escrow()) * 16 / 1000 - minimum;
        vm.prank(address(game));
        assertEq(sdgnrs.transferFromPool_g106128(sDGNRS.Pool.Whale, players[1], topup), topup);
        _burn(players[1], topup);
        _resolve(day, 175, 99);
        assertEq(_claimBase(players[1], day), 160 ether);
        emit log_named_uint("cold_mixed_batch_maximum_middle_gas", _coldRouterGas());
        assertFalse(sdgnrs.redemptionSettlementPending_g153837());
        assertEq(sdgnrs.pendingRedemptionEthValue(), 0);
    }

    /// @dev The fixture records the cohort size; the public cursor measures progress.
    ///      No dependency on the alternating player lists' physical storage slots.
    function _left() private view returns (uint256) {
        return sdgnrs.redemptionSettlementPending_g153837() ? cohortSize - _redemptionCursor() : 0;
    }

    /// @dev Settle the cohort through Redemption-stage steps until exactly one beneficiary is left:
    ///      large steps while they keep one claim queued, then single-claim steps.
    function _drainToLastClaim() private {
        uint256 allowance = 9_000_000;
        while (_left() > 1) {
            uint256 before = _left();
            uint256 snap = vm.snapshotState();
            vm.prank(address(game));
            _process(allowance);
            if (sdgnrs.redemptionSettlementPending_g153837() && _left() >= 1 && _left() < before) continue;
            assertTrue(vm.revertToState(snap));
            if (allowance > 1_000_000) allowance /= 2;
            else _settleOneClaim();
        }
        assertEq(_left(), 1, "harness: one beneficiary left");
    }

    /// @dev The call that settles a cohort's last beneficiary also clears the cohort. That clear
    ///      must not rescan the beneficiaries already consumed: the finishing router call for a
    ///      2,000-claim cohort costs what it costs for a 2-claim cohort.
    function test_ColdLongCohortFinishClearsInConstantTime() public {
        uint32 day = _openBatchId();
        uint256 snap = vm.snapshotState();
        _queueBurners(2, _minimumLiveBurn());
        _resolve(day, 100, 99);
        _drainToLastClaim();
        uint256 shortFinish = _coldRouterGas();
        assertFalse(sdgnrs.redemptionSettlementPending_g153837());
        assertTrue(vm.revertToState(snap));

        _queueBurners(2000, _minimumLiveBurn());
        _resolve(day, 100, 99);
        _drainToLastClaim();
        uint256 used = _coldRouterGas();
        emit log_named_uint("cold_2_claim_cohort_finish_router_gas", shortFinish);
        emit log_named_uint("cold_2000_claim_cohort_finish_router_gas", used);
        assertLe(used, 500_000, "the finishing call stays small");
        assertLe(used, shortFinish + 5_000, "cleanup must not rescan already-consumed beneficiaries");
        assertFalse(sdgnrs.redemptionSettlementPending_g153837());
        assertEq(sdgnrs.pendingRedemptionEthValue(), 0);
    }

}
