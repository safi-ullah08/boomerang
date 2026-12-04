// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {Vault} from "../src/Vault.sol";
import {VaultFactory} from "../src/VaultFactory.sol";
import {IVaultFactory} from "../src/interfaces/IVaultFactory.sol";

contract VaultFactoryTest is Test {
    address weth = makeAddr("weth");
    address usdc = makeAddr("usdc");
    address priceRef = makeAddr("priceRef");
    address adapter = makeAddr("adapter");
    address registry = makeAddr("registry");
    address policy = makeAddr("policy");
    VaultFactory factory;

    function setUp() public {
        address[] memory adapters = new address[](1);
        adapters[0] = adapter;
        factory = new VaultFactory(priceRef, adapters, registry, policy);
    }

    function test_StartsWithNoVaults() public view {
        assertEq(factory.vaultOf(address(0)), address(0));
        assertEq(factory.vaultOf(weth), address(0));
        assertEq(factory.priceReference(), priceRef);
    }

    /// @dev Anyone can create the vault for any asset: native ETH (zero), WETH, USDC or anything else.
    function testFuzz_Create_AnyoneAnyAsset(address caller, address asset) public {
        vm.prank(caller);
        Vault vault = Vault(payable(factory.create(asset)));
        assertEq(factory.vaultOf(asset), address(vault));
        assertTrue(factory.isVault(address(vault)));
        assertEq(vault.asset(), asset);
        assertEq(vault.factory(), address(factory));
        assertEq(address(vault.priceReference()), priceRef);
        assertTrue(vault.isAdapter(adapter));
    }

    function test_Create_EthWethAndUsdcAreSeparateVaults() public {
        address eth = factory.create(address(0));
        address wethVault = factory.create(weth);
        address usdcVault = factory.create(usdc);
        assertTrue(eth != wethVault && wethVault != usdcVault && eth != usdcVault);
        assertEq(factory.vaultOf(address(0)), eth);
    }

    function test_Create_EmitsVaultCreated() public {
        vm.expectEmit();
        emit IVaultFactory.VaultCreated(
            weth, vm.computeCreateAddress(address(factory), 1), vm.computeCreateAddress(address(factory), 2)
        );
        factory.create(weth);
    }

    function testFuzz_Create_RevertsForSecondVault(address asset) public {
        factory.create(asset);
        vm.expectRevert(IVaultFactory.VaultExists.selector);
        factory.create(asset);
    }

    /// @dev Each vault is exactly the `Vault` code built with the factory's own settings.
    function test_VaultsAreTheFixedVaultCode() public {
        address[] memory adapters = new address[](1);
        adapters[0] = adapter;
        vm.prank(address(factory));
        Vault ref = new Vault(weth, priceRef, adapters);
        assertEq(factory.create(weth).codehash, address(ref).codehash);
    }

    function testFuzz_IsVault_FalseForOthers(address other) public {
        address vault = factory.create(weth);
        vm.assume(other != vault);
        assertFalse(factory.isVault(other));
    }
}
