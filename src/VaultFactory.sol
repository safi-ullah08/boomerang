// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {IVaultFactory} from "./interfaces/IVaultFactory.sol";
import {Vault} from "./Vault.sol";

/// @title VaultFactory
/// @notice Creates one vault per asset, always from the same `Vault` code. No owner and no admin: anyone can create
/// the vault for any asset that has none yet. Native ETH is asset zero (bETH); WETH, USDC and any other ERC-20 each
/// get their own vault (bWETH, bUSDC, ...). A bad token can only hurt the holders of its own vault.
contract VaultFactory is IVaultFactory {
    /// @notice The price reference every vault uses for the swap minimum.
    address public immutable priceReference;

    /// @inheritdoc IVaultFactory
    mapping(address asset => address vault) public vaultOf;
    /// @inheritdoc IVaultFactory
    mapping(address vault => bool) public isVault;

    /// @dev The adapters every vault approves.
    address[] internal _adapters;

    /// @param priceReference_ The price reference for swap minimums.
    /// @param adapters The adapters approved in every vault. Fixed from here on.
    // ponytail: adapters are fixed for good; a new adapter means a new factory.
    constructor(address priceReference_, address[] memory adapters) {
        priceReference = priceReference_;
        _adapters = adapters;
    }

    /// @inheritdoc IVaultFactory
    function create(address asset) external returns (address vault) {
        if (vaultOf[asset] != address(0)) revert VaultExists();
        vault = address(new Vault(asset, priceReference, _adapters));
        vaultOf[asset] = vault;
        isVault[vault] = true;
        // ponytail: the protected token (#5) is not built yet. Once it is, deploy it here with
        // `new ProtectedToken(asset, vault)` (named "b" + the asset's symbol, bETH for asset zero), bind it with
        // `Vault(vault).setToken(token)`, and emit its address.
        emit VaultCreated(asset, vault, address(0));
    }
}
