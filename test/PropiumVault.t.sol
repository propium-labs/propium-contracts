// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {PoolManager} from "v4-core/PoolManager.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {SwapParams, ModifyLiquidityParams} from "v4-core/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTest} from "v4-core/test/PoolModifyLiquidityTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PropiumVault} from "../src/PropiumVault.sol";
import {PropiumRouter} from "../src/PropiumRouter.sol";

contract PropiumVaultTest is Test {
    PoolManager pm;
    PoolSwapTest router;
    MockERC20 usdc;
    MockERC20 hype;
    PropiumVault vault;
    PoolKey key;
    uint256 signerPk = 0xA11CE;
    address keeper = address(0xBEEF);
    address lp = address(0x1111);
    address user = address(0x2222);

    uint160 constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
            | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
    );

    function setUp() public {
        vm.warp(1_800_000_000);
        pm = new PoolManager(address(this));
        router = new PoolSwapTest(pm);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        hype = new MockERC20("Wrapped HYPE", "WHYPE", 18);

        address hook = address((uint160(uint256(keccak256("propium"))) & ~uint160(0x3FFF)) | FLAGS);
        deployCodeTo(
            "PropiumVault.sol:PropiumVault",
            abi.encode(pm, IERC20(address(usdc)), IERC20(address(hype)), uint8(18), address(this), vm.addr(signerPk), _params()),
            hook
        );
        vault = PropiumVault(hook);
        vault.setKeeper(keeper);

        (Currency c0, Currency c1) = address(usdc) < address(hype)
            ? (Currency.wrap(address(usdc)), Currency.wrap(address(hype)))
            : (Currency.wrap(address(hype)), Currency.wrap(address(usdc)));
        key = PoolKey(c0, c1, 0, 1, IHooks(hook));
        pm.initialize(key, TickMath.getSqrtPriceAtTick(0));

        // LP seeds the vault: 300k USDC + 10k HYPE at mid 30
        _push(30e18, 0);
        usdc.mint(lp, 300_000e6);
        hype.mint(lp, 10_000e18);
        vm.startPrank(lp);
        usdc.approve(hook, type(uint256).max);
        hype.approve(hook, type(uint256).max);
        vault.deposit(300_000e6, lp);
        vault.depositHype(10_000e18, lp);
        vm.stopPrank();

        usdc.mint(user, 1_000_000e6);
        hype.mint(user, 100_000e18);
        vm.startPrank(user);
        usdc.approve(address(router), type(uint256).max);
        hype.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    function _params() internal pure returns (PropiumVault.Params memory) {
        return PropiumVault.Params({
            feeBps: 10,
            skewBps: 20,
            maxAge: 5,
            maxInventory: 5_000e18,
            maxNetDelta: 5_000e18,
            hedgeThreshold: 1_000e18,
            hedgeLimitBps: 50
        });
    }

    function _update(uint128 mid, uint64 h) internal view returns (PropiumVault.PriceUpdate memory u) {
        u.coreHeight = h;
        u.timestamp = uint64(block.timestamp);
        u.mid = mid;
        u.sizeUsd = [uint64(1_000), 25_000, 100_000, 500_000];
        u.slipBps = [uint32(28), 142, 285, 636]; // 0.28 / 1.42 / 2.85 / 6.36 bps
    }

    function _sign(PropiumVault.PriceUpdate memory u) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerPk, vault.hashPrice(u));
        return abi.encodePacked(r, s, v);
    }

    function _push(uint128 mid, uint64 h) internal {
        PropiumVault.PriceUpdate memory u = _update(mid, h);
        vault.pushPrice(u, _sign(u));
    }

    function _swap(bool sellHype, uint256 amountIn, bytes memory hookData) internal {
        bool zeroForOne = sellHype == (Currency.unwrap(key.currency0) == address(hype));
        vm.prank(user);
        router.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            hookData
        );
    }

    function test_sellHypeAtMidMinusCosts() public {
        (uint256 q,,,) = vault.quote(true, 10e18);
        uint256 before = usdc.balanceOf(user);
        _swap(true, 10e18, "");
        assertEq(usdc.balanceOf(user) - before, q);
        // 300 USD trade: 0.28 bp slip + 10 bp fee, no skew at zero inventory
        assertEq(q, uint256(300e6) * (1_000_000 - 1028) / 1_000_000);
        assertEq(vault.inventory(), 10e18);
    }

    function test_buyHypeAtMidPlusCosts() public {
        (uint256 q,,,) = vault.quote(false, 3_000e6);
        uint256 before = hype.balanceOf(user);
        _swap(false, 3_000e6, "");
        assertEq(hype.balanceOf(user) - before, q);
        assertLt(q, 100e18);
        assertGt(q, 99.8e18);
        assertEq(vault.inventory(), -int256(q));
    }

    function test_slippageInterpolates() public view {
        assertEq(vault.slippage(500), 28);
        assertEq(vault.slippage(25_000), 142);
        assertEq(vault.slippage(62_500), uint256(213));
        assertEq(vault.slippage(900_000), uint256(987));
    }

    function test_skewMakesSellingIntoLongVaultCostlier() public {
        _swap(true, 2_000e18, "");
        (, uint256 costSell,, int256 skew) = vault.quote(true, 1e18);
        (, uint256 costBuy,,) = vault.quote(false, 30e6);
        assertEq(skew, int256(800));
        assertGt(costSell, costBuy);
    }

    function test_staleRevertsAndPriceInHookDataRevives() public {
        vm.warp(block.timestamp + 6);
        vm.expectRevert();
        _swap(true, 1e18, "");
        PropiumVault.PriceUpdate memory u = _update(31e18, 2);
        _swap(true, 1e18, abi.encode(u, _sign(u)));
        assertEq(vault.price().mid, 31e18);
    }

    function test_badSignatureRejected() public {
        PropiumVault.PriceUpdate memory u = _update(99e18, 3);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(0xBAD, vault.hashPrice(u));
        vm.expectRevert(PropiumVault.BadSignature.selector);
        vault.pushPrice(u, abi.encodePacked(r, s, v));
    }

    function test_olderUpdateRejected() public {
        _push(30e18, 10);
        PropiumVault.PriceUpdate memory u = _update(30e18, 9);
        bytes memory sig = _sign(u);
        vm.expectRevert(PropiumVault.OldPrice.selector);
        vault.pushPrice(u, sig);
    }

    function test_inventoryCap() public {
        vm.expectRevert();
        _swap(true, 5_001e18, "");
    }

    function test_hedgeIntentThenFill() public {
        vm.expectEmit(true, false, false, true, address(vault));
        emit PropiumVault.HedgeIntent(1, false, 1_200e18, 30e18 * 9_950 / 10_000);
        _swap(true, 1_200e18, "");
        assertTrue(vault.hedgeOpen());

        vm.expectRevert(PropiumVault.NotKeeper.selector);
        vault.reportHedgeFill(1, -1_200e18, 29.9e18);

        vm.prank(keeper);
        vault.reportHedgeFill(1, -1_200e18, 29.9e18);
        assertEq(vault.netDelta(), 0);
        assertFalse(vault.hedgeOpen());
    }

    function test_outsideLiquidityBlocked() public {
        PoolModifyLiquidityTest m = new PoolModifyLiquidityTest(pm);
        vm.expectRevert();
        m.modifyLiquidity(key, ModifyLiquidityParams(-60, 60, 1e18, 0), "");
    }

    function test_pausedStopsSwapsNotProRataExit() public {
        _swap(true, 100e18, "");
        vault.setPaused(true);
        vm.expectRevert();
        _swap(true, 1e18, "");

        uint256 shares = vault.balanceOf(lp);
        vm.prank(lp);
        (uint256 u, uint256 h) = vault.redeemProRata(shares, lp, lp);
        assertEq(vault.totalSupply(), 0);
        assertEq(h, 10_100e18); // swap input collected from claims
        assertGt(u, 296_000e6);
        assertEq(pm.balanceOf(address(vault), uint256(uint160(address(hype)))), 0);
    }

    function test_navCountsBothSides() public view {
        // 300k USDC + 10k HYPE * 30 = 600k USDC
        assertEq(vault.totalAssets(), 600_000e6);
    }

    function test_usdcWithdrawCollectsClaims() public {
        _swap(false, 30_000e6, ""); // USDC arrives as claims
        uint256 max = vault.maxWithdraw(lp);
        assertApproxEqAbs(max, 330_000e6, 1); // ERC-4626 rounds down
        vm.prank(lp);
        vault.withdraw(max, lp, lp);
        assertEq(usdc.balanceOf(lp), max);
    }

    function test_paramCapsEnforced() public {
        PropiumVault.Params memory p = _params();
        p.feeBps = 101;
        vm.expectRevert(PropiumVault.ParamOutOfRange.selector);
        vault.setParams(p);
        vm.prank(user);
        vm.expectRevert();
        vault.setParams(_params());
    }

    function test_exactOutputRejected() public {
        bool zeroForOne = Currency.unwrap(key.currency0) == address(hype);
        vm.prank(user);
        vm.expectRevert();
        router.swap(
            key,
            SwapParams(zeroForOne, 1e6, zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
    }

    function testFuzz_sellNeverPaysAboveMid(uint256 amt) public {
        amt = bound(amt, 1e15, 4_000e18);
        (uint256 q,,,) = vault.quote(true, amt);
        assertLe(q, amt * 30 / 1e12);
    }

    function test_netDeltaCapAndHedgeFreesRoom() public {
        PropiumVault.Params memory p = _params();
        p.maxNetDelta = 2_000e18;
        vault.setParams(p);
        vm.expectRevert();
        _swap(true, 2_001e18, "");

        // A confirmed hedge offsets inventory, so the vault can hold more than the net-delta cap.
        _swap(true, 1_200e18, "");
        vm.prank(keeper);
        vault.reportHedgeFill(1, -1_200e18, 29.9e18);
        _swap(true, 1_500e18, "");
        assertEq(vault.inventory(), 2_700e18);
        assertEq(vault.netDelta(), 1_500e18);
    }

    function test_rotatedSignerInvalidatesOldKey() public {
        uint256 next = 0xB0B;
        vault.setSigner(vm.addr(next));
        PropiumVault.PriceUpdate memory u = _update(30e18, 5);
        bytes memory oldSig = _sign(u);
        vm.expectRevert(PropiumVault.BadSignature.selector);
        vault.pushPrice(u, oldSig);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(next, vault.hashPrice(u));
        vault.pushPrice(u, abi.encodePacked(r, s, v));
        assertEq(vault.price().coreHeight, 5);
    }

    function test_reportFillNeedsOpenIntent() public {
        vm.prank(keeper);
        vm.expectRevert(PropiumVault.NoHedgeOpen.selector);
        vault.reportHedgeFill(1, -1e18, 30e18);

        _swap(true, 1_200e18, "");
        vm.prank(keeper);
        vm.expectRevert(PropiumVault.NoHedgeOpen.selector);
        vault.reportHedgeFill(2, -1_200e18, 30e18); // wrong nonce
    }

    function test_adminSettersOwnerOnly() public {
        vm.startPrank(user);
        vm.expectRevert();
        vault.setSigner(user);
        vm.expectRevert();
        vault.setKeeper(user);
        vm.expectRevert();
        vault.setPaused(true);
        vm.stopPrank();
        assertEq(vault.signer(), vm.addr(signerPk));
        assertEq(vault.keeper(), keeper);
        assertFalse(vault.paused());
    }

    function testFuzz_buyNeverPaysBelowMid(uint256 amt) public {
        amt = bound(amt, 1e6, 100_000e6);
        (uint256 q,,,) = vault.quote(false, amt);
        // USDC (6 dec) in, HYPE (18 dec) out: never more HYPE than amt / mid
        assertLe(q, amt * 1e12 / 30);
    }

    // ---------------------------------------------------------------- router

    function _router() internal returns (PropiumRouter r) {
        r = new PropiumRouter(vault);
        vm.startPrank(user);
        usdc.approve(address(r), type(uint256).max);
        hype.approve(address(r), type(uint256).max);
        vm.stopPrank();
    }

    function test_routerSwapsBothWaysAtQuote() public {
        PropiumRouter r = _router();
        (uint256 q,,,) = vault.quote(true, 10e18);
        uint256 u0 = usdc.balanceOf(user);
        vm.prank(user);
        assertEq(r.swap(true, 10e18, q, block.timestamp, ""), q);
        assertEq(usdc.balanceOf(user) - u0, q);

        (q,,,) = vault.quote(false, 3_000e6);
        uint256 h0 = hype.balanceOf(user);
        vm.prank(user);
        r.swap(false, 3_000e6, q, block.timestamp, "");
        assertEq(hype.balanceOf(user) - h0, q);
        assertEq(usdc.balanceOf(address(r)) + hype.balanceOf(address(r)), 0);
    }

    function test_routerMinOutAndDeadline() public {
        PropiumRouter r = _router();
        (uint256 q,,,) = vault.quote(true, 1e18);
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(PropiumRouter.TooLittleReceived.selector, q));
        r.swap(true, 1e18, q + 1, block.timestamp, "");
        vm.prank(user);
        vm.expectRevert(PropiumRouter.Expired.selector);
        r.swap(true, 1e18, 0, block.timestamp - 1, "");
    }

    function test_routerCarriesSignedPrice() public {
        PropiumRouter r = _router();
        vm.warp(block.timestamp + 6);
        PropiumVault.PriceUpdate memory u = _update(31e18, 3);
        bytes memory data = abi.encode(u, _sign(u)); // _sign makes an external call, so build it before the prank
        vm.prank(user);
        r.swap(true, 1e18, 1, block.timestamp, data);
        assertEq(vault.price().mid, 31e18);
    }

    function test_routerCallbackOnlyFromPoolManager() public {
        PropiumRouter r = _router();
        vm.expectRevert(PropiumRouter.NotPoolManager.selector);
        r.unlockCallback(abi.encode(user, true, 1e18, bytes("")));
    }
}
