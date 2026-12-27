// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";
import {DegenerusGameLens} from "../../contracts/DegenerusGameLens.sol";
import {PeripheralSlots} from "../helpers/PeripheralSlots.sol";

contract BoundedViewSeed is DegenerusGameStorage {
    /// @dev Every presence bit (plus the one past them) and every lane of both hero pools.
    function seedHeroWagers() external {
        lootboxRngPacked |= uint256(0x7f) << 24;
        for (uint256 key; key < 2; ++key) {
            for (uint256 quadrant; quadrant < 3; ++quadrant) dailyHeroWagers[key][quadrant] = type(uint256).max;
        }
    }

    function seedPools(uint24 day) external {
        for (uint32 issuer = VAULT_WALLET_ID; issuer <= SDGNRS_WALLET_ID; ++issuer) {
            uint256 index = _protocolBoonIndex(issuer);
            protocolBoonPools[index][day & 1] = ProtocolBoonPool(123, 456, 1, 0, day);
            protocolBoonEntries[index][day & 1][0] = ProtocolBoonEntry(1000 + issuer, 456, 1200);
        }
    }
}

contract BoundedPublicViewBoundsTest is DeployProtocol {
    function setUp() public { _deployProtocol(true); }

    function test_AllInvalidGovernanceSlotsStillReturnZero() public view {
        for (uint256 slot = 20; slot <= type(uint8).max; ++slot) {
            assertEq(gnrus.slotApproveWeight(gnrus.currentLevel(), uint8(slot)), 0);
        }
    }

    function test_AllInvalidDrawBucketsStillReturnZero() public {
        uint24 day = game.currentDayView_g542950();
        _plantDraw(day, 9);
        (uint256 raw, uint256 total, uint32 count) = wwxrp.bucketInfo(day, 9);
        assertEq(raw, 1); assertEq(total, 1); assertEq(count, 1);
        (uint32 id, uint256 cumulative) = wwxrp.entryAt(day, 9, 0);
        assertEq(id, 1); assertEq(cumulative, 1);
        for (uint256 bucket = 10; bucket <= type(uint8).max; ++bucket) {
            _plantDraw(day, bucket);
            (raw, total, count) = wwxrp.bucketInfo(day, uint8(bucket));
            assertEq(raw, 0); assertEq(total, 0); assertEq(count, 0);
            (id, cumulative) = wwxrp.entryAt(day, uint8(bucket), 0);
            assertEq(id, 0); assertEq(cumulative, 0);
        }
    }

    /// @dev A live one-entry header and its entry at the slots `(day, bucket)` indexes, in range or not.
    function _plantDraw(uint24 day, uint256 bucket) private {
        uint256 header = 1 | (uint256(1) << 96) | (uint256(1) << 192) | ((uint256(day) + 1) << 224);
        uint256 slot = PeripheralSlots.WW_DRAW_HEADER + uint256(day % 3) * 10 + bucket;
        vm.store(address(wwxrp), bytes32(slot), bytes32(header));
        uint256 key = (uint256(day % 3) << 40) | (bucket << 32);
        vm.store(address(wwxrp), keccak256(abi.encode(key, PeripheralSlots.WW_DRAW_ENTRY)), bytes32((uint256(1) << 96) | 1));
    }

    function test_InvalidIssuerDoesNotAliasEitherFundedPool() public {
        uint24 day = game.currentDayView_g542950();
        bytes memory original = address(game).code;
        vm.etch(address(game), vm.getDeployedCode("BoundedPublicViewBounds.t.sol:BoundedViewSeed"));
        BoundedViewSeed(address(game)).seedPools(day);
        vm.etch(address(game), original);
        DegenerusGameLens lens = DegenerusGameLens(deployCode("DegenerusGameLens.sol:DegenerusGameLens"));
        assertEq(lens.protocolBoonPool(address(game), address(vault), day).entryCount, 1);
        assertEq(lens.protocolBoonPool(address(game), address(sdgnrs), day).entryCount, 1);
        assertEq(lens.protocolBoonEntryAt(address(game), address(vault), day, 0).playerId, 1001);
        assertEq(lens.protocolBoonEntryAt(address(game), address(sdgnrs), day, 0).playerId, 1002);
        address[3] memory invalid = [address(0), address(0xA11CE), address(game)];
        for (uint256 i; i < invalid.length; ++i) {
            assertEq(lens.protocolBoonPool(address(game), invalid[i], day).entryCount, 0);
            assertEq(lens.protocolBoonPool(address(game), invalid[i], day).totalWeight, 0);
            assertEq(lens.protocolBoonEntryAt(address(game), invalid[i], day, 0).playerId, 0);
        }
    }

    function test_IneligibleHeroQuadrantsRemainZero() public {
        uint24 day = game.currentDayView_g542950();
        bytes memory original = address(game).code;
        vm.etch(address(game), vm.getDeployedCode("BoundedPublicViewBounds.t.sol:BoundedViewSeed"));
        BoundedViewSeed(address(game)).seedHeroWagers();
        vm.etch(address(game), original);
        assertEq(game.getDailyHeroWager(day, 0, 0), type(uint32).max);
        assertEq(game.getDailyHeroWager(day, 2, 7), type(uint32).max);
        for (uint256 quadrant = 3; quadrant <= type(uint8).max; ++quadrant) {
            assertEq(game.getDailyHeroWager(day, uint8(quadrant), 7), 0);
        }
        assertEq(game.getDailyHeroWager(day, 0, 8), 0);
        assertEq(game.getDailyHeroWager(day, 0, 255), 0);
    }
}
