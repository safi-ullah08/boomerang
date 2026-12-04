// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

/// @title IVault
/// @notice Holds one real asset 1:1 against its protected token. Never upgrades. The only place protected
/// tokens are minted and burned.
interface IVault {
    /// @notice The asset arrived and the same amount of protected token was minted.
    event Minted(address indexed owner, uint256 amount);
    /// @notice Protected token was burned and the same amount of the asset was released.
    event Burned(address indexed owner, uint256 amount);
    /// @notice The asset left this vault through an adapter for a swap.
    event SwappedOut(address indexed owner, address indexed adapter, address indexed toVault, uint256 amountIn);
    /// @notice Swap proceeds arrived and were credited to the owner.
    event Received(address indexed owner, uint256 amount);

    /// @notice The caller is not this vault's protected token.
    error NotToken();
    /// @notice The adapter is not approved for this vault.
    error AdapterNotApproved();
    /// @notice The caller is not a vault from the factory.
    error NotVault();
    /// @notice The deposit would take the vault above its cap.
    error OverDepositCap();
    /// @notice The receiving vault got less than the minimum.
    error BelowMinimum(uint256 received, uint256 minimum);
    /// @notice A call entered the vault while another was in progress.
    error Reentered();
    /// @notice The asset transfer failed or moved a different amount.
    error TransferFailed();
    /// @notice The caller is not the factory that created this vault.
    error NotFactory();
    /// @notice The vault is already bound to its protected token.
    error TokenAlreadySet();

    /// @notice Take the asset in for `owner` and report how much actually arrived. Called by the token on a
    /// wrap.
    /// @param owner Who is wrapping.
    /// @param amount The amount the owner intends to deposit.
    /// @return minted The amount that arrived, which is the amount of protected token to credit.
    function mint(address owner, uint256 amount) external payable returns (uint256 minted);

    /// @notice Release the asset to `owner` after the token burned the same amount. Called by the token on
    /// an unwrap.
    function burn(address owner, uint256 amount) external;

    /// @notice Send the asset out through an adapter for a swap. Reverts unless the receiving vault gets at
    /// least the minimum, credited to the same owner.
    /// @param adapter The approved adapter to use.
    /// @param toVault The vault of the asset being swapped into.
    /// @param owner The owner whose protected token was burned.
    /// @param amount The amount of this vault's asset to swap.
    /// @return amountOut The amount the receiving vault measured and credited.
    function swapOut(address adapter, address toVault, address owner, uint256 amount)
        external
        returns (uint256 amountOut);

    /// @notice Measure what has arrived since the swap began and credit it to `owner`. Called by the vault the
    /// asset left.
    /// @return received The amount that arrived.
    function receiveFor(address owner) external returns (uint256 received);

    /// @notice The asset this vault holds. Zero for native ETH.
    function asset() external view returns (address);

    /// @notice This vault's protected token.
    function token() external view returns (address);

    /// @notice How much of the asset the vault's books say it holds.
    function reserves() external view returns (uint256);

    /// @notice The most the vault accepts in total.
    function depositCap() external view returns (uint256);

    /// @notice True if `adapter` is approved for this vault. The set is fixed at deployment.
    function isAdapter(address adapter) external view returns (bool);
}
