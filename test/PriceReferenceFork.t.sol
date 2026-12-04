// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {PriceReference} from "../src/PriceReference.sol";

/// @notice Reads a real Uniswap v3 pool. Skipped unless `MAINNET_RPC_URL` is set.
contract PriceReferenceForkTest is Test {
    // Ethereum mainnet: the USDC/WETH 0.05% pool. USDC is token0.
    address constant POOL = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;

    PriceReference ref;

    function setUp() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        address[] memory pools = new address[](1);
        pools[0] = POOL;
        ref = new PriceReference(USDC, WETH, pools);
    }

    function test_Fork_EthPriceIsPlausible() public view {
        uint256 value = ref.valueInUsdc(address(0), 1 ether);
        assertGt(value, 100e6);
        assertLt(value, 100_000e6);
    }

    function test_Fork_BothDirectionsAgree() public view {
        uint256 usdc = ref.minimumOut(address(0), USDC, 1 ether, 0);
        uint256 eth = ref.minimumOut(USDC, address(0), usdc, 0);
        assertApproxEqRel(eth, 1 ether, 1e12); // within 0.0001%
        assertLe(eth, 1 ether);
    }
}
