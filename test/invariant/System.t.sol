// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {KeyRegistry} from "../../src/KeyRegistry.sol";
import {Policy} from "../../src/Policy.sol";
import {ProtectedToken} from "../../src/ProtectedToken.sol";
import {SwapAdapter} from "../../src/SwapAdapter.sol";
import {Vault} from "../../src/Vault.sol";
import {IERC20} from "../../src/interfaces/external/IERC20.sol";
import {Budget, PasskeyApproval, PaymentStatus, UnwrapApproval} from "../../src/interfaces/Types.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockUniswapV3Pool} from "../mocks/MockUniswapV3Pool.sol";
import {MockRouter, MockSwapPrice, MockWETH, SwapSetup} from "../Swap.t.sol";

/// @notice Drives the whole system as every kind of actor. Each group of functions is one actor: the owner, the
/// agent key (here also the attacker: it tries everything that key can call), the receivers, the watcher and the rule
/// keys, plus the clock and the market. A rule that can only be checked around one call (a cancel returns the full
/// amount, a watcher moves nothing else) is checked here and recorded in `broken`, which an invariant asserts is
/// empty: a failed assert inside a handler would only count as a revert.
contract SystemHandler is Test {
    uint256 constant PASSKEY_PK = 0xA11CE;

    ProtectedToken public bEth;
    ProtectedToken public bUsdc;
    Policy public policy;
    KeyRegistry public reg;
    MockSwapPrice public price;
    MockRouter public router;
    address public usdc;
    address public owner;
    address public agent;
    address public watcher;
    address public seller; // on the trusted list
    address[3] public strangers; // plain holders
    uint256[3] internal rulePks;

    /// @notice The first rule found broken, or empty.
    string public broken;
    /// @dev Payment ids are per token, so each held payment is kept with its token.
    ProtectedToken[] internal _heldToken;
    uint256[] internal _heldId;
    /// @dev Approved with the passkey: only the owner can cancel these, not a watcher (#9).
    mapping(ProtectedToken => mapping(uint256 => bool)) internal _approved;
    uint256 internal _nonce = 1_000_000;

    // Invariant 2: what the agent key alone has spent in the policy's current window, mirrored here.
    uint64 internal _windowStart;
    uint256 public agentAloneSpent;

    constructor(SwapSetup s, address watcher_, address seller_, uint256[3] memory rulePks_) {
        (bEth, bUsdc, policy, reg) = (s.bEth(), s.bUsdc(), s.policy(), s.reg());
        price = MockSwapPrice(s.price());
        router = MockRouter(s.router());
        (usdc, owner, agent) = (s.usdc(), s.owner(), s.agent());
        (watcher, seller, rulePks) = (watcher_, seller_, rulePks_);
        strangers = [makeAddr("stranger0"), makeAddr("stranger1"), makeAddr("stranger2")];
    }

    // ---------------------------------------------------------------- helpers

    function _token(uint256 i) internal view returns (ProtectedToken) {
        return i % 2 == 0 ? bEth : bUsdc;
    }

    function _receiver(uint256 i) internal view returns (address) {
        i %= 4;
        return i == 3 ? seller : strangers[i];
    }

    function _fail(string memory rule) internal {
        if (bytes(broken).length == 0) broken = rule;
    }

    /// @dev A held payment the agent sent, or (none, 0) if there is none yet.
    function heldAt(uint256 i) public view returns (ProtectedToken t, uint256 id) {
        if (_heldId.length == 0) return (t, 0);
        i %= _heldId.length;
        return (_heldToken[i], _heldId[i]);
    }

    function _record(ProtectedToken t, uint256 id) internal {
        if (t.statusOf(id) != PaymentStatus.Held) return;
        _heldToken.push(t);
        _heldId.push(id);
    }

    /// @dev Invariant 2, mirrored: the window resets on the same rule as the policy's.
    function _countAgentSpend(address asset, uint256 amount, bool alone) internal {
        uint256 value = price.valueInUsdc(asset, amount);
        if (value == 0) value = 1; // as the policy rounds dust up
        uint64 window = policy.budgetOf(owner, agent).window;
        if (block.timestamp >= uint256(_windowStart) + window) {
            _windowStart = uint64(block.timestamp);
            agentAloneSpent = 0;
        }
        if (alone) agentAloneSpent += value;
        if (agentAloneSpent > policy.budgetOf(owner, agent).perWindow) _fail("2: agent alone spent over the budget");
    }

    // ---------------------------------------------------------------- owner

    function owner_wrap(uint256 tokenIdx, uint256 amount) external {
        ProtectedToken t = _token(tokenIdx);
        if (t == bEth) {
            amount = bound(amount, 1, 3 ether);
            vm.deal(owner, amount);
            vm.prank(owner);
            t.wrap{value: amount}(amount);
        } else {
            amount = bound(amount, 1, 10_000e6);
            MockERC20(usdc).mint(owner, amount);
            vm.startPrank(owner);
            IERC20(usdc).approve(t.vault(), amount);
            t.wrap(amount);
            vm.stopPrank();
        }
    }

    /// @dev Invariant 6: during the hold the full amount comes back; after it, the cancel fails.
    function owner_cancel(uint256 i, uint256 byWatcher) external {
        (ProtectedToken t, uint256 id) = heldAt(i);
        if (id == 0) return;
        bool ended = block.timestamp >= t.paymentOf(id).endsAt;
        bool wasHeld = t.statusOf(id) == PaymentStatus.Held;
        uint256 amount = t.paymentOf(id).amount;
        uint256 before = t.balanceOf(owner);
        bool asWatcher = byWatcher % 2 == 1;
        if (asWatcher && _approved[t][id]) wasHeld = false; // must fail
        vm.prank(asWatcher ? watcher : owner);
        try t.cancel(id) {
            if (ended || !wasHeld) _fail("6: a cancel after the hold (or a watcher's of a passkey payment) succeeded");
            if (t.balanceOf(owner) != before + amount) _fail("6: a cancel did not return the full amount");
        } catch {
            if (wasHeld && !ended) _fail("6: a cancel during the hold failed");
        }
    }

    function owner_cancelSince(uint256 tokenIdx, uint256 back) external {
        uint64 since = uint64(block.timestamp - bound(back, 0, block.timestamp));
        vm.prank(owner);
        _token(tokenIdx).cancelSince(owner, since);
    }

    /// @dev Invariant 8: an unwrap needs the passkey.
    function owner_requestUnwrap(uint256 tokenIdx, uint256 amount, bool sign) external {
        ProtectedToken t = _token(tokenIdx);
        amount = bound(amount, 1, t.balanceOf(owner) + 1);
        uint256 nonce = ++_nonce;
        uint64 deadline = uint64(block.timestamp + 1 hours);
        bytes memory sig;
        if (sign) {
            bytes32 digest = t.unwrapApprovalDigest(UnwrapApproval(owner, address(t), amount, nonce, deadline));
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(PASSKEY_PK, digest);
            sig = abi.encodePacked(r, s, v);
        }
        vm.prank(owner);
        try t.requestUnwrap(amount, nonce, deadline, sig) {
            if (!sign) _fail("8: an unwrap started without the passkey");
        } catch {}
    }

    function owner_finishUnwrap(uint256 tokenIdx) external {
        vm.prank(owner);
        _token(tokenIdx).finishUnwrap();
    }

    // ---------------------------------------------------------------- agent key (and attacker)

    /// @dev Invariants 2 and 18: the agent alone stays within the budget, and pays an untrusted receiver only
    /// through a hold (the discretionary amount is zero).
    function agent_pay(uint256 tokenIdx, uint256 to, uint256 amount) external {
        ProtectedToken t = _token(tokenIdx);
        address receiver = _receiver(to);
        amount = bound(amount, 1, t.balanceOf(owner) + 1);
        vm.prank(agent);
        try t.pay(receiver, amount) returns (uint256 id) {
            _countAgentSpend(t.asset(), amount, true);
            _record(t, id);
            if (t.statusOf(id) != PaymentStatus.Held && receiver != seller) {
                _fail("18: an untrusted receiver was paid at once");
            }
        } catch {}
    }

    /// @dev Over the budget, only with the passkey (invariant 3), and it does not count as the agent alone.
    function agent_payApproved(uint256 tokenIdx, uint256 to, uint256 amount) external {
        ProtectedToken t = _token(tokenIdx);
        address receiver = _receiver(to);
        amount = bound(amount, 1, t.balanceOf(owner) + 1);
        uint256 nonce = ++_nonce;
        uint64 deadline = uint64(block.timestamp + 1 hours);
        bytes32 digest = t.passkeyApprovalDigest(PasskeyApproval(owner, address(t), receiver, amount, nonce, deadline));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(PASSKEY_PK, digest);
        vm.prank(agent);
        try t.payApproved(receiver, amount, nonce, deadline, abi.encodePacked(r, s, v)) returns (uint256 id) {
            _countAgentSpend(t.asset(), amount, false);
            _approved[t][id] = true;
            _record(t, id);
        } catch {}
    }

    /// @dev Invariants 11 and 15: the output goes to the owner, at least the minimum, or nothing happens.
    function agent_swap(uint256 tokenIdx, uint256 amount) external {
        ProtectedToken t = _token(tokenIdx);
        ProtectedToken other = t == bEth ? bUsdc : bEth;
        amount = bound(amount, 1, t.balanceOf(owner) + 1);
        uint256 minimum = price.minimumOut(t.asset(), other.asset(), amount, 100);
        uint256 ownerBefore = other.balanceOf(owner);
        uint256 agentBefore = other.balanceOf(agent);
        vm.prank(agent);
        try t.swap(other.asset(), amount) returns (uint256 out) {
            _countAgentSpend(t.asset(), amount, true);
            if (other.balanceOf(owner) != ownerBefore + out) _fail("11: swap output not credited to the owner");
            if (other.balanceOf(agent) != agentBefore) _fail("11: swap output went to the key");
            if (out < minimum) _fail("15: a swap returned less than the minimum");
        } catch {}
    }

    /// @dev Invariants 7, 8 and 14: everything the agent key must never be able to do.
    function agent_tryForbidden(uint256 which, uint256 tokenIdx) external {
        ProtectedToken t = _token(tokenIdx);
        Budget memory b = policy.budgetOf(owner, agent);
        b.perWindow *= 10;
        bytes[] memory none = new bytes[](0);
        address target;
        bytes memory data;
        string memory rule;
        which %= 10;
        if (which == 0) (target, data, rule) = (address(t), abi.encodeCall(t.approve, (agent, 1)), "14: approve");
        if (which == 1) {
            (target, data, rule) =
            (address(t), abi.encodeCall(t.permit, (owner, agent, 1, type(uint256).max, 27, 0, 0)), "14: permit");
        }
        if (which == 2) {
            (target, data, rule) =
            (address(policy), abi.encodeCall(policy.setBudget, (owner, agent, b, none)), "7: setBudget");
        }
        if (which == 3) {
            (target, data, rule) =
            (address(policy), abi.encodeCall(policy.setTrusted, (owner, agent, true, none)), "7: setTrusted");
        }
        if (which == 4) {
            (target, data, rule) =
            (address(policy), abi.encodeCall(policy.setHoldLength, (owner, 1, none)), "7: setHoldLength");
        }
        if (which == 5) {
            (target, data, rule) =
            (address(policy), abi.encodeCall(policy.setPair, (owner, usdc, usdc, true, none)), "7: setPair");
        }
        if (which == 6) {
            (target, data, rule) = (address(reg), abi.encodeCall(reg.addAgentKey, (owner, agent, none)), "7: add key");
        }
        if (which == 7) {
            (target, data, rule) =
            (address(reg), abi.encodeCall(reg.removeWatcher, (owner, watcher, none)), "7: remove watcher");
        }
        if (which == 8) {
            (target, data, rule) =
            (address(t), abi.encodeCall(t.requestUnwrap, (1, ++_nonce, type(uint64).max, "")), "8: agent unwrap");
        }
        if (which == 9) {
            (ProtectedToken held, uint256 id) = heldAt(tokenIdx);
            if (id == 0) return;
            (target, data, rule) = (address(held), abi.encodeCall(t.cancel, (id)), "19: the agent cancelled a payment");
        }
        vm.prank(agent);
        (bool ok,) = target.call(data);
        if (ok) _fail(rule);
    }

    // ---------------------------------------------------------------- receivers

    /// @dev Invariant 5: a receiver can move only its settled balance, never a held one.
    function receiver_transfer(uint256 tokenIdx, uint256 from, uint256 to, uint256 amount) external {
        ProtectedToken t = _token(tokenIdx);
        address sender = _receiver(from);
        uint256 settled = t.balanceOf(sender);
        amount = bound(amount, 1, settled + t.heldBalanceOf(sender) + 1);
        vm.prank(sender);
        try t.transfer(_receiver(to), amount) {
            if (amount > settled) _fail("5: held tokens moved");
        } catch {}
    }

    /// @dev Invariant 8: a plain holder unwraps its own settled balance, never a held one.
    function receiver_unwrap(uint256 tokenIdx, uint256 who, uint256 amount) external {
        ProtectedToken t = _token(tokenIdx);
        address r = _receiver(who);
        if (t.pendingUnwrapOf(r).amount != 0) {
            vm.warp(block.timestamp + policy.unwrapDelay());
            vm.prank(r);
            t.finishUnwrap();
            return;
        }
        uint256 settled = t.balanceOf(r);
        amount = bound(amount, 1, settled + t.heldBalanceOf(r) + 1);
        vm.prank(r);
        try t.requestUnwrap(amount, 0, 0, "") {
            if (amount > settled) _fail("8: held tokens set aside for unwrap");
        } catch {}
    }

    // ---------------------------------------------------------------- watcher

    /// @dev Invariant 19: a watcher's call only ever returns money to the sender. Nobody else's settled balance
    /// changes, held balances only shrink, and nothing enters or leaves a vault.
    function watcher_act(uint256 which, uint256 arg) external {
        uint256[2][6] memory before = _snapshot();
        uint256[2] memory supply = [bEth.totalSupply(), bUsdc.totalSupply()];
        ProtectedToken t = _token(arg);
        vm.startPrank(watcher);
        which %= 4;
        if (which == 0) {
            (ProtectedToken held, uint256 id) = heldAt(arg);
            if (id != 0) {
                try held.cancel(id) {} catch {}
            }
        } else if (which == 1) {
            try t.cancelTo(owner, _receiver(arg)) {} catch {}
        } else if (which == 2) {
            try t.cancelSince(owner, uint64(block.timestamp - bound(arg, 0, block.timestamp))) {} catch {}
        } else {
            try t.cancelUnwrap(owner) {} catch {}
        }
        vm.stopPrank();
        uint256[2][6] memory afterward = _snapshot();
        if (bEth.totalSupply() != supply[0] || bUsdc.totalSupply() != supply[1]) _fail("19: watcher changed supply");
        for (uint256 a = 1; a < 6; ++a) {
            for (uint256 k; k < 2; ++k) {
                if (afterward[a][k] > before[a][k]) _fail("19: watcher credited someone other than the sender");
            }
        }
        for (uint256 k; k < 2; ++k) {
            if (afterward[0][k] < before[0][k]) _fail("19: watcher took from the sender");
        }
    }

    /// @dev For the sender, settled balance per token. For everyone else, settled plus held: a watcher may shrink
    /// what is held, never add to anything.
    function _snapshot() internal view returns (uint256[2][6] memory s) {
        address[6] memory who = [owner, agent, seller, strangers[0], strangers[1], strangers[2]];
        for (uint256 a; a < 6; ++a) {
            for (uint256 k; k < 2; ++k) {
                ProtectedToken t = _token(k);
                s[a][k] = a == 0 ? t.balanceOf(who[a]) : t.balanceOf(who[a]) + t.heldBalanceOf(who[a]);
            }
        }
    }

    // ---------------------------------------------------------------- rule keys

    /// @dev A tightening applies at once: a longer hold for later payments.
    function ruleKeys_lengthenHold(uint64 extra) external {
        uint64 length = policy.holdLengthOf(owner) + uint64(bound(extra, 1, 1 days));
        bytes memory change = abi.encodeWithSelector(policy.setHoldLength.selector, owner, length);
        bytes32 digest = policy.changeDigest(owner, change);
        bytes[] memory sigs = new bytes[](2);
        for (uint256 i; i < 2; ++i) {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(rulePks[i], digest);
            sigs[i] = abi.encodePacked(r, s, v);
        }
        policy.setHoldLength(owner, length, sigs);
    }

    // ---------------------------------------------------------------- clock and market

    function warp(uint256 seconds_) external {
        vm.warp(block.timestamp + bound(seconds_, 1, 2 days));
    }

    /// @dev The pool pays up to 3% short; the vault allows 1%.
    function market_setShort(uint256 bps) external {
        router.setShort(bound(bps, 0, 300));
    }

    function heldCount() external view returns (uint256) {
        return _heldId.length;
    }
}

/// @notice The README's invariants checked after every call, across every actor. See the README's table.
contract SystemInvariantTest is SwapSetup {
    SystemHandler handler;
    MockRouter mockRouter;
    MockSwapPrice mockPrice;
    address watcher = makeAddr("watcher");
    address seller = makeAddr("seller");

    function _market() internal override {
        usdc = address(new MockERC20());
        weth = address(new MockWETH());
        mockPrice = new MockSwapPrice(weth, address(new MockUniswapV3Pool(usdc, weth, 0)));
        mockPrice.setRate(usdc, 1e18);
        mockPrice.setRate(weth, 3000e6);
        mockRouter = new MockRouter(mockPrice);
        router = address(mockRouter);
        price = address(mockPrice);
        vm.deal(weth, 1_000_000 ether);
    }

    function setUp() public override {
        super.setUp();
        bytes memory appoint =
            abi.encode(address(reg), abi.encodeWithSelector(reg.appointWatcher.selector, owner, watcher));
        reg.appointWatcher(owner, watcher, _quorum(reg.changeDigest(owner, appoint)));
        Budget memory b = _budget(true);
        b.canPay = true;
        _loosen(abi.encodeCall(policy.setBudget, (owner, agent, b, new bytes[](0))));
        _loosen(abi.encodeCall(policy.setTrusted, (owner, seller, true, new bytes[](0))));

        handler = new SystemHandler(this, watcher, seller, rulePks);
        targetContract(address(handler));
    }

    /// @dev Invariant 1: in each vault, protected supply == reserves == asset held. Invariant 13: the adapter holds
    /// nothing between transactions.
    function invariant_01_13_BackedAndAdapterEmpty() public view {
        _assertBackedAndAdapterEmpty();
    }

    /// @dev Invariants 2, 5, 6, 7, 8, 11, 14, 15, 18, 19: checked around each call by the handler.
    function invariant_RulesCheckedAroundEachCall() public view {
        assertEq(handler.broken(), "");
    }

    /// @dev Invariant 2, directly: the policy's own counter never passes the window's budget.
    function invariant_02_UsageWithinBudget() public view {
        assertLe(handler.agentAloneSpent(), policy.budgetOf(owner, agent).perWindow);
    }

    /// @dev Invariant 5: every receiver's held balance is exactly its payments still in hold.
    function invariant_05_HeldBalanceIsPaymentsInHold() public view {
        address[4] memory receivers =
            [handler.strangers(0), handler.strangers(1), handler.strangers(2), handler.seller()];
        for (uint256 r; r < 4; ++r) {
            uint256[2] memory sum;
            for (uint256 i; i < handler.heldCount(); ++i) {
                (ProtectedToken t, uint256 id) = handler.heldAt(i);
                if (t.paymentOf(id).receiver == receivers[r] && t.statusOf(id) == PaymentStatus.Held) {
                    sum[t == bEth ? 0 : 1] += t.paymentOf(id).amount;
                }
            }
            assertEq(bEth.heldBalanceOf(receivers[r]), sum[0], "bETH held");
            assertEq(bUsdc.heldBalanceOf(receivers[r]), sum[1], "bUSDC held");
        }
    }

    /// @dev Every token is somewhere: settled, held, or set aside for an unwrap.
    function invariant_01_BalancesSumToSupply() public view {
        address[7] memory who =
            [owner, agent, watcher, handler.seller(), handler.strangers(0), handler.strangers(1), handler.strangers(2)];
        ProtectedToken[2] memory tokens = [bEth, bUsdc];
        for (uint256 k; k < 2; ++k) {
            uint256 sum;
            for (uint256 a; a < 7; ++a) {
                sum += tokens[k].balanceOf(who[a]) + tokens[k].heldBalanceOf(who[a])
                + tokens[k].pendingUnwrapOf(who[a]).amount;
            }
            assertEq(sum, tokens[k].totalSupply(), "balances != supply");
        }
    }
}
