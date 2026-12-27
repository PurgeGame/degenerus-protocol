// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

// VaultHistorySeeder is the storage seeder AdvanceCenturyConsolidationGas uses.

import {CoinflipStakeSetter} from "../helpers/CoinflipStakeSetter.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";

/// @dev The vault's auto-rebuy claim backlog: `span` staked, resolved days ending at `latest`,
///      one loss among them.
contract VaultHistorySeeder is CoinflipStakeSetter {
    function seedVaultHistory(bool sufficient, uint24 latest, uint24 span) external {
        address player = ContractAddresses.VAULT;
        PlayerCoinflipState storage s = playerState[degenerusGame.walletIdOf_g3120(player)];
        uint24 last = latest - span;
        s.claimableStored = 0;
        s.lastClaim = last;
        s.autoRebuyStartDay = last;
        s.autoRebuyEnabled = true;
        s.autoRebuyStop = 1;
        s.autoRebuyCarry = 0;
        uint24 lossDay = last + span / 2;
        for (uint24 day = last + 1; day <= latest; ++day) {
            // Stake lanes hold whole FLIP: the insufficient history stakes 1 FLIP a day.
            _setFlipStake(day, 1, sufficient ? 1000 : 1);
            _storeDayResult(day, 150, day != lossDay);
        }
    }
}
