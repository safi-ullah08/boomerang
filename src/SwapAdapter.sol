// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {IAdapter} from "./interfaces/IAdapter.sol";
import {IVaultFactory} from "./interfaces/IVaultFactory.sol";
import {IPriceReference} from "./interfaces/IPriceReference.sol";
import {IUniswapV3Pool} from "./interfaces/external/IUniswapV3Pool.sol";
import {ISwapRouter} from "./interfaces/external/ISwapRouter.sol";
import {IWETH} from "./interfaces/external/IWETH.sol";

/// @title SwapAdapter
/// @notice Trades one vault's asset for another's on the Uniswap v3 pool registered for the pair in the price
/// reference, the same pool the swap minimum is read from, and delivers everything to the receiving vault. Native ETH
/// is wrapped to WETH on the way in and unwrapped on the way out.
/// @dev Not trusted: the calling vault checks the minimum against what the receiving vault measured. It asks the
/// router for no minimum of its own. It only ever delivers to a factory vault, and holds nothing after a call.
contract SwapAdapter is IAdapter {
    /// @notice The input was not all used, so some would be left here.
    error InputLeft();
    /// @notice An approval or the ETH delivery failed.
    error TransferFailed();

    /// @notice The Uniswap v3 router (SwapRouter02).
    ISwapRouter public immutable router;
    /// @notice WETH, standing in for native ETH in the pool.
    IWETH public immutable weth;
    /// @notice Where the pool for each pair is registered.
    IPriceReference public immutable priceReference;
    /// @notice The factory whose vaults may call and receive.
    IVaultFactory public immutable factory;

    constructor(address router_, address weth_, address priceReference_, address factory_) {
        router = ISwapRouter(router_);
        weth = IWETH(weth_);
        priceReference = IPriceReference(priceReference_);
        factory = IVaultFactory(factory_);
    }

    /// @notice Takes ETH from the ETH vault and from WETH's `withdraw`.
    receive() external payable {}

    /// @inheritdoc IAdapter
    /// @dev The calling vault sent `amountIn` just before this call.
    function execute(address assetIn, uint256 amountIn, address assetOut, address to)
        external
        payable
        returns (uint256 amountOut)
    {
        if (!factory.isVault(msg.sender) || !factory.isVault(to)) revert NotVault();
        address pool = priceReference.poolFor(assetIn, assetOut);
        if (pool == address(0)) revert PairNotSupported();

        address tokenIn = assetIn;
        if (assetIn == address(0)) {
            tokenIn = address(weth);
            weth.deposit{value: amountIn}();
        }
        // Native ETH out comes here as WETH first, to be unwrapped below.
        bool ethOut = assetOut == address(0);
        address tokenOut = ethOut ? address(weth) : assetOut;

        // ponytail: assumes approve returns true, as WETH and USDC do; USDT-style tokens need a safe-approve.
        if (!IWETH(tokenIn).approve(address(router), amountIn)) revert TransferFailed();
        amountOut = _swap(tokenIn, tokenOut, IUniswapV3Pool(pool).fee(), ethOut ? address(this) : to, amountIn);
        if (IWETH(tokenIn).balanceOf(address(this)) != 0) revert InputLeft();

        if (ethOut) {
            weth.withdraw(amountOut);
            (bool ok,) = to.call{value: amountOut}("");
            if (!ok) revert TransferFailed();
        }
    }

    /// @dev One exact-input swap through the router, for no minimum: the vault enforces it, not the router.
    function _swap(address tokenIn, address tokenOut, uint24 fee, address recipient, uint256 amountIn)
        internal
        virtual
        returns (uint256)
    {
        return router.exactInputSingle(
            ISwapRouter.ExactInputSingleParams({
                tokenIn: tokenIn,
                tokenOut: tokenOut,
                fee: fee,
                recipient: recipient,
                amountIn: amountIn,
                amountOutMinimum: 0,
                sqrtPriceLimitX96: 0
            })
        );
    }
}
