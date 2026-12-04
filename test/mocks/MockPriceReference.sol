// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {IPriceReference} from "../../src/interfaces/IPriceReference.sol";

/// @notice Values an asset in USDC at a fixed rate the test sets. An asset with no rate has no pool.
contract MockPriceReference {
    /// @dev USDC units per 1e18 units of the asset.
    mapping(address asset => uint256) public rate;

    function setRate(address asset, uint256 usdcPer1e18) external {
        rate[asset] = usdcPer1e18;
    }

    function valueInUsdc(address asset, uint256 amount) external view returns (uint256) {
        if (rate[asset] == 0) revert IPriceReference.NoPool();
        return amount * rate[asset] / 1e18;
    }
}
