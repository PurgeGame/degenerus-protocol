// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {BoxOrderLib} from "./BoxOrderLib.sol";
import {GameFunding} from "./GameFunding.sol";
import {OwnerTargetCall} from "./OwnerTargetCall.sol";
import {AnyInputProbe} from "../fuzz/helpers/AnyInputProbe.sol";
import {sDGNRS} from "../../contracts/sDGNRS.sol";
import {GameSlotKeys} from "./GameSlots.sol";

/// @title RngDoorSweep -- every player door of the randomness manifest, called with valid arguments
/// @notice A witness test calls `_sweepPrepare()` once outside any lock, then `_sweepDoors()` inside
///         the window it witnesses. Each door is one typed call (`abi.encodeWithSignature` with the
///         writer's exact signature) made by a prepared actor, its revert caught and its selector
///         recorded, with whether it took effect: the record the door writes when it changes
///         something (`_doorEffect`: an event of a named emitter, or for the activity-cache doors
///         a change of the cached word). After a sweep the test pins, door by door, one of three
///         outcomes its window requires (`_pinDoorTable`): landed with its effect, landed as a
///         no-op (an empty claim, a setting already in place), or refused with a selector.
///
///         Actors: SWEEP_A holds a wallet ID, a whale pass and its seat, a deity pass, Craps pass
///         credits, FLIP, WWXRP and an earned WWXRP prize, DGNRS, sDGNRS, DGVE, DGVF, a Game
///         claimable and an AFKing balance, and approves SWEEP_B everywhere (game operator and
///         every ERC20 allowance). SWEEP_B holds a wallet ID, a whale pass and FLIP. One fresh
///         actor per round (`_sweepFresh(round)`) takes the doors a wallet can pass only once (a
///         referral, a ballot, a code, a claim).
///         Arguments come from live state at the call: the current level, Craps period and day,
///         the nudge quote, an open custom battle, a located WWXRP or foil winner.
abstract contract RngDoorSweep is DeployProtocol {
    // ------------------------------------------------------------------ door indices
    uint256 internal constant D_ADMIN_RECEIVE = 0;
    uint256 internal constant D_ADMIN_PROPOSE = 1;
    uint256 internal constant D_ADMIN_VOTE = 2;
    uint256 internal constant D_ADMIN_DONATE_VRF = 3;
    uint256 internal constant D_AFF_CREATE_CODE = 4;
    uint256 internal constant D_AFF_REFER = 5;
    uint256 internal constant D_AFF_CLAIM = 6;
    uint256 internal constant D_SEAT_TRAITS = 7;
    uint256 internal constant D_SEAT_APPROVE = 8;
    uint256 internal constant D_SEAT_APPROVE_ALL = 9;
    uint256 internal constant D_SEAT_TRANSFER_FROM = 10;
    uint256 internal constant D_SEAT_SAFE_TRANSFER = 11;
    uint256 internal constant D_SEAT_SAFE_TRANSFER_DATA = 12;
    uint256 internal constant D_FLIP_APPROVE = 13;
    uint256 internal constant D_FLIP_TRANSFER = 14;
    uint256 internal constant D_FLIP_TRANSFER_FROM = 15;
    uint256 internal constant D_FLIP_DECIMATOR_BURN = 16;
    uint256 internal constant D_CF_PLAY = 17;
    uint256 internal constant D_CF_CLAIM = 18;
    uint256 internal constant D_CF_AUTO_REBUY = 19;
    uint256 internal constant D_CF_TAKE_PROFIT = 20;
    uint256 internal constant D_CF_CLAIM_CARRY = 21;
    uint256 internal constant D_GAME_PURCHASE_FOIL = 22;
    uint256 internal constant D_CRAPS_DONATE = 23;
    uint256 internal constant D_CRAPS_CONVERT = 24;
    uint256 internal constant D_CRAPS_UPGRADE_RESERVED = 25;
    uint256 internal constant D_CRAPS_PREFERRED = 26;
    uint256 internal constant D_CRAPS_AMEND = 27;
    uint256 internal constant D_CRAPS_ENTER_BATTLE = 28;
    uint256 internal constant D_CRAPS_APPLY_PASSES = 29;
    uint256 internal constant D_CRAPS_BUY_FUTURE = 30;
    uint256 internal constant D_CRAPS_UPGRADE_WINDOWS = 31;
    uint256 internal constant D_CRAPS_THROW = 32;
    uint256 internal constant D_CRAPS_PLAY = 33;
    uint256 internal constant D_DGNRS_TRANSFER = 34;
    uint256 internal constant D_DGNRS_TRANSFER_FROM = 35;
    uint256 internal constant D_DGNRS_APPROVE = 36;
    uint256 internal constant D_DGNRS_CLAIM_VESTED = 37;
    uint256 internal constant D_DGNRS_BURN = 38;
    uint256 internal constant D_DGVE_APPROVE = 39;
    uint256 internal constant D_DGVE_TRANSFER = 40;
    uint256 internal constant D_DGVE_TRANSFER_FROM = 41;
    uint256 internal constant D_DGVF_APPROVE = 42;
    uint256 internal constant D_DGVF_TRANSFER = 43;
    uint256 internal constant D_DGVF_TRANSFER_FROM = 44;
    uint256 internal constant D_GAME_CLAIM_BINGO = 45;
    uint256 internal constant D_GAME_CLAIM_DEAD_VRF = 46;
    uint256 internal constant D_GAME_SUBSCRIBE = 47;
    uint256 internal constant D_GAME_CLAIM_AFKING_FLIP = 48;
    uint256 internal constant D_GAME_DECURSE = 49;
    uint256 internal constant D_GAME_BORROW = 50;
    uint256 internal constant D_GAME_CLEAR_DEBT = 51;
    uint256 internal constant D_GAME_SWEEP_ACCOUNTS = 52;
    uint256 internal constant D_GAME_SMITE = 53;
    uint256 internal constant D_GAME_OPERATOR = 54;
    uint256 internal constant D_GAME_PURCHASE = 55;
    uint256 internal constant D_GAME_REDEEM_FLIP = 56;
    uint256 internal constant D_GAME_DEGENESIS_BOX = 57;
    uint256 internal constant D_GAME_FOIL_MATCH = 58;
    uint256 internal constant D_GAME_FOIL_MATCH_MANY = 59;
    uint256 internal constant D_GAME_GOLDEN_TICKET = 60;
    uint256 internal constant D_GAME_WHALE_PASS = 61;
    uint256 internal constant D_GAME_LAZY_PASS = 62;
    uint256 internal constant D_GAME_DEITY_PASS = 63;
    uint256 internal constant D_GAME_DEGENERETTE = 64;
    uint256 internal constant D_GAME_GIVE_BOON = 65;
    uint256 internal constant D_GAME_CLAIM_CLAIMABLE = 66;
    uint256 internal constant D_GAME_CLAIM_WINNINGS = 67;
    uint256 internal constant D_GAME_DEPOSIT_AFKING = 68;
    uint256 internal constant D_GAME_WITHDRAW_AFKING = 69;
    uint256 internal constant D_GAME_AFF_DGNRS = 70;
    uint256 internal constant D_GAME_AFF_DGNRS_MANY = 71;
    uint256 internal constant D_GAME_CLAIM_WHALE_PASS = 72;
    uint256 internal constant D_GAME_REVERSE_FLIP = 73;
    uint256 internal constant D_GAME_ACTIVITY_CACHE = 74;
    uint256 internal constant D_GAME_ACTIVITY_CACHE_ID = 75;
    uint256 internal constant D_GAME_RECEIVE = 76;
    uint256 internal constant D_GNRUS_BURN = 77;
    uint256 internal constant D_GNRUS_BALLOT = 78;
    uint256 internal constant D_BAF_CONSOLATION = 79;
    uint256 internal constant D_OG_DEPOSIT = 80;
    uint256 internal constant D_OG_PROPOSE = 81;
    uint256 internal constant D_OG_SUPPORT = 82;
    uint256 internal constant D_OG_DELEGATE = 83;
    uint256 internal constant D_OG_CLEAR_VOTE = 84;
    uint256 internal constant D_OG_WITHDRAW = 85;
    uint256 internal constant D_OG_EXECUTE = 86;
    uint256 internal constant D_OG_DIRECT_ACTION = 87;
    uint256 internal constant D_PARI_BET = 88;
    uint256 internal constant D_SDGNRS_ADVANCE = 89;
    uint256 internal constant D_SDGNRS_YEAR_SWEEP = 90;
    uint256 internal constant D_SDGNRS_BURN = 91;
    uint256 internal constant D_SDGNRS_BURN_WRAPPED = 92;
    uint256 internal constant D_SDGNRS_CLAIM_REDEMPTION = 93;
    uint256 internal constant D_VAULT_COMP = 94;
    uint256 internal constant D_VAULT_COMP_DONATE = 95;
    uint256 internal constant D_VAULT_BURN_COIN = 96;
    uint256 internal constant D_VAULT_BURN_ETH = 97;
    uint256 internal constant D_WWXRP_APPROVE = 98;
    uint256 internal constant D_WWXRP_TRANSFER = 99;
    uint256 internal constant D_WWXRP_TRANSFER_FROM = 100;
    uint256 internal constant D_WWXRP_WITHDRAW = 101;
    uint256 internal constant D_WWXRP_WITHDRAW_ACQUIRED = 102;
    uint256 internal constant D_WWXRP_ENTER_DRAW = 103;
    uint256 internal constant D_WWXRP_CLAIM = 104;
    uint256 internal constant DOOR_COUNT = 105;

    /// @dev Doors that run the mining crank: a window test that must not mine skips them.
    uint256 internal constant SWEEP_CRANK_DOORS = uint256(1) << D_SDGNRS_ADVANCE;
    uint256 internal constant SWEEP_ROUNDS = 8;

    // ------------------------------------------------------------------ actors and fixture state
    address internal constant SWEEP_A = address(0x5EE9A11CE);
    address internal constant SWEEP_B = address(0x5EE9B0B);
    address internal constant SWEEP_C = address(0x5EE9C0C);

    uint32 internal sweepIdA;
    uint32 internal sweepIdB;
    uint256 internal sweepSeatA;
    uint256 internal sweepSeatB;
    uint8 internal sweepDeitySymbol;
    uint64 internal sweepBattle;
    address internal sweepDgve;
    address internal sweepDgvf;
    bool internal sweepPrepared;

    // ------------------------------------------------------------------ outcomes of the last sweep
    uint256 internal sweepRound;
    uint256 internal doorsCalled;
    uint256 internal doorsLanded;
    /// @dev Doors that landed and took effect (their record, or a state change; `_doorEffect`).
    uint256 internal doorsEffect;
    bytes4[DOOR_COUNT] internal doorSelector;
    uint256 internal sweepBetId;
    uint24 internal sweepFutureDay;
    uint256 internal sweepOgProposal;
    bytes internal sweepOgData;

    // ==================================================================================== setup

    function _sweepFresh(uint256 round) internal pure returns (address) {
        return address(uint160(0x5EE9F000 + round));
    }

    /// @notice Gives the actors what the doors need. Runs outside any lock: every step is an
    ///         ordinary player action or the fixture seeding other suites use (`mintForGame`,
    ///         a Vault DGNRS transfer, a credited claimable).
    function _sweepPrepare() internal {
        require(!sweepPrepared, "sweep: prepared twice");
        sweepPrepared = true;
        sweepDgvf = vm.computeCreateAddress(address(vault), 1);
        sweepDgve = vm.computeCreateAddress(address(vault), 2);
        vm.deal(SWEEP_A, 20_000 ether);
        vm.deal(SWEEP_B, 2000 ether);
        vm.deal(SWEEP_C, 100 ether);

        // Passes: seats, far-future entries (the loan collateral), a deity for smite and boons.
        vm.prank(SWEEP_A);
        game.purchaseWhalePass{value: 50 ether}(0, 1, bytes32(0));
        vm.prank(SWEEP_B);
        game.purchaseWhalePass{value: 50 ether}(0, 1, bytes32(0));
        sweepIdA = game.walletIdOf_g3120(SWEEP_A);
        sweepIdB = game.walletIdOf_g3120(SWEEP_B);
        sweepSeatA = _sweepSeatOf(SWEEP_A);
        sweepSeatB = _sweepSeatOf(SWEEP_B);
        require(sweepSeatA != 0 && sweepSeatB != 0, "sweep: seats");
        for (uint256 s = 31; s > 0; --s) {
            vm.prank(SWEEP_A);
            (bool okD,) = address(game).call{value: 2000 ether}(
                abi.encodeWithSignature("purchaseDeityPass(uint32,uint8,bytes32)", uint32(0), uint8(s), bytes32(0))
            );
            if (okD) {
                sweepDeitySymbol = uint8(s);
                break;
            }
        }
        require(sweepDeitySymbol != 0, "sweep: no deity symbol free");

        // Tokens.
        vm.startPrank(address(game));
        coin.mintForGame_g152734(SWEEP_A, 5_000_000);
        coin.mintForGame_g152734(SWEEP_B, 1_000_000);
        wwxrp.mintPrize(SWEEP_A, 1_000_000);
        // An earned WWXRP prize, so each round's withdraw door mints a part of it.
        wwxrp.creditPrize(sweepIdA, 1_000_000);
        crapsBattle.creditPasses(sweepIdA, 200, 20);
        vm.stopPrank();
        _dgnrsFromVault(SWEEP_A, 5_000_000_000e12);
        vm.prank(address(game));
        sdgnrs.transferFromPool_g106128(sDGNRS.Pool.Reward, SWEEP_A, 5_000_000_000e12);
        // Backing as a live game accrues it, so a gambling burn clears the redemption floor.
        GameFunding.credit(game.walletIdOf_g3120(address(sdgnrs)), 50 ether);
        vm.startPrank(ContractAddresses.CREATOR);
        _sweepErc20(sweepDgve, SWEEP_A, _sweepBalance(sweepDgve, ContractAddresses.CREATOR) / 100);
        _sweepErc20(sweepDgvf, SWEEP_A, _sweepBalance(sweepDgvf, ContractAddresses.CREATOR) / 100);
        vm.stopPrank();
        GameFunding.credit(sweepIdA, 20 ether);

        // Approvals: SWEEP_B may act for SWEEP_A on the Game and move its tokens.
        vm.startPrank(SWEEP_A);
        game.setOperatorApproval(0, SWEEP_B, true);
        coin.approve(SWEEP_B, type(uint256).max);
        dgnrs.approve(SWEEP_B, type(uint256).max);
        wwxrp.approve(SWEEP_B, type(uint256).max);
        _sweepApprove(sweepDgve, SWEEP_B);
        _sweepApprove(sweepDgvf, SWEEP_B);
        _sweepApprove(sweepDgve, address(ownerGovernance));
        vm.stopPrank();

        // Vault-owner configuration: SWEEP_A creates battles and holds a comp allowance; the
        // Vault lends against far-future entries; the creator's DGVE is escrowed for direct actions.
        OwnerTargetCall.call(
            address(crapsBattle), abi.encodeWithSignature("setBattleCreator(address,bool)", SWEEP_A, true), 0
        );
        OwnerTargetCall.call(
            address(vault), abi.encodeWithSignature("setCrapsCompAllowance(address,uint256)", SWEEP_A, 50_000_000), 0
        );
        OwnerTargetCall.call(
            address(vault), abi.encodeWithSignature("setLiquidationBuyFallback(bool,uint256)", true, 0), 0
        );
        vm.prank(SWEEP_C);
        game.depositAfkingFunding{value: 50 ether}(game.walletIdOf_g3120(address(vault)));
        _sweepEscrowCreator();
        for (uint256 s = 3; s < 6; ++s) {
            vm.prank(ContractAddresses.OWNER_GOVERNANCE);
            (bool okC,) = address(gnrus)
                .call(abi.encodeWithSignature("setCharity(uint8,address)", uint8(s), address(uint160(0x5EE9C000 + s))));
            okC;
        }
        sweepBattle = _sweepCreateBattle(uint40(block.timestamp + 7 days));

        // Coinflip auto-rebuy, so the carry and take-profit doors have a subject; a foil pack and a
        // WWXRP draw entry, so the foil and draw claims can find a claim once a word lands.
        vm.startPrank(SWEEP_A);
        coinflip.setCoinflipAutoRebuy(0, true, 0);
        (,,,, uint256 priceWei) = game.purchaseInfo_g1027();
        (bool okFoil,) = address(game).call{value: priceWei * 20}(
            abi.encodeWithSignature(
                "purchaseOrderFor(uint32,uint256,uint256,bytes32,uint8,bool)",
                uint32(0),
                uint256(0),
                uint256(0),
                bytes32(0),
                uint8(0),
                true
            )
        );
        require(okFoil, "sweep: foil pack");
        wwxrp.enterDraw(0, 1000);
        vm.stopPrank();

        // One-shot actors, one per round.
        for (uint256 r; r < SWEEP_ROUNDS; ++r) {
            address f = _sweepFresh(r);
            vm.deal(f, 5000 ether);
            uint32 fid = _giveWalletId(f);
            vm.prank(address(game));
            coin.mintForGame_g152734(f, 100_000);
            vm.prank(address(game));
            sdgnrs.transferFromPool_g106128(sDGNRS.Pool.Reward, f, 1000e12);
            GameFunding.credit(fid, 0.5 ether);
        }
    }

    function _sweepCreateBattle(uint40 closeTime) private returns (uint64 slot) {
        vm.prank(SWEEP_A);
        (bool ok, bytes memory ret) = address(crapsBattle)
            .call(
                abi.encodeWithSignature(
                    "createBattle(uint32,uint8,uint16,uint24,uint40,bool,uint16)",
                    uint32(600),
                    uint8(5),
                    uint16(10),
                    uint24(2),
                    closeTime,
                    true,
                    uint16(10)
                )
            );
        require(ok, "sweep: custom battle");
        slot = abi.decode(ret, (uint64));
    }

    /// @dev The creator escrows its DGVE (the majority) and proposes one Vault setting that the
    ///      execute door can run once the block has moved on; SWEEP_B escrows a small position for
    ///      the support and clear-vote doors.
    function _sweepEscrowCreator() private {
        address owner = ContractAddresses.CREATOR;
        vm.startPrank(owner);
        _sweepErc20(sweepDgve, SWEEP_B, _sweepBalance(sweepDgve, owner) / 100);
        _sweepApprove(sweepDgve, address(ownerGovernance));
        ownerGovernance.deposit(_sweepBalance(sweepDgve, owner), address(0));
        sweepOgData = abi.encodeWithSignature("setLiquidationBuyFallback(bool,uint256)", true, uint256(0));
        sweepOgProposal = ownerGovernance.propose(owner, address(vault), 0, sweepOgData, 0);
        vm.stopPrank();
        vm.startPrank(SWEEP_B);
        _sweepApprove(sweepDgve, address(ownerGovernance));
        ownerGovernance.deposit(_sweepBalance(sweepDgve, SWEEP_B), address(0));
        vm.stopPrank();
        vm.roll(block.number + 1);
        vm.deal(address(vault), address(vault).balance + 50 ether);
    }

    function _sweepSeatOf(address who) internal view returns (uint256) {
        uint256 n = afkingSubToken.nextSerial();
        for (uint256 i = 1; i <= n; ++i) {
            (bool ok, bytes memory o) =
                address(afkingSubToken).staticcall(abi.encodeWithSignature("ownerOf(uint256)", i));
            if (ok && o.length >= 32 && abi.decode(o, (address)) == who) return i;
        }
        return 0;
    }

    function _sweepBalance(address token, address who) internal view returns (uint256) {
        (bool ok, bytes memory r) = token.staticcall(abi.encodeWithSignature("balanceOf(address)", who));
        return ok && r.length >= 32 ? abi.decode(r, (uint256)) : 0;
    }

    function _sweepErc20(address token, address to, uint256 amount) private {
        (bool ok,) = token.call(abi.encodeWithSignature("transfer(address,uint256)", to, amount));
        require(ok, "sweep: share transfer");
    }

    function _sweepApprove(address token, address spender) private {
        (bool ok,) = token.call(abi.encodeWithSignature("approve(address,uint256)", spender, type(uint256).max));
        require(ok, "sweep: share approval");
    }

    // ==================================================================================== sweep

    /// @notice Calls every door once. Outcomes land in `doorsCalled`, `doorsLanded` and
    ///         `doorSelector`; each call of the sweep starts them afresh and uses the next round's
    ///         one-shot actor.
    function _sweepDoors() internal {
        _sweepDoorsExcept(0);
    }

    /// @notice Calls every door not in `skip` (a mask of door indices).
    function _sweepDoorsExcept(uint256 skip) internal {
        require(sweepPrepared, "sweep: not prepared");
        require(sweepRound < SWEEP_ROUNDS, "sweep: rounds used up");
        doorsCalled = 0;
        doorsLanded = 0;
        doorsEffect = 0;
        for (uint256 i; i < DOOR_COUNT; ++i) {
            doorSelector[i] = bytes4(0);
        }
        _sweepAdmin(skip);
        _sweepAffiliate(skip);
        _sweepTokens(skip);
        _sweepCoinflip(skip);
        _sweepCraps(skip);
        _sweepGamePasses(skip);
        _sweepGameAccount(skip);
        _sweepGameClaims(skip);
        _sweepGovernance(skip);
        _sweepProtocolTokens(skip);
        _sweepSeat(skip);
        ++sweepRound;
        vm.getRecordedLogs();
    }

    function _door(uint256 skip, uint256 d, address who, address target, uint256 value, bytes memory data)
        internal
        returns (bool ok, bytes memory ret)
    {
        if (skip & (uint256(1) << d) != 0) return (false, "");
        doorsCalled |= uint256(1) << d;
        bool probed = _stateDoor(d);
        bytes32 stateBefore = probed ? _doorState(d) : bytes32(0);
        vm.recordLogs();
        vm.getRecordedLogs();
        vm.prank(who);
        (ok, ret) = target.call{value: value}(data);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool effect = ok && (_effectSeen(d, logs) || (probed && _doorState(d) != stateBefore));
        if (ok) doorsLanded |= uint256(1) << d;
        else doorSelector[d] = ret.length >= 4 ? bytes4(ret) : bytes4(0xffffffff);
        if (effect) doorsEffect |= uint256(1) << d;
    }

    // ------------------------------------------------------------------ effect predicates

    /// @dev The record a door writes when it takes effect: (emitter, event) or one of two events
    ///      of that emitter. A door that lands without it changed nothing a selection reads (an
    ///      empty claim, an unchanged setting). The two activity-cache doors write no record; their
    ///      effect is a change of the cached word (`_doorState`).
    function _doorEffect(uint256 d) internal view returns (address e, bytes32 t0, bytes32 t1) {
        bytes32 transfer = keccak256("Transfer(address,address,uint256)");
        bytes32 approval = keccak256("Approval(address,address,uint256)");
        if (d == D_ADMIN_RECEIVE) return (address(vault), keccak256("Deposit(address,uint256,uint256,uint256)"), 0);
        if (d == D_ADMIN_PROPOSE) {
            return (address(admin), keccak256("ProposalCreated(uint256,uint32,address,bytes32,uint32,uint8)"), 0);
        }
        if (d == D_ADMIN_VOTE) return (address(admin), keccak256("VoteCast(uint256,uint32,bool,uint256)"), 0);
        if (d == D_ADMIN_DONATE_VRF) return (address(game), keccak256("MiddayRngCredited(address,uint256,uint256)"), 0);
        if (d == D_AFF_CREATE_CODE) return (address(affiliate), keccak256("Affiliate(uint256,bytes32,uint32)"), 0);
        if (d == D_AFF_REFER) return (address(affiliate), keccak256("ReferralUpdated(uint32,bytes32,uint32,bool)"), 0);
        // The affiliate claim drains the subscriber's affiliate base into its AFKing FLIP.
        if (d == D_AFF_CLAIM) return (address(game), keccak256("AffiliateBaseDrained(uint32,uint256)"), 0);
        address seat = address(afkingSubToken);
        if (d == D_SEAT_TRAITS) return (seat, keccak256("SeatRestyled(uint256,uint8,uint24,uint24)"), 0);
        if (d == D_SEAT_APPROVE) return (seat, approval, 0);
        if (d == D_SEAT_APPROVE_ALL) return (seat, keccak256("ApprovalForAll(address,address,bool)"), 0);
        if (d >= D_SEAT_TRANSFER_FROM && d <= D_SEAT_SAFE_TRANSFER_DATA) return (seat, transfer, 0);
        if (d == D_FLIP_APPROVE) return (address(coin), approval, 0);
        if (d == D_FLIP_TRANSFER || d == D_FLIP_TRANSFER_FROM) return (address(coin), transfer, 0);
        if (d == D_FLIP_DECIMATOR_BURN) return (address(coin), keccak256("DecimatorBurn(uint32,uint256,uint64)"), 0);
        if (d == D_CF_PLAY) return (address(coinflip), keccak256("CoinflipDeposit(uint32,uint256)"), 0);
        // The two coinflip claims mint FLIP when something is claimable; the claim-state record
        // they always write is not an effect.
        if (d == D_CF_CLAIM || d == D_CF_CLAIM_CARRY) return (address(coin), transfer, 0);
        if (d == D_CF_AUTO_REBUY) return (address(coinflip), keccak256("CoinflipAutoRebuyToggled(uint32,bool)"), 0);
        if (d == D_CF_TAKE_PROFIT) return (address(coinflip), keccak256("CoinflipAutoRebuyStopSet(uint32,uint256)"), 0);
        address craps = address(crapsBattle);
        if (d == D_CRAPS_DONATE) return (craps, keccak256("CrapsBonusDonated(bytes32,address,uint256,uint256)"), 0);
        if (d == D_CRAPS_CONVERT) return (craps, keccak256("CrapsNormalPassesConverted(uint32,uint256,uint256)"), 0);
        if (d == D_CRAPS_UPGRADE_RESERVED || d == D_CRAPS_UPGRADE_WINDOWS) {
            return (craps, keccak256("CrapsDayWindowsUpgraded(uint32,uint24,uint8,uint256)"), 0);
        }
        if (d == D_CRAPS_PREFERRED) return (craps, keccak256("CrapsPreferredBoardSet(uint32,uint32)"), 0);
        if (d == D_CRAPS_AMEND) return (craps, keccak256("CrapsSlipAmended(uint256,uint256)"), 0);
        if (d == D_CRAPS_ENTER_BATTLE || d == D_CRAPS_THROW || d == D_CRAPS_PLAY) {
            return (craps, keccak256("CrapsSlipPlaced(uint32,uint256)"), 0);
        }
        if (d == D_CRAPS_APPLY_PASSES || d == D_CRAPS_BUY_FUTURE) {
            return (craps, keccak256("CrapsDayReserved(uint32,uint24,bool)"), 0);
        }
        if (d == D_DGNRS_TRANSFER || d == D_DGNRS_TRANSFER_FROM || d == D_DGNRS_CLAIM_VESTED) {
            return (address(dgnrs), transfer, 0);
        }
        if (d == D_DGNRS_APPROVE) return (address(dgnrs), approval, 0);
        if (d == D_DGNRS_BURN) {
            return (address(dgnrs), keccak256("BurnThrough(address,uint256,uint256,uint256,uint256)"), 0);
        }
        if (d == D_DGVE_APPROVE) return (sweepDgve, approval, 0);
        if (d == D_DGVE_TRANSFER || d == D_DGVE_TRANSFER_FROM) return (sweepDgve, transfer, 0);
        if (d == D_DGVF_APPROVE) return (sweepDgvf, approval, 0);
        if (d == D_DGVF_TRANSFER || d == D_DGVF_TRANSFER_FROM) return (sweepDgvf, transfer, 0);
        return _doorEffectGame(d);
    }

    function _doorEffectGame(uint256 d) private view returns (address e, bytes32 t0, bytes32 t1) {
        address g = address(game);
        if (d == D_GAME_CLAIM_BINGO) return (g, keccak256("BingoClaimed(uint32,uint256,uint8,uint256,uint256)"), 0);
        if (d == D_GAME_CLAIM_DEAD_VRF) return (g, keccak256("DeadVrfClaimed(uint32,uint256)"), 0);
        if (d == D_GAME_SUBSCRIBE) return (g, keccak256("SubscriptionUpdated(uint32,uint8,bool)"), 0);
        if (d == D_GAME_CLAIM_AFKING_FLIP) return (g, keccak256("AfkingFlipClaimed(uint32,uint256)"), 0);
        if (d == D_GAME_DECURSE) return (g, keccak256("Decursed(address,uint32)"), 0);
        if (d == D_GAME_BORROW) return (g, keccak256("LoanTaken(uint32,address,uint32,uint256,uint24,uint256)"), 0);
        if (d == D_GAME_CLEAR_DEBT) return (g, keccak256("LoanRepaid(uint32,address,uint256)"), 0);
        if (d == D_GAME_SWEEP_ACCOUNTS) return (g, keccak256("AccountSwept(uint32,uint32,uint256,uint256)"), 0);
        if (d == D_GAME_SMITE) return (g, keccak256("Smited(uint256,uint32)"), 0);
        if (d == D_GAME_OPERATOR) return (g, keccak256("OperatorApproval(uint32,address,bool)"), 0);
        if (d == D_GAME_PURCHASE) return (g, keccak256("EntriesBought(uint32,uint256,uint256)"), 0);
        if (d == D_GAME_PURCHASE_FOIL) return (g, keccak256("FoilPackBought(uint32,uint24,uint16,uint256)"), 0);
        // A FLIP redemption queues the tickets it buys.
        if (d == D_GAME_REDEEM_FLIP) {
            return (g, keccak256("EntriesQueuedScaled(uint32,uint24,uint32)"), keccak256("EntriesQueued(uint32,uint24,uint32)"));
        }
        if (d == D_GAME_DEGENESIS_BOX) return (g, keccak256("DegenesisBuy(uint32,uint8,uint32,uint256,uint256)"), 0);
        if (d == D_GAME_FOIL_MATCH || d == D_GAME_FOIL_MATCH_MANY) {
            return (g, keccak256("FoilMatchClaimed(uint32,uint24,uint256,uint8,uint256)"), 0);
        }
        if (d == D_GAME_GOLDEN_TICKET) return (g, keccak256("GoldenTicketFoil(uint32,uint24,uint8,uint8,uint256)"), 0);
        if (d == D_GAME_WHALE_PASS) return (g, keccak256("WhalePassPurchased(uint32,uint256,uint256)"), 0);
        if (d == D_GAME_LAZY_PASS) return (g, keccak256("LazyPassPurchased(uint32,uint24,uint256)"), 0);
        if (d == D_GAME_DEITY_PASS) return (g, keccak256("DeityPassPurchased(uint32,uint8,uint256,uint24)"), 0);
        if (d == D_GAME_DEGENERETTE) return (g, keccak256("DegeneretteBetPlaced(uint32,uint32,uint64,uint256)"), 0);
        if (d == D_GAME_GIVE_BOON) return (g, keccak256("DeityBoonIssued(uint32,uint32,uint24,uint8,uint8)"), 0);
        if (d == D_GAME_CLAIM_CLAIMABLE || d == D_GAME_CLAIM_WINNINGS) {
            return (g, keccak256("WinningsClaimed(uint32,uint256,uint128)"), 0);
        }
        if (d == D_GAME_DEPOSIT_AFKING || d == D_GAME_RECEIVE) return (g, keccak256("AfkingFunded(uint32,uint256)"), 0);
        if (d == D_GAME_WITHDRAW_AFKING) return (g, keccak256("AfkingWithdrew(uint32,uint256)"), 0);
        if (d == D_GAME_AFF_DGNRS || d == D_GAME_AFF_DGNRS_MANY) {
            return (g, keccak256("AffiliateDgnrsClaimed(uint32,uint24,address,uint256,uint256)"), 0);
        }
        if (d == D_GAME_CLAIM_WHALE_PASS) return (g, keccak256("WhalePassClaimed(uint32,address,uint256,uint24)"), 0);
        if (d == D_GAME_REVERSE_FLIP) return (g, keccak256("ReverseFlip(address,uint256,uint256)"), 0);
        if (d == D_GNRUS_BURN) return (address(gnrus), keccak256("Burn(address,uint256,uint256,uint256)"), 0);
        if (d == D_GNRUS_BALLOT) return (address(gnrus), keccak256("Voted(uint24,uint8,uint32,uint256)"), 0);
        if (d == D_BAF_CONSOLATION) {
            return (address(jackpots), keccak256("BafConsolationClaimed(uint32,uint24,uint256,uint256)"), 0);
        }
        address og = address(ownerGovernance);
        if (d == D_OG_DEPOSIT) return (og, keccak256("Deposited(address,uint256,address)"), 0);
        if (d == D_OG_PROPOSE) {
            return (og, keccak256("ProposalCreated(uint256,address,address,address,uint256,bytes,bytes32,uint256)"), 0);
        }
        if (d == D_OG_SUPPORT) return (og, keccak256("Supported(uint256,address,address,uint256,uint256)"), 0);
        if (d == D_OG_DELEGATE) return (og, keccak256("DelegateChanged(address,address,address)"), 0);
        if (d == D_OG_CLEAR_VOTE) return (og, keccak256("VoteCleared(uint256,address,address,uint256)"), 0);
        if (d == D_OG_WITHDRAW) return (og, keccak256("Withdrawn(address,uint256)"), 0);
        if (d == D_OG_EXECUTE) return (og, keccak256("Executed(uint256,address)"), 0);
        if (d == D_OG_DIRECT_ACTION) return (og, keccak256("DirectAction(address,bytes4,uint256)"), 0);
        if (d == D_PARI_BET) return (address(parimutuel), keccak256("BetPlaced(uint32,uint24,bool,uint256)"), 0);
        if (d == D_SDGNRS_ADVANCE) return (g, keccak256("MinerWork(address,uint8,uint256,uint256)"), 0);
        if (d == D_SDGNRS_YEAR_SWEEP) return (address(sdgnrs), keccak256("YearSweep(uint256,uint256,uint256,uint256)"), 0);
        // A burn before the ending files a redemption; after it, it pays out.
        if (d == D_SDGNRS_BURN || d == D_SDGNRS_BURN_WRAPPED) {
            return (address(sdgnrs), keccak256("RedemptionSubmitted(uint32,uint256,uint32)"),
                keccak256("Burn(address,uint256,uint256,uint256,uint256)"));
        }
        if (d == D_SDGNRS_CLAIM_REDEMPTION) {
            return (address(sdgnrs), keccak256("RedemptionClaimed(uint32,uint32,uint16,uint256,uint256,uint256)"), 0);
        }
        if (d == D_VAULT_COMP) return (address(vault), keccak256("CrapsCompGranted(address,uint32,uint8,uint256)"), 0);
        if (d == D_VAULT_COMP_DONATE) return (address(vault), keccak256("CrapsCompDonated(address,bool,uint256,uint256)"), 0);
        if (d == D_VAULT_BURN_COIN || d == D_VAULT_BURN_ETH) {
            return (address(vault), keccak256("Claim(address,uint256,uint256,uint256,uint256)"), 0);
        }
        if (d == D_WWXRP_APPROVE) return (address(wwxrp), keccak256("Approval(address,address,uint256)"), 0);
        if (d == D_WWXRP_TRANSFER || d == D_WWXRP_TRANSFER_FROM) {
            return (address(wwxrp), keccak256("Transfer(address,address,uint256)"), 0);
        }
        if (d == D_WWXRP_WITHDRAW || d == D_WWXRP_WITHDRAW_ACQUIRED) {
            return (address(wwxrp), keccak256("PrizeWithdrawn(uint32,address,uint256)"), 0);
        }
        if (d == D_WWXRP_ENTER_DRAW) {
            return (address(wwxrp), keccak256("DrawEntered(uint24,uint32,uint8,uint32,uint256,uint256,uint256)"), 0);
        }
        if (d == D_WWXRP_CLAIM) return (address(wwxrp), keccak256("DrawClaimed(uint24,uint32,bool,uint256,uint8,uint32)"), 0);
        return (address(0), 0, 0);
    }

    function _effectSeen(uint256 d, Vm.Log[] memory logs) internal view returns (bool) {
        (address e, bytes32 t0, bytes32 t1) = _doorEffect(d);
        if (t0 == bytes32(0)) return false;
        for (uint256 j; j < logs.length; ++j) {
            if (logs[j].emitter != e || logs[j].topics.length == 0) continue;
            if (logs[j].topics[0] == t0 || (t1 != bytes32(0) && logs[j].topics[0] == t1)) return true;
        }
        return false;
    }

    /// @dev Doors whose effect is a state change with no record: the two activity-cache doors.
    function _stateDoor(uint256 d) internal pure returns (bool) {
        return d == D_GAME_ACTIVITY_CACHE || d == D_GAME_ACTIVITY_CACHE_ID;
    }

    /// @dev The word a state door writes: the packed mint word holding the activity cache of the
    ///      account the door names (SWEEP_B for the address door, SWEEP_A for the ID door).
    function _doorState(uint256 d) internal view returns (bytes32) {
        uint32 id = d == D_GAME_ACTIVITY_CACHE ? sweepIdB : sweepIdA;
        return vm.load(address(game), GameSlotKeys.mintPacked(id));
    }

    // ------------------------------------------------------------------ Admin and affiliate

    function _sweepAdmin(uint256 skip) private {
        _door(skip, D_ADMIN_RECEIVE, SWEEP_C, address(admin), 0.01 ether, "");
        _door(
            skip,
            D_ADMIN_PROPOSE,
            SWEEP_A,
            address(admin),
            0,
            abi.encodeWithSignature(
                "propose(address,bytes32,uint32)", address(0xC0FFEE), bytes32(uint256(1)), uint32(300_000)
            )
        );
        _door(
            skip,
            D_ADMIN_VOTE,
            SWEEP_A,
            address(admin),
            0,
            abi.encodeWithSignature("vote(uint256,bool)", uint256(1), true)
        );
        _door(skip, D_ADMIN_DONATE_VRF, SWEEP_C, address(admin), 0.01 ether, abi.encodeWithSignature("donateVrf()"));
    }

    function _sweepAffiliate(uint256 skip) private {
        address f = _sweepFresh(sweepRound);
        _door(
            skip,
            D_AFF_CREATE_CODE,
            f,
            address(affiliate),
            0,
            abi.encodeWithSignature("createAffiliateCode(bytes32,uint8)", _sweepCode(sweepRound), uint8(10))
        );
        _door(
            skip,
            D_AFF_REFER,
            f,
            address(affiliate),
            0,
            abi.encodeWithSignature("referPlayer(bytes32)", bytes32(uint256(uint160(SWEEP_A))))
        );
        uint32[] memory ids = new uint32[](1);
        ids[0] = sweepIdA;
        _door(skip, D_AFF_CLAIM, SWEEP_A, address(affiliate), 0, abi.encodeWithSignature("claim(uint32[])", ids));
    }

    /// @dev An eight-letter affiliate code unique to the round.
    function _sweepCode(uint256 round) internal pure returns (bytes32) {
        bytes memory letters = bytes("SWEEPAAA");
        letters[7] = bytes1(uint8(0x41 + round % 26));
        letters[6] = bytes1(uint8(0x41 + (round / 26) % 26));
        return bytes32(letters);
    }

    // ------------------------------------------------------------------ FLIP, DGNRS, WWXRP, Vault shares

    function _sweepTokens(uint256 skip) private {
        _door(
            skip,
            D_FLIP_APPROVE,
            SWEEP_A,
            address(coin),
            0,
            abi.encodeWithSignature("approve(address,uint256)", SWEEP_B, type(uint256).max)
        );
        _door(
            skip,
            D_FLIP_TRANSFER,
            SWEEP_A,
            address(coin),
            0,
            abi.encodeWithSignature("transfer(address,uint256)", SWEEP_B, uint256(1000))
        );
        _door(
            skip,
            D_FLIP_TRANSFER_FROM,
            SWEEP_B,
            address(coin),
            0,
            abi.encodeWithSignature("transferFrom(address,address,uint256)", SWEEP_A, SWEEP_B, uint256(1000))
        );
        _door(
            skip,
            D_FLIP_DECIMATOR_BURN,
            SWEEP_A,
            address(coin),
            0,
            abi.encodeWithSignature("decimatorBurn(uint32,uint256,uint32)", uint32(0), uint256(5000), uint32(1))
        );

        _door(
            skip,
            D_DGNRS_APPROVE,
            SWEEP_A,
            address(dgnrs),
            0,
            abi.encodeWithSignature("approve(address,uint256)", SWEEP_B, type(uint256).max)
        );
        _door(
            skip,
            D_DGNRS_TRANSFER,
            SWEEP_A,
            address(dgnrs),
            0,
            abi.encodeWithSignature("transfer(address,uint256)", SWEEP_B, uint256(1e12))
        );
        _door(
            skip,
            D_DGNRS_TRANSFER_FROM,
            SWEEP_B,
            address(dgnrs),
            0,
            abi.encodeWithSignature("transferFrom(address,address,uint256)", SWEEP_A, SWEEP_B, uint256(1e12))
        );
        _door(skip, D_DGNRS_CLAIM_VESTED, SWEEP_C, address(dgnrs), 0, abi.encodeWithSignature("claimVested()"));
        _door(skip, D_DGNRS_BURN, SWEEP_A, address(dgnrs), 0, abi.encodeWithSignature("burn(uint256)", uint256(1e12)));

        _door(
            skip,
            D_WWXRP_APPROVE,
            SWEEP_A,
            address(wwxrp),
            0,
            abi.encodeWithSignature("approve(address,uint256)", SWEEP_B, type(uint256).max)
        );
        _door(
            skip,
            D_WWXRP_TRANSFER,
            SWEEP_A,
            address(wwxrp),
            0,
            abi.encodeWithSignature("transfer(address,uint256)", SWEEP_B, uint256(100))
        );
        _door(
            skip,
            D_WWXRP_TRANSFER_FROM,
            SWEEP_B,
            address(wwxrp),
            0,
            abi.encodeWithSignature("transferFrom(address,address,uint256)", SWEEP_A, SWEEP_B, uint256(100))
        );
        _door(
            skip,
            D_WWXRP_WITHDRAW,
            SWEEP_A,
            address(wwxrp),
            0,
            abi.encodeWithSignature("withdraw(uint32,uint256)", uint32(0), uint256(1000))
        );
        _door(
            skip,
            D_WWXRP_WITHDRAW_ACQUIRED,
            SWEEP_A,
            address(wwxrp),
            0,
            abi.encodeWithSignature("withdrawAcquired(uint32)", sweepIdA)
        );
        _door(
            skip,
            D_WWXRP_ENTER_DRAW,
            SWEEP_A,
            address(wwxrp),
            0,
            abi.encodeWithSignature("enterDraw(uint32,uint256)", uint32(0), uint256(1000))
        );
        (uint24 day, uint32 idx) = _sweepWwxrpWinner();
        _door(
            skip, D_WWXRP_CLAIM, SWEEP_C, address(wwxrp), 0, abi.encodeWithSignature("claim(uint24,uint32)", day, idx)
        );

        _door(
            skip,
            D_DGVE_APPROVE,
            SWEEP_A,
            sweepDgve,
            0,
            abi.encodeWithSignature("approve(address,uint256)", SWEEP_B, type(uint256).max)
        );
        _door(
            skip,
            D_DGVE_TRANSFER,
            SWEEP_A,
            sweepDgve,
            0,
            abi.encodeWithSignature("transfer(address,uint256)", SWEEP_B, uint256(1e12))
        );
        _door(
            skip,
            D_DGVE_TRANSFER_FROM,
            SWEEP_B,
            sweepDgve,
            0,
            abi.encodeWithSignature("transferFrom(address,address,uint256)", SWEEP_A, SWEEP_B, uint256(1e12))
        );
        _door(
            skip,
            D_DGVF_APPROVE,
            SWEEP_A,
            sweepDgvf,
            0,
            abi.encodeWithSignature("approve(address,uint256)", SWEEP_B, type(uint256).max)
        );
        _door(
            skip,
            D_DGVF_TRANSFER,
            SWEEP_A,
            sweepDgvf,
            0,
            abi.encodeWithSignature("transfer(address,uint256)", SWEEP_B, uint256(1e12))
        );
        _door(
            skip,
            D_DGVF_TRANSFER_FROM,
            SWEEP_B,
            sweepDgvf,
            0,
            abi.encodeWithSignature("transferFrom(address,address,uint256)", SWEEP_A, SWEEP_B, uint256(1e12))
        );
    }

    /// @dev The latest unclaimed WWXRP draw day with a winning entry, else yesterday's entry 0.
    function _sweepWwxrpWinner() internal view returns (uint24 day, uint32 idx) {
        uint24 today = game.currentDayView_g542950();
        for (uint24 back = 1; back < 6 && back < today; ++back) {
            uint24 d = today - back;
            (bool okF, bytes memory r) =
                address(wwxrp).staticcall(abi.encodeWithSignature("findWinningEntry(uint24)", d));
            if (!okF || r.length < 96) continue;
            (bool found, uint32 i,) = abi.decode(r, (bool, uint32, uint32));
            (bool okC, bytes memory c) = address(wwxrp).staticcall(abi.encodeWithSignature("dayClaimed(uint24)", d));
            if (found && okC && !abi.decode(c, (bool))) return (d, i);
        }
        return (today == 0 ? 0 : today - 1, 0);
    }

    // ------------------------------------------------------------------ Coinflip

    function _sweepCoinflip(uint256 skip) private {
        _door(
            skip,
            D_CF_PLAY,
            SWEEP_A,
            address(coinflip),
            0,
            abi.encodeWithSignature("playCoinflip(uint32,uint256)", uint32(0), uint256(1000))
        );
        _door(
            skip,
            D_CF_CLAIM,
            SWEEP_A,
            address(coinflip),
            0,
            abi.encodeWithSignature("claimCoinflips(uint32,uint256)", uint32(0), uint256(1))
        );
        _door(
            skip,
            D_CF_TAKE_PROFIT,
            SWEEP_A,
            address(coinflip),
            0,
            abi.encodeWithSignature(
                "setCoinflipAutoRebuyTakeProfit(uint32,uint256)", uint32(0), uint256(10_000 + sweepRound)
            )
        );
        _door(
            skip,
            D_CF_CLAIM_CARRY,
            SWEEP_A,
            address(coinflip),
            0,
            abi.encodeWithSignature("claimCoinflipCarry(uint32,uint256)", uint32(0), uint256(1))
        );
        _door(
            skip,
            D_CF_AUTO_REBUY,
            SWEEP_B,
            address(coinflip),
            0,
            abi.encodeWithSignature(
                "setCoinflipAutoRebuy(uint32,bool,uint256)", uint32(0), !_sweepAutoRebuyOn(sweepIdB), uint256(0)
            )
        );
    }

    function _sweepAutoRebuyOn(uint32 id) internal view returns (bool enabled) {
        (enabled,,,) = coinflip.coinflipAutoRebuyInfoById(id);
    }

    // ------------------------------------------------------------------ Craps

    function _sweepCraps(uint256 skip) private {
        (uint24 today, uint256 period,) = crapsBattle.currentBonusSlot();
        sweepFutureDay = today + 3 + uint24(sweepRound);
        uint64 slot = sweepBattle;
        _door(
            skip,
            D_CRAPS_PREFERRED,
            SWEEP_A,
            address(crapsBattle),
            0,
            abi.encodeWithSignature("setPreferredBoard(uint32,uint32)", uint32(0), uint32(1 + sweepRound % 3))
        );
        (bool okE, bytes memory betRet) = _door(
            skip,
            D_CRAPS_ENTER_BATTLE,
            SWEEP_A,
            address(crapsBattle),
            0,
            abi.encodeWithSignature("enterBattle(uint32,uint64,uint32,uint16)", uint32(0), slot, uint32(1), uint16(1))
        );
        if (okE && betRet.length >= 32) sweepBetId = abi.decode(betRet, (uint256));
        _door(
            skip,
            D_CRAPS_DONATE,
            SWEEP_A,
            address(crapsBattle),
            0,
            abi.encodeWithSignature("donate(bool,uint256,uint24)", true, uint256(slot - (uint64(1) << 40)), uint24(1))
        );
        _door(
            skip,
            D_CRAPS_PLAY,
            SWEEP_A,
            address(crapsBattle),
            0,
            abi.encodeWithSignature("playCraps(uint32,uint32,uint16)", uint32(0), uint32(1), uint16(1))
        );
        _door(
            skip,
            D_CRAPS_UPGRADE_WINDOWS,
            SWEEP_A,
            address(crapsBattle),
            0,
            abi.encodeWithSignature("upgradeDayWindows(uint32,uint24,uint8)", uint32(0), today, uint8(2))
        );
        // The round's fresh actor holds no day ticket, so its single-window entry is its own.
        address f = _sweepFresh(sweepRound);
        (bool okT, bytes memory throwRet) = _door(
            skip,
            D_CRAPS_THROW,
            f,
            address(crapsBattle),
            0,
            abi.encodeWithSignature("throwCraps(uint32,uint256,uint32,uint16)", uint32(0), period, uint32(1), uint16(1))
        );
        address amender = SWEEP_A;
        if (okT && throwRet.length >= 32) (sweepBetId, amender) = (abi.decode(throwRet, (uint256)), f);
        _door(
            skip,
            D_CRAPS_AMEND,
            amender,
            address(crapsBattle),
            0,
            abi.encodeWithSignature("amendSlip(uint32,uint256,uint32)", uint32(0), sweepBetId, uint32(2))
        );
        _door(
            skip,
            D_CRAPS_BUY_FUTURE,
            SWEEP_A,
            address(crapsBattle),
            0,
            abi.encodeWithSignature(
                "buyFutureCrapsDays(uint32,uint24,uint8,bool,uint32)",
                uint32(0),
                sweepFutureDay,
                uint8(1),
                false,
                uint32(1)
            )
        );
        _door(
            skip,
            D_CRAPS_APPLY_PASSES,
            SWEEP_A,
            address(crapsBattle),
            0,
            abi.encodeWithSignature(
                "applyCrapsPasses(uint32,uint24,uint8,bool,uint32)",
                uint32(0),
                sweepFutureDay + 20,
                uint8(1),
                false,
                uint32(1)
            )
        );
        _door(
            skip,
            D_CRAPS_UPGRADE_RESERVED,
            SWEEP_A,
            address(crapsBattle),
            0,
            abi.encodeWithSignature("upgradeReservedDay(uint32,uint24)", uint32(0), sweepFutureDay + 20)
        );
        _door(
            skip,
            D_CRAPS_CONVERT,
            SWEEP_A,
            address(crapsBattle),
            0,
            abi.encodeWithSignature("convertNormalToHigh(uint32,uint32)", uint32(0), uint32(1))
        );
    }

    // ------------------------------------------------------------------ Game: purchases and passes

    function _sweepGamePasses(uint256 skip) private {
        (,,,, uint256 priceWei) = game.purchaseInfo_g1027();
        _door(
            skip,
            D_GAME_PURCHASE,
            SWEEP_A,
            address(game),
            priceWei * 10 + 0.05 ether,
            abi.encodeWithSignature(
                "purchaseOrderFor(uint32,uint256,uint256,bytes32,uint8,bool)",
                uint32(0),
                uint256(4000),
                BoxOrderLib.boCustomFloor(0.05 ether),
                bytes32(0),
                uint8(0),
                false
            )
        );
        _door(
            skip,
            D_GAME_WHALE_PASS,
            SWEEP_A,
            address(game),
            50 ether,
            abi.encodeWithSignature("purchaseWhalePass(uint32,uint256,bytes32)", uint32(0), uint256(1), bytes32(0))
        );
        address f = _sweepFresh(sweepRound);
        _door(
            skip,
            D_GAME_LAZY_PASS,
            f,
            address(game),
            50 ether,
            abi.encodeWithSignature("purchaseLazyPass(uint32,bytes32)", uint32(0), bytes32(0))
        );
        _door(
            skip,
            D_GAME_DEITY_PASS,
            f,
            address(game),
            3000 ether,
            abi.encodeWithSignature(
                "purchaseDeityPass(uint32,uint8,bytes32)",
                uint32(0),
                uint8(sweepDeitySymbol - 1 - sweepRound),
                bytes32(0)
            )
        );
        _door(
            skip,
            D_GAME_DEGENESIS_BOX,
            SWEEP_A,
            address(game),
            0.01 ether,
            abi.encodeWithSignature("purchaseDegenesisBox(uint32,uint256)", uint32(0), uint256(0.01 ether))
        );
        _door(
            skip,
            D_GAME_DEGENERETTE,
            SWEEP_A,
            address(game),
            0.01 ether,
            abi.encodeWithSignature(
                "betDegenerette(uint32,uint8,uint128,uint8,uint8)",
                uint32(0),
                uint8(0),
                uint128(0.005 ether),
                uint8(2),
                uint8(3)
            )
        );
        _door(
            skip,
            D_GAME_REDEEM_FLIP,
            SWEEP_A,
            address(game),
            0,
            abi.encodeWithSignature("redeemFlip(uint32,uint256)", uint32(0), uint256(400))
        );
        _door(skip, D_GAME_RECEIVE, SWEEP_A, address(game), 0.01 ether, "");
        // The same door as a foil pack (one per buyer per day: the round's fresh actor buys it)
        // through SWEEP_A's default code.
        _door(
            skip,
            D_GAME_PURCHASE_FOIL,
            _sweepFresh(sweepRound),
            address(game),
            priceWei * 20,
            abi.encodeWithSignature(
                "purchaseOrderFor(uint32,uint256,uint256,bytes32,uint8,bool)",
                uint32(0),
                uint256(0),
                uint256(0),
                bytes32(uint256(uint160(SWEEP_A))),
                uint8(0),
                true
            )
        );
    }

    // ------------------------------------------------------------------ Game: account doors

    function _sweepGameAccount(uint256 skip) private {
        _door(
            skip,
            D_GAME_OPERATOR,
            SWEEP_A,
            address(game),
            0,
            abi.encodeWithSignature("setOperatorApproval(uint32,address,bool)", uint32(0), SWEEP_C, sweepRound % 2 == 0)
        );
        _door(
            skip,
            D_GAME_DEPOSIT_AFKING,
            SWEEP_B,
            address(game),
            0.1 ether,
            abi.encodeWithSignature("depositAfkingFunding(uint32)", sweepIdA)
        );
        _door(
            skip,
            D_GAME_WITHDRAW_AFKING,
            SWEEP_A,
            address(game),
            0,
            abi.encodeWithSignature("withdrawAfkingFunding(uint32,uint256)", uint32(0), uint256(0.01 ether))
        );
        _door(
            skip,
            D_GAME_SUBSCRIBE,
            SWEEP_A,
            address(game),
            0.1 ether,
            abi.encodeWithSignature(
                "subscribe(uint32,bool,uint8,uint256)", uint32(0), false, uint8(1 + sweepRound % 2), sweepSeatA
            )
        );
        uint24 due = game.currentLvl() + 1;
        _door(
            skip,
            D_GAME_BORROW,
            SWEEP_A,
            address(game),
            0,
            abi.encodeWithSignature(
                "borrow(uint32,uint24,uint256,uint256)", uint32(0), due, type(uint256).max, uint256(0)
            )
        );
        _door(
            skip,
            D_GAME_CLEAR_DEBT,
            SWEEP_A,
            address(game),
            100 ether,
            abi.encodeWithSignature("clearDebtNow(uint32)", uint32(0))
        );
        uint32[] memory ids = new uint32[](1);
        ids[0] = sweepIdA;
        _door(
            skip,
            D_GAME_SWEEP_ACCOUNTS,
            SWEEP_C,
            address(game),
            0,
            abi.encodeWithSignature("sweepAccounts(uint32[])", ids)
        );
        _door(
            skip,
            D_GAME_SMITE,
            SWEEP_A,
            address(game),
            0,
            abi.encodeWithSignature("smite(uint256,uint32)", uint256(sweepDeitySymbol), sweepIdB)
        );
        _door(skip, D_GAME_DECURSE, SWEEP_A, address(game), 0, abi.encodeWithSignature("decurse(uint32)", sweepIdB));
        _door(
            skip,
            D_GAME_GIVE_BOON,
            SWEEP_A,
            address(game),
            0,
            abi.encodeWithSignature(
                "giveBoon(uint32,uint32,uint8)",
                uint32(0),
                game.walletIdOf_g3120(_sweepFresh(sweepRound)),
                uint8(sweepRound % 3)
            )
        );
        (, uint256 cost) = game.rngNudgeQuote();
        _door(
            skip, D_GAME_REVERSE_FLIP, SWEEP_A, address(game), 0, abi.encodeWithSignature("reverseFlip(uint256)", cost)
        );
        _door(
            skip,
            D_GAME_ACTIVITY_CACHE,
            SWEEP_C,
            address(game),
            0,
            abi.encodeWithSignature("playerActivityScoreCached(address)", SWEEP_B)
        );
        _door(
            skip,
            D_GAME_ACTIVITY_CACHE_ID,
            SWEEP_C,
            address(game),
            0,
            abi.encodeWithSignature("playerActivityScoreCachedById_g975(uint32)", sweepIdA)
        );
    }

    // ------------------------------------------------------------------ Game: claims

    function _sweepGameClaims(uint256 skip) private {
        address f = _sweepFresh(sweepRound);
        uint32[] memory ids = new uint32[](1);
        ids[0] = sweepIdA;
        _door(
            skip,
            D_GAME_CLAIM_WINNINGS,
            SWEEP_A,
            address(game),
            0,
            abi.encodeWithSignature("claimWinnings(uint32,uint256)", uint32(0), uint256(0.01 ether))
        );
        _door(
            skip,
            D_GAME_CLAIM_CLAIMABLE,
            f,
            address(game),
            0,
            abi.encodeWithSignature("claimClaimable(uint32)", uint32(0))
        );
        _door(
            skip,
            D_GAME_CLAIM_AFKING_FLIP,
            SWEEP_C,
            address(game),
            0,
            abi.encodeWithSignature("claimAfkingFlip(uint32[])", ids)
        );
        _door(
            skip,
            D_GAME_AFF_DGNRS,
            SWEEP_A,
            address(game),
            0,
            abi.encodeWithSignature("claimAffiliateDgnrs(uint32)", uint32(0))
        );
        _door(
            skip,
            D_GAME_AFF_DGNRS_MANY,
            SWEEP_C,
            address(game),
            0,
            abi.encodeWithSignature("claimAffiliateDgnrs(uint32[])", ids)
        );
        _door(
            skip,
            D_GAME_CLAIM_WHALE_PASS,
            SWEEP_C,
            address(game),
            0,
            abi.encodeWithSignature("claimWhalePass(uint32)", _sweepWhaleClaimant())
        );
        _sweepFoilClaims(skip);
        _sweepBingo(skip);
        uint256[] memory refs = new uint256[](0);
        if (game.gameOver()) {
            (refs,,) = abi.decode(
                _sweepProbe(abi.encodeCall(AnyInputProbe.deadRefs, (sweepIdA, 8, 4096))), (uint256[], uint256, uint256)
            );
        }
        _door(
            skip,
            D_GAME_CLAIM_DEAD_VRF,
            SWEEP_A,
            address(game),
            0,
            abi.encodeWithSignature("claimDeadVrf(uint32,uint256[])", sweepIdA, refs)
        );
        uint24 lvl = game.currentLvl();
        _door(
            skip,
            D_BAF_CONSOLATION,
            SWEEP_A,
            address(jackpots),
            0,
            abi.encodeWithSignature("claimBafConsolation(uint32,uint24)", uint32(0), lvl == 0 ? uint24(0) : lvl - 1)
        );
        _door(
            skip,
            D_PARI_BET,
            SWEEP_A,
            address(parimutuel),
            0,
            abi.encodeWithSignature("placeBet(uint32,bool)", uint32(0), sweepRound % 2 == 0)
        );
    }

    function _sweepWhaleClaimant() internal view returns (uint32) {
        if (game.whalePassClaimAmount(SWEEP_A) != 0) return sweepIdA;
        if (game.whalePassClaimAmount(SWEEP_B) != 0) return sweepIdB;
        return sweepIdA;
    }

    /// @dev Locate an open gold claim and a winning foil ticket of the actors through the probe
    ///      view (etched inside a reverted snapshot), then claim; with none, claim the actor's
    ///      current level and today's first ticket.
    function _sweepFoilClaims(uint256 skip) private {
        uint24 cur = game.currentLvl();
        uint32 gid = sweepIdA;
        uint24 glvl = cur;
        bool gfound;
        for (uint256 k; k < 2 && !gfound; ++k) {
            uint32 wid = k == 0 ? sweepIdA : sweepIdB;
            for (uint256 j; j < 3 && !gfound; ++j) {
                if (j == 2 && cur == 0) break;
                uint24 lvl = j == 0 ? cur + 1 : (j == 1 ? cur : cur - 1);
                if (abi.decode(_sweepProbe(abi.encodeCall(AnyInputProbe.goldenOpen, (wid, lvl))), (bool))) {
                    (gid, glvl, gfound) = (wid, lvl, true);
                }
            }
        }
        _door(
            skip,
            D_GAME_GOLDEN_TICKET,
            SWEEP_C,
            address(game),
            0,
            abi.encodeWithSignature("claimGoldenTicket(uint32,uint24)", gid, glvl)
        );

        uint32 mid = sweepIdA;
        uint24 mday = game.currentDayView_g542950();
        uint8 mticket;
        for (uint256 k; k < 2; ++k) {
            uint32 wid = k == 0 ? sweepIdA : sweepIdB;
            (bool found, uint24 d, uint8 t) =
                abi.decode(_sweepProbe(abi.encodeCall(AnyInputProbe.foilMatchOpen, (wid))), (bool, uint24, uint8));
            if (found) {
                (mid, mday, mticket) = (wid, d, t);
                break;
            }
        }
        _door(
            skip,
            D_GAME_FOIL_MATCH,
            SWEEP_C,
            address(game),
            0,
            abi.encodeWithSignature("claimFoilMatch(uint32,uint256,uint256)", mid, uint256(mday), uint256(mticket))
        );
        uint32[] memory ids = new uint32[](1);
        uint24[] memory dayList = new uint24[](1);
        uint8[] memory idxs = new uint8[](1);
        (ids[0], dayList[0], idxs[0]) = (mid, mday, mticket);
        _door(
            skip,
            D_GAME_FOIL_MATCH_MANY,
            SWEEP_C,
            address(game),
            0,
            abi.encodeWithSignature("claimFoilMatchMany(uint32[],uint24[],uint8[])", ids, dayList, idxs)
        );
    }

    /// @dev True when SWEEP_A holds an unclaimed eight-color row at the open level.
    function _sweepBingoReady() internal returns (bool) {
        uint32[] memory ids = new uint32[](1);
        ids[0] = sweepIdA;
        (bool found,,,) = abi.decode(
            _sweepProbe(abi.encodeCall(AnyInputProbe.findBingo, (game.currentLvl() + 1, ids, 4096))),
            (bool, uint256, uint8, uint32[8])
        );
        return found;
    }

    function _sweepBingo(uint256 skip) private {
        uint32[] memory ids = new uint32[](2);
        ids[0] = sweepIdA;
        ids[1] = sweepIdB;
        uint24 cur = game.currentLvl();
        uint24 lvl = cur + 1;
        uint8 symbol;
        uint32[8] memory slots;
        uint256 who;
        for (uint256 j; j < 3; ++j) {
            if (j == 2 && cur == 0) break;
            uint24 l = j == 0 ? cur + 1 : (j == 1 ? cur : cur - 1);
            (bool found, uint256 w, uint8 s, uint32[8] memory sl) = abi.decode(
                _sweepProbe(abi.encodeCall(AnyInputProbe.findBingo, (l, ids, 4096))), (bool, uint256, uint8, uint32[8])
            );
            if (found) {
                (lvl, who, symbol, slots) = (l, w, s, sl);
                break;
            }
        }
        _door(
            skip,
            D_GAME_CLAIM_BINGO,
            who == 0 ? SWEEP_A : SWEEP_B,
            address(game),
            0,
            abi.encodeWithSignature("claimBingo(uint32,uint24,uint8,uint32[8])", uint32(0), lvl, symbol, slots)
        );
    }

    bytes internal _sweepProbeCode;

    function _sweepProbe(bytes memory data) internal returns (bytes memory ret) {
        if (_sweepProbeCode.length == 0) _sweepProbeCode = address(new AnyInputProbe()).code;
        uint256 snap = vm.snapshotState();
        bytes memory own = address(game).code;
        vm.etch(address(game), _sweepProbeCode);
        bool ok;
        (ok, ret) = address(game).staticcall(data);
        // The Game's own code goes back before the rollback, so execution evidence read from the
        // trace sees the deployed Game at every later door call.
        vm.etch(address(game), own);
        vm.revertToStateAndDelete(snap);
        require(ok, "sweep: probe reverted");
    }

    // ------------------------------------------------------------------ Owner governance and Vault

    function _sweepGovernance(uint256 skip) private {
        _door(
            skip,
            D_OG_EXECUTE,
            SWEEP_C,
            address(ownerGovernance),
            0,
            abi.encodeWithSignature("execute(uint256,bytes)", sweepOgProposal, sweepOgData)
        );
        _door(
            skip,
            D_OG_DEPOSIT,
            SWEEP_A,
            address(ownerGovernance),
            0,
            abi.encodeWithSignature("deposit(uint256,address)", uint256(1e12), address(0))
        );
        _door(
            skip,
            D_OG_DELEGATE,
            SWEEP_A,
            address(ownerGovernance),
            0,
            abi.encodeWithSignature("setVotingDelegate(address)", sweepRound % 2 == 0 ? SWEEP_B : SWEEP_C)
        );
        (bool okP, bytes memory pRet) = _door(
            skip,
            D_OG_PROPOSE,
            SWEEP_A,
            address(ownerGovernance),
            0,
            abi.encodeWithSignature(
                "propose(address,address,uint256,bytes,uint256)",
                SWEEP_A,
                address(vault),
                uint256(0),
                sweepOgData,
                uint256(0)
            )
        );
        uint256 fresh = okP && pRet.length >= 32 ? abi.decode(pRet, (uint256)) : sweepOgProposal;
        _door(
            skip,
            D_OG_SUPPORT,
            SWEEP_B,
            address(ownerGovernance),
            0,
            abi.encodeWithSignature("support(address,uint256,uint256)", SWEEP_B, fresh, uint256(0))
        );
        _door(
            skip,
            D_OG_CLEAR_VOTE,
            SWEEP_B,
            address(ownerGovernance),
            0,
            abi.encodeWithSignature("clearVote(address)", SWEEP_B)
        );
        _door(skip, D_OG_WITHDRAW, SWEEP_A, address(ownerGovernance), 0, abi.encodeWithSignature("withdraw()"));
        address[] memory owners = new address[](1);
        owners[0] = ContractAddresses.CREATOR;
        bytes memory purchase = abi.encodeWithSignature(
            "purchaseOrderFor(uint32,uint256,uint256,bytes32,uint8,bool)",
            uint32(0),
            uint256(400),
            uint256(0),
            bytes32(0),
            uint8(0),
            false
        );
        bytes memory action =
            abi.encodeWithSignature("playerAction(address,bytes,uint256)", address(game), purchase, uint256(1 ether));
        _door(
            skip,
            D_OG_DIRECT_ACTION,
            ContractAddresses.CREATOR,
            address(ownerGovernance),
            0,
            abi.encodeWithSignature("directAction(bytes,address[])", action, owners)
        );

        uint256[] memory codes = new uint256[](1);
        codes[0] = uint256(sweepIdB) | (uint256(2) << 160) | (uint256(sweepFutureDay + 10) << 176) | (uint256(1) << 200);
        _door(skip, D_VAULT_COMP, SWEEP_A, address(vault), 0, abi.encodeWithSignature("crapsComp(uint256[])", codes));
        _door(
            skip,
            D_VAULT_COMP_DONATE,
            SWEEP_A,
            address(vault),
            0,
            abi.encodeWithSignature(
                "crapsCompDonate(bool,uint256,uint24)", true, uint256(sweepBattle - (uint64(1) << 40)), uint24(1)
            )
        );
        _door(
            skip,
            D_VAULT_BURN_COIN,
            SWEEP_A,
            address(vault),
            0,
            abi.encodeWithSignature("burnCoin(uint256)", uint256(1e12))
        );
        _door(
            skip,
            D_VAULT_BURN_ETH,
            SWEEP_A,
            address(vault),
            0,
            abi.encodeWithSignature("burnEth(uint256)", uint256(1e12))
        );
    }

    // ------------------------------------------------------------------ sDGNRS, GNRUS, admin ballot

    function _sweepProtocolTokens(uint256 skip) private {
        address f = _sweepFresh(sweepRound);
        _door(
            skip,
            D_SDGNRS_BURN,
            SWEEP_A,
            address(sdgnrs),
            0,
            abi.encodeWithSignature("burn(uint256)", sdgnrs.balanceOf(SWEEP_A) / 16)
        );
        _door(
            skip,
            D_SDGNRS_BURN_WRAPPED,
            SWEEP_A,
            address(sdgnrs),
            0,
            abi.encodeWithSignature("burnWrapped(uint256)", dgnrs.balanceOf(SWEEP_A) / 16)
        );
        _door(
            skip,
            D_SDGNRS_CLAIM_REDEMPTION,
            SWEEP_A,
            address(sdgnrs),
            0,
            abi.encodeWithSignature("claimRedemption(uint32,uint32)", uint32(0), _sweepRedemptionBatch())
        );
        _door(skip, D_SDGNRS_YEAR_SWEEP, SWEEP_C, address(sdgnrs), 0, abi.encodeWithSignature("yearSweep()"));
        _door(
            skip,
            D_SDGNRS_ADVANCE,
            SWEEP_C,
            address(sdgnrs),
            0,
            abi.encodeWithSignature("gameAdvance(uint32)", uint32(0))
        );
        _door(
            skip,
            D_GNRUS_BALLOT,
            f,
            address(gnrus),
            0,
            abi.encodeWithSignature("castBallot(uint8)", uint8(3 + sweepRound % 3))
        );
        _door(skip, D_GNRUS_BURN, SWEEP_A, address(gnrus), 0, abi.encodeWithSignature("burn(uint256)", uint256(1e18)));
    }

    /// @dev The open or settling redemption batch holding SWEEP_A's claim, else the open batch.
    function _sweepRedemptionBatch() internal view returns (uint32) {
        (bool ok, bytes memory r) = address(sdgnrs).staticcall(abi.encodeWithSignature("redemptionBatchState()"));
        if (!ok || r.length < 128) return 1;
        (uint32 open, uint32 settling,,) = abi.decode(r, (uint32, uint32, uint32, uint256));
        for (uint256 k; k < 2; ++k) {
            uint32 batch = k == 0 ? open : settling;
            if (batch == 0) continue;
            (bool okP, bytes memory q) = address(sdgnrs)
                .staticcall(abi.encodeWithSignature("pendingRedemptions(uint32,uint32)", sweepIdA, batch));
            if (!okP || q.length < 64) continue;
            (uint80 tokens,) = abi.decode(q, (uint80, uint16));
            if (tokens != 0) return batch;
        }
        return open;
    }

    // ------------------------------------------------------------------ AFKing seat token (last: it moves the seat)

    function _sweepSeat(uint256 skip) private {
        address seat = address(afkingSubToken);
        uint256 id = sweepSeatB;
        _door(
            skip,
            D_SEAT_TRAITS,
            SWEEP_B,
            seat,
            0,
            abi.encodeWithSignature(
                "setSeatTraits(uint256,uint8,uint24,uint24)",
                id,
                uint8(1 + sweepRound % 31),
                uint24(0x112233),
                uint24(0x445566)
            )
        );
        _door(
            skip,
            D_SEAT_APPROVE_ALL,
            SWEEP_B,
            seat,
            0,
            abi.encodeWithSignature("setApprovalForAll(address,bool)", SWEEP_C, sweepRound % 2 == 0)
        );
        _door(skip, D_SEAT_APPROVE, SWEEP_B, seat, 0, abi.encodeWithSignature("approve(address,uint256)", SWEEP_A, id));
        _door(
            skip,
            D_SEAT_TRANSFER_FROM,
            SWEEP_B,
            seat,
            0,
            abi.encodeWithSignature("transferFrom(address,address,uint256)", SWEEP_B, SWEEP_A, id)
        );
        _door(
            skip,
            D_SEAT_SAFE_TRANSFER,
            SWEEP_A,
            seat,
            0,
            abi.encodeWithSignature("safeTransferFrom(address,address,uint256)", SWEEP_A, SWEEP_B, id)
        );
        _door(
            skip,
            D_SEAT_SAFE_TRANSFER_DATA,
            SWEEP_B,
            seat,
            0,
            abi.encodeWithSignature("safeTransferFrom(address,address,uint256,bytes)", SWEEP_B, SWEEP_A, id, bytes(""))
        );
        // The seat goes back to SWEEP_B for the next round.
        vm.prank(SWEEP_A);
        (bool back,) = seat.call(abi.encodeWithSignature("transferFrom(address,address,uint256)", SWEEP_A, SWEEP_B, id));
        back;
    }

    // ==================================================================================== results

    function _doorLanded(uint256 d) internal view returns (bool) {
        return doorsLanded & (uint256(1) << d) != 0;
    }

    function _doorTookEffect(uint256 d) internal view returns (bool) {
        return doorsEffect & (uint256(1) << d) != 0;
    }

    /// @dev A pin-table entry for a door that lands and changes nothing in its window (an empty
    ///      claim, a setting already in place). Zero pins landed with its effect; any other entry
    ///      is the selector of the guard that must refuse it.
    bytes4 internal constant DOOR_NOOP = bytes4(keccak256("SweepDoorNoOp()"));

    /// @notice Pins every door not in `skip` to its entry of `e` (zero = landed with its effect,
    ///         DOOR_NOOP = landed without it, else refused with that selector). Logs every
    ///         mismatch before failing. Returns the doors pinned to take effect.
    function _pinDoorTable(string memory window, bytes4[DOOR_COUNT] memory e, uint256 skip)
        internal
        returns (uint256 effectMask)
    {
        uint256 bad;
        uint256 noopMask;
        uint256 refusedMask;
        for (uint256 d; d < DOOR_COUNT; ++d) {
            uint256 bit = uint256(1) << d;
            if (skip & bit != 0) continue;
            bool called = doorsCalled & bit != 0;
            bool ok;
            if (e[d] == bytes4(0)) {
                effectMask |= bit;
                ok = called && _doorLanded(d) && _doorTookEffect(d);
            } else if (e[d] == DOOR_NOOP) {
                noopMask |= bit;
                ok = called && _doorLanded(d) && !_doorTookEffect(d);
            } else {
                refusedMask |= bit;
                ok = called && !_doorLanded(d) && doorSelector[d] == e[d];
            }
            if (!ok) {
                ++bad;
                emit log_string(string.concat("MISMATCH ", window, " ", _doorName(d), " expected ", _pinName(e[d]),
                    " got ", _outcomeName(d)));
            }
        }
        emit log_named_uint(string.concat("pinned at ", window, ": landed with effect"), _bits(effectMask));
        emit log_named_uint(string.concat("pinned at ", window, ": landed as no-op"), _bits(noopMask));
        emit log_named_uint(string.concat("pinned at ", window, ": refused"), _bits(refusedMask));
        assertEq(bad, 0, string.concat("door outcomes differ from the pinned table: ", window));
    }

    function _bits(uint256 x) internal pure returns (uint256 c) {
        for (; x != 0; x &= x - 1) ++c;
    }

    function _pinName(bytes4 e) internal pure returns (string memory) {
        if (e == bytes4(0)) return "effect";
        if (e == DOOR_NOOP) return "no-op";
        return string.concat("refused ", vm.toString(abi.encodePacked(e)));
    }

    function _outcomeName(uint256 d) internal view returns (string memory) {
        if (doorsCalled & (uint256(1) << d) == 0) return "not called";
        if (!_doorLanded(d)) return string.concat("refused ", vm.toString(abi.encodePacked(doorSelector[d])));
        return _doorTookEffect(d) ? "effect" : "no-op";
    }

    /// @notice Logs one line per called door: landed, or refused with its selector.
    function _logDoors(string memory window) internal {
        emit log_string(string.concat("== door outcomes: ", window));
        for (uint256 d; d < DOOR_COUNT; ++d) {
            if (doorsCalled & (uint256(1) << d) == 0) continue;
            if (_doorLanded(d)) {
                emit log_string(string.concat(
                        _doorTookEffect(d) ? "effect  " : "no-op   ", vm.toString(d), " ", _doorName(d)
                    ));
            } else {
                emit log_string(string.concat(
                        "refused ", vm.toString(d), " ", _doorName(d), " ", vm.toString(bytes32(doorSelector[d]))
                    ));
            }
        }
    }

    function _doorName(uint256 d) internal pure returns (string memory) {
        string[DOOR_COUNT] memory n = [
            "ADMIN:receive()",
            "ADMIN:propose(address,bytes32,uint32)",
            "ADMIN:vote(uint256,bool)",
            "ADMIN:donateVrf()",
            "AFFILIATE:createAffiliateCode(bytes32,uint8)",
            "AFFILIATE:referPlayer(bytes32)",
            "AFFILIATE:claim(uint32[])",
            "AFKING_SUB_TOKEN:setSeatTraits(uint256,uint8,uint24,uint24)",
            "AFKING_SUB_TOKEN:approve(address,uint256)",
            "AFKING_SUB_TOKEN:setApprovalForAll(address,bool)",
            "AFKING_SUB_TOKEN:transferFrom(address,address,uint256)",
            "AFKING_SUB_TOKEN:safeTransferFrom(address,address,uint256)",
            "AFKING_SUB_TOKEN:safeTransferFrom(address,address,uint256,bytes)",
            "COIN:approve(address,uint256)",
            "COIN:transfer(address,uint256)",
            "COIN:transferFrom(address,address,uint256)",
            "COIN:decimatorBurn(uint32,uint256,uint32)",
            "COINFLIP:playCoinflip(uint32,uint256)",
            "COINFLIP:claimCoinflips(uint32,uint256)",
            "COINFLIP:setCoinflipAutoRebuy(uint32,bool,uint256)",
            "COINFLIP:setCoinflipAutoRebuyTakeProfit(uint32,uint256)",
            "COINFLIP:claimCoinflipCarry(uint32,uint256)",
            "GAME:purchaseOrderFor(foil pack, affiliate code)",
            "CRAPS:donate(bool,uint256,uint24)",
            "CRAPS:convertNormalToHigh(uint32,uint32)",
            "CRAPS:upgradeReservedDay(uint32,uint24)",
            "CRAPS:setPreferredBoard(uint32,uint32)",
            "CRAPS:amendSlip(uint32,uint256,uint32)",
            "CRAPS:enterBattle(uint32,uint64,uint32,uint16)",
            "CRAPS:applyCrapsPasses(uint32,uint24,uint8,bool,uint32)",
            "CRAPS:buyFutureCrapsDays(uint32,uint24,uint8,bool,uint32)",
            "CRAPS:upgradeDayWindows(uint32,uint24,uint8)",
            "CRAPS:throwCraps(uint32,uint256,uint32,uint16)",
            "CRAPS:playCraps(uint32,uint32,uint16)",
            "DGNRS:transfer(address,uint256)",
            "DGNRS:transferFrom(address,address,uint256)",
            "DGNRS:approve(address,uint256)",
            "DGNRS:claimVested()",
            "DGNRS:burn(uint256)",
            "DGVE:approve(address,uint256)",
            "DGVE:transfer(address,uint256)",
            "DGVE:transferFrom(address,address,uint256)",
            "DGVF:approve(address,uint256)",
            "DGVF:transfer(address,uint256)",
            "DGVF:transferFrom(address,address,uint256)",
            "GAME:claimBingo(uint32,uint24,uint8,uint32[8])",
            "GAME:claimDeadVrf(uint32,uint256[])",
            "GAME:subscribe(uint32,bool,uint8,uint256)",
            "GAME:claimAfkingFlip(uint32[])",
            "GAME:decurse(uint32)",
            "GAME:borrow(uint32,uint24,uint256,uint256)",
            "GAME:clearDebtNow(uint32)",
            "GAME:sweepAccounts(uint32[])",
            "GAME:smite(uint256,uint32)",
            "GAME:setOperatorApproval(uint32,address,bool)",
            "GAME:purchaseOrderFor(uint32,uint256,uint256,bytes32,MintPaymentKind,bool)",
            "GAME:redeemFlip(uint32,uint256)",
            "GAME:purchaseDegenesisBox(uint32,uint256)",
            "GAME:claimFoilMatch(uint32,uint256,uint256)",
            "GAME:claimFoilMatchMany(uint32[],uint24[],uint8[])",
            "GAME:claimGoldenTicket(uint32,uint24)",
            "GAME:purchaseWhalePass(uint32,uint256,bytes32)",
            "GAME:purchaseLazyPass(uint32,bytes32)",
            "GAME:purchaseDeityPass(uint32,uint8,bytes32)",
            "GAME:betDegenerette(uint32,uint8,uint128,uint8,uint8)",
            "GAME:giveBoon(uint32,uint32,uint8)",
            "GAME:claimClaimable(uint32)",
            "GAME:claimWinnings(uint32,uint256)",
            "GAME:depositAfkingFunding(uint32)",
            "GAME:withdrawAfkingFunding(uint32,uint256)",
            "GAME:claimAffiliateDgnrs(uint32)",
            "GAME:claimAffiliateDgnrs(uint32[])",
            "GAME:claimWhalePass(uint32)",
            "GAME:reverseFlip(uint256)",
            "GAME:playerActivityScoreCached(address)",
            "GAME:playerActivityScoreCachedById_g975(uint32)",
            "GAME:receive()",
            "GNRUS:burn(uint256)",
            "GNRUS:castBallot(uint8)",
            "JACKPOTS:claimBafConsolation(uint32,uint24)",
            "OWNER_GOVERNANCE:deposit(uint256,address)",
            "OWNER_GOVERNANCE:propose(address,address,uint256,bytes,uint256)",
            "OWNER_GOVERNANCE:support(address,uint256,uint256)",
            "OWNER_GOVERNANCE:setVotingDelegate(address)",
            "OWNER_GOVERNANCE:clearVote(address)",
            "OWNER_GOVERNANCE:withdraw()",
            "OWNER_GOVERNANCE:execute(uint256,bytes)",
            "OWNER_GOVERNANCE:directAction(bytes,address[])",
            "PARIMUTUEL:placeBet(uint32,bool)",
            "SDGNRS:gameAdvance(uint32)",
            "SDGNRS:yearSweep()",
            "SDGNRS:burn(uint256)",
            "SDGNRS:burnWrapped(uint256)",
            "SDGNRS:claimRedemption(uint32,uint32)",
            "VAULT:crapsComp(uint256[])",
            "VAULT:crapsCompDonate(bool,uint256,uint24)",
            "VAULT:burnCoin(uint256)",
            "VAULT:burnEth(uint256)",
            "WWXRP:approve(address,uint256)",
            "WWXRP:transfer(address,uint256)",
            "WWXRP:transferFrom(address,address,uint256)",
            "WWXRP:withdraw(uint32,uint256)",
            "WWXRP:withdrawAcquired(uint32)",
            "WWXRP:enterDraw(uint32,uint256)",
            "WWXRP:claim(uint24,uint32)"
        ];
        return n[d];
    }

    function _err(string memory sig) internal pure returns (bytes4) {
        return bytes4(keccak256(bytes(sig)));
    }

    /// @dev The doors each door's own standing guard refuses on a level-0 day with no lock, no
    ///      stall and no ending.
    function _standingGuards() internal pure returns (bytes4[DOOR_COUNT] memory e) {
        e[D_ADMIN_PROPOSE] = _err("NotStalled()"); // a coordinator swap needs a VRF stall
        e[D_ADMIN_VOTE] = _err("ProposalNotActive()"); // no swap proposal exists without a stall
        e[D_FLIP_DECIMATOR_BURN] = _err("NotDecimatorWindow()"); // no Decimator window is open
        e[D_DGNRS_CLAIM_VESTED] = _err("Insufficient()"); // nothing vests until a level is gained
        e[D_DGNRS_BURN] = _err("GameNotOver()"); // DGNRS redeems only after the ending
        e[D_GAME_CLAIM_BINGO] = _err("NotSlotOwner()"); // no eight-color row is held
        e[D_GAME_CLAIM_DEAD_VRF] = _err("E()"); // dead-VRF holdings settle only after the ending
        e[D_GAME_SWEEP_ACCOUNTS] = _err("E()"); // no acquired (seized) account exists
        e[D_GAME_REDEEM_FLIP] = _err("E()"); // the FLIP purchase window opens at a full pool
        e[D_GAME_DEGENESIS_BOX] = _err("E()"); // the Degenesis sale is over
        e[D_GAME_FOIL_MATCH] = _err("NoClaimableMatch()"); // the pack holds no scoring ticket
        e[D_GAME_FOIL_MATCH_MANY] = _err("StaleBatch()"); // the same, through the batch door
        e[D_GAME_GOLDEN_TICKET] = _err("NoGoldenTicket()"); // the pack holds fewer than three golds
        e[D_GAME_AFF_DGNRS] = _err("NotStarted()"); // affiliate DGNRS claims start after level 0
        e[D_GAME_CLAIM_WHALE_PASS] = _err("NothingToClaim()"); // no deferred half-passes
        e[D_GNRUS_BURN] = _err("InsufficientBalance()"); // GNRUS reaches only a charity winner
        e[D_BAF_CONSOLATION] = _err("NothingToClaim()"); // no skipped BAF bracket
        e[D_PARI_BET] = _err("MarketClosed()"); // the growth market opens after round 0
        e[D_SDGNRS_YEAR_SWEEP] = _err("SweepNotReady()"); // a year after the ending
        e[D_SDGNRS_CLAIM_REDEMPTION] = _err("NotGameOver()"); // redemption claims settle after the ending
        e[D_WWXRP_WITHDRAW_ACQUIRED] = _err("NotApproved()"); // no acquired account exists
        e[D_WWXRP_CLAIM] = _err("NoPrize()"); // the located draw day pays no prize
        // Doors that land and change nothing in these windows: they are not effect witnesses.
        e[D_AFF_CLAIM] = DOOR_NOOP; // SWEEP_A's subscription holds no affiliate base to drain
        e[D_CF_CLAIM] = DOOR_NOOP; // no-op unless SWEEP_A holds stored winnings
        e[D_CF_CLAIM_CARRY] = DOOR_NOOP; // no-op unless SWEEP_A holds a carry
        e[D_GAME_CLAIM_AFKING_FLIP] = DOOR_NOOP; // SWEEP_A's subscription holds no AFKing FLIP
        e[D_GAME_AFF_DGNRS_MANY] = DOOR_NOOP; // the batch skips an account with nothing to claim
        e[D_GAME_ACTIVITY_CACHE_ID] = DOOR_NOOP; // SWEEP_A's cache already holds this level
        // SWEEP_B's cache holds the level it was written at: a level-0 window changes nothing, a
        // window past level 0 refreshes it.
        e[D_GAME_ACTIVITY_CACHE] = DOOR_NOOP;
    }
}
