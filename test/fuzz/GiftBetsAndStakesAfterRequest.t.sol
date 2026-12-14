// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {DegenerusGameLens} from "../../contracts/DegenerusGameLens.sol";
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";

/// @dev Read-only views over Game storage. The runtime is etched over the Game for one call and the
///      production runtime is put back, so the views read live storage through the production layout.
contract GiftQueueProbe is DegenerusGameStorage {
    /// @notice Entries owed to `id` at `lvl` on the ticket write key and on the read key.
    function owedOnKeys(uint24 lvl, uint32 id) external view returns (uint32 writeOwed, uint32 readOwed) {
        writeOwed = uint32(_entryPacked(_tqWriteKey(lvl), id) >> 8);
        readOwed = uint32(_entryPacked(_tqReadKey(lvl), id) >> 8);
    }
}

/// @title GiftBetsAndStakesAfterRequest -- gifts to a live candidate after a request select nothing.
/// @notice A recipient holds tickets in the cohort the pending word rolls, a Degenerette bet in the
///         sealed buffer, a protocol boon draw entry for the day being drawn and a coinflip stake on
///         the requested day. After the request (before and after its word arrives, before the word
///         is consumed) a gifter places a Degenerette bet and a coinflip stake for that recipient.
///         Each gift lands: the bet in the write buffer, the stake on `requestedDailyIdx + 1`, the
///         gifter pays. The identity records of the pending word are the same as in the twin without
///         gifts, and the gifted bet resolves only under a later word. A GNRUS ticket donation after
///         the request is held to the same standard.
contract GiftBetsAndStakesAfterRequest is DeployProtocol {
    bytes32 private constant MINER_WORK_SIG = keccak256("MinerWork(address,uint8,uint256,uint256)");
    bytes32 private constant BET_PLACED_SIG = keccak256("DegeneretteBetPlaced(uint32,uint32,uint64,uint256)");
    bytes32 private constant BET_RESOLVED_SIG =
        keccak256("DegeneretteResolved(uint32,uint32,uint64,uint256,uint32,bytes)");
    bytes32 private constant BOON_ENTERED_SIG =
        keccak256("ProtocolBoonDrawEntered(uint32,uint32,uint24,uint256,uint16,uint64,uint32)");
    bytes32 private constant BOON_AWARDED_SIG =
        keccak256("ProtocolBoonDrawAwarded(uint32,uint32,uint24,uint8,uint32,uint8)");
    bytes32 private constant STAKE_UPDATED_SIG = keccak256("CoinflipStakeUpdated(uint32,uint24,uint256,uint256)");
    bytes32 private constant ENTRIES_QUEUED_SIG = keccak256("EntriesQueued(uint32,uint24,uint32)");
    bytes32 private constant ENTRIES_SCALED_SIG = keccak256("EntriesQueuedScaled(uint32,uint24,uint32)");
    uint32 private constant GNRUS_WALLET_ID = 3;
    uint256 private constant DAILY_WORD = 0xD1CE5EED;
    uint256 private constant MIDDAY_WORD = 0x3ADD5EED;
    uint128 private constant GIFT_BET = 0.01 ether;
    uint256 private constant GIFT_STAKE = 1_000;

    address private recipient = address(0xA1);
    address private gifter = address(0xA2);
    address private donor = address(0xA3);
    address private keeper = address(0xA4);
    uint32 private rid;
    uint32 private donorId;

    DegenerusGameLens private lens;
    bytes private probeCode;

    /// @dev Each isolated test transaction receives its own block environment; the mid-day request
    ///      is priced off the base fee.
    modifier pricedBlock() {
        vm.fee(1 gwei);
        _;
    }

    function setUp() public {
        _deployProtocol();
        lens = new DegenerusGameLens();
        probeCode = address(new GiftQueueProbe()).code;
        vm.warp(block.timestamp + 1 days);
        mockVRF.fundSubscription(1, 1_000 ether);
        vm.deal(address(game), 5_000 ether);
        _complete();
        rid = _giveWalletId(recipient);
        _giveWalletId(gifter);
        donorId = _giveWalletId(donor);
        _giveWalletId(keeper);
        address[4] memory who = [recipient, gifter, donor, keeper];
        for (uint256 i; i < who.length; ++i) vm.deal(who[i], 1_000 ether);
        vm.startPrank(ContractAddresses.GAME);
        coin.mintForGame_g152734(recipient, 10_000);
        coin.mintForGame_g152734(gifter, 10_000);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------------------------------
    // Gifted bets and stakes
    // ------------------------------------------------------------------------------------------

    /// After the daily request, gifts to a recipient that is a live candidate of the daily word
    /// land on the next day and the next buffer, and change no selection of the daily word.
    function testGiftBetAndStakeAfterDailyRequestMovesNoSelection() public pricedBlock {
        (uint24 lvl, uint24 drawnDay, uint24 ownStakeDay) = _stageRecipient();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _mineToDailyRequest();
        uint256 knownReq = mockVRF.lastRequestId();
        assertEq(coinflip.requestedDailyIdx(), ownStakeDay, "the recipient's stake is on the requested day");
        (, uint32 readOwed) = _owed(lvl, rid);
        assertGt(readOwed, 0, "the recipient's tickets are in the cohort the daily word rolls");
        bytes32 entriesAtRequest = _boonEntries(drawnDay);
        assertTrue(_hasBoonEntry(drawnDay, rid), "the recipient is an entrant of the boon draw being drawn");
        uint256 snap = vm.snapshotState();

        mockVRF.fulfillRandomWords(knownReq, DAILY_WORD);
        (bytes32 quiet, uint256 quietLogs) = _finish(knownReq);
        bytes32[] memory quietHeads = _heads;
        assertGt(_ownResolvedKnown, 0, "twin A: the recipient's own bet resolves under the daily word");
        assertGt(_boonAwardsKnown, 0, "twin A: the protocol boon draw awards under the daily word");
        (uint16 quietPct, bool quietWin) = coinflip.getCoinflipDayResult(ownStakeDay);

        assertTrue(vm.revertToState(snap));
        Gift memory g1 = _gift();
        mockVRF.fulfillRandomWords(knownReq, DAILY_WORD);
        Gift memory g2 = _gift();
        assertTrue(g1.boonDay != drawnDay && g2.boonDay != drawnDay, "the gifted boon entries are on a later day");
        assertEq(_boonEntries(drawnDay), entriesAtRequest, "the drawn day's boon entries are untouched");
        (, uint32 readOwedAfter) = _owed(lvl, rid);
        assertEq(readOwedAfter, readOwed, "the rolled cohort is untouched");
        _watch(g1, g2);
        (bytes32 acted, uint256 actedLogs) = _finish(knownReq);
        _compare(quietHeads, quietLogs, quiet, actedLogs, acted);
        (uint16 actedPct, bool actedWin) = coinflip.getCoinflipDayResult(ownStakeDay);
        assertEq(actedWin, quietWin, "the requested day's coinflip result is the same");
        assertEq(actedPct, quietPct, "the requested day's reward percent is the same");
        assertEq(_giftResolvedKnown, 0, "no gifted bet resolves under the daily word");
        _driveUntilGiftsResolve(knownReq);
    }

    /// In a mid-day window the same gifts land in the next buffer and on the next flip day, and
    /// change no selection of the mid-day word.
    function testGiftBetAndStakeInMiddayWindowMovesNoSelection() public pricedBlock {
        _stageRecipient();
        _midDayRequest();
        uint256 knownReq = mockVRF.lastRequestId();
        uint256 snap = vm.snapshotState();

        mockVRF.fulfillRandomWords(knownReq, MIDDAY_WORD);
        (bytes32 quiet, uint256 quietLogs) = _finish(knownReq);
        bytes32[] memory quietHeads = _heads;
        assertGt(_ownResolvedKnown, 0, "twin A: the recipient's own bet resolves under the mid-day word");

        assertTrue(vm.revertToState(snap));
        Gift memory g1 = _gift();
        mockVRF.fulfillRandomWords(knownReq, MIDDAY_WORD);
        Gift memory g2 = _gift();
        _watch(g1, g2);
        (bytes32 acted, uint256 actedLogs) = _finish(knownReq);
        _compare(quietHeads, quietLogs, quiet, actedLogs, acted);
        assertEq(_giftResolvedKnown, 0, "no gifted bet resolves under the mid-day word");
        _driveUntilGiftsResolve(knownReq);
    }

    // ------------------------------------------------------------------------------------------
    // GNRUS ticket donation
    // ------------------------------------------------------------------------------------------

    /// A GNRUS ticket donation after the daily request, and again in a mid-day window, queues GNRUS
    /// tickets on the write key, pays the donor its commission and changes no selection.
    function testGnrusDonationAfterRequestMovesNoSelection() public pricedBlock {
        _stageRecipient();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _mineToDailyRequest();
        uint256 knownReq = mockVRF.lastRequestId();
        _donationTwin(knownReq, DAILY_WORD, "daily");

        // The acted twin's state carries on into a mid-day window.
        _stageRecipient();
        _midDayRequest();
        knownReq = mockVRF.lastRequestId();
        _donationTwin(knownReq, MIDDAY_WORD, "mid-day");
    }

    function _donationTwin(uint256 knownReq, uint256 word, string memory window) private {
        uint256 snap = vm.snapshotState();
        mockVRF.fulfillRandomWords(knownReq, word);
        (bytes32 quiet, uint256 quietLogs) = _finish(knownReq);
        bytes32[] memory quietHeads = _heads;
        assertGt(quietLogs, 0, string.concat(window, ": the pending word is consumed"));

        assertTrue(vm.revertToState(snap));
        _donate(window);
        mockVRF.fulfillRandomWords(knownReq, word);
        _donate(window);
        (bytes32 acted, uint256 actedLogs) = _finish(knownReq);
        _compare(quietHeads, quietLogs, quiet, actedLogs, acted);
    }

    function _donate(string memory window) private {
        (,,,, uint256 price) = game.purchaseInfo_g1027();
        uint256 donorBefore = donor.balance;
        uint256 donorStakeBefore = coinflip.coinflipAmountById(donorId);
        uint24 targetLevel;
        vm.recordLogs();
        vm.prank(donor);
        game.purchaseOrderFor{value: price}(
            GNRUS_WALLET_ID, 400, 0, bytes32(uint256(donorId)), MintPaymentKind.DirectEth, false
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool queued;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game) || logs[i].topics.length < 2) continue;
            bytes32 t0 = logs[i].topics[0];
            if ((t0 == ENTRIES_QUEUED_SIG || t0 == ENTRIES_SCALED_SIG) && logs[i].topics[1] == bytes32(uint256(GNRUS_WALLET_ID))) {
                (targetLevel,) = abi.decode(logs[i].data, (uint24, uint32));
                queued = true;
            }
        }
        assertTrue(queued, string.concat(window, ": the donation queued GNRUS entries"));
        assertEq(donorBefore - donor.balance, price, string.concat(window, ": the donor paid the ticket cost"));
        assertGt(
            coinflip.coinflipAmountById(donorId), donorStakeBefore,
            string.concat(window, ": the donor's commission joined its flip stake")
        );
        (uint32 writeOwed,) = _owed(targetLevel, GNRUS_WALLET_ID);
        assertGt(writeOwed, 0, string.concat(window, ": GNRUS entries are on the write key"));
    }

    // ------------------------------------------------------------------------------------------
    // Staging and gifts
    // ------------------------------------------------------------------------------------------

    /// @dev The recipient buys tickets with a box, bets on the Vault's protocol boon draw and stakes a
    ///      coinflip, all before the request. Returns the ticket level, the boon day and the stake day.
    function _stageRecipient() private returns (uint24 lvl, uint24 boonDay, uint24 stakeDay) {
        (,,,, uint256 price) = game.purchaseInfo_g1027();
        bool queued;
        vm.recordLogs();
        vm.startPrank(recipient);
        game.purchaseOrderFor{value: price * 2 + 0.05 ether}(
            0, 800, BoxOrderLib.boCustomFloor(0.05 ether), bytes32(0), MintPaymentKind.DirectEth, false
        );
        game.betDegenerette{value: 0.02 ether}(0, 0, 0.02 ether, 1, 0);
        coinflip.playCoinflip(0, GIFT_STAKE);
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length < 2) continue;
            bytes32 t0 = logs[i].topics[0];
            bytes32 who = bytes32(uint256(rid));
            if ((t0 == ENTRIES_QUEUED_SIG || t0 == ENTRIES_SCALED_SIG) && logs[i].topics[1] == who) {
                (lvl,) = abi.decode(logs[i].data, (uint24, uint32));
                queued = true;
            } else if (t0 == BOON_ENTERED_SIG && logs[i].topics[2] == who) {
                boonDay = uint24(uint256(logs[i].topics[3]));
            } else if (t0 == STAKE_UPDATED_SIG && logs[i].emitter == address(coinflip) && logs[i].topics[1] == who) {
                stakeDay = uint24(uint256(logs[i].topics[2]));
            } else if (t0 == BET_PLACED_SIG && logs[i].topics[1] == who) {
                _ownBets.push(keccak256(abi.encode(logs[i].topics[2], logs[i].topics[3])));
                _lastOwnIndex = uint256(logs[i].topics[2]);
            }
        }
        assertTrue(queued, "staging: tickets queued");
        assertGt(boonDay, 0, "staging: the bet entered the Vault's boon draw");
        assertGt(stakeDay, 0, "staging: coinflip stake placed");
    }

    struct Gift {
        uint32 betIndex;
        uint64 betId;
        uint24 boonDay;
        uint24 stakeDay;
    }

    /// @dev A gifted ETH bet on the Vault's boon symbol and a gifted coinflip stake. Each is asserted to
    ///      have landed: the bet's placement record, the stake update on `requestedDailyIdx + 1` and the
    ///      gifter's payment.
    function _gift() private returns (Gift memory g) {
        uint256 ethBefore = gifter.balance;
        uint256 flipBefore = coin.balanceOf(gifter);
        uint256 stakeBefore = coinflip.coinflipAmountById(rid);
        vm.recordLogs();
        vm.prank(gifter);
        game.betDegenerette{value: GIFT_BET}(rid, 0, GIFT_BET, 1, 0);
        vm.prank(gifter);
        coinflip.playCoinflip(rid, GIFT_STAKE);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool placed;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length < 3) continue;
            bytes32 t0 = logs[i].topics[0];
            if (t0 == BET_PLACED_SIG && logs[i].topics[1] == bytes32(uint256(rid))) {
                g.betIndex = uint32(uint256(logs[i].topics[2]));
                g.betId = uint64(uint256(logs[i].topics[3]));
                placed = true;
            } else if (t0 == BOON_ENTERED_SIG && logs[i].topics[2] == bytes32(uint256(rid))) {
                g.boonDay = uint24(uint256(logs[i].topics[3]));
            } else if (t0 == STAKE_UPDATED_SIG && logs[i].emitter == address(coinflip)
                && logs[i].topics[1] == bytes32(uint256(rid))) {
                g.stakeDay = uint24(uint256(logs[i].topics[2]));
            }
        }
        assertTrue(placed, "the gifted bet is placed for the recipient");
        assertFalse(_isOwnBet(g.betIndex, g.betId), "the gifted bet is a new bet");
        assertTrue(_ownIndexSealed(g.betIndex), "the gifted bet is in the write buffer, not the sealed one");
        assertGt(g.boonDay, 0, "the gifted bet enters the recipient in a boon draw");
        assertEq(ethBefore - gifter.balance, GIFT_BET, "the gifter paid the bet");
        assertEq(flipBefore - coin.balanceOf(gifter), GIFT_STAKE, "the gifter paid the stake");
        assertEq(g.stakeDay, coinflip.requestedDailyIdx() + 1, "the gifted stake is on requestedDailyIdx + 1");
        assertGe(coinflip.coinflipAmountById(rid) - stakeBefore, GIFT_STAKE, "the recipient's next-day stake grew");
    }

    bytes32[] private _ownBets;

    function _isOwnBet(uint32 index, uint64 betId) private view returns (bool) {
        bytes32 key = keccak256(abi.encode(bytes32(uint256(index)), bytes32(uint256(betId))));
        for (uint256 i; i < _ownBets.length; ++i) if (_ownBets[i] == key) return true;
        return false;
    }

    /// @dev True when `index` differs from the buffer of the recipient's latest own bet, which the
    ///      pending request sealed.
    function _ownIndexSealed(uint32 index) private view returns (bool) {
        return uint32(_lastOwnIndex) != index;
    }

    uint256 private _lastOwnIndex;

    // ------------------------------------------------------------------------------------------
    // Finishing and comparing
    // ------------------------------------------------------------------------------------------

    bytes32[] private _heads;
    bytes32[] private _watched;
    uint256 private _giftResolvedKnown;
    uint256 private _giftResolvedLater;
    uint256 private _ownResolvedKnown;
    uint256 private _boonAwardsKnown;

    function _watch(Gift memory a, Gift memory b) private {
        delete _watched;
        _watched.push(keccak256(abi.encode(bytes32(uint256(a.betIndex)), bytes32(uint256(a.betId)))));
        _watched.push(keccak256(abi.encode(bytes32(uint256(b.betIndex)), bytes32(uint256(b.betId)))));
    }

    function _isWatched(bytes32 key) private view returns (bool) {
        for (uint256 i; i < _watched.length; ++i) if (_watched[i] == key) return true;
        return false;
    }

    function _identity(bytes32 topic0, bytes memory data) private pure returns (bytes memory kept) {
        kept = bytes.concat(data);
        uint256 mask;
        if (topic0 == keccak256("PrizePoolDailySnapshot(uint256,uint256,uint256,uint256,uint256,uint256,uint24)")) mask = 0x3f;
        else if (topic0 == keccak256("JackpotEthWin(uint32,uint24,uint16,uint256,uint256)")) mask = 0x1;
        for (uint256 w; (w + 1) * 32 <= kept.length && w < 8; ++w) {
            if (mask & (uint256(1) << w) == 0) continue;
            assembly ("memory-safe") { mstore(add(add(kept, 32), mul(w, 32)), 0) }
        }
    }

    /// @dev Logs are folded only while the known request is the live one: a later request drains the
    ///      write cohort the gifts fed, under a word unknown at the gifts.
    function _finish(uint256 knownReq) private returns (bytes32 digest, uint256 count) {
        delete _heads;
        _giftResolvedKnown = 0;
        _giftResolvedLater = 0;
        _ownResolvedKnown = 0;
        _boonAwardsKnown = 0;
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
            vm.recordLogs();
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 j; j < logs.length; ++j) {
                if (logs[j].emitter != address(game) || logs[j].topics.length == 0) continue;
                bytes32 t0 = logs[j].topics[0];
                if (t0 == MINER_WORK_SIG) continue;
                if (t0 == BET_RESOLVED_SIG && logs[j].topics[1] == bytes32(uint256(rid))) {
                    bytes32 key = keccak256(abi.encode(logs[j].topics[2], logs[j].topics[3]));
                    if (_isWatched(key)) {
                        if (known) ++_giftResolvedKnown;
                        else ++_giftResolvedLater;
                    } else if (known && _isOwnBet(uint32(uint256(logs[j].topics[2])), uint64(uint256(logs[j].topics[3])))) {
                        ++_ownResolvedKnown;
                    }
                }
                if (!known) continue;
                if (t0 == BOON_AWARDED_SIG) ++_boonAwardsKnown;
                digest = keccak256(abi.encode(digest, logs[j].topics, _identity(t0, logs[j].data)));
                _heads.push(keccak256(abi.encode(logs[j].topics, _identity(t0, logs[j].data))));
                ++count;
            }
            if (!ok) break;
        }
        assertTrue(done, "the window's work completes");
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
        assertEq(actedLogs, quietLogs, "the same number of Game records under the pending word");
        assertEq(acted, quiet, "the identity records of the pending word match with amount words masked");
    }

    /// @dev Drives later days until both gifted bets resolve, and checks they resolve under a later
    ///      request than the known one.
    function _driveUntilGiftsResolve(uint256 knownReq) private {
        emit log_named_uint("gifted bets resolved under a later request within the window", _giftResolvedLater);
        for (uint256 d; d < 3 && _giftResolvedLater < 2; ++d) {
            vm.warp(vm.getBlockTimestamp() + 1 days);
            for (uint256 i; i < 400 && _giftResolvedLater < 2; ++i) {
                uint256 id = mockVRF.lastRequestId();
                (,, bool fulfilled) = mockVRF.pendingRequests(id);
                if (!fulfilled) mockVRF.fulfillRandomWords(id, uint256(keccak256(abi.encode(id, "later"))) | 2);
                bool later = mockVRF.lastRequestId() > knownReq;
                vm.recordLogs();
                (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
                Vm.Log[] memory logs = vm.getRecordedLogs();
                for (uint256 j; j < logs.length; ++j) {
                    if (logs[j].emitter != address(game) || logs[j].topics.length < 4) continue;
                    if (logs[j].topics[0] != BET_RESOLVED_SIG || logs[j].topics[1] != bytes32(uint256(rid))) continue;
                    if (!_isWatched(keccak256(abi.encode(logs[j].topics[2], logs[j].topics[3])))) continue;
                    assertTrue(later, "a gifted bet resolves only under a request after the known one");
                    ++_giftResolvedLater;
                }
                if (!ok || (game.rngComplete() && !game.advanceDue() && !game.rngLocked())) break;
            }
        }
        assertEq(_giftResolvedLater, 2, "both gifted bets resolve under a later word");
    }

    // ------------------------------------------------------------------------------------------
    // Views
    // ------------------------------------------------------------------------------------------

    function _owed(uint24 lvl, uint32 id) private returns (uint32 writeOwed, uint32 readOwed) {
        bytes memory code = address(game).code;
        vm.etch(address(game), probeCode);
        (writeOwed, readOwed) = GiftQueueProbe(address(game)).owedOnKeys(lvl, id);
        vm.etch(address(game), code);
    }

    function _boonEntries(uint24 day) private view returns (bytes32 acc) {
        address[2] memory issuers = [address(vault), address(sdgnrs)];
        for (uint256 k; k < 2; ++k) {
            uint32 count = lens.protocolBoonPool(address(game), issuers[k], day).entryCount;
            acc = keccak256(abi.encode(acc, count, lens.protocolBoonPool(address(game), issuers[k], day).totalWeight));
            for (uint32 i; i < count; ++i) {
                acc = keccak256(abi.encode(acc, lens.protocolBoonEntryAt(address(game), issuers[k], day, i)));
            }
        }
    }

    function _hasBoonEntry(uint24 day, uint32 id) private view returns (bool) {
        uint32 count = lens.protocolBoonPool(address(game), address(vault), day).entryCount;
        for (uint32 i; i < count; ++i) {
            if (lens.protocolBoonEntryAt(address(game), address(vault), day, i).playerId == id) return true;
        }
        return false;
    }

    // ------------------------------------------------------------------------------------------
    // Engine driving
    // ------------------------------------------------------------------------------------------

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

    function _mineToDailyRequest() private {
        for (uint256 i; i < 300 && !game.rngLocked(); ++i) {
            uint256 id = mockVRF.lastRequestId();
            if (id != 0) {
                (,, bool fulfilled) = mockVRF.pendingRequests(id);
                if (!fulfilled) mockVRF.fulfillRandomWords(id, 777);
            }
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", type(uint32).max));
            if (!ok) break;
        }
        assertTrue(game.rngLocked(), "the daily request is out");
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
