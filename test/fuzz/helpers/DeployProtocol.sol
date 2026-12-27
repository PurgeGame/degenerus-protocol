// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {RecyclingState} from "../../helpers/RecyclingState.sol";
import {PeripheralSlots} from "../../helpers/PeripheralSlots.sol";
import {OpenVrfRequest} from "../../helpers/OpenVrfRequest.sol";
import {QaSlots} from "../../helpers/QaSlots.sol";

import "forge-std/Test.sol";
import {MintPaymentKind} from "../../../contracts/interfaces/IDegenerusGame.sol";
import {GamePurchaseEntries} from "../../../contracts/modules/GamePurchaseEntries.sol";

// Production contracts
import {DegenerusGamePassModule} from "../../../contracts/modules/DegenerusGamePassModule.sol";
import {DegenerusGameEndgameModule} from "../../../contracts/modules/DegenerusGameEndgameModule.sol";
import {ContractAddresses} from "../../../contracts/ContractAddresses.sol";
import {Icons32Data} from "../../../contracts/Icons32Data.sol";
import {DegenerusGameJackpotDrawModule} from "../../../contracts/modules/DegenerusGameJackpotDrawModule.sol";
import {DegenerusGameDegenesisModule} from "../../../contracts/modules/DegenerusGameDegenesisModule.sol";
import {DegenerusGameTicketModule} from "../../../contracts/modules/DegenerusGameTicketModule.sol";
import {DegenerusGameRngModule} from "../../../contracts/modules/DegenerusGameRngModule.sol";
import {DegenerusGameMintModule} from "../../../contracts/modules/DegenerusGameMintModule.sol";
import {DegenerusGameAdvanceModule} from "../../../contracts/modules/DegenerusGameAdvanceModule.sol";
import {DegenerusGameDailyModule} from "../../../contracts/modules/DegenerusGameDailyModule.sol";
import {DegenerusGameWhaleModule} from "../../../contracts/modules/DegenerusGameWhaleModule.sol";
import {DegenerusGameJackpotModule} from "../../../contracts/modules/DegenerusGameJackpotModule.sol";
import {DegenerusGameDecimatorModule} from "../../../contracts/modules/DegenerusGameDecimatorModule.sol";
import {DegenerusGameGameOverModule} from "../../../contracts/modules/DegenerusGameGameOverModule.sol";
import {DegenerusGameBoxModule} from "../../../contracts/modules/DegenerusGameBoxModule.sol";
import {DegenerusGameLootboxModule} from "../../../contracts/modules/DegenerusGameLootboxModule.sol";
import {DegenerusGameBoonModule} from "../../../contracts/modules/DegenerusGameBoonModule.sol";
import {DegenerusGameDegeneretteModule} from "../../../contracts/modules/DegenerusGameDegeneretteModule.sol";
import {GameAfkingModule} from "../../../contracts/modules/GameAfkingModule.sol";
import {DegenerusGameFoilPackModule} from "../../../contracts/modules/DegenerusGameFoilPackModule.sol";
import {AFKingSubscriptionToken} from "../../../contracts/AFKingSubscriptionToken.sol";
import {DegenerusParimutuel} from "../../../contracts/DegenerusParimutuel.sol";
import {DegenerusRecordBounty} from "../../../contracts/DegenerusRecordBounty.sol";
import {CrapsViews} from "../../craps/CrapsViews.sol";
import {CrapsEngine} from "../../../contracts/CrapsEngine.sol";
import {JackpotBattle} from "../../../contracts/JackpotBattle.sol";
import {FLIP} from "../../../contracts/FLIP.sol";
import {Coinflip} from "../../../contracts/Coinflip.sol";
import {DegenerusGame} from "../../../contracts/DegenerusGame.sol";
import {WWXRP} from "../../../contracts/WWXRP.sol";
import {DegenerusAffiliate} from "../../../contracts/DegenerusAffiliate.sol";
import {DegenerusJackpots} from "../../../contracts/DegenerusJackpots.sol";
import {DegenerusQuests} from "../../../contracts/DegenerusQuests.sol";
import {DegenerusDeityPass} from "../../../contracts/DegenerusDeityPass.sol";
import {DegenerusVault} from "../../../contracts/DegenerusVault.sol";
import {sDGNRS} from "../../../contracts/sDGNRS.sol";
import {DGNRS} from "../../../contracts/DGNRS.sol";
import {DegenerusAdmin} from "../../../contracts/DegenerusAdmin.sol";
import {DegenerusOwnerGovernance} from "../../../contracts/DegenerusOwnerGovernance.sol";
import {GNRUS} from "../../../contracts/GNRUS.sol";

// Mock contracts
import {MockVRFCoordinator} from "../../../contracts/mocks/MockVRFCoordinator.sol";
import {MockStETH} from "../../../contracts/mocks/MockStETH.sol";
import {DegenerusGameStorage} from "../../../contracts/storage/DegenerusGameStorage.sol";
import {GameSlots, GameSlotKeys} from "../../helpers/GameSlots.sol";
import {BitPackingLib} from "../../../contracts/libraries/BitPackingLib.sol";
import {GameTimeLib} from "../../../contracts/libraries/GameTimeLib.sol";
import {FlipRoundLib} from "../../../contracts/libraries/FlipRoundLib.sol";
import {PriceLookupLib} from "../../../contracts/libraries/PriceLookupLib.sol";

/// @title DeployProtocol -- Abstract base for Foundry invariant tests
/// @notice Deploys the 2 mocks and every protocol contract in setUp().
///         Inherit this, call _deployProtocol() in your setUp().
///         Deploy time: `_deployTimestamp()` (virtual). The default, DEPLOY_TS_LEGACY, is day index 9
///         (GameTimeLib.MAIN_LAUNCH_DAY): Degenesis is over at deploy and normal level-0 play starts
///         on the deploy day. Inherit `DegenesisDeployProtocol` (or override the hook to return
///         DEPLOY_TS_DEGENESIS) to deploy on day index 1 with the Degenesis sale ahead.
///         DEPLOY_DAY_BOUNDARY stays 0 (patchForFoundry), so day indices are absolute in both.
/// @dev Address correctness depends on patchForFoundry.js having patched
///      ContractAddresses.sol before forge build (there is no pretest hook —
///      run `node scripts/...patchForFoundry...` before `forge build` to align
///      the predicted CREATE addresses with the ContractAddresses.sol constants).
abstract contract DeployProtocol is Test {
    /// @dev Finish the delivered session in canonical order: earlier redemption/AFK work cannot
    /// be skipped to reach human boxes or Craps. A composed call can close
    /// it and issue the next request; this helper never fabricates fulfillment for that request.
    function _finishReadConsumers() internal {
        uint256 initialWord = RecyclingState.currentWord(address(game));
        uint48 initialRead = RecyclingState.readBuffer(address(game));
        // Publication clears the active-request bit while consumers remain pending.
        // Accept either a delivered active request or its published read cohort.
        if (initialWord == 0 || (!game.isRngFulfilled()
            && RecyclingState.word(address(game), initialRead) == 0)) return;
        for (uint256 i; i < 10_000; ++i) {
            if (game.rngComplete()
                || RecyclingState.currentWord(address(game)) != initialWord
                || RecyclingState.readBuffer(address(game)) != initialRead) return;
            game.mineRun(0);
        }
        fail("fixture committed session did not drain through state engine");
    }

    // Mocks
    MockVRFCoordinator public mockVRF;
    MockStETH public mockStETH;

    // Protocol contracts
    Icons32Data public icons32;
    DegenerusGamePassModule internal passModule;
    DegenerusGameEndgameModule internal endgameModule;
    DegenerusGameMintModule public mintModule;
    DegenerusGameTicketModule public ticketModule;
    DegenerusGame public minerModule;
    DegenerusGameRngModule public rngModule;
    DegenerusGameJackpotDrawModule public jackpotDrawModule;
    DegenerusGameDegenesisModule public degenesisModule;
    DegenerusGameDailyModule internal dailyModule;
    DegenerusGameAdvanceModule public advanceModule;
    DegenerusGameWhaleModule public whaleModule;
    DegenerusGameJackpotModule public jackpotModule;
    DegenerusGameDecimatorModule public decimatorModule;
    DegenerusGameGameOverModule public gameOverModule;
    DegenerusGameBoxModule public boxModule;
    DegenerusGameLootboxModule public lootboxModule;
    DegenerusGameBoonModule public boonModule;
    DegenerusGameDegeneretteModule public degeneretteModule;
    DegenerusGame public bingoModule;
    GameAfkingModule public afkingModule;
    DegenerusGameFoilPackModule public foilModule;
    AFKingSubscriptionToken public afkingSubToken;
    DegenerusParimutuel public parimutuel;
    DegenerusRecordBounty public recordBounty;
    CrapsViews public crapsBattle;
    CrapsEngine public crapsEngine;
    JackpotBattle public jackpotBattle;
    FLIP public coin;
    Coinflip public coinflip;
    DegenerusGame public game;
    GamePurchaseEntries public purchaseModule;
    JackpotBattle public crapsLifecycleModule;
    WWXRP public wwxrp;
    DegenerusAffiliate public affiliate;
    DegenerusJackpots public jackpots;
    DegenerusQuests public quests;
    DegenerusDeityPass public deityPass;
    DegenerusVault public vault;
    sDGNRS public sdgnrs;
    DGNRS public dgnrs;
    DegenerusAdmin public admin;
    GNRUS public gnrus;
    DegenerusOwnerGovernance public ownerGovernance;

    /// @dev Run `mineFlip` until the engine refuses with `NoWork` (nothing to do) or `RngNotReady`
    ///      (waiting on a word), or `maxCalls` calls have run. Any other revert is re-raised, so a
    ///      real failure inside the engine still fails the test. mineFlip is the only door into
    ///      the chain's work, in its fixed order; this is how a fixture "opens boxes", "settles
    ///      the decimator", "drains tickets" and so on.
    /// @return calls Successful mineFlip calls made.
    function _mineAll(uint256 maxCalls) internal returns (uint256 calls) {
        for (; calls < maxCalls; ++calls) {
            try game.mineRun(0) {} catch (bytes memory reason) {
                bytes4 sel = bytes4(reason);
                if (reason.length == 4 && (sel == bytes4(keccak256("NoWork()")) || sel == bytes4(keccak256("RngNotReady()")))) {
                    return calls;
                }
                assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
            }
        }
    }

    /// @dev One mineRun, tolerating only NoWork(). Every other revert is re-thrown; RngNotReady()
    ///      is deliberately not caught, so a request that can never be served fails the test.
    /// @return progressed False if the engine had no work.
    function _mineUnlessNoWork() internal returns (bool progressed) {
        try game.mineRun(0) {
            return true;
        } catch (bytes memory err) {
            if (err.length >= 4 && bytes4(err) == bytes4(keccak256("NoWork()"))) return false;
            assembly ("memory-safe") { revert(add(err, 32), mload(err)) }
        }
    }

    /// @dev Answers every outstanding request with `word` and mines until the engine is idle.
    function _mineToIdle(uint256 word) internal {
        for (uint256 i; i < 500; ++i) {
            uint256 id = mockVRF.lastRequestId();
            if (id != 0) {
                (,, bool fulfilled) = mockVRF.pendingRequests(id);
                if (!fulfilled) mockVRF.fulfillRandomWords(id, word);
            }
            if (game.rngComplete() && !game.advanceDue() && !game.rngLocked()) return;
            game.mineRun{gas: 15_000_000}(0);
        }
        revert("fixture: engine did not reach idle");
    }

    function _mineToIdle() internal {
        _mineToIdle(0xC0FFEE);
    }

    /// @dev Answers the latest request with `word`, unless it is served or the daily lock is held.
    function _answerUnlockedRequest(uint256 word) internal {
        uint256 id = mockVRF.lastRequestId();
        if (id == 0) return;
        (,, bool fulfilled) = mockVRF.pendingRequests(id);
        if (!fulfilled && !game.rngLocked()) mockVRF.fulfillRandomWords(id, word);
    }

    /// @dev Mines until the daily lock is released, in at most 64 calls.
    function _mineUntilLockReleased() internal {
        for (uint256 i; i < 64; i++) {
            if (!game.rngLocked()) return;
            game.mineRun(0);
        }
        revert("harness: lock never released");
    }

    /// @dev One mining call at the smallest allowance of a fixed ladder that succeeds, so a day
    ///      takes several calls and a test can act between them. False if every rung fails.
    function _mineLadder() internal returns (bool ok) {
        uint256[5] memory ladder = [uint256(2_000_000), 3_500_000, 6_000_000, 10_000_000, 16_700_000];
        for (uint256 r; r < ladder.length; ++r) {
            (ok,) = address(game).call{gas: ladder[r]}(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (ok) return true;
        }
    }

    /// @dev `_mineLadder`, then an uncapped call if every rung failed, so its revert surfaces.
    function _mineLadderOrRevert() internal {
        if (!_mineLadder()) game.mineRun(0);
    }

    /// @dev One mineFlip given the smallest allowance that succeeds (bisection over snapshots).
    ///      A zero-progress call reverts, so the minimal call runs exactly the next admitted chunk
    ///      and leaves too little allowance to admit a later, larger one.
    function _mineAtFloor() internal {
        uint256 lo = 200_000;
        uint256 hi = 30_000_000;
        while (hi - lo > 1_000) {
            uint256 mid = (lo + hi) / 2;
            uint256 snap = vm.snapshotState();
            (bool ok,) = address(game).call{gas: mid}(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            vm.revertToStateAndDelete(snap);
            if (ok) hi = mid;
            else lo = mid;
        }
        game.mineRun{gas: hi}(0);
    }

    /// @dev Answer and mine the mid-day work the engine requests on its own, until it is idle with
    ///      nothing in flight, the RNG is locked or a daily request is next. Request `id` takes the
    ///      word keccak256(abi.encode(tag, id)).
    /// @return answered The last request answered here, 0 if none.
    function _answerMiddayWork(MockVRFCoordinator vrf, string memory tag) internal returns (uint256 answered) {
        for (uint256 i; i < 64; ++i) {
            if (game.rngLocked()) return answered;
            uint8 action = game.nextMinerAction();
            if (action == uint8(DegenerusGameStorage.MinerAction.Idle)
                || action == uint8(DegenerusGameStorage.MinerAction.RequestDaily)) return answered;
            if (action == 2) {
                uint256 id = vrf.lastRequestId();
                (,, bool done) = vrf.pendingRequests(id);
                if (done) return answered;
                vrf.fulfillRandomWords(id, uint256(keccak256(abi.encode(tag, id))));
                answered = id;
            } else {
                game.mineRun(0);
            }
        }
        revert("harness: mid-day work did not settle");
    }

    /// @dev Drives the Craps maintenance worker, as the Game, until it reports no progress, so a
    ///      `NoWork` probe is not answered by scheduled table work. Fields waiting on words and
    ///      windows still taking bets remain.
    function _quietCrapsTable() internal {
        for (uint256 i = 0; i < 64; ++i) {
            vm.prank(address(game));
            if (!JackpotBattle(address(crapsBattle)).runCrapsMaintenance_g10712(gasleft() / 2).progressed) return;
        }
    }

    /// @dev Buys `qty` entries (400 a ticket) as `who` at the quoted price. Skips while the RNG is
    ///      locked or after game over, and swallows a refused buy. A non-zero `topUp` funds a short
    ///      `who` with the cost plus `topUp`.
    function _tryBuyTickets(address who, uint256 qty, uint256 topUp) internal {
        (,,, bool rngLocked_, uint256 priceWei) = game.purchaseInfo_g1027();
        if (rngLocked_ || game.gameOver()) return;
        uint256 cost = (priceWei * qty) / 400;
        if (cost == 0) return;
        if (topUp != 0 && who.balance < cost) vm.deal(who, cost + topUp);
        vm.prank(who);
        try game.purchaseOrderFor{value: cost}(0, qty, 0, bytes32(0), MintPaymentKind.DirectEth, false) {} catch {}
    }

    /// @dev Buys 4000 entries as `who` unless the RNG is locked. A refused buy reverts.
    function _buy4000Entries(address who) internal {
        (,,, bool rngLocked_, uint256 priceWei) = game.purchaseInfo_g1027();
        if (rngLocked_) return;
        vm.prank(who);
        game.purchaseOrderFor{value: (priceWei * 4000) / 400}(0, 4000, 0, bytes32(0), MintPaymentKind.DirectEth, false);
    }

    /// @dev Adds `price` to `who` and buys one whole ticket with it. A refused buy reverts.
    function _buyOneTicket(address who, uint256 price) internal {
        vm.deal(who, who.balance + price);
        vm.prank(who);
        game.purchaseOrderFor{value: price}(0, 400, 0, bytes32(0), MintPaymentKind.DirectEth, false);
    }

    /// @dev Gives `who` a Game wallet ID through the registration hook, as a first paying action
    ///      in another contract would. Non-paying doors (Craps board saves) require one.
    function _giveWalletId(address who) internal returns (uint32 id) {
        vm.prank(ContractAddresses.AFFILIATE);
        id = game.registerWallet_g9539(who, true);
    }

    mapping(address => uint32) private _aidCache;

    /// @dev Wallet ID of `a`, registering it when it holds none. Call before any `vm.prank`.
    function _aid(address a) internal returns (uint32 id) {
        id = _aidCache[a];
        if (id == 0) {
            id = game.walletIdOf_g3120(a);
            if (id == 0) id = _giveWalletId(a);
            _aidCache[a] = id;
        }
    }

    /// @dev Wallet IDs of `a`, registering any that hold none.
    function _aids(address[] memory a) internal returns (uint32[] memory ids) {
        ids = new uint32[](a.length);
        for (uint256 i; i < a.length; ++i) ids[i] = _aid(a[i]);
    }

    /// @dev Wallet ID the next registration takes (the length of the wallet table).
    function _nextWalletId() internal view returns (uint32) {
        return uint32(uint256(vm.load(address(game), bytes32(GameSlots.WALLETS))));
    }

    /// @dev `who`'s subscriber set position + 1; 0 = not in the set.
    function _subscriberIndexOf(address who) internal view returns (uint256 position1) {
        (, position1) = GameSlotKeys.subLane(address(game), game.walletIdOf_g3120(who));
    }

    /// @dev `_subscribers.length`.
    function _subscriberCount() internal view returns (uint256) {
        return uint256(vm.load(address(game), bytes32(GameSlots.SUBSCRIBERS)));
    }

    function _ticketWriteSlot() internal view returns (bool) {
        uint256 word = uint256(vm.load(address(game), bytes32(GameSlots.TICKET_WRITE_SLOT)));
        return (word >> (8 * GameSlots.TICKET_WRITE_SLOT_OFFSET)) & 1 != 0;
    }

    function _ticketsFullyProcessed() internal view returns (bool) {
        uint256 word = uint256(vm.load(address(game), bytes32(GameSlots.TICKETS_FULLY_PROCESSED)));
        return (word >> (8 * GameSlots.TICKETS_FULLY_PROCESSED_OFFSET)) & 1 != 0;
    }

    /// @dev Credit `amount` ETH to `who`'s prepaid AFKing balance, paid by this contract and
    ///      registering `who` when it holds no wallet ID.
    function _fundAfkingFor(address who, uint256 amount) internal {
        vm.deal(address(this), amount);
        game.depositAfkingFunding{value: amount}(_aid(who));
    }

    /// @dev Cost of one whole ticket (400 units) at the active purchase level.
    function _oneTicketCost() internal view returns (uint256) {
        uint24 targetLevel = game.jackpotPhase() ? game.currentLvl() : game.currentLvl() + 1;
        return PriceLookupLib.priceForLevel(targetLevel);
    }

    /// @dev `who`'s mineRun, which must issue a mid-day request. Returns the request ID.
    function _mineMiddayRequestAs(address who) internal returns (uint256 id) {
        uint256 prior = mockVRF.lastRequestId();
        vm.prank(who);
        game.mineRun(0);
        id = mockVRF.lastRequestId();
        assertGt(id, prior, "mineFlip issued the mid-day request");
        assertFalse(game.rngLocked(), "a mid-day request, not the daily one");
    }

    /// @dev Governance rotation to a fresh mock coordinator whose new subscription holds `funding`.
    function _rotateCoordinator(uint96 funding) internal returns (MockVRFCoordinator fresh) {
        fresh = new MockVRFCoordinator();
        uint256 sub = fresh.createSubscription();
        fresh.addConsumer(sub, address(game));
        if (funding != 0) fresh.fundSubscription(sub, funding);
        vm.prank(address(admin));
        game.updateVrfCoordinatorAndSub(address(fresh), sub, bytes32(uint256(1)), 300_000);
    }


    function _fixtureId(address player) internal view returns (uint32) {
        return uint32(uint256(vm.load(address(game), GameSlotKeys.walletId(player))));
    }
    function _fixtureId(uint32 id) internal pure returns (uint32) { return id; }
    function _fixturePayee(uint32 id) internal view returns (address payee) {
        if (id != 0) (, payee,) = game.resolveAccount_g7029(id, address(0));
    }


    function _fixtureMint(address probe) internal view returns (uint256) {
        return _fixtureMint(_fixtureId(probe));
    }

    function _fixtureMint(uint32 probe) internal view returns (uint256) {
        return game.mintPackedOfId_g5372(_fixtureId(probe));
    }

    function _fixtureHasDeity(address probe) internal view returns (bool) {
        return _fixtureHasDeity(_fixtureId(probe));
    }

    function _fixtureHasDeity(uint32 probe) internal view returns (bool) {
        return (_fixtureMint(probe) >> BitPackingLib.HAS_DEITY_PASS_SHIFT) & 1 != 0;
    }

    function _fixtureBalances(address probe) internal view returns (uint256) {
        return _fixtureBalances(_fixtureId(probe));
    }

    function _fixtureBalances(uint32 probe) internal view returns (uint256) {
        if (uint256(vm.load(address(game), bytes32(GameSlots.GAME_OVER_STATE_PACKED))) >> 56 & 0xff != 0) return 0;
        return uint256(vm.load(address(game), GameSlotKeys.balances(_fixtureId(probe))));
    }

    function _fixtureClaimable(address probe) internal view returns (uint256) { return uint128(_fixtureBalances(probe)); }

    function _fixtureClaimable(uint32 probe) internal view returns (uint256) { return uint128(_fixtureBalances(probe)); }
    function _fixtureAfking(address probe) internal view returns (uint256) { return _fixtureBalances(probe) >> 128; }

    function _fixtureAfking(uint32 probe) internal view returns (uint256) { return _fixtureBalances(probe) >> 128; }

    function _fixtureEntries(uint24 lvl, address probe) internal view returns (uint32 total) {
        return _fixtureEntries(lvl, _fixtureId(probe));
    }

    function _fixtureEntries(uint24 lvl, uint32 probe) internal view returns (uint32 total) {
        uint32 id = _fixtureId(probe);
        uint256 word = uint256(vm.load(address(game), keccak256(abi.encode(id, GameSlots.TICKET_PENDING))));
        uint256 parity = lvl & 1;
        if (uint24(word >> (168 + parity * 24)) == lvl) {
            total = uint32(word >> (parity * 84 + 8)) + uint32(word >> (parity * 84 + 50));
        }
        if (lvl == 0) return total;
        uint256 position = (lvl - 1) % 100;
        uint256 header = uint256(vm.load(address(game), keccak256(abi.encode((position + 1) | 0x400000, GameSlots.TICKET_QUEUE))));
        uint24 occupying = uint24(header >> 32);
        if (occupying == 0) occupying = uint24(position + 1);
        if (occupying == lvl) {
            uint256 lane = uint256(vm.load(address(game), bytes32(uint256(keccak256(abi.encode(id, GameSlots.FAR_FUTURE_OWED))) + position / 8)));
            total += uint32(lane >> ((position % 8) * 32)) & 0x3fffffff;
        }
    }

    /// @dev patchForFoundry.js DEPLOY_TIMESTAMP: day index 1 under DEPLOY_DAY_BOUNDARY = 0.
    uint256 internal constant DEPLOY_TS_DEGENESIS = 86400;
    /// @dev Day index 9 (MAIN_LAUNCH_DAY), at the same time of day.
    uint256 internal constant DEPLOY_TS_LEGACY = 86400 + 8 days;

    /// @dev Timestamp `_deployProtocol` warps to before the first CREATE.
    function _deployTimestamp() internal pure virtual returns (uint256) {
        return DEPLOY_TS_LEGACY;
    }

    /// @dev Day index of the deploy day: 1 on the Degenesis fixture, 9 on the default one.
    function _deployDay() internal pure returns (uint24) {
        return GameTimeLib.currentDayIndexAt(_deployTimestamp());
    }

    /// @dev Day index `day`, counted for a day-1 deploy, moved onto this fixture's deploy day.
    function _relDay(uint256 day) internal pure returns (uint24) {
        return uint24(day + _deployDay() - 1);
    }

    /// @dev Timestamp `ts`, written for a deploy at DEPLOY_TS_DEGENESIS, moved onto this fixture's deploy time.
    function _relTs(uint256 ts) internal pure returns (uint256) {
        return ts + _deployTimestamp() - DEPLOY_TS_DEGENESIS;
    }

    function _affiliateBootstrap() internal pure virtual returns (
        address[] memory, bytes32[] memory, uint8[] memory, address[] memory, bytes32[] memory
    ) {
        return (new address[](0), new bytes32[](0), new uint8[](0), new address[](0), new bytes32[](0));
    }

    /// @dev The vault holds the DGNRS allocation; fixtures that need DGNRS holders draw from it.
    function _dgnrsFromVault(address to, uint256 amount) internal {
        vm.prank(ContractAddresses.VAULT);
        require(dgnrs.transfer(to, amount), "fixture: vault DGNRS transfer");
    }

    /// @dev Gives `to` soulbound sDGNRS as the Game does: a payout from a reward pool.
    function _sdgnrsFromPool(address to, uint256 amount) internal {
        vm.prank(ContractAddresses.GAME);
        require(sdgnrs.transferFromPool_g106128(sDGNRS.Pool.Affiliate, to, amount) == amount, "fixture: pool too small");
    }

    function _deployProtocol() internal {
        _deployProtocol(true);
    }

    /// @dev Every protocol contract, in the order of DEPLOY_ORDER in predictAddresses.js.
    function _deployCanonical() internal {
        // BEGIN CANONICAL DEPLOYMENTS
        (address[] memory owners, bytes32[] memory codes, uint8[] memory kicks,
            address[] memory players, bytes32[] memory refs) = _affiliateBootstrap();
        icons32 = Icons32Data(payable(deployCode("Icons32Data.sol:Icons32Data", abi.encode(false))));
        bingoModule = DegenerusGame(payable(deployCode("Eip170Actions.sol:Eip170Actions", abi.encode())));
        purchaseModule = GamePurchaseEntries(payable(deployCode("Eip170Purchase.sol:Eip170Purchase", abi.encode())));
        mintModule = DegenerusGameMintModule(payable(deployCode("Eip170Mint.sol:Eip170Mint", abi.encode())));
        foilModule = DegenerusGameFoilPackModule(payable(deployCode("Eip170DegenesisFoil.sol:Eip170DegenesisFoil", abi.encode())));
        advanceModule = DegenerusGameAdvanceModule(payable(deployCode("Eip170Advance.sol:Eip170Advance", abi.encode())));
        jackpotModule = DegenerusGameJackpotModule(payable(deployCode("Eip170Jackpot.sol:Eip170Jackpot", abi.encode())));
        jackpotDrawModule = DegenerusGameJackpotDrawModule(payable(deployCode("Eip170JackpotDraw.sol:Eip170JackpotDraw", abi.encode())));
        whaleModule = DegenerusGameWhaleModule(payable(deployCode("Eip170Whale.sol:Eip170Whale", abi.encode())));
        ticketModule = DegenerusGameTicketModule(payable(deployCode("Eip170TicketFoil.sol:Eip170TicketFoil", abi.encode())));
        lootboxModule = DegenerusGameLootboxModule(payable(deployCode("Eip170Lootbox.sol:Eip170Lootbox", abi.encode())));
        boonModule = DegenerusGameBoonModule(payable(deployCode("Eip170Boon.sol:Eip170Boon", abi.encode())));
        degeneretteModule = DegenerusGameDegeneretteModule(payable(deployCode("Eip170Degenerette.sol:Eip170Degenerette", abi.encode())));
        afkingModule = GameAfkingModule(payable(deployCode("Eip170Afking.sol:Eip170Afking", abi.encode())));
        gameOverModule = DegenerusGameGameOverModule(payable(deployCode("Eip170Endgame.sol:Eip170Endgame", abi.encode())));
        decimatorModule = DegenerusGameDecimatorModule(payable(deployCode("Eip170Decimator.sol:Eip170Decimator", abi.encode())));
        minerModule = DegenerusGame(payable(deployCode("Eip170MinerRng.sol:Eip170MinerRng", abi.encode())));
        coin = FLIP(payable(deployCode("FLIP.sol:FLIP", abi.encode())));
        game = DegenerusGame(payable(deployCode("DegenerusGame.sol:DegenerusGame", abi.encode())));
        coinflip = Coinflip(payable(deployCode("Coinflip.sol:Coinflip", abi.encode())));
        quests = DegenerusQuests(payable(deployCode("Eip170Quests.sol:Eip170Quests", abi.encode())));
        affiliate = DegenerusAffiliate(payable(deployCode("Eip170Affiliate.sol:Eip170Affiliate", abi.encode(owners, codes, kicks, players, refs))));
        jackpots = DegenerusJackpots(payable(deployCode("DegenerusJackpots.sol:DegenerusJackpots", abi.encode())));
        deityPass = DegenerusDeityPass(payable(deployCode("DegenerusDeityPass.sol:DegenerusDeityPass", abi.encode())));
        vault = DegenerusVault(payable(deployCode("DegenerusVault.sol:DegenerusVault", abi.encode())));
        sdgnrs = sDGNRS(payable(deployCode("sDGNRS.sol:sDGNRS", abi.encode())));
        dgnrs = DGNRS(payable(deployCode("DGNRS.sol:DGNRS", abi.encode())));
        admin = DegenerusAdmin(payable(deployCode("DegenerusAdmin.sol:DegenerusAdmin", abi.encode())));
        gnrus = GNRUS(payable(deployCode("GNRUS.sol:GNRUS", abi.encode())));
        afkingSubToken = AFKingSubscriptionToken(payable(deployCode("AFKingSubscriptionToken.sol:AFKingSubscriptionToken", abi.encode())));
        parimutuel = DegenerusParimutuel(payable(deployCode("DegenerusParimutuel.sol:DegenerusParimutuel", abi.encode())));
        recordBounty = DegenerusRecordBounty(payable(deployCode("DegenerusRecordBounty.sol:DegenerusRecordBounty", abi.encode())));
        crapsEngine = CrapsEngine(payable(deployCode("Eip170CrapsEngine.sol:Eip170CrapsEngine", abi.encode())));
        crapsLifecycleModule = JackpotBattle(payable(deployCode("Eip170JackpotBattle.sol:Eip170JackpotBattle", abi.encode())));
        crapsBattle = CrapsViews(payable(deployCode("CrapsViews.sol:CrapsViews", abi.encode())));
        wwxrp = WWXRP(payable(deployCode("WWXRP.sol:WWXRP", abi.encode())));
        ownerGovernance = DegenerusOwnerGovernance(payable(deployCode("DegenerusOwnerGovernance.sol:DegenerusOwnerGovernance", abi.encode())));
        degenesisModule = DegenerusGameDegenesisModule(payable(address(foilModule)));
        rngModule = DegenerusGameRngModule(payable(address(minerModule)));
        jackpotBattle = JackpotBattle(payable(address(crapsBattle)));
        // END CANONICAL DEPLOYMENTS
    }

    /// @dev Genesis batching tests leave the one-time setup for the measured transaction.
    function _deployProtocol(bool initializeDeities) internal {
        vm.warp(_deployTimestamp());

        // --- Deploy 2 mocks (nonces 1-2), then the protocol from nonce 3 ---
        mockVRF = new MockVRFCoordinator();           // nonce 1
        mockStETH = new MockStETH();                  // nonce 2

        _deployCanonical();
        // A post-Degenesis unit-test fixture must seed logical headers explicitly:
        // advancing wall time alone no longer advances gameplay. Day-one fixtures skip this.
        uint24 fixtureDay = _deployDay();
        if (fixtureDay != 1) {
            _seedLogicalFixtureDay(fixtureDay);
            _seedCrapsFixtureCursor(fixtureDay);
        }
        if (initializeDeities) game.initProtocolDeity();
        // The fixture's own seeding (the cheats above) ends here: a state cheat after this marker
        // is the test's own edit.
        emit log_named_uint("rng-fixture-end", 0);
    }

    /// @dev The synthetic post-bootstrap history has no outstanding scheduled battles.
    function _seedCrapsFixtureCursor(uint24 day) internal {
        bytes32 slot = bytes32(uint256(11));
        uint256 word = uint256(vm.load(address(crapsBattle), slot));
        vm.store(address(crapsBattle), slot, bytes32((word & ~uint256(type(uint64).max)) | (uint256(day) * 8)));
    }

    /// @dev Header-only post-Degenesis fixture, with no synthetic results or seed emissions.
    ///      End-to-end bootstrap tests use DegenesisDeployProtocol and the actual request chain.
    function _seedLogicalFixtureDay(uint24 day) internal {
        // The wall-day read comes before the load: each allowlisted seed is a load immediately
        // followed by its store, with no call between them.
        uint256 wall = game.currentWallDayView();
        uint256 session = uint256(vm.load(address(game), bytes32(GameSlots.RNG_REQUEST_DAY)));
        session =(session & ~((uint256(0xff) << 24) | (uint256(0xffffff) << 216))) | (uint256(1) << 24) | (wall << 216);
        vm.store(address(game), bytes32(GameSlots.RNG_REQUEST_DAY), bytes32(session));
        uint256 clocks = uint256(vm.load(address(game), bytes32(GameSlots.LAST_DAILY_COMPLETED_AT)));
        vm.store(address(game), bytes32(GameSlots.LAST_DAILY_COMPLETED_AT), bytes32((clocks & ~(uint256(type(uint48).max) << 128)) | (vm.getBlockTimestamp() << 128)));
        uint256 header = uint256(vm.load(address(game), bytes32(0)));
        header = (header & ~(uint256(0xffffff) << 24)) | (uint256(day) << 24);
        vm.store(address(game), bytes32(0), bytes32(header));
        uint256 afking = uint256(vm.load(address(game), bytes32(GameSlots.AFKING_ENDPOINT_DAY)));
        afking = (afking & ~(uint256(0xffffff) << 216)) | (uint256(day) << 216);
        vm.store(address(game), bytes32(GameSlots.AFKING_ENDPOINT_DAY), bytes32(afking));
        _syncCoinflipFixtureDay(day);
    }

    /// @dev Unit-test request headers only: preserve claim cursors, records, quest clocks and completion state.
    function _setRequestedFixtureDay(uint24 day) internal {
        uint256 header = uint256(vm.load(address(game), bytes32(0)));
        vm.store(address(game), bytes32(0), bytes32((header & ~(uint256(0xffffff) << 24)) | (uint256(day) << 24)));
        uint256 flips = uint256(vm.load(address(coinflip), bytes32(uint256(4))));
        vm.store(address(coinflip), bytes32(uint256(4)),
            bytes32((flips & ~(uint256(0xffffff) << 176)) | (uint256(day) << 176)));
    }

    /// @dev Warps to `intoDay` seconds past the daily reset that opens GameTimeLib day `day`.
    function _warpPastReset(uint24 day, uint256 intoDay) internal {
        vm.warp((uint256(day - 1) + ContractAddresses.DEPLOY_DAY_BOUNDARY) * 1 days + 82_620 + intoDay);
    }

    /// @dev Puts the requested day and the wall clock both just inside day `day`.
    function _warpToRequestedDay(uint24 day) internal {
        _setRequestedFixtureDay(day);
        _warpPastReset(day, 1);
    }

    /// @dev Synchronize a synthetic Game header without changing its request/completion state.
    function _syncCoinflipFixtureDay(uint24 day) internal {
        uint256 flips = uint256(vm.load(address(coinflip), bytes32(uint256(4))));
        flips = (flips & ~(uint256(0xffffff) << 176)) | (uint256(day) << 176);
        for (uint256 i; i < 5; ++i) {
            uint256 shift = (i == 4 ? 19 : 4 + 3 * i) * 8;
            flips = (flips & ~(uint256(0xffffff) << shift)) | (uint256(day) << shift);
        }
        vm.store(address(coinflip), bytes32(uint256(4)), bytes32(flips));
        bytes32 root = 0x04343aaa474371a66bb47cad27e6432f6ed56b02c7b23c6e11e4d1818f7af200;
        uint256 pair = uint256(vm.load(address(quests), root));
        uint256 mask = uint256(0xffffff) | (uint256(0xffffff) << 64);
        pair = (pair & ~mask) | day | (uint256(day) << 64);
        vm.store(address(quests), root, bytes32(pair));
    }

    /// @dev The coinflip result the daily apply stores for `day` when its coin word is `coinWord`
    ///      (the day's word plus its queued reverse flips). A fixture that starts a session past the
    ///      apply needs it: the x0 consolidation reads this result to pay or skip the BAF.
    function _storeCoinflipResult(uint24 day, uint256 coinWord) internal {
        bytes32 slot = keccak256(abi.encode(uint256(day >> 5), PeripheralSlots.CF_DAY_RESULTS));
        uint256 shift = uint256(day & 31) * 8;
        uint256 lane = coinWord & 1 == 1 ? uint256(FlipRoundLib.coinflipRewardPercent(0, coinWord)) : 1;
        uint256 results = uint256(vm.load(address(coinflip), slot)) & ~(uint256(0xff) << shift);
        vm.store(address(coinflip), slot, bytes32(results | (lane << shift)));
    }

    /// @dev Reach the real post-daily subscription window after a test advances time.
    ///      Uses production mining and mock VRF fulfillment, never bypasses the timing lock.
    function _finishSubscriptionWindow() internal {
        for (uint256 i; i < 1000; ++i) {
            if (!game.advanceDue() && game.rngComplete()) return;
            uint256 request = mockVRF.lastRequestId();
            if (request != 0) {
                (,, bool fulfilled) = mockVRF.pendingRequests(request);
                if (!fulfilled) mockVRF.fulfillRandomWords(request, uint256(keccak256(abi.encode("subscription-window", request))));
            }
            game.mineRun(0);
        }
        revert("subscription window did not open");
    }

    /// @dev A seat `player` holds, for a new subscription to burn (subscribe's `seatId`). A holder
    ///      gets back one of its existing serials; a non-holder receives one through the real
    ///      game-side mint (seats are pushed on pass acquisition, so this pranks the GAME into the
    ///      token's gated mint exactly as `_grantSeatCoin` does, and also sets the game-side latch
    ///      so the production path would not mint a second one). Compute it BEFORE a `vm.prank`:
    ///      the token reads here would consume the prank.
    function _grantSeat(address player) internal returns (uint256 tokenId) {
        if (afkingSubToken.balanceOf(player) == 0) {
            _markSeatEligible(player);
            vm.prank(ContractAddresses.GAME);
            afkingSubToken.mintSeatFor(player);
            return uint256(afkingSubToken.nextSerial()) - 1;
        }
        return _seatOf(player);
    }

    /// @dev Subscribes `who` to lootbox mode at daily quantity `q` from its own address. A new run
    ///      burns a seat, so `who` is granted one first.
    function _subscribeLootbox(address who, uint8 q) internal {
        uint256 seat = _grantSeat(who);
        vm.prank(who);
        game.subscribe(0, false, q, seat);
    }

    /// @dev The lowest serial `player` holds (0 when it holds none). Test-only linear scan.
    function _seatOf(address player) internal view returns (uint256) {
        uint256 next = afkingSubToken.nextSerial();
        for (uint256 t = 1; t < next; ++t) {
            try afkingSubToken.ownerOf(t) returns (address o) {
                if (o == player) return t;
            } catch {}
        }
        return 0;
    }

    /// @dev Raises the live next-pool half (low 128 bits of prizePoolsPacked) to at least `target`.
    function _raiseNextPool(uint256 target) internal {
        uint256 packed = uint256(vm.load(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED)));
        if (uint128(packed) >= target) return;
        vm.store(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED),
            bytes32((packed & ~uint256(type(uint128).max)) | target));
    }

    /// @dev Raises the live future-pool half (high 128 bits of prizePoolsPacked) to at least `target`.
    function _raiseFuturePool(uint256 target) internal {
        uint256 packed = uint256(vm.load(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED)));
        if (packed >> 128 >= target) return;
        vm.store(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED), bytes32(uint256(uint128(packed)) | (target << 128)));
    }

    /// @dev Sets the live future-pool half to exactly `value`, keeping the next half.
    function _setFuturePool(uint256 value) internal {
        uint256 packed = uint256(vm.load(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED)));
        vm.store(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED), bytes32(uint256(uint128(packed)) | (value << 128)));
    }

    /// @dev Deliver `rngWord` to buffer `index` with today's daily work sealed (dailyIdx = today,
    ///      tickets drained), as after a mid-day request: the cohort's read consumers are the
    ///      engine's only work.
    function _landSealedDayWord(uint48 index, uint256 rngWord) internal {
        RecyclingState.seedWord(address(game), index, bytes32(rngWord));
        uint256 slot0 = uint256(vm.load(address(game), bytes32(0)));
        slot0 = (slot0 & ~(uint256(0xFFFFFF) << 24)) | (uint256(game.currentDayView_g542950()) << 24) | (uint256(1) << 192);
        vm.store(address(game), bytes32(0), bytes32(slot0));
    }

    /// @dev Mint FLIP to `who` through the game-gated mint, which keeps supply consistent.
    function _mintFlipAsGame(address who, uint256 amount) internal {
        vm.prank(address(game));
        coin.mintForGame_g152734(who, amount);
    }

    /// @dev Pin sDGNRS's once-per-level automatic whale purchase shut for fixtures that
    ///      measure the level clock (bonus / turbo / forced-quest days): the protocol buy
    ///      routes a quarter of sDGNRS's claimable into the prize pools each level and would
    ///      move the day a target is met. `_sdgnrsBonusLevel` (uint24, GameSlots) set
    ///      to its maximum makes the STAGE gate `level > _sdgnrsBonusLevel` never hold.
    ///      Self-validating: reverts if the slot layout drifted.
    function _pinSdgnrsWhaleBuyShut() internal {
        bytes32 slot = bytes32(GameSlots.SDGNRS_BONUS_LEVEL);
        uint256 word = uint256(vm.load(address(game), slot));
        uint256 mask = uint256(0xFFFFFF) << (GameSlots.SDGNRS_BONUS_LEVEL_OFFSET * 8);
        require(word & mask == 0, "pinSdgnrsWhaleBuyShut: latch already set");
        vm.store(address(game), slot, bytes32(word | mask));
    }

    /// @dev Set the SEAT_CLAIMED lifetime eligibility latch (`BitPackingLib.SEAT_CLAIMED_SHIFT`
    ///      of `mintPacked_`) as the whale module's
    ///      pass-acquisition hook would. Self-validating via the game's
    ///      mintPackedFor view: reverts if the slot layout drifted.
    function _markSeatEligible(address player) internal {
        _giveWalletId(player);
        bytes32 slot = GameSlotKeys.mintPacked(player);
        uint256 packed = uint256(vm.load(address(game), slot));
        vm.store(address(game), slot, bytes32(packed | (uint256(1) << BitPackingLib.SEAT_CLAIMED_SHIFT)));
        require(
            (game.mintPackedFor(player) >> BitPackingLib.SEAT_CLAIMED_SHIFT) & 1 == 1,
            "seatEligible: mintPacked_ slot mismatch"
        );
    }

    /// @dev The Game's logical day, read from storage so it can be an argument of a pranked call.
    function _fixtureGameDay() internal view returns (uint24) {
        return GameSlotKeys.dailyIdx(address(game));
    }

    /// @dev The last day whose subscriber pass completed.
    function _fixtureEndpointDay() internal view returns (uint24) {
        return uint24(uint256(vm.load(address(game), bytes32(GameSlots.AFKING_ENDPOINT_DAY)))
            >> (8 * GameSlots.AFKING_ENDPOINT_DAY_OFFSET));
    }

    /// @dev The Game's protocol subscription flags (mask 4 = Vault owner pause).
    function _protocolFlags() internal view returns (uint8) {
        return uint8(uint256(vm.load(address(game), bytes32(GameSlots.AFKING_PROTOCOL_FLAGS)))
            >> (8 * GameSlots.AFKING_PROTOCOL_FLAGS_OFFSET));
    }

    /// @dev `who`'s daily AFKing quantity, 0 for a non-member.
    function _dailyQtyOf(address who) internal view returns (uint8) {
        return uint8(GameSlotKeys.subQuantity(address(game), game.walletIdOf_g3120(who)));
    }

    /// @dev Next unsettled position of the read buffer (left at the read count on completion).
    function _boxCursor() internal view returns (uint256) {
        return uint48(uint256(vm.load(address(game), bytes32(GameSlots.BOX_CURSOR))) >> (8 * GameSlots.BOX_CURSOR_OFFSET));
    }

    /// @dev The wallet's Decimator entry at `lvl`: the entry word's owner ID (bits 0..31).
    function _entryOwner(uint32 id, uint24 lvl) internal view returns (uint32) {
        uint256 latest = uint256(vm.load(address(game), GameSlotKeys.byId(id, GameSlots.DEC_BATTLE_PLAYERS)));
        if (uint24(latest >> 64) != lvl) return 0;
        uint256 p = uint64(latest) - 1;
        bytes32 entrySlot = keccak256(abi.encode(p >> 1, GameSlots.DEC_BATTLE_ENTRIES));
        return uint32(uint256(vm.load(address(game), entrySlot)) >> ((p & 1) * 128));
    }

    /// @dev DecBattleRound.openedDay sits after poolWei (96) + count (40) + totalCreditedStack (64).
    uint256 private constant OPENED_DAY_SHIFT = 200;

    /// @dev Open the next level's Decimator window today: the window flag and the round's opened day.
    function _openWindow() internal returns (uint24 lvl) {
        lvl = game.currentLvl() + 1;
        bytes32 flagsSlot = bytes32(GameSlots.DECIMATOR_FLAGS);
        uint256 flags = uint256(vm.load(address(game), flagsSlot));
        vm.store(address(game), flagsSlot, bytes32(flags | (uint256(1) << (GameSlots.DECIMATOR_FLAGS_OFFSET * 8))));
        bytes32 roundSlot = keccak256(abi.encode(uint256(lvl), GameSlots.DEC_BATTLE_ROUNDS));
        uint256 round = uint256(vm.load(address(game), roundSlot));
        vm.store(address(game), roundSlot, bytes32(round | (uint256(game.currentDayView_g542950()) << OPENED_DAY_SHIFT)));
        require(game.decimatorActive(), "fixture: decimator window flag");
    }

    /// @dev Open the growth market on `round` (the key-0 route tuple placement and views read).
    function _openMarket(uint24 round) internal {
        vm.mockCall(
            address(game),
            abi.encodeWithSelector(bytes4(keccak256("getGrowth(uint24)")), uint24(0)),
            abi.encode(uint256(0), uint256(0), uint256(0), round, true, uint8(0))
        );
    }

    /// @dev Puts the Game at level `lvl`, where WWXRP reads it: Game slot 0.
    function _setGameLevel(uint24 lvl) internal {
        bytes32 slot = bytes32(GameSlots.LEVEL);
        uint256 shift = GameSlots.LEVEL_OFFSET * 8;
        uint256 word = uint256(vm.load(address(game), slot));
        vm.store(address(game), slot, bytes32((word & ~(uint256(0xFFFFFF) << shift)) | (uint256(lvl) << shift)));
        assertEq(game.currentLvl(), lvl);
    }

    uint256 internal constant WWXRP_LANE_SHIFT = 232;

    /// @dev `boonPacked[id].slot1` (the lane word WWXRP reads raw).
    function _boonSlot1(uint32 id) internal pure returns (bytes32) {
        return bytes32(uint256(GameSlotKeys.byId(id, GameSlots.BOON_PACKED)) + 1);
    }

    /// @dev A live, non-deity WWXRP lane of `tier` stamped today for wallet `id`.
    function _seedWwxrpLane(uint32 id, uint256 tier) internal {
        bytes32 s = _boonSlot1(id);
        uint256 v = uint256(vm.load(address(game), s));
        uint256 lane = tier | (uint256(game.currentDayView_g542950()) << 3);
        vm.store(address(game), s, bytes32((v & ~(uint256(0xFFFFFF) << WWXRP_LANE_SHIFT)) | (lane << WWXRP_LANE_SHIFT)));
    }

    /// @dev WalletRegistered events from the Game in `logs`: count, last ID and last owner.
    function _registrations(Vm.Log[] memory logs) internal view returns (uint256 n, uint32 lastId, address lastOwner) {
        bytes32 registered = keccak256("WalletRegistered(uint32,address)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game) || logs[i].topics[0] != registered) continue;
            ++n;
            lastId = uint32(uint256(logs[i].topics[1]));
            lastOwner = address(uint160(uint256(logs[i].topics[2])));
        }
    }

    function _registrationCount(Vm.Log[] memory logs) internal view returns (uint256 n) {
        (n,,) = _registrations(logs);
    }

    /// @dev Land a deterministic non-zero daily word for the current view day in the game's
    ///      rngWordByDay (written through RecyclingState), as a completed daily draw leaves it.
    ///      Self-validating: reverts if that slot is stale. No-op when the day is already drawn.
    function _primeCurrentDayRng() internal {
        uint24 d = game.currentDayView_g542950();
        if (game.rngWordForDay(d) == 0) {
            RecyclingState.seedDailyWord(address(game), d, uint256(keccak256(abi.encode("primeRng", d))));
        }
        require(game.rngWordForDay(d) != 0, "primeRng: rngWordByDay slot mismatch");
    }

    /// @dev The stage of the last Advance event the game emitted in `logs`, or 255 when there is none.
    function _lastAdvanceStage(Vm.Log[] memory logs) internal view returns (uint8 stage) {
        stage = 255;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(game) && logs[i].topics.length != 0 && logs[i].topics[0] == keccak256("Advance(uint8,uint24)")) {
                (stage,) = abi.decode(logs[i].data, (uint8, uint24));
            }
        }
    }

    /// @dev The MinerWork(caller, firstAction, executionGas, flipReward) of a single mineFlip.
    function _soleMinerWork(Vm.Log[] memory logs) internal view returns (uint8 first, uint256 measured, uint256 reward) {
        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(game) && logs[i].topics.length != 0 && logs[i].topics[0] == keccak256("MinerWork(address,uint8,uint256,uint256)")) {
                (first, measured, reward) = abi.decode(logs[i].data, (uint8, uint256, uint256));
                ++seen;
            }
        }
        assertEq(seen, 1, "one MinerWork per mineFlip");
    }

    /// @dev The miner clock (GameMiner._minerRewardDueAt): the later of the latest VRF request
    ///      (slot-0 rngRequestTime) and the current day reset.
    function _rewardDueAt() internal view returns (uint256 due) {
        due = uint48(uint256(vm.load(address(game), bytes32(0))) >> 48);
        uint256 ts = vm.getBlockTimestamp();
        uint256 reset = ts - (ts - 82_620) % 1 days;
        if (reset > due) due = reset;
    }

    /// @dev Seconds on the miner clock: time since `_rewardDueAt`, zero before it.
    function _rewardElapsed() internal view returns (uint256) {
        uint256 due = _rewardDueAt();
        uint256 ts = vm.getBlockTimestamp();
        return ts > due ? ts - due : 0;
    }

    /// @dev True while the VRF coordinator holds an unanswered request.
    function _vrfRequestOpen() internal view returns (bool) {
        uint256 id = mockVRF.lastRequestId();
        if (id == 0) return false;
        (,, bool fulfilled) = mockVRF.pendingRequests(id);
        return !fulfilled;
    }

    /// @dev Mine until a daily request holds the RNG lock, warping a day past any call that reverts.
    function _driveToDailyRequest() internal {
        for (uint256 i; i < 200 && !game.rngLocked(); ++i) {
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) vm.warp(block.timestamp + 1 days + 1);
        }
        require(game.rngLocked(), "harness: a daily request must be in flight");
    }

    /// @dev Until no advance is due and the RNG is unlocked: answer an open request with `vrfWord`,
    ///      mine once and answer again.
    /// @return idle False if `rounds` ran out first.
    function _drainDelivering(uint256 vrfWord, uint256 rounds) internal returns (bool idle) {
        for (uint256 i; i < rounds; ++i) {
            if (!game.advanceDue() && !game.rngLocked()) return true;
            OpenVrfRequest.answer(mockVRF, vrfWord);
            if (!game.advanceDue() && !game.rngLocked()) return true;
            game.mineRun(0);
            OpenVrfRequest.answer(mockVRF, vrfWord);
        }
    }

    /// @dev Mine, then answer an open request with `vrfWord`, until no advance is due and the RNG
    ///      is unlocked or `rounds` have run; then finish the read consumers.
    function _drainMineFirst(uint256 vrfWord, uint256 rounds) internal {
        for (uint256 i; i < rounds; ++i) {
            if (!game.advanceDue() && !game.rngLocked()) break;
            game.mineRun(0);
            OpenVrfRequest.answer(mockVRF, vrfWord);
        }
        _finishReadConsumers();
    }

    /// @dev Answer each open request (round i takes `firstWord + i`) and finish its read consumers
    ///      until no advance is due and the RNG session is complete.
    function _drainCohorts(uint256 firstWord, uint256 rounds) internal {
        for (uint256 i; i < rounds; ++i) {
            OpenVrfRequest.answer(mockVRF, firstWord + i);
            _finishReadConsumers();
            if (!game.advanceDue() && game.rngComplete()) return;
            if (game.advanceDue()) game.mineRun(0);
        }
        revert("harness: cohorts never settled");
    }

    /// @dev Drain the mid-day work the engine requests on its own until it is idle with nothing in
    ///      flight, the RNG is locked or a daily request is next. `answer` serves an open request.
    function _runMiddayWork(function() internal answer) internal {
        for (uint256 i; i < 64; ++i) {
            if (game.rngLocked()) return;
            uint8 action = game.nextMinerAction();
            if (action == uint8(DegenerusGameStorage.MinerAction.Idle)
                || action == uint8(DegenerusGameStorage.MinerAction.RequestDaily)) return;
            if (action == 2) {
                (,, bool done) = mockVRF.pendingRequests(mockVRF.lastRequestId());
                if (done) return;
                answer();
            } else {
                game.mineRun(0);
            }
        }
        revert("harness: mid-day work did not settle");
    }

    /// @dev Mint `amount` FLIP to `who` as the Game and have `who` deposit it on the coinflip.
    function _selfDeposit(address who, uint256 amount) internal {
        vm.prank(address(game));
        coin.mintForGame_g152734(who, amount);
        vm.prank(who);
        coinflip.playCoinflip(0, amount);
    }

    /// @dev Writes the Game's `level` and nothing else.
    function _writeLevel(uint24 lvl) internal {
        uint256 shift = GameSlots.LEVEL_OFFSET * 8;
        uint256 header = uint256(vm.load(address(game), bytes32(GameSlots.LEVEL)));
        vm.store(address(game), bytes32(GameSlots.LEVEL),
            bytes32((header & ~(uint256(0xffffff) << shift)) | (uint256(lvl) << shift)));
    }

    /// @dev Switch the level quest type and bump its version, as a roll does.
    function _setLevelQuest(uint8 qt) internal {
        uint256 w = uint256(vm.load(address(quests), bytes32(QaSlots.ACTIVE)));
        uint256 version = uint24(w >> 136) + 1;
        w = (w & ~(uint256(0xffffffff) << 128)) | (uint256(qt) << 128) | ((version & 0xffffff) << 136);
        vm.store(address(quests), bytes32(QaSlots.ACTIVE), bytes32(w));
    }

    /// @dev Publish `day` with slot 0 MINT_ETH (quest type 1) and slot 1 `slot1Type`, and advance the
    ///      logical day (Game header and Coinflip mirror).
    function _setDaily(uint24 day, uint8 slot1Type) internal virtual {
        uint256 w = uint256(vm.load(address(quests), bytes32(QaSlots.ACTIVE)));
        uint256 rec0 = uint256(day) | (uint256(1) << 24);
        uint256 rec1 = uint256(day) | (uint256(slot1Type) << 24);
        w = (w & ~uint256(type(uint128).max)) | rec0 | (rec1 << 64);
        vm.store(address(quests), bytes32(QaSlots.ACTIVE), bytes32(w));
        _setRequestedFixtureDay(day);
    }

    /// @dev Sets `player`'s quest streak and base streak to `q` with sync day 1. The effective base
    ///      streak is `baseStreak` when the sync day is the active quest day, so both carry `q`.
    function _seedQuestStreak(address player, uint16 q) internal {
        uint32 id = game.walletIdOf_g3120(player);
        if (id == 0) id = _giveWalletId(player);
        // PlayerQuestState: lastSyncDay at byte 6, streak at byte 9, baseStreak at byte 11.
        vm.store(address(quests), keccak256(abi.encode(uint256(id), QaSlots.STATE)),
            bytes32((uint256(1) << 48) | (uint256(q) << 72) | (uint256(q) << 88)));
    }

    /// @dev `n` new subscribers at quantity 1, each funded with `poolEach` of prepaid AFKing ETH
    ///      before subscribing.
    function _setupFundedSubs(uint256 n, string memory prefix, uint256 poolEach, bool isTicket)
        internal
        returns (address[] memory subs)
    {
        subs = new address[](n);
        for (uint256 i; i < n; ++i) {
            address who = makeAddr(string(abi.encodePacked(prefix, vm.toString(i))));
            subs[i] = who;
            uint256 seat = _grantSeat(who);
            _fundAfkingFor(who, poolEach);
            vm.prank(who);
            game.subscribe(0, isTicket, 1, seat);
        }
    }
}

/// @title DegenesisDeployProtocol -- DeployProtocol on day index 1 (the Degenesis deploy day)
abstract contract DegenesisDeployProtocol is DeployProtocol {
    function _deployTimestamp() internal pure virtual override returns (uint256) {
        return DEPLOY_TS_DEGENESIS;
    }
}
