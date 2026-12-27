// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {ClaimablePoolIdentity} from "../helpers/ClaimablePoolIdentity.sol";
import {DegenesisDeployProtocol} from "../helpers/DeployProtocol.sol";
import {SolvencyActionHandler} from "./SolvencyActionHandler.sol";

/// @title SolvencyActionHandlerDegenesis -- the Degenesis actions are reachable on the day-1 timeline.
contract SolvencyActionHandlerDegenesis is DegenesisDeployProtocol {
    SolvencyActionHandler internal h;
    address internal actor;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        mockVRF.fundSubscription(1, 1_000 ether);
        for (uint256 i; i < 100 && !game.rngLocked(); ++i) game.mineRun(0);
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), 777);
        _finishReadConsumers(); // Fresh request 2 opens Degenesis cohort 1.
        vm.deal(address(game), 5_000_000 ether);
        h = new SolvencyActionHandler(game, mockVRF, 5, true);
        actor = h.actors(1);
    }

    function testDegenesisBuyEarnsCreditAndSplitsAtTheDailyRequest() public {
        // A credit-earning purchase then a Degenesis buy, once per payment mode.
        for (uint256 mode; mode < 4; ++mode) h.buyDegenesis(1, 1 ether, 1 ether, mode);
        assertGt(h.ghost_degenesisBuys(), 0, "a Degenesis box was bought");
        assertGt(h.ghost_degenesisVolume(), 0, "volume recorded");
        assertGt(h.ghost_degenesisClaimableFunded(), 0, "a buy drew claimable or afking");
        assertEq(ClaimablePoolIdentity.vaultBudget(address(game)), 0, "nothing splits before the day seals");

        h.warpDay();
        h.advance(1, 7);
        h.advance(1, 8);
        assertGt(ClaimablePoolIdentity.vaultBudget(address(game)), 0, "the daily request split the sealed cohort into the Vault budget");

        h.spendVaultBudget(400, 0, 1);
        assertEq(h.ghost_vaultSpends(), 1, "the Vault spent budget on a ticket");
    }
}
