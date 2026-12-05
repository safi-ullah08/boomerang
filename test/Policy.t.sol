// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Test, Vm} from "forge-std/Test.sol";
import {Policy} from "../src/Policy.sol";
import {EnsLib} from "../src/libraries/EnsLib.sol";
import {KeyRegistry} from "../src/KeyRegistry.sol";
import {Vault} from "../src/Vault.sol";
import {VaultFactory} from "../src/VaultFactory.sol";
import {IPolicy} from "../src/interfaces/IPolicy.sol";
import {Action, ActionKind, Budget, BudgetUsage, Decision, PasskeyPublicKey} from "../src/interfaces/Types.sol";
import {MockUniversalResolver} from "./mocks/MockUniversalResolver.sol";
import {MockPriceReference} from "./mocks/MockPriceReference.sol";
import {MockProtectedToken} from "./mocks/MockProtectedToken.sol";

contract PolicyTest is Test {
    uint64 constant LOOSENING_DELAY = 1 days;
    uint256 constant PASSKEY_PK = 0xA11CE;
    uint256 constant USDC_RATE = 1e18; // 1 unit of USDC is 1 unit of USDC
    uint256 constant ETH_RATE = 3000e6; // 1e18 wei is 3000 USDC

    KeyRegistry reg;
    MockPriceReference price;
    VaultFactory factory;
    Policy policy;
    MockProtectedToken bUsdc;
    MockProtectedToken bEth;

    address usdc = makeAddr("usdc");
    address weth = makeAddr("weth");
    address noPoolAsset = makeAddr("noPoolAsset");
    address owner = makeAddr("owner");
    address agent = makeAddr("agent");
    address seller = makeAddr("seller");
    address stranger = makeAddr("stranger");
    uint256[3] rulePks;
    address[] ruleKeys;

    function setUp() public {
        reg = new KeyRegistry(LOOSENING_DELAY, 7 days);
        price = new MockPriceReference();
        price.setRate(usdc, USDC_RATE);
        price.setRate(address(0), ETH_RATE);
        // The factory and the policy each need the other's address: predict the policy's, as the deploy script will.
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        factory = new VaultFactory(address(price), new address[](0), address(reg), predicted);
        policy = new Policy(address(reg), address(price), address(factory));
        assertEq(address(policy), predicted);
        bUsdc = _token(usdc);
        bEth = _token(address(0));
        _token(noPoolAsset);

        for (uint256 i; i < 3; ++i) {
            (address k, uint256 pk) = makeAddrAndKey(string.concat("rule", vm.toString(i)));
            rulePks[i] = pk;
            ruleKeys.push(k);
        }
        Vm.Wallet memory w = vm.createWallet(PASSKEY_PK);
        vm.prank(owner);
        reg.register(PasskeyPublicKey(w.publicKeyX, w.publicKeyY), ruleKeys);

        // addAgentKey's change is the call without its signature array.
        bytes memory addAgent = abi.encode(address(reg), abi.encodeWithSelector(reg.addAgentKey.selector, owner, agent));
        uint256 id = reg.addAgentKey(owner, agent, _regQuorum(addAgent));
        vm.warp(block.timestamp + LOOSENING_DELAY);
        reg.execute(id, addAgent);

        _loosen(abi.encodeCall(policy.setTrusted, (owner, seller, true, new bytes[](0))));
    }

    // ---------------------------------------------------------------- helpers

    function _token(address asset) internal returns (MockProtectedToken t) {
        address vault = factory.create(asset);
        t = new MockProtectedToken(asset, policy);
        // The factory already bound the real token; point the vault at the mock instead (`token` is slot 0).
        vm.store(vault, bytes32(0), bytes32(uint256(uint160(address(t)))));
    }

    function _sig(uint256 pk, bytes32 hash) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, hash);
        return abi.encodePacked(r, s, v);
    }

    function _two(bytes32 hash) internal view returns (bytes[] memory s) {
        s = new bytes[](2);
        s[0] = _sig(rulePks[0], hash);
        s[1] = _sig(rulePks[2], hash);
    }

    function _regQuorum(bytes memory change) internal view returns (bytes[] memory) {
        return _two(reg.changeDigest(owner, change));
    }

    /// @dev Rule key signatures over a policy change, at the owner's current policy nonce.
    function _quorum(bytes memory change) internal view returns (bytes[] memory) {
        return _two(policy.changeDigest(owner, change));
    }

    /// @dev Runs a loosening through the real key registry: propose, wait out the delay, execute.
    function _loosen(bytes memory data) internal {
        bytes memory change = abi.encode(address(policy), data);
        uint256 id = reg.proposeLoosening(owner, change, _regQuorum(change));
        vm.warp(block.timestamp + LOOSENING_DELAY);
        reg.execute(id, change);
    }

    function _budget(uint256 perWindow) internal view returns (Budget memory b) {
        b.perWindow = perWindow;
        b.window = 1 days;
        b.expiry = uint64(block.timestamp + 365 days);
        b.canPay = true;
    }

    function _setBudget(Budget memory b) internal {
        _loosen(abi.encodeCall(policy.setBudget, (owner, agent, b, new bytes[](0))));
    }

    function _pay(address to, uint256 amount) internal pure returns (Action memory a) {
        a = Action(ActionKind.Pay, address(0), address(0), to, address(0), amount, address(0), false);
    }

    function _agentPay(address to, uint256 usdcAmount) internal view returns (Action memory a) {
        a = Action(ActionKind.Pay, agent, owner, to, usdc, usdcAmount, address(0), false);
    }

    function _approved(Action memory a) internal pure returns (Action memory) {
        a.passkeyApproved = true;
        return a;
    }

    function _spend(Action memory a) internal returns (Decision) {
        return a.asset == address(0) ? bEth.spend(a) : bUsdc.spend(a);
    }

    function _eq(Decision got, Decision want) internal pure {
        assertEq(uint8(got), uint8(want));
    }

    // ---------------------------------------------------------------- defaults

    function test_Defaults() public view {
        assertEq(policy.holdLengthOf(owner), 12 hours);
        assertEq(policy.unwrapDelay(), 12 hours);
        Budget memory b = policy.budgetOf(owner, agent);
        assertEq(b.perWindow, 0);
        assertEq(b.discretionary, 0);
        assertFalse(b.canPay);
        assertEq(policy.remaining(owner, agent), 0);
        assertTrue(policy.isTrusted(owner, seller));
    }

    function test_NoBudget_AgentCannotSpendAlone() public view {
        _eq(policy.check(_agentPay(seller, 1)), Decision.Reject);
    }

    // ---------------------------------------------------------------- capability

    function test_NoPayCapability_Rejects() public {
        Budget memory b = _budget(100e6);
        b.canPay = false;
        _setBudget(b);
        _eq(policy.check(_agentPay(seller, 1e6)), Decision.Reject);
        _eq(policy.check(_approved(_agentPay(seller, 1e6))), Decision.Reject);
    }

    function test_Swap_NeedsCapabilityAndPair() public {
        Action memory a = Action(ActionKind.Swap, agent, owner, address(0), usdc, 1e6, weth, false);
        _setBudget(_budget(100e6));
        _eq(policy.check(a), Decision.Reject); // no swap capability

        Budget memory b = _budget(100e6);
        b.canSwap = true;
        _setBudget(b);
        _eq(policy.check(a), Decision.Reject); // pair not approved

        _loosen(abi.encodeCall(policy.setPair, (owner, usdc, weth, true, new bytes[](0))));
        assertTrue(policy.isPairApproved(owner, usdc, weth));
        _eq(_spend(a), Decision.Settle);
        assertEq(policy.usageOf(owner, agent).spent, 1e6); // swaps count against the budget

        a.amount = 100e6;
        _eq(policy.check(a), Decision.Reject); // over budget
        _eq(policy.check(_approved(a)), Decision.Settle);
    }

    function test_Unwrap_OnlyWithPasskey() public view {
        Action memory a = Action(ActionKind.Unwrap, owner, owner, address(0), usdc, 1e6, address(0), false);
        _eq(policy.check(a), Decision.Reject);
        _eq(policy.check(_approved(a)), Decision.Settle);
        (a.key, a.passkeyApproved) = (agent, false); // the agent key alone can never unwrap
        _eq(policy.check(a), Decision.Reject);
    }

    // ---------------------------------------------------------------- the payment table

    function test_Row1_WithinBudget_Trusted_Settles() public {
        _setBudget(_budget(100e6));
        _eq(_spend(_agentPay(seller, 40e6)), Decision.Settle);
        assertEq(policy.remaining(owner, agent), 60e6);
    }

    function test_Row2_WithinBudget_Stranger_Holds() public {
        _setBudget(_budget(100e6));
        _eq(_spend(_agentPay(stranger, 40e6)), Decision.Hold);
        assertEq(policy.remaining(owner, agent), 60e6);
    }

    function test_Row3_AboveBudget_Trusted_SettlesWithPasskey() public {
        _setBudget(_budget(100e6));
        _eq(policy.check(_agentPay(seller, 150e6)), Decision.Reject);
        _eq(_spend(_approved(_agentPay(seller, 150e6))), Decision.Settle);
    }

    function test_Row4_AboveBudget_Stranger_HoldsWithPasskey() public {
        _setBudget(_budget(100e6));
        _eq(policy.check(_agentPay(stranger, 150e6)), Decision.Reject);
        _eq(_spend(_approved(_agentPay(stranger, 150e6))), Decision.Hold);
    }

    function test_Row5_BudgetUsedUp_RejectsUntilPasskeyOrReset() public {
        _setBudget(_budget(100e6));
        _eq(_spend(_agentPay(seller, 100e6)), Decision.Settle);
        assertEq(policy.remaining(owner, agent), 0);
        _eq(_spend(_agentPay(seller, 1)), Decision.Reject);
        _eq(_spend(_agentPay(stranger, 1)), Decision.Reject);
        _eq(_spend(_approved(_agentPay(seller, 1))), Decision.Settle);

        vm.warp(block.timestamp + 1 days);
        assertEq(policy.remaining(owner, agent), 100e6);
        _eq(_spend(_agentPay(seller, 1e6)), Decision.Settle);
        assertEq(policy.usageOf(owner, agent).spent, 1e6);
    }

    // ---------------------------------------------------------------- the budget

    function test_PerPaymentCap() public {
        Budget memory b = _budget(100e6);
        b.perPaymentCap = 10e6;
        _setBudget(b);
        _eq(policy.check(_agentPay(seller, 10e6)), Decision.Settle);
        _eq(policy.check(_agentPay(seller, 10e6 + 1)), Decision.Reject);
        _eq(policy.check(_approved(_agentPay(seller, 10e6 + 1))), Decision.Settle);
    }

    function test_Expiry_KeyCanSpendNothing_EvenWithPasskey() public {
        Budget memory b = _budget(100e6);
        b.canSwap = true;
        b.expiry = uint64(block.timestamp + 2 * LOOSENING_DELAY + 1 hours);
        _setBudget(b);
        _loosen(abi.encodeCall(policy.setPair, (owner, usdc, weth, true, new bytes[](0))));
        Action memory swap = Action(ActionKind.Swap, agent, owner, address(0), usdc, 1e6, weth, false);
        _eq(policy.check(_agentPay(seller, 1e6)), Decision.Settle);
        _eq(policy.check(_approved(_agentPay(stranger, 500e6))), Decision.Hold);
        _eq(policy.check(swap), Decision.Settle);
        vm.warp(b.expiry + 1);
        _eq(policy.check(_agentPay(seller, 1e6)), Decision.Reject);
        _eq(policy.check(_approved(_agentPay(seller, 1e6))), Decision.Reject);
        _eq(policy.check(_approved(_agentPay(stranger, 500e6))), Decision.Reject);
        _eq(policy.check(swap), Decision.Reject);
        _eq(policy.check(_approved(swap)), Decision.Reject);
        assertEq(policy.remaining(owner, agent), 0);
    }

    function test_CountedInUsdc_EthValuedByPriceReference() public {
        _setBudget(_budget(100e6)); // 100 USDC
        Action memory a = _agentPay(seller, 0.03 ether); // 90 USDC
        a.asset = address(0);
        _eq(_spend(a), Decision.Settle);
        assertEq(policy.remaining(owner, agent), 10e6);
        a.amount = 0.004 ether; // 12 USDC: over what is left
        _eq(policy.check(a), Decision.Reject);
        _eq(policy.check(_agentPay(seller, 10e6)), Decision.Settle); // one budget across assets
    }

    function test_AssetWithoutUsdcPool_RejectsAgent() public {
        _setBudget(_budget(100e6));
        Action memory a = _agentPay(seller, 1);
        a.asset = noPoolAsset;
        _eq(policy.check(a), Decision.Reject);
        _eq(policy.check(_approved(a)), Decision.Reject);
    }

    function test_ZeroWindow_IsALifetimeTotal() public {
        Budget memory b = _budget(10e6);
        b.window = 0;
        _setBudget(b);
        _eq(_spend(_agentPay(seller, 10e6)), Decision.Settle);
        vm.warp(block.timestamp + 1000 days - 1);
        _eq(policy.check(_agentPay(seller, 1)), Decision.Reject);
    }

    function test_CheckRecordsNothing() public {
        _setBudget(_budget(100e6));
        policy.check(_agentPay(seller, 40e6));
        assertEq(policy.usageOf(owner, agent).spent, 0);
    }

    function test_RejectRecordsNothing() public {
        _setBudget(_budget(100e6));
        _spend(_agentPay(seller, 101e6));
        assertEq(policy.usageOf(owner, agent).spent, 0);
    }

    /// @dev Invariant 3: nothing above the budget goes through without the passkey.
    function testFuzz_AboveBudget_RejectedWithoutPasskey(uint256 perWindow, uint256 spent, uint256 amount) public {
        perWindow = bound(perWindow, 1, 1e30);
        spent = bound(spent, 0, perWindow);
        amount = bound(amount, perWindow - spent + 1, 1e31);
        _setBudget(_budget(perWindow));
        if (spent != 0) _eq(_spend(_agentPay(seller, spent)), Decision.Settle);
        _eq(_spend(_agentPay(seller, amount)), Decision.Reject);
        _eq(_spend(_agentPay(stranger, amount)), Decision.Reject);
    }

    /// @dev Invariant 2: however the agent splits it, what it spends alone in a window never exceeds the total.
    function testFuzz_ManySmallPayments_NeverExceedWindow(uint256 perWindow, uint256 seed) public {
        perWindow = bound(perWindow, 1, 1000e6);
        _setBudget(_budget(perWindow));
        uint256 start = block.timestamp;
        uint256 total;
        for (uint256 i; i < 200; ++i) {
            uint256 amount = uint256(keccak256(abi.encode(seed, i))) % (perWindow / 50 + 2);
            address to = i % 2 == 0 ? seller : stranger;
            Decision d = _spend(_agentPay(to, amount));
            if (d != Decision.Reject) total += amount;
            vm.warp(block.timestamp + 1 minutes); // 200 minutes stay inside one day
        }
        assertLe(total, perWindow);
        assertLt(block.timestamp, start + 1 days);
    }

    // ---------------------------------------------------------------- discretionary amount

    function test_Discretionary_OffByDefault_StrangerHolds() public {
        _setBudget(_budget(100e6));
        _eq(_spend(_agentPay(stranger, 1e6)), Decision.Hold);
        assertEq(policy.usageOf(owner, agent).discretionarySpent, 0);
    }

    /// @dev Found by the system invariant suite: 1 wei of ETH is worth 0 USDC units, which used to fit inside a
    /// discretionary amount of 0 and settle at once. Dust now counts as one unit.
    function testFuzz_Dust_HoldsAndCounts(uint256 wei_) public {
        wei_ = bound(wei_, 1, 1e18 / ETH_RATE); // worth less than one USDC unit
        _setBudget(_budget(100e6));
        Action memory a = Action(ActionKind.Pay, agent, owner, stranger, address(0), wei_, address(0), false);
        _eq(_spend(a), Decision.Hold);
        assertEq(policy.usageOf(owner, agent).spent, 1);
    }

    function test_Discretionary_SettlesUntilUsedThenHolds() public {
        Budget memory b = _budget(100e6);
        b.discretionary = 5e6;
        _setBudget(b);

        vm.expectEmit(address(policy));
        emit Policy.DiscretionarySpent(owner, agent, stranger, 3e6);
        _eq(_spend(_agentPay(stranger, 3e6)), Decision.Settle);
        _eq(_spend(_agentPay(stranger, 2e6)), Decision.Settle);
        _eq(_spend(_agentPay(stranger, 1)), Decision.Hold);
        BudgetUsage memory u = policy.usageOf(owner, agent);
        assertEq(u.discretionarySpent, 5e6);
        assertEq(u.spent, 5e6 + 1); // also counted against the main budget

        // Trusted payments do not touch it.
        _eq(_spend(_agentPay(seller, 1e6)), Decision.Settle);
        assertEq(policy.usageOf(owner, agent).discretionarySpent, 5e6);
    }

    function test_Discretionary_NotUsedOnPasskeyPath() public {
        Budget memory b = _budget(10e6);
        b.discretionary = 50e6;
        _setBudget(b);
        _eq(_spend(_approved(_agentPay(stranger, 20e6))), Decision.Hold);
        assertEq(policy.usageOf(owner, agent).discretionarySpent, 0);
    }

    function test_Discretionary_RefillsOnlyOnReview() public {
        Budget memory b = _budget(100e6);
        b.discretionary = 5e6;
        _setBudget(b);
        _eq(_spend(_agentPay(stranger, 5e6)), Decision.Settle);

        vm.warp(block.timestamp + 30 days); // the clock does not refill it
        _eq(_spend(_agentPay(stranger, 1e6)), Decision.Hold);

        bytes memory change = abi.encodeWithSelector(policy.clearReview.selector, owner, agent);
        bytes memory sig = _sig(PASSKEY_PK, policy.changeDigest(owner, change));
        vm.expectEmit(address(policy));
        emit IPolicy.ReviewCleared(owner, agent);
        policy.clearReview(owner, agent, sig);
        assertEq(policy.usageOf(owner, agent).discretionarySpent, 0);
        _eq(_spend(_agentPay(stranger, 5e6)), Decision.Settle);

        vm.expectRevert(IPolicy.NotAuthorised.selector); // the signature works once
        policy.clearReview(owner, agent, sig);
    }

    function test_ClearReview_RejectsWrongSigner() public {
        bytes memory change = abi.encodeWithSelector(policy.clearReview.selector, owner, agent);
        bytes32 digest = policy.changeDigest(owner, change);
        vm.expectRevert(IPolicy.NotAuthorised.selector);
        policy.clearReview(owner, agent, _sig(rulePks[0], digest));
    }

    /// @dev Invariant 18: without a review, instant payments to strangers never exceed the discretionary amount,
    /// whatever the windows do.
    function testFuzz_DiscretionaryNeverExceeded(uint256 discretionary, uint256 seed) public {
        discretionary = bound(discretionary, 0, 50e6);
        Budget memory b = _budget(1000e6);
        b.discretionary = discretionary;
        _setBudget(b);
        uint256 instant;
        for (uint256 i; i < 100; ++i) {
            uint256 amount = uint256(keccak256(abi.encode(seed, i))) % 3e6;
            if (_spend(_agentPay(stranger, amount)) == Decision.Settle) instant += amount;
            vm.warp(block.timestamp + 6 hours);
        }
        assertLe(instant, discretionary);
    }

    // ---------------------------------------------------------------- paying from the owner's own account

    function test_PlainHolder_Settles() public view {
        Action memory a = _pay(stranger, 1e6);
        (a.key, a.owner, a.asset) = (seller, seller, usdc);
        _eq(policy.check(a), Decision.Settle);
    }

    function test_RegisteredOwnerDirect_NeedsPasskey() public view {
        Action memory a = _pay(seller, 1e6);
        (a.key, a.owner, a.asset) = (owner, owner, usdc);
        _eq(policy.check(a), Decision.Reject);
        _eq(policy.check(_approved(a)), Decision.Settle);
        a.recipient = stranger;
        _eq(policy.check(_approved(a)), Decision.Hold);
    }

    function test_AgentKeyForAnotherOwner_Rejects() public {
        _setBudget(_budget(100e6));
        Action memory a = _agentPay(seller, 1e6);
        a.owner = stranger;
        _eq(policy.check(a), Decision.Reject);
    }

    function test_RevokedAgentKey_CannotSpendOwnersBalance() public {
        _setBudget(_budget(100e6));
        bytes memory change =
            abi.encode(address(reg), abi.encodeWithSelector(reg.revokeAgentKey.selector, owner, agent));
        reg.revokeAgentKey(owner, agent, _regQuorum(change));
        _eq(policy.check(_agentPay(seller, 1e6)), Decision.Reject);
    }

    // ---------------------------------------------------------------- spend: only a real protected token

    function test_Spend_RejectsOtherCallers() public {
        Action memory a = _agentPay(seller, 1e6);
        vm.expectRevert();
        policy.spend(a); // the test contract has no asset()

        MockProtectedToken fake = new MockProtectedToken(usdc, policy);
        vm.expectRevert(IPolicy.NotAuthorised.selector);
        fake.spend(a);

        MockProtectedToken orphan = new MockProtectedToken(makeAddr("noVault"), policy);
        a.asset = orphan.asset();
        vm.expectRevert(IPolicy.NotAuthorised.selector);
        orphan.spend(a);
    }

    function test_Spend_RejectsActionForAnotherAsset() public {
        _setBudget(_budget(100e6));
        Action memory a = _agentPay(seller, 1e6);
        a.asset = address(0);
        vm.expectRevert(IPolicy.NotAuthorised.selector);
        bUsdc.spend(a);
    }

    // ---------------------------------------------------------------- rule changes

    function test_Tightening_AppliesAtOnce() public {
        Budget memory b = _budget(100e6);
        b.canSwap = true;
        b.discretionary = 5e6;
        _setBudget(b);
        _loosen(abi.encodeCall(policy.setPair, (owner, usdc, weth, true, new bytes[](0))));

        b.perWindow = 50e6;
        b.window = 2 days;
        b.perPaymentCap = 10e6;
        b.expiry -= 1;
        b.canSwap = false;
        b.discretionary = 0;
        policy.setBudget(owner, agent, b, _quorum(abi.encodeWithSelector(policy.setBudget.selector, owner, agent, b)));
        assertEq(policy.budgetOf(owner, agent).perWindow, 50e6);

        policy.setTrusted(
            owner, seller, false, _quorum(abi.encodeWithSelector(policy.setTrusted.selector, owner, seller, false))
        );
        assertFalse(policy.isTrusted(owner, seller));

        policy.setHoldLength(
            owner, 1 days, _quorum(abi.encodeWithSelector(policy.setHoldLength.selector, owner, uint64(1 days)))
        );
        assertEq(policy.holdLengthOf(owner), 1 days);

        policy.setPair(
            owner, usdc, weth, false, _quorum(abi.encodeWithSelector(policy.setPair.selector, owner, usdc, weth, false))
        );
        assertFalse(policy.isPairApproved(owner, usdc, weth));
        assertEq(policy.nonceOf(owner), 4);
    }

    function test_Loosening_MustWaitOutDelay() public {
        _setBudget(_budget(100e6));
        Budget memory b = policy.budgetOf(owner, agent);
        b.perWindow += 1;
        _expectLooseningBudget(b);
        b = policy.budgetOf(owner, agent);
        b.window -= 1;
        _expectLooseningBudget(b);
        b.window = 0; // a window that never resets is tighter
        policy.setBudget(owner, agent, b, _quorum(abi.encodeWithSelector(policy.setBudget.selector, owner, agent, b)));
        b.window = 1 days;
        _expectLooseningBudget(b);
        b = policy.budgetOf(owner, agent);
        b.perPaymentCap = 1; // a cap where there was none is tighter ...
        policy.setBudget(owner, agent, b, _quorum(abi.encodeWithSelector(policy.setBudget.selector, owner, agent, b)));
        b.perPaymentCap = 2; // ... raising it is looser
        _expectLooseningBudget(b);
        b.perPaymentCap = 0; // and removing it is looser still
        _expectLooseningBudget(b);
        b = policy.budgetOf(owner, agent);
        b.expiry += 1;
        _expectLooseningBudget(b);
        b = policy.budgetOf(owner, agent);
        b.canSwap = true;
        _expectLooseningBudget(b);
        b = policy.budgetOf(owner, agent);
        b.discretionary = 1;
        _expectLooseningBudget(b);
        b = policy.budgetOf(owner, agent);
        b.perWindow -= 1; // mixed: one tighter, one looser
        b.discretionary = 1;
        _expectLooseningBudget(b);

        bytes[] memory s = _quorum(abi.encodeWithSelector(policy.setTrusted.selector, owner, stranger, true));
        vm.expectRevert(IPolicy.MustWaitOutDelay.selector);
        policy.setTrusted(owner, stranger, true, s);

        s = _quorum(abi.encodeWithSelector(policy.setHoldLength.selector, owner, uint64(1 hours)));
        vm.expectRevert(IPolicy.MustWaitOutDelay.selector);
        policy.setHoldLength(owner, 1 hours, s);

        s = _quorum(abi.encodeWithSelector(policy.setPair.selector, owner, usdc, weth, true));
        vm.expectRevert(IPolicy.MustWaitOutDelay.selector);
        policy.setPair(owner, usdc, weth, true, s);
    }

    function _expectLooseningBudget(Budget memory b) internal {
        bytes[] memory s = _quorum(abi.encodeWithSelector(policy.setBudget.selector, owner, agent, b));
        vm.expectRevert(IPolicy.MustWaitOutDelay.selector);
        policy.setBudget(owner, agent, b, s);
    }

    /// @dev A real loosening, end to end: proposed with rule key signatures to the registry, waited out, executed.
    function test_Loosening_EndToEndThroughKeyRegistry() public {
        bytes memory data = abi.encodeCall(policy.setHoldLength, (owner, uint64(1 hours), new bytes[](0)));
        bytes memory change = abi.encode(address(policy), data);
        uint256 id = reg.proposeLoosening(owner, change, _regQuorum(change));

        vm.expectRevert(); // not ready yet
        reg.execute(id, change);
        assertEq(policy.holdLengthOf(owner), 12 hours);

        vm.warp(block.timestamp + LOOSENING_DELAY);
        vm.expectEmit(address(policy));
        emit IPolicy.HoldLengthSet(owner, 1 hours);
        reg.execute(id, change);
        assertEq(policy.holdLengthOf(owner), 1 hours);
    }

    function test_RuleChange_NeedsQuorum() public {
        bytes memory change = abi.encodeWithSelector(policy.setTrusted.selector, owner, seller, false);
        bytes32 digest = policy.changeDigest(owner, change);
        bytes[] memory one = new bytes[](1);
        one[0] = _sig(rulePks[0], digest);
        vm.expectRevert(IPolicy.NotAuthorised.selector);
        policy.setTrusted(owner, seller, false, one);

        // The agent key can never sign a rule change (invariant 7).
        bytes[] memory withAgent = new bytes[](2);
        withAgent[0] = one[0];
        (, uint256 agentPk) = makeAddrAndKey("agent");
        withAgent[1] = _sig(agentPk, digest);
        vm.expectRevert(IPolicy.NotAuthorised.selector);
        policy.setTrusted(owner, seller, false, withAgent);

        // Signatures over a different change do not count.
        bytes[] memory other = _quorum(abi.encodeWithSelector(policy.setTrusted.selector, owner, stranger, false));
        vm.expectRevert(IPolicy.NotAuthorised.selector);
        policy.setTrusted(owner, seller, false, other);
    }

    function test_RuleChange_SignatureWorksOnce() public {
        bytes[] memory s = _quorum(abi.encodeWithSelector(policy.setTrusted.selector, owner, seller, false));
        policy.setTrusted(owner, seller, false, s);
        vm.expectRevert(IPolicy.NotAuthorised.selector);
        policy.setTrusted(owner, seller, false, s);
    }

    function test_Registry_AppliesWithoutSignatures() public {
        vm.prank(address(reg));
        policy.setTrusted(owner, stranger, true, new bytes[](0));
        assertTrue(policy.isTrusted(owner, stranger));
        assertEq(policy.nonceOf(owner), 0);
    }

    function test_HoldLength_ZeroMeansDefault() public {
        vm.prank(address(reg));
        policy.setHoldLength(owner, 1 days, new bytes[](0));
        // Back to the default is shorter, so a loosening.
        bytes[] memory s = _quorum(abi.encodeWithSelector(policy.setHoldLength.selector, owner, uint64(0)));
        vm.expectRevert(IPolicy.MustWaitOutDelay.selector);
        policy.setHoldLength(owner, 0, s);
        vm.prank(address(reg));
        policy.setHoldLength(owner, 0, new bytes[](0));
        assertEq(policy.holdLengthOf(owner), 12 hours);
    }

    /// @dev A budget change keeps what was already spent in the window: a cancel or a rule change never hands the
    /// allowance back.
    function test_BudgetChange_KeepsSpent() public {
        _setBudget(_budget(100e6));
        _spend(_agentPay(seller, 80e6));
        Budget memory b = _budget(100e6);
        b.expiry = policy.budgetOf(owner, agent).expiry;
        b.perWindow = 90e6;
        policy.setBudget(owner, agent, b, _quorum(abi.encodeWithSelector(policy.setBudget.selector, owner, agent, b)));
        assertEq(policy.remaining(owner, agent), 10e6);
    }

    // ---------------------------------------------------------------- trusted ENS names (#15)

    MockUniversalResolver ur;

    /// @dev A mock UniversalResolver at the real one's address, with "shop.eth" resolving to `shopAddr`.
    function _ens(address shopAddr) internal returns (bytes32 node) {
        vm.etch(policy.UNIVERSAL_RESOLVER(), address(new MockUniversalResolver()).code);
        ur = MockUniversalResolver(policy.UNIVERSAL_RESOLVER());
        node = vm.ensNamehash("shop.eth");
        ur.setAddr(node, shopAddr);
    }

    function _trustName(string memory name) internal {
        _loosen(abi.encodeCall(policy.setTrustedName, (owner, name, true, new bytes[](0))));
    }

    function test_DnsEncode() public {
        assertEq(policy.dnsEncode("shop.eth"), hex"0473686f700365746800");
        assertEq(policy.dnsEncode("a.bc.eth"), hex"016102626303657468" hex"00");
        assertEq(policy.dnsEncode(""), hex"00");
        vm.expectRevert(EnsLib.InvalidName.selector);
        policy.dnsEncode("shop..eth");
    }

    function test_ResolveName_MatchesWhatPaymentsSee() public {
        address shop = makeAddr("shop");
        _ens(shop);
        assertEq(policy.resolveName("shop.eth"), shop);
        assertEq(policy.resolveName("nobody.eth"), address(0));
    }

    function test_Namehash_MatchesEns() public view {
        string[4] memory names = ["shop.eth", "pay.shop.eth", "eth", ""];
        for (uint256 i; i < names.length; ++i) {
            assertEq(policy.namehash(names[i]), vm.ensNamehash(names[i]), names[i]);
        }
    }

    function test_TrustedName_AddedByNameResolvesToTheRightAddress() public {
        address shop = makeAddr("shop");
        bytes32 node = _ens(shop);
        _setBudget(_budget(100e6));
        _eq(_spend(_agentPay(shop, 40e6)), Decision.Hold);

        _trustName("shop.eth");
        assertEq(policy.trustedNamesOf(owner)[0], node);
        assertTrue(policy.isTrusted(owner, shop));
        _eq(_spend(_agentPay(shop, 40e6)), Decision.Settle);
    }

    function test_TrustedName_IsALoosening() public {
        _ens(makeAddr("shop"));
        bytes memory change = abi.encodeWithSelector(policy.setTrustedName.selector, owner, "shop.eth", true);
        bytes[] memory sigs = _quorum(change);
        vm.expectRevert(IPolicy.MustWaitOutDelay.selector);
        policy.setTrustedName(owner, "shop.eth", true, sigs);
    }

    function test_TrustedName_FollowsTheNameWhenItsAddressChanges() public {
        address shop = makeAddr("shop");
        address moved = makeAddr("moved");
        bytes32 node = _ens(shop);
        _trustName("shop.eth");
        _setBudget(_budget(100e6));

        ur.setAddr(node, moved);
        assertFalse(policy.isTrusted(owner, shop));
        assertTrue(policy.isTrusted(owner, moved));
        _eq(_spend(_agentPay(shop, 10e6)), Decision.Hold);
        _eq(_spend(_agentPay(moved, 10e6)), Decision.Settle);
    }

    /// A name that stops resolving trusts nobody, and a broken resolver never blocks a payment: it is held.
    function test_TrustedName_StopsResolving_PaymentsAreHeld() public {
        address shop = makeAddr("shop");
        bytes32 node = _ens(shop);
        _trustName("shop.eth");
        _setBudget(_budget(100e6));

        ur.setAddr(node, address(0)); // no record: the UniversalResolver reverts
        assertFalse(policy.isTrusted(owner, shop));
        _eq(_spend(_agentPay(shop, 10e6)), Decision.Hold);

        ur.setAddr(node, shop);
        ur.breakIt();
        assertFalse(policy.isTrusted(owner, shop));
        _eq(_spend(_agentPay(shop, 10e6)), Decision.Hold);
        assertFalse(policy.isTrusted(owner, address(0)));
    }

    function test_TrustedName_RemovingIsATighteningAndAppliesAtOnce() public {
        address shop = makeAddr("shop");
        _ens(shop);
        _trustName("shop.eth");
        bytes memory change = abi.encodeWithSelector(policy.setTrustedName.selector, owner, "shop.eth", false);
        policy.setTrustedName(owner, "shop.eth", false, _quorum(change));
        assertFalse(policy.isTrusted(owner, shop));
        assertEq(policy.trustedNamesOf(owner).length, 0);
    }

    function test_TrustedName_ListIsCapped() public {
        _ens(makeAddr("shop"));
        for (uint256 i; i < policy.MAX_TRUSTED_NAMES(); ++i) {
            _trustName(string.concat("n", vm.toString(i), ".eth"));
        }
        bytes memory change = abi.encode(
            address(policy), abi.encodeCall(policy.setTrustedName, (owner, "onemore.eth", true, new bytes[](0)))
        );
        uint256 id = reg.proposeLoosening(owner, change, _regQuorum(change));
        vm.warp(block.timestamp + LOOSENING_DELAY);
        vm.expectRevert();
        reg.execute(id, change);
    }

    function test_TrustedName_WithoutEnsOnTheChainTrustsNobody() public {
        _trustName("shop.eth");
        assertFalse(policy.isTrusted(owner, makeAddr("shop")));
    }
}
