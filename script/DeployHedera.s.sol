// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Script, console} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {KeyRegistry} from "../src/KeyRegistry.sol";
import {Policy} from "../src/Policy.sol";
import {PriceReference} from "../src/PriceReference.sol";
import {SaucerSwapAdapter} from "../src/SaucerSwapAdapter.sol";
import {UpgradeTimelock} from "../src/UpgradeTimelock.sol";
import {VaultFactory} from "../src/VaultFactory.sol";
import {Vault} from "../src/Vault.sol";
import {Budget, PasskeyPublicKey} from "../src/interfaces/Types.sol";
import {Actors} from "./Setup.s.sol";

/// @notice The protocol on Hedera testnet, swapping through SaucerSwap V2. Two vaults, both for Hedera token service
/// tokens through their ERC-20 addresses: WHBAR (wrapped HBAR, standing in for native HBAR) and SaucerSwap's testnet
/// USDC, the budget's unit. Prices come from SaucerSwap's USDC/WHBAR pool, a Uniswap v3 fork pool read the same way.
/// No native-HBAR vault: inside the EVM, Hedera counts HBAR in tinybars (8 decimals), so it is wrapped first.
///
///   forge script script/DeployHedera.s.sol --tc DeployHedera --rpc-url https://testnet.hashio.io/api \
///     --broadcast --skip-simulation --slow
contract DeployHedera is Script {
    address constant USDC = 0x0000000000000000000000000000000000001549; // 0.0.5449
    address constant WHBAR = 0x0000000000000000000000000000000000003aD2; // 0.0.15058, the token
    address constant ROUTER = 0x0000000000000000000000000000000000159398; // 0.0.1414040, SaucerSwap V2 SwapRouter
    // 0.0.9283328, USDC/WHBAR 0.3%. Its CREATE2 address: the long-zero form of a contract with one fails from the EVM.
    address constant POOL = 0x914B98992d7eD602D1f5d9084ECe8160Fc0e741a;
    uint64 constant DELAY = 60;
    uint64 constant UPGRADE_DELAY = 2 days;

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address me = vm.addr(pk);
        vm.startBroadcast(pk);
        address[] memory pools = new address[](1);
        pools[0] = POOL;
        PriceReference price = new PriceReference(USDC, WHBAR, pools);
        KeyRegistry reg = new KeyRegistry(DELAY, DELAY);
        SaucerSwapAdapter adapter =
            new SaucerSwapAdapter(ROUTER, WHBAR, address(price), vm.computeCreateAddress(me, vm.getNonce(me) + 1));
        address[] memory adapters = new address[](1);
        adapters[0] = address(adapter);
        VaultFactory factory =
            new VaultFactory(address(price), adapters, address(reg), vm.computeCreateAddress(me, vm.getNonce(me) + 2));
        Policy policy = new Policy(address(reg), address(price), address(factory));
        address[] memory signers = new address[](3);
        for (uint256 i; i < 3; ++i) {
            signers[i] = vm.addr(uint256(keccak256(abi.encode(pk, string.concat("upgrade", vm.toString(i))))));
        }
        UpgradeTimelock timelock = new UpgradeTimelock(address(policy), signers, 2, UPGRADE_DELAY);
        Vault whbarVault = Vault(payable(factory.create(WHBAR)));
        Vault usdcVault = Vault(payable(factory.create(USDC)));
        vm.stopBroadcast();

        string memory k = "deployment";
        vm.serializeAddress(k, "registry", address(reg));
        vm.serializeAddress(k, "policy", address(policy));
        vm.serializeAddress(k, "timelock", address(timelock));
        vm.serializeAddress(k, "priceReference", address(price));
        vm.serializeAddress(k, "swapAdapter", address(adapter));
        vm.serializeAddress(k, "factory", address(factory));
        vm.serializeAddress(k, "whbarVault", address(whbarVault));
        vm.serializeAddress(k, "bWhbar", whbarVault.token());
        // The tools look for the native asset's protected token under bEth: on Hedera that is bWHBAR.
        vm.serializeAddress(k, "bEth", whbarVault.token());
        vm.serializeAddress(k, "usdcVault", address(usdcVault));
        vm.serializeAddress(k, "bUsdc", usdcVault.token());
        vm.serializeAddress(k, "usdc", USDC);
        vm.serializeAddress(k, "whbar", WHBAR);
        vm.serializeUint(k, "fromBlock", block.number);
        string memory json = vm.serializeUint(k, "delay", DELAY);
        string memory path = string.concat("deployments/", vm.toString(block.chainid), ".json");
        vm.writeJson(json, path);
        console.log("Deployed. Addresses written to", path);
    }
}

/// @notice The Hedera demo's owner, in two runs around the loosening delay, like `Setup`. Amounts are small enough
/// for the testnet faucet: a $1 daily budget, no discretionary amount (so every payment to a stranger is held), and a
/// three-minute hold. Wrapping WHBAR is done by script/hedera.sh with cast, since forge cannot simulate the token
/// service locally.
contract SetupHedera is Actors {
    uint256 constant BUDGET = 1e6;
    uint64 constant HOLD = 180;

    function propose() external {
        address owner = addr("owner");
        address whbar = vm.parseJsonAddress(json, ".whbar");
        vm.startBroadcast(deployerPk);
        payable(owner).transfer(10 ether); // 10 HBAR for gas: the RPC counts HBAR with 18 decimals
        payable(addr("agent")).transfer(14 ether); // a token-service call costs over 1 HBAR in gas; a swap about 6
        payable(addr("watcher")).transfer(8 ether);
        vm.stopBroadcast();

        address[] memory ruleKeys = new address[](3);
        for (uint256 i; i < 3; ++i) {
            ruleKeys[i] = addr(string.concat("rule", vm.toString(i)));
        }
        VmSafe.Wallet memory passkey = vm.createWallet(key("passkey"));
        vm.broadcast(key("owner"));
        reg.register(PasskeyPublicKey(passkey.publicKeyX, passkey.publicKeyY), ruleKeys);

        Budget memory b = Budget({
            perWindow: BUDGET,
            window: 1 days,
            perPaymentCap: 0,
            expiry: uint64(block.timestamp + 30 days),
            canPay: true,
            canSwap: true,
            discretionary: 0,
            refillOnReview: true
        });
        bytes[] memory changes = new bytes[](5);
        changes[0] = abi.encode(address(reg), abi.encodeWithSelector(reg.addAgentKey.selector, owner, addr("agent")));
        changes[1] = abi.encode(address(policy), abi.encodeCall(policy.setBudget, (owner, addr("agent"), b, none())));
        changes[2] =
            abi.encode(address(policy), abi.encodeCall(policy.setTrusted, (owner, addr("seller"), true, none())));
        changes[3] = abi.encode(address(policy), abi.encodeCall(policy.setHoldLength, (owner, HOLD, none())));
        changes[4] = abi.encode(address(policy), abi.encodeCall(policy.setPair, (owner, whbar, usdc, true, none())));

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
        console.log("Setup done.");
    }

    function none() internal pure returns (bytes[] memory) {
        return new bytes[](0);
    }

    function _setupPath() internal view returns (string memory) {
        return string.concat("deployments/", vm.toString(block.chainid), "-setup.json");
    }
}
