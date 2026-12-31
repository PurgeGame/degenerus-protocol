// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {RecyclingState} from "../../helpers/RecyclingState.sol";
import {GameSlots} from "../../helpers/GameSlots.sol";
import {DeployProtocol} from "./DeployProtocol.sol";

/// @dev Engine drivers, box-queue readers and reward-roll oracles shared by the ordinary-lootbox suites.
abstract contract OrdinaryLootboxFixture is DeployProtocol {
    /// @dev Finish every read consumer of the delivered cohorts. A shut craps window the day
    ///      bound to the write buffer rides the next request, which the engine makes as mid-day
    ///      work; answer and drain it too, so a fresh request is admissible.
    function _settleIdle() internal {
        for (uint256 i; i < 20; ++i) {
            uint256 request = mockVRF.lastRequestId();
            if (request != 0) {
                (,, bool done) = mockVRF.pendingRequests(request);
                if (!done) mockVRF.fulfillRandomWords(request, uint256(keccak256(abi.encode("trailing", i))) | 2);
            }
            _finishReadConsumers();
            if (!game.advanceDue() && game.rngComplete()) return;
            if (game.advanceDue()) game.mineRun(0);
        }
        revert("harness: cohorts never settled");
    }

    function _index() internal view returns (uint48) {
        return RecyclingState.writeBuffer(address(game));
    }

    function _entry(uint48 index, uint256 position) internal view returns (uint256) {
        return RecyclingState.boxEntry(address(game), index, position);
    }

    /// @dev An entry is spent once the read cursor of its sealed buffer has passed it. Queried only
    ///      after `index` was sealed: if a later request has since sealed the other buffer, the
    ///      cohort at `index` completed first (a request waits for every read consumer), so all its
    ///      entries are spent.
    function _spent(uint48 index, uint256 position) internal view returns (bool) {
        if (RecyclingState.readBuffer(address(game)) != index) return true;
        uint256 cursor = (uint256(vm.load(address(game), bytes32(GameSlots.BOX_CURSOR)))
            >> (GameSlots.BOX_CURSOR_OFFSET * 8)) & type(uint48).max;
        return cursor > position;
    }

    /// @dev Digest of a buffer's entries (count and words).
    function _entries(uint48 index) internal view returns (bytes32 digest) {
        uint256 n = RecyclingState.boxCount(address(game), index);
        digest = bytes32(n);
        for (uint256 p; p < n; ++p) digest = keccak256(abi.encode(digest, _entry(index, p)));
    }

    function _variance(uint256 seed) internal pure returns (uint256) {
        uint256 roll = uint24(seed >> 96) % 10_000;
        uint256[6] memory cut = [uint256(0), 100, 500, 2500, 7000, 10_000];
        uint256[5] memory lo = [uint256(40_000), 20_000, 10_000, 5923, 3600];
        uint256[5] memory hi = [uint256(65_000), 35_000, 16_000, 9923, 7200];
        for (uint256 i; i < 5; ++i) {
            if (roll < cut[i + 1]) return lo[i] + (roll - cut[i]) * (hi[i] - lo[i]) / (cut[i + 1] - cut[i] - 1);
        }
        revert("unreachable variance");
    }

    function _target(uint256 seed) internal pure returns (uint24) {
        return uint16(seed) % 100 < 25 ? 11 + uint16(seed >> 24) % 89 : 1 + uint8(seed >> 16) % 10;
    }
}
