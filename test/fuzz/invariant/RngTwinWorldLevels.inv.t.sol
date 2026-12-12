// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {RngTwinWorld} from "./RngTwinWorld.inv.t.sol";
import {RngTwinHandler, RngTwinReport} from "../handlers/RngTwinHandler.sol";
import {MintPaymentKind} from "../../../contracts/interfaces/IDegenerusGame.sol";
import {TerminalLoanSeeder} from "../TerminalLoanSettlement.t.sol";

/// @title RngTwinWorldLevels -- property (t) of RngTwinWorld from a start state just before a
///        level transition the genesis campaign rarely reaches
/// @dev The modes are those of RngTwinWorld: the identity tier, the integrity checks and the floors
///      fail in every mode; the amount tier is reported by default and fails under
///      RNGTWIN_STRICT=true. A big campaign: this file with the other two RngTwinWorld files,
///      under FOUNDRY_PROFILE=deep or with raised inline numbers.
/// @notice After the base fixture, a whale (outside the actor set, never acting again) buys tickets
///         with real ETH on every purchase day and whole days are driven through the production
///         crank, until the purchase phase of `_targetLevel()` opens; the whale's orders for it fill
///         the next pool past its target, so the campaign's next daily requests latch and enter it.
///         The handler, the bystander baseline and the conservation set are taken from there.
abstract contract RngTwinWorldLevels is RngTwinWorld {
    address internal constant WHALE = address(uint160(0x3A1E5));
    uint256 internal constant WHALE_ORDER = 40 ether;
    uint256 internal constant MAX_DRIVE_DAYS = 200;

    function _targetLevel() internal pure virtual returns (uint24);

    function _beforeHandler() internal override {
        vm.deal(WHALE, 10_000_000 ether);
        uint24 target = _targetLevel();
        for (uint256 d; d < MAX_DRIVE_DAYS; ++d) {
            (uint24 lvl, bool inJackpot, bool latched, bool locked, uint256 price) = game.purchaseInfo_g1027();
            bool open = !inJackpot && !latched && !locked;
            if (lvl + 1 == target && open) {
                _whaleBuy(price);
                return;
            }
            require(lvl + 1 < target, "fixture: passed the target level");
            if (open) _whaleBuy(price);
            _driveDay(7_000 + d);
            require(!game.gameOver(), "fixture: the game ended during the drive");
        }
        revert("fixture: the target latch day was not reached");
    }

    /// @dev Non-vacuity at the CI budget of the level suites (20 runs of 64 calls).
    function _twinFloors() internal pure virtual override returns (RngTwinReport.Floors memory f) {
        f.runs = 20;
        f.windows = 50;
        f.doorsBefore = 15;
        f.doorsAfter = 15;
        f.doorsMid = 3;
        f.twinnedPct = 50;
    }

    /// @dev Real ticket orders until the next pool clears the level target with room to spare.
    function _whaleBuy(uint256 price) internal {
        for (uint256 i; i < 6; ++i) {
            vm.prank(WHALE);
            game.purchaseOrderFor{value: WHALE_ORDER}(
                0, WHALE_ORDER * 400 / price, 0, bytes32(0), MintPaymentKind.DirectEth, false);
        }
    }
}

/// @title RngTwinWorldEnding -- starts with the 30-day purchase deadline passed
/// @notice After the base fixture, actors 1, 4 and 7 buy small ticket orders; the clock moves 40
///         days and the terminal-loan seeder sets the passed deadline and queues entries for actors
///         0-5 at levels 1 and 2, so the terminal jackpot has a field. The campaign's first mining
///         call fires the normal ending: loan settlement, the terminal request, its word, the
///         terminal jackpot and the payout drain, each terminal window with the handler's doors
///         around its fulfilment.
contract RngTwinWorldEnding is RngTwinWorld {
    function _counterKey(string memory k) internal pure override returns (string memory) {
        return string.concat("TWE_", k);
    }

    function _beforeHandler() internal override {
        (,,,, uint256 price) = game.purchaseInfo_g1027();
        for (uint256 i = 1; i < N_ACTORS; i += 3) {
            vm.prank(actors[i]);
            game.purchaseOrderFor{value: price * 2}(0, 800, 0, bytes32(0), MintPaymentKind.DirectEth, false);
        }
        // An idle fixture completes no day, so its purchase clock never runs out. The terminal-loan
        // seeder (TerminalLoanSettlement.t.sol) sets a live level-1 purchase phase whose 30-day
        // deadline has passed with the next pool under target, as RngVectorTerminalLoans does.
        vm.warp(block.timestamp + 40 days);
        bytes memory runtime = address(game).code;
        vm.etch(address(game), type(TerminalLoanSeeder).runtimeCode);
        TerminalLoanSeeder(payable(address(game))).livePurchase(5);
        TerminalLoanSeeder(payable(address(game))).pastDeadline();
        // Entries at the level the ending pays and at the next one, for six actors.
        for (uint256 i; i < N_SEEDED; ++i) {
            uint32 id = game.walletIdOf_g3120(actors[i]);
            TerminalLoanSeeder(payable(address(game))).seedLevel(id, 1, uint32(400 * (i + 1)));
            if (i % 2 == 0) TerminalLoanSeeder(payable(address(game))).seedLevel(id, 2, 800);
        }
        vm.etch(address(game), runtime);
        _syncCoinflipFixtureDay(game.currentDayView_g542950());
        require(game.livenessTriggered(), "fixture: the purchase deadline is not due");
    }

    /// @dev The genesis campaign's non-vacuity floors (levels gained, doors that succeed only before
    ///      an ending) do not apply here; the twin report and the liveness drive still run.
    function afterInvariant() public override {
        RngTwinHandler t = RngTwinHandler(address(handler));
        t.settle();
        _followFlipFloor();
        RngTwinReport.check(t);
        RngTwinReport.accumulate(t, _counterKey(""));
        RngTwinReport.print(t, _counterKey(""));
        RngTwinReport.integrity(_counterKey(""));
        RngTwinReport.floors(_counterKey(""), _twinFloors());
        _checkLiveness();
    }

    /// @dev Non-vacuity at the CI budget (96 runs of 48 calls). The terminal session takes no door
    ///      between its mining calls, so that floor is zero here.
    function _twinFloors() internal pure override returns (RngTwinReport.Floors memory f) {
        f.runs = 96;
        f.windows = 20;
        f.doorsBefore = 8;
        f.doorsAfter = 6;
        f.doorsMid = 0;
        f.twinnedPct = 50;
        f.claims = 0;
        f.families = 0x2;
        f.familyWindows = 20;
    }

    /// @notice The terminal window with scripted doors: mining settles the book and sends the
    ///         terminal request; ETH and stETH donations, a coinflip deposit and a ticket order are
    ///         tried before the fulfilment, another donation and a winnings claim after it; mining
    ///         then runs the terminal draw and payout. Winners match the door-free world; the
    ///         donated balance moves award amounts only (the donation form of the comparison).
    function test_TwinWindowWithDoorsMatches() public override {
        RngTwinHandler t = RngTwinHandler(address(handler));
        bytes[] memory d1 = new bytes[](4);
        d1[0] = abi.encodeCall(t.tw_donateEth, (1, 5 ether));
        d1[1] = abi.encodeCall(t.tw_donateSteth, (2, 3 ether));
        d1[2] = abi.encodeCall(handler.cf_deposit, (3, 3, 1000));
        d1[3] = abi.encodeCall(handler.prog_buy, (4, 400, 0.5 ether));
        bytes[] memory d2 = new bytes[](2);
        d2[0] = abi.encodeCall(t.tw_donateEth, (5, 7 ether));
        d2[1] = abi.encodeCall(handler.g_claimWinnings, (0, 0));
        t.scriptWindow(d1, d2);
        for (uint256 i; i < 16 && t.terminalWindows() == 0; ++i) {
            handler.prog_mineFlip(0);
            t.settle();
        }
        assertEq(t.terminalWindows(), 1, "the terminal request was twinned");
        assertEq(t.compared(), 1, "the terminal window was compared");
        assertEq(t.donationWindows(), 1, "the donations landed inside the window");
        assertGt(t.wdEventsCompared(), 0, "word-dependent events were compared");
        RngTwinReport.checkStrict(t);
    }

    /// @dev One AFKing deposit between the terminal word and the terminal draw, then the draw.
    function _fundAfterTerminalWord(uint256 walletSeed) internal returns (RngTwinHandler t) {
        t = RngTwinHandler(address(handler));
        bytes[] memory d1 = new bytes[](0);
        bytes[] memory d2 = new bytes[](1);
        d2[0] = abi.encodeCall(handler.g_depositAfking, (1, walletSeed, 3 ether));
        t.scriptWindow(d1, d2);
        for (uint256 i; i < 16 && t.terminalWindows() == 0; ++i) {
            handler.prog_mineFlip(0);
            t.settle();
        }
        assertEq(t.terminalWindows(), 1, "the terminal request was twinned");
        assertEq(t.compared(), 1, "the terminal window was compared");
        assertGe(t.landedD2(19), 1, "the deposit landed after the fulfilment");
    }

    /// @notice AFKing funding held for sDGNRS is released into the final prizes at the ending
    ///         (GameOverModule._handleGameOverDrain), and depositAfkingFunding takes any payer for
    ///         any allocated wallet. A deposit to wallet 2 after the terminal word is public
    ///         raises every terminal award; the winners, their traits and their entries are the
    ///         door-free world's (the donation form of the comparison keeps all but the amount).
    function test_TwinTerminalFundingOfSdgnrsMovesAmountsOnly() public {
        // Wallet seed 519 selects the raw wallet id 2.
        RngTwinHandler t = _fundAfterTerminalWord(519);
        assertEq(t.donationWindows(), 1, "funding sDGNRS counts as a donation to the terminal budget");
        RngTwinReport.checkStrict(t);
    }

    /// @notice The same deposit to a player's wallet stays that player's balance: the terminal
    ///         window matches the door-free world in full, amounts included.
    function test_TwinTerminalFundingOfPlayerChangesNothing() public {
        RngTwinHandler t = _fundAfterTerminalWord(1);
        assertEq(t.donationWindows(), 0, "a player's funding is no donation");
        RngTwinReport.checkStrict(t);
    }

    /// @dev Inline config is not inherited: the budget is stated on this suite.
    /// forge-config: default.invariant.runs = 96
    /// forge-config: default.invariant.depth = 48
    /// forge-config: deep.invariant.runs = 192
    /// forge-config: deep.invariant.depth = 96
    function invariant_anyInputSafety() public override {
        super.invariant_anyInputSafety();
    }
}

/// @title RngTwinWorldBafLevel -- starts in the funded purchase phase of level 10: the campaign's
///        transition into it runs the x0 BAF rounds
contract RngTwinWorldBafLevel is RngTwinWorldLevels {
    function _targetLevel() internal pure override returns (uint24) {
        return 10;
    }

    function _counterKey(string memory k) internal pure override returns (string memory) {
        return string.concat("TWB_", k);
    }

    /// @dev Non-vacuity at this suite's CI budget (20 runs of 64 calls); family 6 is the BAF rounds.
    function _twinFloors() internal pure override returns (RngTwinReport.Floors memory f) {
        f.runs = 20;
        f.windows = 450;
        f.doorsBefore = 200;
        f.doorsAfter = 200;
        f.doorsMid = 60;
        f.twinnedPct = 50;
        f.claims = 40;
        f.families = 0x40;
        f.familyWindows = 30;
    }

    /// @dev Inline config is not inherited: the budget is stated on this suite.
    /// forge-config: default.invariant.runs = 20
    /// forge-config: default.invariant.depth = 64
    /// forge-config: deep.invariant.runs = 48
    /// forge-config: deep.invariant.depth = 96
    function invariant_anyInputSafety() public override {
        super.invariant_anyInputSafety();
    }
}

/// @title RngTwinWorldDecimatorLevel -- starts in the funded purchase phase of level 5, with the
///        Decimator window open since level 4; the transition into level 5 seals and draws its round
contract RngTwinWorldDecimatorLevel is RngTwinWorldLevels {
    function _targetLevel() internal pure override returns (uint24) {
        return 5;
    }

    function _counterKey(string memory k) internal pure override returns (string memory) {
        return string.concat("TWX_", k);
    }

    /// @dev Non-vacuity at this suite's CI budget (12 runs of 64 calls); family 7 is the Decimator.
    function _twinFloors() internal pure override returns (RngTwinReport.Floors memory f) {
        f.runs = 12;
        f.windows = 350;
        f.doorsBefore = 200;
        f.doorsAfter = 190;
        f.doorsMid = 60;
        f.twinnedPct = 50;
        f.claims = 30;
        f.families = 0x80;
        f.familyWindows = 4;
    }

    /// @dev Inline config is not inherited: the budget is stated on this suite.
    /// forge-config: default.invariant.runs = 12
    /// forge-config: default.invariant.depth = 64
    /// forge-config: deep.invariant.runs = 40
    /// forge-config: deep.invariant.depth = 96
    function invariant_anyInputSafety() public override {
        super.invariant_anyInputSafety();
    }
}
