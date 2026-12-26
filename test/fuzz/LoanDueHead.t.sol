// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";
import {DegenerusGameLens} from "../../contracts/DegenerusGameLens.sol";

contract LoanDueHost is DegenerusGameStorage {
    function append(uint24 due, uint32 id) external returns (uint256) { return _appendLoanDue(due, id); }
    function remove(uint24 due, uint256 index) external returns (uint32) { return _removeLoanDue(due, index); }
    function length(uint24 due) external view returns (uint256) { return _loansDueLength(due); }
    function at(uint24 due, uint256 i) external view returns (uint32) { return _loanDueAt(due, i); }
    function head(uint24 due) external view returns (uint256) { return _loansDueCount[due]; }
    function extsload_g2807007(bytes32 slot) external view returns (bytes32 value) { assembly { value := sload(slot) } }
}

/// @notice The due list against a plain array: append, swap-with-last removal, order and the Lens.
contract LoanDueHeadTest is Test {
    LoanDueHost private host;
    DegenerusGameLens private lens;
    uint32[] private model;

    function setUp() public {
        host = new LoanDueHost();
        lens = new DegenerusGameLens();
    }

    function _check(uint24 due) private view {
        assertEq(host.length(due), model.length);
        for (uint256 i; i < model.length; ++i) assertEq(host.at(due, i), model[i]);
        uint32[] memory seen = lens.loansDue(address(host), due);
        assertEq(seen.length, model.length);
        for (uint256 i; i < seen.length; ++i) assertEq(seen[i], model[i]);
        if (model.length == 0) assertEq(host.head(due), 0);
    }

    function testFuzz_MatchesAPlainList(uint256 seed, uint24 due) public {
        uint32 next = 4;
        for (uint256 step; step < 60; ++step) {
            seed = uint256(keccak256(abi.encode(seed, step)));
            // Grow to about twenty entries first, then shrink: both words and the edge at seven.
            bool grow = model.length == 0 || seed % 100 < (step < 35 ? 75 : 30);
            if (grow) {
                uint32 id = seed % 7 == 0 ? type(uint32).max - next : next;
                ++next;
                assertEq(host.append(due, id), model.length);
                model.push(id);
            } else {
                uint256 index = (seed >> 64) % model.length;
                uint32 moved = host.remove(due, index);
                uint256 last = model.length - 1;
                assertEq(moved, index == last ? 0 : model[last]);
                model[index] = model[last];
                model.pop();
            }
            _check(due);
        }
    }

    function test_NeighbourLevelIsUntouched() public {
        for (uint32 i; i < 12; ++i) { host.append(9, 100 + i); host.append(10, 200 + i); }
        for (uint256 i; i < 12; ++i) host.remove(9, 0);
        assertEq(host.head(9), 0);
        assertEq(host.length(10), 12);
        for (uint32 i; i < 12; ++i) assertEq(host.at(10, i), 200 + i);
    }

    function test_EmptyListRejectsRemoval() public {
        vm.expectRevert();
        host.remove(5, 0);
    }
}
