// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DegenesisDeployProtocol} from "./helpers/DeployProtocol.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {RECORD_KIND_SPIN, RECORD_KIND_LUCKBOX, RECORD_KIND_BUY} from "../../contracts/interfaces/ICoinflip.sol";

/// @title RecordShareLiveReads
/// @notice The share a record claim takes (CoinflipCore._armBigRecord) is the floor plus the days
///         its category has gone unclaimed, capped, applied to the FLIP record pool and, at 1/500
///         scale, to the sDGNRS Reward pool. Every game-side arming site sits inside a purchase or
///         a wager, so the claim runs in the claimant's own transaction and no mining call reaches
///         it. These tests hold the two pools and the claim clock fixed, move the balances a
///         wallet can move from outside (ETH forced into the Game, the claimant's FLIP, the FLIP
///         supply, the Game's FLIP) and require the whole claim record to stay equal.
contract RecordShareLiveReadsTest is DegenesisDeployProtocol {
    address internal constant GAME = ContractAddresses.GAME;
    bytes32 private constant BIG_RECORD = keccak256("BigRecordUpdated(uint8,uint32,uint256,uint128,uint256)");

    address private holder;
    address private rival;
    address private donor;
    uint32 private holderId;
    uint32 private rivalId;
    uint256[4] private movesLanded;

    function setUp() public {
        _deployProtocol();
        holder = makeAddr("share_holder");
        rival = makeAddr("share_rival");
        donor = makeAddr("share_donor");
        _warpToDay(2);
        holderId = _giveWalletId(holder);
        rivalId = _giveWalletId(rival);
        vm.deal(donor, 1_000 ether);
    }

    /// @notice A claim nine days after the category's last one, repeated from one state under
    ///         twelve different sets of outside balances: the returned FLIP, the mark, both paid
    ///         legs and both pools after the claim are equal every time.
    function test_ClaimShareIgnoresBalancesAWalletCanMove() public {
        uint8[3] memory kinds = [RECORD_KIND_SPIN, RECORD_KIND_LUCKBOX, RECORD_KIND_BUY];
        for (uint256 k; k < kinds.length; ++k) {
            vm.prank(GAME);
            coinflip.armRecord(kinds[k], holderId, 10 ether);
        }
        _warpToDay(11);
        uint256 snap = vm.snapshotState();
        for (uint256 k; k < kinds.length; ++k) {
            vm.revertToState(snap);
            bytes32 quiet = _claim(kinds[k]);
            for (uint256 v = 1; v <= 12; ++v) {
                vm.revertToState(snap);
                assertEq(_move(v), 4, "vacuous: a balance move did not land");
                assertEq(_claim(kinds[k]), quiet, "the claim share read a balance a wallet can move");
            }
        }
    }

    /// @notice The compared claim pays: it takes FLIP from the record pool and sDGNRS from the
    ///         Reward pool, so an equal record is an equal paid share and not two empty claims.
    function test_TheComparedClaimPaysBothLegs() public {
        vm.prank(GAME);
        coinflip.armRecord(RECORD_KIND_SPIN, holderId, 10 ether);
        _warpToDay(11);
        uint256 pool = coinflip.recordPool();
        vm.recordLogs();
        vm.prank(GAME);
        uint256 claimed = coinflip.armRecord(RECORD_KIND_SPIN, rivalId, 12 ether);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(claimed, pool * (500 + 9 * 50) / 10_000, "floor plus nine days of the record pool");
        assertEq(coinflip.recordPool(), pool - claimed, "the record pool paid it");
        bool seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(coinflip) || logs[i].topics.length == 0 || logs[i].topics[0] != BIG_RECORD) continue;
            (, uint128 paid, uint256 sdgnrsPaid) = abi.decode(logs[i].data, (uint256, uint128, uint256));
            assertEq(paid, claimed, "the record names the FLIP paid");
            assertGt(sdgnrsPaid, 0, "the sDGNRS leg paid");
            seen = true;
        }
        assertTrue(seen, "the claim logged its record");
    }

    /// @notice Each balance move lands.
    function test_EveryBalanceMoveLands() public {
        for (uint256 v = 1; v <= 3; ++v) _move(v);
        for (uint256 i; i < 4; ++i) assertEq(movesLanded[i], 3, "a balance move did not land");
    }

    /// @dev The requested day and the wall clock, both just inside day `d`.
    function _warpToDay(uint24 d) private {
        _setRequestedFixtureDay(d);
        vm.warp((uint256(d - 1) + ContractAddresses.DEPLOY_DAY_BOUNDARY) * 1 days + 82_620 + 1);
    }

    /// @dev The rival's claim on the standing mark: its record, the FLIP handed back and both
    ///      pools afterwards, in one digest.
    function _claim(uint8 kind) private returns (bytes32 digest) {
        vm.recordLogs();
        vm.prank(GAME);
        uint256 claimed = coinflip.armRecord(kind, rivalId, 12 ether);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertGt(claimed, 0, "vacuous: the claim took nothing from the record pool");
        digest = keccak256(abi.encode(claimed, coinflip.recordPool()));
        uint256 records;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(coinflip) || logs[i].topics.length == 0 || logs[i].topics[0] != BIG_RECORD) continue;
            digest = keccak256(abi.encode(digest, logs[i].topics, logs[i].data));
            ++records;
        }
        assertEq(records, 1, "one record per claim");
    }

    /// @dev Four balances moved by amounts of their own: ETH forced into the Game, FLIP minted
    ///      to the claimant and to a bystander (which also moves the supply), FLIP sent to the
    ///      Game's address.
    function _move(uint256 v) private returns (uint256 landed) {
        vm.deal(donor, donor.balance - (v * 1 ether + v));
        vm.deal(GAME, GAME.balance + v * 1 ether + v);
        ++landed;
        ++movesLanded[0];
        vm.prank(GAME);
        coin.mintForGame_g152734(rival, v * 1_000 + 7 * v);
        ++landed;
        ++movesLanded[1];
        vm.prank(GAME);
        coin.mintForGame_g152734(donor, v * 333 + 3 * v);
        ++landed;
        ++movesLanded[2];
        vm.prank(donor);
        try coin.transfer(GAME, v * 5 + v) {
            ++landed;
            ++movesLanded[3];
        } catch {}
    }
}
