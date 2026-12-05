// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {IVaultFactory} from "./interfaces/IVaultFactory.sol";
import {Vault} from "./Vault.sol";
import {ProtectedToken} from "./ProtectedToken.sol";

/// @title VaultFactory
/// @notice Creates one vault and its protected token per asset, always from the same code. No owner and no admin: anyone can create
/// the vault for any asset that has none yet. Native ETH is asset zero (bETH); WETH, USDC and any other ERC-20 each
/// get their own vault (bWETH, bUSDC, ...). A bad token can only hurt the holders of its own vault.
contract VaultFactory is IVaultFactory {
    /// @notice The price reference every vault uses for the swap minimum.
    address public immutable priceReference;
    /// @notice The key registry every protected token reads.
    address public immutable registry;
    /// @notice Where every protected token looks up its policy: the UpgradeTimelock, or a policy that is never upgraded.
    address public immutable policy;

    /// @inheritdoc IVaultFactory
    mapping(address asset => address vault) public vaultOf;
    /// @inheritdoc IVaultFactory
    mapping(address vault => bool) public isVault;

    /// @inheritdoc IVaultFactory
    address[] public adapters;

    /// @param priceReference_ The price reference for swap minimums.
    /// @param adapters_ The adapters approved in every vault. Fixed from here on.
    /// @param registry_ The key registry for every protected token.
    /// @param policy_ The UpgradeTimelock, or a policy that is never upgraded.
    // ponytail: adapters are fixed for good; a new adapter means a new factory.
    constructor(address priceReference_, address[] memory adapters_, address registry_, address policy_) {
        priceReference = priceReference_;
        adapters = adapters_;
        registry = registry_;
        policy = policy_;
    }

    /// @inheritdoc IVaultFactory
    function create(address asset) external returns (address vault) {
        if (vaultOf[asset] != address(0)) revert VaultExists();
        Vault v = new Vault(asset, priceReference, adapters);
        vault = address(v);
        vaultOf[asset] = vault;
        isVault[vault] = true;
        address token = address(new ProtectedToken(asset, vault, registry, policy));
        v.setToken(token);
        emit VaultCreated(asset, vault, token);
    }
}
