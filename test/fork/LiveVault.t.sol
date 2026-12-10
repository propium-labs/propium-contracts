// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {CustomRevert} from "v4-core/libraries/CustomRevert.sol";
import {PropiumVault} from "../../src/PropiumVault.sol";
import {PropiumRouter} from "../../src/PropiumRouter.sol";

interface IWHYPE is IERC20 {
    function deposit() external payable;
}

/// Runs against the deployed vault and router on a local fork of Elysium mainnet, priced by the live signed feed.
/// Nothing is broadcast: deposits, swaps and owner calls only change the local fork. Run: make fork-test
contract LiveVaultTest is Test {
    PropiumVault constant VAULT = PropiumVault(0x21A1D8904b760c49812C6fB6bf7a8d3941f66888);
    PropiumRouter constant ROUTER = PropiumRouter(0x991FCdC6c27342F7946cE3a769dD87b132F99AF9);
    IERC20 constant USDC = IERC20(0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65);
    IWHYPE constant WHYPE = IWHYPE(0xbA876237B0F021A6c6D852d6c26E107997cC5E81);

    address lp = makeAddr("lp");
    address trader = makeAddr("trader");

    function setUp() public {
        bytes memory data = vm.envOr("FEED_HOOKDATA", bytes(""));
        if (data.length == 0) vm.skip(true); // `forge test` alone skips this file; `make fork-test` passes a live update
        vm.createSelectFork(vm.envOr("ELYSIUM_RPC_URL", string("https://rpc.elysium.kinetiq.xyz")));
        (PropiumVault.PriceUpdate memory u, bytes memory sig) = abi.decode(data, (PropiumVault.PriceUpdate, bytes));
        if (block.timestamp <= u.timestamp) vm.warp(u.timestamp + 1);
        if (VAULT.price().timestamp < u.timestamp) VAULT.pushPrice(u, sig); // permissionless, checks the feed signer

        _fund(lp, 20_000e6, 100e18);
        _fund(trader, 5_000e6, 110e18);
        vm.startPrank(lp);
        USDC.approve(address(VAULT), type(uint256).max);
        WHYPE.approve(address(VAULT), type(uint256).max);
        vm.startPrank(trader);
        USDC.approve(address(ROUTER), type(uint256).max);
        WHYPE.approve(address(ROUTER), type(uint256).max);
        vm.stopPrank();
    }

    function test_depositBothSides() public {
        uint256 before = VAULT.totalAssets();
        uint256 shares = _seed();
        uint256 mid = VAULT.freshMid();
        uint256 added = VAULT.totalAssets() - before;
        console2.log("deposit 20,000 USDC + 100 WHYPE at mid", _fmt(mid, 18, 4));
        console2.log("shares minted", _fmt(shares, 12, 2));
        console2.log("NAV added, USDC", _fmt(added, 6, 2));
        assertApproxEqAbs(added, 20_000e6 + 100e18 * mid / 1e30, 2);
    }

    function test_sellHypeAtQuote() public {
        _seed();
        int256 inv = VAULT.inventory();
        (uint256 q,,,) = VAULT.quote(true, 10e18);
        vm.prank(trader);
        uint256 out = ROUTER.swap(true, 10e18, q, block.timestamp, "");
        console2.log("sell 10 WHYPE, contract quote", _fmt(q, 6, 6));
        console2.log("sell 10 WHYPE, USDC received", _fmt(out, 6, 6));
        assertEq(out, q);
        assertEq(VAULT.inventory(), inv + 10e18);
    }

    function test_buyHypeAtQuote() public {
        _seed();
        int256 inv = VAULT.inventory();
        (uint256 q,,,) = VAULT.quote(false, 1_000e6);
        vm.prank(trader);
        uint256 out = ROUTER.swap(false, 1_000e6, q, block.timestamp, "");
        console2.log("buy with 1,000 USDC, contract quote", _fmt(q, 18, 6));
        console2.log("buy with 1,000 USDC, WHYPE received", _fmt(out, 18, 6));
        assertEq(out, q);
        assertEq(VAULT.inventory(), inv - int256(out));
    }

    function test_withdrawProRata() public {
        uint256 shares = _seed();
        vm.prank(trader);
        ROUTER.swap(true, 10e18, 0, block.timestamp, ""); // the vault now holds more HYPE, less USDC
        uint256 worth = VAULT.convertToAssets(shares);
        vm.prank(lp);
        (uint256 u, uint256 h) = VAULT.redeemProRata(shares, lp, lp);
        console2.log("redeem all shares, USDC back", _fmt(u, 6, 2));
        console2.log("redeem all shares, WHYPE back", _fmt(h, 18, 4));
        assertEq(VAULT.balanceOf(lp), 0);
        assertApproxEqAbs(u + h * VAULT.freshMid() / 1e30, worth, 2);
    }

    function test_ownerCannotPassCaps() public {
        address owner = VAULT.owner();
        console2.log("owner", owner);
        _tryParams(owner, 101, 0, 0, "fee 101 bp (cap 100)");
        _tryParams(owner, 0, 201, 0, "skew 201 bp (cap 200)");
        _tryParams(owner, 0, 0, 61, "max age 61 s (cap 60)");

        PropiumVault.Params memory same = _params();
        vm.prank(trader);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, trader));
        VAULT.setParams(same);
        console2.log("setParams from any other wallet: reverted OwnableUnauthorizedAccount");
    }

    function test_pauseKeepsExitOpen() public {
        uint256 shares = _seed();
        vm.prank(VAULT.owner());
        VAULT.setPaused(true);

        vm.prank(trader);
        vm.expectRevert(_hookError(PropiumVault.IsPaused.selector));
        ROUTER.swap(true, 1e18, 0, block.timestamp, "");
        console2.log("paused: swap reverted IsPaused");

        vm.prank(lp);
        (uint256 u, uint256 h) = VAULT.redeemProRata(shares, lp, lp);
        console2.log("paused: redeemProRata, USDC back", _fmt(u, 6, 2));
        console2.log("paused: redeemProRata, WHYPE back", _fmt(h, 18, 4));
        assertGt(u, 0);
        assertGt(h, 0);
    }

    function test_inventoryCapHolds() public {
        _seed();
        (,,, uint128 maxInventory,,,) = VAULT.params();
        int256 inv = VAULT.inventory();
        uint256 room = uint256(int256(uint256(maxInventory)) - inv); // HYPE the vault can still take in
        vm.startPrank(trader);
        ROUTER.swap(true, room - 1e18, 0, block.timestamp, "");
        console2.log("max inventory, HYPE", _fmt(maxInventory, 18, 0));
        console2.log("inventory after a sell, HYPE", _fmt(uint256(VAULT.inventory()), 18, 0));
        vm.expectRevert(_hookError(PropiumVault.InventoryCap.selector));
        ROUTER.swap(true, 2e18, 0, block.timestamp, "");
        vm.stopPrank();
        console2.log("sell 2 more WHYPE: reverted InventoryCap");
    }

    function test_stalePriceStopsQuotes() public {
        (,, uint32 maxAge,,,,) = VAULT.params();
        vm.warp(VAULT.price().timestamp + maxAge + 1);
        vm.expectRevert(PropiumVault.StalePrice.selector);
        VAULT.quote(true, 1e18);
        console2.log("price older than max age (s)", maxAge);
        console2.log("quote: reverted StalePrice");
    }

    // ---------------------------------------------------------------- helpers

    function _seed() internal returns (uint256 shares) {
        vm.startPrank(lp);
        shares = VAULT.deposit(20_000e6, lp) + VAULT.depositHype(100e18, lp);
        vm.stopPrank();
    }

    function _fund(address who, uint256 usdc, uint256 hype) internal {
        deal(address(USDC), who, usdc);
        vm.deal(who, hype);
        vm.prank(who);
        WHYPE.deposit{value: hype}();
    }

    function _params() internal view returns (PropiumVault.Params memory p) {
        (p.feeBps, p.skewBps, p.maxAge, p.maxInventory, p.maxNetDelta, p.hedgeThreshold, p.hedgeLimitBps) =
            VAULT.params();
    }

    function _tryParams(address owner, uint16 fee, uint16 skew, uint32 age, string memory what) internal {
        PropiumVault.Params memory p = _params();
        if (fee > 0) p.feeBps = fee;
        if (skew > 0) p.skewBps = skew;
        if (age > 0) p.maxAge = age;
        vm.prank(owner);
        vm.expectRevert(PropiumVault.ParamOutOfRange.selector);
        VAULT.setParams(p);
        console2.log(string.concat("owner sets ", what, ": reverted ParamOutOfRange"));
    }

    /// Hook reverts reach the caller wrapped by the PoolManager.
    function _hookError(bytes4 reason) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            address(VAULT),
            IHooks.beforeSwap.selector,
            abi.encodePacked(reason),
            abi.encodePacked(Hooks.HookCallFailed.selector)
        );
    }

    function _fmt(uint256 v, uint8 dec, uint8 shown) internal pure returns (string memory) {
        string memory s = vm.toString(v / 10 ** dec);
        if (shown == 0) return s;
        string memory f = vm.toString(v % 10 ** dec / 10 ** (dec - shown) + 10 ** shown); // leading 1 keeps the zeros
        return string.concat(s, ".", _slice(f, 1));
    }

    function _slice(string memory s, uint256 from) internal pure returns (string memory) {
        bytes memory b = bytes(s);
        bytes memory o = new bytes(b.length - from);
        for (uint256 i; i < o.length; ++i) o[i] = b[i + from];
        return string(o);
    }
}
