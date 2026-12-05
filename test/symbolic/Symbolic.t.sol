// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {KeyRegistry} from "../../src/KeyRegistry.sol";
import {ProtectedToken} from "../../src/ProtectedToken.sol";
import {VaultFactory} from "../../src/VaultFactory.sol";
import {Vault} from "../../src/Vault.sol";
import {IVault} from "../../src/interfaces/IVault.sol";
import {Action, Decision} from "../../src/interfaces/Types.sol";
import {MockERC20} from "../mocks/MockERC20.sol";

/// @dev Out units per in unit, for both the stub price and the honest part of the adapter.
uint256 constant RATE = 2000;

/// @notice A policy whose every answer is chosen by the test, step by step: symbolic under Halmos, so a proof holds
/// for any policy, a hostile upgrade included (invariant 9). It is its own policy source.
contract AnyPolicy {
    Decision public decision;
    uint64 public hold;
    uint64 public delay;

    function set(Decision d, uint64 hold_, uint64 delay_) external {
        (decision, hold, delay) = (d, hold_, delay_);
    }

    function policy() external view returns (address) {
        return address(this);
    }

    function check(Action calldata) external view returns (Decision) {
        return decision;
    }

    function spend(Action calldata) external view returns (Decision) {
        return decision;
    }

    function holdLengthOf(address) external view returns (uint64) {
        return hold;
    }

    function unwrapDelay() external view returns (uint64) {
        return delay;
    }
}

/// @notice A fixed price: `RATE` out per unit in, less the slippage.
contract FixedPrice {
    function minimumOut(address, address, uint256 amountIn, uint256 slippageBps) external pure returns (uint256) {
        return amountIn * RATE * (10_000 - slippageBps) / 10_000;
    }
}

/// @notice An adapter whose behaviour is chosen by the test: how much it returns (any amount), whether it tries to
/// re-enter the vault, and whether it tries to credit someone else. Symbolic under Halmos, so it stands for any
/// adapter built from these moves.
contract AnyAdapter {
    uint256 public out;
    bool public reenter;
    bool public creditOther;

    function set(uint256 out_, bool reenter_, bool creditOther_) external {
        (out, reenter, creditOther) = (out_, reenter_, creditOther_);
    }

    function execute(address, uint256 amountIn, address assetOut, address to) external payable returns (uint256) {
        if (reenter) IVault(msg.sender).burn(to, amountIn);
        if (creditOther) {
            MockERC20(assetOut).mint(to, out);
            IVault(to).receiveFor(address(0xBAD));
        } else {
            MockERC20(assetOut).mint(to, out);
        }
        return type(uint256).max; // lies; the vault ignores it
    }
}

/// @notice Symbolic checks, run by Halmos (`script/halmos.sh`). Every `check_` function is proved for all values of its
/// arguments within the bounds written next to it: unlike a fuzz run, no input is sampled. The real KeyRegistry,
/// VaultFactory, Vault and ProtectedToken; the policy, the price and the adapter are the stand-ins above.
/// Forge compiles this file but runs none of it.
contract SymbolicTest is Test {
    KeyRegistry reg;
    AnyPolicy pol;
    AnyAdapter adapter;
    MockERC20 a;
    MockERC20 b;
    Vault vaultA;
    Vault vaultB;
    ProtectedToken bA;
    ProtectedToken bB;

    address alice = address(0xA11CE);
    address bob = address(0xB0B);

    function setUp() public {
        reg = new KeyRegistry(1 days, 7 days);
        pol = new AnyPolicy();
        adapter = new AnyAdapter();
        address[] memory adapters = new address[](1);
        adapters[0] = address(adapter);
        VaultFactory factory = new VaultFactory(address(new FixedPrice()), adapters, address(reg), address(pol));
        a = new MockERC20();
        b = new MockERC20();
        vaultA = Vault(payable(factory.create(address(a))));
        vaultB = Vault(payable(factory.create(address(b))));
        bA = ProtectedToken(vaultA.token());
        bB = ProtectedToken(vaultB.token());
        for (uint256 i; i < 2; ++i) {
            address who = i == 0 ? alice : bob;
            a.mint(who, type(uint128).max);
            vm.prank(who);
            a.approve(address(vaultA), type(uint256).max);
        }
    }

    function _backed() internal view {
        assertEq(bA.totalSupply(), a.balanceOf(address(vaultA)), "A: supply != asset held");
        assertEq(bA.totalSupply(), vaultA.reserves(), "A: supply != reserves");
        assertEq(bB.totalSupply(), b.balanceOf(address(vaultB)), "B: supply != asset held");
        assertEq(bB.totalSupply(), vaultB.reserves(), "B: supply != reserves");
    }

    /// @dev One step of any kind, by either holder, with any amount and any policy answer, after any wait.
    function _step(uint8 op, bool byBob, uint96 amount, uint8 d, uint64 hold, uint64 delay, uint32 wait, uint256 id)
        internal
    {
        pol.set(Decision(d % 3), hold, delay);
        vm.warp(block.timestamp + wait);
        address who = byBob ? bob : alice;
        address other = byBob ? alice : bob;
        vm.startPrank(who);
        op %= 6;
        if (op == 0) bA.wrap(amount);
        else if (op == 1) bA.pay(other, amount);
        else if (op == 2) bA.cancel(id);
        else if (op == 3) bA.requestUnwrap(amount, 0, 0, "");
        else if (op == 4) bA.finishUnwrap();
        else bA.swap(address(b), amount);
        vm.stopPrank();
    }

    /// Invariant 1: protected supply equals the asset each vault holds (and its reserves). Both holders wrap any
    /// amount, then any two steps from wrap, pay, cancel, request and finish unwrap, and swap follow, by either holder,
    /// under any policy answers (settle, hold or reject, any hold length and unwrap delay) and any adapter output.
    /// That reaches pay then cancel, request then finish, and a swap after a held payment. Bounds: two holders, two
    /// steps after the wraps, amounts below 2^96, waits below 2^32 seconds, payment ids 1 and 2; the adapter does not
    /// re-enter or credit others here (invariant 15's check covers those).
    function check_01_SupplyEqualsAssetHeld(
        uint96 aliceWraps,
        uint96 bobWraps,
        uint8[2] calldata op,
        bool[2] calldata byBob,
        uint96[2] calldata amount,
        uint8[2] calldata d,
        uint64[2] calldata hold,
        uint64[2] calldata delay,
        uint32[2] calldata wait,
        bool[2] calldata secondId,
        uint96 out
    ) public {
        vm.prank(alice);
        bA.wrap(aliceWraps);
        vm.prank(bob);
        bA.wrap(bobWraps);
        _backed();
        adapter.set(out, false, false);
        for (uint256 i; i < 2; ++i) {
            _step(op[i], byBob[i], amount[i], d[i], hold[i], delay[i], wait[i], secondId[i] ? 2 : 1);
            _backed();
        }
    }

    /// Invariant 15: whatever the adapter does with what the vault sends it (returns any amount, re-enters the vault,
    /// tries to credit someone else), either the owner is credited at least the minimum in the receiving vault, in
    /// the same call, or the swap reverts. Supply stays backed on both sides. Bounds: amounts below 2^96, any
    /// adapter output below 2^128.
    function check_15_RoundTripOrRevert(uint96 wrapped, uint96 amount, uint128 out, bool reenter, bool creditOther)
        public
    {
        vm.prank(alice);
        bA.wrap(wrapped);
        pol.set(Decision.Settle, 0, 0);
        adapter.set(out, reenter, creditOther);
        uint256 before = bB.balanceOf(alice);
        uint256 minimum = vaultA.priceReference().minimumOut(address(a), address(b), amount, vaultA.SLIPPAGE_BPS());

        vm.prank(alice);
        uint256 got = bA.swap(address(b), amount);

        assertGe(got, minimum, "below the minimum");
        assertEq(bB.balanceOf(alice) - before, got, "credited elsewhere");
        assertEq(bB.balanceOf(address(0xBAD)), 0, "the adapter credited someone");
        assertEq(bA.balanceOf(alice), uint256(wrapped) - amount, "took more than the amount");
        _backed();
    }

    /// Invariant 6: a cancel during the hold returns the full held amount to the sender, and a cancel after the hold
    /// always fails. Bounds: any wrapped amount and payment below 2^96, any hold length, any wait below 2^64 seconds.
    function check_06_CancelDuringHoldReturnsAllAfterFails(uint96 wrapped, uint96 amount, uint64 hold, uint64 wait)
        public
    {
        vm.prank(alice);
        bA.wrap(wrapped);
        pol.set(Decision.Hold, hold, 0);
        vm.prank(alice);
        uint256 id = bA.pay(bob, amount);
        vm.warp(block.timestamp + wait);

        vm.prank(alice);
        (bool ok,) = address(bA).call(abi.encodeCall(bA.cancel, (id)));
        if (wait < hold) {
            assertTrue(ok, "cancel during the hold failed");
            assertEq(bA.balanceOf(alice), wrapped, "not all returned");
            assertEq(bA.balanceOf(bob) + bA.heldBalanceOf(bob), 0, "the receiver kept some");
        } else {
            assertFalse(ok, "cancel after the hold worked");
            assertEq(bA.balanceOf(bob), amount, "the receiver lost it");
        }
        _backed();
    }

    /// Invariant 14: no approve or permit call ever succeeds, from any caller with any arguments.
    function check_14_ApproveAndPermitAlwaysRevert(
        address caller,
        address spender,
        uint256 value,
        uint256 deadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) public {
        vm.startPrank(caller);
        (bool approved,) = address(bA).call(abi.encodeCall(bA.approve, (spender, value)));
        (bool permitted,) = address(bA).call(abi.encodeCall(bA.permit, (caller, spender, value, deadline, v, r, s)));
        vm.stopPrank();
        assertFalse(approved, "approve worked");
        assertFalse(permitted, "permit worked");
    }
}
