// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {HeldPayment, PaymentStatus, PendingUnwrap} from "./Types.sol";

/// @title IProtectedToken
/// @notice The ledger for one asset (bETH, bUSDC). Tracks settled and held balances. The real asset stays in
/// the vault; only these claims change hands.
/// @dev Deliberately not a full ERC-20: there is no approve and no permit. Balances and the `Transfer` event
/// stay standard so wallets and explorers can display it.
interface IProtectedToken {
    /// @notice Standard transfer event. Emitted for mints, burns and settled movements.
    event Transfer(address indexed from, address indexed to, uint256 value);
    /// @notice The asset was wrapped and credited as a settled balance.
    event Wrapped(address indexed owner, uint256 amount);
    /// @notice A payment settled at once.
    event PaymentSettled(uint256 indexed id, address indexed sender, address indexed receiver, uint256 amount);
    /// @notice A payment landed held and can be cancelled until `endsAt`.
    event PaymentHeld(
        uint256 indexed id, address indexed sender, address indexed receiver, uint256 amount, uint64 endsAt
    );
    /// @notice A held payment was cancelled and the amount returned to the sender.
    event PaymentCancelled(
        uint256 indexed id, address indexed sender, address indexed receiver, uint256 amount, address by
    );
    /// @notice Every held payment `sender` sent at or after `since` was cancelled.
    event CancelledSince(address indexed sender, uint64 since, address by);
    /// @notice Every held payment `sender` sent to `receiver` was cancelled.
    event CancelledTo(address indexed sender, address indexed receiver, address by);
    /// @notice A swap completed and the proceeds were issued by the other asset's token.
    event Swapped(address indexed owner, address indexed toAsset, uint256 amountIn, uint256 amountOut);
    /// @notice An unwrap was requested and is waiting out the delay.
    event UnwrapRequested(address indexed account, uint256 amount, uint64 readyAt);
    /// @notice A pending unwrap was cancelled. The tokens stay settled.
    event UnwrapCancelled(address indexed account, uint256 amount, address by);
    /// @notice An unwrap finished and the asset was released.
    event UnwrapFinished(address indexed account, uint256 amount);

    /// @notice The caller is not an agent key of any owner.
    error NotAgentKey();
    /// @notice The policy rejected the action.
    error Rejected();
    /// @notice The action is over the budget and carries no valid approval.
    error OverBudget();
    /// @notice The settled balance is too small. Held tokens cannot be spent.
    error InsufficientSettled();
    /// @notice The tokens are held and cannot be moved or unwrapped.
    error BalanceIsHeld();
    /// @notice No payment has this id.
    error UnknownPayment();
    /// @notice The hold has ended, so the payment is final.
    error HoldEnded();
    /// @notice The payment was already cancelled.
    error AlreadyCancelled();
    /// @notice The caller is neither the sender's owner nor one of its watchers.
    error NotOwnerOrWatcher();
    /// @notice The caller is neither a rule key nor a watcher of the account.
    error NotRuleKeyOrWatcher();
    /// @notice The passkey approval is not valid for this exact action.
    error BadApproval();
    /// @notice The approval was already used.
    error ApprovalUsed();
    /// @notice The approval's deadline has passed.
    error ApprovalExpired();
    /// @notice The swap pair is not approved.
    error PairNotApproved();
    /// @notice An unwrap is already pending for this account.
    error UnwrapPending();
    /// @notice No unwrap is pending for this account.
    error NoUnwrapPending();
    /// @notice The unwrap delay has not passed.
    error UnwrapNotReady();
    /// @notice Protected tokens have no approvals.
    error ApprovalsDisabled();

    /// @notice Deposit the asset into the vault and receive the same amount as a settled balance.
    /// @param amount The amount to wrap. For native ETH it must equal `msg.value`.
    /// @return minted The amount credited, as measured by the vault.
    function wrap(uint256 amount) external payable returns (uint256 minted);

    /// @notice Pay from the owner's settled balance. Called by an agent key, which spends its owner's balance, or
    /// by any other account, which spends its own.
    /// @dev The policy decides: reject, settle at once, or hold.
    /// @param to The receiver.
    /// @param amount The amount.
    /// @return id The payment id.
    function pay(address to, uint256 amount) external returns (uint256 id);

    /// @notice Pay under exactly the same rules as `pay`, so ordinary wallets can send.
    /// @param to The receiver.
    /// @param amount The amount.
    /// @return Always true. A payment the policy rejects reverts.
    function transfer(address to, uint256 amount) external returns (bool);

    /// @notice Pay above the budget with the owner's passkey approval for exactly this recipient and amount.
    /// @param to The receiver named in the approval.
    /// @param amount The amount named in the approval.
    /// @param nonce The approval's nonce. Each works once.
    /// @param deadline The approval's deadline.
    /// @param passkeySig The owner's passkey signature over the approval.
    /// @return id The payment id.
    function payApproved(address to, uint256 amount, uint256 nonce, uint64 deadline, bytes calldata passkeySig)
        external
        returns (uint256 id);

    /// @notice Cancel a held payment. The full amount returns to the sender's settled balance.
    /// @dev Callable by the sender's owner or a watcher that owner appointed. Fails once the hold has ended.
    function cancel(uint256 id) external;

    /// @notice Cancel every held payment `sender` sent at or after `since` that is still inside its hold.
    /// @dev Must cost about the same for a thousand payments as for one.
    function cancelSince(address sender, uint64 since) external;

    /// @notice Cancel every held payment `sender` sent to `receiver` that is still inside its hold.
    function cancelTo(address sender, address receiver) external;

    /// @notice Make batch-cancelled refunds spendable for `sender`, up to `maxSteps` payments. Anyone can call it.
    /// @dev Each spend already does a few steps on its own. A sender with many payments in hold can be swept here.
    function sweep(address sender, uint256 maxSteps) external;

    /// @notice Swap a settled balance for another protected token, issued to the same owner.
    /// @param toAsset The underlying asset to swap into.
    /// @param amount The amount of this token to swap.
    /// @return amountOut The amount of the other protected token issued.
    function swap(address toAsset, uint256 amount) external returns (uint256 amountOut);

    /// @notice Burn `amount` of `owner`'s balance for an outgoing swap. Called by this token's vault.
    function burnForSwap(address owner, uint256 amount) external;

    /// @notice Credit `amount` to `owner` for an incoming swap. Called by this token's vault.
    function mintForSwap(address owner, uint256 amount) external;

    /// @notice Start an unwrap of a settled balance with the owner's passkey approval. It waits out the delay.
    /// @param amount The amount to unwrap.
    /// @param nonce The approval's nonce.
    /// @param deadline The approval's deadline.
    /// @param passkeySig The owner's passkey signature over the unwrap.
    function requestUnwrap(uint256 amount, uint256 nonce, uint64 deadline, bytes calldata passkeySig) external;

    /// @notice Finish the caller's pending unwrap once the delay has passed. Burns the tokens and releases
    /// the asset.
    function finishUnwrap() external;

    /// @notice Cancel a pending unwrap. The tokens stay settled.
    /// @dev Callable by a rule key or a watcher of `account`.
    function cancelUnwrap(address account) external;

    /// @notice Always reverts. Protected tokens have no approvals.
    function approve(address spender, uint256 amount) external returns (bool);

    /// @notice Always reverts. Protected tokens have no permits.
    function permit(address owner, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        external;

    /// @notice The settled, spendable balance only. This is what wallets show.
    function balanceOf(address account) external view returns (uint256);

    /// @notice The balance that has arrived but is still inside a hold.
    function heldBalanceOf(address account) external view returns (uint256);

    /// @notice Total protected tokens in existence. Always equals the asset in the vault.
    function totalSupply() external view returns (uint256);

    /// @notice A payment by id.
    function paymentOf(uint256 id) external view returns (HeldPayment memory);

    /// @notice Whether a payment is held, settled or cancelled.
    function statusOf(uint256 id) external view returns (PaymentStatus);

    /// @notice The pending unwrap of an account, if any.
    function pendingUnwrapOf(address account) external view returns (PendingUnwrap memory);

    /// @notice True if a passkey approval nonce of `owner` has been used.
    function isNonceUsed(address owner, uint256 nonce) external view returns (bool);

    /// @notice The underlying asset. Zero for native ETH.
    function asset() external view returns (address);

    /// @notice This token's vault.
    function vault() external view returns (address);

    /// @notice The token's name.
    function name() external view returns (string memory);

    /// @notice The token's symbol.
    function symbol() external view returns (string memory);

    /// @notice The token's decimals, the same as the asset's.
    function decimals() external view returns (uint8);
}
