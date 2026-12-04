// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {IERC20} from "./IERC20.sol";

/// @title IWETH
/// @notice Wrapped ether: the swap adapter turns native ETH into WETH for the pool and back.
interface IWETH is IERC20 {
    /// @notice Wrap the ETH sent.
    function deposit() external payable;

    /// @notice Unwrap `amount` and send the ETH to the caller.
    function withdraw(uint256 amount) external;
}
