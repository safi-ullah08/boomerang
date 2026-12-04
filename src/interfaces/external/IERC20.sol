// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

/// @title IERC20
/// @notice The parts of ERC-20 the vault and adapter use on the underlying asset.
interface IERC20 {
    /// @notice The balance of `account`.
    function balanceOf(address account) external view returns (uint256);

    /// @notice Move `amount` to `to`.
    function transfer(address to, uint256 amount) external returns (bool);

    /// @notice Move `amount` from `from` to `to` using an allowance.
    function transferFrom(address from, address to, uint256 amount) external returns (bool);

    /// @notice Let `spender` move up to `amount`.
    function approve(address spender, uint256 amount) external returns (bool);

    /// @notice The token's decimals.
    function decimals() external view returns (uint8);
}
