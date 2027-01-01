// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {GamePoolSlots} from "../helpers/GamePoolSlots.sol";

import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @dev Drives _prizePoolTarget over the real storage layout without pinning a single slot:
///      inheriting the storage base gets the compiler to resolve every offset, so a layout
///      change cannot silently corrupt what these assertions read.
contract CenturyTargetHarness is DegenerusGameStorage {
    function setLevelPool(uint24 lvl, uint256 pool) external {
        _setLevelPrizePool(lvl, pool);
    }

    function pushCentury(uint128 pool) external {
        centuryPrizePools.push(pool);
    }

    function target(uint24 purchaseLvl) external view returns (uint256) {
        return _prizePoolTarget(purchaseLvl);
    }
}

/// @title CenturyPoolDoubling -- regression suite for the century (x00) prize-pool
///        doubling floor in DegenerusGameStorage._prizePoolTarget.
///
/// @notice A century level's next-pool ratchet target is the previous level's recorded
///         pool raised to a curved multiple of the previous century's achieved pool — the
///         newest entry of centuryPrizePools, empty until the first x00 purchase->jackpot
///         transition pushes one: 2x by default, 1.5x above 500k ETH, 1.3x above 1M ETH.
///         An empty history imposes no floor, and non-century levels use the plain ratchet.
///         No target passes 50 million ETH.
///
///         The target math is pinned against a storage harness, so the table costs no slot
///         constants. The redeem gate is pinned against the REAL deployed game, which is
///         the only part that needs raw storage seeding.
contract CenturyPoolDoublingTest is DeployProtocol {
    // Slot positions (confirmed via `forge inspect DegenerusGame storageLayout`).
    uint256 private constant PRIZE_POOLS_PACKED_SLOT = GameSlots.PRIZE_POOLS_PACKED; // [future:128][next:128]
    uint256 private constant CENTURY_POOLS_SLOT = GameSlots.CENTURY_PRIZE_POOLS; // uint128[] centuryPrizePools

    uint256 private constant REDEEM_QTY = 4000; // 10 whole tickets, above the min buy-in

    address private buyer;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        buyer = makeAddr("century_buyer");
        vm.deal(address(game), 5_000 ether);
        _giveWalletId(buyer);
        _mintFlipAsGame(buyer, 1_000_000);
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _harness(uint24 prevLvl, uint256 ratchet)
        internal
        returns (CenturyTargetHarness h)
    {
        h = new CenturyTargetHarness();
        h.setLevelPool(prevLvl, ratchet);
    }

    function _setLevelPrizePool(uint24 lvl, uint256 pool) internal {
        GamePoolSlots.write(address(game), lvl, pool);
    }

    /// @dev Seed the real game's century history with one completed century. A dynamic
    ///      uint128[] keeps its length at its own slot and its elements from
    ///      keccak256(slot), two to a word — so element 0 is the low half of that word.
    function _seedCenturyHistory(uint128 pool) internal {
        vm.store(
            address(game),
            bytes32(CENTURY_POOLS_SLOT),
            bytes32(uint256(1))
        );
        vm.store(
            address(game),
            keccak256(abi.encode(CENTURY_POOLS_SLOT)),
            bytes32(uint256(pool))
        );
    }

    function _setNextPool(uint128 next) internal {
        uint256 packed = uint256(
            vm.load(address(game), bytes32(PRIZE_POOLS_PACKED_SLOT))
        );
        vm.store(
            address(game),
            bytes32(PRIZE_POOLS_PACKED_SLOT),
            bytes32((packed & ~((uint256(1) << 128) - 1)) | uint256(next))
        );
    }

    function _redeem() internal returns (bool ok) {
        vm.prank(buyer);
        (ok, ) = address(game).call(
            abi.encodeWithSelector(
                game.redeemFlip.selector,
                uint32(0),
                REDEEM_QTY
            )
        );
    }

    // ---------------------------------------------------------------------
    // Pre-first-century state (real game)
    // ---------------------------------------------------------------------

    /// @notice The history starts empty and an empty history imposes no floor: level 100
    ///         runs on the plain ratchet until a century has completed.
    function testEmptyHistoryImposesNoFloor() public {
        (, uint256 century100, , , , ) = game.getGrowth(100);
        assertEq(century100, 0, "history must start empty");
        _writeLevel(99); // purchase level 100, no century completed yet
        _setLevelPrizePool(99, 60 ether);
        assertEq(game.prizePoolTargetView(), 60 ether, "empty history must leave the plain ratchet");
    }

    // ---------------------------------------------------------------------
    // Target math (harness — no slot constants)
    // ---------------------------------------------------------------------

    /// @notice Century purchase level (100): the doubling floor binds when it exceeds the
    ///         plain ratchet base.
    function testCenturyFloorRaisesTarget() public {
        CenturyTargetHarness h = _harness(99, 60 ether);
        h.pushCentury(100 ether);
        assertEq(h.target(100), 200 ether, "target must be 2x the previous century pool");
    }

    /// @notice Century purchase level: the plain ratchet base wins when it already exceeds
    ///         double the previous century pool.
    function testCenturyRatchetWinsWhenAboveFloor() public {
        CenturyTargetHarness h = _harness(99, 300 ether);
        h.pushCentury(100 ether);
        assertEq(h.target(100), 300 ether, "ratchet base must win above the century floor");
    }

    /// @notice Curve mid tier: above 500k ETH the floor multiplier tapers to 1.5x.
    function testCenturyCurveMidTier() public {
        CenturyTargetHarness h = _harness(99, 60 ether);
        h.pushCentury(600_000 ether);
        assertEq(h.target(100), 900_000 ether, "floor must be 1.5x above 500k ETH");
    }

    /// @notice Curve top tier: above 1M ETH the floor multiplier tapers to 1.3x.
    function testCenturyCurveTopTier() public {
        CenturyTargetHarness h = _harness(99, 60 ether);
        h.pushCentury(2_000_000 ether);
        assertEq(h.target(100), 2_600_000 ether, "floor must be 1.3x above 1M ETH");
    }

    /// @notice Curve boundaries are strict: exactly 500k stays 2x, exactly 1M stays 1.5x.
    function testCenturyCurveBoundaries() public {
        CenturyTargetHarness a = _harness(99, 60 ether);
        a.pushCentury(500_000 ether);
        assertEq(a.target(100), 1_000_000 ether, "exactly 500k must still be 2x");

        CenturyTargetHarness b = _harness(99, 60 ether);
        b.pushCentury(1_000_000 ether);
        assertEq(b.target(100), 1_500_000 ether, "exactly 1M must still be 1.5x");
    }

    /// @notice Non-century purchase level (99): the century history is ignored entirely.
    function testNonCenturyIgnoresCenturyHistory() public {
        CenturyTargetHarness h = _harness(98, 60 ether);
        h.pushCentury(1_000 ether);
        assertEq(h.target(99), 60 ether, "non-century target must be the plain ratchet");
    }

    /// @notice Only the NEWEST century governs the floor — the history is a log, not a sum.
    function testFloorTracksTheNewestCentury() public {
        CenturyTargetHarness h = _harness(199, 60 ether);
        h.pushCentury(100 ether); // century 1
        h.pushCentury(400 ether); // century 2 — the one that must bind
        assertEq(h.target(200), 800 ether, "floor must follow the newest century");
    }

    /// @notice No level asks for more than 50 million ETH, a century level included.
    function testTargetStopsAtTheCap() public {
        CenturyTargetHarness h = _harness(98, 50_000_000 ether);
        assertEq(h.target(99), 50_000_000 ether, "the cap itself is a normal target");
        h.setLevelPool(98, 50_000_000 ether - 1);
        assertEq(h.target(99), 50_000_000 ether - 1, "and nothing changes below it");
        h.setLevelPool(98, 80_000_000 ether);
        assertEq(h.target(99), 50_000_000 ether, "a bigger level doesn't raise the next target past it");

        h.setLevelPool(99, 60 ether);
        h.pushCentury(38_000_000 ether);
        assertEq(h.target(100), 49_400_000 ether, "1.3x below the cap");
        h.pushCentury(40_000_000 ether);
        assertEq(h.target(100), 50_000_000 ether, "1.3x past it stops at the cap");
    }

    /// @notice In the real game the capped level is full just past 50 million ETH.
    function testRedeemGateOpensPastTheCap() public {
        _writeLevel(98);
        _setLevelPrizePool(98, 80_000_000 ether);
        assertEq(game.prizePoolTargetView(), 50_000_000 ether);
        _setNextPool(50_000_000 ether);
        assertFalse(_redeem(), "exactly at the cap the level isn't full yet");
        _setNextPool(50_000_000 ether + 1);
        assertTrue(_redeem(), "one wei more fills it");
    }

    // ---------------------------------------------------------------------
    // FLIP redeem gate (real game)
    // ---------------------------------------------------------------------

    /// @notice At a century purchase level the redeem window stays shut while nextPool
    ///         clears the plain ratchet but not the doubling floor.
    function testRedeemGateEnforcesCenturyFloor() public {
        _writeLevel(99);
        _setLevelPrizePool(99, 60 ether);
        _seedCenturyHistory(100 ether);
        assertEq(game.prizePoolTargetView(), 200 ether, "setup: seeded history must raise the target");
        _setNextPool(150 ether); // > 60 ratchet, < 200 floor
        assertFalse(_redeem(), "redeem must revert below the century doubling floor");
    }

    /// @notice Once nextPool strictly exceeds the doubled floor the window opens.
    function testRedeemGateOpensAboveCenturyFloor() public {
        _writeLevel(99);
        _setLevelPrizePool(99, 60 ether);
        _seedCenturyHistory(100 ether);
        // Without this the case is vacuous: an unseeded history leaves the target at the
        // 60-ETH ratchet, which 201 clears for the wrong reason.
        assertEq(game.prizePoolTargetView(), 200 ether, "setup: seeded history must raise the target");
        _setNextPool(201 ether); // > 200 floor
        assertTrue(_redeem(), "redeem should succeed above the century doubling floor");
    }
}
