// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "./DeployProtocol.sol";
import {ContractAddresses} from "../../../contracts/ContractAddresses.sol";
import {DegenerusGameLens} from "../../../contracts/DegenerusGameLens.sol";
import {MintPaymentKind} from "../../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../../helpers/BoxOrderLib.sol";

/// @dev Log filtering and engine driving for the suites that compare a session with and without
///      calls made after a VRF request.
abstract contract AfterRequestBase is DeployProtocol {
    error NoWork();
    error RngNotReady();

    /// @dev Amount words of other contracts' records, keyed by emitter and event: a coinflip stake
    ///      update's credit and running total, and an sDGNRS transfer's amount. Their topics (the
    ///      account, the day, the pool) are compared.
    function _otherAmountMask(address emitter, bytes32 topic0) internal pure virtual returns (uint256) {
        if (emitter == ContractAddresses.COINFLIP && topic0 == keccak256("CoinflipStakeUpdated(uint32,uint24,uint256,uint256)")) return 0x3;
        if (emitter == ContractAddresses.SDGNRS && topic0 == keccak256("Transfer(address,address,uint256)")) return 0x1;
        if (emitter == ContractAddresses.SDGNRS && topic0 == keccak256("PoolTransfer(uint8,address,uint256)")) return 0x1;
        return 0;
    }

    /// @dev A copy of `data` with each of its first eight words selected by `mask` set to zero.
    function _zeroWords(bytes memory data, uint256 mask) internal pure returns (bytes memory kept) {
        kept = bytes.concat(data);
        for (uint256 w; (w + 1) * 32 <= kept.length && w < 8; ++w) {
            if (mask & (uint256(1) << w) == 0) continue;
            assembly ("memory-safe") { mstore(add(add(kept, 32), mul(w, 32)), 0) }
        }
    }

    /// @dev Whether `a` is one of the protocol contracts.
    function _isProtocol(address a) internal pure returns (bool) {
        address[41] memory set = [
            ContractAddresses.CRAPS_LIFECYCLE_MODULE, ContractAddresses.GAME_ACTIONS_MODULE,
            ContractAddresses.GAME_PURCHASE_MODULE, ContractAddresses.ICONS_32, ContractAddresses.GAME_MINT_MODULE,
            ContractAddresses.GAME_ADVANCE_MODULE, ContractAddresses.GAME_WHALE_MODULE,
            ContractAddresses.GAME_JACKPOT_MODULE, ContractAddresses.GAME_DECIMATOR_MODULE,
            ContractAddresses.GAME_GAMEOVER_MODULE, ContractAddresses.GAME_LOOTBOX_MODULE,
            ContractAddresses.GAME_BOON_MODULE, ContractAddresses.GAME_DEGENERETTE_MODULE,
            ContractAddresses.GAME_BINGO_MODULE, ContractAddresses.GAME_AFKING_MODULE, ContractAddresses.COIN,
            ContractAddresses.COINFLIP, ContractAddresses.VAULT, ContractAddresses.AFFILIATE,
            ContractAddresses.JACKPOTS, ContractAddresses.QUESTS, ContractAddresses.GAME, ContractAddresses.SDGNRS,
            ContractAddresses.DGNRS, ContractAddresses.ADMIN, ContractAddresses.DEITY_PASS, ContractAddresses.WWXRP,
            ContractAddresses.GNRUS, ContractAddresses.GAME_FOILPACK_MODULE, ContractAddresses.AFKING_SUB_TOKEN,
            ContractAddresses.PARIMUTUEL, ContractAddresses.RECORD_BOUNTY, ContractAddresses.CRAPS,
            ContractAddresses.CRAPS_ENGINE, ContractAddresses.JACKPOT_BATTLE, ContractAddresses.GAME_TICKET_MODULE,
            ContractAddresses.GAME_MINER_MODULE, ContractAddresses.GAME_RNG_MODULE,
            ContractAddresses.GAME_JACKPOT_DRAW_MODULE, ContractAddresses.GAME_DEGENESIS_MODULE,
            ContractAddresses.OWNER_GOVERNANCE
        ];
        for (uint256 i; i < set.length; ++i) if (set[i] == a) return true;
        return false;
    }

    /// @dev Digest of the entries both protocol issuers' boon draw pools hold for `day`.
    function _boonEntries(DegenerusGameLens lens_, uint24 day) internal view returns (bytes32 acc) {
        address[2] memory issuers = [address(vault), address(sdgnrs)];
        for (uint256 k; k < 2; ++k) {
            uint32 count = lens_.protocolBoonPool(address(game), issuers[k], day).entryCount;
            acc = keccak256(abi.encode(acc, count, lens_.protocolBoonPool(address(game), issuers[k], day).totalWeight));
            for (uint32 i; i < count; ++i) {
                acc = keccak256(abi.encode(acc, lens_.protocolBoonEntryAt(address(game), issuers[k], day, i)));
            }
        }
    }

    /// @dev Requests a mid-day word, on a box purchase by `caller` from an idle engine.
    function _midDayRequest(address caller) internal {
        _mineToIdle();
        vm.prank(caller);
        game.purchaseOrderFor{value: 1.01 ether}(
            0, 400, BoxOrderLib.boCustomFloor(1 ether), bytes32(0), MintPaymentKind.DirectEth, false
        );
        uint256 before = mockVRF.lastRequestId();
        for (uint256 i; i < 100 && mockVRF.lastRequestId() == before; ++i) {
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }
        assertGt(mockVRF.lastRequestId(), before, "a mid-day request is out");
        assertFalse(game.rngLocked(), "a mid-day request takes no daily lock");
    }

    /// @dev One engine checkpoint at a time: the smallest allowance that makes progress, so the
    ///      certification of the daily read cohort is observable before any later request.
    function _mineOneCheckpoint() internal returns (bool ok, bytes memory err) {
        for (uint256 g = 1_000_000; g <= 16_750_000; g += 250_000) {
            (ok, err) = address(game).call{gas: g}(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (ok) return (true, "");
            bytes4 sel = bytes4(err);
            if (sel == NoWork.selector || sel == RngNotReady.selector) return (false, err);
        }
    }
}
