// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {Vm} from "forge-std/Vm.sol";

/// @title AfKingSubscription -- the game-resident AFKing subscription acceptance properties: a seat is
///        the only credential and a passless holder is processed with no eviction, subscribe
///        charges no FLIP and buys nothing, a mineFlip whose advance runs the subscriber pass
///        emits one creditFlip_g317 bounty, and subscribe authorization follows the account rule.
contract AfKingSubscription is DeployProtocol {
    /// @dev keccak256("CoinflipStakeUpdated(uint32,uint24,uint256,uint256)") — one per creditFlip_g317.
    bytes32 private constant COINFLIP_STAKE_UPDATED_SIG =
        keccak256("CoinflipStakeUpdated(uint32,uint24,uint256,uint256)");

    /// @dev Game-resident module event signature (emitter == address(game) via delegatecall).
    bytes32 private constant SUB_EXPIRED_SIG = keccak256("SubscriptionExpired(uint32,uint8)");

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        _finishSubscriptionWindow();
    }

    // =========================================================================
    // Seat credential: a seat is the only credential, burned once when a new run starts;
    // level crossings do not affect membership
    // =========================================================================

    /// @notice A coin-holding, PASSLESS subscriber is processed across the STAGE with
    ///         no credential re-check: no eviction event, no FLIP burn, stays in the
    ///         iterable set with dailyQuantity preserved.
    function testPasslessCoinHolderProcessedNoEviction() public {
        address seated = makeAddr("seated_no_pass");
        _grantSeat(seated); // the coin IS the credential; no pass anywhere
        _fundAfkingFor(seated, 1 ether);
        _subscribeLootbox(seated, 1);
        uint256 fundedBefore = game.afkingFundingOf(seated);
        assertEq(fundedBefore, 1 ether, "signup buys nothing");

        uint256 flipBefore = coin.balanceOf(seated);

        vm.recordLogs();
        _runStageOnce();

        assertEq(_countEventFor(address(game), SUB_EXPIRED_SIG, seated), 0, "no eviction: coin held");
        assertEq(coin.balanceOf(seated), flipBefore, "no FLIP burned during the STAGE");
        assertGt(_dailyQtyOf(seated), 0, "sub stays active");
        assertGt(_subscriberIndexOf(seated), 0, "sub stays in the iterable set");
        assertLt(game.afkingFundingOf(seated), fundedBefore, "the next day's pass bought");
    }

    // =========================================================================
    // Single-creditFlip_g317 mineFlip bounty
    // =========================================================================

    /// @notice The bounty is folded into advance: the REWARDED entrypoint is the
    ///         parameterless `mineFlip()` router. A mineFlip() whose advance leg runs the buy STAGE
    ///         emits AT MOST ONE creditFlip_g317 to the caller (never per-item) — the one-bounty-per-tx
    ///         property. (The advance leg pays `unit·2·mult`; a `mult==0` gameover advance pays none.)
    function testMintFlipEmitsAtMostOneBuyBounty() public {
        // Enough buying subscribers that one call's buy STAGE measures above the unpaid first 1M
        // (two measured ~0.35M, 32 ~0.39M, 160 ~1.54M: about 9k per stamped subscriber), so a per-item
        // credit would show.
        address[] memory subs = new address[](160);
        for (uint256 i; i < subs.length; i++) {
            subs[i] = makeAddr(string(abi.encodePacked("buy_s", vm.toString(i))));
            _setupHealthyBuyingSub(subs[i]);
        }

        address keeper = makeAddr("bounty_keeper");
        _giveWalletId(keeper);

        // mineFlip composes every admitted chunk (the buy STAGE for both subscribers among them) and
        // pays ONE measured-gas reward at the end. The reward prices gas above the unpaid first 1M
        // at min(basefee, cap); Foundry's default basefee is zero, which would price it at zero.
        vm.fee(1 gwei);
        // Subscribing buys nothing; the next day's buy STAGE is the work under test.
        vm.warp(vm.getBlockTimestamp() + 1 days);
        for (uint256 i; i < subs.length; i++) {
            assertEq(game.afkingFundingOf(subs[i]), 1 ether, "fixture: no subscriber has bought yet");
        }
        vm.recordLogs();
        vm.prank(keeper);
        game.mineRun(0);
        uint256 credits = _countCreditFlipTo(keeper);
        uint256 reward;
        uint256 works;
        for (uint256 i; i < _logsCache.length; i++) {
            if (_logsCache[i].emitter == address(game) && _logsCache[i].topics.length >= 2
                && _logsCache[i].topics[0] == keccak256("MinerWork(address,uint8,uint256,uint256)")) {
                (, uint256 used, uint256 paid) = abi.decode(_logsCache[i].data, (uint8, uint256, uint256));
                emit log_named_uint("buy-stage mineFlip execution gas", used);
                reward = paid;
                ++works;
            }
        }
        assertEq(works, 1, "one measured miner call");
        for (uint256 i; i < subs.length; i++) {
            assertLt(game.afkingFundingOf(subs[i]), 1 ether, "the call ran the buy STAGE for every subscriber");
        }
        assertGt(reward, 0, "nonvacuity: the call measured above the unpaid 1M at a nonzero base fee");
        assertEq(credits, 1, "exactly one bounty creditFlip_g317 per mineFlip tx, never per item");
    }

    // =========================================================================
    // Account-rule subscribe auth
    // =========================================================================

    /// @notice A caller that is neither the account's payee nor its approved operator cannot
    ///         subscribe for it; once approved, the same call is honored.
    function testUnapprovedCallerRefusedThenHonored() public {
        address s = makeAddr("auth_s");
        address m = makeAddr("auth_m");
        uint32 sId = _aid(s);
        uint256 seat = _grantSeat(s);

        vm.prank(m);
        vm.expectRevert(abi.encodeWithSignature("NotApproved()"));
        game.subscribe(sId, true, 1, seat);

        vm.prank(s);
        game.setOperatorApproval(0, m, true);
        vm.prank(m);
        game.subscribe(sId, true, 1, seat);
        assertGt(_subscriberIndexOf(s), 0, "the approved operator started S's run");
    }

    // =========================================================================
    // Internal helpers
    // =========================================================================

    /// @dev Run the STAGE exactly ONCE on a fresh day via a SINGLE mineFlip() (no full settle) —
    ///      the STAGE is strictly PRE-RNG, so it completes before the daily RNG step and is measured on
    ///      its own. Subscribers must already be registered (subscribe blocks during rngLock).
    function _runStageOnce() internal {
        vm.warp(block.timestamp + 1 days);
        game.mineRun(0);
    }

    /// @dev A fully-healthy buying sub (lootbox mode, seated with an AFKing Subscription Token, funded).
    function _setupHealthyBuyingSub(address who) internal {
        _grantSeat(who);
        _fundAfkingFor(who, 1 ether);
        _subscribeLootbox(who, 1);
    }

    // ---- Event drain (emitter == address(game) — the game-resident module emits via delegatecall) ----

    Vm.Log[] private _logsCache;
    bool private _logsCacheReady;

    function _drain() internal {
        if (!_logsCacheReady) {
            Vm.Log[] memory logs = vm.getRecordedLogs();
            delete _logsCache;
            for (uint256 i; i < logs.length; i++) _logsCache.push(logs[i]);
            _logsCacheReady = true;
        }
    }

    function _countEventFor(address emitter, bytes32 sig, address who) internal returns (uint256 count) {
        _drain();
        for (uint256 i; i < _logsCache.length; i++) {
            if (
                _logsCache[i].emitter == emitter &&
                _logsCache[i].topics.length >= 2 &&
                _logsCache[i].topics[0] == sig &&
                uint32(uint256(_logsCache[i].topics[1])) == game.walletIdOf_g3120(who)
            ) count++;
        }
    }

    /// @dev Count CoinflipStakeUpdated emissions whose indexed player == `to` (the bounty recipient).
    function _countCreditFlipTo(address to) internal returns (uint256 count) {
        _drain();
        for (uint256 i; i < _logsCache.length; i++) {
            if (
                _logsCache[i].emitter == address(coinflip) &&
                _logsCache[i].topics.length >= 2 &&
                _logsCache[i].topics[0] == COINFLIP_STAKE_UPDATED_SIG &&
                uint256(_logsCache[i].topics[1]) == game.walletIdOf_g3120(to)
            ) count++;
        }
    }
}
