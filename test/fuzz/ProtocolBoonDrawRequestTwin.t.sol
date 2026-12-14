// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {DegenerusGameLens} from "../../contracts/DegenerusGameLens.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {DegenerusVaultShare} from "../../contracts/DegenerusVault.sol";

/// @dev The Craps table's player doors, by their account-keyed signatures.
interface ICrapsDoors {
    function applyCrapsPasses(uint32 id, uint24 startDay, uint8 count, bool high, uint32 chips) external;
    function buyFutureCrapsDays(uint32 id, uint24 startDay, uint8 count, bool high, uint32 chips) external;
    function donate(bool custom, uint256 index, uint24 granules) external returns (uint256);
    function enterBattle(uint32 id, uint64 slot, uint32 chips, uint16 multiple) external returns (uint256);
    function playCraps(uint32 id, uint32 chips, uint16 multiple) external returns (uint256);
    function throwCraps(uint32 id, uint256 period, uint32 chips, uint16 multiple) external returns (uint256);
    function upgradeDayWindows(uint32 id, uint24 day, uint8 periodMask) external returns (uint256);
}

/// @title ProtocolBoonDrawRequestTwin -- the Degenerette protocol boon draw is fixed at its request.
/// @notice A bet enters the protocol boon draw of its day with the bettor's activity score frozen
///         into the entry. After the next daily request, a smite on a bettor, a FLIP deposit that touches its quest
///         state, or a curse cure changes no entry: the draw awards the same boons to the
///         same players.
contract ProtocolBoonDrawRequestTwin is DeployProtocol {
    bytes32 private constant AWARDED = keccak256("ProtocolBoonDrawAwarded(uint32,uint32,uint24,uint8,uint32,uint8)");
    bytes32 private constant MINER_WORK = keccak256("MinerWork(address,uint8,uint256,uint256)");
    uint256 private constant BETTORS = 5;

    DegenerusGameLens private lens;
    address[BETTORS] private bettors;
    address private deity;

    function setUp() public {
        _deployProtocol();
        lens = new DegenerusGameLens();
        vm.warp(block.timestamp + 1 days);
        mockVRF.fundSubscription(1, 1_000 ether);
        deity = makeAddr("boon_deity");
        vm.deal(deity, 500 ether);
        vm.prank(deity);
        game.purchaseDeityPass{value: 200 ether}(0, 9, bytes32(0));
        vm.prank(ContractAddresses.GAME);
        coin.mintForGame_g152734(deity, 10_000 ether);
        for (uint256 i; i < BETTORS; ++i) {
            bettors[i] = makeAddr(string(abi.encodePacked("boon_bettor", i)));
            vm.deal(bettors[i], 1_000 ether);
            _giveWalletId(bettors[i]);
            // A purchase gives each bettor a live activity score.
            vm.prank(bettors[i]);
            game.purchaseOrderFor{value: 1 ether}(
                0, 400, BoxOrderLib.boCustomFloor(0), bytes32(0), MintPaymentKind.DirectEth, false);
        }
        _completeWork();
    }

    uint8 private constant MODE_SMITE = 1;
    uint8 private constant MODE_BUY = 2;
    uint8 private constant MODE_DECURSE = 3;
    uint8 private constant MODE_DOOR0 = 4;

    /// Smites and FLIP deposits for the bettors, and then one more writer of the
    /// bettors' quest and affiliate state per mode (the doors below), before and after the word.
    function testProtocolBoonDrawIgnoresPostRequestActivityChanges() public {
        _twin(false, MODE_SMITE, MODE_DOOR0 + DOORS - 1);
    }

    /// The bettors are cursed when they enter. After the request, a third party pays the cure for
    /// some of them before the word and for the rest after it, which raises their live scores.
    function testProtocolBoonDrawIgnoresPostRequestDecurse() public {
        _twin(true, MODE_DECURSE, MODE_DECURSE);
    }

    function _twin(bool cursedAtEntry, uint8 firstMode, uint8 lastMode) private {
        uint24 day = game.currentDayView_g542950();
        if (cursedAtEntry) {
            for (uint256 i; i < BETTORS; ++i) {
                uint32 id = game.walletIdOf_g3120(bettors[i]);
                vm.prank(deity);
                game.smite(9, id);
                assertGt(game.curseCountOf(bettors[i]), 0, "fixture: the bettor is cursed at entry");
            }
        }
        // Entries: every bettor bets on both issuers' pools (symbols 0 and 6).
        for (uint256 i; i < BETTORS; ++i) {
            vm.prank(bettors[i]);
            game.betDegenerette{value: 0.005 ether + i * 0.001 ether}(0, 0, uint128(0.005 ether + i * 0.001 ether), 1, 0);
            vm.prank(bettors[i]);
            game.betDegenerette{value: 0.005 ether}(0, 0, 0.005 ether, 1, 6);
        }
        assertEq(lens.protocolBoonPool(address(game), address(vault), day).entryCount, BETTORS, "entries are in the pool");
        for (uint256 i; i < BETTORS; ++i) (scoreAtEntry[i],) = game.playerActivityScore(bettors[i]);
        if (!cursedAtEntry) assertGt(scoreAtEntry[0], 0, "fixture: bettors carry a live score");

        // The next daily request.
        vm.warp(block.timestamp + 1 days);
        for (uint256 i; i < 200 && !game.rngLocked(); ++i) {
            _answerStale();
            game.mineRun(type(uint32).max);
        }
        assertTrue(game.rngLocked(), "the daily request is out");
        bytes32 entriesAtRequest = _entries(day);
        _knownReq = mockVRF.lastRequestId();
        uint256 snap = vm.snapshotState();

        // Twin A: the word arrives with nothing in between.
        (bytes32 quiet, uint256 quietAwards) = _deliverAndFinish(0xB00A);
        bytes32 quietAwardDigest = _awardDigest;
        assertGt(quietAwards, 0, "the draw awarded boons");
        uint256 maskV = lens.protocolBoonPool(address(game), address(vault), day).awardedMask;
        uint256 maskS = lens.protocolBoonPool(address(game), address(sdgnrs), day).awardedMask;
        assertGt(maskV + maskS, 0, "pools recorded awards");

        bytes32[] memory quietTrail = _trail;
        bytes32[] memory quietHeads = _heads;
        bytes32 quietKnown = _knownDigest;
        // The twin runs on into a later request, answered with a different word, so the reveals of
        // entries added to the moved run can be attributed to the request that rolls them.
        _driveLater();
        Reveals memory quietReveals = _collectReveals();

        // Twin B: scores move after the request, before and after the word.
        bool pinned = true;
        for (uint8 mode = firstMode; mode <= lastMode; ++mode) {
            if (mode == MODE_DECURSE && !cursedAtEntry) continue;
            assertTrue(vm.revertToState(snap));
            _moveScores(mode, 0);
            assertEq(_entries(day), entriesAtRequest, "stored entries and scores are untouched");
            mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), 0xB00A);
            _moveScores(mode, 1);
            for (uint256 i; i < BETTORS && mode < MODE_DOOR0; ++i) {
                (uint256 scoreNow,) = game.playerActivityScore(bettors[i]);
                if (mode == MODE_SMITE) assertLt(scoreNow, scoreAtEntry[i], "smites lowered the live score");
                else if (mode == MODE_DECURSE) assertGt(scoreNow, scoreAtEntry[i], "the cure raised the live score");
                else assertGe(scoreNow, scoreAtEntry[i], "the deposits did not lower the live score");
            }
            (bytes32 moved, uint256 movedAwards) = _finish();
            for (uint256 i; i < quietTrail.length && i < _trail.length; ++i) {
                if (quietTrail[i] != _trail[i]) {
                    emit log_named_uint("mode", mode);
                    emit log_named_uint("first differing log", i);
                    emit log_named_bytes32("quiet topic", quietHeads[i]);
                    emit log_named_bytes32("moved topic", _heads[i]);
                    break;
                }
            }
            emit log_named_uint("mode", mode);
            emit log_named_uint("Game logs: quiet", quietTrail.length);
            emit log_named_uint("Game logs: moved", _trail.length);
            assertEq(movedAwards, quietAwards, "same number of awards");
            assertEq(_awardDigest, quietAwardDigest, "the draw awards the same boons to the same players");
            // Every log of the day equals the twin's. An order adds its own entry reveals, which the
            // award digest above excludes by construction.
            if (mode == MODE_DOOR0 + D_ORDER) {
                assertGt(_trail.length, quietTrail.length, "the order's own records are the only addition");
                assertEq(_knownDigest, quietKnown, "the logs rolled under the known request equal the twin's");
                _driveLater();
                _assertOrderReveals(quietReveals);
            } else {
                assertEq(moved, quiet, "the day's Game logs equal the twin's");
            }
            assertEq(lens.protocolBoonPool(address(game), address(vault), day).awardedMask, maskV, "same vault mask");
            assertEq(lens.protocolBoonPool(address(game), address(sdgnrs), day).awardedMask, maskS, "same sDGNRS mask");
            if (mode >= MODE_DOOR0 && !_doorOutcomesAsPinned(mode - MODE_DOOR0)) pinned = false;
        }
        assertTrue(pinned, "every door met its pinned outcome");
    }

    bytes32[] private _trail;
    bytes32[] private _heads;
    bytes32 private _awardDigest;
    uint256 private _knownReq;
    bytes32 private _knownDigest;
    // Entry reveals (anonymous logs): hash, the request live at the start of the mining call that
    // emitted them, and the four player topics.
    bytes32[] private _revHash;
    uint256[] private _revLive;
    bytes32[] private _revTopics;

    struct Reveals {
        bytes32[] hash;
        uint256[] live;
        bytes32[] topics;
    }

    function _collectReveals() private view returns (Reveals memory r) {
        r.hash = _revHash;
        r.live = _revLive;
        r.topics = _revTopics;
    }

    function _has(Reveals memory r, bytes32 h) private pure returns (bool) {
        for (uint256 i; i < r.hash.length; ++i) if (r.hash[i] == h) return true;
        return false;
    }

    /// @dev Entry reveals are the anonymous four-topic logs whose first topic is level << 160 | wallet id.
    function _noteReveal(Vm.Log memory l, uint256 live) private {
        if (l.topics.length != 4 || uint256(l.topics[0]) >= (uint256(1) << 184)) return;
        _revHash.push(keccak256(abi.encode(l.topics, l.data)));
        _revLive.push(live);
        for (uint256 t; t < 4; ++t) _revTopics.push(l.topics[t]);
    }

    /// @dev Warp to the next day, let its daily request go out, answer it with a word of its own and
    ///      mine the day to completion, attributing every log to the request live at the call.
    function _driveLater() private {
        vm.warp(block.timestamp + 1 days);
        for (uint256 i; i < 200 && !game.rngLocked(); ++i) {
            _answerStale();
            game.mineRun(type(uint32).max);
        }
        assertTrue(game.rngLocked(), "a later daily request is out");
        uint256 later = mockVRF.lastRequestId();
        assertGt(later, _knownReq, "the later request is a new one");
        mockVRF.fulfillRandomWords(later, 0xD1FF);
        _finish(false);
    }

    /// @dev Every entry reveal the order adds, against the twin that ran on to the same later request,
    ///      is rolled under a request later than the known one, for the bettors who bought before the
    ///      word (0..2) and for those who bought after it (3..4).
    function _assertOrderReveals(Reveals memory quietR) private {
        uint256 seenBefore;
        uint256 seenAfter;
        emit log_named_uint("known request", _knownReq);
        for (uint256 k; k < _revHash.length; ++k) {
            if (_has(quietR, _revHash[k])) continue;
            emit log_named_uint("extra entry reveal, request live", _revLive[k]);
            assertGt(_revLive[k], _knownReq, "an entry reveal the order adds is rolled under the known request");
            for (uint256 t; t < 4; ++t) {
                uint256 topic = uint256(_revTopics[4 * k + t]);
                if (topic == 0) continue;
                uint32 id = uint32(topic);
                for (uint256 b; b < BETTORS; ++b) {
                    if (id != game.walletIdOf_g3120(bettors[b])) continue;
                    if (b < 3) ++seenBefore;
                    else ++seenAfter;
                }
            }
        }
        assertGt(seenBefore, 0, "a reveal names a bettor who bought before the word");
        assertGt(seenAfter, 0, "a reveal names a bettor who bought after the word");
    }
    uint256[BETTORS] private scoreAtEntry;

    /// @dev Round 0 is after the request and before the word, round 1 after the word. The decurse
    ///      cures bettors 0..2 in round 0 and bettors 3..4 in round 1.
    function _moveScores(uint8 mode, uint256 round) private {
        if (mode >= MODE_DOOR0) {
            _doors(mode - MODE_DOOR0, round);
            vm.getRecordedLogs();
            return;
        }
        for (uint256 i; i < BETTORS; ++i) {
            (uint256 before_,) = game.playerActivityScore(bettors[i]);
            if (mode == MODE_SMITE) {
                uint32 id = game.walletIdOf_g3120(bettors[i]);
                uint8 curses = game.curseCountOf(bettors[i]);
                vm.prank(deity);
                game.smite(9, id);
                assertGt(game.curseCountOf(bettors[i]), curses, "the smite cursed the bettor");
                (uint256 after_,) = game.playerActivityScore(bettors[i]);
                assertLe(after_, before_, "the smite did not raise the score");
            } else if (mode == MODE_DECURSE) {
                if ((i < 3) != (round == 0)) continue;
                assertGt(game.curseCountOf(bettors[i]), 0, "the bettor is cursed before the cure");
                uint32 id = game.walletIdOf_g3120(bettors[i]);
                vm.prank(deity);
                game.decurse(id);
                assertEq(game.curseCountOf(bettors[i]), 0, "the cure cleared the curse");
                (uint256 after_,) = game.playerActivityScore(bettors[i]);
                assertGt(after_, before_, "the cure raised the score");
            } else {
                // A FLIP deposit moves quest progress without adding ETH to the prize pools (a paid
                // purchase would change the pool amounts the day reports). It does not move the
                // score by itself, which one quest completion changes by half a point.
                vm.prank(address(game));
                coin.mintForGame_g152734(bettors[i], 10_000);
                vm.prank(bettors[i]);
                coinflip.playCoinflip(0, 1_000);
                (uint256 after_,) = game.playerActivityScore(bettors[i]);
                assertGe(after_, before_, "the deposit did not lower the score");
            }
        }
        vm.getRecordedLogs();
    }

    // ------------------------------------------------------------------------------------------
    // One writer of the bettors' quest and affiliate state per mode
    // ------------------------------------------------------------------------------------------

    uint8 private constant D_DECIMATOR_BURN = 0;
    uint8 private constant D_CRAPS_PASSES = 1;
    uint8 private constant D_CRAPS_FUTURE_DAYS = 2;
    uint8 private constant D_CRAPS_DONATE = 3;
    uint8 private constant D_CRAPS_ENTER_BATTLE = 4;
    uint8 private constant D_CRAPS_PLAY = 5;
    uint8 private constant D_CRAPS_THROW = 6;
    uint8 private constant D_CRAPS_UPGRADE = 7;
    uint8 private constant D_FOIL_MATCH = 8;
    uint8 private constant D_FOIL_MATCH_MANY = 9;
    uint8 private constant D_GIVE_BOON = 10;
    uint8 private constant D_DEITY_PASS = 11;
    uint8 private constant D_LAZY_PASS = 12;
    uint8 private constant D_WHALE_PASS = 13;
    uint8 private constant D_ORDER = 14;
    uint8 private constant D_REDEEM_FLIP = 15;
    uint8 private constant D_SUBSCRIBE = 16;
    uint8 private constant D_DIRECT_ACTION = 17;
    uint8 private constant D_PLACE_BET = 18;
    uint8 private constant D_CLAIM_REDEMPTION = 19;
    uint8 private constant D_CRAPS_COMP = 20;
    uint8 private constant D_CRAPS_COMP_DONATE = 21;
    uint8 private constant D_AFFILIATE_CLAIM = 22;
    uint8 private constant D_CLAIM_AFKING_FLIP = 23;
    uint8 private constant DOORS = 24;

    bytes4 private constant LANDED = bytes4(0);
    bytes4 private constant UNPINNED = bytes4(0xdeadbeef);
    bytes4 private constant SKIPPED = bytes4(0x00000002);

    // Per door and window (0: after the request, before the word; 1: after the word): the bettors'
    // outcomes of the current mode, a landed call or the selector it was refused with.
    bytes4[BETTORS][2] private outcome;
    bool private governanceEnrolled;

    function _try(address from, address to, uint256 value, bytes memory data) private returns (bytes4 sel) {
        vm.prank(from);
        (bool ok, bytes memory err) = to.call{value: value}(data);
        if (ok) return LANDED;
        sel = err.length >= 4 ? bytes4(err) : bytes4(0x00000001);
    }

    function _doors(uint8 door, uint256 round) private {
        if (round == 0) {
            for (uint256 i; i < BETTORS; ++i) {
                vm.prank(address(game));
                coin.mintForGame_g152734(bettors[i], 100_000 ether);
            }
        }
        for (uint256 i; i < BETTORS; ++i) {
            // One boon slot per deity and day: bettors 0 and 1 take slots 0 and 1 before the word,
            // bettor 2 takes slot 2 after it.
            if (door == D_ORDER && (round == 0 ? i >= 3 : i < 3)) {
                outcome[round][i] = SKIPPED;
                continue;
            }
            if (door == D_GIVE_BOON && (round == 0 ? i >= 2 : i != 2)) {
                outcome[round][i] = SKIPPED;
                continue;
            }
            outcome[round][i] = _door(door, i);
        }
    }

    function _door(uint8 door, uint256 i) private returns (bytes4) {
        address b = bettors[i];
        uint32 id = game.walletIdOf_g3120(b);
        uint24 today = crapsBattle.currentDayIndex();
        if (door == D_DECIMATOR_BURN) {
            return _try(b, address(coin), 0, abi.encodeCall(coin.decimatorBurn, (id, 100 ether, uint32(0))));
        } else if (door == D_CRAPS_PASSES) {
            return _try(b, address(crapsBattle), 0, abi.encodeCall(ICrapsDoors(address(crapsBattle)).applyCrapsPasses, (id, today + 2, 1, false, uint32(0))));
        } else if (door == D_CRAPS_FUTURE_DAYS) {
            return _try(b, address(crapsBattle), 0, abi.encodeCall(ICrapsDoors(address(crapsBattle)).buyFutureCrapsDays, (id, today + 2, 1, false, uint32(0))));
        } else if (door == D_CRAPS_DONATE) {
            return _try(b, address(crapsBattle), 0, abi.encodeCall(ICrapsDoors(address(crapsBattle)).donate, (false, 0, uint24(1))));
        } else if (door == D_CRAPS_ENTER_BATTLE) {
            return _try(b, address(crapsBattle), 0, abi.encodeCall(ICrapsDoors(address(crapsBattle)).enterBattle, (id, uint64(0), uint32(0), uint16(1))));
        } else if (door == D_CRAPS_PLAY) {
            return _try(b, address(crapsBattle), 0, abi.encodeCall(ICrapsDoors(address(crapsBattle)).playCraps, (id, uint32(0), uint16(1))));
        } else if (door == D_CRAPS_THROW) {
            return _try(b, address(crapsBattle), 0, abi.encodeCall(ICrapsDoors(address(crapsBattle)).throwCraps, (id, 0, uint32(0), uint16(1))));
        } else if (door == D_CRAPS_UPGRADE) {
            return _try(b, address(crapsBattle), 0, abi.encodeCall(ICrapsDoors(address(crapsBattle)).upgradeDayWindows, (id, today, uint8(1))));
        } else if (door == D_FOIL_MATCH) {
            return _try(b, address(game), 0, abi.encodeCall(game.claimFoilMatch, (id, uint256(today), 0)));
        } else if (door == D_FOIL_MATCH_MANY) {
            uint32[] memory ids = new uint32[](1);
            uint24[] memory days_ = new uint24[](1);
            uint8[] memory idx = new uint8[](1);
            ids[0] = id;
            days_[0] = today;
            return _try(b, address(game), 0, abi.encodeCall(game.claimFoilMatchMany, (ids, days_, idx)));
        } else if (door == D_GIVE_BOON) {
            return _try(deity, address(game), 0, abi.encodeCall(game.giveBoon, (game.walletIdOf_g3120(deity), id, uint8(i))));
        } else if (door == D_DEITY_PASS) {
            return _try(b, address(game), 200 ether, abi.encodeCall(game.purchaseDeityPass, (id, uint8(10 + i), bytes32(0))));
        } else if (door == D_LAZY_PASS) {
            return _try(b, address(game), 10 ether, abi.encodeCall(game.purchaseLazyPass, (id, bytes32(0))));
        } else if (door == D_WHALE_PASS) {
            return _try(b, address(game), 100 ether, abi.encodeCall(game.purchaseWhalePass, (id, 1, bytes32(0))));
        } else if (door == D_ORDER) {
            return _try(b, address(game), 1 ether, abi.encodeCall(
                game.purchaseOrderFor, (id, 400, BoxOrderLib.boCustomFloor(0), bytes32(0), MintPaymentKind.DirectEth, false)));
        } else if (door == D_REDEEM_FLIP) {
            return _try(b, address(game), 0, abi.encodeCall(game.redeemFlip, (id, 400)));
        } else if (door == D_SUBSCRIBE) {
            return _try(b, address(game), 0, abi.encodeCall(game.subscribe, (id, false, uint8(1), uint256(0))));
        } else if (door == D_DIRECT_ACTION) {
            return _directAction(id);
        } else if (door == D_PLACE_BET) {
            return _try(b, address(parimutuel), 0, abi.encodeCall(parimutuel.placeBet, (id, true)));
        } else if (door == D_CLAIM_REDEMPTION) {
            return _try(b, address(sdgnrs), 0, abi.encodeCall(sdgnrs.claimRedemption, (id, uint32(0))));
        } else if (door == D_CRAPS_COMP) {
            uint256[] memory codes = new uint256[](1);
            codes[0] = uint256(id) | (uint256(2) << 160) | (uint256(today + 3) << 176) | (uint256(1) << 200);
            return _try(ContractAddresses.OWNER_GOVERNANCE, address(vault), 0, abi.encodeCall(vault.crapsComp, (codes)));
        } else if (door == D_CRAPS_COMP_DONATE) {
            return _try(ContractAddresses.OWNER_GOVERNANCE, address(vault), 0, abi.encodeCall(vault.crapsCompDonate, (false, 0, uint24(1))));
        } else if (door == D_AFFILIATE_CLAIM) {
            uint32[] memory subs = new uint32[](1);
            subs[0] = id;
            return _try(b, address(affiliate), 0, abi.encodeCall(affiliate.claim, (subs)));
        } else {
            uint32[] memory subs = new uint32[](1);
            subs[0] = id;
            return _try(b, address(game), 0, abi.encodeCall(game.claimAfkingFlip, (subs)));
        }
    }

    /// @dev The Vault's own pause (subscribe with quantity zero) through the owner's direct route.
    function _directAction(uint32) private returns (bytes4) {
        address owner = ContractAddresses.CREATOR;
        DegenerusVaultShare token = ownerGovernance.dgve();
        if (!governanceEnrolled) {
            uint256 amount = token.balanceOf(owner);
            vm.startPrank(owner);
            token.approve(address(ownerGovernance), amount);
            ownerGovernance.deposit(amount, address(0));
            vm.stopPrank();
            vm.roll(vm.getBlockNumber() + 1);
            governanceEnrolled = true;
        }
        address[] memory owners = new address[](1);
        owners[0] = owner;
        bytes memory pause = abi.encodeCall(game.subscribe, (uint32(0), false, uint8(0), uint256(0)));
        bytes memory action = abi.encodeCall(vault.playerAction, (address(game), pause, 0));
        return _try(owner, address(ownerGovernance), 0, abi.encodeCall(ownerGovernance.directAction, (action, owners)));
    }

    /// @dev Every bettor meets the same outcome for a door in a window; the outcome is the door's
    ///      landed call or its refusal selector, pinned below.
    /// @dev Logs the outcome of the door for every bettor and window, and reports whether each met its
    ///      pinned outcome (a landed call, or the selector it was refused with).
    function _doorOutcomesAsPinned(uint8 door) private returns (bool pinned) {
        pinned = true;
        for (uint256 round; round < 2; ++round) {
            for (uint256 i; i < BETTORS; ++i) {
                bytes4 got = outcome[round][i];
                emit log_named_uint("door", door);
                emit log_named_uint("window", round);
                emit log_named_uint("bettor", i);
                emit log_named_bytes32("outcome (zero: landed)", bytes32(got));
                bytes4 want = _expectedOutcome(door, round, i);
                if (want == UNPINNED) continue;
                if (got != want) {
                    emit log_named_bytes32("MISMATCH, pinned", bytes32(want));
                    pinned = false;
                }
            }
        }
    }

    /// @dev The pinned outcome of a door for a bettor in a window (0: after the request and before the
    ///      word, 1: after the word); zero means the call landed, SKIPPED that the bettor did not call.
    function _expectedOutcome(uint8 door, uint256 round, uint256 i) private pure returns (bytes4) {
        if (door == D_DECIMATOR_BURN) return _sel("NotDecimatorWindow()");
        if (door == D_CRAPS_PASSES) return _sel("InsufficientPassCredits()");
        if (door == D_CRAPS_FUTURE_DAYS || door == D_CRAPS_COMP) {
            return round == 0 ? LANDED : _sel("DayNotReservable()");
        }
        if (door == D_CRAPS_DONATE || door == D_CRAPS_ENTER_BATTLE || door == D_CRAPS_THROW || door == D_CRAPS_COMP_DONATE) {
            return _sel("BonusPeriodSpent()");
        }
        if (door == D_CRAPS_PLAY) return _sel("RngNotReady()");
        if (door == D_CRAPS_UPGRADE) return _sel("NoSuchBet()");
        if (
            door == D_FOIL_MATCH || door == D_FOIL_MATCH_MANY || door == D_DEITY_PASS || door == D_LAZY_PASS
                || door == D_WHALE_PASS || door == D_SUBSCRIBE || door == D_DIRECT_ACTION
        ) return _sel("RngLocked()");
        if (door == D_GIVE_BOON) return (round == 0 ? i < 2 : i == 2) ? LANDED : SKIPPED;
        if (door == D_ORDER) return (round == 0 ? i < 3 : i >= 3) ? LANDED : SKIPPED;
        if (door == D_AFFILIATE_CLAIM || door == D_CLAIM_AFKING_FLIP) return LANDED;
        if (door == D_REDEEM_FLIP) return _sel("E()");
        if (door == D_PLACE_BET) return _sel("MarketClosed()");
        return _sel("NotResolved()");
    }

    function _sel(string memory sig) private pure returns (bytes4) {
        return bytes4(keccak256(bytes(sig)));
    }

    function _entries(uint24 day) private view returns (bytes32 acc) {
        address[2] memory issuers = [address(vault), address(sdgnrs)];
        for (uint256 k; k < 2; ++k) {
            uint32 count = lens.protocolBoonPool(address(game), issuers[k], day).entryCount;
            acc = keccak256(abi.encode(acc, count, lens.protocolBoonPool(address(game), issuers[k], day).totalWeight));
            for (uint32 i; i < count; ++i) {
                acc = keccak256(abi.encode(acc, lens.protocolBoonEntryAt(address(game), issuers[k], day, i)));
            }
        }
    }

    function _deliverAndFinish(uint256 word) private returns (bytes32 digest, uint256 awards) {
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), word);
        return _finish(true);
    }

    function _finish() private returns (bytes32 digest, uint256 awards) {
        return _finish(true);
    }

    function _finish(bool fresh) private returns (bytes32 digest, uint256 awards) {
        if (fresh) {
            delete _trail;
            delete _heads;
            delete _revHash;
            delete _revLive;
            delete _revTopics;
            _knownDigest = 0;
        }
        bytes32 awardDigest;
        for (uint256 i; i < 300; ++i) {
            if (game.rngComplete() && !game.advanceDue() && !game.rngLocked()) break;
            _answerStale();
            uint256 live = mockVRF.lastRequestId();
            vm.recordLogs();
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 j; j < logs.length; ++j) {
                if (logs[j].emitter != address(game) || logs[j].topics.length == 0) continue;
                if (logs[j].topics[0] == MINER_WORK) continue;
                _noteReveal(logs[j], live);
                if (logs[j].topics[0] == AWARDED) {
                    ++awards;
                    awardDigest = keccak256(abi.encode(awardDigest, logs[j].topics, logs[j].data));
                }
                bytes memory shown = _amountsDropped(logs[j].topics[0], logs[j].data);
                digest = keccak256(abi.encode(digest, logs[j].topics, shown));
                if (live <= _knownReq) _knownDigest = keccak256(abi.encode(_knownDigest, logs[j].topics, shown));
                _trail.push(keccak256(abi.encode(logs[j].topics, shown)));
                _heads.push(logs[j].topics[0]);
            }
            if (!ok) break;
        }
        _awardDigest = awardDigest;
    }

    /// @dev The one amount record a purchase moves: the six pool balances of the daily snapshot are zeroed
    ///      (the day stays). A purchase's money is in those balances by design; every other word of every
    ///      other log is compared as emitted, so the awards, their players and tiers are compared in full.
    function _amountsDropped(bytes32 topic0, bytes memory data) private pure returns (bytes memory kept) {
        kept = bytes.concat(data);
        if (topic0 != keccak256("PrizePoolDailySnapshot(uint256,uint256,uint256,uint256,uint256,uint256,uint24)")) return kept;
        for (uint256 w; w < 6 && (w + 1) * 32 <= kept.length; ++w) {
            assembly ("memory-safe") { mstore(add(add(kept, 32), mul(w, 32)), 0) }
        }
    }

    function _answerStale() private {
        uint256 id = mockVRF.lastRequestId();
        if (id == 0) return;
        (,, bool fulfilled) = mockVRF.pendingRequests(id);
        if (!fulfilled && !game.rngLocked()) mockVRF.fulfillRandomWords(id, 777);
    }

    function _completeWork() private {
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
