// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Test, Vm} from "forge-std/Test.sol";
import {KeyRegistry} from "../src/KeyRegistry.sol";
import {Policy} from "../src/Policy.sol";
import {ProtectedToken} from "../src/ProtectedToken.sol";
import {VaultFactory} from "../src/VaultFactory.sol";
import {Vault} from "../src/Vault.sol";
import {IProtectedToken} from "../src/interfaces/IProtectedToken.sol";
import {Budget, PasskeyApproval, PasskeyPublicKey, PaymentStatus} from "../src/interfaces/Types.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockPriceReference} from "./mocks/MockPriceReference.sol";

/// @notice Batch cancel (#8) against the real registry, policy, factory, vault and token.
contract BatchCancelTest is Test {
    uint64 constant DELAY = 1 days;
    uint64 constant HOLD = 12 hours;
    uint256 constant PASSKEY_PK = 0xA11CE;

    KeyRegistry reg;
    Policy policy;
    MockERC20 usdc;
    Vault vault;
    ProtectedToken bUsdc;

    address owner = makeAddr("owner");
    address agent = makeAddr("agent");
    address seller = makeAddr("seller");
    address thief = makeAddr("thief");
    address thief2 = makeAddr("thief2");
    address watcher = makeAddr("watcher");
    uint256[3] rulePks;

    function setUp() public {
        usdc = new MockERC20();
        MockPriceReference price = new MockPriceReference();
        price.setRate(address(usdc), 1e18);
        reg = new KeyRegistry(DELAY, 7 days);
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        VaultFactory factory = new VaultFactory(address(price), new address[](0), address(reg), predicted);
        policy = new Policy(address(reg), address(price), address(factory));
        vault = Vault(payable(factory.create(address(usdc))));
        bUsdc = ProtectedToken(vault.token());

        address[] memory ruleKeys = new address[](3);
        for (uint256 i; i < 3; ++i) {
            (ruleKeys[i], rulePks[i]) = makeAddrAndKey(string.concat("rule", vm.toString(i)));
        }
        Vm.Wallet memory pk = vm.createWallet(PASSKEY_PK);
        vm.prank(owner);
        reg.register(PasskeyPublicKey(pk.publicKeyX, pk.publicKeyY), ruleKeys);

        bytes memory addAgent = abi.encode(address(reg), abi.encodeWithSelector(reg.addAgentKey.selector, owner, agent));
        uint256 id = reg.addAgentKey(owner, agent, _quorum(reg.changeDigest(owner, addAgent)));
        bytes memory appoint =
            abi.encode(address(reg), abi.encodeWithSelector(reg.appointWatcher.selector, owner, watcher));
        reg.appointWatcher(owner, watcher, _quorum(reg.changeDigest(owner, appoint)));
        vm.warp(block.timestamp + DELAY);
        reg.execute(id, addAgent);

        // A budget big enough for a thousand small payments, and one trusted seller.
        Budget memory b;
        b.perWindow = 1_000_000e6;
        b.window = 1 days;
        b.expiry = uint64(block.timestamp + 365 days);
        b.canPay = true;
        _loosen(abi.encodeCall(policy.setBudget, (owner, agent, b, new bytes[](0))));
        _loosen(abi.encodeCall(policy.setTrusted, (owner, seller, true, new bytes[](0))));

        _wrap(owner, 1000e6);
    }

    // ---------------------------------------------------------------- helpers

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

    function _wrap(address who, uint256 amount) internal {
        usdc.mint(who, amount);
        vm.startPrank(who);
        usdc.approve(address(vault), amount);
        bUsdc.wrap(amount);
        vm.stopPrank();
    }

    function _agentPays(address to, uint256 amount) internal returns (uint256 id) {
        vm.prank(agent);
        id = bUsdc.pay(to, amount);
    }

    function _assertBacked() internal view {
        assertEq(bUsdc.totalSupply(), vault.reserves());
        assertEq(usdc.balanceOf(address(vault)), vault.reserves());
    }

    // ---------------------------------------------------------------- cancelSince

    function test_CancelSince_ReversesEverySinceAndRefundsAtOnce() public {
        uint256 before = _agentPays(thief, 10e6); // sent before `since`: not covered
        vm.warp(block.timestamp + 1 hours);
        uint64 since = uint64(block.timestamp);
        uint256 a = _agentPays(thief, 20e6);
        uint256 b = _agentPays(thief2, 30e6);

        vm.prank(watcher);
        vm.expectEmit(address(bUsdc));
        emit IProtectedToken.CancelledSince(owner, since, watcher);
        bUsdc.cancelSince(owner, since);

        assertEq(uint8(bUsdc.statusOf(a)), uint8(PaymentStatus.Cancelled));
        assertEq(uint8(bUsdc.statusOf(b)), uint8(PaymentStatus.Cancelled));
        assertEq(uint8(bUsdc.statusOf(before)), uint8(PaymentStatus.Held));
        assertTrue(bUsdc.paymentOf(a).cancelled);
        assertEq(bUsdc.balanceOf(owner), 1000e6 - 10e6); // 20 + 30 back at once
        assertEq(bUsdc.heldBalanceOf(thief), 10e6);
        assertEq(bUsdc.heldBalanceOf(thief2), 0);

        vm.warp(block.timestamp + HOLD);
        assertEq(bUsdc.balanceOf(thief), 10e6); // only the uncovered payment settles
        assertEq(bUsdc.balanceOf(thief2), 0);
        assertEq(uint8(bUsdc.statusOf(before)), uint8(PaymentStatus.Settled));
        _assertBacked();
    }

    function test_CancelSince_SkipsEndedAndLaterPayments() public {
        uint256 ended = _agentPays(thief, 10e6);
        vm.warp(block.timestamp + HOLD); // its hold is over before the cancel
        vm.prank(owner);
        bUsdc.cancelSince(owner, 0);
        uint256 later = _agentPays(thief, 20e6); // sent after the cancel

        assertEq(uint8(bUsdc.statusOf(ended)), uint8(PaymentStatus.Settled));
        assertEq(uint8(bUsdc.statusOf(later)), uint8(PaymentStatus.Held));
        vm.warp(block.timestamp + HOLD);
        assertEq(bUsdc.balanceOf(thief), 30e6);
    }

    /// @dev A payment in the same block as the cancel, but after it, is not covered: markers use payment ids.
    function test_CancelSince_SameBlockLaterPaymentNotCovered() public {
        uint256 first = _agentPays(thief, 10e6);
        vm.prank(owner);
        bUsdc.cancelSince(owner, uint64(block.timestamp));
        uint256 second = _agentPays(thief, 20e6);
        assertEq(uint8(bUsdc.statusOf(first)), uint8(PaymentStatus.Cancelled));
        assertEq(uint8(bUsdc.statusOf(second)), uint8(PaymentStatus.Held));
    }

    // ---------------------------------------------------------------- cancelTo

    function test_CancelTo_OnlyThatReceiver() public {
        uint256 a = _agentPays(thief, 20e6);
        uint256 b = _agentPays(thief2, 30e6);
        vm.prank(watcher);
        vm.expectEmit(address(bUsdc));
        emit IProtectedToken.CancelledTo(owner, thief, watcher);
        bUsdc.cancelTo(owner, thief);

        assertEq(uint8(bUsdc.statusOf(a)), uint8(PaymentStatus.Cancelled));
        assertEq(uint8(bUsdc.statusOf(b)), uint8(PaymentStatus.Held));
        assertEq(bUsdc.balanceOf(owner), 1000e6 - 30e6);
        vm.warp(block.timestamp + HOLD);
        assertEq(bUsdc.balanceOf(thief), 0);
        assertEq(bUsdc.balanceOf(thief2), 30e6);
        _assertBacked();
    }

    // ---------------------------------------------------------------- who may call

    function test_Callers() public {
        _agentPays(thief, 10e6);
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.NotOwnerOrWatcher.selector);
        bUsdc.cancelSince(owner, 0);
        vm.prank(thief);
        vm.expectRevert(IProtectedToken.NotOwnerOrWatcher.selector);
        bUsdc.cancelTo(owner, thief);
        vm.prank(owner);
        bUsdc.cancelTo(owner, thief); // the owner's own account may
        vm.prank(watcher);
        bUsdc.cancelSince(owner, 0); // and so may its watcher
    }

    // ---------------------------------------------------------------- accounting

    /// @dev The refund becomes spendable on the sender's next spend; the budget is not given back.
    function test_RefundIsSpendable() public {
        // Send nearly everything to the thief, then cancel: the agent can spend it again.
        for (uint256 i; i < 10; ++i) {
            _agentPays(thief, 100e6);
        }
        uint256 remainingBefore = policy.remaining(owner, agent);
        vm.prank(watcher);
        bUsdc.cancelSince(owner, 0);
        assertEq(policy.remaining(owner, agent), remainingBefore); // money back, budget not

        _agentPays(seller, 1000e6); // only possible if the sweep refunded all 1000
        assertEq(bUsdc.balanceOf(seller), 1000e6);
        assertEq(bUsdc.balanceOf(owner), 0);
        _assertBacked();
    }

    function test_NoDoubleRefund() public {
        uint256 a = _agentPays(thief, 20e6);
        _agentPays(thief, 30e6);

        vm.prank(owner);
        bUsdc.cancel(a); // single cancel first
        vm.prank(watcher);
        bUsdc.cancelSince(owner, 0); // then a batch over the same payment
        vm.prank(watcher);
        bUsdc.cancelTo(owner, thief); // and an overlapping one
        assertEq(bUsdc.balanceOf(owner), 1000e6);

        vm.prank(owner);
        vm.expectRevert(IProtectedToken.AlreadyCancelled.selector);
        bUsdc.cancel(a);

        _agentPays(seller, 1000e6); // sweep, then spend everything: exactly 1000 is there
        assertEq(bUsdc.balanceOf(owner), 0);
        _assertBacked();
    }

    function test_SingleCancelAfterBatch_Reverts() public {
        uint256 a = _agentPays(thief, 20e6);
        vm.prank(watcher);
        bUsdc.cancelSince(owner, 0);
        vm.prank(owner);
        vm.expectRevert(IProtectedToken.AlreadyCancelled.selector);
        bUsdc.cancel(a);
    }

    /// @dev Whatever the receiver does, a covered payment never becomes theirs.
    function test_ReceiverCannotDodge() public {
        _agentPays(thief, 40e6);
        vm.prank(watcher);
        bUsdc.cancelTo(owner, thief);

        vm.prank(thief);
        vm.expectRevert(IProtectedToken.InsufficientSettled.selector);
        bUsdc.transfer(thief2, 40e6);

        vm.warp(block.timestamp + HOLD);
        vm.prank(thief);
        vm.expectRevert(IProtectedToken.InsufficientSettled.selector);
        bUsdc.transfer(thief2, 1);
        vm.prank(thief);
        vm.expectRevert(IProtectedToken.InsufficientSettled.selector);
        bUsdc.requestUnwrap(40e6, 0, 0, "");
        assertEq(bUsdc.balanceOf(thief), 0);
    }

    // ---------------------------------------------------------------- passkey-approved payments (#9)

    function _approvedPay(address to, uint256 amount, uint256 nonce) internal returns (uint256) {
        uint64 deadline = uint64(block.timestamp + 1 hours);
        bytes32 digest =
            bUsdc.passkeyApprovalDigest(PasskeyApproval(owner, address(bUsdc), to, amount, nonce, deadline));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(PASSKEY_PK, digest);
        vm.prank(agent);
        return bUsdc.payApproved(to, amount, nonce, deadline, abi.encodePacked(r, s, v));
    }

    function test_WatcherBatchSkipsPasskeyApproved_OwnerBatchDoesNot() public {
        uint256 approved = _approvedPay(thief, 20e6, 1);
        uint256 plain = _agentPays(thief, 30e6);

        vm.prank(watcher);
        bUsdc.cancelSince(owner, 0);
        assertEq(uint8(bUsdc.statusOf(approved)), uint8(PaymentStatus.Held));
        assertEq(uint8(bUsdc.statusOf(plain)), uint8(PaymentStatus.Cancelled));

        vm.prank(owner);
        bUsdc.cancelTo(owner, thief);
        assertEq(uint8(bUsdc.statusOf(approved)), uint8(PaymentStatus.Cancelled));
        assertEq(bUsdc.balanceOf(owner), 1000e6);
    }

    // ---------------------------------------------------------------- cost

    /// @dev The call costs about the same for a thousand payments as for one.
    function test_Gas_FlatFor1And1000() public {
        _agentPays(thief, 1);
        vm.prank(watcher);
        uint256 g = gasleft();
        bUsdc.cancelSince(owner, 0);
        uint256 one = g - gasleft();

        vm.warp(block.timestamp + 1);
        for (uint256 i; i < 1000; ++i) {
            _agentPays(thief, 1);
        }
        vm.prank(watcher);
        g = gasleft();
        bUsdc.cancelTo(owner, thief);
        uint256 thousand = g - gasleft();

        emit log_named_uint("gas, 1 payment", one);
        emit log_named_uint("gas, 1000 payments", thousand);
        assertLt(thousand, one + 5000); // same order: one marker either way
        assertEq(bUsdc.heldBalanceOf(thief), 0);
        assertEq(bUsdc.balanceOf(owner), 1000e6);
    }

    // ---------------------------------------------------------------- the refund sweep

    /// @dev With many payments in hold, the refund shows in the balance at once and is made spendable in steps.
    function test_Sweep_PaginatedRefund() public {
        for (uint256 i; i < 100; ++i) {
            _agentPays(thief, 10e6);
        }
        vm.prank(watcher);
        bUsdc.cancelTo(owner, thief);
        assertEq(bUsdc.balanceOf(owner), 1000e6);

        // One spend sweeps only a few: the full amount is not spendable yet.
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.InsufficientSettled.selector);
        bUsdc.pay(seller, 1000e6);

        bUsdc.sweep(owner, 40); // anyone can call it
        bUsdc.sweep(owner, 40);
        _agentPays(seller, 1000e6); // the last steps happen inside this spend
        assertEq(bUsdc.balanceOf(seller), 1000e6);
        _assertBacked();
    }

    /// @dev A marker made while a refund pass is running is still applied to the payments already scanned.
    function test_Sweep_MarkerDuringPass() public {
        for (uint256 i; i < 60; ++i) {
            _agentPays(i % 2 == 0 ? thief : thief2, 10e6);
        }
        vm.prank(watcher);
        bUsdc.cancelTo(owner, thief); // covers the even ones
        bUsdc.sweep(owner, 30); // half a pass
        vm.prank(watcher);
        bUsdc.cancelTo(owner, thief2); // covers the odd ones, including those already scanned
        bUsdc.sweep(owner, 1000);
        bUsdc.sweep(owner, 1000);

        assertEq(bUsdc.balanceOf(owner), 1000e6);
        _agentPays(seller, 1000e6); // all 600 refunded and spendable
        vm.warp(block.timestamp + HOLD);
        assertEq(bUsdc.balanceOf(thief) + bUsdc.balanceOf(thief2), 0);
        _assertBacked();
    }
}
