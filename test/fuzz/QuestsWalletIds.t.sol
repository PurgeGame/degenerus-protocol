// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {QaSlots} from "../helpers/QaSlots.sol";

import {QaTrace} from "../helpers/QaTrace.sol";
import {Vm, VmSafe} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {PlayerQuestView, QuestInfo} from "../../contracts/interfaces/IDegenerusQuests.sol";
import {PriceLookupLib} from "../../contracts/libraries/PriceLookupLib.sol";
import {BitPackingLib} from "../../contracts/libraries/BitPackingLib.sol";
import {GameTimeLib} from "../../contracts/libraries/GameTimeLib.sol";
import {GameSlots, GameSlotKeys} from "../helpers/GameSlots.sol";

/// @notice DegenerusQuests by wallet ID: every handler keys by the ID its caller holds, the
///         level-quest completion check resolves the address once through the wallet table, and
///         every handler is revert-free for its authorized caller whatever the ID.
contract QuestsWalletIdsTest is DeployProtocol {
    // DegenerusQuests roots (scripts/layout/golden/DegenerusQuests.json).
    uint256 private constant ACTIVE_ROOT = QaSlots.ACTIVE;
    uint256 private constant STATE_ROOT = QaSlots.STATE;
    uint256 private constant LEVEL_ROOT = QaSlots.LEVEL;
    // PlayerQuestState byte offsets.
    uint256 private constant OFF_LAST_COMPLETED = 0;
    uint256 private constant OFF_LAST_ACTIVE = 3;
    uint256 private constant OFF_LAST_SYNC = 6;
    uint256 private constant OFF_STREAK = 9;
    uint256 private constant OFF_AFKING_SINCE = 26;
    uint256 private constant OFF_SHIELD = 25;

    uint8 private constant QT_MINT_ETH = 1;
    uint8 private constant QT_FLIP = 2;
    uint8 private constant QT_AFFILIATE = 3;
    uint8 private constant QT_FOIL = 4;
    uint8 private constant QT_DECIMATOR = 5;
    uint8 private constant QT_LOOTBOX = 6;
    uint8 private constant QT_DEG_ETH = 7;
    uint8 private constant QT_DEG_FLIP = 8;
    uint8 private constant QT_MINT_FLIP = 9;
    uint8 private constant QT_CRAPS_JOIN = 10;

    bytes32 private constant ROLL_TAG = keccak256("affiliate-payout-roll-v1");
    bytes32 private constant E_PROGRESS = keccak256("QuestProgressUpdated(uint32,uint24,uint8,uint8,uint128,uint256)");
    bytes32 private constant E_COMPLETED = keccak256("QuestCompleted(uint32,uint24,uint8,uint8,uint32,uint256)");
    bytes32 private constant E_SHIELD_USED = keccak256("QuestStreakShieldUsed(uint32,uint16,uint16,uint24)");
    bytes32 private constant E_SHIELD_GRANTED = keccak256("QuestStreakShieldGranted(uint32,uint16,uint8)");
    bytes32 private constant E_BONUS = keccak256("QuestStreakBonusAwarded(uint32,uint16,uint24,uint24)");
    bytes32 private constant E_RESET = keccak256("QuestStreakReset(uint32,uint24,uint24)");
    bytes32 private constant E_LEVEL = keccak256("LevelQuestCompleted(uint32,uint24,uint8,uint256)");
    bytes32 private constant E_GROWTH = keccak256("GrowthBetQuestCompleted(uint32,uint24,uint256)");

    uint256 private price;

    function setUp() public {
        vm.startMappingRecording();
        _deployProtocol();
        (,,,, price) = game.purchaseInfo_g1027();
    }

    // =====================================================================
    // Helpers
    // =====================================================================

    function _stateSlot(uint32 id) private pure returns (bytes32) {
        return keccak256(abi.encode(uint256(id), STATE_ROOT));
    }

    function _levelSlot(uint32 id) private pure returns (bytes32) {
        return keccak256(abi.encode(uint256(id), LEVEL_ROOT));
    }

    function _qs(uint32 id) private view returns (uint256) {
        return uint256(vm.load(address(quests), _stateSlot(id)));
    }

    function _lq(uint32 id) private view returns (uint256) {
        return uint256(vm.load(address(quests), _levelSlot(id)));
    }

    function _field(uint32 id, uint256 offset, uint256 width) private view returns (uint256) {
        return (_qs(id) >> (offset * 8)) & ((uint256(1) << width) - 1);
    }

    function _active() private view returns (uint256) {
        return uint256(vm.load(address(quests), bytes32(ACTIVE_ROOT)));
    }

    function _questDay() private view returns (uint24) {
        return uint24(_active());
    }

    /// @dev Switch the level quest type and bump its version, as a roll does.
    function _setLevelQuest(uint8 qt) private {
        uint256 w = _active();
        uint256 version = uint24(w >> 136) + 1;
        w = (w & ~(uint256(0xffffffff) << 128)) | (uint256(qt) << 128) | ((version & 0xffffff) << 136);
        vm.store(address(quests), bytes32(ACTIVE_ROOT), bytes32(w));
    }

    /// @dev Publish `day` with slot 0 MINT_ETH and slot 1 `slot1Type`, and advance the logical day (Game header and Coinflip mirror).
    function _setDaily(uint24 day, uint8 slot1Type) private {
        uint256 w = _active();
        uint256 rec0 = uint256(day) | (uint256(QT_MINT_ETH) << 24);
        uint256 rec1 = uint256(day) | (uint256(slot1Type) << 24);
        w = (w & ~uint256(type(uint128).max)) | rec0 | (rec1 << 64);
        vm.store(address(quests), bytes32(ACTIVE_ROOT), bytes32(w));
        _setRequestedFixtureDay(day);
    }

    /// @dev A mint word passing the level-quest gates at the current level (400 units at
    ///      level + 1), with `streak` and optionally the deity bit; the ID bits are kept.
    function _eligible(address key, bool deity, uint24 streak) private {
        bytes32 slot = GameSlotKeys.mintPacked(key);
        uint256 w;
        w |= (uint256(game.currentLvl() + 1) << BitPackingLib.LEVEL_UNITS_LEVEL_SHIFT)
            | (uint256(400) << BitPackingLib.LEVEL_UNITS_SHIFT)
            | (uint256(streak) << BitPackingLib.LEVEL_STREAK_SHIFT)
            | (uint256(game.currentLvl() + 1) << BitPackingLib.MINT_STREAK_LAST_COMPLETED_SHIFT);
        if (deity) w |= uint256(1) << BitPackingLib.HAS_DEITY_PASS_SHIFT;
        vm.store(address(game), slot, bytes32(w));
    }

    function _nextId() private view returns (uint32) {
        return uint32(uint256(vm.load(address(game), bytes32(GameSlots.WALLETS))));
    }

    /// @dev Call Quests as `caller`, bubbling any revert.
    function _as(address caller, bytes memory data) private returns (bytes memory ret) {
        vm.prank(caller);
        bool ok;
        (ok, ret) = address(quests).call(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 32), mload(ret))
            }
        }
    }

    function _primary(uint32 id) private {
        _as(address(game), abi.encodeCall(quests.handlePurchase_g23478, (_fixtureGameDay(), id, price, 0, 0, price, price)));
    }

    function _buy(address buyer) private returns (uint32) {
        vm.deal(buyer, buyer.balance + price);
        vm.prank(buyer);
        game.purchaseOrderFor{value: price}(0, 400, 0, bytes32(0), MintPaymentKind.DirectEth, false);
        return game.walletIdOf_g3120(buyer);
    }

    function _canonicalSenderFor(address buyer, bytes32 code, uint8 cls) private returns (uint32 id) {
        id = game.walletIdOf_g3120(buyer);
        if (id == 0) id = _giveWalletId(buyer);
        for (;;) {
            // The affiliate roll keys the wall day.
            uint24 day = GameTimeLib.currentDayIndex();
            uint256 r = uint256(keccak256(abi.encodePacked(ROLL_TAG, day, id, code))) % 20;
            if ((r < 15 ? 0 : (r < 19 ? 1 : 2)) == cls) return id;
            vm.warp(vm.getBlockTimestamp() + 1 days);
        }
    }

    function _senderFor(bytes32 code, uint8 cls, uint32 from) private view returns (uint32 id) {
        for (id = from; ; ++id) {
            uint24 day = GameTimeLib.currentDayIndex();
            uint256 r = uint256(keccak256(abi.encodePacked(ROLL_TAG, day, id, code))) % 20;
            if ((r < 15 ? 0 : (r < 19 ? 1 : 2)) == cls) return id;
        }
    }

    function _match(Vm.AccountAccess memory a, address from, address to, bytes4 sel) private pure returns (bool) {
        if (a.reverted) return false;
        if (a.kind != VmSafe.AccountAccessKind.Call && a.kind != VmSafe.AccountAccessKind.StaticCall) return false;
        if (a.account != to || a.accessor != from) return false;
        return a.data.length >= 4 && bytes4(a.data) == sel;
    }

    function _args(bytes memory data) private pure returns (bytes memory out) {
        out = new bytes(data.length - 4);
        for (uint256 i; i < out.length; ++i) out[i] = data[i + 4];
    }

    function _calls(Vm.AccountAccess[] memory acc, address from, address to, bytes4 sel)
        private
        pure
        returns (bytes[] memory found)
    {
        uint256 n;
        for (uint256 i; i < acc.length; ++i) if (_match(acc[i], from, to, sel)) ++n;
        found = new bytes[](n);
        n = 0;
        for (uint256 i; i < acc.length; ++i) if (_match(acc[i], from, to, sel)) found[n++] = _args(acc[i].data);
    }

    function _firstIndex(Vm.AccountAccess[] memory acc, address from, address to, bytes4 sel)
        private
        pure
        returns (uint256)
    {
        for (uint256 i; i < acc.length; ++i) if (_match(acc[i], from, to, sel)) return i;
        return type(uint256).max;
    }

    /// @dev Every Quests write landed in wallet `id`'s two ID-keyed records.
    function _assertWritesUnder(bytes32[] memory writes, uint32 id) private view {
        bool seen;
        for (uint256 i; i < writes.length; ++i) {
            (bool questWrite, uint32 key) = QaTrace.questKey(address(quests),writes[i]);
            if (!questWrite) continue; // Coinflip and Affiliate share this execution account.
            seen = true;
            assertEq(key,id,"quest write outside the wallet's records");
            assertTrue(writes[i] == _stateSlot(id) || writes[i] == _levelSlot(id));
        }
        assertTrue(seen,"the handler wrote quest state");
    }

    /// @dev The first argument of the only matching call.
    function _onlyId(Vm.AccountAccess[] memory acc, address from, bytes4 sel) private view returns (uint32 id) {
        if (from == address(quests)) {
            assertEq(_calls(acc, from, address(quests), sel).length,0,"internal handler has no self call");
            return QaTrace.questId(acc,address(quests));
        }
        bytes[] memory c = _calls(acc, from, address(quests), sel);
        assertEq(c.length, 1, "one handler call");
        // The purchase handler leads with the Game day; every other handler leads with the ID.
        uint256 offset = sel == quests.handlePurchase_g23478.selector ? 32 : 0;
        bytes memory args = c[0];
        assembly ("memory-safe") { id := mload(add(add(args, 32), offset)) }
    }

    /// @dev Quests credited `amount` to `id`, and every Quests credit in the window went to `id`.
    function _assertQuestCredit(Vm.AccountAccess[] memory acc, uint32 id, uint256 amount) private view {
        bytes[] memory c = QaTrace.credits(acc,address(coinflip));
        bool found;
        for (uint256 i; i < c.length; ++i) {
            (uint32 cid, uint256 amt) = abi.decode(c[i], (uint32, uint256));
            assertEq(cid, id, "credit by ID");
            if (amt == amount) found = true;
        }
        assertTrue(found, "expected credit");
    }

    function _bytes32Of(bytes memory b) private pure returns (bytes32 v) {
        assembly ("memory-safe") {
            v := mload(add(b, 32))
        }
    }

    // =====================================================================
    // 18. Handlers by ID from every caller
    // =====================================================================

    function test_HandleFlipFromSelfDepositKeysDepositorId() public {
        address p = makeAddr("flipSelf");
        vm.prank(address(game));
        coin.mintForGame_g152734(p, 10_000);
        vm.record();
        vm.startStateDiffRecording();
        vm.prank(p);
        coinflip.playCoinflip(0, 1_000);
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        (, bytes32[] memory writes) = vm.accesses(address(quests));
        uint32 id = game.walletIdOf_g3120(p);
        assertGt(id, 0, "the deposit registers the depositor");
        assertEq(_onlyId(acc, address(coinflip), quests.handleFlip_g217.selector), id);
        _assertWritesUnder(writes, id);
        assertEq(uint256(vm.load(address(quests), keccak256(abi.encode(p, STATE_ROOT)))), 0, "nothing keyed by address");
    }

    function test_HandleFlipFromGiftDepositKeysFunderId() public {
        address r = makeAddr("giftRecipient");
        address g = makeAddr("giftFunder");
        uint32 rid = _giveWalletId(r);
        vm.prank(address(game));
        coin.mintForGame_g152734(g, 10_000);
        vm.record();
        vm.startStateDiffRecording();
        vm.prank(g);
        coinflip.playCoinflip(rid, 1_000);
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        (, bytes32[] memory writes) = vm.accesses(address(quests));
        uint32 gid = game.walletIdOf_g3120(g);
        assertGt(gid, 0, "the paying funder registers");
        assertEq(_onlyId(acc, address(coinflip), quests.handleFlip_g217.selector), gid, "quest goes to the funder");
        _assertWritesUnder(writes, gid);
        assertEq(_qs(rid), 0, "the recipient's quest state is untouched");
    }

    function test_HandleDecimatorFromFlipBurnKeysRegisteredId() public {
        address p = makeAddr("decBurner");
        vm.prank(address(game));
        coin.mintForGame_g152734(p, 10_000);
        vm.mockCall(address(game), abi.encodeWithSelector(game.decimatorActive.selector), abi.encode(true));
        vm.mockCall(address(game), abi.encodeWithSelector(game.recordDecBurn_g1271.selector), abi.encode(uint64(1)));
        _setLevelQuest(QT_DECIMATOR);
        vm.record();
        vm.startStateDiffRecording();
        vm.prank(p);
        coin.decimatorBurn(0, 2_000, 0);
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        (, bytes32[] memory writes) = vm.accesses(address(quests));
        uint32 id = game.walletIdOf_g3120(p);
        assertGt(id, 0, "the burn registers the burner");
        assertEq(_onlyId(acc, address(coin), quests.handleDecimator.selector), id);
        assertLt(
            _firstIndex(acc, address(coin), address(game), game.registerWallet_g9539.selector),
            _firstIndex(acc, address(coin), address(quests), quests.handleDecimator.selector),
            "registration precedes the quest"
        );
        _assertWritesUnder(writes, id);
    }

    function test_HandleDecimatorFromSdgnrsAutoBurnUsesProtocolId() public {
        vm.mockCall(
            address(coinflip),
            abi.encodeWithSelector(coinflip.previewFlipBacking.selector, ContractAddresses.SDGNRS),
            abi.encode(uint256(5_000))
        );
        vm.mockCall(address(coinflip), abi.encodeWithSelector(coinflip.consumeFlipBacking.selector), abi.encode(uint256(5_000)));
        vm.mockCall(address(game), abi.encodeWithSelector(game.recordDecBurn_g1271.selector), abi.encode(uint64(1)));
        // sDGNRS's daily state already synced at deploy; the level-quest leg writes its record.
        _setLevelQuest(QT_DECIMATOR);
        vm.record();
        vm.startStateDiffRecording();
        vm.prank(address(game));
        uint256 spent = coin.autoDecimatorBurn(1, 5_000);
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        (, bytes32[] memory writes) = vm.accesses(address(quests));
        assertEq(spent, 5_000);
        assertEq(_onlyId(acc, address(coin), quests.handleDecimator.selector), 2, "sDGNRS burns as ID 2");
        _assertWritesUnder(writes, 2);
    }

    function test_HandleFoilPurchaseFromFoilBuyKeysBuyerId() public {
        address b = makeAddr("foilBuyer");
        vm.deal(b, 10 ether);
        vm.record();
        vm.startStateDiffRecording();
        vm.prank(b);
        game.purchaseOrderFor{value: 1 ether}(0, 0, 0, bytes32(0), MintPaymentKind.DirectEth, true);
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        (, bytes32[] memory writes) = vm.accesses(address(quests));
        uint32 id = game.walletIdOf_g3120(b);
        assertGt(id, 0);
        assertEq(_onlyId(acc, address(game), quests.handleFoilPurchase.selector), id);
        _assertWritesUnder(writes, id);
    }

    function test_HandleAffiliateFromAffiliateKeysOwnerAndUplineIds() public {
        address up = makeAddr("qaUp");
        address o = makeAddr("qaOwner");
        address b = makeAddr("qaBuyer");
        uint32 upid = _giveWalletId(up);
        vm.prank(address(game));
        affiliate.payAffiliate(0, bytes32(0), upid, 1, true, 0); // locks the upline to VAULT
        vm.prank(o);
        affiliate.referPlayer(bytes32(uint256(uint160(up))));
        vm.prank(o);
        affiliate.createAffiliateCode(bytes32("QACODE"), 0);
        vm.prank(b);
        affiliate.referPlayer(bytes32("QACODE"));
        uint32[2] memory expected = [game.walletIdOf_g3120(o), upid];
        for (uint8 cls; cls < 2; ++cls) {
            uint32 sid = _canonicalSenderFor(b, bytes32("QACODE"), cls);
            vm.record();
            vm.startStateDiffRecording();
            vm.prank(address(game));
            affiliate.payAffiliate(4000, bytes32(0), sid, 1, true, 0);
            Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
            (, bytes32[] memory writes) = vm.accesses(address(quests));
            assertEq(_onlyId(acc, address(affiliate), quests.handleAffiliate_g2566281.selector), expected[cls]);
            _assertWritesUnder(writes, expected[cls]);
        }
    }

    function test_HandleDegeneretteFromBetKeysFunderId() public {
        address p = makeAddr("degSelf");
        vm.deal(p, 1 ether);
        vm.record();
        vm.startStateDiffRecording();
        vm.prank(p);
        game.betDegenerette{value: 0.01 ether}(0, 0, 0.01 ether, 1, 9);
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        (, bytes32[] memory writes) = vm.accesses(address(quests));
        uint32 pid = game.walletIdOf_g3120(p);
        assertGt(pid, 0);
        assertEq(_onlyId(acc, address(game), quests.handleDegenerette_g3.selector), pid);
        _assertWritesUnder(writes, pid);

        address r = makeAddr("degRecipient");
        address g = makeAddr("degFunder");
        uint32 rid = _giveWalletId(r);
        vm.deal(g, 1 ether);
        vm.record();
        vm.startStateDiffRecording();
        vm.prank(g);
        game.betDegenerette{value: 0.01 ether}(rid, 0, 0.01 ether, 1, 9);
        acc = vm.stopAndReturnStateDiff();
        (, writes) = vm.accesses(address(quests));
        uint32 gid = game.walletIdOf_g3120(g);
        assertGt(gid, 0, "the paying funder registers");
        assertEq(_onlyId(acc, address(game), quests.handleDegenerette_g3.selector), gid, "quest goes to the funder");
        _assertWritesUnder(writes, gid);
        assertEq(_qs(rid), 0, "the bet owner's quest state is untouched");
    }

    function test_HandlePurchaseFromPurchaseKeysBuyerId() public {
        address b = makeAddr("buyQuest");
        vm.record();
        vm.startStateDiffRecording();
        uint32 id = _buy(b);
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        (, bytes32[] memory writes) = vm.accesses(address(quests));
        assertEq(_onlyId(acc, address(game), quests.handlePurchase_g23478.selector), id);
        _assertWritesUnder(writes, id);
        (,,, bool[2] memory done) = quests.playerQuestStates(id);
        assertTrue(done[0], "primary completed under the buyer's ID");
    }

    function test_StreakBonusAndShieldKeyById() public {
        uint32 id = 5_000_001;
        vm.record();
        _as(address(game), abi.encodeCall(quests.awardQuestStreakBonus, (id, 3, 1)));
        _as(address(game), abi.encodeCall(quests.awardQuestStreakShield, (id, 2)));
        (, bytes32[] memory writes) = vm.accesses(address(quests));
        _assertWritesUnder(writes, id);
        assertEq(_field(id, OFF_STREAK, 16), 3);
        assertEq(_field(id, OFF_SHIELD, 8), 2);
        (uint8 shields,) = quests.shieldsOf(id);
        assertEq(shields, 2);
    }

    function test_RecordCrapsActionFromFlipCrapsBurnKeysId() public {
        address p = makeAddr("crapsBuyer");
        uint32 id = _giveWalletId(p);
        vm.prank(address(game));
        coin.mintForGame_g152734(p, 10_000);
        vm.record();
        vm.startStateDiffRecording();
        vm.prank(ContractAddresses.CRAPS);
        coin.burnCoinForCraps_g292454(p, id, (uint256(100) << 8) | 0x1 | 0x4);
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        (, bytes32[] memory writes) = vm.accesses(address(quests));
        bytes[] memory c = _calls(acc, address(coin), address(quests), quests.recordCrapsAction_g14623.selector);
        assertEq(c.length, 1);
        (uint32 cid, uint8 flags) = abi.decode(c[0], (uint32, uint8));
        assertEq(cid, id);
        assertEq(flags, 0x5);
        _assertWritesUnder(writes, id);
        assertEq(_field(id, OFF_STREAK, 16), 1, "whole-day streak credit by ID");
    }

    function test_BeginAndFinalizeAfkingFromSubscriptionKeySubId() public {
        address p = makeAddr("afkSub");
        uint32 id = _giveWalletId(p); // funding is credited by wallet ID
        uint256 seat = _grantSeat(p);
        vm.deal(address(this), 50 ether);
        game.depositAfkingFunding{value: 50 ether}(id);
        vm.record();
        vm.startStateDiffRecording();
        vm.prank(p);
        game.subscribe(0, false, 1, seat);
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        (, bytes32[] memory writes) = vm.accesses(address(quests));
        assertEq(_onlyId(acc, address(game), quests.beginAfking.selector), id);
        _assertWritesUnder(writes, id);
        assertGt(_field(id, OFF_AFKING_SINCE, 24), 0, "afking run under the sub ID");

        vm.startStateDiffRecording();
        vm.prank(p);
        game.subscribe(0, false, 0, 0);
        acc = vm.stopAndReturnStateDiff();
        assertEq(_onlyId(acc, address(game), quests.finalizeAfking.selector), id);
        assertEq(_field(id, OFF_AFKING_SINCE, 24), 0, "finalized under the sub ID");
    }

    // =====================================================================
    // 19. Level-quest completion resolves the address once
    // =====================================================================

    function test_LevelQuestCompletionResolvesKeyOnce() public {
        address o = makeAddr("lqOwner");
        uint32 id = _giveWalletId(o);
        _eligible(o, false, 5);
        _setLevelQuest(QT_AFFILIATE);
        vm.recordLogs();
        vm.startStateDiffRecording();
        _as(address(affiliate), abi.encodeCall(quests.handleAffiliate_g2566281, (id, 6_000, _fixtureGameDay())));
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes[] memory ext = _calls(acc, address(quests), address(game), game.extsload_g2807007.selector);
        assertEq(ext.length, 0, "ID history needs no wallet-table read");
        bytes[] memory mp = _calls(acc, address(quests), address(game), game.mintPackedOfId_g5372.selector);
        assertEq(mp.length, 1, "one mint-word read");
        assertEq(abi.decode(mp[0], (uint32)), id);
        assertEq(_calls(acc, address(quests), address(game), game.hasDeityPass.selector).length, 0, "no hasDeityPass");
        _assertQuestCredit(acc, id, 800);
        assertEq((_lq(id) >> 152) & 1, 1, "completed");
        assertEq(_countTopic(logs, E_LEVEL, id), 1, "LevelQuestCompleted by ID");
    }

    function test_LevelQuestCompletionForProtocolIdsReadsNoTable() public {
        _setLevelQuest(QT_AFFILIATE);
        address[2] memory keys = [ContractAddresses.VAULT, ContractAddresses.SDGNRS];
        for (uint32 id = 1; id <= 2; ++id) {
            vm.startStateDiffRecording();
            _as(address(affiliate), abi.encodeCall(quests.handleAffiliate_g2566281, (id, 6_000, _fixtureGameDay())));
            Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
            assertEq(_calls(acc, address(quests), address(game), game.extsload_g2807007.selector).length, 0, "no extsload");
            bytes[] memory mp = _calls(acc, address(quests), address(game), game.mintPackedOfId_g5372.selector);
            assertEq(mp.length, 1);
            assertEq(abi.decode(mp[0], (uint32)), id, "protocol account ID");
        }
    }

    function test_IneligibleCompletionCheckKeepsProgressThenCompletes() public {
        address o = makeAddr("lqLate");
        uint32 id = _giveWalletId(o);
        _setLevelQuest(QT_AFFILIATE);
        vm.startStateDiffRecording();
        _as(address(affiliate), abi.encodeCall(quests.handleAffiliate_g2566281, (id, 6_000, _fixtureGameDay())));
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        assertEq(_calls(acc, address(quests), address(game), game.extsload_g2807007.selector).length, 0);
        assertEq(_calls(acc, address(quests), address(coinflip), coinflip.creditFlip_g317.selector).length, 0, "no credit");
        assertEq((_lq(id) >> 152) & 1, 0, "not completed");
        assertEq(uint128(_lq(id) >> 24), 6_000, "progress kept");
        _eligible(o, false, 5);
        vm.startStateDiffRecording();
        _as(address(affiliate), abi.encodeCall(quests.handleAffiliate_g2566281, (id, 1, _fixtureGameDay())));
        acc = vm.stopAndReturnStateDiff();
        _assertQuestCredit(acc, id, 800);
    }

    /// @dev A level-quest completion by an account with no reset anchor adds the level-quest bonus to its streak and
    ///      anchors it on the day before the credit, so that day counts as missed unless the primary completes it.
    function test_LevelQuestCompletionWithoutAnchorAnchorsTheDayBefore() public {
        address o = makeAddr("lqNoAnchor");
        uint32 id = _giveWalletId(o);
        _eligible(o, false, 5);
        _setLevelQuest(QT_AFFILIATE);
        _setDaily(20, QT_DEG_ETH);
        assertEq(_field(id, OFF_LAST_ACTIVE, 24), 0, "no anchor before");
        assertEq(_field(id, OFF_STREAK, 16), 0, "no streak before");
        _as(address(affiliate), abi.encodeCall(quests.handleAffiliate_g2566281, (id, 6_000, 20)));
        assertEq((_lq(id) >> 152) & 1, 1, "completed");
        assertEq(_field(id, OFF_STREAK, 16), 5, "level-quest bonus");
        assertEq(_field(id, OFF_LAST_ACTIVE, 24), 19, "anchored on the day before the credit");
    }

    /// @dev An account that already holds an anchor keeps it through a level-quest completion; only the streak moves.
    function test_LevelQuestCompletionKeepsAnExistingAnchor() public {
        address o = makeAddr("lqAnchored");
        uint32 id = _giveWalletId(o);
        _eligible(o, false, 5);
        _setDaily(20, QT_DEG_ETH);
        _as(address(game), abi.encodeCall(quests.awardQuestStreakBonus, (id, 5, 20)));
        assertEq(_field(id, OFF_LAST_ACTIVE, 24), 20, "anchor set today");
        assertEq(_field(id, OFF_STREAK, 16), 5, "streak before");
        _setLevelQuest(QT_AFFILIATE);
        _as(address(affiliate), abi.encodeCall(quests.handleAffiliate_g2566281, (id, 6_000, 20)));
        assertEq((_lq(id) >> 152) & 1, 1, "completed");
        assertEq(_field(id, OFF_STREAK, 16), 10, "level-quest bonus added");
        assertEq(_field(id, OFF_LAST_ACTIVE, 24), 20, "anchor unmoved");
    }

    /// @dev The Affiliate passes the Game day it was handed: a stale day records nothing, a zero
    ///      day (the foil and pass payers hold none) reads the Game's, a current day matches it.
    function test_AffiliateHopTakesTheSuppliedDayAndReadsItAtZero() public {
        uint32 id = _giveWalletId(makeAddr("hopDay"));
        _setLevelQuest(QT_AFFILIATE);
        uint24 day = _fixtureGameDay();
        _as(address(affiliate), abi.encodeCall(quests.handleAffiliate_g2566281, (id, 1_000, day + 1)));
        assertEq(uint128(_lq(id) >> 24), 0, "a stale day records nothing");
        _as(address(affiliate), abi.encodeCall(quests.handleAffiliate_g2566281, (id, 1_000, 0)));
        assertEq(uint128(_lq(id) >> 24), 1_000, "a zero day reads the Game day");
        _as(address(affiliate), abi.encodeCall(quests.handleAffiliate_g2566281, (id, 500, day)));
        assertEq(uint128(_lq(id) >> 24), 1_500, "the supplied current day records the same");
    }

    function test_UplineCompletingLevelQuestThroughAffiliateIsCreditedById() public {
        address up = makeAddr("lqUp");
        address o = makeAddr("lqCodeOwner");
        address b = makeAddr("lqBuyer");
        uint32 upid = _giveWalletId(up);
        vm.prank(address(game));
        affiliate.payAffiliate(0, bytes32(0), upid, 1, true, 0);
        vm.prank(o);
        affiliate.referPlayer(bytes32(uint256(uint160(up))));
        vm.prank(o);
        affiliate.createAffiliateCode(bytes32("LQCODE"), 0);
        vm.prank(b);
        affiliate.referPlayer(bytes32("LQCODE"));
        _eligible(up, false, 5);
        _setLevelQuest(QT_AFFILIATE);
        uint32 sid = _canonicalSenderFor(b, bytes32("LQCODE"), 1);
        vm.recordLogs();
        vm.startStateDiffRecording();
        vm.prank(address(game));
        affiliate.payAffiliate(24_000, bytes32(0), sid, 1, true, 0);
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        _assertQuestCredit(acc, upid, 800);
        assertEq(_countTopic(logs, E_LEVEL, upid), 1);
        bytes[] memory aff = QaTrace.affiliateCredits(acc,address(coinflip));
        assertEq(aff.length, 2,"level reward then affiliate share");
        (uint32 cid, uint256 amt) = abi.decode(aff[1], (uint32, uint256));
        assertEq(cid, upid, "the affiliate share goes to the upline's ID");
        assertGe(amt, 6_000);
    }

    // =====================================================================
    // 20. Deity bit
    // =====================================================================

    function test_DeityBitSatisfiesTheLoyaltyGate() public {
        address d = makeAddr("deityBit");
        uint32 id = _giveWalletId(d);
        _eligible(d, false, 4);
        (,,,, bool eligible) = quests.getPlayerLevelQuestView(id);
        assertFalse(eligible, "units and streak 4 with no pass");
        _eligible(d, true, 4);
        (,,,, eligible) = quests.getPlayerLevelQuestView(id);
        assertTrue(eligible, "the deity bit of the same word");
        _setLevelQuest(QT_FLIP);
        vm.recordLogs();
        vm.startStateDiffRecording();
        _as(address(coinflip), abi.encodeCall(quests.handleFlip_g217, (id, 20_000, _fixtureGameDay())));
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_calls(acc, address(quests), address(game), game.hasDeityPass.selector).length, 0);
        assertEq(_countTopic(logs, E_LEVEL, id), 1, "completes on the deity bit");
    }

    /// @dev A mint word with no units this level and only the given pass fields.
    function _passOnly(address key, uint8 passType, uint24 frozenUntil, bool deity) private {
        uint256 w = (uint256(frozenUntil) << BitPackingLib.FROZEN_UNTIL_LEVEL_SHIFT)
            | (uint256(passType) << BitPackingLib.WHALE_PASS_TYPE_SHIFT);
        if (deity) w |= uint256(1) << BitPackingLib.HAS_DEITY_PASS_SHIFT;
        vm.store(address(game), GameSlotKeys.mintPacked(key), bytes32(w));
    }

    function _setLevel(uint24 lvl) private {
        bytes32 w = vm.load(address(game), bytes32(GameSlots.LEVEL));
        uint256 shift = GameSlots.LEVEL_OFFSET * 8;
        vm.store(address(game), bytes32(GameSlots.LEVEL),
            bytes32((uint256(w) & ~(uint256(0xffffff) << shift)) | (uint256(lvl) << shift)));
        assertEq(game.currentLvl(), lvl);
    }

    function _setJackpotPhase(bool on) private {
        bytes32 w = vm.load(address(game), bytes32(GameSlots.JACKPOT_PHASE_FLAG));
        uint256 shift = GameSlots.JACKPOT_PHASE_FLAG_OFFSET * 8;
        vm.store(address(game), bytes32(GameSlots.JACKPOT_PHASE_FLAG),
            bytes32((uint256(w) & ~(uint256(0xff) << shift)) | (uint256(on ? 1 : 0) << shift)));
        assertEq(game.jackpotPhase(), on);
    }

    /// @dev In a jackpot phase an ETH bet measures the daily Degenerette quest at the next level's
    ///      price (GameDegeneretteBet passes priceForLevel(level + 1)), not the ticket price. The
    ///      quest view reports that target: a bet of it completes the quest, 0.001 ETH less does not.
    function test_DegeneretteEthViewReportsTheBetTargetInAJackpotPhase() public {
        _setLevel(4);
        _setJackpotPhase(true);
        assertEq(game.mintPrice(), PriceLookupLib.priceForLevel(4), "tickets sell the current level");
        uint256 betPrice = PriceLookupLib.priceForLevel(5);
        assertTrue(betPrice != game.mintPrice(), "the two prices differ here");
        _setDaily(20, QT_DEG_ETH);
        QuestInfo[2] memory active = quests.getActiveQuests();
        assertEq(active[1].questType, QT_DEG_ETH);
        uint256 target = active[1].requirements.tokenAmount;
        assertEq(target, 2 * betPrice, "the view reports the bet's target");

        uint32 short = _giveWalletId(makeAddr("degJpShort"));
        _primary(short);
        _as(address(game), abi.encodeCall(quests.handleDegenerette_g3,
            (short, target - 0.001 ether, true, betPrice, _fixtureGameDay())));
        (, bool shortDone) = quests.questCompletionToday(short);
        assertFalse(shortDone, "below the view's target");

        uint32 full = _giveWalletId(makeAddr("degJpFull"));
        _primary(full);
        _as(address(game), abi.encodeCall(quests.handleDegenerette_g3,
            (full, target, true, betPrice, _fixtureGameDay())));
        (, bool fullDone) = quests.questCompletionToday(full);
        assertTrue(fullDone, "the view's target completes it");
    }

    /// @dev Bet first, then the primary: the pair check that completes the Degenerette quest
    ///      measures it at the bet's price too. Level 4's jackpot phase sells tickets at half the
    ///      bet's price, so a bet at the ticket-price target falls short and stays open.
    function test_DegeneretteEthPairCompletionMeasuresTheBetTarget() public {
        _setLevel(4);
        _setJackpotPhase(true);
        uint256 ticketPrice = game.mintPrice();
        uint256 betPrice = PriceLookupLib.priceForLevel(5);
        assertLt(ticketPrice, betPrice, "tickets are cheaper than the bet's price here");
        _setDaily(20, QT_DEG_ETH);

        uint32 short = _giveWalletId(makeAddr("degPairShort"));
        _betThenPrimary(short, 2 * ticketPrice, ticketPrice, betPrice);
        (bool primaryDone, bool bonusDone) = quests.questCompletionToday(short);
        assertTrue(primaryDone, "the purchase completes the primary");
        assertFalse(bonusDone, "a bet short of the bet's target does not pair-complete");

        uint32 full = _giveWalletId(makeAddr("degPairFull"));
        _betThenPrimary(full, 2 * betPrice, ticketPrice, betPrice);
        (, bonusDone) = quests.questCompletionToday(full);
        assertTrue(bonusDone, "a bet at the bet's target pair-completes");
    }

    /// @dev Century jackpot phase: tickets sell at 0.24 ETH and the bet's price is level 101's
    ///      0.04 ETH. A bet that met its own target while locked completes with the primary.
    function test_DegeneretteEthPairCompletionAtACentury() public {
        _setLevel(100);
        _setJackpotPhase(true);
        uint256 ticketPrice = game.mintPrice();
        uint256 betPrice = PriceLookupLib.priceForLevel(101);
        assertGt(ticketPrice, betPrice, "the century ticket costs more than the bet's price");
        _setDaily(20, QT_DEG_ETH);

        uint32 id = _giveWalletId(makeAddr("degPairCentury"));
        _betThenPrimary(id, 2 * betPrice, ticketPrice, betPrice);
        (bool primaryDone, bool bonusDone) = quests.questCompletionToday(id);
        assertTrue(primaryDone, "the purchase completes the primary");
        assertTrue(bonusDone, "the bet's own target, met while locked, completes with the primary");
    }

    /// @dev An ETH Degenerette bet of `bet` while the primary is open, then a ticket purchase that
    ///      completes the primary, as the Game reports both.
    function _betThenPrimary(uint32 id, uint256 bet, uint256 ticketPrice, uint256 betPrice) private {
        _as(address(game), abi.encodeCall(quests.handleDegenerette_g3,
            (id, bet, true, betPrice, _fixtureGameDay())));
        (bool primaryDone, bool bonusDone) = quests.questCompletionToday(id);
        assertFalse(primaryDone || bonusDone, "locked behind the primary");
        _as(address(game), abi.encodeCall(quests.handlePurchase_g23478,
            (_fixtureGameDay(), id, ticketPrice, 0, 0, ticketPrice, betPrice)));
    }

    // =====================================================================
    // A secondary held behind the primary completes with it, for every secondary type
    // =====================================================================

    /// @dev Publish `qt` as today's secondary and return a fresh account with its displayed target.
    function _heldSetup(uint8 qt, string memory label) private returns (uint32 id, uint256 amount, uint32 mints) {
        _setDaily(20, qt);
        QuestInfo[2] memory active = quests.getActiveQuests();
        assertEq(active[1].questType, qt);
        (amount, mints) = (active[1].requirements.tokenAmount, active[1].requirements.mints);
        id = _giveWalletId(makeAddr(label));
    }

    /// @dev The secondary's own handler meets its target while the primary is open: held. The
    ///      purchase that completes the primary then completes it too.
    function _assertHeldThenPaired(uint32 id, address caller, bytes memory secondary) private {
        _as(caller, secondary);
        (bool primaryDone, bool bonusDone) = quests.questCompletionToday(id);
        assertFalse(primaryDone || bonusDone, "held behind the primary");
        _primary(id);
        (primaryDone, bonusDone) = quests.questCompletionToday(id);
        assertTrue(primaryDone, "the purchase completes the primary");
        assertTrue(bonusDone, "and the held secondary with it");
    }

    function test_HeldFlipSecondaryCompletesWithThePrimary() public {
        (uint32 id, uint256 amount,) = _heldSetup(QT_FLIP, "heldFlip");
        _assertHeldThenPaired(id, address(coinflip),
            abi.encodeCall(quests.handleFlip_g217, (id, amount, _fixtureGameDay())));
    }

    function test_HeldAffiliateSecondaryCompletesWithThePrimary() public {
        (uint32 id, uint256 amount,) = _heldSetup(QT_AFFILIATE, "heldAffiliate");
        _assertHeldThenPaired(id, address(coinflip),
            abi.encodeCall(quests.handleAffiliate_g2566281, (id, amount, _fixtureGameDay())));
    }

    function test_HeldFoilSecondaryCompletesWithThePrimary() public {
        (uint32 id,,) = _heldSetup(QT_FOIL, "heldFoil");
        _assertHeldThenPaired(id, address(game),
            abi.encodeCall(quests.handleFoilPurchase, (id, 0, 0, 0, price, price)));
    }

    function test_HeldDecimatorSecondaryCompletesWithThePrimary() public {
        (uint32 id, uint256 amount,) = _heldSetup(QT_DECIMATOR, "heldDecimator");
        _assertHeldThenPaired(id, address(coin), abi.encodeCall(quests.handleDecimator, (id, amount)));
    }

    function test_HeldLootboxSecondaryCompletesWithThePrimary() public {
        (uint32 id, uint256 amount,) = _heldSetup(QT_LOOTBOX, "heldLootbox");
        _assertHeldThenPaired(id, address(game),
            abi.encodeCall(quests.handlePurchase_g23478, (_fixtureGameDay(), id, 0, 0, amount, price, price)));
    }

    function test_HeldDegeneretteEthSecondaryCompletesWithThePrimary() public {
        (uint32 id, uint256 amount,) = _heldSetup(QT_DEG_ETH, "heldDegEth");
        _assertHeldThenPaired(id, address(game), abi.encodeCall(quests.handleDegenerette_g3,
            (id, amount, true, PriceLookupLib.priceForLevel(game.currentLvl() + 1), _fixtureGameDay())));
    }

    function test_HeldDegeneretteFlipSecondaryCompletesWithThePrimary() public {
        (uint32 id, uint256 amount,) = _heldSetup(QT_DEG_FLIP, "heldDegFlip");
        _assertHeldThenPaired(id, address(game),
            abi.encodeCall(quests.handleDegenerette_g3, (id, amount, false, 0, _fixtureGameDay())));
    }

    function test_HeldMintFlipSecondaryCompletesWithThePrimary() public {
        (uint32 id,, uint32 mints) = _heldSetup(QT_MINT_FLIP, "heldMintFlip");
        _assertHeldThenPaired(id, address(game),
            abi.encodeCall(quests.handlePurchase_g23478, (_fixtureGameDay(), id, 0, mints, 0, price, price)));
    }

    function test_HeldCrapsJoinSecondaryCompletesWithThePrimary() public {
        (uint32 id,,) = _heldSetup(QT_CRAPS_JOIN, "heldCrapsJoin");
        _assertHeldThenPaired(id, address(coin), abi.encodeCall(quests.recordCrapsAction_g14623, (id, 0x1)));
    }

    /// @dev Short of the target, nothing is held: the primary completes alone.
    function test_SecondaryShortOfItsTargetIsNotHeld() public {
        (uint32 id, uint256 amount,) = _heldSetup(QT_FLIP, "shortFlip");
        _as(address(coinflip), abi.encodeCall(quests.handleFlip_g217, (id, amount / 2, _fixtureGameDay())));
        _primary(id);
        (bool primaryDone, bool bonusDone) = quests.questCompletionToday(id);
        assertTrue(primaryDone);
        assertFalse(bonusDone, "half the target is not held");
    }

    // =====================================================================
    // AFKing handback: the delivered day's secondary and the start day's billing
    // =====================================================================

    /// @dev A run handed back on a day it delivered stamps that day's primary as credited: the
    ///      day's secondary completes on its own (100 FLIP, +1 streak), and a later manual primary
    ///      completes unpaid and streak-neutral without paying the secondary again.
    function test_DeliveredDayHandbackReleasesTheSecondary() public {
        uint32 id = _giveWalletId(makeAddr("handbackRelease"));
        _setDaily(19, QT_FLIP);
        _as(address(game), abi.encodeCall(quests.beginAfking, (id, 19)));
        _setDaily(20, QT_FLIP);
        QuestInfo[2] memory active = quests.getActiveQuests();
        _as(address(game), abi.encodeCall(quests.finalizeAfking, (id, 7, 20)));
        assertEq(_field(id, OFF_LAST_COMPLETED, 24), 20, "non-vacuity: the delivered day is stamped");

        bytes memory ret = _as(address(coinflip),
            abi.encodeCall(quests.handleFlip_g217, (id, active[1].requirements.tokenAmount, 20)));
        (uint256 reward,, uint32 streak, bool completed) = abi.decode(ret, (uint256, uint8, uint32, bool));
        (bool primaryDone, bool bonusDone) = quests.questCompletionToday(id);
        assertTrue(completed && bonusDone, "the secondary completes without a manual primary");
        assertFalse(primaryDone, "the primary stays open");
        assertEq(reward, 100, "the secondary's reward");
        assertEq(streak, 8, "+1 on the handed-back streak");

        vm.recordLogs();
        ret = _as(address(game), abi.encodeCall(quests.handlePurchase_g23478, (20, id, price, 0, 0, price, price)));
        (reward,, streak, completed,) = abi.decode(ret, (uint256, uint8, uint32, bool, bool));
        assertTrue(completed, "the manual primary completes");
        assertEq(reward, 0, "unpaid on a credited day");
        assertEq(streak, 8, "streak-neutral");
        assertEq(_countTopic(vm.getRecordedLogs(), E_COMPLETED, id), 1, "the secondary is not paid again");
    }

    /// @dev Controls: a day with no credited primary still holds the secondary. A handback on an
    ///      earlier delivered day stamps that day only, and a run that ends on its start day stamps
    ///      nothing: a secondary held before it keeps its met bit and completes with the primary.
    function test_UncreditedDayStillHoldsTheSecondary() public {
        uint32 a = _giveWalletId(makeAddr("holdAfterEarlierStamp"));
        _setDaily(18, QT_FLIP);
        _as(address(game), abi.encodeCall(quests.beginAfking, (a, 18)));
        _setDaily(19, QT_FLIP);
        _as(address(game), abi.encodeCall(quests.finalizeAfking, (a, 3, 19)));
        _setDaily(20, QT_FLIP);
        QuestInfo[2] memory active = quests.getActiveQuests();
        uint256 amount = active[1].requirements.tokenAmount;
        _as(address(coinflip), abi.encodeCall(quests.handleFlip_g217, (a, amount, 20)));
        (bool primaryDone, bool bonusDone) = quests.questCompletionToday(a);
        assertFalse(primaryDone || bonusDone, "a stamp on an earlier day releases nothing today");

        uint32 b = _giveWalletId(makeAddr("holdThroughStartDayRun"));
        _as(address(coinflip), abi.encodeCall(quests.handleFlip_g217, (b, amount, 20)));
        (primaryDone, bonusDone) = quests.questCompletionToday(b);
        assertFalse(primaryDone || bonusDone, "held behind the primary");
        _as(address(game), abi.encodeCall(quests.beginAfking, (b, 20)));
        _as(address(game), abi.encodeCall(quests.finalizeAfking, (b, 0, 20)));
        assertEq(_field(b, OFF_LAST_COMPLETED, 24), 0, "a start-day end stamps nothing");
        _primary(b);
        (primaryDone, bonusDone) = quests.questCompletionToday(b);
        assertTrue(primaryDone && bonusDone, "the primary pays both, as if no run had existed");
    }

    /// @dev A run that ends on its start day delivered nothing: the anchor stays on the last day
    ///      the manual system covered, and the next day bills the start day as missed.
    function test_StartDayCancelBillsTheStartDay() public {
        uint32 id = _giveWalletId(makeAddr("startDayCancel"));
        _setDaily(19, QT_DEG_ETH);
        _primary(id); // streak 1, anchored on day 19
        _setDaily(20, QT_DEG_ETH);
        _as(address(game), abi.encodeCall(quests.beginAfking, (id, 20)));
        _as(address(game), abi.encodeCall(quests.finalizeAfking, (id, 1, 20)));
        assertEq(_field(id, OFF_LAST_ACTIVE, 24), 19, "the start day is not an anchor");
        assertEq(quests.effectiveBaseStreak(id), 1, "the start day itself still reads the streak");

        _setDaily(21, QT_DEG_ETH);
        assertEq(quests.getPlayerQuestView(id).baseStreak, 0, "view: the start day is missed");
        assertEq(quests.effectiveBaseStreak(id), 0);
        vm.recordLogs();
        _primary(id);
        assertEq(_countTopic(vm.getRecordedLogs(), E_RESET, id), 1, "the sync resets the streak");
        assertEq(_field(id, OFF_STREAK, 16), 1, "reset, then the day's primary");
    }

    /// @dev The same run with one shield: the start day spends it, as any missed day does.
    function test_StartDayCancelSpendsAShieldOnTheStartDay() public {
        uint32 id = _giveWalletId(makeAddr("startDayShield"));
        _setDaily(19, QT_DEG_ETH);
        _primary(id);
        _as(address(game), abi.encodeCall(quests.awardQuestStreakShield, (id, 1)));
        _setDaily(20, QT_DEG_ETH);
        _as(address(game), abi.encodeCall(quests.beginAfking, (id, 20)));
        _as(address(game), abi.encodeCall(quests.finalizeAfking, (id, 1, 20)));

        _setDaily(21, QT_DEG_ETH);
        vm.recordLogs();
        _primary(id);
        assertEq(_countTopic(vm.getRecordedLogs(), E_SHIELD_USED, id), 1, "one shield covers the start day");
        assertEq(_field(id, OFF_SHIELD, 8), 0);
        assertEq(_field(id, OFF_STREAK, 16), 2, "the streak survives");
    }

    /// @dev Controls: a delivered endpoint anchors there, and a primary completed on the start day,
    ///      inside the run or before it, covers that day; the next day bills nothing.
    function test_DeliveredEndOrStartDayPrimaryBillsNothing() public {
        uint32 a = _giveWalletId(makeAddr("deliveredEnd"));
        uint32 b = _giveWalletId(makeAddr("primaryInsideStartDay"));
        uint32 c = _giveWalletId(makeAddr("primaryBeforeStartDay"));
        _setDaily(19, QT_DEG_ETH);
        _primary(a);
        _primary(b);
        _primary(c);
        _as(address(game), abi.encodeCall(quests.beginAfking, (a, 19)));

        _setDaily(20, QT_DEG_ETH);
        _as(address(game), abi.encodeCall(quests.finalizeAfking, (a, 2, 20)));
        assertEq(_field(a, OFF_LAST_ACTIVE, 24), 20, "a delivered endpoint anchors");
        _as(address(game), abi.encodeCall(quests.beginAfking, (b, 20)));
        _primary(b);
        _as(address(game), abi.encodeCall(quests.finalizeAfking, (b, 2, 20)));
        _primary(c);
        _as(address(game), abi.encodeCall(quests.beginAfking, (c, 20)));
        _as(address(game), abi.encodeCall(quests.finalizeAfking, (c, 2, 20)));

        _setDaily(21, QT_DEG_ETH);
        uint32[3] memory ids = [a, b, c];
        for (uint256 i; i < 3; ++i) {
            vm.recordLogs();
            _primary(ids[i]);
            assertEq(_countTopic(vm.getRecordedLogs(), E_RESET, ids[i]), 0, "no missed day");
            assertEq(_field(ids[i], OFF_STREAK, 16), 3, "the handed-back streak continues");
        }
    }

    /// @dev An account with no anchor whose start-day run raised a streak (a secondary completed
    ///      while afking) is anchored the day before the endpoint, so the start day is billed and
    ///      the handed-back streak can lapse. With nothing handed back the account stays untouched.
    function test_StartDayCancelWithoutAnchorBillsTheStartDay() public {
        uint32 id = _giveWalletId(makeAddr("startDayNoAnchor"));
        uint32 idle = _giveWalletId(makeAddr("startDayNoAnchorIdle"));
        _setDaily(20, QT_FLIP);
        QuestInfo[2] memory active = quests.getActiveQuests();
        _as(address(game), abi.encodeCall(quests.beginAfking, (id, 20)));
        _as(address(coinflip), abi.encodeCall(quests.handleFlip_g217, (id, active[1].requirements.tokenAmount, 20)));
        (, bool bonusDone) = quests.questCompletionToday(id);
        assertTrue(bonusDone, "non-vacuity: the secondary completed while afking");
        assertEq(_field(id, OFF_LAST_ACTIVE, 24), 0, "non-vacuity: no anchor");
        _as(address(game), abi.encodeCall(quests.finalizeAfking, (id, 1, 20)));
        assertEq(_field(id, OFF_STREAK, 16), 1, "the run's secondary credit is handed back");
        assertEq(_field(id, OFF_LAST_ACTIVE, 24), 19, "anchored the day before the endpoint");
        _as(address(game), abi.encodeCall(quests.beginAfking, (idle, 20)));
        _as(address(game), abi.encodeCall(quests.finalizeAfking, (idle, 0, 20)));
        assertEq(_field(idle, OFF_LAST_ACTIVE, 24), 0, "nothing handed back: no anchor");

        _setDaily(21, QT_FLIP);
        assertEq(quests.effectiveBaseStreak(id), 0, "view: the start day is missed");
        vm.recordLogs();
        _primary(id);
        assertEq(_countTopic(vm.getRecordedLogs(), E_RESET, id), 1, "the sync resets the streak");
        assertEq(_field(id, OFF_STREAK, 16), 1, "reset, then the day's primary");
    }

    // =====================================================================
    // Level quest: the purchase that steps the level mint streak to 5
    // =====================================================================

    /// @dev At level 1, a mint word with `streak`, last completed level 1 and 400 units at level 2
    ///      (the units a level-2 purchase recorded before its Quests call).
    function _stepWord(address key, uint24 streak) private {
        _setLevel(1);
        uint256 w = (uint256(2) << BitPackingLib.LEVEL_UNITS_LEVEL_SHIFT)
            | (uint256(400) << BitPackingLib.LEVEL_UNITS_SHIFT)
            | (uint256(streak) << BitPackingLib.LEVEL_STREAK_SHIFT)
            | (uint256(1) << BitPackingLib.MINT_STREAK_LAST_COMPLETED_SHIFT);
        vm.store(address(game), GameSlotKeys.mintPacked(key), bytes32(w));
        _setLevelQuest(QT_MINT_ETH);
    }

    function _levelQuestBuy(uint32 id) private returns (uint256 levelCompletions) {
        uint256 lqPrice = PriceLookupLib.priceForLevel(2);
        vm.recordLogs();
        _as(address(game), abi.encodeCall(quests.handlePurchase_g23478,
            (_fixtureGameDay(), id, lqPrice * 10, 0, 0, lqPrice, lqPrice)));
        levelCompletions = _countTopic(vm.getRecordedLogs(), E_LEVEL, id);
    }

    /// @dev Stored streak 4: the purchase that completes the primary earns the Game's 4 -> 5 step,
    ///      so the level quest it meets completes in that call.
    function test_PrimaryPurchaseStepQualifiesTheLevelQuest() public {
        address p = makeAddr("lqStepFive");
        uint32 id = _giveWalletId(p);
        _stepWord(p, 4);
        assertFalse(_eligibleView(id), "non-vacuity: the stored word alone is not eligible");
        assertEq(_levelQuestBuy(id), 1, "completes in the purchase that earns the step");
        (bool primaryDone,) = quests.questCompletionToday(id);
        assertTrue(primaryDone, "the same purchase completed the primary");
    }

    /// @dev Controls: stored streak 3 (the step reaches 4), and streak 4 with the primary already
    ///      completed earlier today (the purchase earns no step), keep the progress uncompleted; a
    ///      non-purchase completion reads the stored word as it stands.
    function test_LevelQuestStepNeedsStreakFourAndThePrimaryCompletion() public {
        address p3 = makeAddr("lqStepThree");
        uint32 id3 = _giveWalletId(p3);
        _stepWord(p3, 3);
        assertEq(_levelQuestBuy(id3), 0, "streak 3 steps to 4 only");
        assertEq((_lq(id3) >> 152) & 1, 0, "not completed");

        address done = makeAddr("lqStepPrimaryDone");
        uint32 idDone = _giveWalletId(done);
        _stepWord(done, 4);
        _primary(idDone);
        (bool primaryDone,) = quests.questCompletionToday(idDone);
        assertTrue(primaryDone, "non-vacuity: the primary completed first");
        assertEq(_levelQuestBuy(idDone), 0, "a purchase after the primary earns no step");
        assertGe(uint128(_lq(idDone) >> 24), PriceLookupLib.priceForLevel(2) * 10, "the target is met");

        address f = makeAddr("lqStepFlip");
        uint32 idFlip = _giveWalletId(f);
        _stepWord(f, 4);
        _setLevelQuest(QT_FLIP);
        vm.recordLogs();
        _as(address(coinflip), abi.encodeCall(quests.handleFlip_g217, (idFlip, 20_000, _fixtureGameDay())));
        assertEq(_countTopic(vm.getRecordedLogs(), E_LEVEL, idFlip), 0, "a flip reads the stored streak 4");
    }

    /// @dev End to end: a ten-ticket purchase at level 2 by an account at mint streak 4 through
    ///      level 1 completes the primary, the MINT_ETH level quest in the same purchase, and the
    ///      Game records the step to 5.
    function test_PurchaseThatStepsTheMintStreakToFiveCompletesTheLevelQuest() public {
        address p = makeAddr("lqStepBuy");
        uint32 id = _giveWalletId(p);
        _stepWord(p, 4);
        bytes32 slot = GameSlotKeys.mintPacked(p);
        // Units come from the purchase itself.
        uint256 w = uint256(vm.load(address(game), slot))
            & ~((BitPackingLib.MASK_24 << BitPackingLib.LEVEL_UNITS_LEVEL_SHIFT)
                | (BitPackingLib.MASK_16 << BitPackingLib.LEVEL_UNITS_SHIFT));
        vm.store(address(game), slot, bytes32(w));
        uint256 cost = PriceLookupLib.priceForLevel(2) * 10;
        vm.deal(p, cost);
        vm.recordLogs();
        vm.prank(p);
        game.purchaseOrderFor{value: cost}(0, 4000, 0, bytes32(0), MintPaymentKind.DirectEth, false);
        assertEq(_countTopic(vm.getRecordedLogs(), E_LEVEL, id), 1, "the level quest completes in the purchase");
        uint256 word = game.mintPackedFor(p);
        assertEq((word >> BitPackingLib.LEVEL_STREAK_SHIFT) & BitPackingLib.MASK_24, 5, "the Game recorded the step");
        assertEq((word >> BitPackingLib.LEVEL_UNITS_LEVEL_SHIFT) & BitPackingLib.MASK_24, 2, "units at the step's level");
    }

    function _eligibleView(uint32 id) private view returns (bool eligible) {
        (,,,, eligible) = quests.getPlayerLevelQuestView(id);
    }

    function test_ActivePassAloneIsEligible() public {
        _setLevel(20);
        address p = makeAddr("activePass");
        uint32 id = _giveWalletId(p);
        _passOnly(p, 3, 20, false);
        assertTrue(_eligibleView(id), "whale pass covering the level, no buy this level");
        _passOnly(p, 1, 25, false);
        assertTrue(_eligibleView(id), "lazy pass covering the level");
        _passOnly(p, 0, 0, true);
        assertTrue(_eligibleView(id), "deity pass");
        _passOnly(p, 3, 19, false);
        assertFalse(_eligibleView(id), "whale pass that ended last level");
        _passOnly(p, 0, 0, false);
        assertFalse(_eligibleView(id), "no pass, no buy");
    }

    function test_ExpiredPassStreakMustBeLive() public {
        _setLevel(20);
        address p = makeAddr("expiredPass");
        uint32 id = _giveWalletId(p);
        bytes32 slot = GameSlotKeys.mintPacked(p);
        // Bought a ticket this level; stored streak 100 front-loaded by a whale pass through 15.
        uint256 w = (uint256(21) << BitPackingLib.LEVEL_UNITS_LEVEL_SHIFT)
            | (uint256(400) << BitPackingLib.LEVEL_UNITS_SHIFT)
            | (uint256(100) << BitPackingLib.LEVEL_STREAK_SHIFT)
            | (uint256(15) << BitPackingLib.FROZEN_UNTIL_LEVEL_SHIFT)
            | (uint256(3) << BitPackingLib.WHALE_PASS_TYPE_SHIFT);
        vm.store(address(game), slot, bytes32(w | (uint256(15) << BitPackingLib.MINT_STREAK_LAST_COMPLETED_SHIFT)));
        assertFalse(_eligibleView(id), "the pass's streak lapsed after level 16");
        // Units at 21 (the routed level in level 20's purchase phase): the Game's readers need the
        // run to reach 20, so a run ending at 19 has lapsed for this purchase phase.
        vm.store(address(game), slot, bytes32(w | (uint256(19) << BitPackingLib.MINT_STREAK_LAST_COMPLETED_SHIFT)));
        assertFalse(_eligibleView(id), "a run ending two levels below the units' level has lapsed");
        vm.store(address(game), slot, bytes32(w | (uint256(20) << BitPackingLib.MINT_STREAK_LAST_COMPLETED_SHIFT)));
        assertTrue(_eligibleView(id), "a streak kept alive past the pass still counts");
    }

    // =====================================================================
    // 21. Credits and events by ID
    // =====================================================================

    function test_QuestCreditsLandOnIds() public {
        address p = makeAddr("credits");
        uint32 id = _giveWalletId(p);

        _setDaily(10, QT_DECIMATOR);
        _primary(id);
        vm.startStateDiffRecording();
        _as(address(coin), abi.encodeCall(quests.handleDecimator, (id, 2_000)));
        _assertQuestCredit(vm.stopAndReturnStateDiff(), id, 100);

        _setDaily(11, QT_CRAPS_JOIN);
        _primary(id);
        vm.startStateDiffRecording();
        _as(address(coin), abi.encodeCall(quests.recordCrapsAction_g14623, (id, 0x1)));
        _assertQuestCredit(vm.stopAndReturnStateDiff(), id, 100);

        _setDaily(12, QT_FOIL);
        vm.startStateDiffRecording();
        _as(address(game), abi.encodeCall(quests.handleFoilPurchase, (id, price, 0, 0, price, price)));
        _assertQuestCredit(vm.stopAndReturnStateDiff(), id, 100);

        _setDaily(13, QT_DEG_ETH);
        _primary(id);
        vm.startStateDiffRecording();
        _as(address(game), abi.encodeCall(quests.handleDegenerette_g3, (id, price * 2, true, price, _fixtureGameDay())));
        _assertQuestCredit(vm.stopAndReturnStateDiff(), id, 100);

        _eligible(p, false, 5);
        _setLevelQuest(QT_FLIP);
        vm.startStateDiffRecording();
        _as(address(coinflip), abi.encodeCall(quests.handleFlip_g217, (id, 20_000, _fixtureGameDay())));
        _assertQuestCredit(vm.stopAndReturnStateDiff(), id, 800);

        vm.startStateDiffRecording();
        _as(address(parimutuel), abi.encodeCall(quests.recordGrowthBet, (id, game.currentLvl(), 55)));
        _assertQuestCredit(vm.stopAndReturnStateDiff(), id, 55);
    }

    function _countTopic(Vm.Log[] memory logs, bytes32 t0, uint32 id) private view returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory l = logs[i];
            if (l.emitter != address(quests) || l.topics.length < 2 || l.topics[0] != t0) continue;
            assertEq(uint256(l.topics[1]), uint256(id), "event subject is the wallet ID");
            ++n;
        }
    }

    function test_AllEightEventsCarryTheWalletId() public {
        address p = makeAddr("events");
        uint32 id = _giveWalletId(p);
        vm.recordLogs();
        _as(address(game), abi.encodeCall(quests.awardQuestStreakShield, (id, 2)));
        _setDaily(20, QT_DEG_ETH);
        _primary(id);
        _as(address(game), abi.encodeCall(quests.awardQuestStreakBonus, (id, 3, 20)));
        _setDaily(21, QT_DEG_ETH); // rolled and missed: one shield
        _setDaily(23, QT_DEG_ETH); // Days 21 and 22 were missed logical rounds
        _primary(id);
        for (uint24 d = 24; d <= 27; ++d) _setDaily(d, QT_DEG_ETH); // 24..26 missed past the last shield
        _primary(id);
        _eligible(p, false, 5);
        _setLevelQuest(QT_FLIP);
        _as(address(coinflip), abi.encodeCall(quests.handleFlip_g217, (id, 20_000, _fixtureGameDay())));
        _as(address(parimutuel), abi.encodeCall(quests.recordGrowthBet, (id, game.currentLvl(), 10)));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32[8] memory sigs =
            [E_PROGRESS, E_COMPLETED, E_SHIELD_USED, E_SHIELD_GRANTED, E_BONUS, E_RESET, E_LEVEL, E_GROWTH];
        for (uint256 i; i < 8; ++i) assertGt(_countTopic(logs, sigs[i], id), 0, "event emitted by ID");

    }

    // =====================================================================
    // 22. marketBetGates
    // =====================================================================

    function test_MarketBetGatesReturnsTheMintWordId() public {
        address p = makeAddr("mbgBuyer");
        uint32 id = _buy(p);
        (bool may,, uint32 gid) = quests.marketBetGates(game.walletIdOf_g3120(p), game.currentLvl() + 1);
        assertTrue(may);
        assertEq(gid, id);
        assertEq(gid, uint32(game.walletIdOf_g3120(p)));
    }

    function _smite(address target, uint8 symbol) private {
        address d = makeAddr(string(abi.encodePacked("mbgDeity", symbol)));
        uint32 targetId = game.walletIdOf_g3120(target);
        vm.deal(d, 200 ether);
        vm.prank(d);
        game.purchaseDeityPass{value: 100 ether}(0, symbol, bytes32(0));
        vm.prank(address(game));
        coin.mintForGame_g152734(d, 1_000);
        vm.prank(d);
        game.smite(symbol, targetId);
    }

    function test_RegistrationOnlyAndSmiteOnlyWordsCannotBet() public {
        address r = makeAddr("mbgReg");
        uint32 rid = _giveWalletId(r);
        (bool may, bool earns, uint32 id) = quests.marketBetGates(game.walletIdOf_g3120(r), 1);
        assertFalse(may, "registration alone");
        assertFalse(earns);
        assertEq(id, rid);

        // A smite names an allocated account (ID 0 is the caller), so the curse lands on a
        // wallet that already holds an ID.
        address s = makeAddr("mbgSmitten");
        uint32 sid = _giveWalletId(s);
        _smite(s, 1);
        uint256 w = game.mintPackedFor(s);
        assertGt(w, 0, "the smite wrote the word");
        assertEq(w >> 224, 0, "identity does not occupy mint history");
        assertEq(game.walletIdOf_g3120(s), sid);
        (may,, id) = quests.marketBetGates(game.walletIdOf_g3120(s), 1);
        assertFalse(may, "curse plus registration");
        assertEq(id, sid);
    }

    /// forge-config: default.fuzz.runs = 64
    function testFuzz_MayBetImpliesWalletId(uint8 door, uint64 salt) public {
        address p = address(uint160(uint256(keccak256(abi.encode("mbgDoor", salt)))));
        _door(door % 9, p);
        uint24 lvl = game.currentLvl();
        for (uint24 l = lvl; l <= lvl + 1; ++l) {
            (bool may,, uint32 id) = quests.marketBetGates(game.walletIdOf_g3120(p), l);
            assertEq(id, game.walletIdOf_g3120(p), "the gate's ID is the canonical ID");
            if (may) assertGt(id, 0, "mayBet implies a wallet ID");
        }
    }

    function _door(uint8 door, address p) private {
        vm.deal(p, 300 ether);
        if (door == 0) {
            vm.prank(p);
            game.purchaseOrderFor{value: price}(0, 400, 0, bytes32(0), MintPaymentKind.DirectEth, false);
        } else if (door == 1) {
            vm.prank(p);
            game.purchaseOrderFor{value: 1 ether}(0, 0, 0, bytes32(0), MintPaymentKind.DirectEth, true);
        } else if (door == 2) {
            vm.prank(p);
            game.purchaseLazyPass{value: 1 ether}(0, bytes32(0));
        } else if (door == 3) {
            vm.prank(p);
            game.purchaseWhalePass{value: 20 ether}(0, 1, bytes32(0));
        } else if (door == 4) {
            vm.prank(p);
            game.purchaseDeityPass{value: 100 ether}(0, 7, bytes32(0));
        } else if (door == 5) {
            vm.prank(p);
            game.betDegenerette{value: 0.01 ether}(0, 0, 0.01 ether, 1, 9);
        } else if (door == 6) {
            vm.prank(address(game));
            coin.mintForGame_g152734(p, 10_000);
            vm.prank(p);
            coinflip.playCoinflip(0, 1_000);
        } else if (door == 7) {
            vm.prank(makeAddr("mbgReferrer"));
            affiliate.referPlayer(bytes32(uint256(uint160(p))));
        } else {
            _giveWalletId(p);
            _smite(p, 8);
        }
    }

    // =====================================================================
    // 23. recordGrowthBet
    // =====================================================================

    function test_RecordGrowthBetReadsPlayerWordAndKeysById() public {
        address p = makeAddr("growth");
        uint32 pid = _giveWalletId(p);
        _eligible(p, false, 5);
        uint24 lvl = game.currentLvl();
        vm.recordLogs();
        vm.startStateDiffRecording();
        bytes memory ret = _as(address(parimutuel), abi.encodeCall(quests.recordGrowthBet, (pid, lvl, 50)));
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(abi.decode(ret, (uint256)), 50);
        assertEq((_lq(pid) >> 153) & 1, 1, "recorded under the ID");
        _assertQuestCredit(acc, pid, 50);
        assertEq(_countTopic(logs, E_GROWTH, pid), 1);
        bytes[] memory mp = _calls(acc, address(quests), address(game), game.mintPackedOfId_g5372.selector);
        assertEq(mp.length, 1);
        assertEq(abi.decode(mp[0], (uint32)), pid, "eligibility from the same account's word");
        assertEq(_calls(acc, address(quests), address(game), game.extsload_g2807007.selector).length, 0, "no table read");

        // An unrelated ID cannot borrow another account's eligibility.
        uint32 other = 7_777_777;
        vm.recordLogs();
        vm.startStateDiffRecording();
        ret = _as(address(parimutuel), abi.encodeCall(quests.recordGrowthBet, (other, lvl, 40)));
        acc = vm.stopAndReturnStateDiff();
        logs = vm.getRecordedLogs();
        assertEq(abi.decode(ret, (uint256)), 0);
        assertEq(_lq(other), 0);
        assertEq(_calls(acc, address(quests), address(coinflip), coinflip.creditFlip_g317.selector).length, 0);
        assertEq(_countTopic(logs, E_GROWTH, other), 0);

        address q = makeAddr("growthNo");
        uint32 qid = _giveWalletId(q);
        ret = _as(address(parimutuel), abi.encodeCall(quests.recordGrowthBet, (qid, lvl, 40)));
        assertEq(abi.decode(ret, (uint256)), 0, "ineligible word pays nothing");
        assertEq(_lq(qid), 0, "and writes nothing");
    }

    function test_GrowthQuestCanRewardAgainAfter256LevelRolls() public {
        address player = makeAddr("growthEpoch256");
        uint32 id = _giveWalletId(player);
        _eligible(player, false, 5);
        uint24 lvl = game.currentLvl();
        bytes memory callData = abi.encodeCall(quests.recordGrowthBet, (id, lvl, 50));
        assertEq(abi.decode(_as(address(parimutuel), callData), (uint256)), 50);
        assertEq(abi.decode(_as(address(parimutuel), callData), (uint256)), 0, "same epoch cannot pay twice");
        uint24 oldVersion = uint24(_active() >> 136);
        for (uint256 i; i < 256; ++i) {
            _as(address(game), abi.encodeCall(quests.rollLevelQuest, (i)));
        }
        assertEq(uint24(_active() >> 136), uint256(oldVersion) + 256);
        vm.recordLogs();
        assertEq(abi.decode(_as(address(parimutuel), callData), (uint256)), 50, "old growth flag must reset");
        assertEq(_countTopic(vm.getRecordedLogs(), E_GROWTH, id), 1);
        assertEq(abi.decode(_as(address(parimutuel), callData), (uint256)), 0, "new epoch still pays only once");
    }

    function test_ParimutuelBetPassesTheGateIdToRecordGrowthBet() public {
        address p = makeAddr("pariBettor");
        uint32 id = _buy(p);
        _eligible(p, false, 5);
        vm.prank(address(game));
        coin.mintForGame_g152734(p, 1_000_000);
        vm.mockCall(
            address(game),
            abi.encodeWithSelector(game.getGrowth.selector),
            abi.encode(uint256(0), uint256(0), uint256(0), uint24(1), true, uint8(1))
        );
        vm.startStateDiffRecording();
        vm.prank(p);
        parimutuel.placeBet(0, true);
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        bytes[] memory r = _calls(acc, address(parimutuel), address(quests), quests.recordGrowthBet.selector);
        assertEq(r.length, 1);
        (uint32 rid,,) = abi.decode(r[0], (uint32, uint24, uint256));
        assertEq(rid, id, "the gate's ID");
        assertEq((_lq(id) >> 153) & 1, 1);
    }

    /// @dev A bet between the daily request (Game day 21) and the quest roll (quest day still 20) is credited on the
    ///      Game day: the sync bills against it and the streak gains the participation point; the roll then
    ///      continues the run without a reset or a shield spend.
    function test_GrowthBetBetweenRequestAndRollCreditsStreak() public {
        address p = makeAddr("growthWindow");
        uint32 id = _giveWalletId(p);
        _eligible(p, false, 5);
        _setDaily(20, QT_DEG_ETH);
        _primary(id);
        assertEq(_field(id, OFF_STREAK, 16), 1, "primary credit");
        _setRequestedFixtureDay(21);
        assertEq(_questDay(), 20, "quests still on the previous day");

        bytes memory ret = _as(address(parimutuel), abi.encodeCall(quests.recordGrowthBet, (id, game.currentLvl(), 50)));
        assertEq(abi.decode(ret, (uint256)), 50);
        assertEq(_field(id, OFF_STREAK, 16), 2, "bet credited the participation point");
        assertEq(_field(id, OFF_LAST_SYNC, 24), 21, "synced on the Game day");
        assertEq(_field(id, OFF_LAST_ACTIVE, 24), 20, "anchor day unmoved");

        vm.recordLogs();
        _setDaily(21, QT_DEG_ETH);
        _primary(id);
        assertEq(_field(id, OFF_STREAK, 16), 3, "the roll continues the run");
        assertEq(_field(id, OFF_SHIELD, 8), 0, "no shield spent");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_countTopic(logs, E_RESET, id), 0, "no streak reset");
        assertEq(_countTopic(logs, E_SHIELD_USED, id), 0, "no shield used");
    }

    /// @dev In the same window a lapsed streak is billed before the credit: it resets and the bet leaves 1, not the
    ///      stale value plus one.
    function test_GrowthBetBetweenRequestAndRollBillsLapsedStreakFirst() public {
        address p = makeAddr("growthWindowLapsed");
        uint32 id = _giveWalletId(p);
        _eligible(p, false, 5);
        _setDaily(10, QT_DEG_ETH);
        _as(address(game), abi.encodeCall(quests.awardQuestStreakBonus, (id, 5, 10)));
        assertEq(_field(id, OFF_STREAK, 16), 5);
        assertEq(_field(id, OFF_LAST_ACTIVE, 24), 10);
        _setRequestedFixtureDay(21);

        vm.recordLogs();
        bytes memory ret = _as(address(parimutuel), abi.encodeCall(quests.recordGrowthBet, (id, game.currentLvl(), 50)));
        assertEq(abi.decode(ret, (uint256)), 50);
        assertEq(_countTopic(vm.getRecordedLogs(), E_RESET, id), 1, "the lapsed streak reset");
        assertEq(_field(id, OFF_STREAK, 16), 1, "reset, then the participation point");
        assertEq(_field(id, OFF_LAST_SYNC, 24), 21);
    }

    /// @dev An afking account's bet in the same window feeds the run's streak base once, and the manual streak
    ///      stays dormant.
    function test_GrowthBetBetweenRequestAndRollFeedsAfkingRun() public {
        address p = makeAddr("growthWindowAfking");
        uint32 id = _giveWalletId(p);
        _setDaily(20, QT_DEG_ETH);
        _setRequestedFixtureDay(21);
        vm.store(
            address(quests),
            _stateSlot(id),
            bytes32(_qs(id) | (uint256(20) << (OFF_AFKING_SINCE * 8)))
        );
        vm.mockCall(address(game), abi.encodeWithSelector(game.recordAfkingSecondary_g3316.selector), "");
        vm.expectCall(address(game), abi.encodeCall(game.recordAfkingSecondary_g3316, (id, 1)), 1);

        bytes memory ret = _as(address(parimutuel), abi.encodeCall(quests.recordGrowthBet, (id, game.currentLvl(), 50)));
        assertEq(abi.decode(ret, (uint256)), 50);
        assertEq(_field(id, OFF_LAST_SYNC, 24), 21, "synced on the Game day");
        assertEq(_field(id, OFF_STREAK, 16), 0, "manual streak dormant while afking");
    }

    /// @dev A bet on an account with no reset anchor anchors it on the day before the bet, so the bet day itself
    ///      still needs a primary: with none on day 20, day 21 bills one missed day, the views read 0 and the next
    ///      sync resets the stored streak.
    function test_GrowthBetWithoutAnchorLapsesWhenBetDayHasNoPrimary() public {
        address p = makeAddr("growthNoAnchor");
        uint32 id = _giveWalletId(p);
        _eligible(p, false, 5);
        _setDaily(20, QT_DEG_ETH);
        assertEq(_field(id, OFF_LAST_ACTIVE, 24), 0, "no anchor");
        assertEq(_field(id, OFF_STREAK, 16), 0);
        assertEq(_field(id, OFF_SHIELD, 8), 0, "no shields");

        bytes memory ret = _as(address(parimutuel), abi.encodeCall(quests.recordGrowthBet, (id, game.currentLvl(), 50)));
        assertEq(abi.decode(ret, (uint256)), 50);
        assertEq(_field(id, OFF_STREAK, 16), 1, "bet credited the participation point");
        assertEq(_field(id, OFF_LAST_ACTIVE, 24), 19, "anchored the day before the bet");

        _setDaily(21, QT_DEG_ETH);
        assertEq(quests.getPlayerQuestView(id).baseStreak, 0, "view: bet day missed");
        assertEq(quests.effectiveBaseStreak(id), 0, "effective streak lapsed");
        (uint32 eff,) = quests.effectiveBaseStreakAndAfking_g1521(id, 21);
        assertEq(eff, 0, "game-side streak lapsed");

        vm.recordLogs();
        _primary(id);
        assertEq(_countTopic(vm.getRecordedLogs(), E_RESET, id), 1, "the sync reset the streak");
        assertEq(_field(id, OFF_STREAK, 16), 1, "reset, then the day's primary");
        assertEq(_field(id, OFF_LAST_SYNC, 24), 21);
        assertEq(_field(id, OFF_LAST_ACTIVE, 24), 21);
    }

    /// @dev Same start, but the primary completes on the bet day: day 21 bills no missed day and the run continues.
    function test_GrowthBetWithoutAnchorKeptByPrimaryOnBetDay() public {
        address p = makeAddr("growthNoAnchorKept");
        uint32 id = _giveWalletId(p);
        _eligible(p, false, 5);
        _setDaily(20, QT_DEG_ETH);

        bytes memory ret = _as(address(parimutuel), abi.encodeCall(quests.recordGrowthBet, (id, game.currentLvl(), 50)));
        assertEq(abi.decode(ret, (uint256)), 50);
        _primary(id);
        assertEq(_field(id, OFF_STREAK, 16), 2, "bet point plus the primary");
        assertEq(_field(id, OFF_LAST_ACTIVE, 24), 20, "primary anchors the bet day");

        _setDaily(21, QT_DEG_ETH);
        assertEq(quests.getPlayerQuestView(id).baseStreak, 2, "view: streak kept");
        assertEq(quests.effectiveBaseStreak(id), 2);
        (uint32 eff,) = quests.effectiveBaseStreakAndAfking_g1521(id, 21);
        assertEq(eff, 2);

        vm.recordLogs();
        _primary(id);
        assertEq(_countTopic(vm.getRecordedLogs(), E_RESET, id), 0, "no streak reset");
        assertEq(_field(id, OFF_STREAK, 16), 3, "the run continues");
    }

    /// @dev A bet never moves an anchor that is already set: after the day-20 primary anchors day 20, a later
    ///      day-20 bet leaves it there, so day 21 bills no missed day and the run continues.
    function test_GrowthBetLeavesExistingAnchor() public {
        address p = makeAddr("growthKeepsAnchor");
        uint32 id = _giveWalletId(p);
        _eligible(p, false, 5);
        _setDaily(20, QT_DEG_ETH);
        _primary(id);
        assertEq(_field(id, OFF_STREAK, 16), 1, "primary credit");
        assertEq(_field(id, OFF_LAST_ACTIVE, 24), 20, "primary anchors day 20");

        bytes memory ret = _as(address(parimutuel), abi.encodeCall(quests.recordGrowthBet, (id, game.currentLvl(), 50)));
        assertEq(abi.decode(ret, (uint256)), 50);
        assertEq(_field(id, OFF_STREAK, 16), 2, "bet credited the participation point");
        assertEq(_field(id, OFF_LAST_ACTIVE, 24), 20, "anchor day unmoved");

        _setDaily(21, QT_DEG_ETH);
        assertEq(quests.getPlayerQuestView(id).baseStreak, 2, "view: no missed day");
        assertEq(quests.effectiveBaseStreak(id), 2);
        (uint32 eff,) = quests.effectiveBaseStreakAndAfking_g1521(id, 21);
        assertEq(eff, 2);

        vm.recordLogs();
        _primary(id);
        assertEq(_countTopic(vm.getRecordedLogs(), E_RESET, id), 0, "no streak reset");
        assertEq(_field(id, OFF_STREAK, 16), 3, "the run continues");
    }

    // =====================================================================
    // 24. Views by ID
    // =====================================================================

    function test_ViewsReadByIdAndDefaultForEmptyIds() public {
        address p = makeAddr("viewer");
        uint32 id = _buy(p);
        (uint32 streak, uint24 lastDay, uint128[2] memory progress, bool[2] memory done) = quests.playerQuestStates(id);
        assertEq(streak, 1);
        assertEq(lastDay, _questDay());
        assertGt(progress[0], 0);
        assertTrue(done[0]);
        (bool s0, bool s1) = quests.questCompletionToday(id);
        assertTrue(s0);
        assertFalse(s1);
        assertEq(bytes4(keccak256("questCompletionToday(uint32)")), quests.questCompletionToday.selector);
        PlayerQuestView memory v = quests.getPlayerQuestView(id);
        assertTrue(v.completed[0]);
        assertEq(v.baseStreak, quests.effectiveBaseStreak(id));
        (uint32 eff, bool afk) = quests.effectiveBaseStreakAndAfking_g1521(id, _fixtureGameDay());
        assertEq(eff, quests.effectiveBaseStreak(id));
        assertFalse(afk);
        _as(address(game), abi.encodeCall(quests.awardQuestStreakShield, (id, 1)));
        (uint8 shields,) = quests.shieldsOf(id);
        assertEq(shields, 1);
        _eligible(p, false, 5);
        (,,,, bool eligible) = quests.getPlayerLevelQuestView(id);
        assertTrue(eligible, "eligibility through the wallet table");

        uint32[4] memory empty = [uint32(0), _nextId(), _nextId() + 1000, type(uint32).max];
        for (uint256 i; i < 4; ++i) _assertEmptyViews(empty[i]);
    }

    function _assertEmptyViews(uint32 id) private view {
        (uint32 streak, uint24 lastDay, uint128[2] memory progress, bool[2] memory done) = quests.playerQuestStates(id);
        assertEq(streak, 0);
        assertEq(lastDay, 0);
        assertEq(progress[0] + progress[1], 0);
        assertFalse(done[0] || done[1]);
        (bool s0, bool s1) = quests.questCompletionToday(id);
        assertFalse(s0 || s1);
        PlayerQuestView memory v = quests.getPlayerQuestView(id);
        assertEq(v.baseStreak, 0);
        assertEq(v.progress[0] + v.progress[1], 0);
        assertEq(quests.effectiveBaseStreak(id), 0);
        (uint32 eff, bool afk) = quests.effectiveBaseStreakAndAfking_g1521(id, _fixtureGameDay());
        assertEq(eff, 0);
        assertFalse(afk);
        (uint8 shields, uint8 high) = quests.shieldsOf(id);
        assertEq(uint256(shields) + high, 0);
        (, uint128 lp,, bool lc, bool le) = quests.getPlayerLevelQuestView(id);
        assertEq(lp, 0);
        assertFalse(lc || le);
    }

    function test_GameActivityScoreReadsTheQuestStreakById() public {
        address p = makeAddr("activityStreak");
        uint32 id = _buy(p);
        (uint256 before, uint32 wid) = game.playerActivityScore(p);
        assertEq(wid, id);
        _as(address(game), abi.encodeCall(quests.awardQuestStreakBonus, (id, 40, game.currentDayView_g542950())));
        // The reward streak is the start-of-day snapshot, so the bonus shows from the next logical
        // day: publish the next quest day and advance the Game day with it (they move together).
        _setDaily(_questDay() + 1, QT_FLIP);
        (uint256 afterBonus,) = game.playerActivityScore(p);
        assertGt(afterBonus, before, "the streak awarded to the ID raises the address's score");
    }

    // =====================================================================
    // Storage roots keyed by uint32
    // =====================================================================

    function test_StorageRootsAreKeyedByUint32Id() public {
        uint32 id = 4_000_000_001;
        _setLevelQuest(QT_FLIP);
        _as(address(coinflip), abi.encodeCall(quests.handleFlip_g217, (id, 100, _fixtureGameDay())));
        assertEq(_field(id, OFF_LAST_SYNC, 24), _questDay(), "questPlayerState at slot 1 keyed uint256(id)");
        uint256 lq = _lq(id);
        assertEq(uint24(lq), uint24(_active() >> 136), "levelQuestPlayerState at slot 2: version");
        assertEq(uint128(lq >> 24), 100, "levelQuestPlayerState at slot 2: progress");
        (uint32 streak,,,) = quests.playerQuestStates(id);
        assertEq(streak, _field(id, OFF_STREAK, 16));
    }

    // =====================================================================
    // 26. Revert-freedom for every handler and caller, whatever the ID
    // =====================================================================

    function _pickId(uint8 pick, uint32 raw) private view returns (uint32) {
        uint256 k = pick % 5;
        if (k == 0) return 0;
        if (k == 1) return type(uint32).max;
        if (k == 2) return _nextId() + (raw % 1000);
        if (k == 3) return 1 + (raw % 3);
        return raw;
    }

    /// forge-config: default.fuzz.runs = 512
    function testFuzz_HandlersNeverRevertForTheirCallers(
        uint32 raw,
        uint8 pick,
        uint256 amount,
        uint8 levelType,
        uint8 dailyType,
        bool afk
    ) public {
        uint32 id = _pickId(pick, raw);
        amount = bound(amount, 0, 1e24);
        uint24 wallDay = uint24(game.currentDayView_g542950());
        _setLevelQuest(uint8(bound(levelType, 1, 11)));
        _setDaily(_questDay(), uint8(bound(dailyType, 2, 10)));
        if (afk) _as(address(game), abi.encodeCall(quests.beginAfking, (id, wallDay)));
        _as(address(coinflip), abi.encodeCall(quests.handleFlip_g217, (id, amount, _fixtureGameDay())));
        _as(address(coin), abi.encodeCall(quests.handleDecimator, (id, amount)));
        _as(address(affiliate), abi.encodeCall(quests.handleAffiliate_g2566281, (id, amount, _fixtureGameDay())));
        _as(address(game), abi.encodeCall(quests.handleDegenerette_g3, (id, amount, amount & 1 == 0, price, _fixtureGameDay())));
        _as(
            address(game),
            abi.encodeCall(quests.handlePurchase_g23478, (_fixtureGameDay(), id, amount % 10 ether, uint32(amount % 50), amount % 5 ether, price, price))
        );
        _as(
            address(game),
            abi.encodeCall(
                quests.handleFoilPurchase, (id, amount % 10 ether, uint32(amount % 50), amount % 5 ether, price, price)
            )
        );
        _as(address(game), abi.encodeCall(quests.awardQuestStreakBonus, (id, uint16(amount), wallDay)));
        _as(address(coin), abi.encodeCall(quests.recordCrapsAction_g14623, (id, uint8(amount) & 0x1F)));
        _as(address(game), abi.encodeCall(quests.awardQuestStreakShield, (id, uint16(amount >> 16))));
        _as(
            address(parimutuel),
            abi.encodeCall(quests.recordGrowthBet, (id, game.currentLvl(), amount % 1e6))
        );
        _as(address(game), abi.encodeCall(quests.finalizeAfking, (id, uint24(amount), wallDay - 1)));
        _as(address(game), abi.encodeCall(quests.beginAfking, (id, wallDay)));
        _as(address(game), abi.encodeCall(quests.finalizeAfking, (id, uint24(amount >> 24), wallDay)));
    }
}
