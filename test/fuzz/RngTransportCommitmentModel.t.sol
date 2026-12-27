// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {GameDailyInternals} from "../../contracts/modules/GameDailyInternals.sol";
import {GameFacade} from "../../contracts/modules/GameFacade.sol";

import {Test} from "forge-std/Test.sol";
import {DegenerusGameRngModule} from "../../contracts/modules/DegenerusGameRngModule.sol";
import {DegenerusGameAdvanceModule} from "../../contracts/modules/DegenerusGameAdvanceModule.sol";
import {IVRFCoordinator} from "../../contracts/interfaces/IVRFCoordinator.sol";
import {MockVRFCoordinator} from "../../contracts/mocks/MockVRFCoordinator.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";

/// @dev Exposes production transport transitions. Seeding isolates the transition model;
/// it does not claim that every generated combination is a reachable whole-game state.
contract RngTransportModelHarness is DegenerusGameRngModule {
    function seed(address coordinator, uint256 id, bool daily, uint16 nudges, bool write,
        uint24 logicalDay, uint48 originalTime) external {
        vrfCoordinator = IVRFCoordinator(coordinator);
        vrfSubscriptionId = 1;
        vrfRequestId = uint64(id);
        rngLockedFlag = daily;
        dailyIdx = logicalDay;
        dailyComplete = !daily;
        lastDailyCompletedAt = uint48(block.timestamp);
        lastDailyRequestWallDay = _wallDay();
        purchaseStartDay = dailyIdx;
        rngRequestDay = logicalDay;
        rngRequestTime = originalTime;
        rngWordCurrent = RNG_WORD_WAITING;
        rngFlagsAndNudges = (uint16(1) << 14) | (write ? uint16(1) << 12 : 0);
        _setNudgeCount(nudges);
        lootboxRngPacked = 0;
    }

    function transport() external view returns (uint256 id, uint48 stamp, uint24 day, bool daily,
        uint48 write, uint256 nudges, uint256 word, bool active, bool published) {
        return (vrfRequestId, rngRequestTime, rngRequestDay, rngLockedFlag,
            _rngWriteBuffer(), _nudgeCount(), _currentRngWord(), _rngRequestActive(), _rngSessionPublished());
    }

    function commitment() external view returns (bytes32) {
        return keccak256(abi.encode(rngRequestDay, rngLockedFlag, _rngWriteBuffer(), _nudgeCount()));
    }
    function visible(uint48 buffer) external view returns (uint256) { return _lootboxWord(buffer); }
    function dead() external view returns (bool) { return _vrfDead(); }
    function markRetrySpent() external { _spendRngRetry(); }
    function retrySpent() external view returns (bool) { return _rngRetrySpent(); }
    function deactivate() external { _clearRngRequest(); }

    /// @dev Mirror of GameFacade.rawFulfillRandomWords (the callback lives in the facade,
    ///      not the module, so the subscription-paid callback carries no delegatecall overhead).
    function rawFulfillRandomWords(uint256 requestId, uint256[] calldata randomWords) external {
        uint256 vrf;
        uint256 word;
        // The coordinator and the open request's ID share one slot: the whole authority.
        assembly ("memory-safe") {
            vrf := sload(vrfCoordinator.slot)
            // The coordinator always sends the one requested word; no further decoding.
            word := calldataload(randomWords.offset)
        }
        if (msg.sender != address(uint160(vrf))) revert OnlyCoordinator();
        uint64 id;
        assembly ("memory-safe") { id := shr(mul(vrfRequestId.offset, 8), vrf) }
        // ID 0: no request may be answered. A superseded request no longer matches.
        if (id == 0 || uint64(requestId) != id) return;
        // The two reserved values leave this request waiting for its existing retry path.
        if (word < 2) return;
        rngWordCurrent = word;
    }
}

contract RngTransportCommitmentModelTest is Test {
    RngTransportModelHarness private game;
    MockVRFCoordinator private coordinator;
    uint48 private constant ORIGIN = 100 days;

    function setUp() public {
        vm.warp(ORIGIN);
        coordinator = new MockVRFCoordinator();
        RngTransportModelHarness implementation = new RngTransportModelHarness();
        vm.etch(ContractAddresses.GAME, address(implementation).code);
        game = RngTransportModelHarness(ContractAddresses.GAME);
    }

    /// @dev Runs the Game's own callback over the harness storage, then restores the harness.
    function _deliver(address sender, uint256 id, uint256 raw) private {
        uint256[] memory words = new uint256[](1);
        words[0] = raw;
        vm.prank(sender);
        game.rawFulfillRandomWords(id, words);
    }

    function _word() private view returns (uint256 word) { (,,,,,,word,,) = game.transport(); }

    function testFuzz_TransportMatchesIndependentAcceptanceModel(
        uint256 raw, uint16 count, bool daily, bool write, uint32 logicalDay, uint64 id
    ) public {
        count = uint16(bound(count, 0, 255));
        id = uint64(bound(id, 1, type(uint64).max - 1));
        uint24 day = uint24(bound(logicalDay, 1, type(uint24).max));
        game.seed(address(coordinator), id, daily, count, write, day, ORIGIN);
        bytes32 fixedInputs = game.commitment();
        uint48 read = write ? 0 : 1;
        _deliver(address(coordinator), uint256(id) + 1, raw);
        assertEq(_word(), 0, "wrong request cannot accept a word");
        vm.expectRevert(bytes4(keccak256("OnlyCoordinator()")));
        _deliver(address(0xBAD), id, raw);
        _deliver(address(coordinator), id, raw);
        uint256 expected;
        expected = raw;
        if (expected < 2) expected = 0;
        assertEq(_word(), expected, "raw word for every request; reserved values refused");
        assertEq(game.commitment(), fixedInputs, "callback preserves frozen inputs");
        assertEq(game.visible(read), 0, "accepted is distinct from published");
        if (expected != 0) {
            // The coordinator deletes a request's commitment before calling back, so it
            // delivers each ID once; no repeat delivery is modeled.
            game.publishRng_g4514();
            assertEq(game.visible(read), expected, "publication makes exactly the committed buffer readable");
            assertEq(game.visible(write ? 1 : 0), 0, "future write buffer never sees this word");
            assertEq(game.commitment(), fixedInputs, "publication preserves frozen inputs");
        }
    }

    function testFuzz_RetryPreservesCommitmentAndRejectsStaleResponse(bool daily, bool write, uint16 count) public {
        count = uint16(bound(count, 0, 255));
        // The coordinator allocates replacement id 1. The old transport ID is deliberately 99.
        game.seed(address(coordinator), 99, daily, count, write, 123, ORIGIN);
        bytes32 fixedInputs = game.commitment();
        vm.warp(ORIGIN + 20 hours - 1);
        vm.prank(ContractAddresses.ADMIN);
        vm.expectRevert(GameDailyInternals.RngNotReady.selector);
        game.retryRng();
        vm.warp(ORIGIN + 20 hours);
        vm.prank(ContractAddresses.ADMIN);
        game.retryRng();
        (uint256 id, uint48 stamp,,,,,,,) = game.transport();
        assertEq(id, 1, "replacement request actually reached coordinator");
        assertEq(stamp, ORIGIN, "same original timeout origin");
        assertTrue(game.retrySpent(), "retry is one-shot");
        assertEq(game.commitment(), fixedInputs, "same day/kind/nudges/cohort");
        _deliver(address(coordinator), 99, 0xBAD);
        assertEq(_word(), 0, "superseded transport response is stale");
        _deliver(address(coordinator), id, 0xC0FFEE);
        assertEq(_word(), uint256(0xC0FFEE));
        vm.prank(ContractAddresses.ADMIN);
        vm.expectRevert(GameDailyInternals.RngNotReady.selector);
        game.retryRng();
    }

    function test_InactiveRetainedIdentityCannotAcceptCallback() public {
        game.seed(address(coordinator), 7, false, 0, false, 0, ORIGIN);
        game.deactivate();
        _deliver(address(coordinator), 7, 42);
        assertEq(_word(), 0, "retained id alone grants no callback authority");
    }

    function test_RetrySpentLeavesDeadVrfBoundary() public {
        game.seed(address(coordinator), 7, false, 0, false, 0, ORIGIN);
        vm.warp(ORIGIN + 14 days - 1);
        assertFalse(game.dead(), "one second before original deadline");
        game.markRetrySpent();
        assertFalse(game.dead(), "a spent retry does not move the deadline earlier");
        vm.warp(ORIGIN + 14 days);
        assertTrue(game.dead(), "original deadline is inclusive after a spent retry");
        // Repeating it must never restart or extend the timer.
        game.markRetrySpent();
        assertTrue(game.dead(), "repeated retry marking never refreshes the timer");
        vm.warp(ORIGIN + 14 days + 1);
        assertTrue(game.dead(), "deadline stays passed");
    }

    /// @dev The callback stores the raw word; nudges reach only the coinflip, at daily apply.
    function test_ReservedBoundaryCasesIgnoreNudges() public {
        uint256[6] memory raw = [uint256(0), 1, type(uint256).max, type(uint256).max, type(uint256).max, uint256(0)];
        uint16[6] memory nudge = [uint16(0), 0, 1, 2, 3, 255];
        uint256[6] memory expected = [uint256(0), 0, type(uint256).max, type(uint256).max, type(uint256).max, 0];
        for (uint256 i; i < raw.length; ++i) {
            game.seed(address(coordinator), i + 1, true, nudge[i], false, 1, ORIGIN);
            _deliver(address(coordinator), i + 1, raw[i]);
            assertEq(_word(), expected[i]);
        }
    }
}
