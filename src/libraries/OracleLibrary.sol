// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.39;

// Ported from Uniswap v3-periphery, branch `0.8` (commit b325bb0905d922ae61fcc7df85ee802e8df5e96c),
// contracts/libraries/OracleLibrary.sol. Original license: GPL-2.0-or-later, kept here.
// Changes: pragma pinned to 0.8.39; only the two pieces needed are kept. `consult` is cut down to
// `arithmeticMeanTick`, which takes the two cumulatives instead of calling the pool (so the caller can turn a failed
// `observe` into its own error), drops the harmonic mean liquidity, and refuses a mean tick outside the valid range
// instead of truncating it to int24. `getQuoteAtTick` takes a uint256 amount instead of uint128; FullMath reverts if
// the result does not fit.

import {FullMath} from "./FullMath.sol";
import {TickMath} from "./TickMath.sol";

/// @title Oracle library
/// @notice Turns Uniswap v3 tick cumulatives into a mean tick, and a tick into a quote.
library OracleLibrary {
    /// @notice The time-weighted arithmetic mean tick between two observations, rounded toward negative infinity.
    /// @param tickCumulativeStart The tick cumulative `secondsAgo` seconds ago.
    /// @param tickCumulativeEnd The tick cumulative now.
    /// @param secondsAgo The seconds between the two observations. Must not be zero.
    /// @return meanTick The mean tick over the window.
    function arithmeticMeanTick(int56 tickCumulativeStart, int56 tickCumulativeEnd, uint32 secondsAgo)
        internal
        pure
        returns (int24 meanTick)
    {
        int56 delta = tickCumulativeEnd - tickCumulativeStart;
        int56 period = int56(uint56(secondsAgo));
        int56 mean = delta / period;
        // Always round to negative infinity
        if (delta < 0 && (delta % period != 0)) mean--;
        if (mean < TickMath.MIN_TICK || mean > TickMath.MAX_TICK) revert TickMath.T();
        // forge-lint: disable-next-line(unsafe-typecast)
        meanTick = int24(mean); // in range, checked on the line above
    }

    /// @notice Given a tick and a token amount, calculates the amount of token received in exchange
    /// @param tick Tick value used to calculate the quote
    /// @param baseAmount Amount of token to be converted
    /// @param baseToken Address of an ERC20 token contract used as the baseAmount denomination
    /// @param quoteToken Address of an ERC20 token contract used as the quoteAmount denomination
    /// @return quoteAmount Amount of quoteToken received for baseAmount of baseToken
    function getQuoteAtTick(int24 tick, uint256 baseAmount, address baseToken, address quoteToken)
        internal
        pure
        returns (uint256 quoteAmount)
    {
        uint160 sqrtRatioX96 = TickMath.getSqrtRatioAtTick(tick);

        // Calculate quoteAmount with better precision if it doesn't overflow when multiplied by itself
        if (sqrtRatioX96 <= type(uint128).max) {
            uint256 ratioX192 = uint256(sqrtRatioX96) * sqrtRatioX96;
            quoteAmount = baseToken < quoteToken
                ? FullMath.mulDiv(ratioX192, baseAmount, 1 << 192)
                : FullMath.mulDiv(1 << 192, baseAmount, ratioX192);
        } else {
            uint256 ratioX128 = FullMath.mulDiv(sqrtRatioX96, sqrtRatioX96, 1 << 64);
            quoteAmount = baseToken < quoteToken
                ? FullMath.mulDiv(ratioX128, baseAmount, 1 << 128)
                : FullMath.mulDiv(1 << 128, baseAmount, ratioX128);
        }
    }
}
