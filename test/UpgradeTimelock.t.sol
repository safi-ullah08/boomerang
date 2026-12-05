// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Test, Vm} from "forge-std/Test.sol";
import {KeyRegistry} from "../src/KeyRegistry.sol";
import {Policy} from "../src/Policy.sol";
import {ProtectedToken} from "../src/ProtectedToken.sol";
import {UpgradeTimelock} from "../src/UpgradeTimelock.sol";
import {VaultFactory} from "../src/VaultFactory.sol";
import {Vault} from "../src/Vault.sol";
import {IUpgradeTimelock} from "../src/interfaces/IUpgradeTimelock.sol";
import {
    Action,
    Decision,
    HeldPayment,
    PasskeyApproval,
    PasskeyPublicKey,
    PaymentStatus
} from "../src/interfaces/Types.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockPriceReference} from "./mocks/MockPriceReference.sol";

/// @notice A policy that answers yes to everything, settles at once and waits for nothing: the worst an upgrade could
/// install.
contract AnythingPolicy {
    function check(Action calldata) external pure returns (Decision) {
        return Decision.Settle;
    }

    function spend(Action calldata) external pure returns (Decision) {
        return Decision.Settle;
    }

    function holdLengthOf(address) external pure returns (uint64) {
        return 0;
    }

    function unwrapDelay() external pure returns (uint64) {
        return 0;
    }
}

/// @notice The UpgradeTimelock (#21) in front of the real Policy, VaultFactory, Vault and ProtectedToken.
contract UpgradeTimelockTest is Test {
    uint64 constant DELAY = 2 days;

    UpgradeTimelock timelock;
    KeyRegistry reg;
    Policy policy;
    MockERC20 usdc;
    Vault vault;
    ProtectedToken bUsdc;
    Vault ethVault;
    ProtectedToken bEth;
    address next = address(new AnythingPolicy());

    uint256[3] pks;
    address[] signers;
    address alice = makeAddr("alice");
    address stranger = makeAddr("stranger");

    function setUp() public {
        usdc = new MockERC20();
        MockPriceReference price = new MockPriceReference();
        price.setRate(address(usdc), 1e18);
        reg = new KeyRegistry(1 days, 7 days);

        // Signers sorted ascending, the order queue() expects.
        for (uint256 i; i < 3; ++i) {
            pks[i] = uint256(keccak256(abi.encode("signer", i)));
        }
        for (uint256 i; i < 3; ++i) {
            for (uint256 j = i + 1; j < 3; ++j) {
                if (vm.addr(pks[j]) < vm.addr(pks[i])) (pks[i], pks[j]) = (pks[j], pks[i]);
            }
        }
        for (uint256 i; i < 3; ++i) {
            signers.push(vm.addr(pks[i]));
        }

        // Factory, then policy, then the timelock the factory's tokens ask.
        uint256 n = vm.getNonce(address(this));
        VaultFactory factory = new VaultFactory(
            address(price), new address[](0), address(reg), vm.computeCreateAddress(address(this), n + 2)
        );
        policy = new Policy(address(reg), address(price), address(factory));
        timelock = new UpgradeTimelock(address(policy), signers, 2, DELAY);
        vault = Vault(payable(factory.create(address(usdc))));
        bUsdc = ProtectedToken(vault.token());
        ethVault = Vault(payable(factory.create(address(0))));
        bEth = ProtectedToken(ethVault.token());

        usdc.mint(alice, 1000e6);
        vm.deal(alice, 5 ether);
        vm.startPrank(alice);
        usdc.approve(address(vault), type(uint256).max);
        bUsdc.wrap(1000e6);
        bEth.wrap{value: 5 ether}(5 ether);
        vm.stopPrank();
    }

    function _sigs(address newPolicy, uint256[] memory who) internal view returns (bytes[] memory s) {
        bytes32 digest = timelock.upgradeDigest(newPolicy);
        s = new bytes[](who.length);
        for (uint256 i; i < who.length; ++i) {
            (uint8 v, bytes32 r, bytes32 ss) = vm.sign(pks[who[i]], digest);
            s[i] = abi.encodePacked(r, ss, v);
        }
    }

    function _two() internal pure returns (uint256[] memory w) {
        w = new uint256[](2);
        (w[0], w[1]) = (0, 1);
    }

    function _upgrade(address newPolicy) internal {
        timelock.queue(newPolicy, _sigs(newPolicy, _two()));
        vm.warp(block.timestamp + DELAY);
        timelock.execute();
    }

    // ---------------------------------------------------------------- constructor

    function test_RefusesAThresholdOfOneOrMoreThanTheSigners() public {
        vm.expectRevert(UpgradeTimelock.BadSigners.selector);
        new UpgradeTimelock(address(policy), signers, 1, DELAY);
        vm.expectRevert(UpgradeTimelock.BadSigners.selector);
        new UpgradeTimelock(address(policy), signers, 4, DELAY);
    }

    function test_RefusesADuplicateSigner() public {
        address[] memory dup = new address[](2);
        (dup[0], dup[1]) = (signers[0], signers[0]);
        vm.expectRevert(UpgradeTimelock.BadSigners.selector);
        new UpgradeTimelock(address(policy), dup, 2, DELAY);
    }

    // ---------------------------------------------------------------- queue

    function test_TokensAskTheTimelocksPolicy() public view {
        assertEq(address(bUsdc.policy()), address(policy));
        assertEq(bUsdc.policySource(), address(timelock));
    }

    function test_QueueEmitsTheNewPolicyAndWhenItCanRun() public {
        vm.expectEmit(address(timelock));
        emit IUpgradeTimelock.UpgradeQueued(next, uint64(block.timestamp) + DELAY);
        timelock.queue(next, _sigs(next, _two()));
        assertEq(timelock.queued().newPolicy, next);
        assertEq(address(bUsdc.policy()), address(policy), "nothing changes until execute");
    }

    function test_OneCompromisedSignerCannotQueue() public {
        bytes[] memory one = _sigs(next, new uint256[](1));
        vm.expectRevert(IUpgradeTimelock.BelowThreshold.selector);
        timelock.queue(next, one);

        // The same signature twice does not count as two signers.
        bytes[] memory twice = _sigs(next, new uint256[](2));
        vm.expectRevert(IUpgradeTimelock.BelowThreshold.selector);
        timelock.queue(next, twice);
    }

    function test_AStrangerSignatureDoesNotCount() public {
        bytes[] memory s = _sigs(next, _two());
        (uint8 v, bytes32 r, bytes32 ss) = vm.sign(0xBAD, timelock.upgradeDigest(next));
        s[1] = abi.encodePacked(r, ss, v);
        vm.expectRevert(IUpgradeTimelock.BelowThreshold.selector);
        timelock.queue(next, s);
    }

    function test_SignaturesQueueOnce() public {
        bytes[] memory s = _sigs(next, _two());
        timelock.queue(next, s);
        vm.expectRevert(IUpgradeTimelock.BelowThreshold.selector);
        timelock.queue(next, s);
    }

    function test_SignaturesForOnePolicyDoNotQueueAnother() public {
        bytes[] memory s = _sigs(next, _two());
        vm.expectRevert(IUpgradeTimelock.BelowThreshold.selector);
        timelock.queue(address(0xdead), s);
    }

    // ---------------------------------------------------------------- execute

    function test_ExecuteWaitsOutTheDelay() public {
        timelock.queue(next, _sigs(next, _two()));
        vm.warp(block.timestamp + DELAY - 1);
        vm.expectRevert(IUpgradeTimelock.UpgradeNotReady.selector);
        timelock.execute();
        vm.warp(block.timestamp + 1);
        timelock.execute();
        assertEq(timelock.policy(), next);
        assertEq(address(bUsdc.policy()), next);
        assertEq(address(bEth.policy()), next);
    }

    function test_ExecuteNeedsSomethingQueuedAndRunsOnce() public {
        vm.expectRevert(IUpgradeTimelock.NothingQueued.selector);
        timelock.execute();
        _upgrade(next);
        vm.expectRevert(IUpgradeTimelock.NothingQueued.selector);
        timelock.execute();
    }

    // ---------------------------------------------------------------- limits

    /// A payment held under the old policy keeps its hold and its terms: the new policy waits for nothing, but this
    /// payment still ends when it was set to, and can still be cancelled until then.
    function test_AHeldPaymentKeepsItsTermsAcrossAnUpgrade() public {
        // A registered owner's payment to a stranger is held, even with the passkey; a plain holder's settles.
        address[] memory ruleKeys = new address[](3);
        for (uint256 i; i < 3; ++i) {
            ruleKeys[i] = makeAddr(string.concat("rule", vm.toString(i)));
        }
        Vm.Wallet memory passkey = vm.createWallet(0xA11CE);
        vm.prank(alice);
        reg.register(PasskeyPublicKey(passkey.publicKeyX, passkey.publicKeyY), ruleKeys);
        // Sent while the upgrade is queued, an hour before it can run.
        timelock.queue(next, _sigs(next, _two()));
        vm.warp(block.timestamp + DELAY - 1 hours);
        uint64 deadline = uint64(block.timestamp + 1 hours);
        bytes32 digest =
            bUsdc.passkeyApprovalDigest(PasskeyApproval(alice, address(bUsdc), stranger, 100e6, 1, deadline));
        (uint8 v, bytes32 r, bytes32 ss) = vm.sign(0xA11CE, digest);
        vm.prank(alice);
        uint256 id = bUsdc.payApproved(stranger, 100e6, 1, deadline, abi.encodePacked(r, ss, v));
        assertEq(uint8(bUsdc.statusOf(id)), uint8(PaymentStatus.Held));
        HeldPayment memory before = bUsdc.paymentOf(id);

        vm.warp(block.timestamp + 1 hours);
        timelock.execute();
        assertEq(address(bUsdc.policy()), next);

        HeldPayment memory afterwards = bUsdc.paymentOf(id);
        assertEq(afterwards.endsAt, before.endsAt);
        assertEq(afterwards.terms.policy, address(policy));
        assertEq(afterwards.terms.holdLength, before.terms.holdLength);
        assertEq(uint8(bUsdc.statusOf(id)), uint8(PaymentStatus.Held));
        vm.prank(alice);
        bUsdc.cancel(id);
        assertEq(bUsdc.balanceOf(alice), 1000e6);
    }

    /// Invariant 9: after an upgrade to a policy that answers anything, protected supply still equals the asset in
    /// each vault. A hostile policy can let a key spend what it should not; it cannot mint or unback a token.
    function test_HostilePolicyCannotUnbackTheTokens() public {
        _upgrade(next);

        vm.startPrank(alice);
        bUsdc.pay(stranger, 300e6);
        bEth.pay(stranger, 1 ether);
        bUsdc.requestUnwrap(200e6, 0, 0, "");
        bUsdc.finishUnwrap();
        vm.stopPrank();
        vm.startPrank(stranger);
        bEth.requestUnwrap(1 ether, 0, 0, "");
        bEth.finishUnwrap();
        vm.stopPrank();

        assertEq(bUsdc.totalSupply(), usdc.balanceOf(address(vault)));
        assertEq(bEth.totalSupply(), address(ethVault).balance);
        assertEq(bUsdc.totalSupply(), 800e6);
        assertEq(bEth.totalSupply(), 4 ether);
        assertEq(usdc.balanceOf(alice), 200e6);
        assertEq(stranger.balance, 1 ether);
    }
}
