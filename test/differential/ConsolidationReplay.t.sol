// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {StorageCensusLongRunTest} from "../census/StorageCensusLongRun.t.sol";
import {Vm, VmSafe} from "forge-std/Vm.sol";
import {GameFunding} from "../helpers/GameFunding.sol";
import {GameSlots, GameSlotKeys} from "../helpers/GameSlots.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";
import {GameTimeLib} from "../../contracts/libraries/GameTimeLib.sol";

/// @dev Replays the census workload (the inherited long run) and drives focused daily, purchase, box,
///      craps and hot-entry scenarios. Every replayed call checks each Degenesis cohort split's allocation.
contract ConsolidationReplayTest is StorageCensusLongRunTest {
    function setUp() public override {
        super.setUp();
        vm.fee(0); // the mining reward formula is zero at basefee zero
    }

    function _ctx(string memory, bool, address from, address to, uint256 value, bytes memory data)
        internal override returns (bool ok, bytes memory ret)
    {
        vm.pauseGasMetering();
        ++censusSeq;
        vm.recordLogs();
        vm.startStateDiffRecording();
        vm.prank(from, from);
        vm.resumeGasMetering();
        (ok, ret) = to.call{value: value}(data);
        vm.pauseGasMetering();
        this.checkWrites();
        if (ok) ++censusTxs;
    }

    /// @dev A fresh frame bounds the access-record memory of a long replay.
    function checkWrites() external {
        require(msg.sender == address(this));
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        _reconcileCohortAllocation(accesses, vm.getRecordedLogs());
        for (uint256 i; i < accesses.length; ++i) {
            if (accesses[i].reverted) continue;
            for (uint256 j; j < accesses[i].storageAccesses.length; ++j) {
                Vm.StorageAccess memory s = accesses[i].storageAccesses[j];
                if (s.isWrite && !s.reverted && s.previousValue == 0 && s.newValue != 0) ++censusCreates;
            }
        }
    }

    /// @dev Each split adds a quarter of the cohort volume to the future pool and a quarter to the
    ///      yield accumulator.
    function _reconcileCohortAllocation(Vm.AccountAccess[] memory accesses, Vm.Log[] memory logs) private {
        uint256 quarters;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(game) && logs[i].topics.length == 2
                && logs[i].topics[0] == keccak256("DegenesisCohortSplit(uint8,uint256)")) {
                quarters += abi.decode(logs[i].data, (uint256)) / 4;
            }
        }
        if (quarters == 0) return;
        uint256 futureDelta;
        uint256 insuranceDelta;
        for (uint256 i; i < accesses.length; ++i) {
            Vm.AccountAccess memory a = accesses[i];
            if (a.kind != VmSafe.AccountAccessKind.DelegateCall || a.account != address(degenesisModule) || a.reverted) continue;
            for (uint256 j; j < a.storageAccesses.length; ++j) {
                Vm.StorageAccess memory v = a.storageAccesses[j];
                if (!v.isWrite || v.reverted || v.account != address(game)) continue;
                if (v.slot == bytes32(GameSlots.PRIZE_POOLS_PACKED))
                    futureDelta += (uint256(v.newValue) >> 128) - (uint256(v.previousValue) >> 128);
                if (v.slot == bytes32(GameSlots.YIELD_ACCUMULATOR))
                    insuranceDelta += uint256(v.newValue) - uint256(v.previousValue);
            }
        }
        assertEq(futureDelta, quarters, "split future allocation");
        assertEq(insuranceDelta, quarters, "split insurance allocation");
    }

    /// @dev A request receives the same word regardless of profile worker batching.
    ///      StorageCensus supplies the request ID; its caller's loop salt is excluded.
    function _cFulfill(uint256) internal override returns (bool) {
        return super._cFulfill(0xCE5505);
    }

    function _censusEnd() internal override {
        assertEq(censusMineReverts, 0, "replay must not hide a stalled miner");
        super._censusEnd();
    }

    function testFocusedDaily() public {
        vm.pauseGasMetering();
        _censusBegin("daily-focused");
        _playDeployDay();
        for (uint256 day = 1; day <= 7; ++day) _degenesisDay(day);
        uint24 end = GameTimeLib.MAIN_LAUNCH_DAY + 12;
        for (uint24 day = GameTimeLib.MAIN_LAUNCH_DAY; day < end; ++day) {
            _warpDay(day, 7200);
            _crank(1000 + day);
            if (game.currentLvl() < 2 && !game.jackpotPhase()) {
                uint256 target = game.prizePoolTargetView() + 1;
                uint256 nextPool = game.nextPrizePoolView();
                if (nextPool < target) {
                    // Seed a funded transition threshold for this bounded ticket fixture.
                    bytes32 slot = bytes32(GameSlots.PRIZE_POOLS_PACKED);
                    uint256 pools = uint256(vm.load(address(game), slot));
                    vm.store(address(game), slot, bytes32((pools & ~uint256(type(uint128).max)) | target));
                    vm.deal(address(game), address(game).balance + target - nextPool);
                }
            }
            _buy("daily-ticket-purchase", cast[day % cast.length], 40_000, 0,
                MintPaymentKind.DirectEth, game.mintPrice() * 100);
            _crank(2000 + day);
        }
        assertGt(game.currentLvl(), 1, "daily scenario crosses purchase and jackpot phases");
        // No purchases from here on. The daily skim into the next pool can still fill one more
        // level just before its 30-day timeout, so allow for several timeouts in a row.
        for (uint24 day = end; day < end + 150 && !game.gameOver(); ++day) {
            _warpDay(day, 7200);
            _crank(9000 + day);
        }
        assertTrue(game.gameOver(), "responsive VRF reaches terminal settlement");
        _censusEnd();
    }

    function testFocusedPurchases() public {
        vm.pauseGasMetering();
        _censusBegin("focused");
        _success("lazy-pass", cast[5], address(game), 0.24 ether,
            abi.encodeCall(game.purchaseLazyPass, (uint32(0), bytes32(0))));
        _success("deity-pass", cast[6], address(game), 24 ether,
            abi.encodeCall(game.purchaseDeityPass, (uint32(0), uint8(7), bytes32(0))));
        _crank(1);
        _buy("first-registration", cast[0], 400, 0, MintPaymentKind.DirectEth, game.mintPrice());
        uint32 id = game.walletIdOf_g3120(cast[0]);
        // A live production subscription makes both quest-to-Game hooks mutate real state.
        uint256 seat = _grantSeat(cast[0]);
        _success("subscribe-for-hooks", cast[0], address(game), 1 ether,
            abi.encodeCall(game.subscribe, (id, true, uint8(1), seat)));
        // Seed only the awarded boost; its consumption and all purchase effects are production code.
        bytes32 boon = keccak256(abi.encode(id, GameSlots.BOON_PACKED));
        uint256 tierShift = PURCHASE_TIER_SHIFT;
        vm.store(address(game), boon, bytes32(uint256(vm.load(address(game), boon)) | (uint256(3) << tierShift)));
        _buy("boost-boon", cast[0], 400, 0, MintPaymentKind.DirectEth, game.mintPrice());
        _buy("box-score", cast[1], 400, BoxOrderLib.boCustom(0.1 ether), MintPaymentKind.DirectEth, game.mintPrice() + 0.1 ether);
        GameFunding.credit(id, 1 ether);
        _buy("claimable", cast[0], 400, 0, MintPaymentKind.Claimable, 0);
        _success("ordinary-whale", cast[2], address(game), 2.4 ether,
            abi.encodeCall(game.purchaseWhalePass, (uint32(0), uint256(1), bytes32(0))));
        GameFunding.credit(1, 3 ether);
        _buy("ordinary-vault-ticket", address(vault), 400, 0, MintPaymentKind.Claimable, 0);
        _success("ordinary-vault-whale", address(vault), address(game), 0,
            abi.encodeCall(game.purchaseWhalePass, (uint32(0), uint256(1), bytes32(0))));
        _ctx("purchase-revert", false, cast[2], address(game), 0, abi.encodeCall(game.purchaseOrderFor, (uint32(0), 400, 0, bytes32(0), MintPaymentKind.DirectEth, false)));
        // Affiliate is the actual caller of both registration hooks. The address-derived
        // referrer code allocates cast[4]'s permanent identity while cast[3] registers itself.
        _success("affiliate-registration-hooks", cast[3], address(affiliate), 0,
            abi.encodeCall(affiliate.referPlayer, (bytes32(uint256(uint160(cast[4]))))));
        _success("quest-secondary-hook", address(game), address(quests), 0,
            abi.encodeCall(quests.awardQuestStreakBonus, (id, uint16(1), uint24(1))));
        // FoilPack -> Mint.purchaseWith buys the ticket leg; Quests -> Game raises the
        // subscriber's floor. Both execute through their production callers.
        _success("foil-ticket-and-floor-hook", cast[0], address(game), game.mintPrice() * 11,
            abi.encodeCall(game.purchaseOrderFor, (id, uint256(400), uint256(0), bytes32(0), MintPaymentKind.DirectEth, true)));
        // Only lender-acquired accounts are swept: the owner's sweep of its ordinary account reverts.
        uint32[] memory own = new uint32[](1); own[0] = id;
        (bool swept,) = _ctx("sweep-ordinary-revert", false, cast[0], address(game), 0, abi.encodeCall(game.sweepAccounts, (own)));
        assertFalse(swept);
        _success("withdraw-afking", cast[0], address(game), 0,
            abi.encodeCall(game.withdrawAfkingFunding, (id, uint256(0.1 ether))));
        (bool denied,) = _ctx("unauthorized-hook", false, cast[2], address(game), 0, abi.encodeCall(game.registerWallet_g9539, (cast[2], true)));
        assertFalse(denied);
        bytes memory runtime = address(game).code;
        ConsolidationSeed seed = new ConsolidationSeed();
        vm.etch(address(game), address(seed).code);
        ConsolidationSeed(address(game)).collateral(id);
        ConsolidationSeed(address(game)).redemptionWindow();
        vm.etch(address(game), runtime);
        vm.prank(address(game)); coin.mintForGame_g152734(cast[0], 100_000);
        _success("redeem-flip", cast[0], address(game), 0,
            abi.encodeCall(game.redeemFlip, (id, uint256(400))));
        GameFunding.credit(2, 100 ether);
        _success("borrow", cast[0], address(game), 0, abi.encodeCall(game.borrow, (id, uint24(2), type(uint256).max, uint256(0))));
        uint256 owed = lens.loanOf(address(game), id).owed;
        assertGt(owed, 0);
        _success("repay", cast[0], address(game), owed, abi.encodeCall(game.clearDebtNow, (id)));
        // Restricted Vault budget is backed by the same Game pool and ETH.
        vm.store(address(game), bytes32(GameSlots.DEGENESIS_VAULT_BUDGET), bytes32(uint256(1 ether)));
        GameFunding.addPool(1 ether);
        vm.deal(address(game), address(game).balance + 1 ether);
        bytes32 vaultWord = vm.load(address(game), GameSlotKeys.balances(1));
        _success("degenesis-vault-spend", address(vault), address(game), 0, abi.encodeCall(game.spendDegenesis, (0, false, uint256(400), uint256(0), uint256(0.1 ether))));
        assertEq(vm.load(address(game), GameSlotKeys.balances(1)), vaultWord);
        assertEq(uint128(uint256(vm.load(address(game), bytes32(GameSlots.DEGENESIS_VAULT_BUDGET)))), 1 ether - game.mintPrice());
        _warpDay(2, 5 minutes);
        _crank(101);
        _success("degenesis-buy", cast[1], address(game), 0.01 ether, abi.encodeCall(game.purchaseDegenesisBox, (uint32(0), uint256(0.01 ether))));
    }

    function testFocusedBoxes() public {
        vm.pauseGasMetering();
        _censusBegin("box-focused");
        _playDeployDay();
        for (uint256 day = 1; day <= 7; ++day) _degenesisDay(day);
        _seedFloats();
        for (uint24 day = GameTimeLib.MAIN_LAUNCH_DAY; day < GameTimeLib.MAIN_LAUNCH_DAY + 6; ++day) {
            _playDay(day);
        }
        _censusEnd();
    }

    function testFocusedCraps() public {
        vm.pauseGasMetering();
        _censusBegin("craps-focused");
        _playDeployDay();
        for (uint256 cohort = 1; cohort <= 7; ++cohort) _degenesisDay(cohort);
        _seedFloats();
        for (uint24 day = GameTimeLib.MAIN_LAUNCH_DAY; day < GameTimeLib.MAIN_LAUNCH_DAY + 8; ++day) {
            _playDay(day);
        }
        _censusEnd();
    }

    function testFocusedHotEntries() public {
        vm.pauseGasMetering();
        _censusBegin("hot-entries");
        _crank(1);
        _buy("hot-register", cast[0], 400, 0, MintPaymentKind.DirectEth, game.mintPrice());
        _buy("hot-funder", cast[1], 400, 0, MintPaymentKind.DirectEth, game.mintPrice());
        _success("hot-deity", cast[2], address(game), 24 ether,
            abi.encodeCall(game.purchaseDeityPass, (uint32(0), uint8(1), bytes32(0))));
        uint32 id = game.walletIdOf_g3120(cast[0]);
        uint32 issuer = game.walletIdOf_g3120(cast[2]);
        _warpDay(20, 5 minutes);
        // This synthetic hot-entry day represents recent completed sessions, not a
        // nineteen-day hard stall from the deployment day.
        _seedLogicalFixtureDay(20);
        bytes memory runtime = address(game).code;
        vm.etch(address(game), type(ConsolidationSeed).runtimeCode);
        ConsolidationSeed(address(game)).hotEntries(id);
        vm.etch(address(game), runtime);
        vm.deal(address(game), address(game).balance + 1 ether);
        GameFunding.credit(id, 0.5 ether);
        _success("hot-cashout-curse", cast[0], address(game), 0,
            abi.encodeWithSignature("claimWinnings(uint32,uint256)", id, uint256(0.1 ether)));
        address[3] memory consumers = [address(coinflip), address(coin), address(wwxrp)];
        for (uint256 i; i < consumers.length; ++i) {
            (bool ok, bytes memory result) = _ctx(string.concat("hot-consume-", vm.toString(i)), false,
                consumers[i], address(game), 0, abi.encodeCall(game.consumeCoinflipBoon_g2902, (id)));
            assertTrue(ok); assertGt(abi.decode(result, (uint16)), 0);
        }
        (bool consumed, bytes memory boost) = _ctx("hot-decimator-boon", false, address(coin), address(game), 0,
            abi.encodeCall(game.consumeDecimatorBoon, (id)));
        assertTrue(consumed); assertEq(abi.decode(boost, (uint16)), 5000);
        (bool denied,) = _ctx("hot-unauthorized-boon", false, cast[1], address(game), 0,
            abi.encodeCall(game.consumeCoinflipBoon_g2902, (id)));
        assertFalse(denied);
        vm.prank(address(game)); coin.mintForGame_g152734(cast[0], 1000);
        _success("hot-eth-bet", cast[0], address(game), 0.01 ether,
            abi.encodeCall(game.betDegenerette, (id, uint8(0), uint128(0.01 ether), uint8(1), uint8(1))));
        _success("hot-flip-bet", cast[0], address(game), 0,
            abi.encodeCall(game.betDegenerette, (id, uint8(1), uint128(100), uint8(1), uint8(2))));
        _success("hot-gift-bet", cast[1], address(game), 0.01 ether,
            abi.encodeCall(game.betDegenerette, (id, uint8(0), uint128(0.01 ether), uint8(1), uint8(3))));
        for (uint8 slot; slot < 2; ++slot) _success("hot-deity-gift", cast[2], address(game), 0,
            abi.encodeCall(game.giveBoon, (issuer, id, slot)));
        _success("hot-activity-cache", cast[1], address(game), 0,
            abi.encodeCall(game.playerActivityScoreCachedById_g975, (id)));
        uint32[8] memory slots;
        _success("hot-bingo", cast[1], address(game), 0,
            abi.encodeCall(game.claimBingo, (id, uint24(10), uint8(0), slots)));
        (bool duplicate,) = _ctx("hot-bingo-duplicate", false, cast[1], address(game), 0,
            abi.encodeCall(game.claimBingo, (id, uint24(10), uint8(0), slots)));
        assertFalse(duplicate);
        _success("hot-affiliate-bases", address(affiliate), address(game), 0,
            abi.encodeCall(game.drainAffiliateBases, (uint256(id), uint256(0))));
        (bool unauthorized,) = _ctx("hot-unauthorized-bases", false, cast[1], address(game), 0,
            abi.encodeCall(game.drainAffiliateBases, (uint256(id), uint256(0))));
        assertFalse(unauthorized);
        _censusEnd();
    }

    function _success(string memory label, address from, address to, uint256 value, bytes memory data) private {
        (bool ok,) = _ctx(label, false, from, to, value, data);
        require(ok, label);
    }

    uint256 private constant PURCHASE_TIER_SHIFT = 160;
    function _buy(string memory label, address buyer, uint256 quantity, uint256 box, MintPaymentKind kind, uint256 value) private {
        (bool ok,) = _ctx(label, false, buyer, address(game), value, abi.encodeCall(game.purchaseOrderFor, (uint32(0), quantity, box, bytes32(0), kind, false)));
        require(ok, label);
    }
}

contract ConsolidationSeed is DegenerusGameStorage {
    function hotEntries(uint32 id) external {
        level = 10;
        uint24 day = _wallDay();
        dailyIdx = day;
        purchaseStartDay = day;
        _recordDailyRng(day - 1, 0xCAFE);
        _setTicketBufferLevel(10);
        for (uint8 color; color < 8; ++color) _bucketAppendRun(_traitBufferBase(10), color << 3, id, 1, 10);
        boonPacked[id].slot0 = BP_SLOT0_RETAINED | uint256(day) << BP_COINFLIP_DAY_SHIFT
            | uint256(3) << BP_COINFLIP_TIER_SHIFT | uint256(3) << BP_DECIMATOR_TIER_SHIFT;
        uint256 lane = (uint256(day) & BP_LANE_DAY_MASK) << BP_LANE_DAY_SHIFT | 3;
        boonPacked[id].slot1 = BP_SLOT1_RETAINED | lane | lane << BP_WWXRP_LANE_SHIFT
            | lane << _degeneretteLaneShift(0) | lane << _degeneretteLaneShift(1);
    }

    function redemptionWindow() external { _setTicketRedemptionOpen(true); }
    function collateral(uint32 id) external { _queueEntries(id, _activeTicketLevel() + 6, 400, false); }
}
