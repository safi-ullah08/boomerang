// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

/// @title IAdapter
/// @notice Takes an asset from a vault, does one thing with it outside the protocol, and delivers the result
/// to a vault. It holds nothing after the transaction and never sends anything to a wallet.
interface IAdapter {
    /// @notice The route for this pair is not configured.
    error PairNotSupported();
    /// @notice The caller is not a vault from the factory.
    error NotVault();

    /// @notice Trade `amountIn` of `assetIn` for `assetOut` and deliver all proceeds to `to`.
    /// @dev The calling vault enforces the minimum. The adapter is not trusted to.
    /// @param assetIn The asset received from the calling vault.
    /// @param amountIn The amount received.
    /// @param assetOut The asset to deliver.
    /// @param to The vault to deliver to.
    /// @return amountOut The amount delivered, as the adapter reports it.
    function execute(address assetIn, uint256 amountIn, address assetOut, address to)
        external
        payable
        returns (uint256 amountOut);
}
