// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Test, Vm} from "forge-std/Test.sol";
import {KeyRegistry} from "../src/KeyRegistry.sol";
import {Policy} from "../src/Policy.sol";
import {ProtectedToken} from "../src/ProtectedToken.sol";
import {VaultFactory} from "../src/VaultFactory.sol";
import {Vault} from "../src/Vault.sol";
import {IProtectedToken} from "../src/interfaces/IProtectedToken.sol";
import {Budget, PasskeyPublicKey, PendingUnwrap, UnwrapApproval} from "../src/interfaces/Types.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockPriceReference} from "./mocks/MockPriceReference.sol";

/// @notice Delayed unwrap (#7) on the real KeyRegistry, Policy, VaultFactory, Vault and ProtectedToken. Only the
/// asset and the price are mocks.
contract UnwrapTest is Test {
    uint64 constant DELAY = 1 days;
    uint64 constant UNWRAP_DELAY = 12 hours;
    uint256 constant PASSKEY_PK = 0xA11CE;

    KeyRegistry reg;
    Policy policy;
    VaultFactory factory;
    MockERC20 usdc;
    Vault vault;
    ProtectedToken bUsdc;
    Vault ethVault;
    ProtectedToken bEth;

    address owner = makeAddr("owner");
    address agent = makeAddr("agent");
    address seller = makeAddr("seller");
    address stranger = makeAddr("stranger");
    address watcher = makeAddr("watcher");
    address[] ruleKeys;
    uint256[3] rulePks;

    function setUp() public {
        usdc = new MockERC20();
        MockPriceReference price = new MockPriceReference();
        price.setRate(address(usdc), 1e18); // 1 USDC unit counts as 1 USDC unit
        reg = new KeyRegistry(DELAY, 7 days);
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        factory = new VaultFactory(address(price), new address[](0), address(reg), predicted);
        policy = new Policy(address(reg), address(price), address(factory));
        vault = Vault(payable(factory.create(address(usdc))));
        bUsdc = ProtectedToken(vault.token());
        ethVault = Vault(payable(factory.create(address(0))));
        bEth = ProtectedToken(ethVault.token());

        ruleKeys = new address[](3);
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

        // The owner wraps 1000 USDC and 5 ETH.
        usdc.mint(owner, 1000e6);
        vm.deal(owner, 5 ether);
        vm.startPrank(owner);
        usdc.approve(address(vault), 1000e6);
        bUsdc.wrap(1000e6);
        bEth.wrap{value: 5 ether}(5 ether);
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

    function _deadline() internal view returns (uint64) {
        return uint64(block.timestamp + 1 hours);
    }

    /// @dev `signerPk` signs the unwrap approval of `owner` for `amount` on `token`.
    function _sig(uint256 signerPk, ProtectedToken token, uint256 amount, uint256 nonce)
        internal
        view
        returns (bytes memory)
    {
        bytes32 d = token.unwrapApprovalDigest(UnwrapApproval(owner, address(token), amount, nonce, _deadline()));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerPk, d);
        return abi.encodePacked(r, s, v);
    }

    /// @dev The owner requests an unwrap of `amount` bUSDC with its passkey.
    function _request(uint256 amount, uint256 nonce) internal {
        bytes memory sig = _sig(PASSKEY_PK, bUsdc, amount, nonce);
        uint64 deadline = _deadline();
        vm.prank(owner);
        bUsdc.requestUnwrap(amount, nonce, deadline, sig);
    }

    function _assertBacked() internal view {
        assertEq(bUsdc.totalSupply(), vault.reserves());
        assertEq(bUsdc.totalSupply(), usdc.balanceOf(address(vault)));
    }

    // ---------------------------------------------------------------- request

    function test_Request_RecordsSetsAsideAndEmits() public {
        bytes memory sig = _sig(PASSKEY_PK, bUsdc, 400e6, 1);
        uint64 deadline = _deadline();
        vm.expectEmit(address(bUsdc));
        emit IProtectedToken.UnwrapRequested(owner, 400e6, uint64(block.timestamp) + UNWRAP_DELAY);
        vm.prank(owner);
        bUsdc.requestUnwrap(400e6, 1, deadline, sig);

        PendingUnwrap memory u = bUsdc.pendingUnwrapOf(owner);
        assertEq(u.amount, 400e6);
        assertEq(u.readyAt, block.timestamp + UNWRAP_DELAY);
        assertTrue(bUsdc.isNonceUsed(owner, 1));
        assertEq(bUsdc.balanceOf(owner), 600e6); // the 400 set aside no longer shows as spendable
        assertEq(bUsdc.totalSupply(), 1000e6);
    }

    function test_Request_NoPasskey_Reverts() public {
        uint64 deadline = _deadline();
        vm.prank(owner);
        vm.expectRevert(IProtectedToken.BadApproval.selector);
        bUsdc.requestUnwrap(400e6, 1, deadline, "");
    }

    function test_Request_BadPasskey_Reverts() public {
        uint64 deadline = _deadline();
        bytes memory wrongKey = _sig(0xBEEF, bUsdc, 400e6, 1);
        bytes memory wrongAmount = _sig(PASSKEY_PK, bUsdc, 1, 1);
        bytes memory wrongToken = _sig(PASSKEY_PK, bEth, 400e6, 1);
        vm.startPrank(owner);
        vm.expectRevert(IProtectedToken.BadApproval.selector);
        bUsdc.requestUnwrap(400e6, 1, deadline, wrongKey);
        vm.expectRevert(IProtectedToken.BadApproval.selector);
        bUsdc.requestUnwrap(400e6, 1, deadline, wrongAmount);
        vm.expectRevert(IProtectedToken.BadApproval.selector);
        bUsdc.requestUnwrap(400e6, 1, deadline, wrongToken);
        vm.stopPrank();
        assertEq(bUsdc.pendingUnwrapOf(owner).amount, 0);
    }

    function test_Request_ExpiredOrReusedApproval_Reverts() public {
        _request(400e6, 1);
        vm.prank(watcher);
        bUsdc.cancelUnwrap(owner);

        bytes memory sig = _sig(PASSKEY_PK, bUsdc, 400e6, 1);
        uint64 deadline = _deadline();
        vm.prank(owner);
        vm.expectRevert(IProtectedToken.ApprovalUsed.selector);
        bUsdc.requestUnwrap(400e6, 1, deadline, sig);

        sig = _sig(PASSKEY_PK, bUsdc, 400e6, 2);
        vm.warp(deadline + 1);
        vm.prank(owner);
        vm.expectRevert(IProtectedToken.ApprovalExpired.selector);
        bUsdc.requestUnwrap(400e6, 2, deadline, sig);
    }

    function test_Request_MoreThanSettled_Reverts() public {
        bytes memory sig = _sig(PASSKEY_PK, bUsdc, 1001e6, 1);
        uint64 deadline = _deadline();
        vm.prank(owner);
        vm.expectRevert(IProtectedToken.InsufficientSettled.selector);
        bUsdc.requestUnwrap(1001e6, 1, deadline, sig);
    }

    /// @dev Invariant 5, unwrap half: held tokens can never be unwrapped.
    function test_Request_HeldTokens_Reverts() public {
        vm.prank(agent);
        bUsdc.pay(stranger, 40e6); // not trusted, within budget, no discretionary: held
        assertEq(bUsdc.heldBalanceOf(stranger), 40e6);
        vm.prank(stranger);
        vm.expectRevert(IProtectedToken.InsufficientSettled.selector);
        bUsdc.requestUnwrap(40e6, 0, 0, "");

        vm.warp(block.timestamp + 12 hours); // the hold ends; now it is the stranger's to unwrap
        vm.prank(stranger);
        bUsdc.requestUnwrap(40e6, 0, 0, "");
        assertEq(bUsdc.pendingUnwrapOf(stranger).amount, 40e6);
    }

    function test_Request_Twice_Reverts() public {
        _request(400e6, 1);
        bytes memory sig = _sig(PASSKEY_PK, bUsdc, 100e6, 2);
        uint64 deadline = _deadline();
        vm.prank(owner);
        vm.expectRevert(IProtectedToken.UnwrapPending.selector);
        bUsdc.requestUnwrap(100e6, 2, deadline, sig);
    }

    /// @dev Invariant 8: an agent key never unwraps. It has no balance of its own, and if it is sent some the policy
    /// still refuses.
    function test_AgentKey_CannotUnwrap() public {
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.InsufficientSettled.selector);
        bUsdc.requestUnwrap(1e6, 0, 0, "");

        vm.prank(agent);
        bUsdc.pay(seller, 10e6);
        vm.prank(seller);
        bUsdc.pay(agent, 10e6);
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.Rejected.selector);
        bUsdc.requestUnwrap(10e6, 0, 0, "");
    }

    /// @dev Invariant 8: whoever signs, unless it is the owner's passkey, a registered owner's unwrap never starts.
    function testFuzz_Invariant8_NoUnwrapWithoutPasskey(uint256 signerPk, uint256 amount, uint256 nonce) public {
        signerPk = bound(signerPk, 1, 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364140);
        vm.assume(signerPk != PASSKEY_PK);
        amount = bound(amount, 1, 1000e6);
        bytes memory sig = _sig(signerPk, bUsdc, amount, nonce);
        uint64 deadline = _deadline();
        vm.prank(owner);
        vm.expectRevert(IProtectedToken.BadApproval.selector);
        bUsdc.requestUnwrap(amount, nonce, deadline, sig);
        assertEq(bUsdc.pendingUnwrapOf(owner).amount, 0);
        assertFalse(bUsdc.isNonceUsed(owner, nonce));
    }

    // ---------------------------------------------------------------- the set-aside amount

    function test_SetAside_CannotBePaid() public {
        _request(950e6, 1);
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.InsufficientSettled.selector);
        bUsdc.pay(seller, 60e6); // 1000 - 950 = 50 left to spend
        vm.prank(agent);
        bUsdc.pay(seller, 50e6);
        assertEq(bUsdc.balanceOf(owner), 0); // 950 set aside, the other 50 paid

        vm.warp(block.timestamp + UNWRAP_DELAY);
        vm.prank(owner);
        bUsdc.finishUnwrap();
        assertEq(bUsdc.balanceOf(owner), 0);
        _assertBacked();
    }

    function test_SetAside_PlainHolderCannotTransferIt() public {
        vm.prank(agent);
        bUsdc.pay(seller, 40e6);
        vm.prank(seller);
        bUsdc.requestUnwrap(30e6, 0, 0, "");
        vm.prank(seller);
        vm.expectRevert(IProtectedToken.InsufficientSettled.selector);
        // forge-lint: disable-next-line(erc20-unchecked-transfer)
        bUsdc.transfer(stranger, 11e6);
    }

    // ---------------------------------------------------------------- finish

    function test_Finish_AfterDelay_BurnsAndReleases() public {
        _request(400e6, 1);
        vm.warp(block.timestamp + UNWRAP_DELAY);
        vm.expectEmit(address(bUsdc));
        emit IProtectedToken.UnwrapFinished(owner, 400e6);
        vm.prank(owner);
        bUsdc.finishUnwrap();

        assertEq(usdc.balanceOf(owner), 400e6);
        assertEq(bUsdc.balanceOf(owner), 600e6);
        assertEq(bUsdc.totalSupply(), 600e6);
        assertEq(bUsdc.pendingUnwrapOf(owner).amount, 0);
        _assertBacked(); // invariant 1
    }

    function test_Finish_TooEarly_Reverts() public {
        _request(400e6, 1);
        vm.warp(block.timestamp + UNWRAP_DELAY - 1);
        vm.prank(owner);
        vm.expectRevert(IProtectedToken.UnwrapNotReady.selector);
        bUsdc.finishUnwrap();
    }

    function test_Finish_NothingPending_Reverts() public {
        vm.prank(owner);
        vm.expectRevert(IProtectedToken.NoUnwrapPending.selector);
        bUsdc.finishUnwrap();
    }

    function test_NativeEth_Unwrap() public {
        bytes memory sig = _sig(PASSKEY_PK, bEth, 2 ether, 1);
        uint64 deadline = _deadline();
        vm.prank(owner);
        bEth.requestUnwrap(2 ether, 1, deadline, sig);
        vm.warp(block.timestamp + UNWRAP_DELAY);
        vm.prank(owner);
        bEth.finishUnwrap();

        assertEq(owner.balance, 2 ether);
        assertEq(bEth.balanceOf(owner), 3 ether);
        assertEq(bEth.totalSupply(), ethVault.reserves());
        assertEq(bEth.totalSupply(), address(ethVault).balance);
    }

    /// @dev A plain holder (a seller, with no rule keys) unwraps under its own rules: its own transaction is enough.
    function test_PlainHolder_UnwrapsWithoutPasskey() public {
        vm.prank(agent);
        bUsdc.pay(seller, 40e6); // trusted: settles at once
        vm.prank(seller);
        bUsdc.requestUnwrap(40e6, 0, 0, "");
        vm.warp(block.timestamp + UNWRAP_DELAY);
        vm.prank(seller);
        bUsdc.finishUnwrap();
        assertEq(usdc.balanceOf(seller), 40e6);
        assertEq(bUsdc.balanceOf(seller), 0);
        _assertBacked();
    }

    // ---------------------------------------------------------------- cancel

    function test_Cancel_ByWatcher_TokensStaySettled() public {
        _request(400e6, 1);
        vm.expectEmit(address(bUsdc));
        emit IProtectedToken.UnwrapCancelled(owner, 400e6, watcher);
        vm.prank(watcher);
        bUsdc.cancelUnwrap(owner);

        assertEq(bUsdc.pendingUnwrapOf(owner).amount, 0);
        assertEq(bUsdc.balanceOf(owner), 1000e6);
        vm.warp(block.timestamp + UNWRAP_DELAY);
        vm.prank(owner);
        vm.expectRevert(IProtectedToken.NoUnwrapPending.selector);
        bUsdc.finishUnwrap();
        vm.prank(agent);
        bUsdc.pay(seller, 100e6); // the whole balance is spendable again
    }

    function test_Cancel_ByRuleKey() public {
        _request(400e6, 1);
        vm.prank(ruleKeys[2]);
        bUsdc.cancelUnwrap(owner);
        assertEq(bUsdc.pendingUnwrapOf(owner).amount, 0);
        assertEq(bUsdc.balanceOf(owner), 1000e6);
    }

    function test_Cancel_WrongCanceller_Reverts() public {
        _request(400e6, 1);
        address[3] memory wrong = [agent, stranger, owner];
        for (uint256 i; i < 3; ++i) {
            vm.prank(wrong[i]);
            vm.expectRevert(IProtectedToken.NotRuleKeyOrWatcher.selector);
            bUsdc.cancelUnwrap(owner);
        }
        assertEq(bUsdc.pendingUnwrapOf(owner).amount, 400e6);
    }

    function test_Cancel_NothingPending_Reverts() public {
        vm.prank(watcher);
        vm.expectRevert(IProtectedToken.NoUnwrapPending.selector);
        bUsdc.cancelUnwrap(owner);
    }
}
