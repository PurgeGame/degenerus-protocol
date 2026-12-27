// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {StageDayFixture} from "./CompleteDayFixtures.sol";
import {BitPackingLib} from "../../../contracts/libraries/BitPackingLib.sol";
import {GameSlots} from "../../helpers/GameSlots.sol";

/// @notice Shared state and seeders of the V61 afking-payment and curse suites. The seeders write the
///         canonical Game layout with vm.store.
abstract contract V61Fixture is StageDayFixture {
    uint256 internal constant BALANCES_PACKED_SLOT = GameSlots.BALANCES_PACKED; // [afking:hi128 | claimable:lo128]
    uint256 internal constant CLAIMABLE_POOL_SLOT = GameSlots.CLAIMABLE_POOL; // uint128 @ byte 16
    uint256 internal constant CLAIMABLE_POOL_OFFBYTES = 16;
    uint256 internal constant MINTPACKED_SLOT = GameSlots.MINT_PACKED;

    // mintPacked_ field shifts (BitPackingLib).
    uint256 internal constant DAY_SHIFT = BitPackingLib.DAY_SHIFT; // lastEthDay (24 bits)
    uint256 internal constant DEITY_SHIFT = BitPackingLib.HAS_DEITY_PASS_SHIFT; // HAS_DEITY_PASS (1 bit)
    uint256 internal constant CURSE_COUNT_SHIFT = BitPackingLib.CURSE_COUNT_SHIFT; // (5 bits)

    // Symbols 0 and 6 are the genesis deities (VAULT / SDGNRS); mint players from 1, skipping 6.
    uint8 private _nextDeityId = 1;

    /// @dev Deploy, move one day on, and seed the game day to 100 with that day's subscriber pass done.
    function setUp() public virtual {
        _deployProtocol();
        _t = block.timestamp + 1 days;
        vm.warp(_t);
        vm.deal(address(game), 5_000_000 ether);
        // maybeCurse's staleness basis is _currentMintDay() == dailyIdx (the monotonic advance counter, NOT
        // the wall clock). At fresh deploy dailyIdx == 1, so a lastEthDay-0 claimant would read as non-stale
        // (0 + 5 > 1). Seed dailyIdx to 100 (field-isolated RMW on slot 0) so a lastEthDay-0 claimant is stale
        // by construction (0 + 5 <= 100), and a "today" claimant (lastEthDay == 100) is non-stale.
        _seedDailyIdx(100);
        _finishSubscriptionWindow();
        _seedEndpoint(uint24(game.currentDayView_g542950()));
    }

    // =========================================================================
    // Seeders
    // =========================================================================

    /// @dev Set `who`'s claimable half to `amount`, moving claimablePool by the change in the half.
    function _seedClaimable(address who, uint256 amount) internal virtual {
        bytes32 slot = keccak256(abi.encode(uint256(_giveWalletId(who)), uint256(BALANCES_PACKED_SLOT)));
        uint256 packed = uint256(vm.load(address(game), slot));
        uint256 oldLow = uint128(packed);
        uint256 high = packed >> 128;
        vm.store(address(game), slot, bytes32((high << 128) | uint128(amount)));
        _bumpClaimablePool(int256(amount) - int256(oldLow));
    }

    /// @dev Adjust claimablePool (slot 1, byte 16, uint128) by a signed delta.
    function _bumpClaimablePool(int256 delta) internal {
        uint256 slot1 = uint256(vm.load(address(game), bytes32(uint256(CLAIMABLE_POOL_SLOT))));
        uint256 lowOther = slot1 & ((uint256(1) << (CLAIMABLE_POOL_OFFBYTES * 8)) - 1);
        uint256 pool = (slot1 >> (CLAIMABLE_POOL_OFFBYTES * 8)) & type(uint128).max;
        uint256 newPool = delta >= 0 ? pool + uint256(delta) : pool - uint256(-delta);
        vm.store(
            address(game),
            bytes32(uint256(CLAIMABLE_POOL_SLOT)),
            bytes32(lowOther | (uint256(uint128(newPool)) << (CLAIMABLE_POOL_OFFBYTES * 8)))
        );
    }

    function _seedField(address who, uint256 shift, uint256 mask, uint256 value) internal {
        bytes32 slot = keccak256(abi.encode(_giveWalletId(who), uint256(MINTPACKED_SLOT)));
        uint256 packed = uint256(vm.load(address(game), slot));
        packed &= ~(mask << shift);
        packed |= (value & mask) << shift;
        vm.store(address(game), slot, bytes32(packed));
    }

    function _seedCurse(address who, uint256 points) internal {
        _seedField(who, CURSE_COUNT_SHIFT, BitPackingLib.MASK_5, points);
    }

    function _seedLastEthDay(address who, uint256 day) internal {
        _seedField(who, DAY_SHIFT, BitPackingLib.MASK_24, day);
    }

    /// @dev Set the HAS_DEITY_PASS score bit (the activity-score deity bonus). It is not the DeityPass NFT
    ///      that smite's ownerOf gate reads.
    function _grantDeityPass(address who) internal {
        _seedField(who, DEITY_SHIFT, 0x1, 1);
    }

    /// @dev Seed the cached affiliate bonus (points at the CURRENT level) so the player has a positive base
    ///      activity score that the curse penalty can be measured against. Sets both the points and the level
    ///      so the cache is considered current by _playerActivityScore.
    function _seedAffiliateBase(address who, uint256 points) internal {
        _seedField(who, BitPackingLib.AFFILIATE_BONUS_POINTS_SHIFT, 0x3F, points); // 6-bit field
        _seedField(who, BitPackingLib.AFFILIATE_BONUS_LEVEL_SHIFT, 0xFFFFFF, game.currentLvl()); // cache "current"
    }

    /// @dev Field-isolated seed of dailyIdx (slot 0, byte 3, uint24) — preserves every other slot-0 field
    ///      (purchaseStartDay, level, gameOver, the FSM flags).
    function _seedDailyIdx(uint256 day) internal {
        // Wall time alone creates no game day: seed the logical headers, mirrors and Craps cursor,
        // and start the purchase phase on the seeded day so no purchase deadline has passed.
        _seedLogicalFixtureDay(uint24(day));
        _seedCrapsFixtureCursor(uint24(day));
        uint256 slot0 = uint256(vm.load(address(game), bytes32(uint256(0))));
        slot0 = (slot0 & ~uint256(0xFFFFFF)) | (day & 0xFFFFFF);
        vm.store(address(game), bytes32(uint256(0)), bytes32(slot0));
    }

    /// @dev Mark today's subscriber pass complete, which the fixture's seeded dailyIdx leaves undone: a
    ///      new run starts only once the day's pass has.
    function _seedEndpoint(uint24 day) internal {
        uint256 shift = GameSlots.AFKING_ENDPOINT_DAY_OFFSET * 8;
        bytes32 slot = bytes32(GameSlots.AFKING_ENDPOINT_DAY);
        uint256 word = uint256(vm.load(address(game), slot));
        vm.store(address(game), slot, bytes32((word & ~(uint256(0xFFFFFF) << shift)) | (uint256(day) << shift)));
    }

    // =========================================================================
    // Deity pass
    // =========================================================================

    /// @dev Mint a real soulbound deity pass (tokenId = symbolId 0-31) to a fresh holder via the GAME-gated
    ///      DegenerusDeityPass.mint, and return (holder, deityId). The ownerOf gate resolves to this holder.
    function _mintDeity(string memory name) internal returns (address holder, uint256 deityId) {
        holder = makeAddr(name);
        deityId = _nextDeityId++;
        if (deityId == 6) deityId = _nextDeityId++; // symbol 6 is the sDGNRS genesis deity
        vm.prank(address(game));
        deityPass.mint(holder, deityId);
    }
}
