// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

/// @title ISwapRouter
/// @notice The Uniswap v3 router call the swap adapter uses.
/// @dev This is the SwapRouter02 form, which has no deadline field. Confirm against the router deployed on the
/// target chain in the swap adapter ticket.
interface ISwapRouter {
    /// @notice Parameters for a single-pool exact-input swap.
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    /// @notice Swap `amountIn` of one token for as much as possible of another through one pool.
    /// @return amountOut The amount received.
    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
}
