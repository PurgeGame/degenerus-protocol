// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {CoinflipStakeSetter} from "../helpers/CoinflipStakeSetter.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {RngTags} from "../../contracts/libraries/RngTags.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {DegenerusGameLens} from "../../contracts/DegenerusGameLens.sol";

/// @dev The production Coinflip with a read of one stake lane.
contract StakeLaneProbe is CoinflipStakeSetter {
    function stakeLane(uint24 day, uint32 id) external view returns (uint256) {
        return _flipStake(day, id);
    }
}

/// @title FlipCreditAfterDailyRequest -- FLIP credits after a daily request land on the next day.
/// @notice Purchases through an affiliate code, a pass top-up, a lazy pass, a WWXRP draw claim and a
///         FLIP wager credit FLIP to the buyer and to the code's owner. After a daily request every
///         such credit sits in the stake ring of the day after the requested one; the requested
///         day's stakes, its coinflip result, every claim of it (the code owner's uplines included)
///         and every protocol log of the day equal the twin without the actions, up to the
///         certification of the daily read cohort (the pool snapshot compared on its day word, the
///         coinflip stake updates without their amounts). After it, every extra log is a named
///         record of an account the doors used. The entries the doors make after the request are
///         resolved by a later request's word, never by the daily word. The deity pass and the lazy
///         pass are closed under the daily lock and the growth market is closed outside a jackpot
///         phase; each refusal is pinned to its selector. A second test covers the growth bet in a
///         jackpot phase.
contract FlipCreditAfterDailyRequest is DeployProtocol {
    bytes32 private constant CODE = bytes32("FLIPCREDIT");
    bytes32 private constant MINER_WORK_SIG = keccak256("MinerWork(address,uint8,uint256,uint256)");
    bytes32 private constant TRAITS_GENERATED_SIG = keccak256("TraitsGenerated(uint32,uint256,uint32)");
    bytes32 private constant SNAPSHOT_SIG = keccak256("PrizePoolDailySnapshot(uint256,uint256,uint256,uint256,uint256,uint256,uint24)");
    bytes32 private constant MINER_BOUNTY_SIG = keccak256("MinerBounty(uint8,address,uint256)");
    bytes32 private constant DEGENERETTE_BET_SIG = keccak256("DegeneretteBetPlaced(uint32,uint32,uint64,uint256)");
    bytes32 private constant BET_PLACED_SIG = keccak256("BetPlaced(uint32,uint24,bool,uint256)");
    bytes32 private constant DRAW_CLAIMED_SIG = keccak256("DrawClaimed(uint24,uint32,bool,uint256,uint8,uint32)");

    error NoWork();
    error RngNotReady();

    // Lanes read for every account the doors touch.
    uint256 private constant LANES = 7;
    uint256 private constant L_OWNER = 0;
    uint256 private constant L_BUYER = 1;
    uint256 private constant L_HOLDER = 2;
    uint256 private constant L_BETTOR = 3;
    uint256 private constant L_LAZY0 = 4;
    uint256 private constant L_LAZY1 = 5;
    uint256 private constant L_WX = 6;

    // Doors.
    uint256 private constant D_PURCHASE = 0;
    uint256 private constant D_TOPUP = 1;
    uint256 private constant D_BET = 2;
    uint256 private constant D_LAZY = 3;
    uint256 private constant D_WWXRP_CLAIM = 4;
    uint256 private constant D_DEITY = 5;
    uint256 private constant D_PLACEBET = 6;
    uint256 private constant DOORS = 7;

    address private owner = address(0xAF111);
    address private buyer = address(0xB0B0);
    address private holder = address(0xA0A0);
    address private bettor = address(0xBE77);
    address private lazy0 = address(0x1A2B);
    address private lazy1 = address(0x1A2C);
    address private deityBuyer = address(0xDE17);
    address private wx = address(0x77AA);
    uint32 private ownerId;
    uint32 private buyerId;
    uint32 private holderId;
    uint32 private bettorId;
    uint32 private lazy0Id;
    uint32 private lazy1Id;
    uint32 private wxId;
    DegenerusGameLens private lens;

    /// @dev WWXRP participation days: p0 is claimable before the word of the requested day, p1
    ///      only once that word exists.
    uint24 private p0;
    uint24 private p1;
    uint24 private reqDay;
    /// @dev The daily request's VRF id.
    uint256 private dailyReqId;
    /// @dev The word that answers a request issued after the daily session.
    uint256 private laterWord = 777;
    /// @dev Set by the attribution runs to leave the WWXRP claims out.
    bool private skipClaims;

    /// @dev Calls that landed (true) by door and window (0 after the request, 1 after the word, 2
    ///      between mining calls).
    bool[3][DOORS] private landed;
    /// @dev Pinned refusals seen by door and window.
    bool[3][DOORS] private refused;
    /// @dev Set while the second WWXRP day still waits for its word to be applied by mining.
    bool private claimBetween;

    function setUp() public {
        _deployProtocol();
        lens = new DegenerusGameLens();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        mockVRF.fundSubscription(1, 1_000 ether);
        vm.deal(buyer, 1_000 ether);
        vm.deal(holder, 1_000 ether);
        vm.deal(bettor, 1_000 ether);
        vm.deal(lazy0, 10 ether);
        vm.deal(lazy1, 10 ether);
        vm.deal(deityBuyer, 1_000 ether);
        ownerId = _giveWalletId(owner);
        buyerId = _giveWalletId(buyer);
        holderId = _giveWalletId(holder);
        bettorId = _giveWalletId(bettor);
        lazy0Id = _giveWalletId(lazy0);
        lazy1Id = _giveWalletId(lazy1);
        wxId = _giveWalletId(wx);
        vm.prank(owner);
        affiliate.createAffiliateCode(CODE, 10);
        // The holder owns a whale pass (so a top-up reuses its lanes) and the bettor holds FLIP.
        vm.prank(holder);
        game.purchaseWhalePass{value: 100 ether}(0, 1, CODE);
        vm.prank(address(game));
        coin.mintForGame_g152734(bettor, 100_000 ether);
        vm.prank(address(game));
        wwxrp.mintPrize(wx, 10_000);
        _complete();

        // Two WWXRP draw entries of one wallet, on two consecutive days. The day after the first
        // gets a word that makes the first entry the BIG winner, so that day's claim is open
        // before the next request's word.
        p0 = game.currentDayView_g542950();
        vm.prank(wx);
        wwxrp.enterDraw(0, 100);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _toRequest();
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), _prizeWord(p0));
        _complete();
        p1 = game.currentDayView_g542950();
        assertEq(p1, p0 + 1, "fixture: consecutive participation days");
        vm.prank(wx);
        wwxrp.enterDraw(0, 100);
    }

    function test_FlipCreditAfterDailyRequest() public {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _toRequest();
        assertTrue(game.rngLocked(), "the daily request is out");
        uint24 day = coinflip.requestedDailyIdx();
        reqDay = day;
        dailyReqId = mockVRF.lastRequestId();
        assertEq(day, p1 + 1, "the request is the day after the second entry");
        uint256 word = _prizeWord(p1);
        uint256[LANES] memory before = _lanes(day);
        uint256[LANES] memory next = _lanes(day + 1);
        laterWord = 777;
        uint256 snap = vm.snapshotState();

        // Twin A: nothing happens.
        vm.recordLogs();
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), word);
        _fold(bytes32(0), vm.getRecordedLogs());
        _finishAll(bytes32(0));
        bytes32 quiet = _day(day);
        Trace memory quietTrace = _takeTrace();
        {
            (bool wxAvail, bool wxPrize,,,,, bool wxClaimed) = wwxrp.previewOutcome(p1);
            assertTrue(wxAvail && wxPrize && !wxClaimed, "fixture: the second WWXRP day has an unclaimed prize");
        }

        // Twin B: the actions land before the word and after it.
        assertTrue(vm.revertToState(snap));
        delete landed;
        delete refused;
        _resetTrace();
        _actions(0);
        assertEq(keccak256(abi.encode(_lanes(day))), keccak256(abi.encode(before)), "the requested day's stakes are unchanged");
        uint256[LANES] memory later = _lanes(day + 1);
        assertGt(later[L_OWNER], next[L_OWNER], "the code owner's credit landed on the next day");
        assertGt(later[L_BUYER], next[L_BUYER], "the buyer's kickback landed on the next day");
        assertGt(later[L_HOLDER], next[L_HOLDER], "the top-up's kickback landed on the next day");
        assertEq(later[L_BETTOR], next[L_BETTOR], "the FLIP bettor's lane holds no credit");
        assertEq(later[L_LAZY0] + later[L_LAZY1], next[L_LAZY0] + next[L_LAZY1], "the refused lazy passes credited nothing");
        assertGt(later[L_WX], next[L_WX], "the WWXRP prize landed on the next day");
        vm.recordLogs();
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), word);
        _fold(bytes32(0), vm.getRecordedLogs());
        _actions(1);
        assertEq(keccak256(abi.encode(_lanes(day))), keccak256(abi.encode(before)), "stakes stay unchanged after the word");
        _finishAll(bytes32(0));
        assertEq(_day(day), quiet, "the requested day's result, claims and stakes equal the twin");
        _assertDailySession(quietTrace);
        _assertLaterSession(quietTrace);

        // Each door landed (or was refused with its pinned selector) in each window.
        for (uint256 w; w < 2; ++w) {
            assertTrue(landed[D_PURCHASE][w], "the purchase landed");
            assertTrue(landed[D_TOPUP][w], "the whale top-up landed");
            assertTrue(landed[D_BET][w], "the FLIP bet landed");
            assertTrue(refused[D_LAZY][w], "the lazy pass was refused with RngLocked");
            assertTrue(refused[D_DEITY][w], "the deity pass was refused with RngLocked");
            assertTrue(refused[D_PLACEBET][w], "placeBet was refused with MarketClosed");
        }
        assertTrue(landed[D_WWXRP_CLAIM][0], "the first WWXRP day's claim landed before the word");
        assertTrue(refused[D_WWXRP_CLAIM][0], "the second WWXRP day was refused before its word existed");
        assertTrue(refused[D_WWXRP_CLAIM][1], "the first WWXRP day was refused once paid");
        assertTrue(landed[D_WWXRP_CLAIM][1] || landed[D_WWXRP_CLAIM][2], "the second WWXRP day's claim landed after the word");
        assertFalse(claimBetween, "the second day's claim was made");
    }

    /// @dev Window 0 is after the request and before the word, window 1 after the word.
    function _actions(uint256 w) private {
        uint24 nextDay = reqDay + 1;

        // Purchase through the affiliate code: the code owner and the buyer are credited.
        uint256[LANES] memory a = _lanes(nextDay);
        vm.prank(buyer);
        game.purchaseOrderFor{value: 1.01 ether}(
            0, 400, BoxOrderLib.boCustomFloor(1 ether), CODE, MintPaymentKind.DirectEth, false);
        uint256[LANES] memory b = _lanes(nextDay);
        assertGt(b[L_BUYER] + b[L_OWNER], a[L_BUYER] + a[L_OWNER], "the purchase credited the next day");
        landed[D_PURCHASE][w] = true;

        // Whale pass top-up by the holder.
        a = b;
        vm.prank(holder);
        (bool ok, bytes memory err) = address(game).call{value: 100 ether}(
            abi.encodeWithSignature("purchaseWhalePass(uint32,uint256,bytes32)", uint32(0), uint256(1), CODE));
        assertTrue(ok, string(abi.encodePacked("the whale top-up call succeeds ", _sel(err))));
        b = _lanes(nextDay);
        assertGt(b[L_HOLDER], a[L_HOLDER], "the top-up credited the holder on the next day");
        landed[D_TOPUP][w] = true;

        // FLIP wager by the bettor.
        a = b;
        uint256 flipHeld = coin.balanceOf(bettor);
        vm.recordLogs();
        vm.prank(bettor);
        (ok, err) = address(game).call(
            abi.encodeWithSignature("betDegenerette(uint32,uint8,uint128,uint8,uint8)", uint32(0), uint8(1), uint128(1_000), uint8(1), uint8(5)));
        assertTrue(ok, string(abi.encodePacked("the FLIP bet call succeeds ", _sel(err))));
        assertTrue(_sawGameLog(DEGENERETTE_BET_SIG), "the bet emitted DegeneretteBetPlaced");
        assertLt(coin.balanceOf(bettor), flipHeld, "the bet burned the bettor's FLIP");
        b = _lanes(nextDay);
        assertEq(b[L_BETTOR], a[L_BETTOR], "a FLIP wager burns FLIP and credits no stake");
        landed[D_BET][w] = true;

        // Lazy pass by a fresh account per window: its entries reach levels that need new
        // far-future tickets, which the daily lock refuses.
        a = b;
        address lazy = w == 0 ? lazy0 : lazy1;
        uint32 lazyId = w == 0 ? lazy0Id : lazy1Id;
        uint256 lazyWord = game.mintPackedOfId_g5372(lazyId);
        vm.prank(lazy);
        (ok, err) = address(game).call{value: 0.24 ether}(
            abi.encodeWithSignature("purchaseLazyPass(uint32,bytes32)", uint32(0), CODE));
        assertFalse(ok, "the lazy pass is refused under the daily lock");
        assertEq(bytes4(err), bytes4(keccak256("RngLocked()")), "the lazy pass is refused with RngLocked");
        assertEq(game.mintPackedOfId_g5372(lazyId), lazyWord, "no lazy pass was recorded on the account");
        b = _lanes(nextDay);
        assertEq(keccak256(abi.encode(b)), keccak256(abi.encode(a)), "the refused lazy pass credited nothing");
        refused[D_LAZY][w] = true;

        // WWXRP draw claim: the first day's word is known from the start; the second day's word
        // is applied by the first mining call after the delivery.
        a = b;
        if (!skipClaims) _claimWwxrp(w);
        b = _lanes(nextDay);

        // Deity pass: closed under the daily lock.
        require(game.rngLocked(), "harness: the daily lock is set");
        vm.prank(deityBuyer);
        (ok, err) = address(game).call{value: 100 ether}(
            abi.encodeWithSignature("purchaseDeityPass(uint32,uint8,bytes32)", uint32(0), uint8(3), CODE));
        assertFalse(ok, "the deity pass is refused under the daily lock");
        assertEq(bytes4(err), bytes4(keccak256("RngLocked()")), "the deity pass is refused with RngLocked");
        assertFalse(game.hasDeityPass(deityBuyer), "no deity pass was granted");
        refused[D_DEITY][w] = true;

        // Growth market bet: closed outside a jackpot phase.
        vm.prank(bettor);
        (ok, err) = address(parimutuel).call(abi.encodeWithSignature("placeBet(uint32,bool)", uint32(0), true));
        assertFalse(ok, "placeBet is refused outside a jackpot phase");
        assertEq(bytes4(err), bytes4(keccak256("MarketClosed()")), "placeBet is refused with MarketClosed");
        refused[D_PLACEBET][w] = true;
        vm.getRecordedLogs();
    }

    /// @dev Window 0 claims the first WWXRP day and is refused on the second (its word does not
    ///      exist yet). Window 1 is refused on the first (already paid); the second day is claimed
    ///      at once when its word is already applied, and otherwise refused with WordUnavailable
    ///      and claimed between mining calls.
    function _claimWwxrp(uint256 w) private {
        uint256 lane = _lanes(reqDay + 1)[L_WX];
        if (w == 0) {
            _expectClaim(p0, 0);
            assertGt(_lanes(reqDay + 1)[L_WX], lane, "the first day's prize credited the winner on the next day");
            _expectClaimRefused(p1, bytes4(keccak256("WordUnavailable()")), 0);
        } else {
            _expectClaimRefused(p0, bytes4(keccak256("AlreadyClaimed()")), 1);
            if (game.rngWordForDay(reqDay) != 0) {
                _expectClaim(p1, 1);
                assertGt(_lanes(reqDay + 1)[L_WX], lane, "the second day's prize credited the winner on the next day");
            } else {
                _expectClaimRefused(p1, bytes4(keccak256("WordUnavailable()")), 1);
                claimBetween = true;
            }
        }
    }

    function _expectClaim(uint24 pday, uint256 window) private {
        (bool found, uint32 index, uint32 winnerId) = wwxrp.findWinningEntry(pday);
        assertTrue(found && winnerId == wxId, "the day's winner is the entrant");
        vm.recordLogs();
        (bool ok, bytes memory err) = address(wwxrp).call(abi.encodeWithSignature("claim(uint24,uint32)", pday, index));
        assertTrue(ok, string(abi.encodePacked("the WWXRP claim call succeeds ", _sel(err))));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool saw;
        for (uint256 j; j < logs.length; ++j) {
            if (logs[j].emitter == address(wwxrp) && logs[j].topics[0] == DRAW_CLAIMED_SIG) saw = true;
        }
        assertTrue(saw, "the claim emitted DrawClaimed");
        landed[D_WWXRP_CLAIM][window] = true;
    }

    function _expectClaimRefused(uint24 pday, bytes4 selector, uint256 window) private {
        (bool ok, bytes memory err) = address(wwxrp).call(abi.encodeWithSignature("claim(uint24,uint32)", pday, uint32(0)));
        assertFalse(ok, "the claim is refused");
        assertEq(bytes4(err), selector, "the claim is refused with its pinned selector");
        refused[D_WWXRP_CLAIM][window] = true;
    }

    function _sawGameLog(bytes32 sig) private returns (bool saw) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 j; j < logs.length; ++j) {
            if (logs[j].emitter == address(game) && logs[j].topics.length != 0 && logs[j].topics[0] == sig) saw = true;
        }
    }

    function _sel(bytes memory err) private pure returns (string memory) {
        return err.length >= 4 ? _hex4(bytes4(err)) : "(no data)";
    }

    function _hex4(bytes4 b) private pure returns (string memory out) {
        bytes memory h = "0123456789abcdef";
        bytes memory r = new bytes(8);
        for (uint256 i; i < 4; ++i) {
            r[2 * i] = h[uint8(b[i]) >> 4];
            r[2 * i + 1] = h[uint8(b[i]) & 15];
        }
        return string(r);
    }

    function _lanes(uint24 day) private returns (uint256[LANES] memory v) {
        bytes memory code = address(coinflip).code;
        vm.etch(address(coinflip), type(StakeLaneProbe).runtimeCode);
        StakeLaneProbe probe = StakeLaneProbe(address(coinflip));
        v[L_OWNER] = probe.stakeLane(day, ownerId);
        v[L_BUYER] = probe.stakeLane(day, buyerId);
        v[L_HOLDER] = probe.stakeLane(day, holderId);
        v[L_BETTOR] = probe.stakeLane(day, bettorId);
        v[L_LAZY0] = probe.stakeLane(day, lazy0Id);
        v[L_LAZY1] = probe.stakeLane(day, lazy1Id);
        v[L_WX] = probe.stakeLane(day, wxId);
        vm.etch(address(coinflip), code);
    }

    /// @dev The requested day's result and every claim of it, once the day is complete.
    function _day(uint24 day) private view returns (bytes32 h) {
        (uint16 reward, bool win) = coinflip.getCoinflipDayResult(day);
        h = keccak256(abi.encode(reward, win));
        address[7] memory who = [owner, buyer, holder, bettor, lazy0, lazy1, wx];
        for (uint256 i; i < 7; ++i) h = keccak256(abi.encode(h, coinflip.previewClaimCoinflips(who[i])));
        // The code owner's uplines, which the purchases' affiliate shares also credit.
        (uint32 up1, uint32 up2,) = affiliate.referrerIdsById(ownerId);
        uint32[2] memory ups = [up1, up2];
        for (uint256 k; k < 2; ++k) {
            if (ups[k] != 0) h = keccak256(abi.encode(h, ups[k], coinflip.previewClaimCoinflipsById(ups[k])));
        }
    }

    /// @dev Protocol logs by identity: emitter, every topic and data word, dropping the mining
    ///      crank's own bounty records.
    function _fold(bytes32 digest, Vm.Log[] memory logs) private returns (bytes32) {
        for (uint256 j; j < logs.length; ++j) {
            Vm.Log memory l = logs[j];
            if (!_isProtocol(l.emitter) || l.topics.length == 0) continue;
            bool fromGame = l.emitter == address(game);
            if (fromGame && (l.topics[0] == MINER_WORK_SIG || l.topics[0] == MINER_BOUNTY_SIG)) continue;
            bytes memory data = l.data;
            // The pool snapshot's six amount words move with the doors' ETH; its day word is
            // compared.
            if (fromGame && l.topics[0] == SNAPSHOT_SIG) {
                bytes32 dayWord;
                assembly ("memory-safe") { dayWord := mload(add(data, 224)) }
                data = abi.encode(dayWord);
            }
            if (!fromGame) data = _zeroWords(data, _otherAmountMask(l.emitter, l.topics[0]));
            bytes32 h = keccak256(abi.encode(l.emitter, l.topics, data));
            digest = keccak256(abi.encode(digest, h));
            _trail.push(h);
            _heads.push(l.topics[0]);
            _tops.push(keccak256(abi.encode(l.topics)));
            _t1.push(l.topics.length > 1 ? l.topics[1] : bytes32(0));
            _t2.push(l.topics.length > 2 ? l.topics[2] : bytes32(0));
            _datas.push(l.data);
            _emitters.push(l.emitter);
        }
        return digest;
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

    function _zeroWords(bytes memory data, uint256 mask) private pure returns (bytes memory kept) {
        kept = bytes.concat(data);
        for (uint256 w; (w + 1) * 32 <= kept.length && w < 8; ++w) {
            if (mask & (uint256(1) << w) == 0) continue;
            assembly ("memory-safe") { mstore(add(add(kept, 32), mul(w, 32)), 0) }
        }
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

    bytes32[] private _trail;
    bytes32[] private _heads;
    bytes32[] private _tops;
    bytes32[] private _t1;
    bytes32[] private _t2;
    bytes[] private _datas;
    address[] private _emitters;
    /// @dev Log count (plus one) when a request issued after the doors was answered.
    uint256 private _staleAt;
    /// @dev Number of folded logs when the daily read cohort was first seen certified.
    uint256 private _certLen;

    struct Trace {
        bytes32[] trail;
        bytes32[] heads;
        bytes32[] tops;
        bytes32[] t1;
        bytes[] datas;
        address[] emitters;
        uint256 cert;
        uint256 staleAt;
        /// @dev Trait entries held by the buyer and the holder at level 1 after the run.
        bytes32[2] traits;
    }

    function _takeTrace() private view returns (Trace memory t) {
        t.trail = _trail;
        t.heads = _heads;
        t.tops = _tops;
        t.t1 = _t1;
        t.datas = _datas;
        t.emitters = _emitters;
        t.cert = _certLen;
        t.staleAt = _staleAt;
    }

    function _resetTrace() private {
        delete _trail;
        delete _heads;
        delete _tops;
        delete _t1;
        delete _t2;
        delete _datas;
        delete _emitters;
        _certLen = 0;
        _staleAt = 0;
    }

    /// @dev Crank until the day is complete, folding the Game logs of every mining call. A refused
    ///      call must be the no-work or not-ready answer.
    function _finish(bytes32 digest) private returns (bytes32) {
        for (uint256 i; i < 300; ++i) {
            if (claimBetween && game.rngWordForDay(reqDay) != 0) {
                claimBetween = false;
                uint256 lane = _lanes(reqDay + 1)[L_WX];
                _expectClaim(p1, 2);
                assertGt(_lanes(reqDay + 1)[L_WX], lane, "the second day's prize credited the winner on the next day");
            }
            if (_certLen == 0 && game.rngComplete()) _certLen = _trail.length + 1;
            if (game.rngComplete() && !game.advanceDue() && !game.rngLocked()) return digest;
            _answerStale();
            vm.recordLogs();
            (bool ok, bytes memory err) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            digest = _fold(digest, vm.getRecordedLogs());
            if (!ok) {
                bytes4 sel = bytes4(err);
                assertTrue(sel == NoWork.selector || sel == RngNotReady.selector, "mineRun refused with an unexpected error");
            }
        }
        revert("harness: the day did not finish");
    }

    /// @dev The daily session is every log up to the first observation of the certified read
    ///      cohort. Both twins have the same count and every log equal, the pool snapshot compared
    ///      on its topic and day word.
    function _assertDailySession(Trace memory q) private {
        assertTrue(q.cert != 0 && _certLen != 0, "the daily read cohort was certified in both twins");
        assertGt(q.cert, 1, "the daily session has logs");
        assertEq(_certLen, q.cert, "the daily session has the same number of logs in both twins");
        for (uint256 i; i + 1 < q.cert; ++i) {
            assertEq(_trail[i], q.trail[i], "a log of the daily session equals the quiet twin's");
            assertEq(_heads[i], q.heads[i], "the daily session has the same events in order");
        }
    }

    /// @dev After the certification a later request is answered with a word chosen after the doors.
    ///      Every log of that session in the quiet twin appears in the written twin, in order; every
    ///      other log of the written twin names an account the doors used.
    function _assertLaterSession(Trace memory q) private {
        uint256 j = _certLen - 1;
        for (uint256 i = q.cert - 1; i < q.trail.length; ++i) {
            while (j < _trail.length && _trail[j] != q.trail[i]) {
                _assertDoorLog(j);
                ++j;
            }
            assertLt(j, _trail.length, "the quiet twin's later-session log appears in the written twin");
            ++j;
        }
        for (; j < _trail.length; ++j) _assertDoorLog(j);
    }

    /// @dev An extra later-session log is one of the records the doors' entries make for their
    ///      own account: the account is its first topic (an sDGNRS transfer's or pool transfer's
    ///      recipient is its second).
    function _assertDoorLog(uint256 j) private {
        emit log_named_address("extra later-session log emitter", _emitters[j]);
        emit log_named_bytes32("extra later-session log event", _heads[j]);
        if (
            _emitters[j] == ContractAddresses.SDGNRS
                && (_heads[j] == keccak256("Transfer(address,address,uint256)")
                    || _heads[j] == keccak256("PoolTransfer(uint8,address,uint256)"))
        ) {
            address to = address(uint160(uint256(_t2[j])));
            assertTrue(to == buyer || to == holder || to == bettor, "an extra sDGNRS transfer pays an account the doors used");
            return;
        }
        uint256 who = uint256(_t1[j]);
        assertTrue(
            who == buyerId || who == holderId || who == bettorId,
            "an extra later-session log belongs to an account the doors used"
        );
        assertTrue(_doorEvent(_emitters[j], _heads[j]), "an extra later-session log is a door account's record");
    }

    /// @dev The records the doors' entries make for their own account in the later session.
    function _doorEvent(address emitter, bytes32 head) private view returns (bool) {
        if (emitter == address(game)) {
            return head == TRAITS_GENERATED_SIG || head == keccak256("BoxSpin(uint32,uint64,uint256,uint256,uint256)")
                || head == keccak256("LootBoxOpened(uint32,uint48,uint256,uint24,uint32,uint256,bool)")
                || head == keccak256("LootBoxReward(uint32,uint8,uint256,uint256)")
                || head == keccak256("PlayerCredited(uint32,uint256)")
                || head == keccak256("LootBoxDgnrsBatch(uint32,uint256,uint256)")
                || head == keccak256("EntriesQueued(uint32,uint24,uint32)")
                || head == keccak256("EntriesQueuedScaled(uint32,uint24,uint32)")
                || head == keccak256("DegeneretteResolved(uint32,uint32,uint64,uint256,uint32,bytes)");
        }
        if (emitter == ContractAddresses.WWXRP) return head == keccak256("PrizeCredited(uint32,uint256,uint256)");
        if (emitter == ContractAddresses.COINFLIP) {
            return head == keccak256("CoinflipStakeUpdated(uint32,uint24,uint256,uint256)")
                || head == keccak256("CoinflipClaimState(uint32,uint128,uint128,uint24)");
        }
        return false;
    }

    /// @dev Crank one engine checkpoint at a time to quiescence, folding the Game logs of every
    ///      call. A request issued after the doors is answered (word 777) as it appears; the log
    ///      indexes of the daily certification and of that answer are kept.
    function _finishAll(bytes32 digest) private returns (bytes32) {
        for (uint256 i; i < 300; ++i) {
            if (claimBetween && game.rngWordForDay(reqDay) != 0) {
                claimBetween = false;
                uint256 lane = _lanes(reqDay + 1)[L_WX];
                _expectClaim(p1, 2);
                assertGt(_lanes(reqDay + 1)[L_WX], lane, "the second day's prize credited the winner on the next day");
            }
            if (_certLen == 0 && game.rngComplete()) _certLen = _trail.length + 1;
            uint256 id = mockVRF.lastRequestId();
            (,, bool fulfilled) = mockVRF.pendingRequests(id);
            if (id != 0 && !fulfilled && !game.rngLocked() && _certLen != 0) {
                assertTrue(id != dailyReqId, "the later request is not the daily request");
                if (_staleAt == 0) _staleAt = _trail.length + 1;
                vm.recordLogs();
                mockVRF.fulfillRandomWords(id, laterWord);
                digest = _fold(digest, vm.getRecordedLogs());
            }
            vm.recordLogs();
            (bool ok, bytes memory err) = _mineOneCheckpoint();
            digest = _fold(digest, vm.getRecordedLogs());
            if (!ok) {
                bytes4 sel = bytes4(err);
                assertTrue(sel == NoWork.selector || sel == RngNotReady.selector, "mineRun refused with an unexpected error");
                if (game.nextMinerAction() == 0) return digest;
            }
        }
        revert("harness: the day did not quiesce");
    }

    function _mineOneCheckpoint() private returns (bool ok, bytes memory err) {
        for (uint256 g = 1_000_000; g <= 16_750_000; g += 250_000) {
            (ok, err) = address(game).call{gas: g}(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (ok) return (true, "");
            bytes4 sel = bytes4(err);
            if (sel == NoWork.selector || sel == RngNotReady.selector) return (false, err);
        }
    }

    /// @dev A word that opens the BIG prize gate and whose winning bucket holds the wallet's entry
    ///      for participation day `pday`.
    function _prizeWord(uint24 pday) private view returns (uint256 w) {
        return _prizeWordFrom(pday, uint256(keccak256(abi.encode(pday, "flipcredit"))) | 2);
    }

    /// @dev The next such word after `after`.
    function _prizeWordAfter(uint24 pday, uint256 after_) private view returns (uint256) {
        return _prizeWordFrom(pday, after_ + 1);
    }

    function _prizeWordFrom(uint24 pday, uint256 start) private view returns (uint256 w) {
        uint8 want = wwxrp.bucketOf(pday, wxId);
        for (w = start; ; ++w) {
            if (uint256(keccak256(abi.encode(RngTags.WWXRP_BIG, w))) % 365 != 0) continue;
            if (uint256(keccak256(abi.encode(RngTags.WWXRP_BUCKET, w))) % 10 == want) return w;
        }
    }

    function _toRequest() private {
        for (uint256 i; i < 300 && !game.rngLocked(); ++i) {
            _answerStale();
            game.mineRun(type(uint32).max);
        }
        assertTrue(game.rngLocked(), "the daily request is out");
    }

    function _answerStale() private {
        uint256 id = mockVRF.lastRequestId();
        if (id == 0) return;
        (,, bool fulfilled) = mockVRF.pendingRequests(id);
        if (!fulfilled && !game.rngLocked()) mockVRF.fulfillRandomWords(id, 777);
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

    // ------------------------------------------------------------------------------------------
    // Attribution of the later session's logs
    // ------------------------------------------------------------------------------------------

    /// The same request is run six times with the doors acting after it: with the daily word D
    /// and the later word 777 (run 1), with only the later word changed to 778 (run 2), with
    /// another daily word D' that meets the same WWXRP constraints (run 3), and with the doors only
    /// after the word was delivered (run 4), also with D' (run 5) and with 778 (run 6). Every log
    /// the doors' entries produce in the later session, and every trait entry their batches
    /// generate, is the same under another daily word (each run's door logs found in the other)
    /// and changes with the later word, in the run with both windows and in the run with the doors
    /// only after the word was delivered.
    function test_AttributionOfTheLaterSessionLogs() public {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _toRequest();
        reqDay = coinflip.requestedDailyIdx();
        dailyReqId = mockVRF.lastRequestId();
        uint256 d1 = _prizeWord(p1);
        uint256 d2 = _prizeWordAfter(p1, d1);
        uint256 snap = vm.snapshotState();
        uint256[6] memory dailyWords = [d1, d1, d2, d1, d2, d1];
        uint256[6] memory laterWords = [uint256(777), 778, 777, 777, 777, 778];
        uint8[6] memory masks = [uint8(3), 3, 3, 2, 2, 2];
        Trace[6] memory t;
        for (uint256 r; r < 6; ++r) {
            assertTrue(vm.revertToState(snap));
            t[r] = _runWritten(dailyWords[r], laterWords[r], masks[r]);
            assertGt(t[r].cert, 0, "the daily read cohort was certified");
            assertGe(t[r].staleAt, t[r].cert, "the later request is answered after the certification");
        }
        // Both windows.
        _attribute(t[0], t[1], t[2]);
        // The doors after the word was delivered only.
        _attribute(t[3], t[5], t[4]);
        // Another daily word does change the daily session, so the comparisons above are real.
        uint256 diff;
        for (uint256 i; i + 1 < t[0].cert && i + 1 < t[2].cert; ++i) if (t[0].trail[i] != t[2].trail[i]) ++diff;
        assertGt(diff, 0, "another daily word changes the daily session");
    }

    function _runWritten(uint256 dailyWord, uint256 later, uint8 mask) private returns (Trace memory t) {
        _resetTrace();
        delete landed;
        delete refused;
        claimBetween = false;
        skipClaims = mask != 3;
        laterWord = later;
        if (mask & 1 != 0) _actions(0);
        vm.recordLogs();
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), dailyWord);
        _fold(bytes32(0), vm.getRecordedLogs());
        if (mask & 2 != 0) _actions(1);
        _finishAll(bytes32(0));
        t = _takeTrace();
        t.traits[0] = _traitEntries(buyerId, 1);
        t.traits[1] = _traitEntries(holderId, 1);
    }

    /// @dev How many entries the wallet holds in each trait bucket of the level, as one hash.
    function _traitEntries(uint32 id, uint24 lvl) private view returns (bytes32 h) {
        uint32[] memory ids = new uint32[](1);
        ids[0] = id;
        for (uint256 trait; trait < 256; ++trait) {
            uint256 count;
            uint32 cursor;
            for (uint256 page; page < 64; ++page) {
                (bool found,, uint32 next, uint32 total) =
                    lens.findTraitEntry(address(game), lvl, uint8(trait), ids, cursor, 64);
                if (found) ++count;
                if (!found && next >= total) break;
                cursor = next;
            }
            h = keccak256(abi.encode(h, trait, count));
        }
    }

    function _isDoorAccount(bytes32 t1) private view returns (bool) {
        uint256 who = uint256(t1);
        return who == buyerId || who == holderId || who == bettorId;
    }

    /// @dev Position of the `n`th (0-based) log with this event and topic1 in the part of the
    ///      trace after the daily certification; type(uint256).max when there is none.
    function _find(Trace memory t, bytes32 head, bytes32 t1, uint256 n) private pure returns (uint256) {
        uint256 seen;
        for (uint256 i = t.cert - 1; i < t.heads.length; ++i) {
            if (t.heads[i] != head || t.t1[i] != t1) continue;
            if (seen++ == n) return i;
        }
        return type(uint256).max;
    }

    /// @dev 0 = the same log in `b`, 1 = the same event and account with other data, 2 = none.
    function _relation(Trace memory a, uint256 i, Trace memory b, uint256 k) private pure returns (uint8) {
        if (k == type(uint256).max) return 2;
        return keccak256(a.datas[i]) == keccak256(b.datas[k]) ? 0 : 1;
    }

    /// @dev `base` is a run, `laterAlt` the same run with another later word and `dailyAlt` the
    ///      same run with another daily word.
    function _attribute(Trace memory base, Trace memory laterAlt, Trace memory dailyAlt) private {
        bool[3] memory moved;
        uint256 doorLogs;
        for (uint256 i = base.cert - 1; i < base.heads.length; ++i) {
            if (!_isDoorAccount(base.t1[i])) continue;
            ++doorLogs;
            bytes32 head = base.heads[i];
            bytes32 t1 = base.t1[i];
            uint256 n;
            for (uint256 k = base.cert - 1; k < i; ++k) if (base.heads[k] == head && base.t1[k] == t1) ++n;
            // Another daily word leaves every door log of the later session as it was.
            assertEq(
                _relation(base, i, dailyAlt, _find(dailyAlt, head, t1, n)),
                0,
                "a later-session log of a door account is identical under another daily word"
            );
            // The later word selects the outcome logs: they change or disappear under 778.
            if (_relation(base, i, laterAlt, _find(laterAlt, head, t1, n)) != 0) {
                uint256 who = uint256(t1);
                moved[who == buyerId ? 0 : who == holderId ? 1 : 2] = true;
            }
            // Ticket batches are generated at level 1.
            if (head == TRAITS_GENERATED_SIG) {
                (uint256 baseKey,) = abi.decode(base.datas[i], (uint256, uint32));
                assertEq(uint24(baseKey >> 224), 1, "the door batches are generated at level 1");
            }
        }
        assertGt(doorLogs, 0, "the doors' entries produced logs in the later session");
        // And the other way: every door log of the run under another daily word is in this run.
        for (uint256 i = dailyAlt.cert - 1; i < dailyAlt.heads.length; ++i) {
            if (!_isDoorAccount(dailyAlt.t1[i])) continue;
            uint256 n;
            for (uint256 k = dailyAlt.cert - 1; k < i; ++k) {
                if (dailyAlt.heads[k] == dailyAlt.heads[i] && dailyAlt.t1[k] == dailyAlt.t1[i]) ++n;
            }
            assertEq(
                _relation(dailyAlt, i, base, _find(base, dailyAlt.heads[i], dailyAlt.t1[i], n)),
                0,
                "a later-session log of a door account under another daily word is in the run"
            );
        }
        assertTrue(moved[0], "a buyer log of the later session depends on the later word");
        assertTrue(moved[1], "a holder log of the later session depends on the later word");
        assertTrue(moved[2], "a bettor log of the later session depends on the later word");
        // The generated traits: the same under another daily word, other under another later word.
        for (uint256 a; a < 2; ++a) {
            assertEq(dailyAlt.traits[a], base.traits[a], "the door account's traits are identical under another daily word");
            assertTrue(laterAlt.traits[a] != base.traits[a], "the door account's traits change with the later word");
        }
    }

    // ------------------------------------------------------------------------------------------
    // The growth market in a jackpot phase
    // ------------------------------------------------------------------------------------------

    uint256 private simTime;

    /// A growth bet placed in a live jackpot phase after the daily request, before the word and
    /// after it, books on the open round, burns the stake and credits the participation quest to
    /// the day after the requested one; the requested day's stakes, result, claims and the Game
    /// logs of the day equal the twin without the bets.
    function test_PlaceBetInJackpotPhaseAfterDailyRequestLandsOnNextDay() public {
        vm.pauseGasMetering();
        address[2] memory who = [holder, makeAddr("holder2")];
        vm.deal(who[1], 1_000 ether);
        uint32 id1 = _giveWalletId(who[1]);
        vm.prank(who[1]);
        game.purchaseWhalePass{value: 100 ether}(0, 1, bytes32(0));
        for (uint256 i; i < 2; ++i) {
            vm.prank(address(game));
            coin.mintForGame_g152734(who[i], 10_000 ether);
        }
        uint32[2] memory ids = [holderId, id1];
        simTime = vm.getBlockTimestamp();
        vm.deal(address(game), 100_000 ether);
        uint24 round = _driveToLiveJackpotPhase();

        // The day's request while the jackpot phase is live.
        simTime += 1 days + 1;
        vm.warp(simTime);
        _finishReadConsumers();
        for (uint256 i; i < 100 && !game.rngLocked(); ++i) {
            (bool mined,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            require(mined, "harness: the daily request must progress");
        }
        require(game.rngLocked() && game.jackpotPhase(), "harness: the request is out in a live phase");
        uint24 day = coinflip.requestedDailyIdx();
        uint256[2] memory before = _pairLanes(day, ids);
        uint256[2] memory next = _pairLanes(day + 1, ids);
        uint256 snap = vm.snapshotState();

        // Twin A: nothing is placed.
        vm.recordLogs();
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), 0x9A11);
        bytes32 quietDigest = _fold(bytes32(0), vm.getRecordedLogs());
        quietDigest = _finish(quietDigest);
        bytes32 quiet = _day(day);
        Trace memory qt = _takeTrace();

        // Twin B: one bet before the word, one after it.
        assertTrue(vm.revertToState(snap));
        uint256[2] memory stakeBefore = [coin.balanceOf(who[0]), coin.balanceOf(who[1])];
        _placeBet(who[0], ids[0], round);
        uint256[2] memory mid = _pairLanes(day + 1, ids);
        assertEq(keccak256(abi.encode(_pairLanes(day, ids))), keccak256(abi.encode(before)), "the requested day's stakes are unchanged");
        vm.recordLogs();
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), 0x9A11);
        bytes32 writtenDigest = _fold(bytes32(0), vm.getRecordedLogs());
        _placeBet(who[1], ids[1], round);
        uint256[2] memory later = _pairLanes(day + 1, ids);
        assertEq(keccak256(abi.encode(_pairLanes(day, ids))), keccak256(abi.encode(before)), "stakes stay unchanged after the word");
        emit log_named_uint("bettor 0 next-day delta", mid[0] - next[0]);
        emit log_named_uint("bettor 1 next-day delta", later[1] - next[1]);
        assertGt(mid[0], next[0], "the bet before the word credited its bettor on the next day");
        assertGt(later[1], next[1], "the bet after the word credited its bettor on the next day");
        assertEq(coin.balanceOf(who[0]), stakeBefore[0] - parimutuel.STAKE(), "the first bet burned its stake");
        assertEq(coin.balanceOf(who[1]), stakeBefore[1] - parimutuel.STAKE(), "the second bet burned its stake");
        writtenDigest = _finish(writtenDigest);
        assertEq(_day(day), quiet, "the requested day's result and claims equal the twin");
        if (writtenDigest != quietDigest) _logTraceDiff(qt);
        assertEq(writtenDigest, quietDigest, "every protocol log of the day's mining equals the twin's");
    }

    function _logTraceDiff(Trace memory qt) private {
        for (uint256 i; i < qt.trail.length && i < _trail.length; ++i) {
            if (qt.trail[i] == _trail[i]) continue;
            for (uint256 k = i; k < i + 4 && k < _trail.length && k < qt.trail.length; ++k) {
                emit log_named_address("quiet emitter", qt.emitters[k]);
                emit log_named_bytes32("quiet event", qt.heads[k]);
                emit log_named_bytes("quiet data", qt.datas[k]);
                emit log_named_address("written emitter", _emitters[k]);
                emit log_named_bytes32("written event", _heads[k]);
                emit log_named_bytes("written data", _datas[k]);
            }
            return;
        }
    }

    function _placeBet(address who, uint32 id, uint24 round) private {
        vm.recordLogs();
        vm.prank(who);
        parimutuel.placeBet(0, true);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool saw;
        for (uint256 j; j < logs.length; ++j) {
            if (logs[j].emitter == address(parimutuel) && logs[j].topics[0] == BET_PLACED_SIG
                && uint256(logs[j].topics[1]) == id && uint256(logs[j].topics[2]) == round) saw = true;
        }
        assertTrue(saw, "the bet emitted BetPlaced on the open round");
    }

    function _pairLanes(uint24 day, uint32[2] memory ids) private returns (uint256[2] memory v) {
        bytes memory code = address(coinflip).code;
        vm.etch(address(coinflip), type(StakeLaneProbe).runtimeCode);
        v[0] = StakeLaneProbe(address(coinflip)).stakeLane(day, ids[0]);
        v[1] = StakeLaneProbe(address(coinflip)).stakeLane(day, ids[1]);
        vm.etch(address(coinflip), code);
    }

    function _driveDay() private {
        simTime += 1 days + 1;
        vm.warp(simTime);
        for (uint256 j; j < 200; ++j) {
            uint256 id = mockVRF.lastRequestId();
            if (id != 0) {
                (,, bool fulfilled) = mockVRF.pendingRequests(id);
                if (!fulfilled) mockVRF.fulfillRandomWords(id, uint256(keccak256(abi.encode(block.timestamp, game.currentLvl(), id))));
            }
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }
    }

    function _seedNextPool(uint256 targetNext) private {
        uint256 packed = uint256(vm.load(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED)));
        if ((packed & ((uint256(1) << 128) - 1)) >= targetNext) return;
        vm.store(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED), bytes32((packed & ~((uint256(1) << 128) - 1)) | targetNext));
    }

    /// @dev The real game in a live, settled jackpot phase on an ordinary round (level 2 or more,
    ///      clear of the century band).
    function _driveToLiveJackpotPhase() private returns (uint24 round) {
        for (uint256 i; i < 40 && game.currentLvl() < 2; ++i) {
            if (!game.jackpotPhase()) _seedNextPool(game.prizePoolTargetView() + 1 ether);
            _driveDay();
        }
        for (uint256 i; i < 40; ++i) {
            if (game.jackpotPhase() && !game.rngLocked() && game.currentLvl() >= 2) break;
            if (!game.jackpotPhase()) _seedNextPool(200 ether);
            _driveDay();
        }
        require(game.jackpotPhase() && !game.rngLocked(), "harness: no live jackpot phase");
        round = game.currentLvl();
        require(round >= 2 && round % 100 > 1 && round % 100 != 99, "harness: skipped round");
    }
}
