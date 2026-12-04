// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

/// @title IVaultFactory
/// @notice Creates one vault per asset, all with the same fixed code.
interface IVaultFactory {
    /// @notice A vault and its protected token were created for an asset.
    event VaultCreated(address indexed asset, address indexed vault, address indexed token);

    /// @notice A vault already exists for this asset.
    error VaultExists();
    /// @notice This asset cannot be wrapped in this build.
    error AssetNotAllowed();

    /// @notice Create the vault and protected token for an asset. One per asset.
    /// @param asset The asset. Zero for native ETH.
    /// @return vault The new vault.
    function create(address asset) external returns (address vault);

    /// @notice The vault for an asset, or zero.
    function vaultOf(address asset) external view returns (address);

    /// @notice True if `vault` was created by this factory.
    function isVault(address vault) external view returns (bool);
}
