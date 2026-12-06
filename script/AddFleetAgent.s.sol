// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {console} from "forge-std/Script.sol";
import {Actors} from "./Setup.s.sol";
import {Budget} from "../src/interfaces/Types.sol";

/// @notice A second agent key for the fleet (#54, #55), key label "fleetAgent". Its budget resets every 30 seconds,
/// so the demo can run round after round. $100 a window stays below the wallet's balance, so a grab of everything is
/// refused, and there is no discretionary amount, so every payment to an untrusted seller is held.
/// Adding a key and setting its budget both loosen the rules, so they are proposed, then executed after the delay.
/// Forge's local gas estimates run short on Sepolia, so let the node estimate: --skip-simulation.
///   forge script script/AddFleetAgent.s.sol --sig "propose()" --rpc-url $RPC_URL --broadcast --skip-simulation
///   forge script script/AddFleetAgent.s.sol --sig "finish(uint256,uint256)" <keyId> <budgetId> --rpc-url $RPC_URL --broadcast --skip-simulation
contract AddFleetAgent is Actors {
    /// @notice Fixed, so propose() and finish() encode the same change. 2027-01-31.
    uint64 constant EXPIRY = 1801353600;

    function changes() internal view returns (bytes memory addKey, bytes memory setBudget) {
        address owner = addr("owner");
        address agent = addr("fleetAgent");
        Budget memory b = Budget({
            perWindow: 100e6,
            window: 30,
            perPaymentCap: 0,
            expiry: EXPIRY,
            canPay: true,
            canSwap: true,
            discretionary: 0,
            refillOnReview: true
        });
        addKey = abi.encode(address(reg), abi.encodeWithSelector(reg.addAgentKey.selector, owner, agent));
        setBudget = abi.encode(address(policy), abi.encodeCall(policy.setBudget, (owner, agent, b, new bytes[](0))));
    }

    function propose() external {
        address owner = addr("owner");
        (bytes memory addKey, bytes memory setBudget) = changes();
        vm.startBroadcast(deployerPk);
        if (addr("fleetAgent").balance < 0.001 ether) payable(addr("fleetAgent")).transfer(0.002 ether);
        uint256 keyId = reg.addAgentKey(owner, addr("fleetAgent"), quorum(reg.changeDigest(owner, addKey)));
        uint256 budgetId = reg.proposeLoosening(owner, setBudget, quorum(reg.changeDigest(owner, setBudget)));
        vm.stopBroadcast();
        console.log("fleet agent", addr("fleetAgent"));
        console.log("key change", keyId, "budget change", budgetId);
        console.log("run finish(keyId, budgetId) after (seconds):", reg.looseningDelay());
    }

    function finish(uint256 keyId, uint256 budgetId) external {
        (bytes memory addKey, bytes memory setBudget) = changes();
        vm.startBroadcast(deployerPk);
        reg.execute(keyId, addKey);
        reg.execute(budgetId, setBudget);
        vm.stopBroadcast();
        console.log("Budget left (USDC units):", policy.remaining(addr("owner"), addr("fleetAgent")));
    }
}

/// @notice The fleet's hold: ten minutes, long enough for a scheduled job to attack and then run the watcher (#55).
/// A longer hold tightens the rules, so it takes effect at once.
///   forge script script/AddFleetAgent.s.sol:FleetHold --rpc-url $RPC_URL --broadcast --skip-simulation
contract FleetHold is Actors {
    uint64 constant HOLD = 600;

    function run() external {
        address owner = addr("owner");
        bytes memory change = abi.encodeWithSelector(policy.setHoldLength.selector, owner, HOLD);
        bytes[] memory sigs = quorum(policy.changeDigest(owner, change));
        vm.startBroadcast(deployerPk);
        policy.setHoldLength(owner, HOLD, sigs);
        vm.stopBroadcast();
        console.log("Hold length (seconds):", policy.holdLengthOf(owner));
    }
}
