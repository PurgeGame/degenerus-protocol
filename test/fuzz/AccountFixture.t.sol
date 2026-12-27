// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {DegenerusGameLens} from "../../contracts/DegenerusGameLens.sol";
import {IsDGNRS} from "../../contracts/interfaces/IsDGNRS.sol";
import {sDGNRS} from "../../contracts/sDGNRS.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {OwnerTargetCall} from "../helpers/OwnerTargetCall.sol";
import {RecyclingState} from "../helpers/RecyclingState.sol";
import {LoanDoors} from "../helpers/LoanDoors.sol";
import {WalletIdGameExt} from "./helpers/WalletIdHarness.sol";

/// @dev `WalletIdGameExt` plus the loan doors and further storage seeders. Every production
///      function is unchanged.
contract AccountGameHarness is WalletIdGameExt, LoanDoors {
    function x_bucketLength(uint24 lvl, uint8 trait) external view returns (uint256) {
        return _bucketLength(lvl, trait);
    }

    function x_setLevel(uint24 lvl) external { level = lvl; }
    function x_setLevelDgnrs(uint256 allocation) external { _setLevelDgnrsAllocation(allocation); }
    function x_setFoilRecord(uint24 lvl, uint32 id, uint256 w) external { foilRecord[lvl & 3][id] = w; }
    function x_setFoilDraw(uint24 day, uint256 w) external { dailyFoilDraw[day & 1] = w; }

    function x_creditClaimable(uint32 id, uint256 amount) external {
        _creditClaimableLogged(id, amount);
        claimablePool += uint128(amount);
    }

    /// @dev Queue loan collateral: `entries` raw entries for `id` at `lvl`.
    function x_seedLevel(uint32 id, uint24 lvl, uint32 entries) external { _queueEntries(id, lvl, entries, false); }

    function x_deityCount() external view returns (uint256) { return _deityCount(); }
    function x_deityIdAt(uint256 i) external view returns (uint32) { return _deityIdAt(i); }
    function x_deityPricePaid(uint32 id) external view returns (uint256) { return deityPassPricePaid[id]; }
}

/// @title AccountFixture -- shared Game harness, wallets, balance seeding, event decoding, and
///        acquired accounts built by a real loan and production seizure
abstract contract AccountFixture is DeployProtocol {
    bytes32 internal constant POOL_TRANSFER = keccak256("PoolTransfer(uint8,address,uint256)");
    bytes32 internal constant BET_PLACED = keccak256("DegeneretteBetPlaced(uint32,uint32,uint64,uint256)");
    bytes32 internal constant BET_RESOLVED = keccak256("DegeneretteResolved(uint32,uint32,uint64,uint256,uint32,bytes)");
    bytes32 internal constant BOX_SPIN = keccak256("BoxSpin(uint32,uint64,uint256,uint256,uint256)");
    bytes32 internal constant LOAN_SEIZED = keccak256("LoanSeized(uint32,uint32)");

    uint32 internal constant VAULT_ID = 1;
    uint32 internal constant SDGNRS_ID = 2;

    /// @dev The Degenerette bet buffer the fixtures place into (its word unset at placement).
    uint48 internal constant BET_INDEX = 1;

    AccountGameHarness internal ext;
    DegenerusGameLens internal accountLens;

    function _setUpAccountFixture() internal {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        vm.etch(address(game), address(new AccountGameHarness()).code);
        ext = AccountGameHarness(payable(address(game)));
        accountLens = new DegenerusGameLens();
        vm.deal(address(game), 1_000 ether);
    }

    // ---------------------------------------------------------------------
    // Accounts
    // ---------------------------------------------------------------------

    /// @dev An ordinary wallet with an ID and ETH.
    function _wallet(string memory name) internal returns (address a, uint32 id) {
        a = makeAddr(name);
        vm.deal(a, 1_000 ether);
        id = _giveWalletId(a);
    }

    /// @dev The lender contract for a reserved lender ID.
    function _lenderAddress(uint32 lender) internal view returns (address) {
        return lender == VAULT_ID ? address(vault) : address(sdgnrs);
    }

    /// @dev `seller` borrows against ordinary account `id` from `lender` (due level 1) and
    ///      defaults; the production seizure worker transfers the account. Balances below the full-term
    ///      amount survive the default; anything at or above it would repay instead. Leaves the
    ///      game at level 1 with the acquisition recorded.
    function _acquire(address seller, uint32 id, uint32 lender) internal returns (uint256 principal) {
        ext.x_seedLevel(id, 8, 400);
        uint256 lenderSdgnrs = _fixtureClaimable(SDGNRS_ID);
        if (lender == VAULT_ID) {
            // sDGNRS is preferred while it covers the principal; take it below that for the borrow.
            ext.setBalances(SDGNRS_ID, 1 ether, uint128(_fixtureAfking(SDGNRS_ID)));
            ext.x_creditClaimable(VAULT_ID, 100 ether);
            OwnerTargetCall.call(address(vault), abi.encodeCall(vault.setLiquidationBuyFallback, (true, 1 ether)), 0);
        } else {
            ext.x_creditClaimable(SDGNRS_ID, 500 ether);
        }
        DegenerusGameLens.LoanQuote memory q = accountLens.previewBorrow(address(game), id, 1, type(uint256).max);
        assertTrue(q.eligible, "fixture: borrow eligible");
        assertEq(q.lenderId, lender, "fixture: lender");
        principal = q.principal;
        uint256 keep = _fixtureBalances(id);
        vm.prank(seller);
        game.borrow(id, 1, type(uint256).max, principal);
        if (lender == VAULT_ID) {
            ext.setBalances(SDGNRS_ID, uint128(lenderSdgnrs), uint128(_fixtureAfking(SDGNRS_ID)));
        }
        // Drop what the borrow routed into the account so it defaults; earlier balances stay.
        ext.setBalances(id, uint128(keep), uint128(keep >> 128));
        ext.enterDue(1);
        vm.recordLogs();
        ext.seize();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool seized;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(game) && logs[i].topics[0] == LOAN_SEIZED
                && uint32(uint256(logs[i].topics[1])) == id) seized = true;
        }
        assertTrue(seized, "fixture: the seizure ran");
        assertEq(game.acquiredBuyer(id), lender, "fixture: acquired by the lender");
    }

    /// @dev The lender's FLIP position: the Vault's virtual mint allowance (FLIP minted to the
    ///      Vault becomes allowance); zero for sDGNRS, whose mints restake as redemption backing.
    function _lenderFlipMark(uint32 lender) internal view returns (uint256) {
        return lender == VAULT_ID ? coin.vaultMintAllowance() : 0;
    }

    /// @dev Expect the next FLIP mint for `lender` under its rule; call before the minting call.
    function _expectLenderFlip(uint32 lender) internal {
        if (lender == SDGNRS_ID) {
            vm.expectCall(address(coinflip), abi.encodeWithSignature("creditSdgnrsBacking(uint256)"));
        }
    }

    /// @dev After the minting call: the Vault's allowance grew by exactly `amount`.
    function _assertLenderFlip(uint32 lender, uint256 mark, uint256 amount) internal view {
        if (lender == VAULT_ID) assertEq(coin.vaultMintAllowance() - mark, amount, "FLIP to the Vault's allowance");
    }

    // ---------------------------------------------------------------------
    // Balances
    // ---------------------------------------------------------------------

    /// @dev Sum sDGNRS pool transfers to the expected payout recipient.
    function _poolTransfers(Vm.Log[] memory logs, address to) internal view returns (uint256 total) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(sdgnrs) || logs[i].topics[0] != POOL_TRANSFER) continue;
            if (address(uint160(uint256(logs[i].topics[2]))) == to) total += abi.decode(logs[i].data, (uint256));
        }
    }

    function _poolBalance(IsDGNRS.Pool pool) internal view returns (uint256) {
        return sdgnrs.poolBalance(sDGNRS.Pool(uint8(pool)));
    }

    // ---------------------------------------------------------------------
    // Degenerette bets
    // ---------------------------------------------------------------------

    /// @dev Make BET_INDEX the write buffer with its word unset, so placement is open, and give
    ///      the future pool depth for ETH wins.
    function _openBetBuffer() internal {
        RecyclingState.seedWriteBuffer(address(game), BET_INDEX);
        uint256 pools = uint256(vm.load(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED)));
        pools = (pools & ~(((uint256(1) << 128) - 1) << 128)) | (uint256(1_000_000 ether) << 128);
        vm.store(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED), bytes32(pools));
    }

    /// @dev The bet id of the newest DegeneretteBetPlaced in `logs`.
    function _placedBetId(Vm.Log[] memory logs) internal view returns (uint64 betId, uint32 player) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(game) && logs[i].topics[0] == BET_PLACED) {
                betId = uint64(uint256(logs[i].topics[3]));
                player = uint32(uint256(logs[i].topics[1]));
            }
        }
    }

    /// @dev Publish `word` on BET_INDEX and crank until bet `betId` resolves; returns the logs.
    function _resolveBet(uint256 word, uint64 betId) internal returns (Vm.Log[] memory logs) {
        _landSealedDayWord(BET_INDEX, word);
        RecyclingState.seedWriteBuffer(address(game), BET_INDEX ^ 1);
        vm.recordLogs();
        for (uint256 calls; calls < 16; ++calls) {
            vm.prank(makeAddr("bet_keeper"));
            try game.mineRun(0) {} catch (bytes memory reason) {
                bytes4 sel = bytes4(reason);
                if (reason.length == 4 && (sel == bytes4(keccak256("NoWork()")) || sel == bytes4(keccak256("RngNotReady()")))) {
                    break;
                }
                assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
            }
            // The view reads zero once the bet is marked processed.
            if (game.degeneretteBetInfo(BET_INDEX, betId) == 0) break;
        }
        logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(game) && logs[i].topics[0] == BET_RESOLVED
                && uint64(uint256(logs[i].topics[3])) == betId) found = true;
        }
        assertTrue(found, "fixture: the bet resolved");
    }
}
