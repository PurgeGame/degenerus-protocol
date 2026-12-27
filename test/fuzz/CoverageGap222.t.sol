// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

// External entry points exercised on the full deployment: caller guards, rejected calls
// and a few successful paths, grouped by target contract.

import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {GameTimeLib} from "../../contracts/libraries/GameTimeLib.sol";
import {DegenerusVaultShare} from "../../contracts/DegenerusVault.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {
    IDegenerusGameJackpotModule,
    IDegenerusGameJackpotDrawModule
} from "../../contracts/interfaces/IDegenerusGameModules.sol";

contract CoverageGap222 is DeployProtocol {
    address internal buyer;
    address internal buyer2;

    function setUp() public {
        _deployProtocol();
        buyer = makeAddr("gap_buyer_1");
        buyer2 = makeAddr("gap_buyer_2");
        vm.deal(buyer, 10_000 ether);
        vm.deal(buyer2, 10_000 ether);
        vm.deal(address(game), 2_000 ether);
        // Non-paying self doors (id 0) require the caller to hold a wallet ID.
        _giveWalletId(buyer);
    }

    // ====================================================================
    //  SECTION A: DegenerusGame.sol — purchase lifecycle and caller guards.
    // ====================================================================

    /// @notice Drive a full purchase -> mineFlip() cycle.
    /// @dev The purchase pays by MintPaymentKind.DirectEth.
    function test_gap_lifecycle_purchase_then_advanceGame() public {
        // Record initial level.
        (uint24 lvl0, bool inJackpot, , , uint256 price0) = game.purchaseInfo_g1027();
        // purchaseInfo_g1027.lvl is the ACTUAL level; a buy-now queues to the routed ticket level
        // (the next level during the purchase phase), which is where entriesOwedView increments.
        uint24 targetLvl = inJackpot ? lvl0 : lvl0 + 1;

        // Natural caller chain: caller is buyer, entry is game.purchaseOrderFor.
        uint256 qty = 400;
        uint256 cost = (price0 * qty) / 400;
        uint32 ticketsBefore = game.entriesOwedView(targetLvl, buyer);
        vm.prank(buyer);
        game.purchaseOrderFor{value: cost}(0, qty, 0, bytes32(0), MintPaymentKind.DirectEth, false);
        // Observable effect: entriesOwedView increments strictly.
        uint32 ticketsAfter = game.entriesOwedView(targetLvl, buyer);
        assertGt(ticketsAfter, ticketsBefore, "tickets incremented by purchase");

        // Advance to next day: mineFlip runs the day's advance and requests its word.
        vm.warp(block.timestamp + 1 days);
        uint256 requestBefore = mockVRF.lastRequestId();
        game.mineRun(0);

        // Observable effect: the advance engaged the RNG lock behind a fresh VRF request.
        assertGt(mockVRF.lastRequestId(), requestBefore, "the day's advance requested a word");
        assertTrue(game.rngLocked(), "the day's advance holds the RNG lock until the word lands");
    }

    /// @notice recordDecBurn_g1271 is COIN-only: in an open window the same call records from COIN
    ///         and reverts from anyone else.
    function test_gap_recordDecBurn_guard() public {
        uint24 lvl = game.currentLvl() + 1;
        uint32 id = game.walletIdOf_g3120(buyer);
        _openDecWindow(lvl);

        vm.prank(buyer);
        vm.expectRevert(bytes4(keccak256("E()")));
        game.recordDecBurn_g1271(id, lvl, 2_000, 10_000, 0);

        vm.prank(ContractAddresses.COIN);
        game.recordDecBurn_g1271(id, lvl, 2_000, 10_000, 0);
    }

    /// @dev Raise the Decimator window flag and stamp level `lvl`'s round as opened today.
    function _openDecWindow(uint24 lvl) private {
        bytes32 flagsSlot = bytes32(GameSlots.DECIMATOR_FLAGS);
        uint256 flags = uint256(vm.load(address(game), flagsSlot));
        vm.store(address(game), flagsSlot, bytes32(flags | (uint256(1) << (GameSlots.DECIMATOR_FLAGS_OFFSET * 8))));
        bytes32 roundSlot = keccak256(abi.encode(uint256(lvl), GameSlots.DEC_BATTLE_ROUNDS));
        // DecBattleRound.openedDay starts at bit 200.
        uint256 round = uint256(vm.load(address(game), roundSlot));
        vm.store(address(game), roundSlot, bytes32(round | (uint256(game.currentDayView_g542950()) << 200)));
    }

    /// @notice Exercise reverseFlip (coinflip control; caller must hold coinflip state).
    function test_gap_reverseFlip_path() public {
        vm.prank(buyer);
        (bool ok, ) = address(game).call(
            abi.encodeWithSignature("reverseFlip(uint256)", 100 ether)
        );
        // Caller has no pending flip; guard rejects.
        assertFalse(ok, "reverseFlip rejected caller with no pending flip");
    }

    /// @notice giveBoon rejects a caller who is neither the deity nor approved by it.
    function test_gap_issueDeityBoon_guard() public {
        uint32 deity = _giveWalletId(makeAddr("deity"));
        uint32 recipient = _giveWalletId(makeAddr("boon_recipient"));
        vm.prank(buyer);
        (bool ok, ) = address(game).call(
            abi.encodeWithSignature(
                "giveBoon(uint32,uint32,uint8)",
                deity,
                recipient,
                uint8(0)
            )
        );
        assertFalse(ok, "giveBoon rejected a caller not approved for the deity");
    }

    /// @notice Exercise claimWhalePass (no-whale path — reverts, nothing to claim).
    function test_gap_claimWhalePass_noWhale() public {
        vm.prank(buyer);
        (bool ok, ) = address(game).call(
            abi.encodeWithSignature("claimWhalePass(uint32)", uint32(0))
        );
        // No-whale caller: nothing pending, so the claim reverts (E) rather than no-op'ing.
        assertFalse(ok, "claimWhalePass reverts for no-whale caller (nothing to claim)");
    }

    // ====================================================================
    //  SECTION B: FLIP.sol — external ERC20 + coin paths.
    // ====================================================================

    /// @notice Exercise FLIP.approve (standard ERC20).
    function test_gap_flipCoin_approve() public {
        address spender = makeAddr("spender");
        vm.prank(buyer);
        bool ok = coin.approve(spender, 1 ether);
        assertTrue(ok, "approve returned true");
    }

    /// @notice FLIP mutators called by an ordinary wallet all revert.
    function test_gap_flipCoin_guarded_mutators() public {
        vm.prank(buyer);
        (bool o1, ) = address(coin).call(
            abi.encodeWithSignature(
                "mintForGame_g152734(address,uint256)",
                buyer,
                uint256(1)
            )
        );
        vm.prank(buyer);
        (bool o4, ) = address(coin).call(
            abi.encodeWithSignature(
                "decimatorBurn(uint32,uint256,uint32)",
                uint32(0),
                uint256(1),
                uint32(0)
            )
        );
        vm.prank(buyer);
        (bool o7, ) = address(coin).call(
            abi.encodeWithSignature(
                "vaultMintTo(address,uint256)",
                buyer,
                uint256(1)
            )
        );
        assertFalse(o1, "coin.mintForGame_g152734 rejected non-game caller");
        assertFalse(o4, "coin.decimatorBurn rejected a below-minimum burn");
        assertFalse(o7, "coin.vaultMintTo rejected non-vault caller");
    }

    // ====================================================================
    //  SECTION C: Coinflip.sol — coinflip-path tests.
    // ====================================================================

    /// @notice Coinflip deposit and claim entries called by an ordinary wallet.
    function test_gap_coinflip_guarded_mutators() public {
        vm.prank(buyer);
        (bool o1, ) = address(coinflip).call(
            abi.encodeWithSignature(
                "playCoinflip(uint32,uint256)",
                uint32(0),
                uint256(1)
            )
        );
        vm.prank(buyer);
        (bool o2, ) = address(coinflip).call(
            abi.encodeWithSignature(
                "claimCoinflips(uint32,uint256)",
                uint32(0),
                uint256(1)
            )
        );
        vm.prank(buyer);
        (bool o3, ) = address(coinflip).call(
            abi.encodeWithSignature(
                "claimCoinflipsFromFlip(address,uint256)",
                buyer,
                uint256(1)
            )
        );
        vm.prank(buyer);
        (bool o5, ) = address(coinflip).call(
            abi.encodeWithSignature(
                "consumeCoinflipsForBurn(address,uint256)",
                buyer,
                uint256(1)
            )
        );
        // playCoinflip is a player door; a 1 FLIP stake is below its minimum.
        assertFalse(o1, "coinflip.playCoinflip rejected a below-minimum stake");
        // A self claim with nothing to claim succeeds as a no-op.
        assertTrue(o2, "coinflip.claimCoinflips completed for zero-balance self-service caller");
        // claimCoinflipsFromFlip and consumeCoinflipsForBurn accept only FLIP.
        assertFalse(o3, "coinflip.claimCoinflipsFromFlip rejected non-authorized caller");
        assertFalse(o5, "coinflip.consumeCoinflipsForBurn rejected non-authorized caller");
    }

    /// @notice Exercise coinflip setters (setCoinflipAutoRebuy / takeProfit).
    /// @dev An ENROLLED player's auto-rebuy settings freeze while today's flip is unresolved —
    ///      both setters would otherwise recompute a claim against a day that has not settled.
    ///      Resolve the day through its own writer first, so the happy path is what is measured
    ///      rather than the freeze.
    function test_gap_coinflip_setters() public {
        vm.prank(ContractAddresses.GAME);
        coinflip.processCoinflipPayouts(0, uint256(keccak256("setters")), GameTimeLib.currentDayIndex());
        assertTrue(coinflip.flipResolvedToday(), "the day did not resolve");

        vm.prank(buyer);
        (bool o1, ) = address(coinflip).call(
            abi.encodeWithSignature(
                "setCoinflipAutoRebuy(uint32,bool,uint256)",
                uint32(0),
                true,
                uint256(1 ether)
            )
        );
        vm.prank(buyer);
        (bool o2, ) = address(coinflip).call(
            abi.encodeWithSignature(
                "setCoinflipAutoRebuyTakeProfit(uint32,uint256)",
                uint32(0),
                uint256(1 ether)
            )
        );
        // setCoinflipAutoRebuy / setCoinflipAutoRebuyTakeProfit are
        // self-service for the target address; buyer setting their own
        // slot is the happy path.
        assertTrue(o1, "coinflip.setCoinflipAutoRebuy completed self-service update");
        assertTrue(o2, "coinflip.setCoinflipAutoRebuyTakeProfit completed self-service update");
    }

    // ====================================================================
    //  SECTION D: DegenerusAdmin.sol — rejected governance calls.
    // ====================================================================

    function test_gap_admin_propose_noStall_reverts() public {
        address newCoord = makeAddr("newCoord");
        bytes32 newKey = keccak256("newKey");
        vm.prank(buyer);
        (bool ok, ) = address(admin).call(
            abi.encodeWithSignature(
                "propose(address,bytes32,uint32)",
                newCoord,
                newKey, 300_000
            )
        );
        // Stall precondition not met at fresh deploy — must revert.
        assertFalse(ok, "propose rejected caller without stall precondition");
    }

    function test_gap_admin_vote_noProposal_reverts() public {
        vm.prank(buyer);
        (bool ok, ) = address(admin).call(
            abi.encodeWithSignature(
                "vote(uint256,bool)",
                uint256(1),
                true
            )
        );
        // No proposal id 1 → revert expected.
        assertFalse(ok, "vote rejected vote on nonexistent proposal");
    }

    // ====================================================================
    //  SECTION E: DGNRS.sol — burn and vesting paths.
    // ====================================================================

    function test_gap_stonk_burn_guards() public {
        vm.prank(buyer);
        (bool o2, ) = address(dgnrs).call(
            abi.encodeWithSignature("claimVested()")
        );
        vm.prank(buyer);
        (bool o3, ) = address(dgnrs).call(
            abi.encodeWithSignature("burn(uint256)", uint256(1))
        );
        vm.prank(buyer);
        (bool o5, bytes memory r5) = address(dgnrs).call(
            abi.encodeWithSignature(
                "burnForSdgnrs(address,uint256)",
                buyer,
                uint256(1)
            )
        );
        assertFalse(o2, "staked.claimVested reverts while nothing new has vested");
        assertFalse(o3, "staked.burn rejected caller without balance");
        assertFalse(o5, "staked.burnForSdgnrs rejected non-sdgnrs caller");
        assertEq(r5, abi.encodeWithSignature("Unauthorized()"), "staked.burnForSdgnrs refused by its caller gate");
    }

    // ====================================================================
    //  SECTION F: sDGNRS.sol — sDGNRS paths.
    // ====================================================================

    function test_gap_sdgnrs_burnWrapped_guard() public {
        vm.prank(buyer);
        (bool ok, ) = address(sdgnrs).call(
            abi.encodeWithSignature("burnWrapped(uint256)", uint256(1))
        );
        assertFalse(ok, "sdgnrs.burnWrapped rejected non-authorized caller");
    }

    function test_gap_sdgnrs_pool_transfer_guards() public {
        vm.prank(buyer);
        (bool o1, ) = address(sdgnrs).call(
            abi.encodeWithSignature(
                "transferFromPool_g106128(uint8,address,uint256)",
                uint8(0),
                buyer,
                uint256(1)
            )
        );
        assertFalse(o1, "sdgnrs.transferFromPool_g106128 rejected non-authorized caller");
    }

    function test_gap_sdgnrs_redemption_and_gameover_guards() public {
        vm.prank(buyer);
        (bool o1, ) = address(sdgnrs).call(
            abi.encodeWithSignature(
                "closeRedemptionBatch_g165517(uint256)",
                uint256(0)
            )
        );
        vm.prank(buyer);
        (bool o2, ) = address(sdgnrs).call(
            abi.encodeWithSignature(
                "claimRedemption(uint32,uint32)",
                uint32(0),
                uint24(0)
            )
        );
        vm.prank(buyer);
        (bool o3, ) = address(sdgnrs).call(
            abi.encodeWithSignature("burnAtGameOver()")
        );
        vm.prank(buyer);
        (bool o4, ) = address(sdgnrs).call(
            abi.encodeWithSignature("depositSteth(uint256)", uint256(1))
        );
        vm.prank(buyer);
        (bool o5, ) = address(sdgnrs).call(
            abi.encodeWithSignature("gameAdvance(uint32)", uint32(0))
        );
        assertFalse(o1, "sdgnrs.closeRedemptionBatch_g165517 rejected non-authorized caller");
        assertFalse(o2, "sdgnrs.claimRedemption rejected caller with no pending redemption");
        assertFalse(o3, "sdgnrs.burnAtGameOver rejected caller before game over");
        assertFalse(o4, "sdgnrs.depositSteth rejected non-authorized caller");
        assertFalse(o5, "sdgnrs.gameAdvance rejected non-game caller");
    }

    // ====================================================================
    //  SECTION G: DegenerusVault.sol — share-token guard.
    // ====================================================================

    function test_gap_vaultShare_vaultBurn_guard() public {
        DegenerusVaultShare share = DegenerusVaultShare(vault.dgve());
        vm.prank(buyer);
        vm.expectRevert(bytes4(keccak256("Unauthorized()")));
        share.vaultBurn(ContractAddresses.CREATOR, 1);
    }

    // ====================================================================
    //  SECTION H: WWXRP.sol — wwxrp token paths.
    // ====================================================================

    function test_gap_wwxrp_erc20_guards() public {
        vm.prank(buyer);
        (bool o1, ) = address(wwxrp).call(
            abi.encodeWithSignature(
                "approve(address,uint256)",
                buyer2,
                uint256(1)
            )
        );
        vm.prank(buyer);
        (bool o2, ) = address(wwxrp).call(
            abi.encodeWithSignature(
                "transfer(address,uint256)",
                buyer2,
                uint256(1)
            )
        );
        vm.prank(buyer);
        (bool o3, ) = address(wwxrp).call(
            abi.encodeWithSignature(
                "transferFrom(address,address,uint256)",
                buyer,
                buyer2,
                uint256(1)
            )
        );
        // approve is standard ERC20 — records allowance unconditionally.
        assertTrue(o1, "wwxrp.approve stored allowance");
        // transfer with zero balance / transferFrom without allowance both revert.
        assertFalse(o2, "wwxrp.transfer rejected zero-balance caller");
        assertFalse(o3, "wwxrp.transferFrom rejected caller without allowance");
    }

    // ====================================================================
    //  SECTION I: DegenerusQuests.sol — the level quest roll's guard.
    // ====================================================================

    function test_gap_quests_rollLevelQuest_guard() public {
        vm.prank(buyer);
        (bool ok, ) = address(quests).call(
            abi.encodeWithSignature(
                "rollLevelQuest(uint256)",
                uint256(1)
            )
        );
        assertFalse(ok, "rollLevelQuest rejected non-game caller");
    }

    // ====================================================================
    //  SECTION J: Jackpot-module delegation paths.
    //             game.runTerminalJackpotWork / runDecimatorJackpot /
    //             runBafJackpot are self-call-guarded (msg.sender must be
    //             address(this) in delegatecall frame). An EOA call must
    //             revert — exercises the guard branch.
    // ====================================================================

    function test_gap_game_jackpot_selfCall_guards() public {
        vm.prank(buyer);
        (bool o1, ) = address(game).call(
            abi.encodeWithSignature(
                "runDecimatorJackpot(uint256,uint24,uint256)",
                uint256(1 ether),
                uint24(0),
                uint256(1)
            )
        );
        vm.prank(buyer);
        (bool o2, ) = address(game).call(
            abi.encodeWithSignature(
                "runBafJackpot(uint256,uint24,uint256)",
                uint256(1 ether),
                uint24(0),
                uint256(1)
            )
        );
        vm.prank(buyer);
        (bool o4, bytes memory e4) = address(game).call(
            abi.encodeWithSignature(
                "runTerminalJackpotWork(uint256,uint24,uint256,uint256)",
                uint256(1 ether),
                uint24(0),
                uint256(1),
                uint256(1_000_000)
            )
        );
        // All EOA calls must revert (self-call guard: msg.sender != address(this)).
        assertFalse(o1, "game.runDecimatorJackpot rejected external caller");
        assertFalse(o2, "game.runBafJackpot rejected external caller");
        assertFalse(o4, "game.runTerminalJackpotWork rejected external caller");
        assertEq(bytes4(e4), bytes4(keccak256("OnlySelf()")), "the terminal worker's own self-call guard refused it");
    }

    function test_gap_game_resolveRedemptionLootbox_guard() public {
        vm.prank(buyer);
        (bool ok, ) = address(game).call(
            abi.encodeWithSignature(
                "resolveRedemptionLootbox(uint32,uint256,uint256,uint16,uint32)",
                uint32(0),
                uint256(1 ether),
                uint256(1),
                uint16(0),
                uint32(1)
            )
        );
        assertFalse(ok, "resolveRedemptionLootbox rejected non-authorized caller");
    }

    function test_gap_game_degenerette_paths() public {
        vm.prank(buyer);
        (bool o1, ) = address(game).call{value: 1 ether}(
            abi.encodeWithSignature(
                "betDegenerette(uint32,uint8,uint128,uint8,uint8)",
                uint32(0),
                uint8(0),
                uint128(1),
                uint8(1),
                uint8(0)
            )
        );
        assertFalse(o1, "game.betDegenerette rejected a below-minimum stake");
    }

    function test_gap_game_whalePurchases() public {
        vm.prank(buyer);
        (bool o1, ) = address(game).call{value: 1 ether}(
            abi.encodeWithSignature(
                "purchaseWhalePass(uint32,uint256,bytes32)",
                uint32(0),
                uint256(1),
                bytes32(0)
            )
        );
        vm.prank(buyer);
        (bool o2, ) = address(game).call{value: 1 ether}(
            abi.encodeWithSignature(
                "purchaseLazyPass(uint32,bytes32)",
                uint32(0),
                bytes32(0)
            )
        );
        vm.prank(buyer);
        (bool o3, ) = address(game).call{value: 1 ether}(
            abi.encodeWithSignature(
                "purchaseDeityPass(uint32,uint8,bytes32)",
                uint32(0),
                uint8(0),
                bytes32(0)
            )
        );
        // Whale pass (2.4 ETH) and deity pass (24 ETH) are underfunded by the 1 ETH
        // send and revert. The lazy pass (0.24 ETH benefit) succeeds: the 0.76
        // ETH overpay is credited to the payer's afking instead of reverting.
        assertFalse(o1, "purchaseWhalePass reverts when underfunded");
        assertTrue(o2, "purchaseLazyPass accepts overpay (excess -> afking)");
        assertFalse(o3, "purchaseDeityPass reverts when underfunded");
    }

    /// @dev The award stage's module entry runs on its caller's storage. Called on the module
    ///      contracts directly, their own storage holds no kind-7 record: the call reports done,
    ///      progresses nothing and writes nothing.
    function test_gap_runBafAwards_withoutBafWorkIsDone() public {
        address[2] memory targets = [address(jackpotModule), address(jackpotDrawModule)];
        uint8[3] memory traits = [uint8(0), uint8(64), uint8(128)];
        bytes[2] memory calls = [
            abi.encodeCall(IDegenerusGameJackpotModule.runBafAwards, (uint256(1), uint256(9_000_000))),
            abi.encodeCall(IDegenerusGameJackpotDrawModule.runBafAwards, (uint256(1), uint256(9_000_000), traits))
        ];
        for (uint256 t; t < 2; ++t) {
            vm.record();
            vm.recordLogs();
            vm.prank(buyer);
            (bool ok, bytes memory ret) = targets[t].call(calls[t]);
            assertTrue(ok, "runBafAwards without BAF work returns");
            (bool progressed, bool done, uint256 rewardBasis) = abi.decode(ret, (bool, bool, uint256));
            assertTrue(done, "no kind-7 record reads as done");
            assertFalse(progressed, "and progresses nothing");
            assertEq(rewardBasis, 0);
            (, bytes32[] memory writes) = vm.accesses(targets[t]);
            assertEq(writes.length, 0, "no storage write");
            assertEq(vm.getRecordedLogs().length, 0, "no event");
        }
    }
}
