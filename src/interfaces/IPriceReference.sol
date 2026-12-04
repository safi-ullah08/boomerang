// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

/// @title IPriceReference
/// @notice A price that cannot be moved within one block: the pool's time-weighted average. No outside feed.
interface IPriceReference {
    /// @notice The pool does not have enough history for the window.
    error NotEnoughHistory();
    /// @notice No pool is configured for this pair.
    error NoPool();
    /// @notice A pool is already registered for this pair.
    error PoolExists();
    /// @notice A window of zero seconds would read the spot price.
    error ZeroWindow();
    /// @notice The slippage allowance is above 100%.
    error SlippageTooHigh();

    /// @notice The pool's average price over the last `window` seconds.
    /// @param pool The Uniswap v3 pool.
    /// @param window The averaging window in seconds.
    /// @return priceX96 The price of token0 in token1, as a Q64.96 fixed-point number.
    function twap(address pool, uint32 window) external view returns (uint256 priceX96);

    /// @notice The pool registered for a pair, in either order. Native ETH (`address(0)`) is looked up as WETH.
    /// @return The pool, or zero if the pair has none.
    function poolFor(address a, address b) external view returns (address);

    /// @notice The least a swap must return. Reverts with `NoPool` unless the pair has a registered pool.
    /// @param assetIn The asset sold.
    /// @param assetOut The asset bought.
    /// @param amountIn The amount sold.
    /// @param slippageBps The owner's slippage allowance in hundredths of a percent.
    /// @return The minimum amount of `assetOut`.
    function minimumOut(address assetIn, address assetOut, uint256 amountIn, uint256 slippageBps)
        external
        view
        returns (uint256);

    /// @notice The value of an amount of an asset in USDC, for the budget. Needs a direct pool with USDC.
    function valueInUsdc(address asset, uint256 amount) external view returns (uint256);

    /// @notice The averaging window in seconds.
    function window() external view returns (uint32);
}
