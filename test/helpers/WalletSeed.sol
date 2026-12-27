// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {EntropyLib} from "../../contracts/libraries/EntropyLib.sol";
import {RngTags} from "../../contracts/libraries/RngTags.sol";

/// @title WalletSeed — test-side wallet-table registration and decoding for storage harnesses
/// @notice Harnesses that extend Game storage (directly or through a module) mix this in to
///         register wallets the way production does (`_registerWallet`) and to read queue,
///         bucket and whale-pass state by address. Bucket and queue lanes hold wallet IDs.
abstract contract WalletSeed is DegenerusGameStorage {
    /// @dev Synthetic fixture membership, using the production two-ended physical layout: a
    ///      quantity-1 lane checkpointed at day 0.
    function _seedSubscriber(uint32 id, bool tickets) internal {
        uint256 count = _subscribers.length;
        uint256 position = tickets ? SUBSCRIBER_CAP - (count - _subBoxCount) : _subBoxCount++;
        _setSubLaneAt(position, uint256(id) | (tickets ? SUB_TICKETS_BIT : 0));
        _setSubscriberCount(count + 1);
        _setSubMetaLane(id, position + 1);
    }

    /// @dev Make the seat the subscriber draw picks on `word` a fresh wallet with a live run span.
    ///      The caller sets the AFKing endpoint day.
    function _seedSeatDrawWinner(uint256 word) internal returns (uint32 winner) {
        while (_subscribers.length < 2) {
            _seedSubscriber(_seedWallet(address(uint160(0x5EA70000 + _subscribers.length))), false);
        }
        uint256 len = _subscribers.length;
        uint256 boxes = _subBoxCount;
        uint256 idx = 1 + EntropyLib.hash2(RngTags.SUBSCRIBER_DRAW, word) % (len - 1);
        uint256 position = idx < boxes ? idx : SUBSCRIBER_CAP - (idx - boxes);
        winner = _seedWallet(address(uint160(0x5EA7F000)));
        _setSubLaneAt(position, uint256(winner));
        _setSubMetaLane(winner, (position + 1) | (uint256(1) << SUB_META_RUN_START_SHIFT));
    }

    function _clearSubscriberSet() internal {
        uint256 count = _subscribers.length;
        uint256 boxes = _subBoxCount;
        for (uint256 i; i < count; ++i) {
            uint256 position = i < boxes ? i : SUBSCRIBER_CAP - (i - boxes);
            uint32 id = uint32(_subLaneAt(position));
            _setSubMetaLane(id, 0);
            _setSubLaneAt(position, 0);
        }
        _setSubscriberCount(0);
        _subBoxCount = 0;
    }

    /// @dev Test-only account-key decoder for stored wallet IDs.
    function _walletKey(uint32 id) internal view returns (address) {
        return address(uint160(_walletElement(id)));
    }

    /// @dev Register `owner` through the production allocator (idempotent; paid admission
    ///      bypassed) and return its wallet ID. Storage etched without the Game constructor has
    ///      no reserved element 0 yet; reserve it first so no wallet ever gets ID 0.
    function _seedWallet(address owner) internal returns (uint32 id) {
        if (wallets.length == 0) wallets.push();
        (id,) = _registerWallet(owner, type(uint256).max);
    }

    /// @dev For Game storage etched without its constructor: reserve element 0 and register the
    ///      protocol wallets at their constant IDs, as deployment does.
    function _seedProtocolWallets() internal {
        require(_seedWallet(ContractAddresses.VAULT) == VAULT_WALLET_ID, "VAULT id");
        require(_seedWallet(ContractAddresses.SDGNRS) == SDGNRS_WALLET_ID, "SDGNRS id");
        require(_seedWallet(ContractAddresses.GNRUS) == GNRUS_WALLET_ID, "GNRUS id");
    }

    /// @dev Entry-owed record (`id << 48 | owed << 8 | rem`) for `owner` on queue key `key`;
    ///      zero for an unregistered owner.
    function _owedOf(uint24 key, address owner) internal view returns (uint80) {
        uint32 id = _walletIdOf(owner);
        return id == 0 ? 0 : _entryPacked(key, id);
    }

    /// @dev Account key named by bucket lane `k` (address(0) for an empty lane).
    function _bucketOwnerAt(uint24 lvl, uint8 trait, uint256 k) internal view returns (address) {
        return _walletKey(_bucketIdAtUnchecked(lvl, trait, k));
    }

    /// @dev Owner key in the low 160 bits and the entry-owed record above it.
    function _entryRecordOf(uint24 key, uint32 id) internal view returns (uint256) {
        return uint256(uint160(_walletKey(id))) | (uint256(_entryPacked(key, id)) << 160);
    }

    /// @dev Whale-pass half passes held by `owner` (zero when unregistered).
    function _halfPassesOf(address owner) internal view returns (uint256) {
        uint32 id = _walletIdOf(owner);
        return id == 0 ? 0 : _halfPassCount(id);
    }

    /// @dev Zero every entry-owed record queued on `key`, then release the queue root.
    function _consumeQueue(uint24 key) internal {
        uint256[] storage q = ticketQueue[_ticketQueueStorageKey(key)];
        uint256 n = _ticketQueueLength(key);
        for (uint256 i; i < n; ++i) _setEntryOwed(key, _tqPositionAt(q, i), 0);
        _releaseTicketQueue(key);
    }

    /// @dev Append a pack to foil cohort `key` at that cohort's count.
    function _foilAppend(uint24 key, uint256 pack) internal {
        uint256 i = _foilCount(key);
        uint256 s = _foilSlot(key, i);
        assembly ("memory-safe") { sstore(s, pack) }
        if (key == _foilWriteKey()) foilWriteCount = uint32(i + 1);
        else foilReadCount = uint32(i + 1);
    }

    /// @dev Ordered digest of `lvl`'s bucket lengths and lane owners, with the total entry count.
    function _bucketsDigest(uint24 lvl) internal view returns (bytes32 out, uint256 count) {
        for (uint256 t; t < 256; ++t) {
            uint256 n = _bucketLength(lvl, t);
            count += n;
            out = keccak256(abi.encode(out, t, n));
            for (uint256 i; i < n; ++i) out = keccak256(abi.encode(out, _bucketOwnerAt(lvl, uint8(t), i)));
        }
    }

    /// @dev Register `owner` and append its ID to the packed deity lanes.
    function _seedDeity(address owner) internal returns (uint32 id) {
        id = _seedWallet(owner);
        _pushDeityId(id);
    }

    /// @dev Set `owner`'s half-pass count to `n`, registering it first.
    function _seedHalfPasses(address owner, uint256 n) internal {
        uint32 id = _seedWallet(owner);
        _takeHalfPasses(id);
        if (n != 0) _addHalfPasses(id, n);
    }
}
