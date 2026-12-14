// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {RngSweepTwin} from "../helpers/RngSweepTwin.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";

/// @title RngSweepTwinMiddayBox -- the door sweep inside the mid-day box window
/// @notice A level-0 day is settled; boxes bought past the mid-day threshold take a mid-day
///         request. Its word is consumed by the crank with no doors (world A) and with the full
///         door sweep after the request, after the word, and between crank calls (worlds B).
///         Every record the crank emits while it consumes the word is the same in each world.
contract RngSweepTwinMiddayBox is RngSweepTwin {
    address internal constant SECOND_BUYER = address(0xB0E6);

    function setUp() public {
        _twinLevel0Fixture();
    }

    /// @dev Boxes and a Degenerette bet for the mid-day word, then the mid-day request.
    function _stageAndRequest() internal {
        _twinBox(1 ether);
        vm.deal(SECOND_BUYER, 10 ether);
        vm.prank(SECOND_BUYER);
        game.purchaseOrderFor{value: 1 ether}(
            0, 0, BoxOrderLib.boCustom(1 ether), bytes32(0), MintPaymentKind.DirectEth, false
        );
        _twinBet();
        _twinMineToRequest();
        require(!game.rngLocked(), "fixture: a mid-day request leaves the daily lock clear");
    }

    function _appliedTopic() internal pure override returns (bytes32) {
        return T_LOOTBOX_APPLIED;
    }

    function _kinds() internal pure override returns (string[][] memory k) {
        k = new string[][](2);
        k[0] = _boxKind();
        k[1] = _kind("DegeneretteResolved(uint32,uint32,uint64,uint256,uint32,bytes)");
    }


    /// @dev The standing guards only: a mid-day request takes no lock. The closing battle the
    ///      fixture leaves is still running, so closeBattle meets its own guard.
    function _pinDoors(uint8 point) internal override {
        point;
        bytes4[DOOR_COUNT] memory e = _standingGuards();
        e[D_CRAPS_CLOSE_BATTLE] = _err("BonusStillRunning()");
        _pinTable(e);
    }

    function test_middayBoxWordSelectsTheSameWithTheSweep() public {
        _stageAndRequest();
        uint256[3] memory words = [
            uint256(0x3a7d1c0e_55aa_9b31_c2d4_7e8f_0a1b_2c3d_4e5f_6071_8293_a4b5_c6d7_e8f9),
            0x1111_2222_3333_4444_5555_6666_7777_8888_9999_aaaa_bbbb_cccc_dddd_eeee_ffff_1234,
            0xfedc_ba98_7654_3210_0123_4567_89ab_cdef_f0e1_d2c3_b4a5_9687_7869_5a4b_3c2d_1e0f
        ];
        for (uint256 i; i < words.length; ++i) {
            _twin(words[i], 0);
        }
    }
}
