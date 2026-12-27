// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {IDegenerusGameAdvanceModule} from "../../contracts/interfaces/IDegenerusGameModules.sol";
import {NewSlotCensus} from "./NewSlotCensus.sol";
import {WalletSeed} from "./WalletSeed.sol";

/// @dev Mixed into seeders etched over the Game. Holds no storage.
abstract contract DailyPhaseProbe {
    /// @dev Gross gas of one production daily-phase checkpoint in isolation.
    function measuredDailyPhase(uint256 allowance) external returns (bool done, uint256 grossGas) {
        bytes memory data = abi.encodeWithSelector(IDegenerusGameAdvanceModule.runDailyPhase_g2582.selector, allowance);
        uint256 beforeGas = gasleft();
        (bool ok, bytes memory returned) = ContractAddresses.GAME_ADVANCE_MODULE.delegatecall(data);
        grossGas = beforeGas - gasleft();
        if (!ok) assembly ("memory-safe") { revert(add(returned, 32), mload(returned)) }
        (, done,) = abi.decode(returned, (bool, bool, uint256));
    }
}

/// @dev The forced subscriber seat draw, for seeders etched over the Game.
abstract contract SeatDrawSeeder is WalletSeed {
    /// @dev The day's subscriber seat draw pays a wallet with no coinflip stake: its credit
    ///      creates a slot.
    function forceSeatDraw() external {
        _seedSeatDrawWinner(_recordedDailyWord(rngRequestDay));
        if (_afkingEndpointDay < 2) _afkingEndpointDay = 200;
    }
}

abstract contract NewSlotCensusLogger is Test {
    /// @dev Log the number of created slots per account.
    function _logCensus(NewSlotCensus.Census memory c) internal {
        for (uint256 k; k < c.n; ++k) {
            bool seen;
            for (uint256 j; j < k; ++j) if (c.account[j] == c.account[k]) seen = true;
            if (seen) continue;
            emit log_named_address("  new slots in", c.account[k]);
            emit log_named_uint("    count", NewSlotCensus.countOf(c, c.account[k]));
        }
    }
}
