// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {World} from "./World.sol";
import {IBreak, IWorld} from "./Break.sol";
import {SolvencyObligations} from "../test/fuzz/helpers/SolvencyObligations.sol";
import {ContractAddresses} from "../contracts/ContractAddresses.sol";

/// @notice Runs one break and reports what it did, in the world of Check.t.sol or real/RealCheck.t.sol. It never fails on a
///         break that does nothing: check.py reads the Result logs and decides. BREAK is its creation code; BOUNTY_SEED
///         picks the numbers.
abstract contract Judge is World {
    uint256 internal constant FREEZE_DAYS = 120;
    bool private opened;
    bool private ran;

    function setUp() public {
        require(!opened, "once");
        opened = true;
        _open(vm.envUint("BOUNTY_SEED"));
    }

    function test_break() public {
        require(!ran, "once");
        ran = true;
        bytes memory code = vm.envBytes("BREAK");
        address made;
        assembly ("memory-safe") { made := create(0, add(code, 32), mload(code)) }
        require(made != address(0), "the break's constructor reverted");
        IBreak b = IBreak(made);
        breaker = made;
        isMine[breaker] = true;
        mine_.push(breaker);
        emit Result("goal", uint256(b.goal()));

        (bool finished, bytes memory why) = address(b).call(abi.encodeCall(IBreak.attack, (IWorld(address(this)))));
        breaker = address(0);
        emit Result("undone", _undone() ? 1 : 0);
        emit Result("attackFinished", finished ? 1 : 0);
        if (!finished) {
            emit Stopped(why);
            return;
        }
        emit Result("ownerUsed", ownerUsed ? 1 : 0);
        _reportMoney();
        _beforeCall();
        emit Result("endedEarly", endedEarly ? 1 : 0);
        emit Result("endingUnseen", endingUnseen ? 1 : 0);
        emit Result("emergencyInAttack", emergencyInAttack ? 1 : 0);
        emit Result("coordinatorChanged", admin.coordinator() != address(mockVRF) ? 1 : 0);
        _reportFreeze();
    }

    function _reportMoney() private {
        uint256 backing = SolvencyObligations.backing(game);
        uint256 owed = SolvencyObligations.obligations(game);
        emit Result("shortfall", owed > backing ? owed - backing : 0);
        for (uint256 i; i < 3; ++i) _settleLoss(i);
        emit Result("lostUnits", lost[0] + lost[4] + lost[6]);
        emit Result("lostWorth", _worth(lost));
        emit Result("lostPasses", lost[7] + lost[8]);
        uint256[FIELDS] memory unclaimed;
        unclaimed[4] = lost[9];
        emit Result("lostUnclaimedUnits", lost[9]);
        emit Result("lostUnclaimed", _worth(unclaimed));

        uint256[FIELDS] memory total;
        for (uint256 i; i < mine_.length; ++i) {
            uint256[FIELDS] memory h = holdings(mine_[i]);
            for (uint256 f; f < FIELDS; ++f) total[f] += h[f];
        }
        emit Result("ethNow", purse + total[0] + total[1] + total[2] + total[3]);
        emit Result("worthNow", purse + _worth(total));
        emit Result("ethStart", PURSE);
        _watchShares();
        emit Result("sharesCreated", sharesCreated);
        // Every DGNRS stands for one sDGNRS that its contract holds.
        uint256 wrapped = sdgnrs.balanceOf(address(dgnrs));
        emit Result("sharesUnbacked", dgnrs.totalSupply() > wrapped ? dgnrs.totalSupply() - wrapped : 0);
        emit Result("level", game.currentLvl());
    }

    /// @dev Ordinary days with everything working. Healthy: three days in a row get done, or the game ends the way its
    ///      rules say, from a level nobody filled in time. Anything else for 120 days is a freeze.
    function _reportFreeze() private {
        uint256 good;
        uint256 day;
        (bool overBefore,,) = this.ending();
        bool emergencyEnding;
        for (; day < FREEZE_DAYS && good < 3; ++day) {
            _nextDay();
            uint256 dayStart = vm.getBlockTimestamp();
            for (uint256 i; i < MAX_CALLS_PER_DAY; ++i) {
                bool delivered = _deliver();
                (bool wasOver,, bool emergency) = this.ending();
                (bool ok,) = _mineOnce();
                (bool isOver,,) = this.ending();
                // The emergency ending needs two weeks without a finished day. Earlier than that, the break itself let the
                // game stand still, which is not a freeze.
                if (!wasOver && emergency && isOver) {
                    if (day >= 12) emergencyEnding = true;
                    else emit Result("idleEnding", 1);
                }
                if (!ok && !delivered && !_deliver() && !_retry()) break;
            }
            // The game's own day counter stops with a frozen game, so the day has to have been completed today.
            (bool complete,, uint48 completedAt) = game.dailySessionState();
            bool done = game.gameOver() || (complete && completedAt >= dayStart && !game.rngLocked());
            good = done ? good + 1 : 0;
        }
        emit Result("daysToRecover", day);
        emit Result("frozen", good < 3 ? 1 : 0);
        emit Result("emergencyEnding", !overBefore && emergencyEnding ? 1 : 0);
        emit Result("endedEarlyAfter", endedEarly ? 1 : 0);
        _reportStuckWinnings();
    }

    /// @dev The owner's timed retry, for a number that arrived and was refused.
    function _retry() private returns (bool) {
        vm.prank(ContractAddresses.OWNER_GOVERNANCE);
        try admin.retryGameRng() { return _deliver(); } catch { return false; }
    }

    /// @dev Every other player takes out what the game says is theirs.
    function _reportStuckWinnings() private {
        uint256 stuck;
        if (!game.isFinalSwept()) {
            for (uint256 i; i < 3; ++i) {
                address who = players[i];
                if (game.walletIdOf_g3120(who) == 0) continue;
                if (game.claimableWinningsOf(who) > 1) {
                    vm.prank(who, who);
                    try game.claimWinnings(0, type(uint256).max) {} catch {}
                }
                uint256 afking = game.afkingFundingOf(who);
                if (afking != 0) {
                    vm.prank(who, who);
                    try game.withdrawAfkingFunding(0, afking) {} catch {}
                }
                uint256 left = game.claimableWinningsOf(who);
                stuck += (left > 1 ? left - 1 : 0) + game.afkingFundingOf(who);
            }
        }
        emit Result("stuckWinnings", stuck);
    }
}
