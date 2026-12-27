// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "./DeployProtocol.sol";

/// @dev Entry, day-drain and bucket-state helpers shared by the WWXRP draw tests.
abstract contract WwxrpDrawFixture is DeployProtocol {
    /// @dev Mint WWXRP to `player` and enter the daily draw with it (which also enters the
    ///      century incinerator when the level is an x99).
    function _enterAs(address player, uint256 amount) internal {
        vm.prank(address(game));
        wwxrp.mintPrize(player, amount);
        vm.prank(player);
        wwxrp.enterDraw(0, amount);
    }

    /// @dev Enter the draw with WWXRP `who` already holds. Returns false if the entry reverts.
    function _enter(address who, uint256 amount) internal returns (bool ok) {
        vm.prank(who);
        try wwxrp.enterDraw(0, amount) { ok = true; } catch {}
    }

    /// @dev Mine until the daily consumers of the delivered word are complete.
    function _finishDay() internal {
        for (uint256 i; i < 200; ++i) {
            (bool complete,,) = game.dailySessionState();
            if (complete) return;
            game.mineRun(type(uint32).max);
        }
        fail("daily consumers did not complete");
    }

    /// @dev Every header and entry of the day's ten buckets.
    function _dayState(uint24 day) internal view returns (bytes32 acc) {
        for (uint8 b; b < 10; ++b) {
            (uint256 raw, uint256 total, uint32 count) = wwxrp.bucketInfo(day, b);
            acc = keccak256(abi.encode(acc, b, raw, total, count));
            for (uint32 i; i < count; ++i) {
                (uint32 id, uint256 cum) = wwxrp.entryAt(day, b, i);
                acc = keccak256(abi.encode(acc, i, id, cum));
            }
        }
    }
}

/// @dev Request, delivery and outcome steps of a draw day.
abstract contract WwxrpRequestFixture is WwxrpDrawFixture {
    struct Outcome {
        bool prize;
        bool big;
        uint8 bucket;
        uint256 roll;
        uint256 total;
        uint32 entryIndex;
        uint32 winnerId;
        uint256 paid;
        bytes32 dayState;
    }

    /// @dev Mine until the daily request for the next logical day is outstanding. A stale
    ///      mid-day request on the way is answered so the crank can proceed.
    function _mineToRequest() internal {
        uint24 beforeDay = game.currentDayView_g542950();
        for (uint256 i; i < 200 && game.currentDayView_g542950() == beforeDay; ++i) {
            uint256 old = mockVRF.lastRequestId();
            if (old != 0 && !_fulfilled(old)) mockVRF.fulfillRandomWords(old, 777);
            game.mineRun(type(uint32).max);
        }
        assertEq(game.currentDayView_g542950(), beforeDay + 1, "daily request went out");
        assertFalse(_fulfilled(mockVRF.lastRequestId()), "request outstanding");
    }

    function _deliver(uint256 word) internal {
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), word);
    }

    function _fulfilled(uint256 id) internal view returns (bool result) {
        (,, result) = mockVRF.pendingRequests(id);
    }

    /// @dev Mirror of the contract's outcome hash derivation.
    function _h(uint256 tag, uint256 word) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(tag, word)));
    }

    /// @dev The recorded outcome of `day`; a prize is claimed and its payment measured.
    function _readAndClaim(uint24 day) internal virtual returns (Outcome memory o) {
        bool available;
        (available, o.prize, o.big, o.bucket, o.roll, o.total,) = wwxrp.previewOutcome(day);
        assertTrue(available, "word recorded");
        o.dayState = _dayState(day);
        if (!o.prize) return o;
        bool found;
        (found, o.entryIndex, o.winnerId) = wwxrp.findWinningEntry(day);
        assertTrue(found, "winning entry");
        address winner = _fixturePayee(o.winnerId);
        uint256 before = coinflip.coinflipAmount(winner);
        wwxrp.claim(day, o.entryIndex);
        o.paid = coinflip.coinflipAmount(winner) - before;
    }
}
