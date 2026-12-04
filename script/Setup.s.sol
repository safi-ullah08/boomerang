// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Script, console} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {KeyRegistry} from "../src/KeyRegistry.sol";
import {Policy} from "../src/Policy.sol";
import {PriceReference} from "../src/PriceReference.sol";
import {ProtectedToken} from "../src/ProtectedToken.sol";
import {Budget, PasskeyPublicKey} from "../src/interfaces/Types.sol";

/// @notice The demo's actors. Every key is derived from `PRIVATE_KEY` and a label, the same way `demo.sh` derives
/// them, so nothing secret is written to disk.
abstract contract Actors is Script {
    uint256 deployerPk = vm.envUint("PRIVATE_KEY");
    string path = string.concat("deployments/", vm.toString(block.chainid), ".json");
    string json = vm.readFile(path);

    KeyRegistry reg = KeyRegistry(vm.parseJsonAddress(json, ".registry"));
    Policy policy = Policy(vm.parseJsonAddress(json, ".policy"));
    PriceReference price = PriceReference(vm.parseJsonAddress(json, ".priceReference"));
    ProtectedToken bEth = ProtectedToken(vm.parseJsonAddress(json, ".bEth"));
    address usdc = vm.parseJsonAddress(json, ".usdc");

    function key(string memory label) internal view returns (uint256) {
        return uint256(keccak256(abi.encode(deployerPk, label)));
    }

    function addr(string memory label) internal view returns (address) {
        return vm.addr(key(label));
    }

    function quorum(bytes32 digest) internal view returns (bytes[] memory s) {
        s = new bytes[](2);
        for (uint256 i; i < 2; ++i) {
            (uint8 v, bytes32 r, bytes32 sig) = vm.sign(key(string.concat("rule", vm.toString(i))), digest);
            s[i] = abi.encodePacked(r, sig, v);
        }
    }

    /// @dev USDC units (6 decimals) as wei of ETH, at the price reference's 30-minute average.
    function ethFor(uint256 usdcAmount) internal view returns (uint256) {
        return usdcAmount * 1e18 / price.valueInUsdc(address(0), 1e18);
    }
}

/// @notice The demo's setup, in two runs around the loosening delay. `propose()` funds the actors, registers the
/// owner, wraps ETH, appoints the watcher and proposes the agent key and the rules. `finish()`, after the delay,
/// executes them.
contract Setup is Actors {
    /// @notice The owner's daily budget for the agent, in USDC units.
    uint256 constant BUDGET = 100e6;
    /// @notice Paid at once to sellers outside the trusted list, until the owner reviews.
    uint256 constant DISCRETIONARY = 10e6;
    /// @notice The shortened demo hold.
    uint64 constant HOLD = 180;

    function propose() external {
        address owner = addr("owner");
        uint256 wrapped = ethFor(300e6);
        vm.startBroadcast(deployerPk);
        payable(owner).transfer(wrapped + 0.003 ether);
        payable(addr("agent")).transfer(0.005 ether);
        payable(addr("watcher")).transfer(0.002 ether);
        vm.stopBroadcast();

        address[] memory ruleKeys = new address[](3);
        for (uint256 i; i < 3; ++i) {
            ruleKeys[i] = addr(string.concat("rule", vm.toString(i)));
        }
        VmSafe.Wallet memory passkey = vm.createWallet(key("passkey"));
        vm.startBroadcast(key("owner"));
        reg.register(PasskeyPublicKey(passkey.publicKeyX, passkey.publicKeyY), ruleKeys);
        bEth.wrap{value: wrapped}(wrapped);
        vm.stopBroadcast();

        Budget memory b = Budget({
            perWindow: BUDGET,
            window: 1 days,
            perPaymentCap: 0,
            expiry: uint64(block.timestamp + 30 days),
            canPay: true,
            canSwap: true,
            discretionary: DISCRETIONARY,
            refillOnReview: true
        });
        bytes[] memory changes = new bytes[](5);
        changes[1] = abi.encode(address(policy), abi.encodeCall(policy.setBudget, (owner, addr("agent"), b, none())));
        changes[2] =
            abi.encode(address(policy), abi.encodeCall(policy.setTrusted, (owner, addr("seller"), true, none())));
        changes[3] = abi.encode(address(policy), abi.encodeCall(policy.setHoldLength, (owner, HOLD, none())));
        changes[4] =
            abi.encode(address(policy), abi.encodeCall(policy.setPair, (owner, address(0), usdc, true, none())));
        // Adding the agent key is the registry's own change: no signature array in it.
        changes[0] = abi.encode(address(reg), abi.encodeWithSelector(reg.addAgentKey.selector, owner, addr("agent")));

        uint256[] memory ids = new uint256[](5);
        vm.startBroadcast(deployerPk);
        bytes memory appoint =
            abi.encode(address(reg), abi.encodeWithSelector(reg.appointWatcher.selector, owner, addr("watcher")));
        reg.appointWatcher(owner, addr("watcher"), quorum(reg.changeDigest(owner, appoint)));
        ids[0] = reg.addAgentKey(owner, addr("agent"), quorum(reg.changeDigest(owner, changes[0])));
        for (uint256 i = 1; i < 5; ++i) {
            ids[i] = reg.proposeLoosening(owner, changes[i], quorum(reg.changeDigest(owner, changes[i])));
        }
        vm.stopBroadcast();

        vm.serializeUint("setup", "ids", ids);
        vm.writeJson(vm.serializeBytes("setup", "changes", changes), _setupPath());
        console.log("Proposed. Run finish() after the delay (seconds):", reg.looseningDelay());
    }

    function finish() external {
        string memory s = vm.readFile(_setupPath());
        uint256[] memory ids = vm.parseJsonUintArray(s, ".ids");
        bytes[] memory changes = vm.parseJsonBytesArray(s, ".changes");
        vm.startBroadcast(deployerPk);
        for (uint256 i; i < ids.length; ++i) {
            reg.execute(ids[i], changes[i]);
        }
        vm.stopBroadcast();
        console.log("Setup done. Budget left (USDC units):", policy.remaining(addr("owner"), addr("agent")));
    }

    function none() internal pure returns (bytes[] memory) {
        return new bytes[](0);
    }

    function _setupPath() internal view returns (string memory) {
        return string.concat("deployments/", vm.toString(block.chainid), "-setup.json");
    }
}
