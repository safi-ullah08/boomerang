// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {PriceReference} from "../src/PriceReference.sol";
import {IPriceReference} from "../src/interfaces/IPriceReference.sol";
import {FullMath} from "../src/libraries/FullMath.sol";
import {TickMath} from "../src/libraries/TickMath.sol";
import {MockUniswapV3Pool} from "./mocks/MockUniswapV3Pool.sol";

contract PriceReferenceTest is Test {
    uint32 constant WINDOW = 30 minutes;
    uint256 constant Q96 = 1 << 96;

    // Ordered like mainnet: USDC (6 decimals) is token0, WETH (18 decimals) is token1.
    address constant USDC = address(0x1000);
    address constant WETH = address(0x2000);
    address constant ETH = address(0);

    /// @dev log_1.0001(1e18 / 3000e6) = 196256.35: the pool tick where 1 ETH is worth about 3000 USDC, with USDC
    /// as token0. 1e18 / 1.0001^196256 = 3000104290.406 USDC units, computed independently at 80 digits.
    int24 constant TICK_3000 = 196256;
    uint256 constant ONE_ETH_IN_USDC = 3_000_104_290;

    MockUniswapV3Pool pool;
    PriceReference ref;

    function setUp() public {
        vm.warp(1_700_000_000);
        pool = new MockUniswapV3Pool(USDC, WETH, TICK_3000);
        ref = _ref(USDC, WETH, address(pool));
        skip(WINDOW);
    }

    // ---------------------------------------------------------------- helpers

    function _ref(address usdc, address weth, address p) internal returns (PriceReference) {
        address[] memory pools = new address[](1);
        pools[0] = p;
        return new PriceReference(usdc, weth, pools);
    }

    function _priceAtTick(int24 tick) internal pure returns (uint256) {
        uint160 s = TickMath.getSqrtRatioAtTick(tick);
        return FullMath.mulDiv(s, s, Q96);
    }

    /// @dev A pool that has sat at `tick` for exactly one window.
    function _poolAt(int24 tick) internal returns (MockUniswapV3Pool p) {
        p = new MockUniswapV3Pool(USDC, WETH, tick);
        skip(WINDOW);
    }

    // ---------------------------------------------------------------- setup

    function test_Window() public view {
        assertEq(ref.window(), 30 minutes);
    }

    function test_Constructor_StoresPoolAndTokens() public view {
        assertEq(ref.poolFor(USDC, WETH), address(pool));
        assertEq(ref.poolFor(WETH, USDC), address(pool));
        assertEq(ref.poolFor(ETH, USDC), address(pool));
        assertEq(ref.poolFor(USDC, ETH), address(pool));
        assertEq(ref.usdc(), USDC);
        assertEq(ref.weth(), WETH);
    }

    function test_PoolFor_ZeroWhenNone() public view {
        assertEq(ref.poolFor(USDC, address(0x3000)), address(0));
        assertEq(ref.poolFor(ETH, WETH), address(0));
        assertEq(ref.poolFor(USDC, USDC), address(0));
    }

    function test_Constructor_NoPools() public {
        PriceReference r = new PriceReference(USDC, WETH, new address[](0));
        assertEq(r.poolFor(USDC, WETH), address(0));
        vm.expectRevert(IPriceReference.NoPool.selector);
        r.valueInUsdc(ETH, 1 ether);
        assertEq(r.valueInUsdc(USDC, 7), 7);
    }

    function test_Constructor_RevertsOnZeroPool() public {
        address[] memory pools = new address[](2);
        pools[0] = address(pool);
        vm.expectRevert(IPriceReference.NoPool.selector);
        new PriceReference(USDC, WETH, pools);
    }

    function test_Constructor_RevertsOnDuplicatePair() public {
        address[] memory pools = new address[](2);
        pools[0] = address(pool);
        // Another pool for the same pair, tokens given the other way round.
        pools[1] = address(new MockUniswapV3Pool(WETH, USDC, 0));
        vm.expectRevert(IPriceReference.PoolExists.selector);
        new PriceReference(USDC, WETH, pools);

        pools[1] = address(pool);
        vm.expectRevert(IPriceReference.PoolExists.selector);
        new PriceReference(USDC, WETH, pools);
    }

    // ---------------------------------------------------------------- twap

    function test_Twap_TickZeroIsPriceOne() public {
        MockUniswapV3Pool p = _poolAt(0);
        assertEq(ref.twap(address(p), WINDOW), Q96);
    }

    /// @dev Expected values: floor(sqrtRatio(tick)^2 / 2^96), checked against 1.0001^tick * 2^96 at 80 digits.
    function test_Twap_KnownTicks() public {
        // 1.0001^50 * 2^96, exactly sqrt(1.0001^100) * 2^96 = 79625275426524748796330556127.
        assertEq(ref.twap(address(_poolAt(50)), WINDOW), 79_625_275_426_524_748_796_330_556_127);
        assertEq(ref.twap(address(_poolAt(-50)), WINDOW), 78_833_030_112_140_176_575_862_854_580);
        // USDC as token0: WETH wei per USDC unit, about 1e18 / 3000e6 = 333.3e6.
        assertEq(ref.twap(address(_poolAt(TICK_3000)), WINDOW), 26_408_469_454_751_462_168_378_144_523_590_269_619);
        assertApproxEqRel(ref.twap(address(_poolAt(TICK_3000)), WINDOW) / Q96, 333_321_745, 1e10);
        // WETH as token0: USDC units per WETH wei, about 3e-9.
        assertEq(ref.twap(address(_poolAt(-TICK_3000)), WINDOW), 237_692_750_280_054_289_673);
    }

    function test_Twap_ExtremeTicks() public {
        assertEq(
            ref.twap(address(_poolAt(TickMath.MAX_TICK)), WINDOW),
            26_957_920_004_054_754_506_022_898_809_067_591_261_277_585_227_686_421_694_841_721_768_917
        );
        assertEq(ref.twap(address(_poolAt(TickMath.MIN_TICK)), WINDOW), 0);
    }

    function test_Twap_AveragesOverTheWindow() public {
        MockUniswapV3Pool p = new MockUniswapV3Pool(USDC, WETH, 100);
        skip(WINDOW / 2);
        p.setTick(300);
        skip(WINDOW / 2);
        assertEq(ref.twap(address(p), WINDOW), _priceAtTick(200));
    }

    /// @dev Cumulative delta of -1 over 1800 s: the mean is -1/1800, which rounds to -1, not 0.
    function test_Twap_NegativeMeanRoundsTowardNegativeInfinity() public {
        MockUniswapV3Pool p = new MockUniswapV3Pool(USDC, WETH, -1);
        skip(1);
        p.setTick(0);
        skip(WINDOW - 1);
        assertEq(ref.twap(address(p), WINDOW), _priceAtTick(-1));
        assertLt(ref.twap(address(p), WINDOW), Q96);
    }

    function test_Twap_PositiveMeanRoundsDown() public {
        MockUniswapV3Pool p = new MockUniswapV3Pool(USDC, WETH, 1);
        skip(1);
        p.setTick(0);
        skip(WINDOW - 1);
        assertEq(ref.twap(address(p), WINDOW), Q96);
    }

    function test_Twap_ReadsOnlyTheLastWindow() public {
        MockUniswapV3Pool p = new MockUniswapV3Pool(USDC, WETH, 5000);
        skip(1 days);
        p.setTick(7);
        skip(WINDOW);
        assertEq(ref.twap(address(p), WINDOW), _priceAtTick(7));
    }

    function test_Twap_RevertsWithoutEnoughHistory() public {
        MockUniswapV3Pool p = new MockUniswapV3Pool(USDC, WETH, 0);
        skip(WINDOW - 1);
        vm.expectRevert(IPriceReference.NotEnoughHistory.selector);
        ref.twap(address(p), WINDOW);
        skip(1);
        assertEq(ref.twap(address(p), WINDOW), Q96);
    }

    function test_Twap_RevertsOnZeroWindow() public {
        vm.expectRevert(IPriceReference.ZeroWindow.selector);
        ref.twap(address(pool), 0);
    }

    function test_Twap_RevertsWhenMeanTickIsOutOfRange() public {
        MockUniswapV3Pool p = _poolAt(TickMath.MAX_TICK + 1);
        vm.expectRevert(TickMath.T.selector);
        ref.twap(address(p), WINDOW);
    }

    /// @dev Invariant 17: a swap that pushes the spot price inside the block does not move anything read here.
    function test_SpotMoveInSameBlockDoesNotMoveResults() public {
        uint256 price = ref.twap(address(pool), WINDOW);
        uint256 value = ref.valueInUsdc(ETH, 1 ether);
        uint256 minOut = ref.minimumOut(USDC, ETH, 3000e6, 50);

        pool.setTick(TickMath.MIN_TICK);
        pool.setTick(TickMath.MAX_TICK);

        assertEq(ref.twap(address(pool), WINDOW), price);
        assertEq(ref.valueInUsdc(ETH, 1 ether), value);
        assertEq(ref.minimumOut(USDC, ETH, 3000e6, 50), minOut);

        // One second later the pushed price starts to count, so the test above is not blind.
        skip(1);
        assertTrue(ref.twap(address(pool), WINDOW) != price);
    }

    // ---------------------------------------------------------------- valueInUsdc

    function testFuzz_ValueInUsdc_UsdcIsUnchanged(uint256 amount) public view {
        assertEq(ref.valueInUsdc(USDC, amount), amount);
    }

    function test_ValueInUsdc_Eth() public view {
        assertEq(ref.valueInUsdc(ETH, 1 ether), ONE_ETH_IN_USDC);
        assertEq(ref.valueInUsdc(WETH, 1 ether), ONE_ETH_IN_USDC);
        assertEq(ref.valueInUsdc(ETH, 0.5 ether), ONE_ETH_IN_USDC / 2);
        assertEq(ref.valueInUsdc(ETH, 1 gwei), 3); // 3.0001 units: rounds down
    }

    function test_ValueInUsdc_WethAsToken0() public {
        // Same market, addresses swapped so WETH sorts first and the tick flips sign.
        address usdc = address(0x2000);
        address weth = address(0x1000);
        MockUniswapV3Pool p = new MockUniswapV3Pool(usdc, weth, -TICK_3000);
        PriceReference r = _ref(usdc, weth, address(p));
        skip(WINDOW);
        assertEq(p.token0(), weth);
        assertEq(r.valueInUsdc(ETH, 1 ether), ONE_ETH_IN_USDC);
        assertEq(r.minimumOut(usdc, ETH, 3000e6, 0), 999_965_237_739_680_568);
    }

    function test_ValueInUsdc_RevertsForUnknownAsset() public {
        vm.expectRevert(IPriceReference.NoPool.selector);
        ref.valueInUsdc(address(0x3000), 1);
    }

    function test_ValueInUsdc_RevertsWithoutEnoughHistory() public {
        MockUniswapV3Pool p = new MockUniswapV3Pool(USDC, WETH, TICK_3000);
        PriceReference r = _ref(USDC, WETH, address(p));
        vm.expectRevert(IPriceReference.NotEnoughHistory.selector);
        r.valueInUsdc(ETH, 1 ether);
        assertEq(r.valueInUsdc(USDC, 5), 5);
    }

    // ---------------------------------------------------------------- minimumOut

    function test_MinimumOut_EthToUsdc() public view {
        assertEq(ref.minimumOut(ETH, USDC, 1 ether, 0), ONE_ETH_IN_USDC);
        // 3000104290 * 0.995 = 2985103768.55
        assertEq(ref.minimumOut(ETH, USDC, 1 ether, 50), 2_985_103_768);
    }

    /// @dev 3000e6 / 3000.104290406 USDC per ETH = 0.999965237739680568 ETH.
    function test_MinimumOut_UsdcToEth() public view {
        assertEq(ref.minimumOut(USDC, ETH, 3000e6, 0), 999_965_237_739_680_568);
        assertEq(ref.minimumOut(USDC, WETH, 3000e6, 0), 999_965_237_739_680_568);
    }

    function test_MinimumOut_FullSlippageIsZero() public view {
        assertEq(ref.minimumOut(ETH, USDC, 1 ether, 10_000), 0);
    }

    function test_MinimumOut_RevertsOnSlippageAboveAll() public {
        vm.expectRevert(IPriceReference.SlippageTooHigh.selector);
        ref.minimumOut(ETH, USDC, 1 ether, 10_001);
    }

    function test_MinimumOut_RevertsForSameAsset() public {
        vm.expectRevert(IPriceReference.NoPool.selector);
        ref.minimumOut(USDC, USDC, 1, 0);
        vm.expectRevert(IPriceReference.NoPool.selector);
        ref.minimumOut(ETH, ETH, 1, 0);
    }

    /// @dev Wrapping ETH into WETH is not a swap: no pool, no price.
    function test_MinimumOut_RevertsForEthAndWeth() public {
        vm.expectRevert(IPriceReference.NoPool.selector);
        ref.minimumOut(ETH, WETH, 1, 0);
        vm.expectRevert(IPriceReference.NoPool.selector);
        ref.minimumOut(WETH, ETH, 1, 0);
        vm.expectRevert(IPriceReference.NoPool.selector);
        ref.minimumOut(WETH, WETH, 1, 0);
    }

    function test_MinimumOut_RevertsForUnknownAsset() public {
        vm.expectRevert(IPriceReference.NoPool.selector);
        ref.minimumOut(address(0x3000), USDC, 1, 0);
        vm.expectRevert(IPriceReference.NoPool.selector);
        ref.minimumOut(ETH, address(0x3000), 1, 0);
    }

    function test_MinimumOut_RevertsWithoutEnoughHistory() public {
        MockUniswapV3Pool p = new MockUniswapV3Pool(USDC, WETH, TICK_3000);
        PriceReference r = _ref(USDC, WETH, address(p));
        skip(WINDOW - 1);
        vm.expectRevert(IPriceReference.NotEnoughHistory.selector);
        r.minimumOut(ETH, USDC, 1 ether, 0);
    }

    function testFuzz_MinimumOut_FallsWithSlippage(uint256 amount, uint256 slippageA, uint256 slippageB) public view {
        amount = bound(amount, 0, 1e30);
        slippageA = bound(slippageA, 0, 10_000);
        slippageB = bound(slippageB, slippageA, 10_000);
        uint256 a = ref.minimumOut(ETH, USDC, amount, slippageA);
        assertLe(ref.minimumOut(ETH, USDC, amount, slippageB), a);
        assertLe(a, ref.valueInUsdc(ETH, amount));
    }

    function testFuzz_MinimumOut_RoundTripNeverGains(uint256 amount) public view {
        amount = bound(amount, 0, 1e30);
        uint256 usdc = ref.minimumOut(ETH, USDC, amount, 0);
        assertLe(ref.minimumOut(USDC, ETH, usdc, 0), amount);
    }

    // ---------------------------------------------------------------- several pools

    // TOKEN: 18 decimals, priced in USDC. TOKEN8: 8 decimals, priced only in WETH.
    address constant TOKEN = address(0x3000);
    address constant TOKEN8 = address(0x4000);
    /// @dev USDC is token0: TOKEN wei per USDC unit = 1.0001^269392, about 5e11, so 1 TOKEN is about 2 USDC.
    int24 constant TICK_TOKEN = 269_392;
    /// @dev WETH is token0: TOKEN8 units per WETH wei = 1.0001^-260229, about 5e-12, so 1 ETH is about 0.05 TOKEN8.
    int24 constant TICK_TOKEN8 = -260_229;

    function _multi() internal returns (PriceReference r) {
        address[] memory pools = new address[](3);
        pools[0] = address(new MockUniswapV3Pool(USDC, WETH, TICK_3000));
        pools[1] = address(new MockUniswapV3Pool(TOKEN, USDC, TICK_TOKEN));
        pools[2] = address(new MockUniswapV3Pool(TOKEN8, WETH, TICK_TOKEN8));
        r = new PriceReference(USDC, WETH, pools);
        skip(WINDOW);
        assertEq(r.poolFor(TOKEN, USDC), pools[1]);
        assertEq(r.poolFor(ETH, TOKEN8), pools[2]);
    }

    /// @dev Expected values: 1.0001^tick at 80 digits, floored.
    function test_Multi_QuotesEachPool() public {
        PriceReference r = _multi();
        assertEq(r.valueInUsdc(ETH, 1 ether), ONE_ETH_IN_USDC);
        assertEq(r.valueInUsdc(TOKEN, 1e18), 2_000_041);
        assertEq(r.minimumOut(TOKEN, USDC, 1e18, 0), 2_000_041);
        assertEq(r.minimumOut(USDC, TOKEN, 2e6, 0), 999_979_194_638_430_710);
        assertEq(r.minimumOut(ETH, TOKEN8, 1 ether, 0), 4_999_921);
        assertEq(r.minimumOut(WETH, TOKEN8, 1 ether, 0), 4_999_921);
        assertEq(r.minimumOut(TOKEN8, ETH, 0.05e8, 0), 1_000_015_738_365_893_742);
    }

    function test_Multi_UnregisteredPairRevertsNoPool() public {
        PriceReference r = _multi();
        vm.expectRevert(IPriceReference.NoPool.selector);
        r.minimumOut(TOKEN, ETH, 1e18, 0);
        vm.expectRevert(IPriceReference.NoPool.selector);
        r.minimumOut(TOKEN, TOKEN8, 1e18, 0);
        vm.expectRevert(IPriceReference.NoPool.selector);
        r.minimumOut(ETH, WETH, 1 ether, 0);
    }

    /// @dev No multi-hop: TOKEN8 has a WETH pool and WETH has a USDC pool, but TOKEN8 has no USDC value.
    function test_Multi_ValueInUsdcNeedsDirectPool() public {
        PriceReference r = _multi();
        vm.expectRevert(IPriceReference.NoPool.selector);
        r.valueInUsdc(TOKEN8, 1e8);
    }

    // ---------------------------------------------------------------- fuzz: mean tick

    /// @dev Two ticks splitting the window: the mean is floor((a*x + b*(W-x)) / W), rounded toward negative
    /// infinity.
    function testFuzz_Twap_MatchesFlooredMeanTick(int24 a, int24 b, uint32 x) public {
        a = int24(bound(a, TickMath.MIN_TICK, TickMath.MAX_TICK));
        b = int24(bound(b, TickMath.MIN_TICK, TickMath.MAX_TICK));
        x = uint32(bound(x, 0, WINDOW));
        MockUniswapV3Pool p = new MockUniswapV3Pool(USDC, WETH, a);
        skip(x);
        p.setTick(b);
        skip(WINDOW - x);

        int256 sum = int256(a) * int256(uint256(x)) + int256(b) * int256(uint256(WINDOW - x));
        int256 mean = sum / int256(uint256(WINDOW));
        if (sum < 0 && sum % int256(uint256(WINDOW)) != 0) mean--;
        // A mean of two in-range ticks is in range.
        // forge-lint: disable-next-line(unsafe-typecast)
        assertEq(ref.twap(address(p), WINDOW), _priceAtTick(int24(mean)));
    }

    /// @dev getSqrtRatioAtTick rises with the tick and stays within its documented bounds.
    function testFuzz_SqrtRatio_MonotonicAndBounded(int24 tick) public pure {
        tick = int24(bound(tick, TickMath.MIN_TICK, TickMath.MAX_TICK - 1));
        uint160 s = TickMath.getSqrtRatioAtTick(tick);
        assertLt(s, TickMath.getSqrtRatioAtTick(tick + 1));
        assertGe(s, TickMath.MIN_SQRT_RATIO);
        assertLt(s, TickMath.MAX_SQRT_RATIO);
    }

    function test_SqrtRatio_KnownValues() public pure {
        assertEq(TickMath.getSqrtRatioAtTick(0), Q96);
        assertEq(TickMath.getSqrtRatioAtTick(TickMath.MIN_TICK), TickMath.MIN_SQRT_RATIO);
        assertEq(TickMath.getSqrtRatioAtTick(TickMath.MAX_TICK), TickMath.MAX_SQRT_RATIO);
        // sqrt(1.0001^tick) * 2^96 at 80 digits, floored. The library rounds up, and is accurate to well under 1e-15.
        assertApproxEqRel(TickMath.getSqrtRatioAtTick(1), 79_232_123_823_359_799_118_286_999_567, 1e3);
        assertApproxEqRel(TickMath.getSqrtRatioAtTick(-1), 79_224_201_403_219_477_170_569_942_573, 1e3);
        assertApproxEqRel(TickMath.getSqrtRatioAtTick(1000), 83_290_069_058_676_223_003_182_343_269, 1e3);
        assertApproxEqRel(TickMath.getSqrtRatioAtTick(-1000), 75_364_347_830_767_020_784_054_125_654, 1e3);
        assertApproxEqRel(TickMath.getSqrtRatioAtTick(100_000), 11_755_562_826_496_067_164_730_007_768_449, 1e3);
        assertApproxEqRel(TickMath.getSqrtRatioAtTick(-100_000), 533_968_626_430_936_354_154_228_407, 1e3);
        assertApproxEqRel(TickMath.getSqrtRatioAtTick(TICK_3000), 1_446_476_584_571_639_225_752_396_618_629_937, 1e3);
    }
}
