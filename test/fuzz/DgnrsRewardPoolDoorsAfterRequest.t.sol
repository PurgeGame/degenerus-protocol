// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {sDGNRS} from "../../contracts/sDGNRS.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {IVaultAffiliateClaim, IVaultBatchAffiliateClaim} from "../../contracts/interfaces/IVaultPlayerActions.sol";
import {DegenerusVaultShare} from "../../contracts/DegenerusVault.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {DegenerusGameDegeneretteModule} from "../../contracts/modules/DegenerusGameDegeneretteModule.sol";
import {EntropyLib} from "../../contracts/libraries/EntropyLib.sol";
import {RngTags} from "../../contracts/libraries/RngTags.sol";

/// @dev The module's own spin derivation (the spin seeds of `_rollBetSpin`), exposed so the test can
///      check its hard-coded word.
contract RewardDoorSpinCheck is DegenerusGameDegeneretteModule {
    function score(uint256 word, uint8 symbol, uint8 spin) external pure returns (uint8) {
        uint256 resultSeed = EntropyLib.hash3(RngTags.BET_HOUSE, word, spin);
        uint256 spinSeed = EntropyLib.hash4(RngTags.BET_PLAYER, word, symbol, spin);
        return _rollSpin(spinSeed, resultSeed, symbol, 0).score;
    }

    /// @notice The score of the ETH box spin `resolveEthSpinFromBox` rolls for `seed` and `symbol`.
    function boxScore(uint256 seed, uint8 symbol) external pure returns (uint8) {
        return _rollSpin(seed, EntropyLib.hash2(RngTags.SPIN_HOUSE, seed), symbol, 0).score;
    }
}

/// @title DgnrsRewardPoolDoorsAfterRequest -- doors that write the sDGNRS pools while an award is pending.
/// @notice A 10-spin ETH Degenerette bet is placed before a request. The request's word is hard-coded so
///         that spin 9 of symbol 0 scores 7, so the bet's settlement draws the Reward pool through
///         `_awardDegeneretteDgnrs`. Between the request and the consumption of its word, doors that
///         write `sDGNRS.poolBalances` run: both overloads of `claimAffiliateDgnrs` and the Vault's own
///         claim through the owner's direct action (daily window, at the request that opens level 1),
///         and `purchaseDeityPass`, `claimFoilMatch` and `claimFoilMatchMany` (mid-day window; the
///         foil claims are closed under the daily lock, asserted with their refusal). Each door is
///         asserted to have landed and moved the pool it writes; the award runs in both twins, and
///         the identity records every protocol contract emits under the pending word match between
///         the twins. Masked are the amount words that follow live pool reads at settlement: the
///         daily snapshot, the ETH win amounts, the box and credit amounts set by the ETH win cap on
///         the future pool, the coinflip stake updates' credit and running total, and the sDGNRS
///         transfer amounts. Whether an ETH win meets the cap reads the future pool, so the cap
///         record is kept out of the ordered comparison and each one must name a player whose
///         resolution is in the session. The award amount reads the live Reward pool, so a door
///         that draws that pool changes it and the mid-day test reports both.
contract DgnrsRewardPoolDoorsAfterRequest is DeployProtocol {
    uint256 private constant WORD = 110886797286410236826923094634442968356882812948796104763735715001506240525673;
    uint8 private constant SYMBOL = 0;
    uint8 private constant WIN_SPIN = 9;
    uint8 private constant SPINS = 10;
    bytes32 private constant MINER_WORK_SIG = keccak256("MinerWork(address,uint8,uint256,uint256)");
    bytes32 private constant PAYOUT_CAPPED_SIG = keccak256("PayoutCapped(uint32,uint256,uint256)");
    bytes32 private constant AFF_CLAIMED_SIG = keccak256("AffiliateDgnrsClaimed(uint32,uint24,address,uint256,uint256)");
    bytes32 private constant FOIL_CLAIMED_SIG = keccak256("FoilMatchClaimed(uint32,uint24,uint256,uint8,uint256)");
    bytes32 private constant PRIZE_POOLS_SLOT = bytes32(GameSlots.PRIZE_POOLS_PACKED);
    uint256 private constant POOL_HALF_MASK = (uint256(1) << 128) - 1;
    uint256 private constant FOIL_LINES_SHIFT = 56;
    uint256 private constant FOIL_DRAW_SEED_SHIFT = 88;
    uint256 private constant FOIL_BUYERS = 4;
    bytes32 private constant CODE_BOB = bytes32("RPDBOB");
    bytes32 private constant CODE_CAROL = bytes32("RPDCAROL");
    bytes32 private constant CODE_VAULT = bytes32("VAULT");

    address private bettor = address(0xD1);
    address private bob = address(0xD2);
    address private carol = address(0xD3);
    address private claimer = address(0xD4);
    address private keeper = address(0xD5);
    address private buyer = address(0xD6);
    address private deityBuyer = address(0xD7);
    uint256 private buyerNonce;

    RewardDoorSpinCheck private spinCheck;

    /// @dev Each isolated test transaction receives its own block environment; the mid-day request
    ///      is priced off the base fee.
    modifier pricedBlock() {
        vm.fee(1 gwei);
        _;
    }

    function setUp() public {
        _deployProtocol();
        spinCheck = new RewardDoorSpinCheck();
        vm.warp(block.timestamp + 1 days);
        mockVRF.fundSubscription(1, 1_000 ether);
        vm.deal(address(game), 100_000 ether);
        _complete();
        address[7] memory who = [bettor, bob, carol, claimer, keeper, buyer, deityBuyer];
        for (uint256 i; i < who.length; ++i) {
            _giveWalletId(who[i]);
            vm.deal(who[i], 50_000 ether);
        }
        vm.prank(bob);
        affiliate.createAffiliateCode(CODE_BOB, 0);
        vm.prank(carol);
        affiliate.createAffiliateCode(CODE_CAROL, 0);
        assertGe(spinCheck.score(WORD, SYMBOL, WIN_SPIN), 7, "the hard-coded word gives spin 9 a 7-match");
    }

    // ------------------------------------------------------------------------------------------
    // Affiliate claims at the request that opens level 1
    // ------------------------------------------------------------------------------------------

    /// Both overloads of `claimAffiliateDgnrs` and the Vault's claim through the owner's direct action
    /// land after the request that opens level 1 and draw the Affiliate pool; the Degenerette award
    /// of that request's word runs in both twins and every identity record is the same.
    function test_AffiliateClaimDoorsAfterLevelRequestKeepTheAward() public pricedBlock {
        (address vaultCodeOwner,,) = affiliate.affiliateCode(CODE_VAULT);
        assertEq(vaultCodeOwner, address(vault), "fixture: the Vault owns its code");
        for (uint256 i; i < 2; ++i) {
            _buyWithCode(CODE_BOB);
            _buyWithCode(CODE_CAROL);
            _buyWithCode(CODE_VAULT);
        }
        _enrolCreator();

        _driveToLevelRequestWithBet();
        assertEq(game.currentLvl(), 1, "the request opened level 1");
        assertTrue(game.rngLocked(), "the daily request is out");
        uint256 knownReq = mockVRF.lastRequestId();
        uint32 bobId = game.walletIdOf_g3120(bob);
        uint32 carolId = game.walletIdOf_g3120(carol);
        assertGt(affiliate.affiliateScore(1, bobId), 0, "bob holds a level 1 score");
        assertGt(affiliate.affiliateScore(1, carolId), 0, "carol holds a level 1 score");
        assertGt(affiliate.affiliateScore(1, 1), 0, "the Vault holds a level 1 score");
        uint256 rewardBefore = sdgnrs.poolBalance(sDGNRS.Pool.Reward);
        uint256 snap = vm.snapshotState();

        mockVRF.fulfillRandomWords(knownReq, WORD);
        (bytes32 quiet, uint256 quietLogs, uint256 awardA) = _finish(knownReq);
        assertGt(quietLogs, 0, "twin A: the pending word's session has records");
        bytes32[] memory quietHeads = _heads;
        bytes[] memory quietRecords = _records;
        uint256 dropA = rewardBefore - _rewardAfterKnown;
        assertGt(awardA, 0, "twin A: the Degenerette DGNRS award paid the bettor");
        assertGt(dropA, 0, "twin A: the award drew the Reward pool");

        assertTrue(vm.revertToState(snap));
        _quietRecords = quietRecords;
        _assertFoilClaimsLocked();
        // Before the word: bob's own claim (single overload).
        _affiliateDoor(bob, abi.encodeCall(IVaultAffiliateClaim.claimAffiliateDgnrs, (uint32(0))), bobId, bob, "single");
        mockVRF.fulfillRandomWords(knownReq, WORD);
        // After the word: a third party settles carol's claim (batch overload), and the Vault claims
        // its own through the owner's direct action.
        uint32[] memory ids = new uint32[](1);
        ids[0] = carolId;
        _affiliateDoor(claimer, abi.encodeCall(IVaultBatchAffiliateClaim.claimAffiliateDgnrs, (ids)), carolId, carol, "batch");
        _vaultAffiliateDoor();
        _assertFoilClaimsLocked();
        (bytes32 acted, uint256 actedLogs, uint256 awardB) = _finish(knownReq);
        uint256 dropB = rewardBefore - _rewardAfterKnown;
        assertGt(awardB, 0, "twin B: the Degenerette DGNRS award paid the bettor");
        assertEq(awardB, awardA, "both twins pay the same award");
        assertEq(dropB, dropA, "the Reward pool moves the same in both twins");
        _compare(quietHeads, quietLogs, quiet, actedLogs, acted);
    }

    /// @dev Both foil claim doors are refused under the daily lock.
    function _assertFoilClaimsLocked() private {
        uint32 id = game.walletIdOf_g3120(bettor);
        uint24 today = game.currentDayView_g542950();
        vm.prank(claimer);
        (bool ok, bytes memory err) = address(game).call(abi.encodeCall(game.claimFoilMatch, (id, uint256(today), 0)));
        assertFalse(ok, "the single foil claim is refused under the daily lock");
        assertEq(bytes4(err), bytes4(keccak256("RngLocked()")), "the single foil claim is refused with RngLocked");
        uint32[] memory ids = new uint32[](1);
        uint24[] memory days_ = new uint24[](1);
        uint8[] memory tis = new uint8[](1);
        ids[0] = id;
        days_[0] = today;
        vm.prank(claimer);
        (ok, err) = address(game).call(abi.encodeCall(game.claimFoilMatchMany, (ids, days_, tis)));
        assertFalse(ok, "the batch foil claim is refused under the daily lock");
        assertEq(bytes4(err), bytes4(keccak256("RngLocked()")), "the batch foil claim is refused with RngLocked");
    }

    function _affiliateDoor(address caller, bytes memory data, uint32 id, address payee, string memory what) private {
        uint256 poolBefore = sdgnrs.poolBalance(sDGNRS.Pool.Affiliate);
        uint256 balBefore = sdgnrs.balanceOf(payee);
        vm.recordLogs();
        vm.prank(caller);
        (bool ok, bytes memory err) = address(game).call(data);
        if (!ok) emit log_named_bytes(string.concat(what, " claim error"), err);
        assertTrue(ok, string.concat("the ", what, " affiliate claim landed"));
        assertTrue(_claimedEvent(vm.getRecordedLogs(), id), string.concat("the ", what, " claim settled the account"));
        assertLt(sdgnrs.poolBalance(sDGNRS.Pool.Affiliate), poolBefore, string.concat("the ", what, " claim drew the Affiliate pool"));
        assertGt(sdgnrs.balanceOf(payee), balBefore, string.concat("the ", what, " claim paid the payee"));
    }

    /// @dev The Vault's own claim, through OWNER_GOVERNANCE.directAction with the DGVE majority.
    function _vaultAffiliateDoor() private {
        uint256 poolBefore = sdgnrs.poolBalance(sDGNRS.Pool.Affiliate);
        uint256 balBefore = sdgnrs.balanceOf(address(vault));
        bytes memory claim = abi.encodeCall(IVaultAffiliateClaim.claimAffiliateDgnrs, (uint32(0)));
        bytes memory action = abi.encodeCall(vault.playerAction, (address(game), claim, 0));
        address[] memory owners = new address[](1);
        owners[0] = ContractAddresses.CREATOR;
        vm.recordLogs();
        vm.prank(ContractAddresses.CREATOR);
        (bool ok, bytes memory err) = address(ownerGovernance).call(abi.encodeCall(ownerGovernance.directAction, (action, owners)));
        if (!ok) emit log_named_bytes("Vault claim error", err);
        assertTrue(ok, "the Vault's claim through the direct action landed");
        assertTrue(_claimedEvent(vm.getRecordedLogs(), 1), "the Vault's claim settled the Vault");
        assertLt(sdgnrs.poolBalance(sDGNRS.Pool.Affiliate), poolBefore, "the Vault's claim drew the Affiliate pool");
        assertGt(sdgnrs.balanceOf(address(vault)), balBefore, "the Vault's claim paid the Vault");
    }

    function _claimedEvent(Vm.Log[] memory logs, uint32 id) private view returns (bool) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(game) && logs[i].topics.length > 1 && logs[i].topics[0] == AFF_CLAIMED_SIG
                && logs[i].topics[1] == bytes32(uint256(id))) return true;
        }
        return false;
    }

    function _enrolCreator() private {
        DegenerusVaultShare token = ownerGovernance.dgve();
        address owner = ContractAddresses.CREATOR;
        uint256 amount = token.balanceOf(owner);
        assertGt(amount * 2, token.totalSupply(), "fixture: the creator holds the DGVE majority");
        vm.startPrank(owner);
        token.approve(address(ownerGovernance), amount);
        ownerGovernance.deposit(amount, address(0));
        vm.stopPrank();
        vm.roll(vm.getBlockNumber() + 1);
    }

    /// @dev Drives days until the daily request that opens level 1. The day that makes that request is
    ///      replayed from a snapshot with the Degenerette bet placed before its request, so the bet
    ///      sits in the buffer that request seals.
    function _driveToLevelRequestWithBet() private {
        uint256 simTime = vm.getBlockTimestamp();
        for (uint256 day; day < 200; ++day) {
            simTime += 1 days + 1;
            vm.warp(simTime);
            _seedNextPrizePool(500 ether);
            _buyTickets(4000);
            uint256 snap = vm.snapshotState();
            _mineUntilLevelOrIdle();
            if (game.currentLvl() >= 1) {
                assertTrue(vm.revertToState(snap));
                vm.prank(bettor);
                game.betDegenerette{value: 0.1 ether}(0, 0, 0.01 ether, SPINS, SYMBOL);
                _mineUntilLevelOrIdle();
                assertGe(game.currentLvl(), 1, "the replayed day still opens level 1");
                return;
            }
        }
        revert("fixture: level 1 did not open");
    }

    function _mineUntilLevelOrIdle() private {
        for (uint256 j; j < 120 && game.currentLvl() < 1; ++j) {
            _fulfillIfPending();
            if (j > 0 && game.rngComplete() && !game.advanceDue() && !game.rngLocked()) break;
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }
    }

    // ------------------------------------------------------------------------------------------
    // Deity pass and foil claims in a mid-day window
    // ------------------------------------------------------------------------------------------

    struct Tuple {
        uint32 id;
        uint24 day;
        uint8 ti;
    }

    address[FOIL_BUYERS] private _foilBuyers;
    uint32[FOIL_BUYERS] private _foilIds;

    /// `purchaseDeityPass`, `claimFoilMatch` and `claimFoilMatchMany` land in a mid-day window, each moving
    /// the sDGNRS pool it writes; the Degenerette award of the mid-day word runs in both twins and every
    /// identity record is the same.
    function test_DeityAndFoilDoorsInMiddayWindowKeepTheAward() public pricedBlock {
        uint24 foilLevel = _buyFoilPacks();
        uint24 day = _driveToLiveFoilBoard(foilLevel);
        Tuple[2] memory t;
        bool found;
        uint256 searched;
        for (; searched < 60 && !found; ++searched) {
            if (searched > 0) day = _nextBoardDay(foilLevel);
            (t, found) = _findPoolMovingTuples(day, foilLevel, searched == 0);
        }
        emit log_named_uint("sealed boards searched", searched);
        emit log_named_uint("foil claim day", day);
        emit log_named_uint("foil ticket index", t[0].ti);
        assertTrue(found, "fixture: two foil claims whose payout spin moves an sDGNRS pool");

        vm.prank(bettor);
        game.betDegenerette{value: 0.1 ether}(0, 0, 0.01 ether, SPINS, SYMBOL);
        _midDayRequest();
        uint256 knownReq = mockVRF.lastRequestId();
        uint256 rewardBefore = sdgnrs.poolBalance(sDGNRS.Pool.Reward);
        uint256 snap = vm.snapshotState();

        mockVRF.fulfillRandomWords(knownReq, WORD);
        (bytes32 quiet, uint256 quietLogs, uint256 awardA) = _finish(knownReq);
        assertGt(quietLogs, 0, "twin A: the pending word's session has records");
        bytes32[] memory quietHeads = _heads;
        bytes[] memory quietRecords = _records;
        emit log_named_uint("ETH wins split at the pool cap in twin A", _capped);
        assertGt(awardA, 0, "twin A: the Degenerette DGNRS award paid the bettor");
        assertGt(rewardBefore - _rewardAfterKnown, 0, "twin A: the award drew the Reward pool");

        // Each door alone, then all three together: the deity pass and the single foil claim before the
        // word arrives, the batch foil claim after it.
        bool[4] memory same;
        for (uint256 mode; mode < 4; ++mode) {
            assertTrue(vm.revertToState(snap));
            _quietRecords = quietRecords;
            if (mode == 0 || mode == 3) _deityDoor();
            if (mode == 1 || mode == 3) _foilDoor(t[0], false);
            mockVRF.fulfillRandomWords(knownReq, WORD);
            if (mode == 2 || mode == 3) _foilDoor(t[1], true);
            (bytes32 acted, uint256 actedLogs, uint256 awardB) = _finish(knownReq);
            assertGt(awardB, 0, "twin B: the Degenerette DGNRS award paid the bettor");
            emit log_named_uint("door mode", mode);
            emit log_named_uint("award twin A", awardA);
            emit log_named_uint("award twin B", awardB);
            emit log_named_uint("ETH wins split at the pool cap in twin B", _capped);
            same[mode] = _sameRecords(quietHeads, quietLogs, quiet, actedLogs, acted);
        }
        assertTrue(same[0], "the deity pass changes no identity record of the mid-day word");
        assertTrue(same[1], "the single foil claim changes no identity record of the mid-day word");
        assertTrue(same[2], "the batch foil claim changes no identity record of the mid-day word");
        assertTrue(same[3], "the three doors together change no identity record of the mid-day word");
    }

    function _deityDoor() private {
        uint256 whaleBefore = sdgnrs.poolBalance(sDGNRS.Pool.Whale);
        uint256 balBefore = sdgnrs.balanceOf(deityBuyer);
        vm.prank(deityBuyer);
        (bool ok, bytes memory err) = address(game).call{value: 400 ether}(
            abi.encodeCall(game.purchaseDeityPass, (uint32(0), uint8(9), CODE_BOB))
        );
        if (!ok) emit log_named_bytes("deity pass error", err);
        assertTrue(ok, "the deity pass purchase landed");
        assertTrue(_fixtureHasDeity(deityBuyer), "the buyer holds the deity pass");
        assertLt(sdgnrs.poolBalance(sDGNRS.Pool.Whale), whaleBefore, "the deity pass drew the Whale pool");
        assertGt(sdgnrs.balanceOf(deityBuyer), balBefore, "the deity pass paid the buyer from the pool");
    }

    function _foilDoor(Tuple memory t, bool batch) private {
        uint256 poolsBefore = _poolSum();
        vm.recordLogs();
        bool ok;
        bytes memory err;
        if (batch) {
            uint32[] memory ids = new uint32[](1);
            uint24[] memory days_ = new uint24[](1);
            uint8[] memory tis = new uint8[](1);
            ids[0] = t.id;
            days_[0] = t.day;
            tis[0] = t.ti;
            vm.prank(claimer);
            (ok, err) = address(game).call(abi.encodeCall(game.claimFoilMatchMany, (ids, days_, tis)));
        } else {
            vm.prank(claimer);
            (ok, err) = address(game).call(abi.encodeCall(game.claimFoilMatch, (t.id, uint256(t.day), uint256(t.ti))));
        }
        if (!ok) emit log_named_bytes("foil claim error", err);
        assertTrue(ok, batch ? "the batch foil claim landed" : "the single foil claim landed");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool claimed;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(game) && logs[i].topics.length > 1 && logs[i].topics[0] == FOIL_CLAIMED_SIG
                && logs[i].topics[1] == bytes32(uint256(t.id))) claimed = true;
        }
        assertTrue(claimed, "the foil match settled");
        assertLt(_poolSum(), poolsBefore, "the foil claim's payout spin drew an sDGNRS pool");
    }

    function _buyFoilPacks() private returns (uint24 lvl) {
        lvl = game.currentLvl() + 1;
        (,,,, uint256 price) = game.purchaseInfo_g1027();
        for (uint256 i; i < FOIL_BUYERS; ++i) {
            _foilBuyers[i] = address(uint160(0xF0110 + i));
            vm.deal(_foilBuyers[i], 1_000 ether);
            vm.prank(_foilBuyers[i]);
            game.purchaseOrderFor{value: 10 * price}(0, 0, 0, bytes32(0), MintPaymentKind.DirectEth, true);
            _foilIds[i] = game.walletIdOf_g3120(_foilBuyers[i]);
            assertTrue(_foilRecord(_foilIds[i], lvl) != 0, "fixture: the foil pack is recorded");
        }
    }

    /// @dev Completes whole days until the packs are materialized and a draw at their level is sealed
    ///      on a day they can claim.
    function _driveToLiveFoilBoard(uint24 lvl) private returns (uint24 day) {
        for (uint256 d; d < 120; ++d) {
            vm.warp(vm.getBlockTimestamp() + 1 days + 1);
            if (game.currentLvl() == 0) {
                // Just past the target: level 1 opens, and with no later purchases its purchase phase
                // stays open, so each later day seals a level 1 board.
                _seedNextPrizePool(game.prizePoolTargetView() + 1 ether);
                _buyTickets(4000);
            }
            _completeDay(uint256(keccak256(abi.encode("rpd-day", d))) | 2);
            day = game.currentDayView_g542950();
            (, uint24 drawLevel) = _foilDraw(day);
            uint256 record = _foilRecord(_foilIds[0], lvl);
            if (drawLevel == lvl && record >> 255 != 0 && uint24(record) <= day) return day;
        }
        revert("fixture: no live foil board");
    }

    /// @dev Completes one more day; its sealed draw must still be at the packs' level. The daily word is
    ///      chosen by a search over candidate words: the board's payout seed is `hash2(FOIL_PAYOUT, word)`,
    ///      and the chosen word gives some ticket index an ETH payout spin that can score 7 or more.
    function _nextBoardDay(uint24 lvl) private returns (uint24 day) {
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);
        for (uint256 i; i < 300 && !game.rngLocked(); ++i) {
            _fulfillIfPending();
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }
        assertTrue(game.rngLocked(), "fixture: the next daily request is out");
        uint256 word = _searchBoardWord(vm.getBlockTimestamp());
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), word);
        _completeDay(uint256(keccak256(abi.encode("rpd-next", vm.getBlockTimestamp()))) | 2);
        day = game.currentDayView_g542950();
        (, uint24 drawLevel) = _foilDraw(day);
        assertEq(drawLevel, lvl, "fixture: the next sealed draw is at the packs' level");
        uint256 draw = uint256(vm.load(address(game), bytes32(GameSlots.DAILY_FOIL_DRAW + uint256(day & 1))));
        emit log_named_uint(
            "the sealed payout seed is the searched word's",
            uint128(draw >> FOIL_DRAW_SEED_SHIFT) == uint128(EntropyLib.hash2(RngTags.FOIL_PAYOUT, word)) ? 1 : 0
        );
    }

    function _searchBoardWord(uint256 salt) private view returns (uint256 word) {
        for (uint256 k; k < 5_000; ++k) {
            word = uint256(keccak256(abi.encode("rpd-board", salt, k))) | 2;
            uint256 entropy = uint128(EntropyLib.hash2(RngTags.FOIL_PAYOUT, word));
            for (uint256 ti; ti < 4; ++ti) {
                if (EntropyLib.hash3(RngTags.FOIL_CURRENCY, entropy, ti) % 100 >= 40) continue;
                uint256 seed = EntropyLib.hash3(RngTags.FOIL_SPIN, entropy, ti);
                for (uint256 v; v < 8; ++v) {
                    if (spinCheck.boxScore(seed, uint8(v | ((seed % 3) << 3))) >= 7) return word;
                }
            }
        }
        revert("fixture: no board word found");
    }

    /// @dev Finds two claimable tuples whose ETH payout spin scores 7 or more, so the claim draws the
    ///      Reward pool. The spin's currency, paying quadrant and seed are fixed by the sealed draw and
    ///      the ticket index; the symbol comes from the pack's line in that quadrant. The line is set
    ///      to the sealed board with that quadrant's symbol varied (the planting the foil batch fixture
    ///      uses), and each candidate is confirmed by running the claim under a snapshot.
    function _findPoolMovingTuples(uint24 today, uint24 lvl, bool withYesterday)
        private
        returns (Tuple[2] memory t, bool ok)
    {
        (t, ok) = _searchDay(today, lvl);
        if (!ok && withYesterday) (t, ok) = _searchDay(today - 1, lvl);
    }

    function _searchDay(uint24 day, uint24 lvl) private returns (Tuple[2] memory t, bool ok) {
        uint256 draw = uint256(vm.load(address(game), bytes32(GameSlots.DAILY_FOIL_DRAW + uint256(day & 1))));
        if (uint24(draw >> 217) != day || uint24(draw >> 64) != lvl) return (t, false);
        uint256 entropy = uint128(draw >> FOIL_DRAW_SEED_SHIFT);
        for (uint8 ti; ti < 4 && !ok; ++ti) {
            if (uint256(EntropyLib.hash3(RngTags.FOIL_CURRENCY, entropy, ti)) % 100 >= 40) continue;
            uint256 seed = uint256(EntropyLib.hash3(RngTags.FOIL_SPIN, entropy, ti));
            for (uint256 v; v < 8 && !ok; ++v) {
                if (spinCheck.boxScore(seed, uint8(v | ((seed % 3) << 3))) < 7) continue;
                uint256 q = seed % 3;
                uint32 sel = (uint32(draw) & ~(uint32(7) << (8 * q))) | (uint32(v) << (8 * q));
                (t, ok) = _tryLine(day, lvl, ti, sel);
            }
        }
    }

    /// @dev Plants `sel` at ticket `ti` of each pack until two claims are confirmed to draw the Reward pool.
    function _tryLine(uint24 day, uint24 lvl, uint8 ti, uint32 sel) private returns (Tuple[2] memory t, bool ok) {
        uint256 found;
        for (uint256 i; i < FOIL_BUYERS && found < 2; ++i) {
            _plantLine(_foilIds[i], lvl, ti, sel);
            if (_claimMovesPool(_foilIds[i], day, ti)) t[found++] = Tuple(_foilIds[i], day, ti);
        }
        ok = found == 2;
    }

    function _claimMovesPool(uint32 id, uint24 day, uint8 ti) private returns (bool moved) {
        uint256 snap = vm.snapshotState();
        uint256 before = _poolSum();
        uint256 rewardBefore = sdgnrs.poolBalance(sDGNRS.Pool.Reward);
        try game.claimFoilMatch(id, day, ti) {
            moved = _poolSum() != before && sdgnrs.poolBalance(sDGNRS.Pool.Reward) < rewardBefore;
        } catch {}
        assertTrue(vm.revertToState(snap));
    }

    function _plantLine(uint32 id, uint24 lvl, uint8 ti, uint32 sel) private {
        bytes32 slot = keccak256(abi.encode(id, bytes32(GameSlots.FOIL_RECORD + uint256(lvl & 3))));
        uint256 record = uint256(vm.load(address(game), slot));
        uint256 shift = FOIL_LINES_SHIFT + uint256(ti) * 32;
        vm.store(address(game), slot, bytes32((record & ~(uint256(type(uint32).max) << shift)) | (uint256(sel) << shift)));
    }

    function _foilRecord(uint32 id, uint24 lvl) private view returns (uint256) {
        return uint256(vm.load(address(game), keccak256(abi.encode(id, bytes32(GameSlots.FOIL_RECORD + uint256(lvl & 3))))));
    }

    function _foilDraw(uint24 day) private view returns (uint32 mainSet, uint24 lvl) {
        uint256 draw = uint256(vm.load(address(game), bytes32(GameSlots.DAILY_FOIL_DRAW + uint256(day & 1))));
        if (uint24(draw >> 217) != day) return (0, 0);
        mainSet = uint32(draw);
        lvl = uint24(draw >> 64);
    }

    function _poolSum() private view returns (uint256 sum) {
        for (uint8 p; p < 5; ++p) sum += sdgnrs.poolBalance(sDGNRS.Pool(p));
    }

    // ------------------------------------------------------------------------------------------
    // Finishing and comparing
    // ------------------------------------------------------------------------------------------

    bytes32[] private _heads;
    bytes[] private _records;
    bytes[] private _quietRecords;
    uint256 private _capped;

    function _identity(address emitter, bytes32 topic0, bytes memory data) private view returns (bytes memory kept) {
        kept = bytes.concat(data);
        uint256 mask;
        if (emitter != address(game)) {
            mask = _otherAmountMask(emitter, topic0);
        } else if (topic0 == keccak256("PrizePoolDailySnapshot(uint256,uint256,uint256,uint256,uint256,uint256,uint24)")) mask = 0x3f;
        else if (topic0 == keccak256("JackpotEthWin(uint32,uint24,uint16,uint256,uint256)")) mask = 0x1;
        // Box and credit amounts follow the ETH win cap, a live read of the future pool at settlement
        // that the doors' payments move: the box's ETH amount, the reward's box amount, the credit.
        else if (topic0 == keccak256("LootBoxOpened(uint32,uint48,uint256,uint24,uint32,uint256,bool)")) mask = 0x1;
        else if (topic0 == keccak256("LootBoxReward(uint32,uint8,uint256,uint256)")) mask = 0x1;
        else if (topic0 == keccak256("PlayerCredited(uint32,uint256)")) mask = 0x1;
        for (uint256 w; (w + 1) * 32 <= kept.length && w < 8; ++w) {
            if (mask & (uint256(1) << w) == 0) continue;
            assembly ("memory-safe") { mstore(add(add(kept, 32), mul(w, 32)), 0) }
        }
    }

    /// @dev Logs of every protocol contract are folded only while the known request is the live
    ///      one. Returns the sDGNRS the bettor received in those mining calls: the Degenerette award.
    ///      The Reward pool after the last of them is kept.
    function _finish(uint256 knownReq) private returns (bytes32 digest, uint256 count, uint256 award) {
        delete _heads;
        delete _records;
        delete _cappedIds;
        delete _resolvedIds;
        _capped = 0;
        _rewardAfterKnown = sdgnrs.poolBalance(sDGNRS.Pool.Reward);
        bool done;
        for (uint256 i; i < 300; ++i) {
            if (game.rngComplete() && !game.advanceDue() && !game.rngLocked()) {
                done = true;
                break;
            }
            uint256 id = mockVRF.lastRequestId();
            (,, bool fulfilled) = mockVRF.pendingRequests(id);
            if (!fulfilled && !game.rngLocked()) mockVRF.fulfillRandomWords(id, uint256(keccak256(abi.encode(id, "later"))) | 2);
            bool known = mockVRF.lastRequestId() <= knownReq;
            uint256 balBefore = sdgnrs.balanceOf(bettor);
            vm.recordLogs();
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            Vm.Log[] memory logs = vm.getRecordedLogs();
            if (known) {
                award += sdgnrs.balanceOf(bettor) - balBefore;
                _rewardAfterKnown = sdgnrs.poolBalance(sDGNRS.Pool.Reward);
            }
            for (uint256 j; j < logs.length && known; ++j) {
                Vm.Log memory l = logs[j];
                if (!_isProtocol(l.emitter) || l.topics.length == 0) continue;
                if (l.emitter == address(game) && l.topics[0] == MINER_WORK_SIG) continue;
                if (l.emitter == address(game) && l.topics[0] == PAYOUT_CAPPED_SIG) {
                    // Whether an ETH win meets the cap is a live read of the future pool, so the
                    // record's presence is an amount; its player must be one whose resolution
                    // (compared below) is in the session.
                    ++_capped;
                    _cappedIds.push(l.topics[1]);
                    continue;
                }
                if (l.emitter == address(game) && l.topics[0] == RESOLVED_SIG) _resolvedIds.push(l.topics[1]);
                bytes32 h = keccak256(abi.encode(l.emitter, l.topics, _identity(l.emitter, l.topics[0], l.data)));
                digest = keccak256(abi.encode(digest, h));
                _heads.push(h);
                _records.push(abi.encode(l.emitter, l.topics, l.data));
                ++count;
            }
            if (!ok) break;
        }
        assertTrue(done, "the window's work completes");
        _assertCappedAreResolved();
    }

    uint256 private _rewardAfterKnown;
    bytes32[] private _cappedIds;
    bytes32[] private _resolvedIds;
    bytes32 private constant RESOLVED_SIG = keccak256("DegeneretteResolved(uint32,uint32,uint64,uint256,uint32,bytes)");

    function _assertCappedAreResolved() private view {
        for (uint256 i; i < _cappedIds.length; ++i) {
            bool found;
            for (uint256 j; j < _resolvedIds.length && !found; ++j) found = _resolvedIds[j] == _cappedIds[i];
            require(found, "a cap record names a player with no resolution in the session");
        }
    }

    /// @dev Amount words of other contracts' records, keyed by emitter and event: a coinflip stake
    ///      update's credit and running total, and an sDGNRS transfer's amount. Their topics (the
    ///      account, the day, the pool) are compared.
    function _otherAmountMask(address emitter, bytes32 topic0) private pure returns (uint256) {
        if (emitter == ContractAddresses.COINFLIP && topic0 == keccak256("CoinflipStakeUpdated(uint32,uint24,uint256,uint256)")) return 0x3;
        if (emitter == ContractAddresses.SDGNRS && topic0 == keccak256("Transfer(address,address,uint256)")) return 0x1;
        if (emitter == ContractAddresses.SDGNRS && topic0 == keccak256("PoolTransfer(uint8,address,uint256)")) return 0x1;
        return 0;
    }


    function _isProtocol(address a) private pure returns (bool) {
        address[41] memory set = [
            ContractAddresses.CRAPS_LIFECYCLE_MODULE, ContractAddresses.GAME_ACTIONS_MODULE,
            ContractAddresses.GAME_PURCHASE_MODULE, ContractAddresses.ICONS_32, ContractAddresses.GAME_MINT_MODULE,
            ContractAddresses.GAME_ADVANCE_MODULE, ContractAddresses.GAME_WHALE_MODULE,
            ContractAddresses.GAME_JACKPOT_MODULE, ContractAddresses.GAME_DECIMATOR_MODULE,
            ContractAddresses.GAME_GAMEOVER_MODULE, ContractAddresses.GAME_LOOTBOX_MODULE,
            ContractAddresses.GAME_BOON_MODULE, ContractAddresses.GAME_DEGENERETTE_MODULE,
            ContractAddresses.GAME_BINGO_MODULE, ContractAddresses.GAME_AFKING_MODULE, ContractAddresses.COIN,
            ContractAddresses.COINFLIP, ContractAddresses.VAULT, ContractAddresses.AFFILIATE,
            ContractAddresses.JACKPOTS, ContractAddresses.QUESTS, ContractAddresses.GAME, ContractAddresses.SDGNRS,
            ContractAddresses.DGNRS, ContractAddresses.ADMIN, ContractAddresses.DEITY_PASS, ContractAddresses.WWXRP,
            ContractAddresses.GNRUS, ContractAddresses.GAME_FOILPACK_MODULE, ContractAddresses.AFKING_SUB_TOKEN,
            ContractAddresses.PARIMUTUEL, ContractAddresses.RECORD_BOUNTY, ContractAddresses.CRAPS,
            ContractAddresses.CRAPS_ENGINE, ContractAddresses.JACKPOT_BATTLE, ContractAddresses.GAME_TICKET_MODULE,
            ContractAddresses.GAME_MINER_MODULE, ContractAddresses.GAME_RNG_MODULE,
            ContractAddresses.GAME_JACKPOT_DRAW_MODULE, ContractAddresses.GAME_DEGENESIS_MODULE,
            ContractAddresses.OWNER_GOVERNANCE
        ];
        for (uint256 i; i < set.length; ++i) if (set[i] == a) return true;
        return false;
    }

    /// @dev Like `_compare`, without stopping: reports the records of both twins when they differ.
    function _sameRecords(
        bytes32[] memory quietHeads,
        uint256 quietLogs,
        bytes32 quiet,
        uint256 actedLogs,
        bytes32 acted
    ) private returns (bool same) {
        same = actedLogs == quietLogs && acted == quiet;
        if (same) return true;
        for (uint256 i; i < _heads.length && i < quietHeads.length; ++i) {
            if (_heads[i] != quietHeads[i]) {
                emit log_named_uint("first differing identity record", i);
                break;
            }
        }
        for (uint256 i; i < _quietRecords.length; ++i) emit log_named_bytes("quiet record", _quietRecords[i]);
        for (uint256 i; i < _records.length; ++i) emit log_named_bytes("acted record", _records[i]);
    }

    function _compare(
        bytes32[] memory quietHeads,
        uint256 quietLogs,
        bytes32 quiet,
        uint256 actedLogs,
        bytes32 acted
    ) private {
        for (uint256 i; i < _heads.length && i < quietHeads.length; ++i) {
            if (_heads[i] != quietHeads[i]) {
                emit log_named_uint("first differing identity record", i);
                break;
            }
        }
        if (actedLogs != quietLogs || acted != quiet) {
            for (uint256 i; i < _quietRecords.length; ++i) emit log_named_bytes("quiet record", _quietRecords[i]);
            for (uint256 i; i < _records.length; ++i) emit log_named_bytes("acted record", _records[i]);
        }
        assertEq(actedLogs, quietLogs, "the same number of protocol records under the pending word");
        assertEq(acted, quiet, "the identity records of the pending word match with amount words masked");
    }

    // ------------------------------------------------------------------------------------------
    // Engine driving
    // ------------------------------------------------------------------------------------------

    function _buyWithCode(bytes32 code) private {
        address who = address(uint160(0xA11C0000 + buyerNonce++));
        vm.deal(who, 5 ether);
        vm.prank(who);
        game.purchaseOrderFor{value: 1.01 ether}(
            0, 400, BoxOrderLib.boCustomFloor(1 ether), code, MintPaymentKind.DirectEth, false);
    }

    function _seedNextPrizePool(uint256 targetNext) private {
        uint256 packed = uint256(vm.load(address(game), PRIZE_POOLS_SLOT));
        if ((packed & POOL_HALF_MASK) >= targetNext) return;
        vm.store(address(game), PRIZE_POOLS_SLOT, bytes32((packed & ~POOL_HALF_MASK) | targetNext));
    }

    function _buyTickets(uint256 qty) private {
        (,,, bool rngLocked_, uint256 priceWei) = game.purchaseInfo_g1027();
        if (rngLocked_ || game.gameOver()) return;
        uint256 cost = (priceWei * qty) / 400;
        if (cost == 0) return;
        vm.prank(buyer);
        try game.purchaseOrderFor{value: cost}(0, qty, 0, bytes32(0), MintPaymentKind.DirectEth, false) {} catch {}
    }

    function _fulfillIfPending() private {
        uint256 reqId = mockVRF.lastRequestId();
        if (reqId == 0) return;
        (,, bool fulfilled) = mockVRF.pendingRequests(reqId);
        if (fulfilled) return;
        uint256 randomWord = uint256(keccak256(abi.encode(vm.getBlockTimestamp(), game.currentLvl(), reqId))) | 2;
        try mockVRF.fulfillRandomWords(reqId, randomWord) {} catch {}
    }

    /// @dev Answers every request of the day with words derived from `seed` and mines to idle.
    function _completeDay(uint256 seed) private {
        for (uint256 i; i < 400; ++i) {
            uint256 id = mockVRF.lastRequestId();
            if (id != 0) {
                (,, bool fulfilled) = mockVRF.pendingRequests(id);
                if (!fulfilled) mockVRF.fulfillRandomWords(id, uint256(keccak256(abi.encode(seed, id))) | 2);
            }
            if (i > 0 && game.rngComplete() && !game.advanceDue() && !game.rngLocked()) return;
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok && game.rngComplete() && !game.rngLocked()) return;
        }
        revert("fixture: the day did not complete");
    }

    function _midDayRequest() private {
        _complete();
        vm.prank(keeper);
        game.purchaseOrderFor{value: 1.01 ether}(
            0, 400, BoxOrderLib.boCustomFloor(1 ether), bytes32(0), MintPaymentKind.DirectEth, false
        );
        uint256 before = mockVRF.lastRequestId();
        for (uint256 i; i < 100 && mockVRF.lastRequestId() == before; ++i) {
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }
        assertGt(mockVRF.lastRequestId(), before, "a mid-day request is out");
        assertFalse(game.rngLocked(), "a mid-day request takes no daily lock");
    }

    function _complete() private {
        for (uint256 i; i < 500; ++i) {
            uint256 id = mockVRF.lastRequestId();
            if (id != 0) {
                (,, bool fulfilled) = mockVRF.pendingRequests(id);
                if (!fulfilled) mockVRF.fulfillRandomWords(id, 0xC0FFEE);
            }
            if (game.rngComplete() && !game.advanceDue() && !game.rngLocked()) return;
            game.mineRun{gas: 15_000_000}(0);
        }
        revert("fixture: engine did not reach idle");
    }
}
