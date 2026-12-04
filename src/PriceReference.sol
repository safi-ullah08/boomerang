// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {IPriceReference} from "./interfaces/IPriceReference.sol";
import {IUniswapV3Pool} from "./interfaces/external/IUniswapV3Pool.sol";
import {FullMath} from "./libraries/FullMath.sol";
import {OracleLibrary} from "./libraries/OracleLibrary.sol";
import {TickMath} from "./libraries/TickMath.sol";

/// @title PriceReference
/// @notice Prices ETH against USDC from one Uniswap v3 pool's time-weighted average tick over the last 30 minutes.
/// Never reads `slot0`: the spot price can be pushed within one transaction, the average cannot.
/// @dev The pool's price is a ratio of raw token units, so it already carries both tokens' decimals (18 for WETH, 6
/// for USDC). No decimals are read or scaled here. Native ETH is `address(0)`, as in the vault, and is priced as WETH.
/// ponytail: one pool, one pair (ETH/USDC), fixed at deployment, as the spec allows only these two assets. A pool
/// registry is needed once a third asset can be wrapped.
contract PriceReference is IPriceReference {
    /// @notice The averaging window: about 30 minutes, as the spec decides.
    uint32 public constant WINDOW = 30 minutes;
    /// @notice Slippage is given in hundredths of a percent; this is 100%.
    uint256 internal constant BPS = 10_000;

    /// @notice The ETH/USDC pool read for every price.
    address public immutable pool;
    /// @notice The USDC token, the budget's unit.
    address public immutable usdc;
    /// @notice The WETH token in the pool, standing in for native ETH.
    address public immutable weth;

    /// @param pool_ A Uniswap v3 pool whose two tokens are exactly `usdc_` and `weth_`.
    /// @param usdc_ The USDC token.
    /// @param weth_ The WETH token.
    constructor(address pool_, address usdc_, address weth_) {
        (address token0, address token1) = usdc_ < weth_ ? (usdc_, weth_) : (weth_, usdc_);
        if (IUniswapV3Pool(pool_).token0() != token0 || IUniswapV3Pool(pool_).token1() != token1) revert NoPool();
        pool = pool_;
        usdc = usdc_;
        weth = weth_;
    }

    /// @inheritdoc IPriceReference
    function twap(address pool_, uint32 window_) external view returns (uint256 priceX96) {
        uint160 sqrtPriceX96 = TickMath.getSqrtRatioAtTick(_meanTick(pool_, window_));
        priceX96 = FullMath.mulDiv(sqrtPriceX96, sqrtPriceX96, 1 << 96);
    }

    /// @inheritdoc IPriceReference
    /// @dev Rounds down. The vault supplies `slippageBps` from the owner's setting; the agent supplies nothing here
    /// that can lower the result below the average price less that setting (invariant 17).
    function minimumOut(address assetIn, address assetOut, uint256 amountIn, uint256 slippageBps)
        external
        view
        returns (uint256)
    {
        if (slippageBps > BPS) revert SlippageTooHigh();
        uint256 quote = _quote(assetIn, assetOut, amountIn);
        return FullMath.mulDiv(quote, BPS - slippageBps, BPS);
    }

    /// @inheritdoc IPriceReference
    /// @dev Rounds down. USDC is returned unchanged.
    function valueInUsdc(address asset, uint256 amount) external view returns (uint256) {
        if (asset == usdc) return amount;
        return _quote(asset, usdc, amount);
    }

    /// @inheritdoc IPriceReference
    function window() external pure returns (uint32) {
        return WINDOW;
    }

    /// @dev `amount` of `assetIn` in units of `assetOut`, at the pool's mean tick over `WINDOW`.
    function _quote(address assetIn, address assetOut, uint256 amount) internal view returns (uint256) {
        address tokenIn = assetIn == address(0) ? weth : assetIn;
        address tokenOut = assetOut == address(0) ? weth : assetOut;
        bool pair = (tokenIn == weth && tokenOut == usdc) || (tokenIn == usdc && tokenOut == weth);
        if (!pair) revert NoPool();
        return OracleLibrary.getQuoteAtTick(_meanTick(pool, WINDOW), amount, tokenIn, tokenOut);
    }

    /// @dev The pool's mean tick over the last `window_` seconds, ending now. Reverts if the pool cannot serve the
    /// whole window rather than averaging over less.
    function _meanTick(address pool_, uint32 window_) internal view returns (int24) {
        if (window_ == 0) revert ZeroWindow();
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = window_;
        // secondsAgos[1] = 0: now. A swap earlier in this block moves the current tick, but the cumulative up to
        // now only counts the tick in force at the end of the previous block, so it cannot move this result.
        try IUniswapV3Pool(pool_).observe(secondsAgos) returns (int56[] memory tickCumulatives, uint160[] memory) {
            return OracleLibrary.arithmeticMeanTick(tickCumulatives[0], tickCumulatives[1], window_);
        } catch {
            // A v3 pool reverts with "OLD" when its oldest observation is younger than the window, and "I" when it
            // has none.
            revert NotEnoughHistory();
        }
    }
}
