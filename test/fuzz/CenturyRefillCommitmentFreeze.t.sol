// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {BoundaryGasFixture, PhaseEndSeeder} from "../gas/Lvl100PhaseEndAdvanceGas.t.sol";
import {SdgnrsTransitionSeeder} from "../economics/SdgnrsCenturyTransition.t.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {EntropyLib} from "../../contracts/libraries/EntropyLib.sol";
import {RngTags} from "../../contracts/libraries/RngTags.sol";
import {sDGNRS} from "../../contracts/sDGNRS.sol";
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";

/// @dev Initial conditions only: Game-held backing for sDGNRS, so a live burn clears the
///      redemption minimum (a burn is valued against sDGNRS's claimable balance on the Game).
contract CenturyBackingSeeder is DegenerusGameStorage {
    function creditSdgnrs(uint256 amount) external {
        _creditClaimable(_walletIdOf(ContractAddresses.SDGNRS), amount);
        claimablePool += uint128(amount);
    }
}

/// @dev Level 99 on its last purchase day with no request outstanding, so the next daily request
///      is the real one that promotes the level to 100, and the real requests of the level-100
///      jackpot phase follow it. Two wallet sets act through real doors.
abstract contract CenturyRequestFixture is BoundaryGasFixture {
    uint256 internal constant COHORT = 6;
    uint256 internal constant LATE = 6;

    address[COHORT] internal cohort;
    address[LATE] internal late;

    function _centuryFixture() internal {
        bytes memory realCode = address(game).code;
        PhaseEndSeeder seeder = _etchSeedRestore();
        seeder.seedTransitionDone(100, uint256(keccak256("century-fixture")) | 1);
        vm.etch(address(game), type(SdgnrsTransitionSeeder).runtimeCode);
        SdgnrsTransitionSeeder(address(game)).openTransitionDailyPhase();
        _restore(realCode);
        vm.etch(address(game), type(SdgnrsTransitionSeeder).runtimeCode);
        SdgnrsTransitionSeeder(address(game)).prepareCenturyRequest(0);
        vm.etch(address(game), realCode);
        // Completion drains scheduled table cohorts, whose mid-day requests need a funded subscription.
        mockVRF.fundSubscription(1, 1_000 ether);
    }

    function _wallets() internal {
        for (uint256 i; i < COHORT; ++i) {
            cohort[i] = makeAddr(string(abi.encodePacked("cohort", i)));
            _fundWallet(cohort[i]);
        }
        for (uint256 i; i < LATE; ++i) {
            late[i] = makeAddr(string(abi.encodePacked("late", i)));
            _fundWallet(late[i]);
        }
    }

    function _fundWallet(address who) private {
        _giveWalletId(who);
        vm.deal(who, 10_000 ether);
        vm.prank(address(game));
        wwxrp.mintPrize(who, 100_000_000);
    }

    function _fulfilled(uint256 id) internal view returns (bool result) {
        (,, result) = mockVRF.pendingRequests(id);
    }

    function _deliver(uint256 word) internal {
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), word);
    }

    /// @dev Back to a snapshot and to the clock it was taken at.
    function _rewind(uint256 snap, uint256 clock) internal {
        vm.revertToState(snap);
        vm.warp(clock);
    }

    /// @dev The fixed word a request gets when no test chooses one.
    function _wordOf(uint256 request) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(request, "century"))) | 1;
    }

    /// @dev One mining call at the smallest allowance of a fixed ladder that makes progress, so a
    ///      day takes several calls and the busy run can act between them.
    function _step() internal {
        uint256[5] memory ladder = [uint256(2_000_000), 3_500_000, 6_000_000, 10_000_000, 16_700_000];
        for (uint256 r; r < ladder.length; ++r) {
            try game.mineRun{gas: ladder[r]}(0) {
                return;
            } catch {}
        }
        game.mineRun(0);
    }

    /// @dev One turn of the drive: mine when work is due, finish the read consumers when only
    ///      they remain, else move to the next day.
    function _turn() internal {
        if (game.advanceDue() || game.rngLocked()) _step();
        else if (game.boxesPending()) _finishReadConsumers();
        else vm.warp(vm.getBlockTimestamp() + 1 days + 1);
    }

    /// @dev Tickets through the purchase door at the current price.
    function _buyTickets(address who, uint256 qty) internal returns (bool ok) {
        (,,,, uint256 priceWei) = game.purchaseInfo_g1027();
        vm.prank(who);
        try game.purchaseOrderFor{value: priceWei * qty / 400}(0, qty, 0, bytes32(0), MintPaymentKind.DirectEth, false) {
            ok = true;
        } catch {}
    }
}

/// @title CenturyRefillCommitmentFreeze
/// @notice As an x00 transition closes, sDGNRS.recycleCentury mints back a rolled 25 to 75 percent
///         of the holder base burned since the last century. The roll is a tagged hash of the
///         word of the day the transition closes on; the burned base counts a live burn only
///         once its batch closes, and a batch closes inside a request. These tests drive the
///         real requests of the level-100 jackpot phase to the one whose day closes the
///         transition, act in that request's window (sDGNRS burns, wrapped burns, DGNRS
///         transfers, ticket purchases), and compare the whole refill record with the run that
///         took no action.
contract CenturyRefillCommitmentFreezeTest is CenturyRequestFixture {
    bytes32 private constant RECYCLED =
        keccak256("CenturyRecycled(uint24,uint256,uint256,uint256,uint256,uint256,uint256,uint256)");

    uint256[4] private landedByKind;
    /// @dev The request whose word the transition close passes to recycleCentury.
    uint256 private decidingRequest;

    struct Refill {
        bool found;
        uint256 percent;
        uint256 burned;
        uint256 minted;
        bytes32 record;
    }

    function setUp() public {
        _deployProtocol();
        // A burned base to refill from: a pool award to sDGNRS itself burns the tokens.
        vm.prank(address(game));
        sdgnrs.transferFromPool_g106128(sDGNRS.Pool.Whale, address(sdgnrs), 100e12);
        _centuryFixture();
        _wallets();

        // Holders: sDGNRS from the whale pool, wrapped DGNRS from the vault's allocation.
        uint256 share = sdgnrs.poolBalance(sDGNRS.Pool.Whale) / 20;
        uint256 wrapped = dgnrs.balanceOf(ContractAddresses.VAULT) / 20;
        assertGt(share, 0, "fixture: whale pool");
        assertGt(wrapped, 0, "fixture: vault allocation");
        for (uint256 i; i < COHORT; ++i) {
            vm.prank(address(game));
            sdgnrs.transferFromPool_g106128(sDGNRS.Pool.Whale, cohort[i], share);
            vm.prank(ContractAddresses.VAULT);
            dgnrs.transfer(cohort[i], wrapped);
        }
        bytes memory realCode = address(game).code;
        vm.etch(address(game), type(CenturyBackingSeeder).runtimeCode);
        CenturyBackingSeeder(address(game)).creditSdgnrs(5_000 ether);
        vm.etch(address(game), realCode);
        vm.deal(address(game), address(game).balance + 5_000 ether);

        // Dry run: which request's day closes the transition. Every request gets its fixed word,
        // so the same drive reaches the same request again.
        uint256 snap = vm.snapshotState();
        uint256 clock = vm.getBlockTimestamp();
        uint256 last = _drive(type(uint256).max);
        bool closed = sdgnrs.lastRecycledCentury() == 1;
        _rewind(snap, clock);
        assertTrue(closed, "fixture: the century closes on the real path");
        decidingRequest = last;
        _drive(last);
        assertEq(mockVRF.lastRequestId(), last, "the deciding request is outstanding");
        assertFalse(_fulfilled(last), "and not answered");
        assertTrue(game.rngLocked(), "daily lock held");
        assertEq(sdgnrs.lastRecycledCentury(), 0, "century still open");
    }

    // ──────────────────────────────────────────────────────────────────────
    // Tests
    // ──────────────────────────────────────────────────────────────────────

    /// @notice Twin runs from the deciding request, for the request's fixed word and for a second
    ///         word. One delivers the word with no action. The other acts before delivery, after
    ///         delivery and between mining calls. The roll, the burned base, the minted refill
    ///         and its four pool shares are equal, and the roll is the tagged hash of that word.
    function test_InWindowActionsLeaveTheCenturyRefillUnchanged() public {
        uint256 snap = vm.snapshotState();
        uint256 clock = vm.getBlockTimestamp();
        for (uint256 round; round < 2; ++round) {
            uint256 word =
                round == 0 ? _wordOf(decidingRequest) : uint256(keccak256("century-refill-second-word")) | 1;
            _rewind(snap, clock);
            _deliver(word);
            (Refill memory quiet,) = _close(false, 0);
            assertTrue(quiet.found, "the transition closed and refilled");
            assertGt(quiet.minted, 0, "a refill to compare");

            _rewind(snap, clock);
            uint256 acted = _perturb(round + 1);
            _deliver(word);
            acted += _perturb(round + 11);
            (Refill memory busy, uint256 between) = _close(true, round + 1);
            assertGt(landedByKind[0] + landedByKind[1], 0, "vacuous: no burn landed in the window");
            assertGt(acted + between, 0, "vacuous: no in-window action landed");
            assertTrue(busy.found, "closed with the actions");
            assertEq(busy.percent, quiet.percent, "in-window actions moved the refill roll");
            assertEq(busy.burned, quiet.burned, "an in-window burn moved the burned base");
            assertEq(busy.record, quiet.record, "in-window actions moved the refill");
            assertEq(
                quiet.percent, 25 + EntropyLib.hash2(RngTags.CENTURY_REFILL, word) % 51, "the roll is this word's"
            );
        }
    }

    /// @notice Each kind of in-window action lands over a fixed set of seeds, and a burn in the
    ///         window lowers the supply while the holder base stays where the request left it.
    function test_EveryPerturbationKindLandsInTheWindow() public {
        uint256 supply = sdgnrs.totalSupply();
        for (uint256 seed = 1; seed <= 4; ++seed) _perturb(seed);
        assertGt(landedByKind[0], 0, "sDGNRS burns land");
        assertGt(landedByKind[1], 0, "wrapped burns land");
        assertGt(landedByKind[2], 0, "DGNRS transfers land");
        assertGt(landedByKind[3], 0, "ticket purchases land");
        assertLt(sdgnrs.totalSupply(), supply, "in-window burns left the supply");
    }

    // ──────────────────────────────────────────────────────────────────────
    // Helpers
    // ──────────────────────────────────────────────────────────────────────

    /// @dev Drive the level-100 jackpot phase, answering each request with its fixed word, until
    ///      request `stopAt` is outstanding (it is left unanswered) or the century closes.
    ///      Returns the last request answered.
    function _drive(uint256 stopAt) private returns (uint256 answered) {
        for (uint256 i; i < 6000 && sdgnrs.lastRecycledCentury() == 0; ++i) {
            uint256 request = mockVRF.lastRequestId();
            if (request != 0 && !_fulfilled(request)) {
                if (request == stopAt) return answered;
                mockVRF.fulfillRandomWords(request, _wordOf(request));
                answered = request;
            }
            _turn();
        }
    }

    /// @dev From the delivered deciding word to the century close. The busy run acts before each
    ///      of the first eight mining turns. Returns the refill record and the actions landed.
    function _close(bool busy, uint256 seed) private returns (Refill memory r, uint256 acted) {
        vm.recordLogs();
        for (uint256 i; i < 6000 && sdgnrs.lastRecycledCentury() == 0; ++i) {
            uint256 request = mockVRF.lastRequestId();
            if (request != 0 && !_fulfilled(request)) mockVRF.fulfillRandomWords(request, _wordOf(request));
            if (busy && i < 8) acted += _perturb(uint256(keccak256(abi.encode(seed, "between", i))));
            _turn();
        }
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory l = logs[i];
            if (l.emitter != address(sdgnrs) || l.topics.length == 0 || l.topics[0] != RECYCLED) continue;
            assertFalse(r.found, "one refill per century");
            r.found = true;
            (r.percent, r.burned, r.minted,,,,) =
                abi.decode(l.data, (uint256, uint256, uint256, uint256, uint256, uint256, uint256));
            r.record = keccak256(abi.encode(l.topics, l.data));
        }
    }

    /// @dev One seeded action of each kind through real doors. Returns how many landed.
    function _perturb(uint256 seed) private returns (uint256 landed) {
        for (uint256 k; k < 4; ++k) {
            uint256 s = uint256(keccak256(abi.encode(seed, k)));
            address who = cohort[(s >> 8) % COHORT];
            bool ok;
            if (k == 0) {
                // A holder burns sDGNRS: the tokens leave the supply and wait in the open batch.
                uint256 amount = sdgnrs.balanceOf(who) / (4 + (s >> 16) % 8);
                vm.prank(who);
                try sdgnrs.burn(amount) {
                    ok = true;
                } catch {}
            } else if (k == 1) {
                // A holder burns wrapped DGNRS: the backing sDGNRS takes the same path.
                uint256 amount = dgnrs.balanceOf(who) / (4 + (s >> 16) % 8);
                vm.prank(who);
                try sdgnrs.burnWrapped(amount) {
                    ok = true;
                } catch {}
            } else if (k == 2) {
                // Wrapped DGNRS moves to a wallet that held none.
                uint256 amount = dgnrs.balanceOf(who) / 10;
                vm.prank(who);
                try dgnrs.transfer(late[(s >> 16) % LATE], amount) returns (bool) {
                    ok = true;
                } catch {}
            } else {
                ok = _buyTickets(who, 400 * (1 + (s >> 16) % 8));
            }
            if (ok) {
                ++landed;
                ++landedByKind[k];
            }
        }
    }
}
