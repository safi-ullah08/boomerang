// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {PriceReference} from "../src/PriceReference.sol";
import {SwapSetup} from "./Swap.t.sol";

/// @notice A real swap through Uniswap v3 on a mainnet fork: the USDC/WETH 0.05% pool and SwapRouter02. Skipped
/// unless `MAINNET_RPC_URL` is set.
contract SwapForkTest is SwapSetup {
    address constant POOL = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant ROUTER = 0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45;

    function setUp() public override {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        super.setUp();
    }

    function _market() internal override {
        usdc = USDC;
        weth = WETH;
        router = ROUTER;
        address[] memory pools = new address[](1);
        pools[0] = POOL;
        price = address(new PriceReference(USDC, WETH, pools));
    }

    function test_Fork_EthToUsdcAndBack() public {
        _wrapEth(1 ether);
        uint256 minimum = PriceReference(price).minimumOut(address(0), USDC, 1 ether, ethVault.SLIPPAGE_BPS());
        vm.prank(agent);
        uint256 usdcOut = bEth.swap(USDC, 1 ether);
        assertGe(usdcOut, minimum);
        assertEq(bUsdc.balanceOf(owner), usdcOut);
        _assertBackedAndAdapterEmpty();

        vm.prank(agent);
        uint256 ethOut = bUsdc.swap(address(0), usdcOut);
        assertGt(ethOut, 0.98 ether); // two 0.05% fees and the pool's move since the average
        assertEq(bEth.balanceOf(owner), ethOut);
        assertEq(bUsdc.balanceOf(owner), 0);
        _assertBackedAndAdapterEmpty();
    }
}
