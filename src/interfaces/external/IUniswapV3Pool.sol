// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

/// @title IUniswapV3Pool
/// @notice The parts of a Uniswap v3 pool the price reference reads.
interface IUniswapV3Pool {
    /// @notice Cumulative tick and liquidity values at each of `secondsAgos`.
    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s);

    /// @notice The pool's first token.
    function token0() external view returns (address);

    /// @notice The pool's second token.
    function token1() external view returns (address);

    /// @notice The pool's fee in hundredths of a basis point.
    function fee() external view returns (uint24);
}
