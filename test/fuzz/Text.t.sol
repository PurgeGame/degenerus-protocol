// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Text} from "../../contracts/libraries/Text.sol";

/// @dev Text against Foundry's own encoders, and that it changes no memory but scratch space, the
///      free memory pointer and its own result.
contract TextTest is Test {
    uint256 private constant DIRT = uint256(keccak256("dirt"));

    /// @dev Memory before a call: the free memory pointer and the hash of everything allocated.
    struct Before {
        uint256 free;
        bytes32 allocated;
    }

    /// @dev Free memory is not zero in general: fill the next 8 kB without allocating it.
    modifier dirtyMemory() {
        _dirty(8192);
        _;
    }

    function _dirty(uint256 size) private pure {
        uint256 dirt = DIRT;
        assembly ("memory-safe") {
            let p := mload(0x40)
            for { let i := 0 } lt(i, size) { i := add(i, 32) } { mstore(add(p, i), dirt) }
        }
    }

    function _before() private pure returns (Before memory b) {
        assembly ("memory-safe") {
            let free := mload(0x40)
            mstore(add(b, 32), keccak256(0x80, sub(b, 0x80)))
            mstore(b, free)
        }
    }

    /// @dev The result lies between the old and the new free memory pointer, which stays word
    ///      aligned. Everything allocated before, the zero slot and the two (dirty) words from the
    ///      new free memory pointer on are as they were.
    function _checkMemory(string memory s, Before memory b) private pure {
        uint256 start;
        uint256 end;
        uint256 free;
        uint256 zero;
        bytes32 allocated;
        uint256 first;
        uint256 second;
        assembly ("memory-safe") {
            start := s
            end := add(add(s, 32), mload(s))
            free := mload(0x40)
            zero := mload(0x60)
            allocated := keccak256(0x80, sub(b, 0x80))
            first := mload(free)
            second := mload(add(free, 32))
        }
        assertGe(start, b.free);
        assertGe(free, end);
        assertEq(free % 32, 0);
        assertEq(zero, 0);
        assertEq(allocated, b.allocated);
        assertEq(first, DIRT);
        assertEq(second, DIRT);
    }

    function _checkDec(uint256 v) private pure {
        _dirty(512);
        Before memory b = _before();
        string memory s = Text.dec(v);
        _checkMemory(s, b);
        assertEq(s, vm.toString(v));
    }

    function _checkFixed6(int256 x) private pure {
        _dirty(512);
        Before memory b = _before();
        string memory s = Text.fixed6(x);
        _checkMemory(s, b);
        assertEq(s, _fixed6(x));
    }

    function _checkBase64(bytes memory data) private pure {
        _dirty(data.length * 2 + 512);
        Before memory b = _before();
        string memory s = Text.base64(data);
        _checkMemory(s, b);
        assertEq(s, vm.toBase64(data));
    }

    function testDec(uint256 v, uint8 bits) public pure {
        _checkDec(v >> bits); // every length, not only the 70-odd digits a uniform word has
    }

    function testDecEdges() public pure dirtyMemory {
        assertEq(Text.dec(0), "0");
        assertEq(Text.dec(1), "1");
        _checkDec(type(uint256).max);
        for (uint256 i; i <= 77; ++i) {
            _checkDec(10 ** i - 1);
            _checkDec(10 ** i);
            _checkDec(10 ** i + 1);
        }
    }

    function _fixed6(int256 x) private pure returns (string memory) {
        uint256 v;
        unchecked { v = x < 0 ? uint256(-x) : uint256(x); }
        string memory fraction = vm.toString(v % 1e6);
        while (bytes(fraction).length < 6) fraction = string.concat("0", fraction);
        return string.concat(x < 0 ? "-" : "", vm.toString(v / 1e6), ".", fraction);
    }

    function testFixed6(int256 x, uint8 bits) public pure {
        _checkFixed6(x >> bits);
    }

    function testFixed6Edges() public pure dirtyMemory {
        assertEq(Text.fixed6(0), "0.000000");
        assertEq(Text.fixed6(1), "0.000001");
        assertEq(Text.fixed6(-1), "-0.000001");
        assertEq(Text.fixed6(999_999), "0.999999");
        assertEq(Text.fixed6(1_000_000), "1.000000");
        assertEq(Text.fixed6(-12_500_000), "-12.500000");
        _checkFixed6(type(int256).max);
        _checkFixed6(type(int256).min);
        _checkFixed6(type(int256).min + 1);
        for (uint256 i; i <= 76; ++i) {
            int256 power = int256(10 ** i);
            _checkFixed6(power - 1);
            _checkFixed6(power);
            _checkFixed6(-power);
            _checkFixed6(1 - power);
        }
    }

    /// @dev RFC 4648, section 10, and all 64 characters in order.
    function testBase64Vectors() public pure dirtyMemory {
        bytes memory empty; // points at the zero slot
        _checkBase64(empty);
        _checkBase64(new bytes(0));
        assertEq(Text.base64("f"), "Zg==");
        assertEq(Text.base64("fo"), "Zm8=");
        assertEq(Text.base64("foo"), "Zm9v");
        assertEq(Text.base64("foob"), "Zm9vYg==");
        assertEq(Text.base64("fooba"), "Zm9vYmE=");
        assertEq(Text.base64("foobar"), "Zm9vYmFy");
        assertEq(
            Text.base64(hex"00108310518720928b30d38f41149351559761969b71d79f8218a39259a7a29aabb2dbafc31cb3d35db7e39ebbf3dfbf"),
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
        );
    }

    function testBase64(bytes memory data) public pure {
        _checkBase64(data);
    }

    /// @dev Longer than any SVG or JSON the contracts build.
    function testBase64Long(uint256 seed, uint16 length) public pure {
        bytes memory data = new bytes(bound(length, 4_000, 24_000));
        bytes32 word;
        for (uint256 i; i < data.length; ++i) {
            if (i % 32 == 0) word = keccak256(abi.encode(seed, i));
            data[i] = word[i % 32];
        }
        _checkBase64(data);
    }

    /// @dev The strings of Text.dec and Text.fixed6 are not word aligned in general and end at the
    ///      free memory pointer.
    function testBase64OfNumbers(uint256 v, uint8 bits) public pure dirtyMemory {
        v >>= bits;
        int256 x = int256(v);
        assertEq(Text.base64(bytes(Text.dec(v))), vm.toBase64(bytes(vm.toString(v))));
        assertEq(Text.base64(bytes(Text.fixed6(x))), vm.toBase64(bytes(_fixed6(x))));
    }

    /// @dev Every length up to 200, with the input last in memory (the result starts right behind
    ///      it) and with another object behind it: the input, its padding and that object stay as
    ///      they were, and dirty bytes behind the input are not encoded.
    function testBase64LeavesMemoryAlone() public pure {
        for (uint256 n; n <= 200; ++n) {
            for (uint256 behind; behind < 2; ++behind) {
                bytes memory expected = bytes(vm.toBase64(_pattern(n)));
                bytes memory data = _pattern(n);
                uint256 dirt = DIRT;
                assembly ("memory-safe") {
                    let free := mload(0x40)
                    // the padding of the input and 512 bytes from there on
                    for { let p := add(add(data, 32), n) } lt(p, add(free, 512)) { p := add(p, 1) } {
                        mstore8(p, dirt)
                    }
                    mstore(0x40, add(free, mul(behind, 64)))
                }
                bytes32 first = _hash(data, behind);
                string memory s = Text.base64(data);
                assertEq(_hash(data, behind), first);
                assertEq(keccak256(bytes(s)), keccak256(expected));
            }
        }
    }

    function _pattern(uint256 n) private pure returns (bytes memory data) {
        data = new bytes(n);
        for (uint256 i; i < n; ++i) data[i] = bytes1(uint8((n + 1) * (i + 3) * 167 >> 3));
    }

    /// @dev The input with its length, its padding and, if `behind`, the 64 bytes after it.
    function _hash(bytes memory data, uint256 behind) private pure returns (bytes32 h) {
        assembly ("memory-safe") {
            h := keccak256(data, add(add(32, and(add(mload(data), 31), not(31))), mul(behind, 64)))
        }
    }
}
