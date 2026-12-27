// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {LevelSeeder, Level24Fixture} from "../helpers/Level24Fixture.sol";
import {DegenerusGamePayoutUtils} from "../../contracts/modules/DegenerusGamePayoutUtils.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";

contract WalletIdPhaseFGasSeeder is LevelSeeder, DegenerusGamePayoutUtils {
    function seedLevel(uint24 lvl) public override {
        super.seedLevel(lvl);
        _afkingEndpointDay = purchaseStartDay;
    }

    function seedBalances(address player, uint256 claimable, uint256 afking) external {
        balancesPacked[_walletIdOf(player)] = claimable | (afking << 128);
        claimablePool += uint128(claimable + afking);
    }
}

/// @dev Run with FOUNDRY_ISOLATE=true: every measured call is its own transaction against
///      committed prior state. Account paths (acting on behalf by ID, payee payouts, the
///      deity group scan). Historical comparison measurements are retained
///      in the phase gas evidence; this suite exercises the current ID-only interfaces.
contract WalletIdPhaseFGasTest is Level24Fixture {
    address private constant REG = address(0xA11CE);
    address private constant OPERATOR = address(0x0EEA);
    address private constant REFERRER = address(0xBEEF);
    address private constant FRESH = address(0xF2E5);

    function setUp() public {
        _setUpLevel24(type(WalletIdPhaseFGasSeeder).runtimeCode);
        address[4] memory funded = [REG, OPERATOR, REFERRER, FRESH];
        for (uint256 i; i < funded.length; ++i) vm.deal(funded[i], 1_000_000 ether);
        _ticket(REG, REG);
        _ticket(OPERATOR, OPERATOR);
        _ticket(REFERRER, REFERRER);
        _approve(REG, REG, OPERATOR);
    }

    // ---------------------------------------------------------------------
    // Fixture plumbing: current account-ID interfaces
    // ---------------------------------------------------------------------

    function _seeder() private returns (WalletIdPhaseFGasSeeder) {
        return WalletIdPhaseFGasSeeder(_etchGame(type(WalletIdPhaseFGasSeeder).runtimeCode));
    }

    function _restoreGame() internal override {
        super._restoreGame();
        _syncCoinflipFixtureDay(game.currentDayView_g542950());
    }

    function _report(string memory scenario) private {
        uint256 used = vm.snapshotGasLastCall("wallet-id-phase-f", scenario);
        emit log_named_uint(scenario, used);
    }

    /// @dev Zero selects the caller; explicit IDs select another authorized account.
    function _acct(address caller, address account) private view returns (uint256) {
        if (caller == account) return 0;
        return uint256(game.walletIdOf_g3120(account));
    }

    function _call(address caller, address target, uint256 value, bytes memory data) private {
        vm.prank(caller);
        (bool ok, bytes memory ret) = target.call{value: value}(data);
        if (!ok) assembly ("memory-safe") { revert(add(ret, 32), mload(ret)) }
    }

    function _ticket(address caller, address account) private {
        _ticketWithCode(caller, account, bytes32(0));
    }

    function _ticketWithCode(address caller, address account, bytes32 code) private {
        bytes memory data = abi.encodeWithSignature(
            "purchaseOrderFor(uint32,uint256,uint256,bytes32,uint8,bool)",
            _acct(caller, account), 400, 0, code, uint8(MintPaymentKind.DirectEth), false);
        _call(caller, address(game), _price(), data);
    }

    /// @dev `holder` (the account's key) approves `operator` for `account`.
    function _approve(address holder, address account, address operator) private {
        bytes memory data = abi.encodeWithSignature("setOperatorApproval(uint32,address,bool)",
                holder == account ? 0 : uint256(game.walletIdOf_g3120(account)), operator, true);
        _call(holder, address(game), 0, data);
    }

    function _bet(address caller, address account) private {
        bytes memory data = abi.encodeWithSignature(
            "betDegenerette(uint32,uint8,uint128,uint8,uint8)",
            _acct(caller, account), uint8(0), uint128(0.01 ether), uint8(1), uint8(3));
        _call(caller, address(game), 0.01 ether, data);
    }

    function _claimWinnings(address caller, address account) private {
        bytes memory data = abi.encodeWithSignature(
            "claimClaimable(uint32)", _acct(caller, account));
        _call(caller, address(game), 0, data);
    }

    function _withdrawAfking(address caller, address account, uint256 amount) private {
        bytes memory data = abi.encodeWithSignature("withdrawAfkingFunding(uint32,uint256)", _acct(caller, account), amount);
        _call(caller, address(game), 0, data);
    }

    function _flipDeposit(address caller, address account, uint256 amount) private {
        bytes memory data = abi.encodeWithSignature(
            "playCoinflip(uint32,uint256)",
            _acct(caller, account), amount);
        _call(caller, address(coinflip), 0, data);
    }

    function _whalePass(address caller, address account) private {
        bytes memory data = abi.encodeWithSignature(
            "purchaseWhalePass(uint32,uint256,bytes32)",
            _acct(caller, account), uint256(1), bytes32(0));
        _call(caller, address(game), 10 ether, data);
    }

    function _subscribe(address caller, address account, uint8 qty, uint256 seat) private {
        bytes memory data = abi.encodeWithSignature("subscribe(uint32,bool,uint8,uint256)",
                _acct(caller, account), false, qty, seat);
        _call(caller, address(game), 0, data);
    }

    function _deity(address caller, address account, uint8 symbol) private returns (bool ok) {
        bytes memory data = abi.encodeWithSignature(
            "purchaseDeityPass(uint32,uint8,bytes32)",
            _acct(caller, account), symbol, bytes32(0));
        vm.prank(caller);
        (ok,) = address(game).call{value: 100_000 ether}(data);
    }

    // ---------------------------------------------------------------------
    // Purchases and bets by account
    // ---------------------------------------------------------------------

    function test_Gas_TicketOperatorForOrdinary() public {
        _ticket(OPERATOR, REG);
        _report("ticket_operator_for_ordinary");
    }

    function test_Gas_DegeneretteOperatorForOrdinary() public {
        _bet(OPERATOR, REG);
        _report("degenerette_operator_for_ordinary");
    }

    function test_Gas_SetOperatorApprovalSelf() public {
        _approve(REG, REG, FRESH);
        _report("set_operator_approval_self");
    }

    // ---------------------------------------------------------------------
    // Withdrawals: ETH to the payee
    // ---------------------------------------------------------------------

    function test_Gas_ClaimWinningsOperatorForOrdinary() public {
        _seeder().seedBalances(REG, 1 ether, 0);
        _restoreGame();
        _claimWinnings(OPERATOR, REG);
        _report("claim_winnings_operator_for_ordinary");
    }

    function test_Gas_WithdrawAfkingOperatorForOrdinary() public {
        _seeder().seedBalances(REG, 0, 1 ether);
        _restoreGame();
        _withdrawAfking(OPERATOR, REG, 0.5 ether);
        _report("withdraw_afking_operator_for_ordinary");
    }

    // ---------------------------------------------------------------------
    // Coinflip deposits by account (FLIP burns from the payee)
    // ---------------------------------------------------------------------

    function test_Gas_FlipDepositSelfRepeat() public {
        _mintFlipAsGame(REG, 1_000);
        _flipDeposit(REG, REG, 100);
        _flipDeposit(REG, REG, 100);
        _report("flip_deposit_self_repeat");
    }

    function test_Gas_FlipDepositOperatorForOrdinary() public {
        _mintFlipAsGame(REG, 1_000);
        _flipDeposit(REG, REG, 100);
        _flipDeposit(OPERATOR, REG, 100);
        _report("flip_deposit_operator_for_ordinary");
    }

    // ---------------------------------------------------------------------
    // Pass purchases: DGNRS buyer reward, free seat and deity NFT to the payee
    // ---------------------------------------------------------------------

    function test_Gas_WhalePassSelf() public {
        _whalePass(REG, REG);
        _report("whale_pass_self");
    }

    function test_Gas_WhalePassOperatorForOrdinary() public {
        _whalePass(OPERATOR, REG);
        _report("whale_pass_operator_for_ordinary");
    }

    /// @dev Fill the deity table to 31 (two protocol deities plus purchases), then buy the 32nd.
    function _fillDeities() private returns (uint8 nextSymbol) {
        uint256 count = 2;
        uint8 symbol;
        for (; symbol < 32 && count < 31; ++symbol) {
            address buyer = address(uint160(0xD000 + symbol));
            vm.deal(buyer, 200_000 ether);
            if (_deity(buyer, buyer, symbol)) ++count;
        }
        require(count == 31, "deity fill");
        for (; symbol < 32; ++symbol) {
            address probe = address(uint160(0xD000 + symbol));
            vm.deal(probe, 200_000 ether);
            uint256 snap = vm.snapshotState();
            bool ok = _deity(probe, probe, symbol);
            vm.revertToState(snap);
            if (ok) return symbol;
        }
        revert("no free symbol");
    }

    function test_Gas_DeityPass32ndSelf() public {
        uint8 symbol = _fillDeities();
        require(_deity(REG, REG, symbol), "deity 32");
        _report("deity_pass_32nd_self");
    }

    function test_Gas_DeityPass32ndOperatorForOrdinary() public {
        uint8 symbol = _fillDeities();
        require(_deity(OPERATOR, REG, symbol), "deity 32 by operator");
        _report("deity_pass_32nd_operator_for_ordinary");
    }

    // ---------------------------------------------------------------------
    // Subscriptions: a new run burns one of the payee's seats
    // ---------------------------------------------------------------------

    function test_Gas_SubscribeNewSelf() public {
        uint256 seat = _grantSeat(REG);
        _subscribe(REG, REG, 1, seat);
        _report("subscribe_new_self");
    }

    function test_Gas_SubscribeChangeSelf() public {
        uint256 seat = _grantSeat(REG);
        _subscribe(REG, REG, 1, seat);
        _subscribe(REG, REG, 2, 0);
        _report("subscribe_change_self");
    }

    function test_Gas_SubscribeNewOperatorForOrdinary() public {
        uint256 seat = _grantSeat(REG);
        _subscribe(OPERATOR, REG, 1, seat);
        _report("subscribe_new_operator_for_ordinary");
    }

}
