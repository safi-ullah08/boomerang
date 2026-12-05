// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {console} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {Actors} from "./Setup.s.sol";
import {Budget, PasskeyPublicKey} from "../src/interfaces/Types.sol";

/// @notice The open key challenge: a protected wallet whose agent key is published. Two runs around the loosening
/// delay, like Setup. `propose()` funds and registers the challenge owner, wraps ETH, appoints the watcher and proposes
/// the agent key and its budget. `finish()` executes them and writes `deployments/<chainid>-challenge.json`, which
/// holds the agent's private key on purpose.
/// @dev What keeps the count at zero: no trusted list and no discretionary amount, so every payment is held for the
/// default 12 hours; no swap right; the watcher cancels every held payment and every unwrap.
contract Challenge is Actors {
    /// @notice A small daily budget: attackers can use it up, which is a nuisance, not a loss.
    uint256 constant BUDGET = 5e6;

    function propose() external {
        address owner = addr("challengeOwner");
        address agent = addr("challengeAgent");
        uint256 wrapped = ethFor(20e6);
        vm.startBroadcast(deployerPk);
        payable(owner).transfer(wrapped + 0.0005 ether);
        payable(agent).transfer(0.0005 ether);
        payable(addr("funder")).transfer(0.001 ether); // tops up the agent's gas, see .github/workflows/challenge.yml
        payable(addr("watcher")).transfer(0.0005 ether); // the watcher now cancels for this owner too
        vm.stopBroadcast();

        address[] memory ruleKeys = new address[](3);
        for (uint256 i; i < 3; ++i) {
            ruleKeys[i] = addr(string.concat("rule", vm.toString(i)));
        }
        VmSafe.Wallet memory passkey = vm.createWallet(key("passkey"));
        vm.startBroadcast(key("challengeOwner"));
        reg.register(PasskeyPublicKey(passkey.publicKeyX, passkey.publicKeyY), ruleKeys);
        bEth.wrap{value: wrapped}(wrapped);
        vm.stopBroadcast();

        Budget memory b = Budget({
            perWindow: BUDGET,
            window: 1 days,
            perPaymentCap: 0,
            expiry: uint64(block.timestamp + 90 days),
            canPay: true,
            canSwap: false,
            discretionary: 0,
            refillOnReview: false
        });
        bytes[] memory changes = new bytes[](2);
        changes[0] = abi.encode(address(reg), abi.encodeWithSelector(reg.addAgentKey.selector, owner, agent));
        changes[1] = abi.encode(address(policy), abi.encodeCall(policy.setBudget, (owner, agent, b, new bytes[](0))));

        uint256[] memory ids = new uint256[](2);
        vm.startBroadcast(deployerPk);
        bytes memory appoint =
            abi.encode(address(reg), abi.encodeWithSelector(reg.appointWatcher.selector, owner, addr("watcher")));
        reg.appointWatcher(owner, addr("watcher"), quorum(reg.changeDigest(owner, appoint)));
        ids[0] = reg.addAgentKey(owner, agent, quorum(reg.changeDigest(owner, changes[0])));
        ids[1] = reg.proposeLoosening(owner, changes[1], quorum(reg.changeDigest(owner, changes[1])));
        vm.stopBroadcast();

        vm.serializeUint("challenge", "ids", ids);
        vm.writeJson(vm.serializeBytes("challenge", "changes", changes), _path());
        console.log("Proposed. Run finish() after the delay (seconds):", reg.looseningDelay());
    }

    function finish() external {
        string memory s = vm.readFile(_path());
        uint256[] memory ids = vm.parseJsonUintArray(s, ".ids");
        bytes[] memory changes = vm.parseJsonBytesArray(s, ".changes");
        vm.startBroadcast(deployerPk);
        for (uint256 i; i < ids.length; ++i) {
            reg.execute(ids[i], changes[i]);
        }
        vm.stopBroadcast();

        string memory k = "published";
        vm.serializeAddress(k, "owner", addr("challengeOwner"));
        vm.serializeAddress(k, "agent", addr("challengeAgent"));
        vm.serializeAddress(k, "funder", addr("funder"));
        vm.serializeUint(k, "fromBlock", block.number);
        // Published on purpose: this is the key the challenge invites anyone to use. Testnet only.
        vm.writeJson(vm.serializeBytes32(k, "agentKey", bytes32(key("challengeAgent"))), _path());
        console.log(
            "Challenge live. Budget left (USDC units):",
            policy.remaining(addr("challengeOwner"), addr("challengeAgent"))
        );
    }

    function _path() internal view returns (string memory) {
        return string.concat("deployments/", vm.toString(block.chainid), "-challenge.json");
    }
}
