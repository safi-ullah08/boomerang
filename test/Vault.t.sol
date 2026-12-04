// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {stdError} from "forge-std/StdError.sol";
import {Vault} from "../src/Vault.sol";
import {VaultFactory} from "../src/VaultFactory.sol";
import {IVault} from "../src/interfaces/IVault.sol";

/// @dev Out units per in unit. Both mock assets use 18 decimals.
uint256 constant PRICE = 2000;

// ---------------------------------------------------------------- mocks

/// @dev A plain ERC-20 with open minting.
contract MockERC20 {
    mapping(address => uint256) internal _bal;
    mapping(address => mapping(address => uint256)) public allowance;

    function balanceOf(address account) public view virtual returns (uint256) {
        return _bal[account];
    }

    function decimals() external pure returns (uint8) {
        return 18;
    }

    function mint(address to, uint256 amount) external {
        _bal[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external virtual returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external virtual returns (bool) {
        allowance[from][msg.sender] -= amount;
        _move(from, to, amount);
        return true;
    }

    function _move(address from, address to, uint256 amount) internal {
        _bal[from] -= amount;
        _bal[to] += amount;
    }
}

/// @dev A token that attacks the vault holding it: re-enters, lies about balances, takes a fee or returns false.
/// Test fixture only; the build wraps nothing but WETH and USDC.
contract HostileToken is MockERC20 {
    enum Mode {
        None,
        Reenter,
        Lie,
        Fee,
        ReturnFalse
    }

    Mode public mode;
    address public vault;
    mapping(address => uint256) public fake;

    function setMode(Mode mode_, address vault_) external {
        (mode, vault) = (mode_, vault_);
    }

    function balanceOf(address account) public view override returns (uint256) {
        return _bal[account] + fake[account];
    }

    function transfer(address to, uint256 amount) external override returns (bool) {
        if (mode == Mode.ReturnFalse) return false;
        if (mode == Mode.Reenter) IVault(vault).burn(to, amount);
        _move(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external override returns (bool) {
        if (mode == Mode.ReturnFalse) return false;
        if (mode == Mode.Reenter) IVault(vault).mint(from, amount);
        allowance[from][msg.sender] -= amount;
        if (mode == Mode.Fee) {
            uint256 fee = amount / 100;
            _move(from, address(0xFEE), fee);
            amount -= fee;
        }
        if (mode == Mode.Lie) fake[to] += amount; // reports twice what arrived
        _move(from, to, amount);
        return true;
    }
}

/// @dev Stands in for the protected token (#5): a bare ledger that only goes through its vault.
contract MockProtectedToken {
    IVault public immutable vault;
    mapping(address => uint256) public balanceOf;
    uint256 public totalSupply;

    constructor(address vault_) {
        vault = IVault(vault_);
    }

    function wrap(uint256 amount) external returns (uint256 minted) {
        minted = vault.mint(msg.sender, amount);
        balanceOf[msg.sender] += minted;
        totalSupply += minted;
    }

    function unwrap(uint256 amount) external {
        balanceOf[msg.sender] -= amount;
        totalSupply -= amount;
        vault.burn(msg.sender, amount);
    }

    function swap(address adapter, address toVault, uint256 amount) external returns (uint256) {
        balanceOf[msg.sender] -= amount;
        totalSupply -= amount;
        return vault.swapOut(adapter, toVault, msg.sender, amount);
    }

    function mintForSwap(address owner, uint256 amount) external {
        require(msg.sender == address(vault), "not vault");
        balanceOf[owner] += amount;
        totalSupply += amount;
    }
}

/// @dev Stands in for the price reference (#10): a fixed price, less the slippage the vault passes.
contract MockPriceReference {
    function minimumOut(address, address, uint256 amountIn, uint256 slippageBps) external pure returns (uint256) {
        return amountIn * PRICE * (10_000 - slippageBps) / 10_000;
    }
}

/// @dev Stands in for the swap adapter (#11). Honest, or hostile in one of several ways.
contract MockAdapter {
    enum Mode {
        Honest,
        Short,
        Keep,
        CreditOther,
        Reenter
    }

    address public constant POOL = address(0xB001);
    Mode public mode;

    function setMode(Mode mode_) external {
        mode = mode_;
    }

    function execute(address assetIn, uint256 amountIn, address assetOut, address to)
        external
        payable
        returns (uint256)
    {
        if (mode == Mode.Reenter) IVault(msg.sender).burn(to, amountIn);
        if (mode == Mode.Keep) return type(uint256).max;
        require(MockERC20(assetIn).transfer(POOL, amountIn));
        uint256 out = amountIn * PRICE;
        if (mode == Mode.Short) out = out * 98 / 100;
        MockERC20(assetOut).mint(to, out);
        if (mode == Mode.CreditOther) IVault(to).receiveFor(address(0xBAD));
        return type(uint256).max; // lies; the vault ignores it
    }
}

// ---------------------------------------------------------------- unit tests

abstract contract VaultSetup is Test {
    uint256 constant WETH_CAP = 1_000e18;
    uint256 constant USDC_CAP = 10_000_000e18;

    MockERC20 weth;
    MockERC20 usdc;
    MockAdapter adapter;
    MockPriceReference priceRef;
    VaultFactory factory;
    Vault ethVault;
    Vault usdcVault;
    MockProtectedToken bEth;
    MockProtectedToken bUsdc;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public virtual {
        weth = new MockERC20();
        usdc = new MockERC20();
        adapter = new MockAdapter();
        priceRef = new MockPriceReference();
        address[] memory adapters = new address[](1);
        adapters[0] = address(adapter);
        factory = new VaultFactory(address(weth), address(usdc), WETH_CAP, USDC_CAP, address(priceRef), adapters);
        (ethVault, bEth) = _bind(address(weth));
        (usdcVault, bUsdc) = _bind(address(usdc));
    }

    // ---------------------------------------------------------------- helpers

    /// @dev Binds a mock protected token the way the factory will once #5 lands.
    function _bind(address asset) internal returns (Vault vault, MockProtectedToken token) {
        vault = Vault(factory.vaultOf(asset));
        token = new MockProtectedToken(address(vault));
        vm.prank(address(factory));
        vault.setToken(address(token));
    }

    function _wrap(address who, uint256 amount) internal returns (uint256 minted) {
        weth.mint(who, amount);
        vm.startPrank(who);
        weth.approve(address(ethVault), amount);
        minted = bEth.wrap(amount);
        vm.stopPrank();
    }

    /// @dev Invariant 1 for one vault: protected supply == reserves == asset held.
    function _assertBacked(Vault vault, MockProtectedToken token) internal view {
        assertEq(token.totalSupply(), vault.reserves(), "supply != reserves");
        assertEq(MockERC20(vault.asset()).balanceOf(address(vault)), vault.reserves(), "held != reserves");
    }
}

contract VaultTest is VaultSetup {
    // ---------------------------------------------------------------- setup and binding

    function test_Setup_FixedAtDeployment() public view {
        assertEq(ethVault.factory(), address(factory));
        assertEq(ethVault.asset(), address(weth));
        assertEq(ethVault.depositCap(), WETH_CAP);
        assertEq(address(ethVault.priceReference()), address(priceRef));
        assertEq(ethVault.token(), address(bEth));
        assertTrue(ethVault.isAdapter(address(adapter)));
        assertFalse(ethVault.isAdapter(address(this)));
        assertEq(usdcVault.asset(), address(usdc));
        assertEq(usdcVault.depositCap(), USDC_CAP);
    }

    function test_SetToken_RevertsWhenNotFactory() public {
        Vault fresh = new Vault(address(weth), 1, address(priceRef), new address[](0));
        vm.prank(alice);
        vm.expectRevert(IVault.NotFactory.selector);
        fresh.setToken(alice);
    }

    function test_SetToken_RevertsWhenAlreadySet() public {
        vm.prank(address(factory));
        vm.expectRevert(IVault.TokenAlreadySet.selector);
        ethVault.setToken(alice);
    }

    // ---------------------------------------------------------------- mint

    function test_Mint_TakesAssetAndMintsSameAmount() public {
        weth.mint(alice, 5e18);
        vm.startPrank(alice);
        weth.approve(address(ethVault), 5e18);
        vm.expectEmit(address(ethVault));
        emit IVault.Minted(alice, 5e18);
        assertEq(bEth.wrap(5e18), 5e18);
        vm.stopPrank();
        assertEq(bEth.balanceOf(alice), 5e18);
        assertEq(weth.balanceOf(alice), 0);
        _assertBacked(ethVault, bEth);
    }

    function test_Mint_RevertsWhenNotToken() public {
        weth.mint(alice, 1e18);
        vm.startPrank(alice);
        weth.approve(address(ethVault), 1e18);
        vm.expectRevert(IVault.NotToken.selector);
        ethVault.mint(alice, 1e18);
        vm.stopPrank();
    }

    /// @dev Invariant 9: nothing but the vault's own token, the policy included, can mint or burn.
    function testFuzz_OnlyTokenCanMintOrBurn(address caller) public {
        vm.assume(caller != address(bEth));
        vm.startPrank(caller);
        vm.expectRevert(IVault.NotToken.selector);
        ethVault.mint(alice, 1);
        vm.expectRevert(IVault.NotToken.selector);
        ethVault.burn(alice, 0);
        vm.expectRevert(IVault.NotToken.selector);
        ethVault.swapOut(address(adapter), address(usdcVault), alice, 0);
        vm.stopPrank();
    }

    function test_Mint_UpToCap() public {
        _wrap(alice, WETH_CAP);
        assertEq(ethVault.reserves(), WETH_CAP);
    }

    function test_Mint_RevertsOverCap() public {
        _wrap(alice, WETH_CAP - 1);
        weth.mint(bob, 2);
        vm.startPrank(bob);
        weth.approve(address(ethVault), 2);
        vm.expectRevert(IVault.OverDepositCap.selector);
        bEth.wrap(2);
        vm.stopPrank();
    }

    function test_Mint_RevertsWithNativeEth() public {
        vm.deal(address(bEth), 1);
        vm.prank(address(bEth));
        vm.expectRevert(IVault.TransferFailed.selector);
        ethVault.mint{value: 1}(alice, 0);
    }

    function test_Mint_RevertsWithoutAllowance() public {
        weth.mint(alice, 1e18);
        vm.prank(alice);
        vm.expectRevert(stdError.arithmeticError);
        bEth.wrap(1e18);
    }

    // ---------------------------------------------------------------- burn

    function test_Burn_ReleasesSameAmount() public {
        _wrap(alice, 5e18);
        vm.expectEmit(address(ethVault));
        emit IVault.Burned(alice, 2e18);
        vm.prank(alice);
        bEth.unwrap(2e18);
        assertEq(weth.balanceOf(alice), 2e18);
        assertEq(bEth.balanceOf(alice), 3e18);
        _assertBacked(ethVault, bEth);
    }

    function test_Burn_RevertsWhenNotToken() public {
        _wrap(alice, 1e18);
        vm.prank(alice);
        vm.expectRevert(IVault.NotToken.selector);
        ethVault.burn(alice, 1e18);
    }

    function test_Burn_NeverReleasesMoreThanReserves() public {
        _wrap(alice, 1e18);
        weth.mint(address(ethVault), 10e18); // a donation does not count as reserves
        vm.prank(address(bEth));
        vm.expectRevert(stdError.arithmeticError);
        ethVault.burn(alice, 1e18 + 1);
    }

    // ---------------------------------------------------------------- swapOut and receiveFor

    function test_Swap_CreditsSameOwnerAndKeepsBothVaultsBacked() public {
        _wrap(alice, 2e18);
        vm.expectEmit(address(usdcVault));
        emit IVault.Received(alice, 1e18 * PRICE);
        vm.expectEmit(address(ethVault));
        emit IVault.SwappedOut(alice, address(adapter), address(usdcVault), 1e18);
        vm.prank(alice);
        uint256 out = bEth.swap(address(adapter), address(usdcVault), 1e18);

        assertEq(out, 1e18 * PRICE);
        assertEq(bUsdc.balanceOf(alice), out);
        assertEq(bEth.balanceOf(alice), 1e18);
        assertEq(weth.balanceOf(address(adapter)), 0);
        assertEq(usdc.balanceOf(address(adapter)), 0);
        _assertBacked(ethVault, bEth);
        _assertBacked(usdcVault, bUsdc);
    }

    /// @dev Invariant 17: the vault passes its own slippage; the caller has no say in the minimum.
    function test_Swap_MinimumUsesTheVaultsSlippage() public {
        _wrap(alice, 1e18);
        vm.expectCall(
            address(priceRef),
            abi.encodeCall(MockPriceReference.minimumOut, (address(weth), address(usdc), 1e18, ethVault.SLIPPAGE_BPS()))
        );
        vm.prank(alice);
        bEth.swap(address(adapter), address(usdcVault), 1e18);
    }

    function test_Swap_RevertsBelowMinimum() public {
        _wrap(alice, 1e18);
        adapter.setMode(MockAdapter.Mode.Short);
        uint256 minimum = 1e18 * PRICE * 99 / 100;
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IVault.BelowMinimum.selector, 1e18 * PRICE * 98 / 100, minimum));
        bEth.swap(address(adapter), address(usdcVault), 1e18);
    }

    function test_Swap_RevertsWhenAdapterKeepsFunds() public {
        _wrap(alice, 1e18);
        adapter.setMode(MockAdapter.Mode.Keep);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IVault.BelowMinimum.selector, 0, 1e18 * PRICE * 99 / 100));
        bEth.swap(address(adapter), address(usdcVault), 1e18);
    }

    function test_Swap_AdapterCannotCreditAnotherOwner() public {
        _wrap(alice, 1e18);
        adapter.setMode(MockAdapter.Mode.CreditOther);
        vm.prank(alice);
        vm.expectRevert(IVault.NotVault.selector);
        bEth.swap(address(adapter), address(usdcVault), 1e18);
    }

    function test_Swap_AdapterCannotReenter() public {
        _wrap(alice, 1e18);
        adapter.setMode(MockAdapter.Mode.Reenter);
        vm.prank(alice);
        vm.expectRevert(IVault.Reentered.selector);
        bEth.swap(address(adapter), address(usdcVault), 1e18);
    }

    function test_Swap_RevertsWhenAdapterNotApproved() public {
        _wrap(alice, 1e18);
        MockAdapter other = new MockAdapter();
        vm.prank(alice);
        vm.expectRevert(IVault.AdapterNotApproved.selector);
        bEth.swap(address(other), address(usdcVault), 1e18);
    }

    function test_Swap_RevertsWhenToVaultNotFromFactory() public {
        _wrap(alice, 1e18);
        Vault rogue = new Vault(address(usdc), type(uint256).max, address(priceRef), new address[](0));
        vm.startPrank(alice);
        vm.expectRevert(IVault.NotVault.selector);
        bEth.swap(address(adapter), address(rogue), 1e18);
        vm.expectRevert(IVault.NotVault.selector);
        bEth.swap(address(adapter), address(ethVault), 1e18);
        vm.stopPrank();
    }

    function test_SwapOut_RevertsAboveReserves() public {
        _wrap(alice, 1e18);
        vm.prank(address(bEth));
        vm.expectRevert(stdError.arithmeticError);
        ethVault.swapOut(address(adapter), address(usdcVault), alice, 1e18 + 1);
    }

    function testFuzz_ReceiveFor_OnlyOtherFactoryVaults(address caller) public {
        vm.assume(caller != address(ethVault));
        vm.prank(caller);
        vm.expectRevert(IVault.NotVault.selector);
        usdcVault.receiveFor(caller);
    }

    // ---------------------------------------------------------------- invariant 1

    function testFuzz_WrapUnwrapKeepsBacking(uint256 a, uint256 b, uint256 c) public {
        a = bound(a, 0, WETH_CAP / 2);
        b = bound(b, 0, WETH_CAP / 2);
        c = bound(c, 0, a);
        _wrap(alice, a);
        _wrap(bob, b);
        _assertBacked(ethVault, bEth);
        vm.prank(alice);
        bEth.unwrap(c);
        _assertBacked(ethVault, bEth);
        assertEq(weth.balanceOf(alice), c);
    }
}

// ---------------------------------------------------------------- hostile token

contract VaultHostileTokenTest is Test {
    HostileToken bad;
    VaultFactory factory;
    Vault vault;
    MockProtectedToken token;
    address alice = makeAddr("alice");

    function setUp() public {
        bad = new HostileToken();
        factory = new VaultFactory(address(bad), address(new MockERC20()), 1_000e18, 1, address(0), new address[](0));
        vault = Vault(factory.vaultOf(address(bad)));
        token = new MockProtectedToken(address(vault));
        vm.prank(address(factory));
        vault.setToken(address(token));
        bad.mint(alice, 100e18);
        vm.prank(alice);
        bad.approve(address(vault), type(uint256).max);
    }

    function test_Hostile_ReentryOnMintIsBlocked() public {
        bad.setMode(HostileToken.Mode.Reenter, address(vault));
        vm.prank(alice);
        vm.expectRevert(IVault.Reentered.selector);
        token.wrap(1e18);
    }

    function test_Hostile_ReentryOnBurnIsBlocked() public {
        vm.prank(alice);
        token.wrap(1e18);
        bad.setMode(HostileToken.Mode.Reenter, address(vault));
        vm.prank(alice);
        vm.expectRevert(IVault.Reentered.selector);
        token.unwrap(1e18);
    }

    function test_Hostile_FeeIsMeasured() public {
        bad.setMode(HostileToken.Mode.Fee, address(vault));
        vm.prank(alice);
        uint256 minted = token.wrap(10e18);
        assertEq(minted, 9.9e18);
        assertEq(bad.balanceOf(address(vault)), minted);
        assertEq(token.totalSupply(), vault.reserves());
    }

    function test_Hostile_OverReportedArrivalIsCapped() public {
        bad.setMode(HostileToken.Mode.Lie, address(vault));
        vm.prank(alice);
        uint256 minted = token.wrap(10e18);
        assertEq(minted, 10e18);
        assertEq(bad.balanceOf(address(vault)), 20e18); // what the token claims
        assertEq(vault.reserves(), token.totalSupply());
        assertEq(bad.balanceOf(address(vault)) - bad.fake(address(vault)), token.totalSupply());
    }

    function test_Hostile_FalseReturnReverts() public {
        bad.setMode(HostileToken.Mode.ReturnFalse, address(vault));
        vm.prank(alice);
        vm.expectRevert(IVault.TransferFailed.selector);
        token.wrap(1e18);

        bad.setMode(HostileToken.Mode.None, address(vault));
        vm.prank(alice);
        token.wrap(1e18);
        bad.setMode(HostileToken.Mode.ReturnFalse, address(vault));
        vm.prank(alice);
        vm.expectRevert(IVault.TransferFailed.selector);
        token.unwrap(1e18);
    }
}

// ---------------------------------------------------------------- invariant 1 across wraps, unwraps and swaps

contract VaultHandler is Test {
    MockERC20 public weth;
    Vault public ethVault;
    Vault public usdcVault;
    MockProtectedToken public bEth;
    MockProtectedToken public bUsdc;
    address public adapter;
    address[3] internal users = [address(0xA1), address(0xA2), address(0xA3)];

    constructor(Vault ethVault_, Vault usdcVault_, address adapter_) {
        (ethVault, usdcVault, adapter) = (ethVault_, usdcVault_, adapter_);
        weth = MockERC20(ethVault.asset());
        bEth = MockProtectedToken(ethVault.token());
        bUsdc = MockProtectedToken(usdcVault.token());
    }

    function wrap(uint256 who, uint256 amount) external {
        address user = users[who % 3];
        amount = bound(amount, 0, ethVault.depositCap() - ethVault.reserves());
        weth.mint(user, amount);
        vm.startPrank(user);
        weth.approve(address(ethVault), amount);
        bEth.wrap(amount);
        vm.stopPrank();
    }

    function unwrap(uint256 who, uint256 amount) external {
        address user = users[who % 3];
        amount = bound(amount, 0, bEth.balanceOf(user));
        vm.prank(user);
        bEth.unwrap(amount);
    }

    function swap(uint256 who, uint256 amount) external {
        address user = users[who % 3];
        amount = bound(amount, 0, bEth.balanceOf(user));
        vm.prank(user);
        bEth.swap(adapter, address(usdcVault), amount);
    }

    function unwrapUsdc(uint256 who, uint256 amount) external {
        address user = users[who % 3];
        amount = bound(amount, 0, bUsdc.balanceOf(user));
        vm.prank(user);
        bUsdc.unwrap(amount);
    }
}

contract VaultInvariantTest is VaultSetup {
    VaultHandler handler;

    function setUp() public override {
        super.setUp();
        handler = new VaultHandler(ethVault, usdcVault, address(adapter));
        targetContract(address(handler));
    }

    /// @dev Invariant 1: in each vault, protected supply == reserves == asset held, straight after swaps too.
    function invariant_SupplyEqualsAssetHeld() public view {
        _assertBacked(ethVault, bEth);
        _assertBacked(usdcVault, bUsdc);
    }

    /// @dev Invariant 13, for the mock adapter: it holds nothing between calls.
    function invariant_AdapterHoldsNothing() public view {
        assertEq(weth.balanceOf(address(adapter)), 0);
        assertEq(usdc.balanceOf(address(adapter)), 0);
    }
}
