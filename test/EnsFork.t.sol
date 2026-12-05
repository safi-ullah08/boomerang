// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {Policy} from "../src/Policy.sol";

interface IENSRegistry {
    function owner(bytes32 node) external view returns (address);
    function resolver(bytes32 node) external view returns (address);
}

interface INameWrapper {
    function ownerOf(uint256 id) external view returns (address);
}

interface IPublicResolver {
    function setAddr(bytes32 node, address a) external;
}

/// @notice A trusted name resolved through the real ENS registry and public resolver on a Sepolia fork. Skipped
/// without SEPOLIA_RPC_URL.
contract EnsForkTest is Test {
    function test_Fork_TrustedNameResolvesThroughRealEns() public {
        string memory rpc = vm.envOr("SEPOLIA_RPC_URL", string(""));
        if (bytes(rpc).length == 0) vm.skip(true);
        vm.createSelectFork(rpc);

        // The policy only reads ENS here: its other constructor arguments do not matter.
        Policy policy = new Policy(address(1), address(1), address(1));
        IENSRegistry ens = IENSRegistry(policy.ENS());
        bytes32 node = policy.namehash("ens.eth");
        address resolver = ens.resolver(node);
        assertTrue(resolver != address(0), "ens.eth has a resolver on Sepolia");

        address shop = makeAddr("shop");
        // A wrapped name is owned in the registry by the NameWrapper; the resolver asks the wrapper who holds it.
        address holder = ens.owner(node);
        if (holder.code.length != 0) holder = INameWrapper(holder).ownerOf(uint256(node));
        vm.prank(holder);
        IPublicResolver(resolver).setAddr(node, shop);
        assertEq(policy.resolve(node), shop);
        assertEq(policy.resolve(policy.namehash("no-such-name-boomerang.eth")), address(0));
    }
}
