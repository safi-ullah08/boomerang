// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {ProtectedToken} from "../src/ProtectedToken.sol";
import {Vault} from "../src/Vault.sol";
import {VaultFactory} from "../src/VaultFactory.sol";
import {IProtectedToken} from "../src/interfaces/IProtectedToken.sol";
import {IVault} from "../src/interfaces/IVault.sol";
import {Action, ActionKind, Decision, HeldPayment, PaymentStatus} from "../src/interfaces/Types.sol";
import {MockPolicy} from "./mocks/MockPolicy.sol";
import {MockKeyRegistry} from "./mocks/MockKeyRegistry.sol";

/// @dev An ERC-20 with metadata: symbol "USDC", 6 decimals, open minting.
contract MockUSDC {
    string public constant symbol = "USDC";
    uint8 public constant decimals = 6;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

abstract contract TokenSetup is Test {
    MockUSDC usdc;
    MockPolicy policy;
    MockKeyRegistry registry;
    VaultFactory factory;
    Vault vault;
    ProtectedToken token; // bUSDC
    Vault ethVault;
    ProtectedToken bEth;

    address owner = makeAddr("owner");
    address agent = makeAddr("agent");
    address seller = makeAddr("seller");
    address watcher = makeAddr("watcher");

    function setUp() public virtual {
        usdc = new MockUSDC();
        policy = new MockPolicy();
        registry = new MockKeyRegistry();
        factory = new VaultFactory(address(0), new address[](0), address(registry), address(policy));
        vault = Vault(payable(factory.create(address(usdc))));
        token = ProtectedToken(vault.token());
        ethVault = Vault(payable(factory.create(address(0))));
        bEth = ProtectedToken(ethVault.token());
        registry.setAgentKey(owner, agent);
        registry.setWatcher(owner, watcher, true);
    }

    function _wrap(address who, uint256 amount) internal {
        usdc.mint(who, amount);
        vm.startPrank(who);
        usdc.approve(address(vault), amount);
        token.wrap(amount);
        vm.stopPrank();
    }

    /// @dev The agent pays `amount` from the owner's balance, held for `holdLength`.
    function _payHeld(uint256 amount, uint64 holdLength) internal returns (uint256 id) {
        policy.set(Decision.Hold, holdLength);
        vm.prank(agent);
        id = token.pay(seller, amount);
    }

    /// @dev Invariant 1: protected supply == reserves == asset held.
    function _assertBacked() internal view {
        assertEq(token.totalSupply(), vault.reserves(), "supply != reserves");
        assertEq(usdc.balanceOf(address(vault)), vault.reserves(), "held != reserves");
    }
}

contract ProtectedTokenTest is TokenSetup {
    // ---------------------------------------------------------------- deployment

    function test_Factory_DeploysAndBindsToken() public view {
        assertEq(token.vault(), address(vault));
        assertEq(token.asset(), address(usdc));
        assertEq(address(token.registry()), address(registry));
        assertEq(address(token.policy()), address(policy));
        assertEq(bEth.vault(), address(ethVault));
        assertEq(bEth.asset(), address(0));
    }

    function test_Metadata() public {
        assertEq(token.symbol(), "bUSDC");
        assertEq(token.name(), "Boomerang USDC");
        assertEq(token.decimals(), 6);
        assertEq(bEth.symbol(), "bETH");
        assertEq(bEth.name(), "Boomerang ETH");
        assertEq(bEth.decimals(), 18);

        // An asset with no metadata falls back.
        ProtectedToken bare = ProtectedToken(Vault(payable(factory.create(makeAddr("bare")))).token());
        assertEq(bare.symbol(), "bTOKEN");
        assertEq(bare.name(), "Boomerang TOKEN");
        assertEq(bare.decimals(), 18);
    }

    // ---------------------------------------------------------------- wrap

    function test_Wrap_CreditsSettled() public {
        usdc.mint(owner, 100e6);
        vm.startPrank(owner);
        usdc.approve(address(vault), 100e6);
        vm.expectEmit(address(token));
        emit IProtectedToken.Transfer(address(0), owner, 100e6);
        vm.expectEmit(address(token));
        emit IProtectedToken.Wrapped(owner, 100e6);
        assertEq(token.wrap(100e6), 100e6);
        vm.stopPrank();
        assertEq(token.balanceOf(owner), 100e6);
        assertEq(token.heldBalanceOf(owner), 0);
        assertEq(token.totalSupply(), 100e6);
        _assertBacked();
    }

    function test_Wrap_NativeEth() public {
        vm.deal(owner, 1e18);
        vm.prank(owner);
        bEth.wrap{value: 1e18}(1e18);
        assertEq(bEth.balanceOf(owner), 1e18);
        assertEq(bEth.totalSupply(), address(ethVault).balance);
    }

    function test_Wrap_RevertsWhenEthSentToErc20() public {
        vm.deal(owner, 1);
        vm.prank(owner);
        vm.expectRevert(IVault.TransferFailed.selector);
        token.wrap{value: 1}(0);
    }

    // ---------------------------------------------------------------- pay

    function test_Pay_AgentSpendsOwnersBalanceAndSettles() public {
        _wrap(owner, 100e6);
        vm.expectEmit(address(token));
        emit IProtectedToken.Transfer(owner, seller, 30e6);
        vm.expectEmit(address(token));
        emit IProtectedToken.PaymentSettled(1, owner, seller, 30e6);
        vm.prank(agent);
        uint256 id = token.pay(seller, 30e6);

        assertEq(id, 1);
        assertEq(token.balanceOf(owner), 70e6);
        assertEq(token.balanceOf(seller), 30e6);
        assertEq(token.balanceOf(agent), 0);
        assertEq(uint8(token.statusOf(id)), uint8(PaymentStatus.Settled));

        Action memory a = policy.lastAction();
        assertEq(uint8(a.kind), uint8(ActionKind.Pay));
        assertEq(a.key, agent);
        assertEq(a.owner, owner);
        assertEq(a.recipient, seller);
        assertEq(a.asset, address(usdc));
        assertEq(a.amount, 30e6);
        assertEq(a.assetOut, address(0));
        assertFalse(a.passkeyApproved);
        _assertBacked();
    }

    function test_Pay_PlainHolderSpendsItsOwnBalance() public {
        _wrap(seller, 10e6);
        vm.prank(seller);
        token.pay(owner, 4e6);
        Action memory a = policy.lastAction();
        assertEq(a.key, seller);
        assertEq(a.owner, seller);
        assertEq(token.balanceOf(seller), 6e6);
        assertEq(token.balanceOf(owner), 4e6);
    }

    function test_Pay_RevertsWhenRejected() public {
        _wrap(owner, 100e6);
        policy.set(Decision.Reject, 0);
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.Rejected.selector);
        token.pay(seller, 1e6);
    }

    function test_Pay_RevertsAboveSettled() public {
        _wrap(owner, 100e6);
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.InsufficientSettled.selector);
        token.pay(seller, 100e6 + 1);
    }

    function test_Pay_HoldCreditsHeldBalance() public {
        _wrap(owner, 100e6);
        policy.set(Decision.Hold, 1 hours);
        vm.expectEmit(address(token));
        emit IProtectedToken.PaymentHeld(1, owner, seller, 30e6, uint64(block.timestamp + 1 hours));
        vm.prank(agent);
        uint256 id = token.pay(seller, 30e6);

        assertEq(token.balanceOf(owner), 70e6);
        assertEq(token.balanceOf(seller), 0);
        assertEq(token.heldBalanceOf(seller), 30e6);
        assertEq(uint8(token.statusOf(id)), uint8(PaymentStatus.Held));

        HeldPayment memory p = token.paymentOf(id);
        assertEq(p.sender, owner);
        assertEq(p.receiver, seller);
        assertEq(p.amount, 30e6);
        assertEq(p.sentAt, block.timestamp);
        assertEq(p.endsAt, block.timestamp + 1 hours);
        assertEq(p.terms.holdLength, 1 hours);
        assertEq(p.terms.policy, address(policy));
        assertFalse(p.cancelled);
        _assertBacked();
    }

    /// @dev Pull settlement: when the hold ends the amount counts as settled, with no transaction.
    function test_Pay_HoldSettlesByItselfWhenItEnds() public {
        _wrap(owner, 100e6);
        uint256 id = _payHeld(30e6, 1 hours);
        vm.warp(block.timestamp + 1 hours - 1);
        assertEq(token.balanceOf(seller), 0);
        vm.warp(block.timestamp + 1);
        assertEq(token.balanceOf(seller), 30e6);
        assertEq(token.heldBalanceOf(seller), 0);
        assertEq(uint8(token.statusOf(id)), uint8(PaymentStatus.Settled));

        // Once settled, it is the seller's to spend under its own rules.
        policy.set(Decision.Settle, 0);
        vm.prank(seller);
        token.pay(owner, 30e6);
        assertEq(token.balanceOf(seller), 0);
        assertEq(token.balanceOf(owner), 100e6);
    }

    /// @dev A payment keeps the terms it was sent under.
    function test_Pay_HoldKeepsItsTerms() public {
        _wrap(owner, 100e6);
        uint256 id = _payHeld(30e6, 1 hours);
        policy.set(Decision.Hold, 30 days);
        assertEq(token.paymentOf(id).endsAt, block.timestamp + 1 hours);
        vm.warp(block.timestamp + 1 hours);
        assertEq(uint8(token.statusOf(id)), uint8(PaymentStatus.Settled));
    }

    function test_Transfer_IsPay() public {
        _wrap(owner, 100e6);
        vm.prank(agent);
        assertTrue(token.transfer(seller, 30e6));
        assertEq(policy.spendCalls(), 1);
        assertEq(policy.lastAction().owner, owner);
        assertEq(token.balanceOf(seller), 30e6);

        policy.set(Decision.Reject, 0);
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.Rejected.selector);
        // forge-lint: disable-next-line(erc20-unchecked-transfer)
        token.transfer(seller, 1);
    }

    function test_Pay_FoldsEndedHoldsBeforeSpending() public {
        _wrap(owner, 100e6);
        _payHeld(10e6, 1 hours); // ends
        uint256 cancelled = _payHeld(20e6, 1 hours); // cancelled
        _payHeld(30e6, 3 hours); // still held at the end
        vm.prank(owner);
        token.cancel(cancelled);
        vm.warp(block.timestamp + 2 hours);
        assertEq(token.balanceOf(seller), 10e6);
        assertEq(token.heldBalanceOf(seller), 30e6);

        policy.set(Decision.Settle, 0);
        vm.startPrank(seller);
        vm.expectRevert(IProtectedToken.InsufficientSettled.selector);
        token.pay(owner, 10e6 + 1);
        token.pay(owner, 10e6);
        vm.stopPrank();
        assertEq(token.balanceOf(seller), 0);
        assertEq(token.heldBalanceOf(seller), 30e6);
        vm.warp(block.timestamp + 1 hours);
        assertEq(token.balanceOf(seller), 30e6);
    }

    // ---------------------------------------------------------------- invariant 5: held tokens cannot move

    function test_Held_CannotBeTransferredOrUnwrapped() public {
        _wrap(owner, 100e6);
        _payHeld(30e6, 1 hours);
        policy.set(Decision.Settle, 0);
        vm.startPrank(seller);
        vm.expectRevert(IProtectedToken.InsufficientSettled.selector);
        token.pay(makeAddr("fence"), 1);
        vm.expectRevert(IProtectedToken.InsufficientSettled.selector);
        // forge-lint: disable-next-line(erc20-unchecked-transfer)
        token.transfer(makeAddr("fence"), 1);
        // ponytail: #7 builds unwrap; it must keep refusing held tokens.
        vm.expectRevert(ProtectedToken.NotBuilt.selector);
        token.requestUnwrap(1, 0, 0, "");
        vm.stopPrank();
    }

    function testFuzz_Held_CannotBeSpentBeforeHoldEnds(uint256 amount, uint64 holdLength, uint256 elapsed) public {
        amount = bound(amount, 1, 1e30);
        holdLength = uint64(bound(holdLength, 1, 365 days));
        elapsed = bound(elapsed, 0, holdLength - 1);
        _wrap(owner, amount);
        _payHeld(amount, holdLength);
        vm.warp(block.timestamp + elapsed);
        policy.set(Decision.Settle, 0);
        vm.prank(seller);
        vm.expectRevert(IProtectedToken.InsufficientSettled.selector);
        token.pay(owner, 1);
    }

    // ---------------------------------------------------------------- cancel (invariant 6)

    function test_Cancel_ByOwnerReturnsFullAmountNotBudget() public {
        _wrap(owner, 100e6);
        uint256 id = _payHeld(30e6, 1 hours);
        uint256 spent = policy.spent(agent);
        uint256 calls = policy.spendCalls();

        vm.expectEmit(address(token));
        emit IProtectedToken.PaymentCancelled(id, owner, seller, 30e6, owner);
        vm.prank(owner);
        token.cancel(id);

        assertEq(token.balanceOf(owner), 100e6);
        assertEq(token.heldBalanceOf(seller), 0);
        assertEq(token.balanceOf(seller), 0);
        assertEq(uint8(token.statusOf(id)), uint8(PaymentStatus.Cancelled));
        assertTrue(token.paymentOf(id).cancelled);
        // The policy is never told, so the amount stays counted against the budget.
        assertEq(policy.spent(agent), spent);
        assertEq(policy.spendCalls(), calls);
        vm.warp(block.timestamp + 1 hours);
        assertEq(token.balanceOf(seller), 0);
        _assertBacked();
    }

    function test_Cancel_ByWatcher() public {
        _wrap(owner, 100e6);
        uint256 id = _payHeld(30e6, 1 hours);
        vm.prank(watcher);
        token.cancel(id);
        assertEq(token.balanceOf(owner), 100e6);
    }

    function test_Cancel_RevertsForAgentKeyAndReceiver() public {
        _wrap(owner, 100e6);
        uint256 id = _payHeld(30e6, 1 hours);
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.NotOwnerOrWatcher.selector);
        token.cancel(id);
        vm.prank(seller);
        vm.expectRevert(IProtectedToken.NotOwnerOrWatcher.selector);
        token.cancel(id);
    }

    function testFuzz_Cancel_OnlyOwnerOrWatcher(address caller) public {
        vm.assume(caller != owner && caller != watcher);
        _wrap(owner, 100e6);
        uint256 id = _payHeld(30e6, 1 hours);
        vm.prank(caller);
        vm.expectRevert(IProtectedToken.NotOwnerOrWatcher.selector);
        token.cancel(id);
    }

    function testFuzz_Cancel_DuringHoldReturnsFullAfterFails(uint256 amount, uint64 holdLength, uint256 elapsed)
        public
    {
        amount = bound(amount, 1, 1e30);
        holdLength = uint64(bound(holdLength, 1, 365 days));
        elapsed = bound(elapsed, 0, 2 * uint256(holdLength));
        _wrap(owner, amount);
        uint256 id = _payHeld(amount, holdLength);
        vm.warp(block.timestamp + elapsed);
        vm.prank(owner);
        if (elapsed < holdLength) {
            token.cancel(id);
            assertEq(token.balanceOf(owner), amount);
            assertEq(token.balanceOf(seller) + token.heldBalanceOf(seller), 0);
        } else {
            vm.expectRevert(IProtectedToken.HoldEnded.selector);
            token.cancel(id);
            assertEq(token.balanceOf(owner), 0);
            assertEq(token.balanceOf(seller), amount);
        }
    }

    function test_Cancel_RevertsForSettledPayment() public {
        _wrap(owner, 100e6);
        vm.prank(agent);
        uint256 id = token.pay(seller, 30e6);
        vm.prank(owner);
        vm.expectRevert(IProtectedToken.HoldEnded.selector);
        token.cancel(id);
    }

    function test_Cancel_RevertsWhenCancelledOrUnknown() public {
        _wrap(owner, 100e6);
        uint256 id = _payHeld(30e6, 1 hours);
        vm.startPrank(owner);
        token.cancel(id);
        vm.expectRevert(IProtectedToken.AlreadyCancelled.selector);
        token.cancel(id);
        vm.expectRevert(IProtectedToken.UnknownPayment.selector);
        token.cancel(id + 1);
        vm.stopPrank();
        assertEq(uint8(token.statusOf(id + 1)), uint8(PaymentStatus.None));
    }

    // ---------------------------------------------------------------- invariant 14: no approvals

    function testFuzz_ApproveAndPermitAlwaysRevert(address caller, address spender, uint256 amount) public {
        vm.startPrank(caller);
        vm.expectRevert(IProtectedToken.ApprovalsDisabled.selector);
        token.approve(spender, amount);
        vm.expectRevert(IProtectedToken.ApprovalsDisabled.selector);
        token.permit(caller, spender, amount, type(uint256).max, 27, bytes32(0), bytes32(0));
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- swaps

    function test_MintForSwap_CreditsSettledFromVault() public {
        usdc.mint(address(vault), 5e6); // the asset arrived first, as in a swap
        vm.prank(address(ethVault)); // another factory vault asks this vault to credit
        assertEq(vault.receiveFor(owner), 5e6);
        assertEq(token.balanceOf(owner), 5e6);
        _assertBacked();
    }

    function testFuzz_MintForSwap_OnlyVault(address caller) public {
        vm.assume(caller != address(vault));
        vm.prank(caller);
        vm.expectRevert(IVault.NotVault.selector);
        token.mintForSwap(caller, 1);
    }

    // ---------------------------------------------------------------- later issues

    function test_LaterIssuesRevert() public {
        vm.expectRevert(ProtectedToken.NotBuilt.selector);
        token.payApproved(seller, 1, 0, 0, "");
        vm.expectRevert(ProtectedToken.NotBuilt.selector);
        token.cancelSince(owner, 0);
        vm.expectRevert(ProtectedToken.NotBuilt.selector);
        token.cancelTo(owner, seller);
        vm.expectRevert(ProtectedToken.NotBuilt.selector);
        token.swap(address(0), 1);
        vm.expectRevert(ProtectedToken.NotBuilt.selector);
        token.burnForSwap(owner, 1);
        vm.expectRevert(ProtectedToken.NotBuilt.selector);
        token.finishUnwrap();
        vm.expectRevert(ProtectedToken.NotBuilt.selector);
        token.cancelUnwrap(owner);
    }
}

// ---------------------------------------------------------------- invariants across wraps, pays, cancels and time

contract TokenHandler is Test {
    MockUSDC public usdc;
    ProtectedToken public token;
    MockPolicy public policy;
    address[3] public users = [address(0xA1), address(0xA2), address(0xA3)];
    uint256[] internal _ids;

    constructor(ProtectedToken token_, MockPolicy policy_) {
        (token, policy) = (token_, policy_);
        usdc = MockUSDC(token.asset());
    }

    function wrap(uint256 who, uint256 amount) external {
        address user = users[who % 3];
        amount = bound(amount, 0, 1e30);
        usdc.mint(user, amount);
        vm.startPrank(user);
        usdc.approve(token.vault(), amount);
        token.wrap(amount);
        vm.stopPrank();
    }

    function pay(uint256 from, uint256 to, uint256 amount, uint256 decision, uint64 holdLength) external {
        address user = users[from % 3];
        amount = bound(amount, 0, token.balanceOf(user));
        policy.set(Decision(bound(decision, 1, 2)), uint64(bound(holdLength, 0, 2 days)));
        vm.prank(user);
        _ids.push(token.pay(users[to % 3], amount));
    }

    function cancel(uint256 index) external {
        if (_ids.length == 0) return;
        uint256 id = _ids[index % _ids.length];
        vm.prank(token.paymentOf(id).sender);
        token.cancel(id);
    }

    function warp(uint256 by) external {
        vm.warp(block.timestamp + bound(by, 0, 1 days));
    }
}

contract ProtectedTokenInvariantTest is TokenSetup {
    TokenHandler handler;

    function setUp() public override {
        super.setUp();
        handler = new TokenHandler(token, policy);
        targetContract(address(handler));
    }

    /// @dev Invariant 1: protected supply == reserves == asset held, whatever is paid, held or cancelled.
    function invariant_SupplyEqualsAssetHeld() public view {
        _assertBacked();
    }

    /// @dev Every token is either settled or held by someone; a cancel or an ended hold only moves it.
    function invariant_BalancesSumToSupply() public view {
        uint256 sum;
        for (uint256 i; i < 3; ++i) {
            address user = handler.users(i);
            sum += token.balanceOf(user) + token.heldBalanceOf(user);
        }
        assertEq(sum, token.totalSupply());
    }
}
