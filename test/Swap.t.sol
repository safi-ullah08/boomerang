// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Test, Vm} from "forge-std/Test.sol";
import {KeyRegistry} from "../src/KeyRegistry.sol";
import {Policy} from "../src/Policy.sol";
import {ProtectedToken} from "../src/ProtectedToken.sol";
import {SwapAdapter} from "../src/SwapAdapter.sol";
import {ISaucerSwapRouter, SaucerSwapAdapter} from "../src/SaucerSwapAdapter.sol";
import {VaultFactory} from "../src/VaultFactory.sol";
import {Vault} from "../src/Vault.sol";
import {IAdapter} from "../src/interfaces/IAdapter.sol";
import {IPriceReference} from "../src/interfaces/IPriceReference.sol";
import {IProtectedToken} from "../src/interfaces/IProtectedToken.sol";
import {IVault} from "../src/interfaces/IVault.sol";
import {IERC20} from "../src/interfaces/external/IERC20.sol";
import {ISwapRouter} from "../src/interfaces/external/ISwapRouter.sol";
import {Budget, PasskeyPublicKey} from "../src/interfaces/Types.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockUniswapV3Pool} from "./mocks/MockUniswapV3Pool.sol";

// ---------------------------------------------------------------- mocks

contract MockWETH is MockERC20 {
    function deposit() external payable {
        _bal[msg.sender] += msg.value;
    }

    function withdraw(uint256 amount) external {
        _bal[msg.sender] -= amount;
        (bool ok,) = msg.sender.call{value: amount}("");
        require(ok);
    }
}

/// @dev Prices every asset in USDC at a rate the test sets, like the real reference does from the pool's average.
/// Native ETH is priced as WETH.
contract MockSwapPrice {
    address public immutable weth;
    address public immutable pool;
    mapping(address asset => uint256) public rate; // USDC units per 1e18 units

    constructor(address weth_, address pool_) {
        weth = weth_;
        pool = pool_;
    }

    function setRate(address asset, uint256 usdcPer1e18) external {
        rate[asset] = usdcPer1e18;
    }

    function rateOf(address asset) public view returns (uint256) {
        return rate[asset == address(0) ? weth : asset];
    }

    function quote(address assetIn, address assetOut, uint256 amount) public view returns (uint256) {
        return amount * rateOf(assetIn) / rateOf(assetOut);
    }

    function poolFor(address a, address b) external view returns (address) {
        if (a == address(0)) a = weth;
        if (b == address(0)) b = weth;
        return a != b && rate[a] != 0 && rate[b] != 0 ? pool : address(0);
    }

    function minimumOut(address assetIn, address assetOut, uint256 amountIn, uint256 slippageBps)
        external
        view
        returns (uint256)
    {
        if (this.poolFor(assetIn, assetOut) == address(0)) revert IPriceReference.NoPool();
        return quote(assetIn, assetOut, amountIn) * (10_000 - slippageBps) / 10_000;
    }

    function valueInUsdc(address asset, uint256 amount) external view returns (uint256) {
        if (rateOf(asset) == 0) revert IPriceReference.NoPool();
        return amount * rateOf(asset) / 1e18;
    }
}

/// @dev SwapRouter02's exact-input call at the reference rate, less `shortBps`.
contract MockRouter {
    MockSwapPrice public immutable price;
    uint256 public shortBps;

    constructor(MockSwapPrice price_) {
        price = price_;
    }

    function setShort(uint256 bps) external {
        shortBps = bps;
    }

    function exactInputSingle(ISwapRouter.ExactInputSingleParams calldata p) external payable returns (uint256) {
        return _swap(p.tokenIn, p.tokenOut, p.recipient, p.amountIn);
    }

    function _swap(address tokenIn, address tokenOut, address recipient, uint256 amountIn)
        internal
        returns (uint256 out)
    {
        require(MockERC20(tokenIn).transferFrom(msg.sender, address(this), amountIn));
        out = price.quote(tokenIn, tokenOut, amountIn) * (10_000 - shortBps) / 10_000;
        MockERC20(tokenOut).mint(recipient, out); // the test funds the mock WETH with ETH for `withdraw`
    }
}

// ---------------------------------------------------------------- the system, with the market left to the test

/// @notice The real KeyRegistry, Policy, VaultFactory, Vault, ProtectedToken and SwapAdapter. `_market` supplies
/// USDC, WETH, the router and the price reference: mocks here, mainnet in the fork test.
abstract contract SwapSetup is Test {
    uint64 constant DELAY = 1 days;

    address public usdc;
    address public weth;
    address public router;
    address public price;
    KeyRegistry public reg;
    Policy public policy;
    VaultFactory public factory;
    SwapAdapter public adapter;
    Vault public ethVault;
    Vault public usdcVault;
    ProtectedToken public bEth;
    ProtectedToken public bUsdc;

    address public owner = makeAddr("owner");
    address public agent = makeAddr("agent");
    uint256[3] rulePks;

    function _market() internal virtual;

    function _newAdapter(address factory_) internal virtual returns (SwapAdapter) {
        return new SwapAdapter(router, weth, price, factory_);
    }

    function setUp() public virtual {
        _market();
        reg = new KeyRegistry(DELAY, 7 days);
        // Adapter, factory and policy each need the next one's address: predict them.
        adapter = _newAdapter(vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1));
        address[] memory adapters = new address[](1);
        adapters[0] = address(adapter);
        factory = new VaultFactory(
            price, adapters, address(reg), vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1)
        );
        policy = new Policy(address(reg), price, address(factory));
        assertEq(address(adapter.factory()), address(factory));
        ethVault = Vault(payable(factory.create(address(0))));
        usdcVault = Vault(payable(factory.create(usdc)));
        bEth = ProtectedToken(ethVault.token());
        bUsdc = ProtectedToken(usdcVault.token());

        address[] memory ruleKeys = new address[](3);
        for (uint256 i; i < 3; ++i) {
            (ruleKeys[i], rulePks[i]) = makeAddrAndKey(string.concat("rule", vm.toString(i)));
        }
        Vm.Wallet memory pk = vm.createWallet(0xA11CE);
        vm.prank(owner);
        reg.register(PasskeyPublicKey(pk.publicKeyX, pk.publicKeyY), ruleKeys);
        bytes memory addAgent = abi.encode(address(reg), abi.encodeWithSelector(reg.addAgentKey.selector, owner, agent));
        uint256 id = reg.addAgentKey(owner, agent, _quorum(reg.changeDigest(owner, addAgent)));
        vm.warp(block.timestamp + DELAY);
        reg.execute(id, addAgent);

        // A swap-only agent with a 10,000 USDC/day budget, allowed ETH <-> USDC.
        _loosen(abi.encodeCall(policy.setBudget, (owner, agent, _budget(true), new bytes[](0))));
        _loosen(abi.encodeCall(policy.setPair, (owner, address(0), usdc, true, new bytes[](0))));
        _loosen(abi.encodeCall(policy.setPair, (owner, usdc, address(0), true, new bytes[](0))));
    }

    function _budget(bool canSwap) internal view returns (Budget memory b) {
        b.perWindow = 10_000e6;
        b.window = 1 days;
        b.expiry = uint64(block.timestamp + 365 days);
        b.canSwap = canSwap;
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

    function _wrapEth(uint256 amount) internal {
        vm.deal(owner, amount);
        vm.prank(owner);
        bEth.wrap{value: amount}(amount);
    }

    /// @dev Invariant 1, per vault, and invariant 13: the adapter holds nothing.
    function _assertBackedAndAdapterEmpty() internal view {
        assertEq(bEth.totalSupply(), ethVault.reserves(), "bETH supply != reserves");
        assertEq(address(ethVault).balance, ethVault.reserves(), "ETH held != reserves");
        assertEq(bUsdc.totalSupply(), usdcVault.reserves(), "bUSDC supply != reserves");
        assertEq(IERC20(usdc).balanceOf(address(usdcVault)), usdcVault.reserves(), "USDC held != reserves");
        assertEq(address(adapter).balance, 0, "adapter holds ETH");
        assertEq(IERC20(weth).balanceOf(address(adapter)), 0, "adapter holds WETH");
        assertEq(IERC20(usdc).balanceOf(address(adapter)), 0, "adapter holds USDC");
    }
}

contract SwapTest is SwapSetup {
    MockRouter mockRouter;
    MockSwapPrice mockPrice;

    function _newRouter() internal virtual returns (MockRouter) {
        return new MockRouter(mockPrice);
    }

    function _market() internal override {
        usdc = address(new MockERC20());
        weth = address(new MockWETH());
        mockPrice = new MockSwapPrice(weth, address(new MockUniswapV3Pool(usdc, weth, 0)));
        mockPrice.setRate(usdc, 1e18);
        mockPrice.setRate(weth, 3000e6);
        mockRouter = _newRouter();
        router = address(mockRouter);
        price = address(mockPrice);
        vm.deal(weth, 1_000_000 ether); // backs the WETH the mock router mints
    }

    function test_AgentSwapsEthToUsdc_SameOwnerBothVaultsBacked() public {
        _wrapEth(1 ether);
        vm.expectEmit(address(bEth));
        emit IProtectedToken.Swapped(owner, usdc, 1 ether, 3000e6);
        vm.prank(agent);
        uint256 out = bEth.swap(usdc, 1 ether);

        assertEq(out, 3000e6);
        assertEq(bEth.balanceOf(owner), 0);
        assertEq(bUsdc.balanceOf(owner), 3000e6); // invariant 11: to the owner,
        assertEq(bUsdc.balanceOf(agent), 0); // never the key that asked
        assertEq(policy.remaining(owner, agent), 7000e6); // counted against the budget
        _assertBackedAndAdapterEmpty();
    }

    function test_AgentSwapsUsdcToEth() public {
        _wrapEth(1 ether);
        vm.prank(agent);
        bEth.swap(usdc, 1 ether);
        vm.prank(agent);
        uint256 out = bUsdc.swap(address(0), 1500e6);

        assertEq(out, 0.5 ether);
        assertEq(bEth.balanceOf(owner), 0.5 ether);
        assertEq(bUsdc.balanceOf(owner), 1500e6);
        _assertBackedAndAdapterEmpty();
    }

    /// @dev Invariant 12. The demo's attack: swap into a token the owner never allowed.
    function test_RevertsWhenPairNotApproved() public {
        address junk = address(new MockERC20());
        factory.create(junk);
        _wrapEth(1 ether);
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.Rejected.selector);
        bEth.swap(junk, 1 ether);
    }

    /// @dev Invariant 12: below the minimum, everything reverts and the input was never burned.
    function test_RevertsBelowMinimum_NothingChanges() public {
        _wrapEth(1 ether);
        mockRouter.setShort(200); // 2% short, the vault allows 1%
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(IVault.BelowMinimum.selector, 2940e6, 2970e6));
        bEth.swap(usdc, 1 ether);
        assertEq(bEth.balanceOf(owner), 1 ether);
        assertEq(policy.remaining(owner, agent), 10_000e6);
        _assertBackedAndAdapterEmpty();
    }

    function test_WithinSlippage_CreditsWhatArrived() public {
        _wrapEth(1 ether);
        mockRouter.setShort(50);
        vm.prank(agent);
        assertEq(bEth.swap(usdc, 1 ether), 2985e6);
        assertEq(bUsdc.balanceOf(owner), 2985e6);
        _assertBackedAndAdapterEmpty();
    }

    function test_RevertsWithoutSwapRight() public {
        Budget memory b = policy.budgetOf(owner, agent);
        b.canSwap = false; // a tightening: the rule keys apply it at once
        bytes memory change = abi.encodeWithSelector(policy.setBudget.selector, owner, agent, b);
        policy.setBudget(owner, agent, b, _quorum(policy.changeDigest(owner, change)));
        _wrapEth(1 ether);
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.Rejected.selector);
        bEth.swap(usdc, 1 ether);
    }

    function test_RevertsOverBudget() public {
        _wrapEth(4 ether); // 12,000 USDC, over the 10,000 budget
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.Rejected.selector);
        bEth.swap(usdc, 4 ether);
    }

    function test_RevertsWithoutSettledBalance() public {
        vm.prank(agent);
        vm.expectRevert(IProtectedToken.InsufficientSettled.selector);
        bEth.swap(usdc, 1);
    }

    /// @dev Invariant 5: a held balance cannot be swapped (the one swap into a stablecoin is not built).
    function test_HeldBalanceCannotBeSwapped() public {
        address stranger = makeAddr("stranger");
        _wrapEth(1 ether);
        Budget memory b = _budget(true);
        b.canPay = true;
        _loosen(abi.encodeCall(policy.setBudget, (owner, agent, b, new bytes[](0))));
        vm.prank(agent);
        bEth.pay(stranger, 1 ether);
        assertEq(bEth.heldBalanceOf(stranger), 1 ether);
        vm.prank(stranger);
        vm.expectRevert(IProtectedToken.InsufficientSettled.selector);
        bEth.swap(usdc, 1 ether);
    }

    /// @dev Invariant 13: the adapter is only a path between vaults.
    function testFuzz_Adapter_OnlyVaultsCallOrReceive(address caller) public {
        vm.assume(!factory.isVault(caller));
        vm.prank(caller);
        vm.expectRevert(IAdapter.NotVault.selector);
        adapter.execute(usdc, 1, address(0), address(ethVault));

        vm.prank(address(usdcVault));
        vm.expectRevert(IAdapter.NotVault.selector);
        adapter.execute(usdc, 1, address(0), caller);
    }

    function test_Adapter_RevertsWithoutPool() public {
        address junk = address(new MockERC20());
        vm.prank(address(usdcVault));
        vm.expectRevert(IAdapter.PairNotSupported.selector);
        adapter.execute(usdc, 1, junk, address(ethVault));
    }

    function testFuzz_SwapKeepsBothVaultsBacked(uint256 wrapped, uint256 amount) public {
        wrapped = bound(wrapped, 1e9, 3 ether);
        amount = bound(amount, 1e9, wrapped); // below this the 1% minimum rounds to nothing worth testing
        _wrapEth(wrapped);
        vm.prank(agent);
        uint256 out = bEth.swap(usdc, amount);
        assertEq(out, amount * 3000e6 / 1e18);
        assertEq(bEth.balanceOf(owner), wrapped - amount);
        _assertBackedAndAdapterEmpty();
    }
}

/// @dev SaucerSwap's router: the same swap, through the Uniswap v3 `SwapRouter` call that takes a deadline.
contract MockSaucerRouter is MockRouter {
    constructor(MockSwapPrice price_) MockRouter(price_) {}

    function exactInputSingle(ISaucerSwapRouter.ExactInputSingleParams calldata p) external payable returns (uint256) {
        require(p.deadline == block.timestamp, "deadline");
        return _swap(p.tokenIn, p.tokenOut, p.recipient, p.amountIn);
    }
}

/// @notice Every swap test again, through the SaucerSwap adapter used on Hedera.
contract SaucerSwapAdapterTest is SwapTest {
    function _newRouter() internal override returns (MockRouter) {
        return new MockSaucerRouter(mockPrice);
    }

    function _newAdapter(address factory_) internal override returns (SwapAdapter) {
        return new SaucerSwapAdapter(router, weth, price, factory_);
    }
}
