// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm, VmSafe} from "forge-std/Vm.sol";

/// @notice Lookups over a recorded state diff: the successful CALL and STATICCALL frames into one
///         account under one selector.
abstract contract CallTrace {
    /// @dev A zero `from` matches any caller.
    function _match(Vm.AccountAccess memory a, address from, address to, bytes4 sel) internal pure returns (bool) {
        if (a.reverted) return false;
        if (a.kind != VmSafe.AccountAccessKind.Call && a.kind != VmSafe.AccountAccessKind.StaticCall) return false;
        if (a.account != to) return false;
        if (from != address(0) && a.accessor != from) return false;
        return a.data.length >= 4 && bytes4(a.data) == sel;
    }

    function _args(bytes memory data) internal pure returns (bytes memory out) {
        out = new bytes(data.length - 4);
        for (uint256 i; i < out.length; ++i) out[i] = data[i + 4];
    }

    /// @dev Argument bytes of every matching call, in execution order.
    function _calls(Vm.AccountAccess[] memory acc, address from, address to, bytes4 sel)
        internal
        pure
        returns (bytes[] memory found)
    {
        uint256 n;
        for (uint256 i; i < acc.length; ++i) if (_match(acc[i], from, to, sel)) ++n;
        found = new bytes[](n);
        n = 0;
        for (uint256 i; i < acc.length; ++i) if (_match(acc[i], from, to, sel)) found[n++] = _args(acc[i].data);
    }

    function _firstIndex(Vm.AccountAccess[] memory acc, address from, address to, bytes4 sel)
        internal
        pure
        returns (uint256)
    {
        for (uint256 i; i < acc.length; ++i) if (_match(acc[i], from, to, sel)) return i;
        return type(uint256).max;
    }
}
