// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {SwapAdapter} from "./SwapAdapter.sol";

/// @notice SaucerSwap V2's router: the original Uniswap v3 `SwapRouter`, whose exact-input call takes a deadline.
interface ISaucerSwapRouter {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
}

/// @title SaucerSwapAdapter
/// @notice The swap adapter on Hedera: the same checks, swapping through SaucerSwap V2, a Uniswap v3 fork whose pools
/// the price reference reads the same way. WHBAR stands in for native HBAR.
contract SaucerSwapAdapter is SwapAdapter {
    constructor(address router_, address whbar_, address priceReference_, address factory_)
        SwapAdapter(router_, whbar_, priceReference_, factory_)
    {}

    function _swap(address tokenIn, address tokenOut, uint24 fee, address recipient, uint256 amountIn)
        internal
        override
        returns (uint256)
    {
        ISaucerSwapRouter saucer = ISaucerSwapRouter(address(router));
        ISaucerSwapRouter.ExactInputSingleParams memory p = ISaucerSwapRouter.ExactInputSingleParams({
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            fee: fee,
            recipient: recipient,
            deadline: block.timestamp, // the swap runs in this transaction or not at all
            amountIn: amountIn,
            amountOutMinimum: 0, // the vault enforces the minimum, not the router
            sqrtPriceLimitX96: 0
        });
        return saucer.exactInputSingle(p);
    }
}
