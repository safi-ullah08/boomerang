// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {QueuedUpgrade} from "./Types.sol";

/// @title IUpgradeTimelock
/// @notice The gate in front of a policy upgrade: several signers and a delay. It can replace the policy and
/// can touch nothing else.
interface IUpgradeTimelock {
    /// @notice An upgrade was queued and is waiting out the delay.
    event UpgradeQueued(address indexed newPolicy, uint64 readyAt);
    /// @notice A queued upgrade ran.
    event UpgradeExecuted(address indexed newPolicy);

    /// @notice Too few signers signed.
    error BelowThreshold();
    /// @notice The delay has not passed.
    error UpgradeNotReady();
    /// @notice Nothing is queued.
    error NothingQueued();

    /// @notice Queue new policy code.
    /// @param newPolicy The new policy.
    /// @param signatures Signatures from at least `threshold()` signers.
    function queue(address newPolicy, bytes[] calldata signatures) external;

    /// @notice Run the queued upgrade once the delay has passed.
    function execute() external;

    /// @notice The policy the protected tokens ask.
    function policy() external view returns (address);

    /// @notice The queued upgrade, if any.
    function queued() external view returns (QueuedUpgrade memory);

    /// @notice The upgrade signers.
    function signers() external view returns (address[] memory);

    /// @notice How many signers must sign.
    function threshold() external view returns (uint256);

    /// @notice Seconds an upgrade waits before it can run.
    function delay() external view returns (uint64);
}
