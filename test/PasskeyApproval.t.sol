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

/// @notice `payApproved` against the real KeyRegistry, Policy, VaultFactory, Vault and ProtectedToken. Only the asset
/// and the price are mocks.
contract PasskeyApprovalTest is Test {
    uint64 constant DELAY = 1 days;
    uint256 constant PASSKEY_PK = 0xA11CE;

    KeyRegistry reg;
    Policy policy;
    VaultFactory factory;
    MockPriceReference price;
    MockERC20 usdc;
    ProtectedToken bUsdc;
    ProtectedToken bEth;

    address owner = makeAddr("owner");
    address agent = makeAddr("agent");
    address seller = makeAddr("seller");
    address stranger = makeAddr("stranger");
    address watcher = makeAddr("watcher");
    uint256[3] rulePks;

    function setUp() public {
        usdc = new MockERC20();
        price = new MockPriceReference();
        price.setRate(address(usdc), 1e18); // 1 USDC unit counts as 1 USDC unit
        reg = new KeyRegistry(DELAY, 7 days);
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        factory = new VaultFactory(address(price), new address[](0), address(reg), predicted);
        policy = new Policy(address(reg), address(price), address(factory));
        Vault vault = Vault(payable(factory.create(address(usdc))));
        bUsdc = ProtectedToken(vault.token());
        bEth = ProtectedToken(Vault(payable(factory.create(address(0)))).token());

        address[] memory ruleKeys = new address[](3);
        for (uint256 i; i < 3; ++i) {
            (ruleKeys[i], rulePks[i]) = makeAddrAndKey(string.concat("rule", vm.toString(i)));
        }
        Vm.Wallet memory pk = vm.createWallet(PASSKEY_PK);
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

    /// @dev The owner's passkey signature approving one payment on `token`.
    function _approve(ProtectedToken token, address to, uint256 amount, uint256 nonce, uint64 deadline)
        internal
        view
        returns (bytes memory)
    {
        return _signWith(PASSKEY_PK, token, to, amount, nonce, deadline);
    }

    function _signWith(uint256 pk, ProtectedToken token, address to, uint256 amount, uint256 nonce, uint64 deadline)
        internal
        view
        returns (bytes memory)
    {
        bytes32 digest =
            token.passkeyApprovalDigest(PasskeyApproval(owner, address(token), to, amount, nonce, deadline));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _deadline() internal view returns (uint64) {
        return uint64(block.timestamp + 1 hours);
    }

    // ---------------------------------------------------------------- what an approval unlocks

    function test_OverBudget_ToTrusted_SettlesAtOnce() public {
        uint64 deadline = _deadline();
        bytes memory sig = _approve(bUsdc, seller, 300e6, 1, deadline);
        vm.prank(agent);
        uint256 id = bUsdc.payApproved(seller, 300e6, 1, deadline, sig);
        assertEq(uint8(bUsdc.statusOf(id)), uint8(PaymentStatus.Settled));
        assertEq(bUsdc.balanceOf(seller), 300e6);
        assertEq(bUsdc.balanceOf(owner), 700e6);
        assertTrue(bUsdc.isNonceUsed(owner, 1));
    }

    function test_OverBudget_ToStranger_StillHeld() public {
        uint64 deadline = _deadline();
        bytes memory sig = _approve(bUsdc, stranger, 300e6, 1, deadline);
        vm.prank(agent);
        uint256 id = bUsdc.payApproved(stranger, 300e6, 1, deadline, sig);
        assertEq(uint8(bUsdc.statusOf(id)), uint8(PaymentStatus.Held));
        assertEq(bUsdc.balanceOf(stranger), 0);
        assertEq(bUsdc.heldBalanceOf(stranger), 300e6);
    }

    function test_OwnerSubmitsOwnApproval() public {
        uint64 deadline = _deadline();
        bytes memory sig = _approve(bUsdc, seller, 5e6, 1, deadline);
        vm.prank(owner);
        uint256 id = bUsdc.payApproved(seller, 5e6, 1, deadline, sig);
        assertEq(uint8(bUsdc.statusOf(id)), uint8(PaymentStatus.Settled));
        assertEq(bUsdc.balanceOf(seller), 5e6);
    }

    /// @dev An approval names its owner: another address submitting it acts for itself, so the message differs.
    function test_OutsiderCannotSubmitOwnersApproval() public {
        uint64 deadline = _deadline();
        bytes memory sig = _approve(bUsdc, seller, 5e6, 1, deadline);
        vm.prank(stranger);
        vm.expectRevert(IProtectedToken.BadApproval.selector);
        bUsdc.payApproved(seller, 5e6, 1, deadline, sig);
    }

    // ---------------------------------------------------------------- an approval binds one exact payment

    function testFuzz_AlteredRecipientFails(address other) public {
        vm.assume(other != seller);
        uint64 deadline = _deadline();
        bytes memory sig = _approve(bUsdc, seller, 300e6, 1, deadline);
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.BadApproval.selector);
        bUsdc.payApproved(other, 300e6, 1, deadline, sig);
    }

    function testFuzz_AlteredAmountFails(uint256 amount) public {
        vm.assume(amount != 300e6);
        uint64 deadline = _deadline();
        bytes memory sig = _approve(bUsdc, seller, 300e6, 1, deadline);
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.BadApproval.selector);
        bUsdc.payApproved(seller, amount, 1, deadline, sig);
    }

    function test_AlteredNonceOrDeadlineFails() public {
        uint64 deadline = _deadline();
        bytes memory sig = _approve(bUsdc, seller, 300e6, 1, deadline);
        vm.startPrank(agent);
        vm.expectRevert(IProtectedToken.BadApproval.selector);
        bUsdc.payApproved(seller, 300e6, 2, deadline, sig);
        vm.expectRevert(IProtectedToken.BadApproval.selector);
        bUsdc.payApproved(seller, 300e6, 1, deadline + 1, sig);
        vm.stopPrank();
    }

    function test_ExpiredFails() public {
        uint64 deadline = _deadline();
        bytes memory sig = _approve(bUsdc, seller, 300e6, 1, deadline);
        vm.warp(deadline + 1);
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.ApprovalExpired.selector);
        bUsdc.payApproved(seller, 300e6, 1, deadline, sig);
    }

    function test_SignedByOtherKeyFails() public {
        uint64 deadline = _deadline();
        bytes memory sig = _signWith(0xBEEF, bUsdc, seller, 300e6, 1, deadline);
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.BadApproval.selector);
        bUsdc.payApproved(seller, 300e6, 1, deadline, sig);
    }

    function test_ApprovalForBethFailsOnBusdc() public {
        uint64 deadline = _deadline();
        bytes memory sig = _approve(bEth, seller, 300e6, 1, deadline);
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.BadApproval.selector);
        bUsdc.payApproved(seller, 300e6, 1, deadline, sig);
    }

    function test_ApprovalFailsOnAnotherChain() public {
        uint64 deadline = _deadline();
        bytes memory sig = _approve(bUsdc, seller, 300e6, 1, deadline);
        vm.chainId(block.chainid + 1);
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.BadApproval.selector);
        bUsdc.payApproved(seller, 300e6, 1, deadline, sig);
    }

    /// @dev A second deployment of the same asset has a different token address, so a different domain.
    function test_ApprovalFailsOnAnotherDeployment() public {
        VaultFactory factory2 = new VaultFactory(address(price), new address[](0), address(reg), address(policy));
        ProtectedToken other = ProtectedToken(Vault(payable(factory2.create(address(usdc)))).token());
        uint64 deadline = _deadline();
        bytes memory sig = _approve(bUsdc, seller, 300e6, 1, deadline);
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.BadApproval.selector);
        other.payApproved(seller, 300e6, 1, deadline, sig);
    }

    // ---------------------------------------------------------------- invariant 4: an approval works once

    function testFuzz_Invariant4_ReplayFails(uint256 nonce, uint256 amount, bool trusted) public {
        amount = bound(amount, 1, 400e6);
        address to = trusted ? seller : stranger;
        uint64 deadline = _deadline();
        bytes memory sig = _approve(bUsdc, to, amount, nonce, deadline);
        vm.prank(agent);
        bUsdc.payApproved(to, amount, nonce, deadline, sig);
        assertTrue(bUsdc.isNonceUsed(owner, nonce));

        // Again, by the agent or by the owner.
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.ApprovalUsed.selector);
        bUsdc.payApproved(to, amount, nonce, deadline, sig);
        vm.prank(owner);
        vm.expectRevert(IProtectedToken.ApprovalUsed.selector);
        bUsdc.payApproved(to, amount, nonce, deadline, sig);
    }

    /// @dev A payment that fails after the signature check leaves the nonce unused.
    function test_FailedPaymentLeavesNonceUnused() public {
        uint64 deadline = _deadline();
        bytes memory sig = _approve(bUsdc, seller, 2000e6, 1, deadline);
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.InsufficientSettled.selector);
        bUsdc.payApproved(seller, 2000e6, 1, deadline, sig);
        assertFalse(bUsdc.isNonceUsed(owner, 1));
    }

    // ---------------------------------------------------------------- invariant 3: no over-budget payment without one

    function testFuzz_Invariant3_OverBudgetNeedsApproval(uint256 spent, uint256 amount, bool trusted, uint256 badPk)
        public
    {
        spent = bound(spent, 0, 100e6);
        address to = trusted ? seller : stranger;
        if (spent > 0) {
            vm.prank(agent);
            bUsdc.pay(seller, spent);
        }
        uint256 left = policy.remaining(owner, agent);
        amount = bound(amount, left + 1, 1000e6 - spent);
        badPk = bound(badPk, 1, 1e30);
        vm.assume(badPk != PASSKEY_PK);
        uint64 deadline = _deadline();
        bytes memory badSig = _signWith(badPk, bUsdc, to, amount, 1, deadline);
        bytes memory wrongAmount = _approve(bUsdc, to, amount - 1, 1, deadline);

        vm.startPrank(agent);
        vm.expectRevert(IProtectedToken.Rejected.selector);
        bUsdc.pay(to, amount);
        vm.expectRevert(IProtectedToken.Rejected.selector);
        // forge-lint: disable-next-line(erc20-unchecked-transfer)
        bUsdc.transfer(to, amount);
        vm.expectRevert(IProtectedToken.BadApproval.selector);
        bUsdc.payApproved(to, amount, 1, deadline, badSig);
        vm.expectRevert(IProtectedToken.BadApproval.selector);
        bUsdc.payApproved(to, amount, 1, deadline, wrongAmount);
        vm.expectRevert(IProtectedToken.BadApproval.selector);
        bUsdc.payApproved(to, amount, 1, deadline, "");
        vm.stopPrank();

        assertEq(bUsdc.balanceOf(owner), 1000e6 - spent);
        assertEq(bUsdc.heldBalanceOf(to), 0);
    }

    // ---------------------------------------------------------------- re-sent with the passkey: exempt from the watcher

    function test_ApprovedHeldPayment_WatcherCannotCancel_OwnerCan() public {
        // A watcher cancels a plain held payment; the owner re-sends it with the passkey.
        vm.prank(agent);
        uint256 first = bUsdc.pay(stranger, 40e6);
        vm.prank(watcher);
        bUsdc.cancel(first);

        uint64 deadline = _deadline();
        bytes memory sig = _approve(bUsdc, stranger, 40e6, 1, deadline);
        vm.prank(owner);
        uint256 id = bUsdc.payApproved(stranger, 40e6, 1, deadline, sig);
        assertEq(uint8(bUsdc.statusOf(id)), uint8(PaymentStatus.Held));

        vm.prank(watcher);
        vm.expectRevert(IProtectedToken.NotOwnerOrWatcher.selector);
        bUsdc.cancel(id);
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.NotOwnerOrWatcher.selector);
        bUsdc.cancel(id);

        vm.prank(owner);
        bUsdc.cancel(id);
        assertEq(uint8(bUsdc.statusOf(id)), uint8(PaymentStatus.Cancelled));
        assertEq(bUsdc.balanceOf(owner), 1000e6);
    }

    function test_ApprovedHeldPayment_SettlesIfUncancelled() public {
        uint64 deadline = _deadline();
        bytes memory sig = _approve(bUsdc, stranger, 300e6, 1, deadline);
        vm.prank(agent);
        uint256 id = bUsdc.payApproved(stranger, 300e6, 1, deadline, sig);
        vm.prank(watcher);
        vm.expectRevert(IProtectedToken.NotOwnerOrWatcher.selector);
        bUsdc.cancel(id);
        vm.warp(block.timestamp + 12 hours);
        assertEq(bUsdc.balanceOf(stranger), 300e6);
    }
}
