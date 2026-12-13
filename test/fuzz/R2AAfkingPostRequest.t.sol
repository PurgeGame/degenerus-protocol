// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {AutoOpenCursorRing} from "./AutoOpenCursorRing.t.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {DegenerusVaultShare} from "../../contracts/DegenerusVault.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {GameSlots, GameSlotKeys} from "../helpers/GameSlots.sol";

/// @title R2AAfkingPostRequest -- player writes after a request leave the AFKing selections alone.
/// @notice The Vault owner's direct route cannot pause the Vault's seat while a stamped cohort is
///         unopened or a daily request is out, and streak writes by members (a claim, a purchase
///         that completes a quest) touch only the checkpoint and streak fields of their lane, so the
///         cohort's openings and the day's subscriber draw match a run without them.
contract R2AAfkingPostRequest is AutoOpenCursorRing {
    bytes32 private constant SUB_DRAW_WON = keccak256("SubDrawWon(uint32,uint24,uint24,uint256)");
    bytes4 private constant RNG_LOCKED = bytes4(keccak256("RngLocked()"));
    uint256 private constant STREAK_FIELDS = (((uint256(1) << 22) - 1) << 46) | (uint256(0xffff) << 69);
    uint32 private constant VAULT_ID = 1;

    uint256 private now_;
    bool private enrolled;

    // ------------------------------------------------------------------------------------------
    // Vault pause through the owner's direct route
    // ------------------------------------------------------------------------------------------

    /// With the Vault's box stamped and unopened, and again after each of the next daily requests
    /// and their words, the pause is refused; the cohort opens exactly as in a run without the
    /// attempt and the subscriber draws name the same winners with the same prizes.
    function test_VaultPauseIsRefusedWhileACohortIsPendingAndAfterTheRequest() public {
        _fundPool(address(vault), 80 ether);
        address[] memory subs = _stampSealedOpenableSubs(3);
        assertTrue(GameSlotKeys.afkingBoxPending(address(game), VAULT_ID), "the Vault's stamped box is pending");
        assertTrue(_protocolFlags() & 1 != 0, "the Vault's purchase bit is set");
        subs;
        now_ = vm.getBlockTimestamp();
        uint256 flagsBefore = _protocolFlags();
        uint256 snap = vm.snapshotState();

        (bytes32 openA, bytes32 drawA, uint256 drawsA,) = _scenario(MODE_NONE, address(0), 0);

        assertTrue(vm.revertToState(snap));
        now_ = vm.getBlockTimestamp();
        (bytes32 openB, bytes32 drawB, uint256 drawsB,) = _scenario(MODE_PAUSE, address(0), 0);
        assertGt(drawsA, 0, "the days drew subscriber winners");
        assertEq(drawsB, drawsA, "same number of subscriber draws");
        assertEq(openB, openA, "the stamped cohort opens the same with and without the attempt");
        assertEq(drawB, drawA, "the subscriber draws name the same winners and prizes");
        assertEq(_protocolFlags() & 4, flagsBefore & 4, "the owner-pause bit was never set");
    }

    uint8 private constant MODE_NONE = 0;
    uint8 private constant MODE_PAUSE = 1;
    uint8 private constant MODE_STREAK = 2;
    uint256 private constant DAYS = 5;

    /// @dev Open the stamped cohort, then run DAYS daily cycles (request, word, the day's work),
    ///      acting between the stamp and the opening, after each request and after each word.
    function _scenario(uint8 mode, address member, uint32 memberId)
        private
        returns (bytes32 openDigest, bytes32 drawDigest, uint256 draws, uint256 changed)
    {
        (uint256 lane0,) = GameSlotKeys.subLane(address(game), memberId);
        _act(mode, member, memberId, 0);
        vm.recordLogs();
        _openAfkRing();
        openDigest = _digest(vm.getRecordedLogs(), bytes32(0));
        for (uint256 d = 1; d <= DAYS; ++d) {
            now_ += 1 days;
            vm.warp(now_);
            for (uint256 i; i < 256 && !game.rngLocked(); ++i) {
                _fulfillPending(uint256(keccak256(abi.encode("r2a-mid", d, i))) | 1);
                (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
                if (!ok) break;
            }
            assertTrue(game.rngLocked(), "the daily request is out");
            _act(mode, member, memberId, d * 2);
            _fulfillPending(uint256(keccak256(abi.encode("r2a-word", d))) | 1);
            _act(mode, member, memberId, d * 2 + 1);
            vm.recordLogs();
            for (uint256 i; i < 240; ++i) {
                if (_daySealed()) break;
                _fulfillPending(uint256(keccak256(abi.encode("r2a-late", d, i))) | 1);
                (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
                if (!ok) break;
            }
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 i; i < logs.length; ++i) {
                if (logs[i].emitter == address(game) && logs[i].topics.length != 0 && logs[i].topics[0] == SUB_DRAW_WON) {
                    drawDigest = keccak256(abi.encode(drawDigest, logs[i].topics, logs[i].data));
                    ++draws;
                }
            }
        }
        if (mode == MODE_STREAK) {
            (uint256 lane1,) = GameSlotKeys.subLane(address(game), memberId);
            if ((lane1 & STREAK_FIELDS) != (lane0 & STREAK_FIELDS)) ++changed;
        }
    }

    function _act(uint8 mode, address member, uint32 memberId, uint256 round) private {
        if (mode == MODE_PAUSE) _pauseRefused();
        else if (mode == MODE_STREAK) {
            _streakWrites(member, memberId);
            _registrationsAndApprovals(member, memberId, round);
        }
    }

    /// @dev The Vault's own pause (subscribe with quantity zero) through the owner's direct route.
    function _pauseRefused() private {
        address owner = ContractAddresses.CREATOR;
        DegenerusVaultShare token = ownerGovernance.dgve();
        if (!enrolled) {
            uint256 amount = token.balanceOf(owner);
            vm.startPrank(owner);
            token.approve(address(ownerGovernance), amount);
            ownerGovernance.deposit(amount, address(0));
            vm.stopPrank();
            vm.roll(vm.getBlockNumber() + 1);
            enrolled = true;
        }
        address[] memory owners = new address[](1);
        owners[0] = owner;
        bytes memory pause = abi.encodeWithSignature("subscribe(uint32,bool,uint8,uint256)", uint32(0), false, uint8(0), uint256(0));
        bytes memory action = abi.encodeCall(vault.playerAction, (address(game), pause, 0));
        uint256 flags = _protocolFlags();
        vm.prank(owner);
        (bool ok, bytes memory err) = address(ownerGovernance).call(abi.encodeCall(ownerGovernance.directAction, (action, owners)));
        assertFalse(ok, "the pause is refused");
        assertEq(bytes4(err), RNG_LOCKED, "it is refused by the lock on the member set");
        assertEq(_protocolFlags(), flags, "the protocol flags are unchanged");
    }

    // ------------------------------------------------------------------------------------------
    // Streak writes
    // ------------------------------------------------------------------------------------------

    /// A claim and a quest-completing purchase by a member between the stamp and the opening, and
    /// between each request and its draw, change only the member's checkpoint and streak fields;
    /// the openings and the draws are those of a run without them. Ten fresh registrations and an
    /// operator approval toggle between the same points change no selection either.
    function test_StreakWritesBetweenRequestAndDrawKeepOpeningsAndWinner() public {
        address[] memory subs = _stampSealedOpenableSubs(3);
        now_ = vm.getBlockTimestamp();
        uint32 memberId = game.walletIdOf_g3120(subs[0]);
        uint256 snap = vm.snapshotState();

        (bytes32 openA, bytes32 drawA, uint256 drawsA,) = _scenario(MODE_NONE, subs[0], memberId);
        assertTrue(vm.revertToState(snap));
        now_ = vm.getBlockTimestamp();
        (bytes32 openB, bytes32 drawB, uint256 drawsB, uint256 changed) = _scenario(MODE_STREAK, subs[0], memberId);

        assertGt(drawsA, 0, "the days drew subscriber winners");
        assertEq(drawsB, drawsA, "same number of draws");
        assertGt(changed, 0, "the member's checkpoint and streak fields moved");
        assertEq(openB, openA, "the stamped cohort opens the same");
        assertEq(drawB, drawA, "the draws name the same winners and prizes");
    }

    /// @dev Ten fresh addresses register through paid entries and the member toggles an operator
    ///      approval: neither feeds a selection of the day.
    function _registrationsAndApprovals(address member, uint32 memberId, uint256 round) private {
        uint256 before = uint256(vm.load(address(game), bytes32(GameSlots.WALLETS)));
        for (uint256 i; i < 10; ++i) {
            address fresh = address(uint160(0xFE5A0000 + round * 100 + i));
            vm.deal(fresh, 2 ether);
            vm.prank(fresh);
            (bool ok,) = address(game).call{value: 1.01 ether}(abi.encodeWithSignature(
                "purchaseOrderFor(uint32,uint256,uint256,bytes32,uint8,bool)",
                uint32(0), uint256(400), uint256(0), bytes32(0), uint8(0), false));
            ok;
        }
        assertGt(uint256(vm.load(address(game), bytes32(GameSlots.WALLETS))), before, "fresh wallets registered");
        vm.prank(member);
        game.setOperatorApproval(memberId, address(0x0B3A70E), true);
        vm.prank(member);
        game.setOperatorApproval(memberId, address(0x0B3A70E), false);
        vm.getRecordedLogs();
    }

    function _streakWrites(address member, uint32 memberId) private {
        (uint256 before,) = GameSlotKeys.subLane(address(game), memberId);
        uint32[] memory ids = new uint32[](1);
        ids[0] = memberId;
        vm.prank(member);
        game.claimAfkingFlip(ids);
        vm.deal(member, member.balance + 5 ether);
        vm.prank(member);
        (bool ok,) = address(game).call{value: 1.01 ether}(abi.encodeWithSignature(
            "purchaseOrderFor(uint32,uint256,uint256,bytes32,uint8,bool)",
            uint32(0), uint256(400), uint256(0), bytes32(0), uint8(0), false));
        ok;
        vm.getRecordedLogs();
        (uint256 after_,) = GameSlotKeys.subLane(address(game), memberId);
        // Only the checkpoint day and the streak may move.
        assertEq(after_ & ~STREAK_FIELDS, before & ~STREAK_FIELDS, "other lane fields are untouched");
    }

    // ------------------------------------------------------------------------------------------

    function _protocolFlags() private view returns (uint256) {
        return uint8(uint256(vm.load(address(game), bytes32(GameSlots.AFKING_PROTOCOL_FLAGS))) >> (8 * GameSlots.AFKING_PROTOCOL_FLAGS_OFFSET));
    }

    function _digest(Vm.Log[] memory logs, bytes32 seed) private view returns (bytes32 digest) {
        digest = seed;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game)) continue;
            digest = keccak256(abi.encode(digest, logs[i].topics, logs[i].data));
        }
    }
}
