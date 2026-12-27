// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {RngTags} from "../../contracts/libraries/RngTags.sol";

import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {DegenerusGame} from "../../contracts/DegenerusGame.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {IDegenerusGameLootboxModule} from "../../contracts/interfaces/IDegenerusGameModules.sol";
import {Vm} from "forge-std/Vm.sol";
import {TicketQueueStorage as TQ} from "./helpers/TicketQueueStorage.sol";
import {WalletSeed} from "../helpers/WalletSeed.sol";
import {GameFunding} from "../helpers/GameFunding.sol";

contract SeedInputSeeder is DegenerusGame, WalletSeed {
    function seed(address player, uint256 word, uint256 amount) external {
        // Reaching level 10 means every earlier level's queues materialized. Queue slots recycle
        // 1..100 under a level tag: an unretired genesis queue would refuse the box's own
        // future-level queue binding.
        TQ.retireCompleted(address(this), 10);
        level = 10;
        rngFlagsAndNudges &= ~(uint16(1) << 12);
        rngWordCurrent = word; _setRngSessionPublished(true); _setRngComplete(false);
        // A delivered read cohort reaches its human boxes only after its tickets materialized
        // (consumer order: tickets, redemption, AFKing, human boxes).
        ticketsFullyProcessed = true;
        humanReadComplete = false;
        // One sealed entry for `player` at read buffer 1, position 0: one box of `amount`.
        uint256 entry = uint256(_seedWallet(player)) | ((amount / LB_VALUE_UNIT) << LB_UNITS_SHIFT)
            | (uint256(1) << LB_QTY_SHIFT);
        uint256[] storage q = boxQueue[1];
        assembly ("memory-safe") {
            mstore(0x00, q.slot)
            sstore(keccak256(0x00, 0x20), entry)
        }
        boxReadCount = 1;
        boxCursor = 0;
    }

    function afking(address player, uint256 amount, uint256 word) external {
        (bool ok, bytes memory result) = ContractAddresses.GAME_LOOTBOX_MODULE.delegatecall(
            abi.encodeCall(IDegenerusGameLootboxModule.resolveAfkingBox, (_seedWallet(player), amount, word, uint16(0)))
        );
        if (!ok) assembly { revert(add(result, 32), mload(result)) }
    }
}

/// @dev Compare production resolutions from identical snapshots. Value is allowed to size
///      awards; it must not choose a different target-level roll roll.
contract RandomnessSeedInputsTest is DeployProtocol {
    address private constant PLAYER = address(0xB0B);
    bytes32 private constant OPENED = keccak256("LootBoxOpened(uint32,uint48,uint256,uint24,uint32,uint256,bool)");
    bytes32 private constant SPIN = keccak256("BoxSpin(uint32,uint64,uint256,uint256,uint256)");

    function setUp() public {
        _deployProtocol();
        vm.etch(address(game), type(SeedInputSeeder).runtimeCode);
        vm.deal(address(game), 100 ether);
        vm.deal(address(sdgnrs), 100 ether);
        _giveWalletId(PLAYER);
    }

    function _resolve(uint8 route, uint256 word, uint256 amount) private returns (uint256 result) {
        SeedInputSeeder host = SeedInputSeeder(payable(address(game)));
        host.seed(PLAYER, word, amount);
        vm.recordLogs();
        if (route == 0) game.mineRun(0);
        else if (route == 1) host.afking(PLAYER, amount, word);
        else {
            uint32 id = game.walletIdOf_g3120(PLAYER);
            GameFunding.reserve(amount);
            vm.prank(address(sdgnrs));
            game.resolveRedemptionLootbox(id, amount, word, 0, 1);
        }
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        // The box's own result is the first one emitted. A capped ETH spin recirculates its
        // excess into a further box whose events follow; that box is not this draw's identity.
        for (uint256 i; i < logs.length && !found; ++i) {
            if (logs[i].emitter != address(game) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == OPENED) {
                (, uint24 target,,,) = abi.decode(logs[i].data, (uint256, uint24, uint32, uint256, bool));
                result = target;
                found = true;
            } else if (logs[i].topics[0] == SPIN) {
                (uint64 betId,,,) = abi.decode(logs[i].data, (uint64, uint256, uint256, uint256));
                // The box-spin id is derived from its seed; payout and survival are not identity.
                result = uint256(betId) | (uint256(1) << 255);
                found = true;
            }
        }
        assertTrue(found, "production resolution emitted its result");
    }

    function testFuzz_BoxAmountDoesNotRerollIdentity(uint256 word, uint8 routeSeed) public {
        // Final words 0 and 1 are never published (they leave a request waiting):
        // map them into the deliverable domain instead of rejecting runs.
        word = word < 2 ? word + 2 : word;
        uint8 route = routeSeed % 3;
        {
            // First-box seeds: queued position 0, the subscriber ID, and redemption box 1.
            // Each root already identifies its request cohort and fixed owner.
            uint256 id = game.walletIdOf_g3120(PLAYER);
            uint256 seed = route == 0
                ? uint256(keccak256(abi.encode(
                    RngTags.BOX_OPEN, uint256(keccak256(abi.encode(RngTags.BOX_ORDER, word, uint256(0)))), uint256(1))))
                : route == 1
                    ? uint256(keccak256(abi.encode(RngTags.BOX_AFKING, word, id)))
                    : uint256(keccak256(abi.encode(RngTags.BOX_OPEN, word, uint256(1))));
            uint256 rewardRoll = uint16(seed >> 40) % 20;
            // Pass denomination intentionally chooses passes or a fallback spin from
            // the award size. Compare identity only when both sizes take the same branch.
            vm.assume(rewardRoll != 15 && rewardRoll != 16);
        }
        uint256 snapshot = vm.snapshotState();
        uint256 first = _resolve(route, word, 1 ether);
        vm.revertToState(snapshot);
        assertEq(_resolve(route, word, 2 ether), first, "amount must not change the draw");
    }

    /// @dev Pinned queued-entry word (route 0) whose first box draws the ETH spin and recirculates
    ///      part of its payout into a further box; found from the seed formula at (buffer 1,
    ///      position 0). The spin scores 5, which pays more than three times its stake.
    function test_BoxAmountIdentityWithCappedSpinRecirculation() public {
        uint256 word = 2082;
        uint256 snapshot = vm.snapshotState();
        SeedInputSeeder(payable(address(game))).seed(PLAYER, word, 1 ether);
        vm.recordLogs();
        game.mineRun(0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 results;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] != OPENED && logs[i].topics[0] != SPIN) continue;
            if (results == 0) {
                assertEq(logs[i].topics[0], SPIN, "the first box draws a spin");
                (uint64 betId,,,) = abi.decode(logs[i].data, (uint64, uint256, uint256, uint256));
                assertEq((betId >> 60) & 7, 2, "the first box draws the ETH spin");
            }
            ++results;
        }
        assertGt(results, 1, "the spin recirculates into a further box");
        vm.revertToState(snapshot);
        testFuzz_BoxAmountDoesNotRerollIdentity(word, 108);
    }
}
