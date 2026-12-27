// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Judge} from "../Judge.sol";
import {DeployProtocol, DegenesisDeployProtocol} from "../../test/fuzz/helpers/DeployProtocol.sol";
import {ForkDeployProtocol} from "../../test/fork/ForkDeployProtocol.sol";
import {ForkPins} from "../../test/fork/ForkPins.sol";
import {MockVRFCoordinator} from "../../contracts/mocks/MockVRFCoordinator.sol";
import {MockStETH} from "../../contracts/mocks/MockStETH.sol";

/// @notice The second look, before anything is paid: python3 bounty/check.py --real. The same judge and the same world, on a
///         copy of mainnet with the real Lido and the real Chainlink coordinator. Two things cannot be real there. Chainlink's
///         secret key signs the numbers, so the coordinator takes every request itself and the checker then delivers the number
///         the way the coordinator does. And Lido's daily report is replayed through Lido's own accounting door, at 2.5% a year.
contract RealCheck is Judge, ForkDeployProtocol {
    uint256 private seenRequest;
    uint256 private seenBlock;
    uint256 private reportedDay;

    /// @dev Unused here: the copy keeps mainnet's own time.
    function _deployTimestamp() internal pure override(DeployProtocol, DegenesisDeployProtocol) returns (uint256) {
        return super._deployTimestamp();
    }

    function _start() internal override {
        _forkAndDeploy();
        // The rest of the checker knows the two by these names.
        mockVRF = MockVRFCoordinator(payable(ForkPins.VRF_COORDINATOR));
        mockStETH = MockStETH(payable(ForkPins.STETH));
        reportedDay = vm.getBlockTimestamp() / 1 days;
    }

    function _openRequest() internal override returns (uint256 id) { return _pendingRequest(); }

    /// @dev The coordinator's record of a request names its block, so the number is delivered as of that block.
    function _answer(uint256 id, uint256 word) internal override {
        uint256 here = vm.getBlockNumber();
        if (id == seenRequest) vm.roll(seenBlock);
        this.fulfillHere(id, word);
        vm.roll(here);
    }

    /// @dev A call of its own: inside one function the compiler may reuse a block number from before the roll.
    function fulfillHere(uint256 id, uint256 word) external {
        if (msg.sender != address(this)) revert NotAllowed();
        _fulfill(id, word);
    }

    function _pass(uint256 secs, uint256 blocks) internal override {
        uint256 id = _pendingRequest();
        if (id != 0 && id != seenRequest) (seenRequest, seenBlock) = (id, vm.getBlockNumber());
        super._pass(secs, blocks);
        uint256 today = vm.getBlockTimestamp() / 1 days;
        if (today > reportedDay) {
            _lidoPositiveRebase(lido.getTotalPooledEther() * (today - reportedDay) * 250 / (10_000 * 365));
            reportedDay = today;
        }
    }
}
