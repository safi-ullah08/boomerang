// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {Policy} from "../src/Policy.sol";

interface IETHRegistrar {
    function makeCommitment(
        string calldata label,
        address owner,
        bytes32 secret,
        address subregistry,
        address resolver,
        uint64 duration,
        bytes32 referrer
    ) external pure returns (bytes32);
    function commit(bytes32 commitment) external;
    function register(
        string calldata label,
        address owner,
        bytes32 secret,
        address subregistry,
        address resolver,
        uint64 duration,
        address paymentToken,
        bytes32 referrer
    ) external returns (uint256);
}

interface IMockERC20 {
    function mint(address to, uint256 amount) external;
    function approve(address spender, uint256 amount) external returns (bool);
}

interface IVerifiableFactory {
    function deployProxy(address implementation, uint256 salt, bytes memory data) external returns (address);
}

interface IPermissionedResolver {
    struct Grant {
        address account;
        uint256 roleBitmap;
    }

    function initialize(Grant[] calldata grants, bytes[] calldata calls) external;
    function setAddress(bytes calldata name, uint256 coinType, bytes calldata addressBytes) external;
}

/// @notice A trusted name, end to end on a Sepolia fork with the real ENSv2 contracts: registered through the
/// ETHRegistrar, its address set on a PermissionedResolver, and resolved by the policy through the UniversalResolver.
/// The same steps as script/ens.sh. Skipped without SEPOLIA_RPC_URL.
contract EnsForkTest is Test {
    IETHRegistrar constant REGISTRAR = IETHRegistrar(0xf633e7FC17e2bbE0D0965D18ec1821dcB754a3d3);
    IMockERC20 constant USDC = IMockERC20(0x240b0316Df57887DBBE58b586508b19e633a14aa);
    IVerifiableFactory constant FACTORY = IVerifiableFactory(0xDa70306C98E97eCe36F997a21368e53298572991);
    address constant RESOLVER_IMPL = 0x115eb53F0c60696633855F90b138178Fb40b2b2C;
    /// @dev Every role and its admin role: one bit in each nibble.
    uint256 constant ALL_ROLES = 0x1111111111111111111111111111111111111111111111111111111111111111;

    function test_Fork_TrustedNameResolvesThroughEnsV2() public {
        string memory rpc = vm.envOr("SEPOLIA_RPC_URL", string(""));
        if (bytes(rpc).length == 0) vm.skip(true);
        vm.createSelectFork(rpc);
        Policy policy = new Policy(address(1), address(1), address(1)); // only its ENS reads are used here

        address me = makeAddr("registrant");
        IPermissionedResolver.Grant[] memory grants = new IPermissionedResolver.Grant[](1);
        grants[0] = IPermissionedResolver.Grant(me, ALL_ROLES);
        vm.startPrank(me);
        address resolver = FACTORY.deployProxy(
            RESOLVER_IMPL, 1, abi.encodeCall(IPermissionedResolver.initialize, (grants, new bytes[](0)))
        );

        string memory label = "boomerang-fork-test";
        bytes32 secret = keccak256("secret");
        USDC.mint(me, 100e6);
        USDC.approve(address(REGISTRAR), 100e6);
        REGISTRAR.commit(REGISTRAR.makeCommitment(label, me, secret, address(0), resolver, 28 days, bytes32(0)));
        vm.warp(block.timestamp + 61);
        REGISTRAR.register(label, me, secret, address(0), resolver, 28 days, address(USDC), bytes32(0));

        bytes memory dns = policy.dnsEncode("boomerang-fork-test.eth");
        address shop = makeAddr("shop");
        IPermissionedResolver(resolver).setAddress(dns, 60, abi.encodePacked(shop));
        assertEq(policy.resolveName("boomerang-fork-test.eth"), shop);

        // The record moves, and so does what the policy sees.
        address moved = makeAddr("moved");
        IPermissionedResolver(resolver).setAddress(dns, 60, abi.encodePacked(moved));
        assertEq(policy.resolveName("boomerang-fork-test.eth"), moved);
        vm.stopPrank();

        assertEq(policy.resolveName("no-such-name-boomerang.eth"), address(0));
    }
}
