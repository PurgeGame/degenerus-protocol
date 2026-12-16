// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {DecimatorPurchaseSeeder} from "./DecimatorAdvanceFlow.t.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {DegenerusGameLens} from "../../contracts/DegenerusGameLens.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";

/// @title DeityPurchaseDuringDecimatorStage -- a deity pass bought while the Decimator round settles.
/// @notice The x5 Decimator round draws its generated entries under the daily lock; the originals and the
///         payments run after the lock lifts, in the consumer stage that follows. The deity table is not
///         locked then, so deity passes are bought for the symbols of the day's winning traits between the
///         stage's mining calls (a winning symbol of 0 or 6 belongs to the Vault or sDGNRS: its purchase
///         is refused with `SymbolTaken`, and another symbol is bought in its place). At least one
///         winning trait's symbol is bought. The round's events, winners, stored generated owners, heap
///         and payouts equal a twin that buys nothing.
contract DeityPurchaseDuringDecimatorStage is DeployProtocol {
    DegenerusGameLens private lens;
    uint256 private constant WORD = 777;
    uint24 private constant DAY = 20;
    bytes32 private constant MINER_WORK = keccak256("MinerWork(address,uint8,uint256,uint256)");
    bytes32 private constant WINNING_TRAITS = keccak256("DailyWinningTraits(uint24,uint32)");

    uint32 internal packedTraits;
    uint256 internal bought;
    uint256 internal boughtInPhase1;
    uint256 internal boughtInPhase2;
    uint256 internal stageCalls;
    uint256 internal boughtWinning;
    uint256 internal refusedReserved;

    function setUp() public {
        _deployProtocol();
        mockVRF.fundSubscription(1, 1000e18);
        vm.warp(uint256(ContractAddresses.DEPLOY_DAY_BOUNDARY + DAY - 1) * 1 days + 82_621);
        lens = new DegenerusGameLens();
        bytes memory code = address(game).code;
        vm.etch(address(game), type(DecimatorPurchaseSeeder).runtimeCode);
        DecimatorPurchaseSeeder(address(game)).seed(true);
        vm.etch(address(game), code);
        _syncCoinflipFixtureDay(DAY - 1);
        _seedCrapsFixtureCursor(DAY - 1);
        vm.deal(address(game), 600 ether);
        vm.prank(address(0xA100));
        crapsBattle.setPreferredBoard(0, 3);
        for (uint160 i = 1; i <= 40; ++i) {
            address player = address(0xD000 + i);
            vm.prank(address(game));
            coin.mintForGame_g152734(player, 2000);
            vm.prank(player);
            coin.decimatorBurn(0, 2000, 0);
        }
        // The closing request, answered; mine until the daily lock lifts and the stage opens.
        uint256 beforeRequest = mockVRF.lastRequestId();
        for (uint256 calls; mockVRF.lastRequestId() == beforeRequest; ++calls) {
            require(calls < 1000, "harness: public request stalled");
            game.mineRun{gas: 10_000_000}(0);
        }
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), WORD);
        for (uint256 calls; calls < 1000; ++calls) {
            vm.recordLogs();
            game.mineRun{gas: 1_500_000}(0);
            _scan(vm.getRecordedLogs(), false);
            if (!game.rngLocked() && game.rngConsumerStage_g379() == 5) break;
            require(calls < 999, "harness: the Decimator stage never opened");
        }
    }

    function _scan(Vm.Log[] memory logs, bool fold) internal {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == WINNING_TRAITS && !fold) packedTraits = abi.decode(logs[i].data, (uint32));
            if (fold && logs[i].topics[0] != MINER_WORK) {
                digest = keccak256(abi.encode(digest, logs[i].topics, logs[i].data));
                ++logCount;
            }
        }
    }

    bytes32 internal digest;
    uint256 internal logCount;

    /// @dev The symbol (quadrant * 8 + low three bits) of each winning trait of the day.
    function _symbolOf(uint256 q) internal view returns (uint8) {
        uint8 trait = uint8(packedTraits >> (q * 8));
        return (trait >> 6) * 8 + (trait & 7);
    }

    /// @dev The round's stored state in four parts: round and plan, generated owners, the winner heap, and
    ///      the claimable balance of every entrant and of the bucket owner. The purchase's own money moves
    ///      the claimable pool and the buyer's balances by design, so those are not part of the payouts.
    function _stateParts() internal view returns (bytes32[4] memory d) {
        d[0] = keccak256(abi.encode(lens.decBattleRoundOf(address(game), 5), lens.decJackpotPlanOf(address(game), 5)));
        uint256 n = lens.decJackpotPlanOf(address(game), 5).generatedEntries;
        for (uint256 i = 1; i <= n; ++i) {
            d[1] = keccak256(abi.encode(d[1], vm.load(address(game), keccak256(abi.encode(uint64(i), GameSlots.DEC_GENERATED_OWNERS)))));
        }
        for (uint256 i; i < 200; ++i) d[2] = keccak256(abi.encode(d[2], vm.load(address(game), bytes32(GameSlots.DEC_BATTLE_HEAP + i))));
        for (uint160 i = 1; i <= 40; ++i) d[3] = keccak256(abi.encode(d[3], game.claimableWinningsOf(address(0xD000 + i))));
        d[3] = keccak256(abi.encode(d[3], game.claimableWinningsOf(address(0xA100))));
    }

    /// @dev Mine the round to its end in small steps. With `buy`, a deity pass for the next winning
    ///      trait's symbol is bought before each of the first calls of the stage.
    function _settle(bool buy) internal returns (bytes32 logs, bytes32[4] memory state) {
        digest = 0;
        logCount = 0;
        bought = 0;
        boughtInPhase1 = 0;
        boughtInPhase2 = 0;
        stageCalls = 0;
        boughtWinning = 0;
        refusedReserved = 0;
        uint256 q;
        for (uint256 calls; calls < 2000; ++calls) {
            uint8 phase = lens.decBattleRoundOf(address(game), 5).phase;
            if (phase == 3) break;
            if (!buy) emit log_named_uint(string.concat("call ", vm.toString(calls), " starts in phase"), phase);
            // Two purchases while the originals run (phase 1) and two while payments run (phase 2).
            // The winning traits' symbols come first, then other unowned symbols.
            if (buy && ((phase == 1 && boughtInPhase1 < 2) || (phase == 2 && boughtInPhase2 < 2))) {
                uint8 symbol = q < 4 ? _symbolOf(q) : uint8(9 + q);
                if (symbol == 0 || symbol == 6) {
                    _reservedRefused(symbol);
                    symbol = uint8(9 + q);
                }
                if (q < 4 && symbol == _symbolOf(q)) ++boughtWinning;
                ++q;
                _buyDeity(symbol, phase);
            }
            vm.recordLogs();
            game.mineRun{gas: 700_000}(0);
            _scan(vm.getRecordedLogs(), true);
            ++stageCalls;
        }
        assertEq(lens.decBattleRoundOf(address(game), 5).phase, 3, "the round finished");
        logs = digest;
        state = _stateParts();
    }

    /// @dev The Vault's and sDGNRS's symbols are taken: the purchase is refused and writes nothing.
    function _reservedRefused(uint8 symbol) internal {
        address buyer = address(uint160(0xDE1700 + symbol));
        vm.deal(buyer, 2_000 ether);
        vm.prank(buyer);
        (bool ok, bytes memory err) = address(game).call{value: 100 ether}(
            abi.encodeCall(game.purchaseDeityPass, (uint32(0), symbol, bytes32(0)))
        );
        assertFalse(ok, "a reserved symbol's purchase is refused");
        assertEq(bytes4(err), bytes4(keccak256("SymbolTaken()")), "refused with SymbolTaken");
        ++refusedReserved;
    }

    function _buyDeity(uint8 symbol, uint8 phase) internal {
        address buyer = address(uint160(0xDE1700 + symbol));
        vm.deal(buyer, 2_000 ether);
        assertEq(game.rngConsumerStage_g379(), 5, "the purchase lands inside the Decimator stage");
        assertFalse(game.rngLocked(), "the daily lock is lifted");
        vm.prank(buyer);
        game.purchaseDeityPass{value: 100 ether}(0, symbol, bytes32(0));
        ++bought;
        if (phase == 1) ++boughtInPhase1;
        if (phase == 2) ++boughtInPhase2;
    }

    function test_DeityPurchaseDuringDecimatorStage() public {
        assertEq(game.currentLvl(), 5, "the closing request moved the level to x5");
        assertEq(game.rngConsumerStage_g379(), 5, "the stage is open");
        assertGt(lens.decJackpotPlanOf(address(game), 5).generatedEntries, 0, "generated entries were drawn under the lock");
        for (uint256 q; q < 4; ++q) {
            uint8 s = _symbolOf(q);
            assertEq(uint256(vm.load(address(game), bytes32(GameSlots.DEITY_BY_SYMBOL + s))), 0, "the winning trait's deity symbol is unowned");
        }
        uint256 snap = vm.snapshotState();

        (bytes32 quiet, bytes32[4] memory quietState) = _settle(false);
        uint256 quietLogs = logCount;
        assertGt(quietLogs, 0, "the stage logged its work");
        assertGt(stageCalls, 2, "the stage took several mining calls");

        assertTrue(vm.revertToState(snap));
        (bytes32 acted, bytes32[4] memory actedState) = _settle(true);
        assertGt(boughtInPhase1, 0, "a deity pass was bought while the originals ran");
        assertGt(boughtInPhase2, 0, "a deity pass was bought while the payments ran");
        emit log_named_uint("passes bought", bought);
        emit log_named_uint("winning traits' symbols bought", boughtWinning);
        emit log_named_uint("reserved winning symbols refused", refusedReserved);
        assertGt(boughtWinning, 0, "a winning trait's symbol was bought");
        emit log_named_uint("bought in phase 1", boughtInPhase1);
        emit log_named_uint("bought in phase 2", boughtInPhase2);
        assertEq(logCount, quietLogs, "the stage logs the same events");
        assertEq(acted, quiet, "DecimatorRun, DecimatorRanked and DecimatorClaimed events equal the twin");
        assertEq(actedState[0], quietState[0], "the round and the plan equal the twin");
        assertEq(actedState[1], quietState[1], "the generated owners equal the twin");
        assertEq(actedState[2], quietState[2], "the winner heap equals the twin");
        assertEq(actedState[3], quietState[3], "the payouts equal the twin");
    }
}
