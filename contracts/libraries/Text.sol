// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

/*
 * TERMS OF INTERACTION — submitting a transaction to this contract accepts them.
 *
 * THIS IS GAMBLING. Outcomes are decided by chance. You can lose everything you put in
 * simply by being unlucky. That is the software working exactly as intended. Do not
 * commit funds you are not prepared to lose entirely.
 *
 * The deployed bytecode is the entire agreement and the exclusive source of truth; any
 * comment, name, document or statement that disagrees with it is in error. It may
 * contain defects the author did not find, and by interacting with it you accept that
 * risk in full.
 *
 * Any state transition the code permits is authorised — including one that exploits a
 * defect, and including sequences the author did not intend or foresee. A bug is not a
 * breach of these terms. There is no unwritten rule behind the code for a permitted
 * transaction to violate, and no unauthorised access to this contract.
 *
 * You bear all resulting loss, whether it follows from chance or from a defect. There is
 * no refund, no rollback and no privileged party able to restore a position.
 *
 * Provided AS IS, without warranty of any kind. Full text: TERMS.md
 */

/// @title Text
/// @notice Number and Base64 text for the on-chain NFT metadata.
/// @dev Used by view functions only. Each function writes every byte of its result once and writes
///      nowhere else but scratch space and the free memory pointer.
library Text {
    /// @notice `v` in decimal.
    function dec(uint256 v) internal pure returns (string memory s) {
        assembly ("memory-safe") {
            // At most 78 digits, written backwards from the end of a 128-byte block; the length
            // word goes right before the first digit.
            let end := add(mload(0x40), 128)
            mstore(0x40, end)
            let p := end
            for {} 1 {} {
                p := sub(p, 1)
                mstore8(p, add(48, mod(v, 10)))
                v := div(v, 10)
                if iszero(v) { break }
            }
            s := sub(p, 32)
            mstore(s, sub(end, p))
        }
    }

    /// @notice `x` millionths as a decimal with all six places, such as -12.500000.
    function fixed6(int256 x) internal pure returns (string memory s) {
        assembly ("memory-safe") {
            let v := x
            if slt(x, 0) { v := sub(0, x) }
            // As in dec: at most 77 digits, the point and the sign.
            let end := add(mload(0x40), 128)
            mstore(0x40, end)
            let point := sub(end, 7)
            let p := end
            for {} 1 {} {
                p := sub(p, 1)
                if eq(p, point) {
                    mstore8(point, 0x2e)
                    p := sub(p, 1)
                }
                mstore8(p, add(48, mod(v, 10)))
                v := div(v, 10)
                // Six places and at least one digit before the point.
                if lt(p, point) { if iszero(v) { break } }
            }
            if slt(x, 0) {
                p := sub(p, 1)
                mstore8(p, 0x2d)
            }
            s := sub(p, 32)
            mstore(s, sub(end, p))
        }
    }

    /// @notice Standard padded Base64 (RFC 4648) of `data`.
    function base64(bytes memory data) internal pure returns (string memory s) {
        assembly ("memory-safe") {
            // The 64 characters in scratch space: number i is the first byte of mload(i).
            mstore(0x00, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdef")
            mstore(0x20, "ghijklmnopqrstuvwxyz0123456789+/")
            let n := mload(data)
            let length := shl(2, div(add(n, 2), 3))
            s := mload(0x40)
            mstore(0x40, add(s, and(add(length, 63), not(31))))
            mstore(s, length)
            let rest := mod(n, 3)
            let src := data
            let end := add(data, sub(n, rest))
            let dst := add(s, 32)
            for {} lt(src, end) {} {
                // mload(src) ends in the next three bytes: four characters of six bits.
                src := add(src, 3)
                let w := mload(src)
                mstore8(dst, byte(0, mload(and(shr(18, w), 63))))
                mstore8(add(dst, 1), byte(0, mload(and(shr(12, w), 63))))
                mstore8(add(dst, 2), byte(0, mload(and(shr(6, w), 63))))
                mstore8(add(dst, 3), byte(0, mload(and(w, 63))))
                dst := add(dst, 4)
            }
            if rest {
                // The last one or two bytes, moved up as if zeros followed; "=" for each missing byte.
                let w := shl(shl(3, sub(3, rest)), mload(add(data, n)))
                let third := 0x3d
                if eq(rest, 2) { third := byte(0, mload(and(shr(6, w), 63))) }
                mstore8(dst, byte(0, mload(and(shr(18, w), 63))))
                mstore8(add(dst, 1), byte(0, mload(and(shr(12, w), 63))))
                mstore8(add(dst, 2), third)
                mstore8(add(dst, 3), 0x3d)
            }
        }
    }
}
