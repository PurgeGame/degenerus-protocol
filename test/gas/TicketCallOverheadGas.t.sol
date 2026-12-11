// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {DegenerusGameTicketModule} from "../../contracts/modules/DegenerusGameTicketModule.sol";
import {WalletSeed} from "../helpers/WalletSeed.sol";
import {ProfileModules} from "../helpers/ProfileModules.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MineFlipGas} from "../../contracts/libraries/MineFlipGas.sol";
import {MineFlipGasBounds as Bounds} from "../../contracts/libraries/MineFlipGasBounds.sol";

/// @dev The foil child with nothing to do: the production entry's address check, a meter
///      started and finished with no unit between, and the same Result returned. Its own frame
///      is therefore only the unmetered entry and return a production child also pays.
contract FoilChildStub {
    error OnlyDelegatecall();

    function runFoilWork(uint256 allowance) external returns (MineFlipGas.Result memory result) {
        if (address(this) != ContractAddresses.GAME) revert OnlyDelegatecall();
        MineFlipGas.Meter memory meter = MineFlipGas.start(allowance);
        result.done = true;
        MineFlipGas.finish(meter);
    }
}

/// @dev The base ticket module's worker etched over the Game, recording the gas its frame spends
///      across the foil child call (the base `_ticketFoilWork`: encoding, the delegatecall, the
///      child's whole frame and the decode).
contract FoilOverheadHost is DegenerusGameTicketModule, WalletSeed {
    bytes32 private constant WINDOW = keccak256("ticket foil call window");

    function _ticketFoilWork(uint256 body) internal override returns (MineFlipGas.Result memory r) {
        uint256 g0 = gasleft();
        r = super._ticketFoilWork(body);
        uint256 g1 = gasleft();
        bytes32 key = WINDOW;
        assembly ("memory-safe") { sstore(key, sub(g0, g1)) }
    }

    function window() external view returns (uint256 w) {
        bytes32 key = WINDOW;
        assembly ("memory-safe") { w := sload(key) }
    }

    /// @dev One foil pack pending at the read cursor, with a published word: the worker's next
    ///      selection is the foil child.
    function seedFoil(uint256 word) external {
        foilReadCount = 1;
        foilCursor = 0;
        foilGenerationDay = 5;
        rngWordCurrent = word;
        _setRngSessionPublished(true);
    }
}

/// @notice TICKET_CALL_OVERHEAD: the ticket worker hands the foil child
///         `MineFlipGas.child(meter, TAIL + CALL_OVERHEAD)`, so the worker's own spend around the
///         call (encoding, dispatch, the child's unmetered entry and return, the decode) must fit
///         CALL_OVERHEAD for the worker to keep TAIL after a child that spends its whole budget.
///         Both deployed profiles (Eip170TicketFoil, GlamsterdamPass) override `_ticketFoilWork` to
///         run `_runFoilWork` as an internal call. Their overhead outside the child's meter is the
///         internal call, the child's address check before its meter starts and the return of its
///         result. Measured here is the base module's delegatecall path, a superset of that: the
///         same entry and return plus the ABI encoding, the cold module account, the call and the
///         decode, with a child that does no unit (so the window holds only overhead and an empty
///         meter); the shell's larger dispatcher is added as the difference of the two entries'
///         cost up to their address check. It bounds the profiles' overhead from above.
contract TicketCallOverheadGasTest is Test {
    FoilOverheadHost private host;
    address private constant PRODUCTION_COPY = address(uint160(uint256(keccak256("ticket foil production copy"))));

    function setUp() public {
        ProfileModules.installGame(vm);
        vm.etch(PRODUCTION_COPY, ContractAddresses.GAME_TICKET_MODULE.code);
        vm.etch(ContractAddresses.GAME_TICKET_MODULE, type(FoilChildStub).runtimeCode);
        vm.etch(ContractAddresses.GAME, type(FoilOverheadHost).runtimeCode);
        host = FoilOverheadHost(ContractAddresses.GAME);
        host.seedFoil(uint256(keccak256("ticket foil word")) | 1);
    }

    /// @dev Gas of a cold top-level call to `target`'s runFoilWork, which reverts at the entry's
    ///      address check (the target is not the Game).
    function _entryToCheck(address target) private returns (uint256 used) {
        vm.cool(target);
        bytes memory data = abi.encodeWithSelector(FoilChildStub.runFoilWork.selector, uint256(1_000_000));
        uint256 g = gasleft();
        (bool ok,) = target.call(data);
        used = g - gasleft();
        assertFalse(ok, "the entry refuses a non-Game context");
    }

    function test_FoilChildCallOverheadFitsCallOverhead() public {
        uint256 production = _entryToCheck(PRODUCTION_COPY);
        uint256 stub = _entryToCheck(ContractAddresses.GAME_TICKET_MODULE);
        uint256 dispatch = production > stub ? production - stub : 0;
        vm.cool(ContractAddresses.GAME);
        vm.cool(ContractAddresses.GAME_TICKET_MODULE);
        MineFlipGas.Result memory r = host.runTicketWork_g1150(1, 5_000_000);
        assertFalse(r.progressed, "the empty child makes no progress");
        uint256 window = host.window();
        assertGt(window, 0, "the foil child was called");
        uint256 osaka = window + dispatch;
        // Under EIP-8038 the window's one cold account (the module) costs 3,000 instead of 2,600;
        // it writes no storage, so its pessimal figures are its measured ones.
        uint256 glamsterdam = osaka + 400;
        emit log_named_uint("worker window around the empty child", window);
        emit log_named_uint("production entry dispatch over the stub's", dispatch);
        emit log_named_uint("osaka", osaka);
        emit log_named_uint("glamsterdam", glamsterdam);
        emit log_named_uint("TICKET_CALL_OVERHEAD", Bounds.TICKET_CALL_OVERHEAD);
        assertLe(osaka, Bounds.TICKET_CALL_OVERHEAD, "Osaka worker spend around the foil child fits CALL_OVERHEAD");
        assertLe(glamsterdam, Bounds.TICKET_CALL_OVERHEAD,
            "Glamsterdam worker spend around the foil child fits CALL_OVERHEAD");
    }
}
