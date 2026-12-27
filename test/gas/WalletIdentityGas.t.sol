// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {LevelSeeder, Level24Fixture} from "../helpers/Level24Fixture.sol";
import {DegenerusGamePayoutUtils} from "../../contracts/modules/DegenerusGamePayoutUtils.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";

/// @dev Fixture writes compiled against the live storage layout. Measured calls go through the
///      public entry points; only the whale-pass credit is measured through this harness, because
///      every production credit site is a keeper award nested inside a larger stage.
contract WalletIdentityGasSeeder is LevelSeeder, DegenerusGamePayoutUtils {
    function seedBalances(address player, uint256 claimable, uint256 afking) external {
        balancesPacked[_walletIdOf(player)] = claimable | (afking << 128);
        claimablePool += uint128(claimable + afking);
    }

    function seedWhalePassClaims(address player, uint256 halfPasses) external {
        uint32 id = _walletIdOf(player);
        _takeHalfPasses(id);
        _addHalfPasses(id, halfPasses);
    }

    function creditWhalePass(uint32 winner, uint256 amount) external {
        claimablePool += uint128(_queueWhalePassClaimCore(winner, amount));
    }
}

/// @dev Run with FOUNDRY_ISOLATE=true: every measured call is its own transaction against
///      committed prior state. Wallet-identity baseline and comparison suite.
contract WalletIdentityGasTest is Level24Fixture {
    address private constant REG = address(0xA11CE);
    address private constant OPERATOR = address(0x0EEA);
    address private constant FUNDER = address(0xF00D);
    address private constant CODE_OWNER = address(0xC0DE);
    address private constant REFERRER = address(0xBEEF);
    address private constant FRESH = address(0xF2E5);

    function setUp() public {
        _setUpLevel24(type(WalletIdentityGasSeeder).runtimeCode);
        address[5] memory funded = [REG, OPERATOR, FUNDER, CODE_OWNER, REFERRER];
        for (uint256 i; i < funded.length; ++i) vm.deal(funded[i], 1_000 ether);
        vm.deal(FRESH, 1_000 ether);
        // Registered wallets with mint history at the current target level.
        _ticket(REG, REG, 400, _price());
        _ticket(OPERATOR, OPERATOR, 400, _price());
        _ticket(FUNDER, FUNDER, 400, _price());
        // CODE_OWNER registers through its default code with no purchase history of its own.
        uint256 price = _price();
        vm.prank(REFERRER);
        game.purchaseOrderFor{value: price}(0, 400, 0, bytes32(uint256(uint160(CODE_OWNER))),
            MintPaymentKind.DirectEth, false);
        vm.prank(REG);
        game.setOperatorApproval(0, OPERATOR, true);
    }

    function _seeder() private returns (WalletIdentityGasSeeder) {
        return WalletIdentityGasSeeder(_etchGame(type(WalletIdentityGasSeeder).runtimeCode));
    }

    function _restoreGame() internal override {
        super._restoreGame();
        _syncCoinflipFixtureDay(game.currentDayView_g542950());
    }

    function _ticket(address caller, address buyer, uint256 quantity, uint256 value) private {
        uint32 id = caller == buyer ? 0 : game.walletIdOf_g3120(buyer);
        vm.prank(caller);
        game.purchaseOrderFor{value: value}(id, quantity, 0, 0, MintPaymentKind.DirectEth, false);
    }

    function _report(string memory scenario) private {
        uint256 used = vm.snapshotGasLastCall("wallet-identity", scenario);
        emit log_named_uint(scenario, used);
    }

    // ----- purchases -----

    function test_Gas_TicketFirstNewWallet() public {
        _ticket(FRESH, FRESH, 400, _price());
        _report("ticket_first_new_wallet");
    }

    function test_Gas_TicketRepeatSameLevel() public {
        _ticket(REG, REG, 400, _price());
        _report("ticket_repeat_same_level");
    }

    function test_Gas_TicketFirstRegisteredNoHistory() public {
        _ticket(CODE_OWNER, CODE_OWNER, 400, _price());
        _report("ticket_first_registered_no_history");
    }

    function test_Gas_BoxFirstNewWallet() public {
        uint256 price = _price();
        vm.prank(FRESH);
        game.purchaseOrderFor{value: price}(0, 0, 1, 0, MintPaymentKind.DirectEth, false);
        _report("box_first_new_wallet");
    }

    function test_Gas_BoxRepeat() public {
        uint256 price = _price();
        vm.prank(REG);
        game.purchaseOrderFor{value: price}(0, 0, 1, 0, MintPaymentKind.DirectEth, false);
        vm.prank(REG);
        game.purchaseOrderFor{value: price}(0, 0, 1, 0, MintPaymentKind.DirectEth, false);
        _report("box_repeat");
    }

    function test_Gas_WhalePassNewWallet() public {
        vm.prank(FRESH);
        game.purchaseWhalePass{value: 4 ether}(0, 1, 0);
        _report("whale_pass_new_wallet");
    }

    function test_Gas_WhalePassRegistered() public {
        vm.prank(REG);
        game.purchaseWhalePass{value: 4 ether}(0, 1, 0);
        _report("whale_pass_registered");
    }

    function test_Gas_DeityPassNewWallet() public {
        vm.prank(FRESH);
        game.purchaseDeityPass{value: 100 ether}(0, 3, 0);
        _report("deity_pass_new_wallet");
    }

    function test_Gas_DegeneretteEthNewWallet() public {
        vm.prank(FRESH);
        game.betDegenerette{value: 0.01 ether}(0, 0, uint128(0.01 ether), 1, 3);
        _report("degenerette_eth_new_wallet");
    }

    function test_Gas_DegeneretteEthRegistered() public {
        vm.prank(REG);
        game.betDegenerette{value: 0.01 ether}(0, 0, uint128(0.01 ether), 1, 3);
        _report("degenerette_eth_registered");
    }

    function test_Gas_OverpayDistinctPayer() public {
        _ticket(OPERATOR, REG, 400, _price() * 2);
        _report("overpay_distinct_payer");
    }

    // ----- deposits -----

    function test_Gas_ReceiveRegisteredZeroBalance() public {
        vm.prank(REG);
        (bool ok,) = address(game).call{value: 1 ether}("");
        assertTrue(ok);
        _report("receive_registered_zero_balance");
    }

    function test_Gas_DepositAfkingRegisteredBeneficiary() public {
        uint32 regId = game.walletIdOf_g3120(REG);
        vm.prank(FUNDER);
        game.depositAfkingFunding{value: 1 ether}(regId);
        _report("deposit_afking_registered_beneficiary");
    }

    // ----- withdrawals -----

    function test_Gas_ClaimWinnings() public {
        _seeder().seedBalances(REG, 1 ether, 0);
        _restoreGame();
        vm.prank(REG);
        game.claimClaimable(0);
        _report("claim_winnings");
    }

    function test_Gas_ClaimWinningsStethFirst() public {
        _seeder().seedBalances(address(vault), 1 ether, 0);
        _restoreGame();
        vm.prank(address(vault));
        game.claimWinningsStethFirst();
        _report("claim_winnings_steth_first");
    }

    function test_Gas_WithdrawAfking() public {
        _seeder().seedBalances(REG, 0, 1 ether);
        _restoreGame();
        vm.prank(REG);
        game.withdrawAfkingFunding(0, 0.5 ether);
        _report("withdraw_afking");
    }

    // ----- whale passes -----

    function test_Gas_WhalePassClaimOnePass() public {
        _seeder().seedWhalePassClaims(REG, 2);
        _restoreGame();
        game.claimWhalePass(game.walletIdOf_g3120(REG));
        _report("whale_pass_claim_2_half_passes");
    }

    function test_Gas_WhalePassClaimFiveHalfPasses() public {
        _seeder().seedWhalePassClaims(REG, 5);
        _restoreGame();
        game.claimWhalePass(game.walletIdOf_g3120(REG));
        _report("whale_pass_claim_5_half_passes");
    }

    function test_Gas_WhalePassCreditFresh() public {
        uint32 id = game.walletIdOf_g3120(REG);
        _seeder().creditWhalePass(id, 4.5 ether + 0.01 ether);
        _report("whale_pass_credit_fresh");
        _restoreGame();
    }

    function test_Gas_WhalePassCreditExisting() public {
        uint32 id = game.walletIdOf_g3120(REG);
        WalletIdentityGasSeeder seeder = _seeder();
        seeder.seedWhalePassClaims(REG, 2);
        seeder.seedBalances(REG, 1, 0);
        seeder.creditWhalePass(id, 4.5 ether + 0.01 ether);
        _report("whale_pass_credit_existing");
        _restoreGame();
    }
}
