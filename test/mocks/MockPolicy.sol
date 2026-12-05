// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Action, Decision} from "../../src/interfaces/Types.sol";

/// @dev Stands in for the policy (#6): returns whatever decision and hold length the test set, and keeps a spent
/// counter per key the way the real policy does. Permissive by default: settle everything.
contract MockPolicy {
    /// @notice The token looks its policy up here: this mock is its own source.
    function policy() external view returns (address) {
        return address(this);
    }

    Decision public decision = Decision.Settle;
    uint64 public holdLength = 12 hours;
    mapping(address key => uint256) public spent;
    uint256 public spendCalls;
    Action internal _last;

    function set(Decision decision_, uint64 holdLength_) external {
        (decision, holdLength) = (decision_, holdLength_);
    }

    function spend(Action calldata action) external returns (Decision) {
        ++spendCalls;
        _last = action;
        if (decision != Decision.Reject) spent[action.key] += action.amount;
        return decision;
    }

    function holdLengthOf(address) external view returns (uint64) {
        return holdLength;
    }

    function lastAction() external view returns (Action memory) {
        return _last;
    }
}
