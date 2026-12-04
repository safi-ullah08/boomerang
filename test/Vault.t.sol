// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Test, Vm} from "forge-std/Test.sol";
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

    function wrap(uint256 amount) external payable returns (uint256 minted) {
        minted = vault.mint{value: msg.value}(msg.sender, amount);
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
        if (assetIn == address(0)) {
            (bool sent,) = POOL.call{value: amountIn}("");
            require(sent);
        } else {
            require(MockERC20(assetIn).transfer(POOL, amountIn));
        }
        uint256 out = amountIn * PRICE;
        if (mode == Mode.Short) out = out * 98 / 100;
        if (assetOut == address(0)) {
            (bool paid,) = to.call{value: out}(""); // the test funds the adapter with ETH first
            require(paid);
        } else {
            MockERC20(assetOut).mint(to, out);
        }
        if (mode == Mode.CreditOther) IVault(to).receiveFor(address(0xBAD));
        return type(uint256).max; // lies; the vault ignores it
    }

    receive() external payable {}
}

/// @dev Overwrites the vault's `token` (storage slot 0) with a mock. The factory binds the real protected token,
/// which leaves unwrap and swap to #7 and #11; the vault tests need both now.
function _bindMock(Vault vault, address token) {
    Vm(address(uint160(uint256(keccak256("hevm cheat code")))))
        .store(address(vault), bytes32(0), bytes32(uint256(uint160(token))));
}

// ---------------------------------------------------------------- unit tests

abstract contract VaultSetup is Test {
    MockERC20 weth;
    MockERC20 usdc;
    MockAdapter adapter;
    MockPriceReference priceRef;
    VaultFactory factory;
    Vault wethVault;
    Vault usdcVault;
    Vault ethVault; // native ETH, asset zero
    MockProtectedToken bWeth;
    MockProtectedToken bUsdc;
    MockProtectedToken bEth;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public virtual {
        weth = new MockERC20();
        usdc = new MockERC20();
        adapter = new MockAdapter();
        priceRef = new MockPriceReference();
        address[] memory adapters = new address[](1);
        adapters[0] = address(adapter);
        factory = new VaultFactory(address(priceRef), adapters, address(0), address(0));
        (wethVault, bWeth) = _create(address(weth));
        (usdcVault, bUsdc) = _create(address(usdc));
        (ethVault, bEth) = _create(address(0));
    }

    // ---------------------------------------------------------------- helpers

    /// @dev Creates the vault, then swaps the factory's protected token for a mock, so these tests reach unwrap and
    /// swap before the real token has them (#7, #11).
    function _create(address asset) internal returns (Vault vault, MockProtectedToken token) {
        vault = Vault(payable(factory.create(asset)));
        token = new MockProtectedToken(address(vault));
        _bindMock(vault, address(token));
    }

    function _wrap(address who, uint256 amount) internal returns (uint256 minted) {
        weth.mint(who, amount);
        vm.startPrank(who);
        weth.approve(address(wethVault), amount);
        minted = bWeth.wrap(amount);
        vm.stopPrank();
    }

    /// @dev Invariant 1 for one vault: protected supply == reserves == asset held.
    function _assertBacked(Vault vault, MockProtectedToken token) internal view {
        assertEq(token.totalSupply(), vault.reserves(), "supply != reserves");
        address asset = vault.asset();
        uint256 held = asset == address(0) ? address(vault).balance : MockERC20(asset).balanceOf(address(vault));
        assertEq(held, vault.reserves(), "held != reserves");
    }
}

contract VaultTest is VaultSetup {
    // ---------------------------------------------------------------- setup and binding

    function test_Setup_FixedAtDeployment() public view {
        assertEq(wethVault.factory(), address(factory));
        assertEq(wethVault.asset(), address(weth));
        assertEq(address(wethVault.priceReference()), address(priceRef));
        assertEq(wethVault.token(), address(bWeth));
        assertTrue(wethVault.isAdapter(address(adapter)));
        assertFalse(wethVault.isAdapter(address(this)));
        assertEq(usdcVault.asset(), address(usdc));
        assertEq(ethVault.asset(), address(0));
    }

    function test_SetToken_RevertsWhenNotFactory() public {
        Vault fresh = new Vault(address(weth), address(priceRef), new address[](0));
        vm.prank(alice);
        vm.expectRevert(IVault.NotFactory.selector);
        fresh.setToken(alice);
    }

    function test_SetToken_RevertsWhenAlreadySet() public {
        vm.prank(address(factory));
        vm.expectRevert(IVault.TokenAlreadySet.selector);
        wethVault.setToken(alice);
    }

    // ---------------------------------------------------------------- mint

    function test_Mint_TakesAssetAndMintsSameAmount() public {
        weth.mint(alice, 5e18);
        vm.startPrank(alice);
        weth.approve(address(wethVault), 5e18);
        vm.expectEmit(address(wethVault));
        emit IVault.Minted(alice, 5e18);
        assertEq(bWeth.wrap(5e18), 5e18);
        vm.stopPrank();
        assertEq(bWeth.balanceOf(alice), 5e18);
        assertEq(weth.balanceOf(alice), 0);
        _assertBacked(wethVault, bWeth);
    }

    function test_Mint_RevertsWhenNotToken() public {
        weth.mint(alice, 1e18);
        vm.startPrank(alice);
        weth.approve(address(wethVault), 1e18);
        vm.expectRevert(IVault.NotToken.selector);
        wethVault.mint(alice, 1e18);
        vm.stopPrank();
    }

    /// @dev Invariant 9: nothing but the vault's own token, the policy included, can mint or burn.
    function testFuzz_OnlyTokenCanMintOrBurn(address caller) public {
        vm.assume(caller != address(bWeth));
        vm.startPrank(caller);
        vm.expectRevert(IVault.NotToken.selector);
        wethVault.mint(alice, 1);
        vm.expectRevert(IVault.NotToken.selector);
        wethVault.burn(alice, 0);
        vm.expectRevert(IVault.NotToken.selector);
        wethVault.swapOut(address(adapter), address(usdcVault), alice, 0);
        vm.stopPrank();
    }

    function test_Mint_Erc20VaultRefusesEth() public {
        vm.deal(address(bWeth), 1);
        vm.prank(address(bWeth));
        vm.expectRevert(IVault.TransferFailed.selector);
        wethVault.mint{value: 1}(alice, 0);
    }

    function test_Mint_RevertsWithoutAllowance() public {
        weth.mint(alice, 1e18);
        vm.prank(alice);
        vm.expectRevert(stdError.arithmeticError);
        bWeth.wrap(1e18);
    }

    // ---------------------------------------------------------------- burn

    function test_Burn_ReleasesSameAmount() public {
        _wrap(alice, 5e18);
        vm.expectEmit(address(wethVault));
        emit IVault.Burned(alice, 2e18);
        vm.prank(alice);
        bWeth.unwrap(2e18);
        assertEq(weth.balanceOf(alice), 2e18);
        assertEq(bWeth.balanceOf(alice), 3e18);
        _assertBacked(wethVault, bWeth);
    }

    function test_Burn_RevertsWhenNotToken() public {
        _wrap(alice, 1e18);
        vm.prank(alice);
        vm.expectRevert(IVault.NotToken.selector);
        wethVault.burn(alice, 1e18);
    }

    function test_Burn_NeverReleasesMoreThanReserves() public {
        _wrap(alice, 1e18);
        weth.mint(address(wethVault), 10e18); // a donation does not count as reserves
        vm.prank(address(bWeth));
        vm.expectRevert(stdError.arithmeticError);
        wethVault.burn(alice, 1e18 + 1);
    }

    // ---------------------------------------------------------------- swapOut and receiveFor

    function test_Swap_CreditsSameOwnerAndKeepsBothVaultsBacked() public {
        _wrap(alice, 2e18);
        vm.expectEmit(address(usdcVault));
        emit IVault.Received(alice, 1e18 * PRICE);
        vm.expectEmit(address(wethVault));
        emit IVault.SwappedOut(alice, address(adapter), address(usdcVault), 1e18);
        vm.prank(alice);
        uint256 out = bWeth.swap(address(adapter), address(usdcVault), 1e18);

        assertEq(out, 1e18 * PRICE);
        assertEq(bUsdc.balanceOf(alice), out);
        assertEq(bWeth.balanceOf(alice), 1e18);
        assertEq(weth.balanceOf(address(adapter)), 0);
        assertEq(usdc.balanceOf(address(adapter)), 0);
        _assertBacked(wethVault, bWeth);
        _assertBacked(usdcVault, bUsdc);
    }

    /// @dev Invariant 17: the vault passes its own slippage; the caller has no say in the minimum.
    function test_Swap_MinimumUsesTheVaultsSlippage() public {
        _wrap(alice, 1e18);
        vm.expectCall(
            address(priceRef),
            abi.encodeCall(
                MockPriceReference.minimumOut, (address(weth), address(usdc), 1e18, wethVault.SLIPPAGE_BPS())
            )
        );
        vm.prank(alice);
        bWeth.swap(address(adapter), address(usdcVault), 1e18);
    }

    function test_Swap_RevertsBelowMinimum() public {
        _wrap(alice, 1e18);
        adapter.setMode(MockAdapter.Mode.Short);
        uint256 minimum = 1e18 * PRICE * 99 / 100;
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IVault.BelowMinimum.selector, 1e18 * PRICE * 98 / 100, minimum));
        bWeth.swap(address(adapter), address(usdcVault), 1e18);
    }

    function test_Swap_RevertsWhenAdapterKeepsFunds() public {
        _wrap(alice, 1e18);
        adapter.setMode(MockAdapter.Mode.Keep);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IVault.BelowMinimum.selector, 0, 1e18 * PRICE * 99 / 100));
        bWeth.swap(address(adapter), address(usdcVault), 1e18);
    }

    function test_Swap_AdapterCannotCreditAnotherOwner() public {
        _wrap(alice, 1e18);
        adapter.setMode(MockAdapter.Mode.CreditOther);
        vm.prank(alice);
        vm.expectRevert(IVault.NotVault.selector);
        bWeth.swap(address(adapter), address(usdcVault), 1e18);
    }

    function test_Swap_AdapterCannotReenter() public {
        _wrap(alice, 1e18);
        adapter.setMode(MockAdapter.Mode.Reenter);
        vm.prank(alice);
        vm.expectRevert(IVault.Reentered.selector);
        bWeth.swap(address(adapter), address(usdcVault), 1e18);
    }

    function test_Swap_RevertsWhenAdapterNotApproved() public {
        _wrap(alice, 1e18);
        MockAdapter other = new MockAdapter();
        vm.prank(alice);
        vm.expectRevert(IVault.AdapterNotApproved.selector);
        bWeth.swap(address(other), address(usdcVault), 1e18);
    }

    function test_Swap_RevertsWhenToVaultNotFromFactory() public {
        _wrap(alice, 1e18);
        Vault rogue = new Vault(address(usdc), address(priceRef), new address[](0));
        vm.startPrank(alice);
        vm.expectRevert(IVault.NotVault.selector);
        bWeth.swap(address(adapter), address(rogue), 1e18);
        vm.expectRevert(IVault.NotVault.selector);
        bWeth.swap(address(adapter), address(wethVault), 1e18);
        vm.stopPrank();
    }

    function test_SwapOut_RevertsAboveReserves() public {
        _wrap(alice, 1e18);
        vm.prank(address(bWeth));
        vm.expectRevert(stdError.arithmeticError);
        wethVault.swapOut(address(adapter), address(usdcVault), alice, 1e18 + 1);
    }

    function testFuzz_ReceiveFor_OnlyOtherFactoryVaults(address caller) public {
        // Any other factory vault may call; the vault itself may not.
        vm.assume(caller == address(usdcVault) || !factory.isVault(caller));
        vm.prank(caller);
        vm.expectRevert(IVault.NotVault.selector);
        usdcVault.receiveFor(caller);
    }

    // ---------------------------------------------------------------- invariant 1

    function testFuzz_WrapUnwrapKeepsBacking(uint256 a, uint256 b, uint256 c) public {
        a = bound(a, 0, 1e30);
        b = bound(b, 0, 1e30);
        c = bound(c, 0, a);
        _wrap(alice, a);
        _wrap(bob, b);
        _assertBacked(wethVault, bWeth);
        vm.prank(alice);
        bWeth.unwrap(c);
        _assertBacked(wethVault, bWeth);
        assertEq(weth.balanceOf(alice), c);
    }
    // ---------------------------------------------------------------- native ETH

    function test_Native_WrapAndUnwrap() public {
        vm.deal(alice, 5e18);
        vm.prank(alice);
        assertEq(bEth.wrap{value: 5e18}(5e18), 5e18);
        assertEq(ethVault.reserves(), 5e18);
        _assertBacked(ethVault, bEth);

        vm.prank(alice);
        bEth.unwrap(2e18);
        assertEq(alice.balance, 2e18);
        assertEq(bEth.balanceOf(alice), 3e18);
        _assertBacked(ethVault, bEth);
    }

    function test_Native_Mint_RevertsWhenValueDiffers() public {
        vm.deal(alice, 2e18);
        vm.startPrank(alice);
        vm.expectRevert(IVault.TransferFailed.selector);
        bEth.wrap{value: 1e18}(2e18);
        vm.expectRevert(IVault.TransferFailed.selector);
        bEth.wrap{value: 2e18}(1e18);
        vm.stopPrank();
    }

    function test_Native_Burn_RevertsWhenReceiverRefusesEth() public {
        vm.deal(address(this), 1e18);
        bEth.wrap{value: 1e18}(1e18);
        vm.expectRevert(IVault.TransferFailed.selector);
        bEth.unwrap(1e18); // this test contract has no receive()
    }

    function test_Native_SwapEthToUsdc() public {
        vm.deal(alice, 1e18);
        vm.startPrank(alice);
        bEth.wrap{value: 1e18}(1e18);
        uint256 out = bEth.swap(address(adapter), address(usdcVault), 1e18);
        vm.stopPrank();
        assertEq(out, 1e18 * PRICE);
        assertEq(bUsdc.balanceOf(alice), out);
        _assertBacked(ethVault, bEth);
        _assertBacked(usdcVault, bUsdc);
    }

    function test_Native_SwapUsdcToEth() public {
        vm.deal(address(adapter), 1e18 * PRICE); // the mock pool's ETH
        usdc.mint(alice, 1e18);
        vm.startPrank(alice);
        usdc.approve(address(usdcVault), 1e18);
        bUsdc.wrap(1e18);
        uint256 out = bUsdc.swap(address(adapter), address(ethVault), 1e18);
        vm.stopPrank();
        assertEq(out, 1e18 * PRICE);
        assertEq(bEth.balanceOf(alice), out);
        assertEq(address(ethVault).balance, out);
        _assertBacked(ethVault, bEth);
        _assertBacked(usdcVault, bUsdc);
    }

    /// @dev ETH and WETH are separate assets with separate vaults; a swap between them is just another pair.
    function test_Native_EthAndWethVaultsAreSeparate() public view {
        assertTrue(address(ethVault) != address(wethVault));
        assertEq(factory.vaultOf(address(0)), address(ethVault));
        assertEq(factory.vaultOf(address(weth)), address(wethVault));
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
        factory = new VaultFactory(address(0), new address[](0), address(0), address(0));
        vault = Vault(payable(factory.create(address(bad))));
        token = new MockProtectedToken(address(vault));
        _bindMock(vault, address(token));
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
    Vault public wethVault;
    Vault public usdcVault;
    MockProtectedToken public bWeth;
    MockProtectedToken public bUsdc;
    address public adapter;
    address[3] internal users = [address(0xA1), address(0xA2), address(0xA3)];

    constructor(Vault wethVault_, Vault usdcVault_, address adapter_) {
        (wethVault, usdcVault, adapter) = (wethVault_, usdcVault_, adapter_);
        weth = MockERC20(wethVault.asset());
        bWeth = MockProtectedToken(wethVault.token());
        bUsdc = MockProtectedToken(usdcVault.token());
    }

    function wrap(uint256 who, uint256 amount) external {
        address user = users[who % 3];
        amount = bound(amount, 0, 1e30);
        weth.mint(user, amount);
        vm.startPrank(user);
        weth.approve(address(wethVault), amount);
        bWeth.wrap(amount);
        vm.stopPrank();
    }

    function unwrap(uint256 who, uint256 amount) external {
        address user = users[who % 3];
        amount = bound(amount, 0, bWeth.balanceOf(user));
        vm.prank(user);
        bWeth.unwrap(amount);
    }

    function swap(uint256 who, uint256 amount) external {
        address user = users[who % 3];
        amount = bound(amount, 0, bWeth.balanceOf(user));
        vm.prank(user);
        bWeth.swap(adapter, address(usdcVault), amount);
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
        handler = new VaultHandler(wethVault, usdcVault, address(adapter));
        targetContract(address(handler));
    }

    /// @dev Invariant 1: in each vault, protected supply == reserves == asset held, straight after swaps too.
    function invariant_SupplyEqualsAssetHeld() public view {
        _assertBacked(wethVault, bWeth);
        _assertBacked(usdcVault, bUsdc);
    }

    /// @dev Invariant 13, for the mock adapter: it holds nothing between calls.
    function invariant_AdapterHoldsNothing() public view {
        assertEq(weth.balanceOf(address(adapter)), 0);
        assertEq(usdc.balanceOf(address(adapter)), 0);
    }
}
