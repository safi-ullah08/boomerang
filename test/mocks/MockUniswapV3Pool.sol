// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

/// @notice A Uniswap v3 pool reduced to its price oracle, with the same timing rule: a tick change writes an
/// observation at this block's timestamp whose cumulative was built from the earlier tick, so `observe` at the current
/// timestamp never sees a tick set in the current block.
/// @dev Observations are appended and searched linearly. Fine for tests, not for anything else.
contract MockUniswapV3Pool {
    /// @dev `tick` is the tick in force from `timestamp` until the next observation.
    struct Observation {
        uint32 timestamp;
        int56 tickCumulative;
        int24 tick;
    }

    address public immutable token0;
    address public immutable token1;
    uint24 public constant fee = 500;

    Observation[] internal _observations;

    constructor(address tokenA, address tokenB, int24 tick) {
        (token0, token1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        _observations.push(Observation(uint32(block.timestamp), 0, tick));
    }

    /// @notice Move the spot price, as a swap would.
    function setTick(int24 tick) external {
        Observation storage last = _observations[_observations.length - 1];
        // Same-block check, as in the real pool; not a time-based decision a validator could game.
        // forge-lint: disable-next-line(block-timestamp)
        if (last.timestamp == block.timestamp) {
            last.tick = tick;
        } else {
            _observations.push(Observation(uint32(block.timestamp), _cumulativeAt(uint32(block.timestamp)), tick));
        }
    }

    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s)
    {
        tickCumulatives = new int56[](secondsAgos.length);
        secondsPerLiquidityCumulativeX128s = new uint160[](secondsAgos.length);
        for (uint256 i; i < secondsAgos.length; ++i) {
            tickCumulatives[i] = _cumulativeAt(uint32(block.timestamp) - secondsAgos[i]);
        }
    }

    function _cumulativeAt(uint32 target) internal view returns (int56) {
        for (uint256 i = _observations.length; i > 0; --i) {
            Observation memory o = _observations[i - 1];
            if (o.timestamp <= target) return o.tickCumulative + int56(o.tick) * int56(uint56(target - o.timestamp));
        }
        revert("OLD");
    }
}
