// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Script, console} from "forge-std/Script.sol";
import {KeyRegistry} from "../src/KeyRegistry.sol";
import {Policy} from "../src/Policy.sol";
import {PriceReference} from "../src/PriceReference.sol";
import {SwapAdapter} from "../src/SwapAdapter.sol";
import {UpgradeTimelock} from "../src/UpgradeTimelock.sol";
import {Vault} from "../src/Vault.sol";
import {VaultFactory} from "../src/VaultFactory.sol";

/// @notice A token anyone can mint, standing in for the attacker's own token in the junk-swap attack.
contract JunkToken {
    string public constant name = "Junk";
    string public constant symbol = "JUNK";
    uint8 public constant decimals = 18;
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }
}

/// @notice Deploys and wires every contract on Sepolia, creates the bETH, bUSDC and junk vaults, and writes the
/// addresses to `deployments/<chain id>.json`.
/// @dev `PRIVATE_KEY` pays. The loosening and key-replacement delays are shortened for the demo.
// ponytail: Sepolia only; Hedera has its own script (DeployHedera.s.sol). A chain table if a third chain is needed.
contract Deploy is Script {
    address constant USDC = 0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238;
    address constant WETH = 0xfFf9976782d46CC05630D1f6eBAb18b2324d6B14;
    address constant ROUTER = 0x3bFA4769FB09eefC5a80d6E87c3B9C650f7Ae48E; // SwapRouter02
    address constant POOL = 0x3289680dD4d6C10bb19b899729cda5eEF58AEfF1; // USDC/WETH 0.05%
    /// @notice The demo's wait for a loosening or a key replacement.
    uint64 constant DELAY = 60;
    /// @notice An upgrade waits two days: longer than the 12-hour unwrap delay, so an owner can leave first.
    uint64 constant UPGRADE_DELAY = 2 days;

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address me = vm.addr(pk);
        vm.startBroadcast(pk);

        address[] memory pools = new address[](1);
        pools[0] = POOL;
        PriceReference price = new PriceReference(USDC, WETH, pools);
        KeyRegistry reg = new KeyRegistry(DELAY, DELAY);
        // Adapter, factory and policy each need the next one's address: predict them. The factory's tokens ask the
        // timelock, made after the policy.
        SwapAdapter adapter =
            new SwapAdapter(ROUTER, WETH, address(price), vm.computeCreateAddress(me, vm.getNonce(me) + 1));
        address[] memory adapters = new address[](1);
        adapters[0] = address(adapter);
        VaultFactory factory =
            new VaultFactory(address(price), adapters, address(reg), vm.computeCreateAddress(me, vm.getNonce(me) + 2));
        Policy policy = new Policy(address(reg), address(price), address(factory));
        // ponytail: the upgrade signers are keys derived from the deployer's, like the demo's actors. Real separate
        // signers, each holding their own key, before anything but a testnet.
        address[] memory signers = new address[](3);
        for (uint256 i; i < 3; ++i) {
            signers[i] = vm.addr(uint256(keccak256(abi.encode(pk, string.concat("upgrade", vm.toString(i))))));
        }
        UpgradeTimelock timelock = new UpgradeTimelock(address(policy), signers, 2, UPGRADE_DELAY);
        require(
            address(adapter.factory()) == address(factory) && factory.policy() == address(timelock)
                && timelock.policy() == address(policy),
            "wiring"
        );

        Vault ethVault = Vault(payable(factory.create(address(0))));
        Vault usdcVault = Vault(payable(factory.create(USDC)));
        JunkToken junk = new JunkToken();
        Vault junkVault = Vault(payable(factory.create(address(junk))));
        vm.stopBroadcast();

        string memory k = "deployment";
        vm.serializeAddress(k, "registry", address(reg));
        vm.serializeAddress(k, "policy", address(policy));
        vm.serializeAddress(k, "timelock", address(timelock));
        vm.serializeAddress(k, "priceReference", address(price));
        vm.serializeAddress(k, "swapAdapter", address(adapter));
        vm.serializeAddress(k, "factory", address(factory));
        vm.serializeAddress(k, "ethVault", address(ethVault));
        vm.serializeAddress(k, "bEth", ethVault.token());
        vm.serializeAddress(k, "usdcVault", address(usdcVault));
        vm.serializeAddress(k, "bUsdc", usdcVault.token());
        vm.serializeAddress(k, "junk", address(junk));
        vm.serializeAddress(k, "junkVault", address(junkVault));
        vm.serializeAddress(k, "usdc", USDC);
        vm.serializeAddress(k, "weth", WETH);
        vm.serializeUint(k, "fromBlock", block.number); // where the page starts reading events
        string memory json = vm.serializeUint(k, "delay", DELAY);
        string memory path = string.concat("deployments/", vm.toString(block.chainid), ".json");
        vm.writeJson(json, path);
        console.log("Deployed. Addresses written to", path);
    }
}
