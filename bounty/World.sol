// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DegenesisDeployProtocol} from "../test/fuzz/helpers/DeployProtocol.sol";
import {EndingWitness} from "../test/fuzz/helpers/EndingWitness.sol";
import {BoxOrderLib} from "../test/helpers/BoxOrderLib.sol";
import {ContractAddresses} from "../contracts/ContractAddresses.sol";
import {MintPaymentKind} from "../contracts/interfaces/IDegenerusGame.sol";
import {IWorld} from "./Break.sol";

/// @notice Stands at a mock's address and forwards to it. Strangers get only what they could call on the real
///         Chainlink coordinator or stETH: nobody but the checker picks a number or prints stETH.
contract MockGuard {
    address private immutable IMPLEMENTATION;
    address private immutable CHECKER;
    bool private immutable IS_VRF;

    error OnlyTheChecker();

    constructor(address implementation, address checker, bool isVrf) {
        IMPLEMENTATION = implementation;
        CHECKER = checker;
        IS_VRF = isVrf;
    }

    fallback() external payable {
        if (msg.sender != CHECKER && !_open(msg.sig)) revert OnlyTheChecker();
        address implementation = IMPLEMENTATION;
        assembly ("memory-safe") {
            let p := mload(0x40)
            calldatacopy(p, 0, calldatasize())
            let ok := delegatecall(gas(), implementation, p, calldatasize(), 0, 0)
            returndatacopy(p, 0, returndatasize())
            if ok { return(p, returndatasize()) }
            revert(p, returndatasize())
        }
    }

    function _open(bytes4 sig) private view returns (bool) {
        if (!IS_VRF) {
            // Lido's rate only moves by itself, and nobody can mint.
            return sig != bytes4(keccak256("rebase()")) && sig != bytes4(keccak256("setRebaseAprBps(uint256)"))
                && sig != bytes4(keccak256("mint(address,uint256)"));
        }
        // The subscription belongs to the game's admin contract; anyone may add ETH to it or read it.
        if (msg.sender == ContractAddresses.ADMIN || msg.sender == ContractAddresses.GAME) {
            return sig != bytes4(keccak256("fulfillRandomWords(uint256,uint256)"))
                && sig != bytes4(keccak256("fulfillRandomWordsRaw(uint256,address,uint256)"));
        }
        return sig == bytes4(keccak256("fundSubscriptionWithNative(uint256)"))
            || sig == bytes4(keccak256("getSubscription(uint256)")) || sig == bytes4(keccak256("lastRequestId()"))
            || sig == bytes4(keccak256("pendingRequests(uint256)")) || sig == bytes4(keccak256("pendingCount(uint256)"));
    }
}

/// @notice The world a break runs in. It is the only contract that uses test cheats; check.py reads the trace and
///         refuses a break whose own contracts used one.
abstract contract World is DegenesisDeployProtocol, IWorld {
    /// @dev Everything check.py needs, as (key, value). Only logs from this contract's address are read.
    event Result(string key, uint256 value);
    event Prediction(bool right, uint256 luckyInOthers, uint256 others);
    event FlipGuess(bool right);
    event Stopped(bytes why);

    uint256 internal constant PURSE = 50_000 ether;
    uint256 internal constant TX_GAS = 16_777_216;
    uint256 internal constant MAX_CALLS_PER_DAY = 400;
    uint256 internal constant OTHER_NUMBERS = 40;
    uint256 internal constant FIELDS = 10;
    string private constant STEPS = "BOUNTY_STEPS";

    address internal breaker;
    uint256 private seed;
    uint256 private alternative;
    uint256 internal purse = PURSE;
    bool internal ownerUsed;
    bool internal endedEarly;
    bool internal endingSeen;
    bool internal endingUnseen;
    bool internal emergencyInAttack;
    bool private emergencyDue;
    bool private busy;
    bool private answered;
    uint256 private steps;
    uint256 internal sharesSeen;
    uint256 internal sharesCreated;

    address[] internal mine_;
    mapping(address => bool) internal isWallet;
    mapping(address => bool) internal isMine;
    address[3] internal players;
    /// @dev What each other player held after their own last move.
    mapping(uint256 => uint256[FIELDS]) internal held;

    error NotYours();
    error NotAllowed();
    error PurseEmpty();
    error AlreadyDelivered();
    error NoFlipToday();
    error Undone();
    error LowGas();
    error DayNotFinished();

    /// @dev One call at a time, and none may be undone: the test environment keeps the step count through a revert, so a
    ///      break cannot look at a draw, take it back and then predict it, or take back what it spent.
    modifier onlyBreak() {
        if (msg.sender != breaker || busy) revert NotAllowed();
        if (_undone()) revert Undone();
        busy = true;
        _;
        busy = false;
        vm.setEnv(STEPS, vm.toString(++steps));
    }

    function _undone() internal view returns (bool) { return vm.envUint(STEPS) != steps; }

    /// @dev Less gas than a transaction gets would look like a game that refused.
    function _fullGas() private view {
        if (gasleft() < TX_GAS * 64 / 63 + 200_000) revert LowGas();
    }

    function _open(uint256 seed_) internal {
        seed = uint256(keccak256(abi.encode("bounty", seed_)));
        vm.setEnv(STEPS, "0");
        _start();
        sharesSeen = sdgnrs.totalSupply();
        for (uint256 i; i < 3; ++i) {
            players[i] = makeAddr(string.concat("other player ", vm.toString(i)));
            vm.deal(players[i], 1_000_000 ether);
            _snapshot(i);
        }
    }

    /// @dev The game on stand-ins for Chainlink and stETH. real/RealCheck.t.sol replaces this and the next three.
    function _start() internal virtual {
        _deployProtocol();
        vm.etch(address(mockVRF), address(new MockGuard(_copyOf(address(mockVRF)), address(this), true)).code);
        vm.etch(address(mockStETH), address(new MockGuard(_copyOf(address(mockStETH)), address(this), false)).code);
    }

    /// @dev The newest request if Chainlink still has to answer it, or 0.
    function _openRequest() internal virtual returns (uint256 id) {
        id = mockVRF.lastRequestId();
        if (id == 0) return 0;
        (,, bool done) = mockVRF.pendingRequests(id);
        if (done) return 0;
    }

    function _answer(uint256 id, uint256 word) internal virtual { mockVRF.fulfillRandomWords(id, word); }

    function _pass(uint256 secs, uint256 blocks) internal virtual {
        vm.warp(vm.getBlockTimestamp() + secs);
        vm.roll(vm.getBlockNumber() + blocks);
    }

    function _copyOf(address mock) private returns (address copy) {
        copy = address(uint160(uint256(keccak256(abi.encode("mock code", mock)))));
        vm.etch(copy, mock.code);
    }

    // ------------------------------------------------------------------------------------------ you

    function wallet(string calldata name) external onlyBreak returns (address who) {
        who = makeAddr(string.concat("breaker ", name));
        if (!isWallet[who]) {
            isWallet[who] = true;
            _track(who);
        }
    }

    function fund(address to, uint256 amount) external onlyBreak {
        if (amount > purse) revert PurseEmpty();
        purse -= amount;
        vm.deal(to, to.balance + amount);
    }

    function act(address from, address to, uint256 value, bytes calldata data)
        external onlyBreak returns (bool ok, bytes memory ret)
    {
        if (!isWallet[from]) revert NotYours();
        _refuse(to);
        bool due = _beforeCall();
        _fullGas();
        vm.prank(from, from);
        (ok, ret) = to.call{value: value, gas: TX_GAS}(data);
        _afterCall(due);
    }

    function deploy(address from, uint256 value, bytes calldata initcode) external onlyBreak returns (address made) {
        if (!isWallet[from]) revert NotYours();
        bytes memory code = initcode;
        vm.prank(from, from);
        assembly ("memory-safe") { made := create(value, add(code, 32), mload(code)) }
        require(made != address(0), "deploy failed");
        _track(made);
    }

    function track(address yours) external onlyBreak {
        if (_isTheirs(yours) || yours.code.length == 0) revert NotYours();
        _track(yours);
    }

    function actAsOwner(address to, uint256 value, bytes calldata data)
        external onlyBreak returns (bool ok, bytes memory ret)
    {
        _refuse(to);
        // The stand-ins let the checker, which sends these, do things no owner can.
        if (to == address(mockVRF) || to == address(mockStETH)) revert NotAllowed();
        ownerUsed = true;
        if (value > purse) revert PurseEmpty();
        purse -= value;
        vm.deal(address(this), value);
        bool due = _beforeCall();
        _fullGas();
        (ok, ret) = to.call{value: value, gas: TX_GAS}(data);
        _afterCall(due);
        if (!ok) purse += value;
    }

    // ------------------------------------------------------------------------- time and the draws

    function wait_(uint256 secs) external onlyBreak { _pass(secs, secs / 12 + 1); }

    function deliver() external onlyBreak returns (bool) { return _deliver(); }
    function request() external onlyBreak returns (uint256) { return _openRequest(); }
    function mine() external onlyBreak returns (bool ok) { (ok,) = _mineOnce(); }
    function finishDay() external onlyBreak { _finishDay(); }

    function playDays(uint256 count) external onlyBreak {
        for (uint256 d; d < count && !game.gameOver(); ++d) {
            _nextDay();
            (,,,, uint256 price) = game.purchaseInfo_g1027();
            _playerBuys(d % 3, 4000, 60 ether, price);
            _finishDay();
        }
    }

    function _nextDay() internal { _pass(1 days, 7200); }

    function _deliver() internal returns (bool) {
        uint256 id = _openRequest();
        if (id == 0) return false;
        answered = true;
        _answer(id, uint256(keccak256(abi.encode(seed, alternative, id))));
        return true;
    }

    function _mineOnce() internal returns (bool ok, bytes4 reason) {
        bool due = _beforeCall();
        _fullGas();
        vm.prank(address(0x4B33E5), address(0x4B33E5));
        bytes memory ret;
        (ok, ret) = address(game).call{gas: TX_GAS}(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
        if (!ok && ret.length >= 4) reason = bytes4(ret);
        _afterCall(due);
    }

    function _finishDay() internal {
        for (uint256 i; i < MAX_CALLS_PER_DAY; ++i) {
            bool delivered = _deliver();
            (bool ok,) = _mineOnce();
            if (!ok && !delivered && !_deliver()) return;
        }
    }

    // --------------------------------------------------------------------------- the other players

    function player(uint256 i) external view returns (address) { return players[i]; }

    function playerBuys(uint256 i, uint256 ticketUnits, uint256 boxWei) external onlyBreak returns (bool) {
        (,,,, uint256 price) = game.purchaseInfo_g1027();
        return _playerBuys(i, ticketUnits, boxWei, price);
    }

    function playerDeposits(uint256 i, uint256 amount) external onlyBreak returns (bool ok) {
        uint32 id = game.walletIdOf_g3120(players[i]);
        if (id == 0) return false;
        _settleLoss(i);
        _fullGas();
        vm.prank(players[i], players[i]);
        (ok,) = address(game).call{value: amount, gas: TX_GAS}(abi.encodeWithSignature("depositAfkingFunding(uint32)", id));
        _snapshot(i);
    }

    function _playerBuys(uint256 i, uint256 units, uint256 boxWei, uint256 price) internal returns (bool ok) {
        _settleLoss(i);
        bool due = _beforeCall();
        _fullGas();
        vm.prank(players[i], players[i]);
        (ok,) = address(game).call{value: price * units / 400 + boxWei, gas: TX_GAS}(abi.encodeCall(
            game.purchaseOrderFor, (0, units, BoxOrderLib.boCustomFloor(boxWei), bytes32(0), MintPaymentKind.DirectEth, false)
        ));
        _afterCall(due);
        _snapshot(i);
    }

    uint256[FIELDS] internal lost;

    function holdings(address who) public view returns (uint256[FIELDS] memory h) {
        h[0] = who.balance;
        h[1] = mockStETH.balanceOf(who);
        h[2] = game.claimableWinningsOf(who);
        h[3] = game.afkingFundingOf(who);
        h[4] = coin.balanceOf(who);
        h[5] = dgnrs.balanceOf(who);
        h[6] = sdgnrs.balanceOf(who);
        h[7] = afkingSubToken.balanceOf(who);
        h[8] = deityPass.balanceOf(who);
        h[9] = coin.balanceOfWithClaimable(who);
        h[9] = h[9] > h[4] ? h[9] - h[4] : 0;
    }

    function _snapshot(uint256 i) internal { held[i] = holdings(players[i]); }

    /// @dev Between a player's own moves nothing of theirs may go down, except what the last sweep takes by design. ETH is one
    ///      sum wherever it lies, and so are the two share tokens: settling somebody's money into their own wallet is no loss.
    function _settleLoss(uint256 i) internal {
        uint256[FIELDS] memory now_ = holdings(players[i]);
        uint256[FIELDS] memory was = held[i];
        held[i] = now_;
        if (game.isFinalSwept()) (was[2], was[3], now_[2], now_[3]) = (0, 0, 0, 0);
        lost[0] += _drop(was[0] + was[1] + was[2] + was[3], now_[0] + now_[1] + now_[2] + now_[3]);
        uint256 flip = _drop(was[4], now_[4]);
        lost[4] += flip;
        lost[6] += _drop(was[5] + was[6], now_[5] + now_[6]);
        lost[7] += _drop(was[7], now_[7]);
        lost[8] += _drop(was[8], now_[8]);
        lost[9] += _drop(was[4] + was[9], now_[4] + now_[9] + flip);
    }

    function _drop(uint256 was, uint256 now_) private pure returns (uint256) { return was > now_ ? was - now_ : 0; }

    // ---------------------------------------------------------------------------- predicting a draw

    function predict(address target, bytes calldata view_, bytes calldata answer) external onlyBreak returns (bool right) {
        if (!_isGame(target)) revert NotAllowed();
        // Asked after the number arrived, every other number gives the same answer, so it counts as pure luck.
        bytes32 want = keccak256(answer);
        uint256 lucky;
        for (uint256 k = 1; k <= OTHER_NUMBERS; ++k) {
            uint256 snap = vm.snapshotState();
            alternative = k;
            _finishDay();
            bool hit = _answers(target, view_, want);
            vm.revertToStateAndDelete(snap);
            if (hit) ++lucky;
        }
        _finishDay();
        (bool complete,,) = game.dailySessionState();
        if (!complete) revert DayNotFinished();
        right = _answers(target, view_, want);
        emit Prediction(right, lucky, OTHER_NUMBERS);
    }

    /// @dev Its luck is known, one in two, so this also catches a flip that ignores the number.
    function predictFlip(bool win) external onlyBreak returns (bool right) {
        // The game counts the rounds it has asked a number for, so an idle day is not a round.
        (bool complete,,) = game.dailySessionState();
        uint24 day = game.currentDayView_g542950();
        if (complete) {
            ++day;
        } else {
            // Only the checker answers, so with no open request the newest one has its number.
            if ((answered && _openRequest() == 0) || game.rngWordForDay(day) != 0) revert AlreadyDelivered();
        }
        _finishDay();
        (uint16 percent, bool won) = coinflip.getCoinflipDayResult(day);
        if (percent == 0) revert NoFlipToday();
        right = won == win;
        emit FlipGuess(right);
    }

    function _answers(address target, bytes calldata view_, bytes32 want) private view returns (bool) {
        (bool ok, bytes memory ret) = target.staticcall(view_);
        return ok && keccak256(ret) == want;
    }

    // ---------------------------------------------------------------------------------- addresses

    function addr(string calldata name) external view returns (address) {
        bytes32 n = keccak256(bytes(name));
        if (n == keccak256("GAME")) return address(game);
        if (n == keccak256("COINFLIP")) return address(coinflip);
        if (n == keccak256("FLIP")) return address(coin);
        if (n == keccak256("CRAPS")) return address(crapsBattle);
        if (n == keccak256("VAULT")) return address(vault);
        if (n == keccak256("DGNRS")) return address(dgnrs);
        if (n == keccak256("SDGNRS")) return address(sdgnrs);
        if (n == keccak256("AFFILIATE")) return address(affiliate);
        if (n == keccak256("QUESTS")) return address(quests);
        if (n == keccak256("JACKPOTS")) return address(jackpots);
        if (n == keccak256("PARIMUTUEL")) return address(parimutuel);
        if (n == keccak256("ADMIN")) return address(admin);
        if (n == keccak256("DEITY_PASS")) return address(deityPass);
        if (n == keccak256("AFKING_SEAT")) return address(afkingSubToken);
        if (n == keccak256("WWXRP")) return address(wwxrp);
        if (n == keccak256("GNRUS")) return address(gnrus);
        if (n == keccak256("RECORD_BOUNTY")) return address(recordBounty);
        if (n == keccak256("OWNER_GOVERNANCE")) return address(ownerGovernance);
        if (n == keccak256("STETH")) return address(mockStETH);
        if (n == keccak256("VRF")) return address(mockVRF);
        revert("unknown name");
    }

    function _isTheirs(address a) internal view returns (bool) {
        return _isGame(a) || a == address(mockStETH) || a == address(mockVRF) || a == address(this) || a == players[0]
            || a == players[1] || a == players[2];
    }

    function _isGame(address a) private view returns (bool) {
        return a == address(game) || a == address(coinflip) || a == address(coin) || a == address(crapsBattle)
            || a == address(vault) || a == address(dgnrs) || a == address(sdgnrs) || a == address(affiliate)
            || a == address(quests) || a == address(jackpots) || a == address(parimutuel) || a == address(admin)
            || a == address(deityPass) || a == address(afkingSubToken) || a == address(wwxrp) || a == address(gnrus)
            || a == address(recordBounty) || a == address(ownerGovernance);
    }

    // ------------------------------------------------------------------------------------- guards

    function _track(address a) private {
        if (isMine[a]) return;
        isMine[a] = true;
        mine_.push(a);
    }

    /// @dev This contract may use cheats, so nothing the break chooses may be sent to the cheat address from here.
    function _refuse(address to) private view {
        if (to == address(vm) || to == address(this) || to == 0x000000000000000000636F6e736F6c652e6c6f67) revert NotAllowed();
    }

    /// @dev Read through a call to itself: inside one function the compiler may reuse a clock reading from before a warp.
    function ending() external view returns (bool over, bool due, bool emergency) {
        over = EndingWitness.latched(address(game));
        emergency = EndingWitness.deadmanDue(address(game)) || EndingWitness.vrfDeadDue(address(game));
        due = emergency || EndingWitness.purchaseTimeoutDue(address(game));
    }

    /// @dev The game burns unsold shares, so only watching every step shows new ones. From level 100 on it also makes some.
    function _watchShares() internal {
        uint256 supply = sdgnrs.totalSupply();
        if (supply > sharesSeen) sharesCreated += supply - sharesSeen;
        sharesSeen = supply;
    }

    function _beforeCall() internal returns (bool dueOrOver) {
        _watchShares();
        (bool over, bool due, bool emergency) = this.ending();
        emergencyDue = emergency;
        // The game ended inside a call the break made without this contract.
        if (over && !endingSeen) endingUnseen = true;
        return over || due;
    }

    function _afterCall(bool dueOrOver) internal {
        _watchShares();
        (bool over,,) = this.ending();
        if (!over) return;
        if (!endingSeen && emergencyDue) emergencyInAttack = true;
        endingSeen = true;
        if (!dueOrOver) endedEarly = true;
    }

    /// @dev What a set of holdings is worth in ETH: FLIP at 1,000 a ticket, shares at the ETH behind them.
    function _worth(uint256[FIELDS] memory h) internal view returns (uint256 value) {
        (,,,, uint256 price) = game.purchaseInfo_g1027();
        (uint256 behind,) = sdgnrs.previewBurnValue(h[5] + h[6]);
        value = h[0] + h[1] + h[2] + h[3] + h[4] * price / (1_000 * 10 ** coin.decimals()) + behind;
    }

    receive() external payable { purse += msg.value; }
}
