// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Action, Budget, BudgetUsage, Decision} from "./Types.sol";

/// @title IPolicy
/// @notice Decides what happens to each action. It only answers: it holds no funds, cannot mint and cannot
/// call a vault.
interface IPolicy {
    /// @notice A budget was set for an agent key.
    event BudgetSet(address indexed owner, address indexed key, Budget budget);
    /// @notice An address was added to or removed from an owner's trusted list.
    event TrustedSet(address indexed owner, address indexed account, bool trusted);
    /// @notice An owner's hold length changed.
    event HoldLengthSet(address indexed owner, uint64 holdLength);
    /// @notice A swap pair was approved or removed for an owner.
    event PairSet(address indexed owner, address indexed assetIn, address indexed assetOut, bool approved);
    /// @notice The owner cleared the review queue, which refills the discretionary amount.
    event ReviewCleared(address indexed owner, address indexed key);

    /// @notice The caller may not change this setting.
    error NotAuthorised();
    /// @notice The change weakens protection and must go through the key registry's delay.
    error MustWaitOutDelay();

    /// @notice Decide one action.
    /// @param action The request.
    /// @return The decision: reject, settle at once, or hold.
    function check(Action calldata action) external view returns (Decision);

    /// @notice Decide one action and, if it is allowed, count it against the key's budget. Called only by a
    /// protected token from the vault factory, on every payment.
    /// @param action The request.
    /// @return The decision: reject, settle at once, or hold.
    function spend(Action calldata action) external returns (Decision);

    /// @notice Set or change an agent key's budget.
    /// @param ruleSignatures Rule key signatures over the change.
    function setBudget(address owner, address key, Budget calldata budget, bytes[] calldata ruleSignatures) external;

    /// @notice Add or remove an address on the owner's trusted list.
    /// @param ruleSignatures Rule key signatures over the change.
    function setTrusted(address owner, address account, bool trusted, bytes[] calldata ruleSignatures) external;

    /// @notice Set the owner's hold length.
    /// @param ruleSignatures Rule key signatures over the change.
    function setHoldLength(address owner, uint64 holdLength, bytes[] calldata ruleSignatures) external;

    /// @notice Approve or remove a swap pair for the owner.
    /// @param ruleSignatures Rule key signatures over the change.
    function setPair(address owner, address assetIn, address assetOut, bool approved, bytes[] calldata ruleSignatures)
        external;

    /// @notice Clear the owner's review queue for a key, which refills its discretionary amount.
    /// @param passkeySignature The owner's passkey signature.
    function clearReview(address owner, address key, bytes calldata passkeySignature) external;

    /// @notice The budget set for an agent key.
    function budgetOf(address owner, address key) external view returns (Budget memory);

    /// @notice What an agent key has used of its budget.
    function usageOf(address owner, address key) external view returns (BudgetUsage memory);

    /// @notice What is left of the key's budget in the current window, counted in USDC.
    function remaining(address owner, address key) external view returns (uint256);

    /// @notice True if `account` is on the owner's trusted list.
    function isTrusted(address owner, address account) external view returns (bool);

    /// @notice The owner's hold length in seconds. Twelve hours by default.
    function holdLengthOf(address owner) external view returns (uint64);

    /// @notice The fixed unwrap delay in seconds.
    function unwrapDelay() external view returns (uint64);

    /// @notice True if the owner allows swapping `assetIn` for `assetOut`.
    function isPairApproved(address owner, address assetIn, address assetOut) external view returns (bool);
}
