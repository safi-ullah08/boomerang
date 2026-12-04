// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Test, Vm} from "forge-std/Test.sol";
import {KeyRegistry} from "../src/KeyRegistry.sol";
import {Policy} from "../src/Policy.sol";
import {ProtectedToken} from "../src/ProtectedToken.sol";
import {VaultFactory} from "../src/VaultFactory.sol";
import {Vault} from "../src/Vault.sol";
import {IProtectedToken} from "../src/interfaces/IProtectedToken.sol";
import {Budget, PasskeyPublicKey, PaymentStatus} from "../src/interfaces/Types.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockPriceReference} from "./mocks/MockPriceReference.sol";

/// @notice The real KeyRegistry, Policy, VaultFactory, Vault and ProtectedToken together. Only the asset and the
/// price are mocks.
contract IntegrationTest is Test {
    uint64 constant DELAY = 1 days;

    KeyRegistry reg;
    Policy policy;
    VaultFactory factory;
    MockERC20 usdc;
    ProtectedToken bUsdc;

    address owner = makeAddr("owner");
    address agent = makeAddr("agent");
    address seller = makeAddr("seller");
    address stranger = makeAddr("stranger");
    address watcher = makeAddr("watcher");
    uint256[3] rulePks;

    function setUp() public {
        usdc = new MockERC20();
        MockPriceReference price = new MockPriceReference();
        price.setRate(address(usdc), 1e18); // 1 USDC unit counts as 1 USDC unit
        reg = new KeyRegistry(DELAY, 7 days);
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        factory = new VaultFactory(address(price), new address[](0), address(reg), predicted);
        policy = new Policy(address(reg), address(price), address(factory));
        Vault vault = Vault(payable(factory.create(address(usdc))));
        bUsdc = ProtectedToken(vault.token());

        address[] memory ruleKeys = new address[](3);
        for (uint256 i; i < 3; ++i) {
            (ruleKeys[i], rulePks[i]) = makeAddrAndKey(string.concat("rule", vm.toString(i)));
        }
        Vm.Wallet memory pk = vm.createWallet(0xA11CE);
        vm.prank(owner);
        reg.register(PasskeyPublicKey(pk.publicKeyX, pk.publicKeyY), ruleKeys);

        // Agent key, watcher, a 100 USDC/day budget and a trusted seller, all through the rule keys.
        bytes memory addAgent = abi.encode(address(reg), abi.encodeWithSelector(reg.addAgentKey.selector, owner, agent));
        uint256 id = reg.addAgentKey(owner, agent, _quorum(reg.changeDigest(owner, addAgent)));
        bytes memory appoint =
            abi.encode(address(reg), abi.encodeWithSelector(reg.appointWatcher.selector, owner, watcher));
        reg.appointWatcher(owner, watcher, _quorum(reg.changeDigest(owner, appoint)));
        vm.warp(block.timestamp + DELAY);
        reg.execute(id, addAgent);

        Budget memory b;
        b.perWindow = 100e6;
        b.window = 1 days;
        b.expiry = uint64(block.timestamp + 365 days);
        b.canPay = true;
        _loosen(abi.encodeCall(policy.setBudget, (owner, agent, b, new bytes[](0))));
        _loosen(abi.encodeCall(policy.setTrusted, (owner, seller, true, new bytes[](0))));

        // The owner wraps 1000 USDC.
        usdc.mint(owner, 1000e6);
        vm.startPrank(owner);
        usdc.approve(address(vault), 1000e6);
        bUsdc.wrap(1000e6);
        vm.stopPrank();
    }

    function _quorum(bytes32 digest) internal view returns (bytes[] memory s) {
        s = new bytes[](2);
        for (uint256 i; i < 2; ++i) {
            (uint8 v, bytes32 r, bytes32 sig) = vm.sign(rulePks[i], digest);
            s[i] = abi.encodePacked(r, sig, v);
        }
    }

    function _loosen(bytes memory data) internal {
        bytes memory change = abi.encode(address(policy), data);
        uint256 id = reg.proposeLoosening(owner, change, _quorum(reg.changeDigest(owner, change)));
        vm.warp(block.timestamp + DELAY);
        reg.execute(id, change);
    }

    function test_AgentPaysTrustedSeller_Settles() public {
        vm.prank(agent);
        bUsdc.pay(seller, 40e6);
        assertEq(bUsdc.balanceOf(seller), 40e6);
        assertEq(bUsdc.balanceOf(owner), 960e6);
        assertEq(policy.remaining(owner, agent), 60e6);
    }

    function test_AgentPaysStranger_HoldsThenSettlesWithNoTransaction() public {
        vm.prank(agent);
        uint256 id = bUsdc.pay(stranger, 40e6);
        assertEq(bUsdc.balanceOf(stranger), 0);
        assertEq(bUsdc.heldBalanceOf(stranger), 40e6);
        assertEq(uint8(bUsdc.statusOf(id)), uint8(PaymentStatus.Held));

        vm.warp(block.timestamp + 12 hours);
        assertEq(bUsdc.balanceOf(stranger), 40e6);
        assertEq(uint8(bUsdc.statusOf(id)), uint8(PaymentStatus.Settled));
    }

    function test_WatcherCancels_MoneyBackBudgetNot() public {
        vm.prank(agent);
        uint256 id = bUsdc.pay(stranger, 40e6);
        vm.prank(watcher);
        bUsdc.cancel(id);
        assertEq(bUsdc.balanceOf(owner), 1000e6);
        assertEq(bUsdc.heldBalanceOf(stranger), 0);
        assertEq(policy.remaining(owner, agent), 60e6);
    }

    function test_AgentCannotCancel() public {
        vm.prank(agent);
        uint256 id = bUsdc.pay(stranger, 40e6);
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.NotOwnerOrWatcher.selector);
        bUsdc.cancel(id);
    }

    function test_AgentOverBudget_Rejected() public {
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.Rejected.selector);
        bUsdc.pay(seller, 101e6);
    }

    function test_OwnerPayingDirectly_NeedsPasskey() public {
        vm.prank(owner);
        vm.expectRevert(IProtectedToken.Rejected.selector);
        bUsdc.pay(seller, 1e6);
    }

    function test_SellerSpendsSettledTokensFreely() public {
        vm.prank(agent);
        bUsdc.pay(seller, 40e6);
        vm.prank(seller);
        bUsdc.transfer(stranger, 40e6); // a plain holder has no rules
        assertEq(bUsdc.balanceOf(stranger), 40e6);
    }
}
