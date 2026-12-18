// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {DegenerusGame} from "../../contracts/DegenerusGame.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @dev Reads the write buffer and its box entries through the game's own layout.
contract PackedLaneBoxViewer is DegenerusGame {
    function writeBuffer() external view returns (uint48) {
        return _rngWriteBuffer();
    }

    function boxEntryAt(uint48 buffer, uint256 position) external view returns (uint256) {
        return _boxEntryAt(buffer, position);
    }
}

/// @title PackedLaneGuardsLootboxRng -- the lootboxRngPacked write counts never carry into a neighbour
/// @notice Each test writes a lane of `lootboxRngPacked` to its limit with vm.store and drives the
///         real entry point:
///         - box write count [120,152): a purchase's box order refuses at 2^32 - 1; a pass's cover
///           box (the same `recordCoverBox` the sDGNRS whale buy on the mining chain uses) is
///           skipped without reverting the pass purchase;
///         - bet write count [152,184): a Degenerette bet refuses at 2^32 - 1.
///         Every test checks the other lanes are untouched, and the last position below each
///         limit still appends exactly as an ordinary append does.
contract PackedLaneGuardsLootboxRng is DeployProtocol {
    uint256 private constant PENDING_ETH_SHIFT = 48;
    uint256 private constant THRESHOLD_SHIFT = 88;
    uint256 private constant BOX_COUNT_SHIFT = 120;
    uint256 private constant BET_COUNT_SHIFT = 152;
    uint256 private constant PENDING_FLIP_SHIFT = 184;
    uint256 private constant MASK40 = (uint256(1) << 40) - 1;
    uint256 private constant MASK32 = (uint256(1) << 32) - 1;
    uint32 private constant FULL = type(uint32).max;

    uint8 private constant ETH = 0;
    uint8 private constant FLIP = 1;
    uint8 private constant SYMBOL = 9;

    bytes32 private constant BOX_BUY = keccak256("LootBoxBuy(uint32,uint48,uint32,uint256)");
    bytes32 private constant BET_PLACED = keccak256("DegeneretteBetPlaced(uint32,uint32,uint64,uint256)");

    address private actor;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        mockVRF.fundSubscription(1, 100e18);
        actor = makeAddr("packedLaneActor");
        vm.deal(actor, 1_000 ether);
        vm.prank(address(game));
        coin.mintForGame_g152734(actor, 1_000_000);
    }

    // ---- lane helpers ----

    function _lr() private view returns (uint256) {
        return uint256(vm.load(address(game), bytes32(GameSlots.LOOTBOX_RNG_PACKED)));
    }

    function _setLane(uint256 shift, uint256 mask, uint256 value) private {
        uint256 w = (_lr() & ~(mask << shift)) | (value << shift);
        vm.store(address(game), bytes32(GameSlots.LOOTBOX_RNG_PACKED), bytes32(w));
    }

    function _lane(uint256 w, uint256 shift, uint256 mask) private pure returns (uint256) {
        return (w >> shift) & mask;
    }

    /// @dev Every bit of `a` and `b` outside the lanes in `touched` is equal.
    function _assertOthersEqual(uint256 a, uint256 b, uint256 touched, string memory why) private pure {
        assertEq(a & ~touched, b & ~touched, why);
    }

    function _viewer() private returns (PackedLaneBoxViewer v, bytes memory real) {
        real = address(game).code;
        vm.etch(address(game), type(PackedLaneBoxViewer).runtimeCode);
        v = PackedLaneBoxViewer(payable(address(game)));
    }

    function _writeBuffer() private returns (uint48 buffer) {
        (PackedLaneBoxViewer v, bytes memory real) = _viewer();
        buffer = v.writeBuffer();
        vm.etch(address(game), real);
    }

    function _boxEntryAt(uint48 buffer, uint256 position) private returns (uint256 entry) {
        (PackedLaneBoxViewer v, bytes memory real) = _viewer();
        entry = v.boxEntryAt(buffer, position);
        vm.etch(address(game), real);
    }

    function _buyBoxes(uint256 cost) private {
        vm.prank(actor);
        game.purchaseOrderFor{value: cost + 1 ether}(
            0, 400, BoxOrderLib.boCustoms(2, cost / 2), bytes32(0), MintPaymentKind.DirectEth, false
        );
    }

    function _bet(uint8 currency, uint128 perSpin) private {
        vm.prank(actor);
        game.betDegenerette{value: currency == ETH ? perSpin : 0}(0, currency, perSpin, 1, SYMBOL);
    }

    function _countLogs(Vm.Log[] memory logs, bytes32 topic) private view returns (uint256 n, Vm.Log memory last) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(game) && logs[i].topics[0] == topic) {
                ++n;
                last = logs[i];
            }
        }
    }

    // ---- box write count [120,152) ----

    /// @notice A box order refuses once the write count is 2^32 - 1; nothing moves.
    function test_boxOrderRefusesAtAFullWriteCount() public {
        _setLane(BOX_COUNT_SHIFT, MASK32, FULL);
        uint256 before = _lr();
        vm.prank(actor);
        vm.expectRevert(abi.encodeWithSignature("E()"));
        game.purchaseOrderFor{value: 1.5 ether}(
            0, 400, BoxOrderLib.boCustoms(2, 0.25 ether), bytes32(0), MintPaymentKind.DirectEth, false
        );
        assertEq(_lr(), before, "the refused order leaves the whole word unchanged");
    }

    /// @notice The last free position appends as usual: the count reaches 2^32 - 1, the entry lands
    ///         at position 2^32 - 2, the pending lane grows by the cost and the bet count is untouched.
    function test_boxOrderAppendsAtTheLastFreePosition() public {
        _setLane(BOX_COUNT_SHIFT, MASK32, FULL - 1);
        uint256 before = _lr();
        uint48 buffer = _writeBuffer();
        vm.recordLogs();
        _buyBoxes(0.5 ether);
        (uint256 n, Vm.Log memory log) = _countLogs(vm.getRecordedLogs(), BOX_BUY);
        assertEq(n, 1, "one box entry appended");
        (uint32 position,) = abi.decode(log.data, (uint32, uint256));
        assertEq(position, FULL - 1, "the entry takes the last free position");
        uint256 afterWord = _lr();
        assertEq(_lane(afterWord, BOX_COUNT_SHIFT, MASK32), FULL, "the count reaches its maximum");
        assertEq(
            _lane(afterWord, PENDING_ETH_SHIFT, MASK40) - _lane(before, PENDING_ETH_SHIFT, MASK40),
            0.5 ether / 1e15,
            "the pending lane grows by the order's cost"
        );
        _assertOthersEqual(
            before, afterWord, (MASK32 << BOX_COUNT_SHIFT) | (MASK40 << PENDING_ETH_SHIFT), "no other lane moves"
        );
        uint256 entry = _boxEntryAt(buffer, FULL - 1);
        assertEq(uint32(entry), game.walletIdOf_g3120(actor), "the entry at 2^32 - 2 is the buyer's");
    }

    /// @notice A pass's cover box is skipped at a full write count: the pass purchase succeeds and
    ///         neither the count, the pending lane nor any other lane moves.
    function test_passCoverBoxIsSkippedAtAFullWriteCount() public {
        _setLane(BOX_COUNT_SHIFT, MASK32, FULL);
        uint256 before = _lr();
        vm.recordLogs();
        vm.prank(actor);
        game.purchaseWhalePass{value: 2.4 ether}(0, 1, bytes32(0));
        (uint256 n,) = _countLogs(vm.getRecordedLogs(), BOX_BUY);
        assertEq(n, 0, "no cover box appended");
        assertEq(_lr(), before, "the whole word is unchanged");
    }

    /// @notice Below the limit the cover box appends as usual.
    function test_passCoverBoxAppendsAtTheLastFreePosition() public {
        _setLane(BOX_COUNT_SHIFT, MASK32, FULL - 1);
        uint256 before = _lr();
        vm.recordLogs();
        vm.prank(actor);
        game.purchaseWhalePass{value: 2.4 ether}(0, 1, bytes32(0));
        (uint256 n, Vm.Log memory log) = _countLogs(vm.getRecordedLogs(), BOX_BUY);
        assertEq(n, 1, "the cover box appended");
        (uint32 position,) = abi.decode(log.data, (uint32, uint256));
        assertEq(position, FULL - 1, "at the last free position");
        uint256 afterWord = _lr();
        assertEq(_lane(afterWord, BOX_COUNT_SHIFT, MASK32), FULL, "the count reaches its maximum");
        assertEq(
            _lane(afterWord, PENDING_ETH_SHIFT, MASK40) - _lane(before, PENDING_ETH_SHIFT, MASK40),
            (2.4 ether / 10) / 1e15,
            "the pending lane grows by the cover box"
        );
        _assertOthersEqual(
            before, afterWord, (MASK32 << BOX_COUNT_SHIFT) | (MASK40 << PENDING_ETH_SHIFT), "no other lane moves"
        );
    }

    // ---- bet write count [152,184) ----

    /// @notice A bet refuses once the bet write count is 2^32 - 1, in either currency.
    function test_betRefusesAtAFullWriteCount() public {
        _setLane(BET_COUNT_SHIFT, MASK32, FULL);
        uint256 before = _lr();
        vm.prank(actor);
        vm.expectRevert(abi.encodeWithSignature("InvalidBet()"));
        game.betDegenerette{value: 0.01 ether}(0, ETH, 0.01 ether, 1, SYMBOL);
        vm.prank(actor);
        vm.expectRevert(abi.encodeWithSignature("InvalidBet()"));
        game.betDegenerette(0, FLIP, 200, 1, SYMBOL);
        assertEq(_lr(), before, "the refused bets leave the whole word unchanged");
    }

    /// @notice The last free position takes bet id 2^32 - 1 and leaves the pending-FLIP lane alone.
    function test_betAppendsAtTheLastFreePosition() public {
        _setLane(BET_COUNT_SHIFT, MASK32, FULL - 1);
        uint256 before = _lr();
        vm.recordLogs();
        _bet(ETH, 0.01 ether);
        (uint256 n, Vm.Log memory log) = _countLogs(vm.getRecordedLogs(), BET_PLACED);
        assertEq(n, 1, "one bet placed");
        uint64 betId = uint64(uint256(log.topics[3]));
        assertEq(betId, FULL, "the bet id is the position plus one");
        uint256 afterWord = _lr();
        assertEq(_lane(afterWord, BET_COUNT_SHIFT, MASK32), FULL, "the count reaches its maximum");
        assertEq(_lane(afterWord, PENDING_FLIP_SHIFT, MASK40), _lane(before, PENDING_FLIP_SHIFT, MASK40), "no carry into pending FLIP");
        assertEq(_lane(afterWord, BOX_COUNT_SHIFT, MASK32), _lane(before, BOX_COUNT_SHIFT, MASK32), "the box count is untouched");
        assertEq(_lane(afterWord, THRESHOLD_SHIFT, MASK32), _lane(before, THRESHOLD_SHIFT, MASK32), "the threshold is untouched");
    }
}
