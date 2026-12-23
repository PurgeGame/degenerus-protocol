// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {OwnerTargetCall} from "../helpers/OwnerTargetCall.sol";

import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";

/// @dev Minimal ERC721 standing in for "some random shit sent to the vault" — an outside NFT
///      with no protocol relationship, which is exactly the case sweepNft exists to rescue.
contract StrayNft {
    mapping(uint256 => address) public ownerOf;

    function mint(address to, uint256 tokenId) external {
        ownerOf[tokenId] = to;
    }

    function transferFrom(address from, address to, uint256 tokenId) external {
        require(ownerOf[tokenId] == from, "not owner");
        ownerOf[tokenId] = to;
    }
}

/// @dev Minimal ERC20 standing in for a foreign token sent to the vault.
contract StrayToken {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @dev Foreign ERC20 whose transfer returns no value, like mainnet USDT and BNB.
contract StrayNoReturnToken {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
    }
}

/// @dev Foreign ERC20 whose transfer refuses, either by returning false or by reverting.
contract StrayRefusingToken {
    bool private immutable reverts;
    mapping(address => uint256) public balanceOf;

    constructor(bool reverts_) {
        reverts = reverts_;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address, uint256) external view returns (bool) {
        require(!reverts, "refused");
        return false;
    }
}

/// @title VaultSweep — foreign-asset rescue out of DegenerusVault.
/// @notice The vault can receive assets it has no other handling for: any ERC20 or NFT an
///         outside party sends it. Both would be stranded without a sweep. What must NOT be sweepable is anything backing holder
///         accounting — for ERC20 that is stETH, and nothing else.
contract VaultSweepTest is DeployProtocol {
    event TokenSwept(address indexed token, address indexed to, uint256 amount);
    event NftSwept(address indexed token, address indexed to, uint256 tokenId);

    /// @dev The vault owner is the pinned owner executor (ContractAddresses.OWNER_GOVERNANCE), which
    ///      OwnerTargetCall impersonates. vm.mockCall cannot help here: the modifier compares
    ///      msg.sender with the pinned address, not the external getter.
    address private vaultOwner;
    address private outsider;
    StrayNft private nft;
    StrayToken private token;

    uint256 private constant PARKED = 500 ether;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);

        vaultOwner = ContractAddresses.CREATOR;
        outsider = makeAddr("sweep_outsider");
        require(vault.isVaultOwner(ContractAddresses.OWNER_GOVERNANCE), "harness: governance is not the vault owner");

        token = new StrayToken();
        token.mint(address(vault), PARKED);

        nft = new StrayNft();
        nft.mint(address(vault), 7);
    }

    // ──────────────────────────────────────────────────────────────────────
    // sweepToken
    // ──────────────────────────────────────────────────────────────────────

    function test_sweepToken_rejectsNonVaultOwner() public {
        vm.prank(outsider);
        vm.expectRevert(bytes4(keccak256("NotVaultOwner()")));
        vault.sweepToken(address(token), outsider, 0);
    }

    function test_sweepToken_rejectsZeroRecipient() public {
        vm.prank(vaultOwner);
        vm.expectRevert(bytes4(keccak256("ZeroAddress()")));
        OwnerTargetCall.call(address(vault), abi.encodeCall(vault.sweepToken, (address(token), address(0), 0)), 0);
    }

    /// @notice stETH sits here as a real balance backing DGVE and can never be swept.
    function test_sweepToken_rejectsProtectedSteth() public {
        vm.prank(vaultOwner);
        vm.expectRevert(bytes4(keccak256("ProtectedToken()")));
        OwnerTargetCall.call(address(vault), abi.encodeCall(vault.sweepToken, (ContractAddresses.STETH_TOKEN, vaultOwner, 0)), 0);
    }

    /// @notice FLIP is deliberately NOT protected: FLIP redirects VAULT-destined transfers and
    ///         mints into vaultMintAllowance, so the vault never holds a FLIP balance. It fails
    ///         on having nothing to send, not on being excluded — pinning why the guard was
    ///         dropped rather than kept as dead code.
    function test_sweepToken_flipIsUnprotectedButUnholdable() public {
        assertEq(coin.balanceOf(address(vault)), 0, "vault holds a FLIP balance");

        vm.prank(vaultOwner);
        vm.expectRevert(bytes4(keccak256("Insufficient()")));
        OwnerTargetCall.call(address(vault), abi.encodeCall(vault.sweepToken, (ContractAddresses.COIN, vaultOwner, 0)), 0);
    }

    /// @notice A FLIP transfer aimed at the vault lands in allowance, never in balanceOf.
    function test_flipTransferToVaultBecomesAllowance() public {
        uint256 allowanceBefore = coin.vaultMintAllowance();

        vm.prank(address(game));
        coin.mintForGame_g152734(address(vault), 1_000 ether);

        assertEq(coin.balanceOf(address(vault)), 0, "FLIP landed as a vault balance");
        assertEq(
            coin.vaultMintAllowance() - allowanceBefore,
            1_000 ether,
            "FLIP did not land in vaultMintAllowance"
        );
    }

    function test_sweepToken_zeroAmountSweepsFullBalance() public {
        vm.expectEmit(true, true, false, true, address(vault));
        emit TokenSwept(address(token), vaultOwner, PARKED);

        vm.prank(vaultOwner);
        OwnerTargetCall.call(address(vault), abi.encodeCall(vault.sweepToken, (address(token), vaultOwner, 0)), 0);

        assertEq(token.balanceOf(address(vault)), 0, "token left in the vault");
        assertEq(token.balanceOf(vaultOwner), PARKED, "token did not reach the recipient");
    }

    function test_sweepToken_partialAmount() public {
        vm.prank(vaultOwner);
        OwnerTargetCall.call(address(vault), abi.encodeCall(vault.sweepToken, (address(token), vaultOwner, 200 ether)), 0);

        assertEq(token.balanceOf(address(vault)), PARKED - 200 ether, "wrong remainder");
        assertEq(token.balanceOf(vaultOwner), 200 ether, "wrong amount sent");
    }

    function test_sweepToken_revertsOverBalance() public {
        vm.prank(vaultOwner);
        vm.expectRevert(bytes4(keccak256("Insufficient()")));
        OwnerTargetCall.call(address(vault), abi.encodeCall(vault.sweepToken, (address(token), vaultOwner, PARKED + 1)), 0);
    }

    /// @notice A token whose transfer returns nothing (USDT, BNB) can be swept, in full and in part.
    function test_sweepToken_noReturnValueToken() public {
        StrayNoReturnToken usdt = new StrayNoReturnToken();
        usdt.mint(address(vault), PARKED);

        vm.expectEmit(true, true, false, true, address(vault));
        emit TokenSwept(address(usdt), vaultOwner, 200 ether);
        vm.prank(vaultOwner);
        OwnerTargetCall.call(address(vault), abi.encodeCall(vault.sweepToken, (address(usdt), vaultOwner, 200 ether)), 0);
        assertEq(usdt.balanceOf(vaultOwner), 200 ether, "partial sweep did not arrive");

        vm.prank(vaultOwner);
        OwnerTargetCall.call(address(vault), abi.encodeCall(vault.sweepToken, (address(usdt), vaultOwner, 0)), 0);
        assertEq(usdt.balanceOf(address(vault)), 0, "token left in the vault");
        assertEq(usdt.balanceOf(vaultOwner), PARKED, "token did not reach the recipient");
    }

    /// @notice A refused transfer never reports a sweep, whether the token returns false or reverts.
    function test_sweepToken_refusedTransferReverts() public {
        for (uint256 i; i < 2; ++i) {
            StrayRefusingToken refusing = new StrayRefusingToken(i == 1);
            refusing.mint(address(vault), PARKED);

            vm.prank(vaultOwner);
            vm.expectRevert(bytes4(keccak256("TransferFailed()")));
            OwnerTargetCall.call(address(vault), abi.encodeCall(vault.sweepToken, (address(refusing), vaultOwner, 0)), 0);
            assertEq(refusing.balanceOf(address(vault)), PARKED, "balance moved");
        }
    }

    // ──────────────────────────────────────────────────────────────────────
    // sweepNft
    // ──────────────────────────────────────────────────────────────────────

    function test_sweepNft_rejectsNonVaultOwner() public {
        vm.prank(outsider);
        vm.expectRevert(bytes4(keccak256("NotVaultOwner()")));
        vault.sweepNft(address(nft), outsider, 7);
    }

    function test_sweepNft_rejectsZeroRecipient() public {
        vm.prank(vaultOwner);
        vm.expectRevert(bytes4(keccak256("ZeroAddress()")));
        OwnerTargetCall.call(address(vault), abi.encodeCall(vault.sweepNft, (address(nft), address(0), 7)), 0);
    }

    /// @notice The case this exists for: an unrelated NFT sent to the vault gets out.
    function test_sweepNft_rescuesStrayNft() public {
        assertEq(nft.ownerOf(7), address(vault), "fixture did not park the NFT");

        vm.expectEmit(true, true, false, true, address(vault));
        emit NftSwept(address(nft), vaultOwner, 7);

        vm.prank(vaultOwner);
        OwnerTargetCall.call(address(vault), abi.encodeCall(vault.sweepNft, (address(nft), vaultOwner, 7)), 0);

        assertEq(nft.ownerOf(7), vaultOwner, "stray NFT not rescued");
    }

    /// @notice Deity passes are soulbound, so the sweep cannot move them and needs no
    ///         exclusion for them — the token reverts on its own.
    function test_sweepNft_soulboundSelfExcludes() public {
        vm.prank(vaultOwner);
        vm.expectRevert(bytes4(keccak256("Soulbound()")));
        OwnerTargetCall.call(address(vault), abi.encodeCall(vault.sweepNft, (address(deityPass), vaultOwner, 1)), 0);
    }
}
