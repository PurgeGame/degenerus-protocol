// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";

/// @notice Reads a numeric literal from a contract source file, for gas figures a test cannot
///         import: private constants and literal call arguments. A test that composes a bound
///         from the literal then follows the contract when the literal changes, and fails if the
///         anchor text disappears.
library SourceConstant {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @dev The decimal literal (underscores allowed) that starts right after the single
    ///      occurrence of `anchor` in `path` and ends at `;`, `,` or `)`.
    function read(string memory path, string memory anchor) internal view returns (uint256) {
        return read(path, anchor, 0);
    }

    /// @dev The `ordinal`-th literal of a comma-separated list that starts right after the single
    ///      occurrence of `anchor` in `path` (0 = the first).
    function read(string memory path, string memory anchor, uint256 ordinal)
        internal view returns (uint256 value)
    {
        bytes memory src = bytes(VM.readFile(path));
        bytes memory a = bytes(anchor);
        uint256 at = type(uint256).max;
        for (uint256 i; i + a.length <= src.length; ++i) {
            if (src[i] != a[0]) continue;
            uint256 k = 1;
            while (k < a.length && src[i + k] == a[k]) ++k;
            if (k == a.length) {
                require(at == type(uint256).max, "SourceConstant: anchor is not unique");
                at = i + a.length;
            }
        }
        require(at != type(uint256).max, "SourceConstant: anchor not found");
        for (; ordinal != 0; --ordinal) {
            while (at < src.length && src[at] != ",") ++at;
            require(at + 1 < src.length && src[at + 1] == " ", "SourceConstant: list ends early");
            at += 2;
        }
        uint256 digits;
        for (; at < src.length; ++at) {
            bytes1 c = src[at];
            if (c == "_") continue;
            if (c < "0" || c > "9") break;
            value = value * 10 + uint8(c) - 48;
            ++digits;
        }
        require(digits != 0, "SourceConstant: no literal after the anchor");
        // A unit, an exponent or a hex prefix would make the digits read here a different number.
        require(
            at < src.length && (src[at] == ";" || src[at] == "," || src[at] == ")"),
            "SourceConstant: the literal is not a plain decimal"
        );
    }
}
