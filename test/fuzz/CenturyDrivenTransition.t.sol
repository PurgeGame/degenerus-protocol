// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {GamePoolSlots} from "../helpers/GamePoolSlots.sol";

import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {OpenVrfRequest} from "../helpers/OpenVrfRequest.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @title CenturyDrivenTransition -- driven end-to-end proof of the century (x00)
///        prize-pool doubling floor through the REAL advance path.
///
/// @notice Drives the full protocol from level 0 through the level-200 transition with
///         organic mineFlip/VRF cycles (pool seeded via vm.store each level, tickets =
///         the constructor's perpetual vault/sDGNRS entries). Proves, in order:
///         1. level 100 carries NO century floor (snapshot still zero): its target is the
///            plain ratchet, and the transition snapshots the achieved pool;
///         2. after the century jackpot ends, _endPhase resets _levelPrizePool(100) to the
///            reachable x01 base while the century snapshot survives untouched;
///         3. at level 199's purchase phase the effective target is the curved floor
///            (2x the level-100 snapshot), not the plain ratchet;
///         4. a pool ABOVE the plain ratchet but BELOW the floor does NOT latch the
///            level-200 transition (and does not end the game);
///         5. a pool above the floor transitions into level 200, and the snapshot
///            advances to level 200's achieved pool.
contract CenturyDrivenTransitionTest is DeployProtocol {
    // Slot positions (confirmed via `forge inspect DegenerusGame storageLayout`).
    uint256 private constant PRIZE_POOLS_PACKED_SLOT = GameSlots.PRIZE_POOLS_PACKED; // [future:128][next:128]

    uint256 private simTime;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        simTime = block.timestamp;
        // Solvency backing for 200 levels of seeded pools and jackpot payouts.
        vm.deal(address(game), 100_000 ether);
        // The 200-level drive runs ~10k advance transactions; unmetered so the
        // cumulative burn stays under the harness per-test gas limit.
        vm.pauseGasMetering();
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _nextPool() internal view returns (uint256) {
        return
            uint256(
                vm.load(address(game), bytes32(PRIZE_POOLS_PACKED_SLOT))
            ) & ((uint256(1) << 128) - 1);
    }

    /// @dev Stamp `_sdgnrsBonusLevel` (uint24) without touching its slot-mates.
    function _stampSdgnrsBonusLevel(uint24 lvl) internal {
        bytes32 slot = bytes32(GameSlots.SDGNRS_BONUS_LEVEL);
        uint256 shift = GameSlots.SDGNRS_BONUS_LEVEL_OFFSET * 8;
        uint256 word = uint256(vm.load(address(game), slot));
        word = (word & ~(uint256(type(uint24).max) << shift)) | (uint256(lvl) << shift);
        vm.store(address(game), slot, bytes32(word));
    }

    /// @dev Zero futurePrizePool (the high half of the packed pools slot), keeping next.
    function _clearFuturePool() internal {
        uint256 packed = uint256(
            vm.load(address(game), bytes32(PRIZE_POOLS_PACKED_SLOT))
        );
        vm.store(
            address(game),
            bytes32(PRIZE_POOLS_PACKED_SLOT),
            bytes32(packed & ((uint256(1) << 128) - 1))
        );
    }

    function _levelPrizePool(uint24 lvl) internal view returns (uint256) {
        return GamePoolSlots.read(address(game), lvl);
    }

    /// @dev A century level's recorded achieved pool, read through the same public view the
    ///      growth market uses. Reading it rather than the raw slot keeps this test honest
    ///      about layout drift: the entry lives in centuryPrizePools, and getGrowth is
    ///      what resolves a century level to it. 0 until that century completes.
    function _centurySnapshot(uint24 centuryLvl) internal view returns (uint256 achieved) {
        (, achieved, , , , ) = game.getGrowth(centuryLvl);
    }

    function _fulfillVrfIfPending() internal {
        OpenVrfRequest.answer(
            mockVRF, uint256(keccak256(abi.encode(block.timestamp, game.currentLvl(), mockVRF.lastRequestId())))
        );
    }

    /// @dev Advance one calendar day: warp, then drive mineFlip + VRF fulfillment
    ///      until the day is fully drained (advance reverts NotTimeYet). The 300-call
    ///      budget covers the century jackpot days, whose metered multi-tx drain runs
    ///      far deeper than a normal daily cycle; an undrained remainder simply
    ///      carries into the next day's mid-day path.
    function _driveDay() internal {
        simTime += 1 days + 1;
        vm.warp(simTime);
        for (uint256 j = 0; j < 300; j++) {
            _fulfillVrfIfPending();
            (bool ok, ) = address(game).call(
                abi.encodeWithSignature("mineRun(uint32)", uint32(0))
            );
            if (!ok) break;
        }
    }

    // ---------------------------------------------------------------------
    // The driven century lifecycle
    // ---------------------------------------------------------------------

    function testCenturyTransitionRequiresCurvedPool() public {
        // --- Phase A: drive levels 1-99 organically with just-met targets ---
        // Seed nextPool a hair over the live target each purchase day, so each level's
        // recorded ratchet stays near bootstrap scale (~51 ETH by level 99).
        _driveToLevelPurchasePhase(99, 1500);

        // --- Phase B: no floor at the first century; the transition snapshots it ---
        uint256 plainRatchet = _levelPrizePool(99);
        assertGt(plainRatchet, 0, "ratchet base must be recorded");
        assertEq(_centurySnapshot(100), 0, "snapshot must still be zero before level 100");
        assertEq(
            game.prizePoolTargetView(),
            plainRatchet,
            "level-100 target must be the plain ratchet while the snapshot is zero"
        );

        // Fund the first century big so the level-200 floor sits far above later
        // ratchets: _endPhase reseeds _levelPrizePool(100) from 40% of futurePool, which
        // already holds the century spill and Phase A's skims, and each later level adds
        // its sDGNRS whale buy. The floor (2x the snapshot) grows by twice any added
        // funding while the restart base grows by at most 40% of it, so a large seed keeps
        // the level-199 ratchet well below the floor.
        // (The jackpot may run compressed — a target met this early legitimately
        // compresses the jackpot days, so _endPhase can reset _levelPrizePool(100)
        // within the same drive. The snapshot is the durable observable.)
        _raiseNextPool(30_000 ether);
        for (uint256 i = 0; i < 10 && game.currentLvl() < 100; i++) {
            _driveDay();
        }
        assertEq(game.currentLvl(), 100, "target-met pool must advance into level 100");

        uint256 achieved = _centurySnapshot(100);
        assertGe(
            achieved,
            30_000 ether,
            "transition must snapshot the achieved (funded) pool as the doubling base"
        );

        // --- Phase C: _endPhase resets the x01 base; the snapshot survives ---
        for (uint256 i = 0; i < 15 && game.currentLvl() < 101; i++) {
            if (!game.jackpotPhase() && !game.rngLocked()) {
                _raiseNextPool(game.prizePoolTargetView() + 0.01 ether);
            }
            _driveDay();
        }
        assertEq(game.currentLvl(), 101, "game must continue past the century");
        assertEq(sdgnrs.lastRecycledCentury(), 1, "first century recycled through real progression");
        assertLe(sdgnrs.totalSupply(), sdgnrs.centurySupplyCheckpoint());
        assertLt(sdgnrs.centurySupplyCheckpoint(), 1e24, "actual first-century burns keep supply below genesis");
        assertTrue(
            _levelPrizePool(100) != achieved,
            "endPhase must reset _levelPrizePool(100) to the x01 restart base"
        );
        assertEq(
            _centurySnapshot(100),
            achieved,
            "century snapshot must survive the endPhase reset"
        );

        // --- Phase D: the curved floor governs the level-200 target ---
        // The 4% purchase drip recycles the century's future-pool spill into each level's next
        // pool, so an organic drive compounds the plain ratchet far past the century floor. Keep
        // the future pool empty on every purchase day of this drive so the ratchet grows only by
        // each level's own inflow and the floor-vs-ratchet selection is what the assertions
        // exercise.
        for (uint256 day = 0; day < 1500; day++) {
            if (game.currentLvl() >= 199 && !game.jackpotPhase() && !game.rngLocked()) break;
            assertFalse(game.gameOver(), "game must not die during the drive");
            if (!game.jackpotPhase() && !game.rngLocked()) {
                _clearFuturePool();
                _raiseNextPool(game.prizePoolTargetView() + 0.01 ether);
            }
            _driveDay();
        }
        assertEq(game.currentLvl(), 199, "drive must reach level 199");
        assertFalse(game.jackpotPhase(), "level 199 must be in purchase phase");
        uint256 floor = 2 * achieved; // 2x tier: snapshot far below 500k ETH
        uint256 ratchet199 = _levelPrizePool(199);
        assertLt(
            ratchet199,
            floor,
            "setup: plain ratchet must sit below the century floor"
        );
        assertEq(
            game.prizePoolTargetView(),
            floor,
            "level-200 target must be the curved floor, not the ratchet"
        );

        // Above the plain ratchet but below the floor: the transition must NOT latch.
        // sDGNRS's once-per-level whale buy (up to 1,000 passes) and the future-pool drip those
        // buys feed are real ETH into the next pool that can clear the floor on their own.
        // Stamping its level-199 attempt and emptying the future pool keep this window on the floor.
        _stampSdgnrsBonusLevel(199);
        _raiseNextPool(ratchet199 + 100 ether);
        assertLt(_nextPool(), floor, "setup: pool must stay below the floor");
        for (uint256 i = 0; i < 4; i++) {
            _clearFuturePool();
            _driveDay();
        }
        assertEq(game.currentLvl(), 199, "sub-floor pool must not advance the century");
        assertFalse(
            game.jackpotPhase(),
            "sub-floor pool must not enter the century jackpot"
        );
        assertFalse(game.gameOver(), "sub-floor stall must not end the game");

        // --- Phase E: above the floor the transition proceeds; snapshot advances ---
        _raiseNextPool(floor + 0.01 ether);
        for (uint256 i = 0; i < 10 && game.currentLvl() < 200; i++) {
            _driveDay();
        }
        assertEq(game.currentLvl(), 200, "supra-floor pool must advance into level 200");
        uint256 achieved200 = _centurySnapshot(200);
        assertGt(
            achieved200,
            floor,
            "snapshot must advance to level 200's achieved pool, above its floor"
        );
        assertFalse(game.gameOver(), "game must be alive after the second century");
        for (uint256 i; i < 20 && sdgnrs.lastRecycledCentury() < 2; ++i) _driveDay();
        assertEq(sdgnrs.lastRecycledCentury(), 2, "second refill occurs only when level 200 finishes");
        assertLe(sdgnrs.totalSupply(), sdgnrs.centurySupplyCheckpoint());
    }

    /// @dev Drive organically (target seeded just-met each purchase day) until `lvl`'s
    ///      purchase phase is reached with the day drained and no RNG in flight.
    function _driveToLevelPurchasePhase(uint24 lvl, uint256 maxDays) internal {
        for (uint256 day = 0; day < maxDays; day++) {
            if (game.currentLvl() >= lvl && !game.jackpotPhase() && !game.rngLocked()) break;
            assertFalse(game.gameOver(), "game must not die during the drive");
            if (!game.jackpotPhase() && !game.rngLocked()) {
                _raiseNextPool(game.prizePoolTargetView() + 0.01 ether);
            }
            _driveDay();
        }
        assertEq(game.currentLvl(), lvl, "drive must reach the requested level");
        assertFalse(game.jackpotPhase(), "requested level must be in purchase phase");
    }
}
