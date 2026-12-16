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
///         gifter pays. The identity records every protocol contract emits under the pending word
///         are the same as in the twin without gifts. The gifted bets' resolutions and the gifted
///         stake's day result are the same under another pending word and the bets' resolutions
///         change with the later words. A GNRUS ticket donation after the request is held to the
///         same standard as the gifts under the pending word.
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
    uint256 private constant OTHER_DAILY_WORD = 0xD1CE5EEF;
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
        uint32[4] memory owedBefore;
        for (uint24 l; l < 4; ++l) (owedBefore[l],) = _owed(l, GNRUS_WALLET_ID);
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
        assertLt(targetLevel, 4, "fixture: the donation's level is an early one");
        (uint32 writeOwed,) = _owed(targetLevel, GNRUS_WALLET_ID);
        assertGt(writeOwed, owedBefore[targetLevel], string.concat(window, ": the donation added GNRUS entries on the write key"));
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
        assertEq(g.betIndex, _writeBuffer(), "the gifted bet is in the write buffer");
        assertTrue(g.betIndex != uint32(_lastOwnIndex), "the gifted bet is not in the sealed buffer of the recipient's own bet");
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

    /// @dev The Game's write buffer: bit 12 of the flag word in the top 16 bits of slot 0.
    function _writeBuffer() private view returns (uint32) {
        return uint32((uint256(vm.load(address(game), bytes32(0))) >> 252) & 1);
    }

    uint256 private _lastOwnIndex;

    // ------------------------------------------------------------------------------------------
    // Finishing and comparing
    // ------------------------------------------------------------------------------------------

    bytes32[] private _heads;
    address[] private _emitters;
    bytes[] private _records;
    bytes32[] private _watched;
    /// @dev The resolution record of each watched bet (amount word masked), in watch order.
    bytes32[2] private _giftRec;
    /// @dev The resolution record of the recipient's own bet under the pending word.
    bytes32 private _ownRec;
    uint256 private _laterSalt;

    /// @dev Every request after the pending one is answered with a word of the run's salt.
    function _laterWord(uint256 id) private view returns (uint256) {
        return uint256(keccak256(abi.encode(id, "later", _laterSalt))) | 2;
    }

    /// @dev Counts and keeps a resolution of the recipient's bets. Its record drops the payout
    ///      amount and keeps the result traits and every spin.
    function _noteResolution(Vm.Log memory l, bool known) private {
        if (l.topics.length < 4 || l.topics[0] != BET_RESOLVED_SIG || l.topics[1] != bytes32(uint256(rid))) return;
        bytes32 key = keccak256(abi.encode(l.topics[2], l.topics[3]));
        bytes memory kept = bytes.concat(l.data);
        assembly ("memory-safe") { mstore(add(kept, 32), 0) }
        bytes32 rec = keccak256(abi.encode(l.topics, kept));
        for (uint256 i; i < _watched.length; ++i) {
            if (_watched[i] != key) continue;
            if (known) ++_giftResolvedKnown;
            else ++_giftResolvedLater;
            _giftRec[i] = rec;
            return;
        }
        if (known && _isOwnBet(uint32(uint256(l.topics[2])), uint64(uint256(l.topics[3])))) {
            ++_ownResolvedKnown;
            _ownRec = rec;
        }
    }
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

    function _identity(address emitter, bytes32 topic0, bytes memory data) private view returns (bytes memory kept) {
        kept = bytes.concat(data);
        uint256 mask;
        if (emitter != address(game)) {
            mask = _otherAmountMask(emitter, topic0);
        } else if (topic0 == keccak256("PrizePoolDailySnapshot(uint256,uint256,uint256,uint256,uint256,uint256,uint24)")) mask = 0x3f;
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
        delete _emitters;
        delete _records;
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
            if (!fulfilled && !game.rngLocked()) mockVRF.fulfillRandomWords(id, _laterWord(id));
            bool known = mockVRF.lastRequestId() <= knownReq;
            vm.recordLogs();
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 j; j < logs.length; ++j) {
                Vm.Log memory l = logs[j];
                if (!_isProtocol(l.emitter) || l.topics.length == 0) continue;
                bytes32 t0 = l.topics[0];
                if (l.emitter == address(game) && t0 == MINER_WORK_SIG) continue;
                if (l.emitter == address(game)) _noteResolution(l, known);
                if (!known) continue;
                if (l.emitter == address(game) && t0 == BOON_AWARDED_SIG) ++_boonAwardsKnown;
                bytes32 h = keccak256(abi.encode(l.emitter, l.topics, _identity(l.emitter, t0, l.data)));
                digest = keccak256(abi.encode(digest, h));
                _heads.push(h);
                _emitters.push(l.emitter);
                _records.push(abi.encode(l.topics, l.data));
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
                emit log_named_address("acted emitter", _emitters[i]);
                emit log_named_bytes("acted record", _records[i]);
                break;
            }
        }
        assertGt(quietLogs, 0, "the pending word's session has records");
        assertEq(actedLogs, quietLogs, "the same number of protocol records under the pending word");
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
                if (!fulfilled) mockVRF.fulfillRandomWords(id, _laterWord(id));
                bool later = mockVRF.lastRequestId() > knownReq;
                vm.recordLogs();
                (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
                Vm.Log[] memory logs = vm.getRecordedLogs();
                for (uint256 j; j < logs.length; ++j) {
                    if (logs[j].emitter != address(game) || logs[j].topics.length < 4) continue;
                    if (logs[j].topics[0] != BET_RESOLVED_SIG || logs[j].topics[1] != bytes32(uint256(rid))) continue;
                    if (!_isWatched(keccak256(abi.encode(logs[j].topics[2], logs[j].topics[3])))) continue;
                    assertTrue(later, "a gifted bet resolves only under a request after the known one");
                    _noteResolution(logs[j], false);
                }
                if (!ok || (game.rngComplete() && !game.advanceDue() && !game.rngLocked())) break;
            }
        }
        assertEq(_giftResolvedLater, 2, "both gifted bets resolve under a later word");
    }

    // ------------------------------------------------------------------------------------------
    // Attribution of the gifts' records
    // ------------------------------------------------------------------------------------------

    /// The daily-request gifts run three times: under the pending word W and later words S (run 1),
    /// with only the later words changed (run 2) and with only the pending word changed (run 3).
    /// Each gifted bet's resolution (traits and spins) and the gifted stake's day result are the
    /// same under another pending word and change with the later words.
    /// Another pending word changes the resolution of the recipient's own bet, so run 3 is real.
    function testGiftRecordsFollowTheLaterWords() public pricedBlock {
        _stageRecipient();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _mineToDailyRequest();
        uint256 knownReq = mockVRF.lastRequestId();
        uint256 snap = vm.snapshotState();
        (bytes32[3] memory r1, bytes32 own1) = _giftRun(snap, knownReq, DAILY_WORD, 0);
        (bytes32[3] memory r2,) = _giftRun(snap, knownReq, DAILY_WORD, 1);
        (bytes32[3] memory r3, bytes32 own3) = _giftRun(snap, knownReq, OTHER_DAILY_WORD, 0);
        for (uint256 k; k < 2; ++k) {
            assertTrue(r1[k] != bytes32(0), "the gifted bet resolved");
            assertEq(r3[k], r1[k], "a gifted bet resolves the same under another pending word");
            assertTrue(r2[k] != r1[k], "a gifted bet's resolution changes with the later words");
        }
        assertEq(r3[2], r1[2], "the gifted stake's day result is the same under another pending word");
        assertTrue(r2[2] != r1[2], "the gifted stake's day result changes with the later words");
        assertTrue(own1 != bytes32(0) && own3 != own1, "another pending word changes the recipient's own resolution");
    }

    function _giftRun(uint256 snap, uint256 knownReq, uint256 word, uint256 salt)
        private
        returns (bytes32[3] memory rec, bytes32 own)
    {
        assertTrue(vm.revertToState(snap));
        _laterSalt = salt;
        Gift memory g1 = _gift();
        mockVRF.fulfillRandomWords(knownReq, word);
        Gift memory g2 = _gift();
        _watch(g1, g2);
        _finish(knownReq);
        assertEq(_giftResolvedKnown, 0, "no gifted bet resolves under the pending word");
        own = _ownRec;
        _driveUntilGiftsResolve(knownReq);
        _driveUntilDayResolves(g1.stakeDay);
        rec[0] = _giftRec[0];
        rec[1] = _giftRec[1];
        (uint16 pct, bool win) = coinflip.getCoinflipDayResult(g1.stakeDay);
        assertGt(pct, 0, "the gifted stake's day resolved");
        rec[2] = keccak256(abi.encode(pct, win));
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


    /// @dev Drives later days, answering each request with a later word, until the coinflip day
    ///      has its result.
    function _driveUntilDayResolves(uint24 day) private {
        for (uint256 d; d < 3; ++d) {
            (uint16 pct,) = coinflip.getCoinflipDayResult(day);
            if (pct != 0) return;
            vm.warp(vm.getBlockTimestamp() + 1 days);
            for (uint256 i; i < 400; ++i) {
                uint256 id = mockVRF.lastRequestId();
                (,, bool fulfilled) = mockVRF.pendingRequests(id);
                if (!fulfilled) mockVRF.fulfillRandomWords(id, _laterWord(id));
                (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
                if (!ok || (game.rngComplete() && !game.advanceDue() && !game.rngLocked())) break;
            }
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
