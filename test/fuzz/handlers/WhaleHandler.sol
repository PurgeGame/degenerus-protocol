// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import {DegenerusGame} from "../../../contracts/DegenerusGame.sol";
import {GameSlots} from "../../helpers/GameSlots.sol";

/// @title WhaleHandler -- Handler for whale pass, lazy pass, and deity pass operations
/// @notice Wraps whale mechanics with bounded inputs, multi-actor support,
///         and ghost variable ETH tracking for invariant tests.
contract WhaleHandler is Test {
    DegenerusGame public game;

    // --- Ghost variables ---
    uint256 public ghost_whalePassDeposited;
    uint256 public ghost_lazyPassDeposited;
    uint256 public ghost_deityPassDeposited;

    // --- Actor management ---
    address[] public actors;
    address internal currentActor;

    modifier useActor(uint256 seed) {
        currentActor = actors[bound(seed, 0, actors.length - 1)];
        _;
    }

    constructor(DegenerusGame game_, uint256 numActors) {
        game = game_;
        for (uint256 i = 0; i < numActors; i++) {
            // Use different address range than GameHandler to avoid collisions
            address actor = address(uint160(0xB0000 + i));
            actors.push(actor);
            vm.deal(actor, 200 ether);
        }
    }

    /// @notice Purchase whale pass with bounded quantity
    /// @param actorSeed Seed for actor selection
    /// @param qty Raw quantity, bounded to [1, 5]
    function purchaseWhalePass(
        uint256 actorSeed,
        uint256 qty
    ) external useActor(actorSeed) {
        if (game.gameOver()) return;

        qty = bound(qty, 1, 5);

        // A whale pass is 2.4 ETH at levels 0-3 and 4 ETH after (a boon discounts the first).
        // Always send 2.4 ETH per pass: a shortfall must come from claimable or AFKing funds,
        // otherwise the call reverts and is ignored. Overpayment is credited to AFKing.
        uint256 cost = 2.4 ether * qty;
        if (cost > currentActor.balance) return;

        vm.prank(currentActor);
        try game.purchaseWhalePass{value: cost}(0, qty, bytes32(0)) {
            ghost_whalePassDeposited += cost;
        } catch {}
    }

    /// @notice Purchase lazy pass
    /// @param actorSeed Seed for actor selection
    function purchaseLazyPass(uint256 actorSeed) external useActor(actorSeed) {
        if (game.gameOver()) return;

        // Lazy pass: 0.24 ETH at levels 0-2
        // At higher levels the cost varies -- we use a fixed price and let reverts handle mismatches
        uint256 cost = 0.24 ether;
        if (cost > currentActor.balance) return;

        vm.prank(currentActor);
        try game.purchaseLazyPass{value: cost}(0, bytes32(0)) {
            ghost_lazyPassDeposited += cost;
        } catch {}
    }

    /// @notice Purchase deity pass with bounded symbol ID
    /// @param actorSeed Seed for actor selection
    /// @param symbolId Raw symbol ID, bounded to [0, 31]
    function purchaseDeityPass(
        uint256 actorSeed,
        uint256 symbolId
    ) external useActor(actorSeed) {
        if (game.gameOver()) return;

        symbolId = bound(symbolId, 0, 31);

        // Deity pass list price with k passes sold: 24 + k*(k+1)/2 ETH. The five actors can
        // buy at most five, far below the sale count where the price starts doubling.
        uint256 sold = uint8(uint256(vm.load(address(game), bytes32(GameSlots.DEITY_PASS_SALES))));
        uint256 cost = 24 ether + (sold * (sold + 1) * 1 ether) / 2;
        if (cost > currentActor.balance) return;

        vm.prank(currentActor);
        try game.purchaseDeityPass{value: cost}(0, uint8(symbolId), bytes32(0)) {
            ghost_deityPassDeposited += cost;
        } catch {}
    }
}
