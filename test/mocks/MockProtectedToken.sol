// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {IPolicy} from "../../src/interfaces/IPolicy.sol";
import {Action, Decision} from "../../src/interfaces/Types.sol";

/// @notice Stands in for a protected token (#5): it knows its asset and asks the policy on every payment.
contract MockProtectedToken {
    address public immutable asset;
    IPolicy public immutable policy;

    constructor(address asset_, IPolicy policy_) {
        asset = asset_;
        policy = policy_;
    }

    function spend(Action calldata action) external returns (Decision) {
        return policy.spend(action);
    }
}
