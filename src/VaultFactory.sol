// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {IVaultFactory} from "./interfaces/IVaultFactory.sol";
import {Vault} from "./Vault.sol";

/// @title VaultFactory
/// @notice Creates one vault per asset, always from the same `Vault` code. No owner and no admin. For this build
/// only WETH and USDC can have a vault, and both are created when the factory is deployed.
contract VaultFactory is IVaultFactory {
    /// @notice WETH, which stands for ETH. The ETH vault holds WETH, not native ETH (#22).
    address public immutable weth;
    /// @notice USDC.
    address public immutable usdc;
    /// @notice The deposit cap given to the WETH vault.
    uint256 public immutable wethCap;
    /// @notice The deposit cap given to the USDC vault.
    uint256 public immutable usdcCap;
    /// @notice The price reference every vault uses for the swap minimum.
    address public immutable priceReference;

    /// @inheritdoc IVaultFactory
    mapping(address asset => address vault) public vaultOf;
    /// @inheritdoc IVaultFactory
    mapping(address vault => bool) public isVault;

    /// @dev The adapters every vault approves. Read only while the vaults are created.
    address[] internal _adapters;

    /// @param weth_ The WETH token.
    /// @param usdc_ The USDC token.
    /// @param wethCap_ The WETH vault's deposit cap.
    /// @param usdcCap_ The USDC vault's deposit cap.
    /// @param priceReference_ The price reference for swap minimums.
    /// @param adapters The adapters approved in every vault. Fixed from here on.
    // ponytail: caps and adapters are fixed for good. Raising a cap means deploying a new factory; add a
    // timelocked raise only if the cap actually starts binding.
    constructor(
        address weth_,
        address usdc_,
        uint256 wethCap_,
        uint256 usdcCap_,
        address priceReference_,
        address[] memory adapters
    ) {
        weth = weth_;
        usdc = usdc_;
        wethCap = wethCap_;
        usdcCap = usdcCap_;
        priceReference = priceReference_;
        _adapters = adapters;
        create(weth_);
        create(usdc_);
    }

    /// @inheritdoc IVaultFactory
    /// @dev Both allowed assets get their vault in the constructor, so every later call reverts.
    function create(address asset) public returns (address vault) {
        if (vaultOf[asset] != address(0)) revert VaultExists();
        uint256 cap;
        if (asset == weth && asset != address(0)) cap = wethCap;
        else if (asset == usdc && asset != address(0)) cap = usdcCap;
        else revert AssetNotAllowed();

        vault = address(new Vault(asset, cap, priceReference, _adapters));
        vaultOf[asset] = vault;
        isVault[vault] = true;
        // ponytail: the protected token (#5) is not built yet. Once it is, deploy it here with
        // `new ProtectedToken(asset, vault)`, bind it with `Vault(vault).setToken(token)`, and emit its address.
        emit VaultCreated(asset, vault, address(0));
    }
}
