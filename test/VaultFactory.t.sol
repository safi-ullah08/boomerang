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
    VaultFactory factory;

    function setUp() public {
        address[] memory adapters = new address[](1);
        adapters[0] = adapter;
        factory = new VaultFactory(weth, usdc, 100e18, 1_000_000e6, priceRef, adapters);
    }

    function test_CreatesBothVaultsAtDeployment() public view {
        Vault ethVault = Vault(factory.vaultOf(weth));
        Vault usdcVault = Vault(factory.vaultOf(usdc));
        assertTrue(factory.isVault(address(ethVault)));
        assertTrue(factory.isVault(address(usdcVault)));
        assertEq(ethVault.asset(), weth);
        assertEq(usdcVault.asset(), usdc);
        assertEq(ethVault.depositCap(), 100e18);
        assertEq(usdcVault.depositCap(), 1_000_000e6);
        assertEq(ethVault.factory(), address(factory));
        assertEq(address(ethVault.priceReference()), priceRef);
        assertTrue(ethVault.isAdapter(adapter));
        assertTrue(usdcVault.isAdapter(adapter));
    }

    function test_EmitsVaultCreated() public {
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectEmit();
        emit IVaultFactory.VaultCreated(weth, vm.computeCreateAddress(predicted, 1), address(0));
        vm.expectEmit();
        emit IVaultFactory.VaultCreated(usdc, vm.computeCreateAddress(predicted, 2), address(0));
        new VaultFactory(weth, usdc, 1, 1, priceRef, new address[](0));
    }

    /// @dev Each vault is exactly the `Vault` code built with the factory's own settings.
    function test_VaultsAreTheFixedVaultCode() public {
        address[] memory adapters = new address[](1);
        adapters[0] = adapter;
        vm.prank(address(factory));
        Vault ethRef = new Vault(weth, 100e18, priceRef, adapters);
        vm.prank(address(factory));
        Vault usdcRef = new Vault(usdc, 1_000_000e6, priceRef, adapters);
        assertEq(factory.vaultOf(weth).codehash, address(ethRef).codehash);
        assertEq(factory.vaultOf(usdc).codehash, address(usdcRef).codehash);
    }

    function test_Create_RevertsForSecondVault() public {
        vm.expectRevert(IVaultFactory.VaultExists.selector);
        factory.create(weth);
        vm.expectRevert(IVaultFactory.VaultExists.selector);
        factory.create(usdc);
    }

    function testFuzz_Create_RevertsForAnyOtherAsset(address asset) public {
        vm.assume(asset != weth && asset != usdc);
        vm.expectRevert(IVaultFactory.AssetNotAllowed.selector);
        factory.create(asset);
        assertEq(factory.vaultOf(asset), address(0));
    }

    function test_Constructor_RevertsForZeroAsset() public {
        vm.expectRevert(IVaultFactory.AssetNotAllowed.selector);
        new VaultFactory(address(0), usdc, 1, 1, priceRef, new address[](0));
    }

    function testFuzz_IsVault_FalseForOthers(address other) public view {
        vm.assume(other != factory.vaultOf(weth) && other != factory.vaultOf(usdc));
        assertFalse(factory.isVault(other));
    }
}
