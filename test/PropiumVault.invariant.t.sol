// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, stdMath} from "forge-std/Test.sol";
import {PoolManager} from "v4-core/PoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PropiumVault} from "../src/PropiumVault.sol";
import {PropiumRouter} from "../src/PropiumRouter.sol";

/// @dev One trader and depositor that calls the vault in a random order with random sizes.
/// Swaps and withdrawals past a limit revert inside try/catch: the vault must refuse them and stay consistent.
contract Handler is Test {
    PropiumVault immutable vault;
    PropiumRouter immutable router;
    MockERC20 immutable usdc;
    MockERC20 immutable hype;
    uint256 immutable signerPk;

    uint64 height = 1;
    uint256 public swaps;
    uint256 public refused;
    int256 public flow; // HYPE the trader paid in (+) or received (-) through swaps
    int256 public held; // HYPE the vault must hold: deposits + swap flow - pro-rata exits
    uint256 public worstDrop; // largest fall in the share price caused by one action at an unchanged mid

    constructor(PropiumVault v, PropiumRouter r, MockERC20 u, MockERC20 h, uint256 pk, uint256 seeded) {
        (vault, router, usdc, hype, signerPk, held) = (v, r, u, h, pk, int256(seeded));
        usdc.approve(address(v), type(uint256).max);
        hype.approve(address(v), type(uint256).max);
        usdc.approve(address(r), type(uint256).max);
        hype.approve(address(r), type(uint256).max);
    }

    modifier sharePriceHolds() {
        uint256 before = vault.convertToAssets(1e12);
        _;
        uint256 afterwards = vault.convertToAssets(1e12);
        if (afterwards < before && before - afterwards > worstDrop) worstDrop = before - afterwards;
    }

    function sell(uint256 amt) external sharePriceHolds {
        amt = bound(amt, 1e15, 400e18);
        hype.mint(address(this), amt);
        try router.swap(true, amt, 0, block.timestamp, "") {
            ++swaps;
            flow += int256(amt);
            held += int256(amt);
        } catch {
            ++refused;
        }
    }

    function buy(uint256 amt) external sharePriceHolds {
        amt = bound(amt, 1e6, 12_000e6);
        usdc.mint(address(this), amt);
        try router.swap(false, amt, 0, block.timestamp, "") returns (uint256 out) {
            ++swaps;
            flow -= int256(out);
            held -= int256(out);
        } catch {
            ++refused;
        }
    }

    function deposit(uint256 amt) external sharePriceHolds {
        amt = bound(amt, 1e6, 50_000e6);
        usdc.mint(address(this), amt);
        vault.deposit(amt, address(this));
    }

    function depositHype(uint256 amt) external sharePriceHolds {
        amt = bound(amt, 1e15, 500e18);
        hype.mint(address(this), amt);
        vault.depositHype(amt, address(this));
        held += int256(amt);
    }

    function withdraw(uint256 amt) external sharePriceHolds {
        uint256 max = vault.maxWithdraw(address(this));
        if (max == 0) return;
        vault.withdraw(bound(amt, 1, max), address(this), address(this));
    }

    function redeemProRata(uint256 shares) external sharePriceHolds {
        uint256 max = vault.balanceOf(address(this));
        if (max == 0) return;
        (, uint256 h) = vault.redeemProRata(bound(shares, 1, max), address(this), address(this));
        held -= int256(h);
    }

    function collect() external sharePriceHolds {
        vault.collect();
    }

    /// @dev The mid moves, so the share price may move with it: not measured.
    function movePrice(uint256 mid) external {
        push(uint128(bound(mid, 20e18, 40e18)));
    }

    function push(uint128 mid) public {
        PropiumVault.PriceUpdate memory u;
        u.coreHeight = ++height;
        u.timestamp = uint64(block.timestamp);
        u.mid = mid;
        u.sizeUsd = [uint64(1_000), 25_000, 100_000, 500_000];
        u.slipBps = [uint32(28), 142, 285, 636];
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerPk, vault.hashPrice(u));
        vault.pushPrice(u, abi.encodePacked(r, s, v));
    }
}

/// @notice Properties that must hold after any sequence of swaps, deposits, exits and price moves.
contract PropiumVaultInvariantTest is Test {
    PoolManager pm;
    MockERC20 usdc;
    MockERC20 hype;
    PropiumVault vault;
    Handler handler;

    uint128 constant CAP = 500e18;
    uint160 constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
            | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
    );

    function setUp() public {
        vm.warp(1_800_000_000);
        pm = new PoolManager(address(this));
        usdc = new MockERC20("USD Coin", "USDC", 6);
        hype = new MockERC20("Wrapped HYPE", "WHYPE", 18);
        address hook = address((uint160(uint256(keccak256("propium"))) & ~uint160(0x3FFF)) | FLAGS);
        // Live launch parameters (fee 10, skew 20, max age 60 s, hedge limit 50), with a larger cap to match the seed.
        PropiumVault.Params memory p = PropiumVault.Params(10, 20, 60, CAP, CAP, CAP, 50);
        uint256 pk = 0xA11CE;
        deployCodeTo(
            "PropiumVault.sol:PropiumVault",
            abi.encode(pm, IERC20(address(usdc)), IERC20(address(hype)), uint8(18), address(this), vm.addr(pk), p),
            hook
        );
        vault = PropiumVault(hook);
        (address c0, address c1) =
            address(usdc) < address(hype) ? (address(usdc), address(hype)) : (address(hype), address(usdc));
        pm.initialize(PoolKey(Currency.wrap(c0), Currency.wrap(c1), 0, 1, IHooks(hook)), TickMath.getSqrtPriceAtTick(0));

        handler = new Handler(vault, new PropiumRouter(vault), usdc, hype, pk, 300e18);
        handler.push(30e18);
        // This contract is the passive depositor: it seeds the vault and never leaves.
        usdc.mint(address(this), 9_000e6);
        hype.mint(address(this), 300e18);
        usdc.approve(hook, type(uint256).max);
        hype.approve(hook, type(uint256).max);
        vault.deposit(9_000e6, address(this));
        vault.depositHype(300e18, address(this));

        targetContract(address(handler));
        bytes4[] memory s = new bytes4[](8);
        s[0] = Handler.sell.selector;
        s[1] = Handler.buy.selector;
        s[2] = Handler.deposit.selector;
        s[3] = Handler.depositHype.selector;
        s[4] = Handler.withdraw.selector;
        s[5] = Handler.redeemProRata.selector;
        s[6] = Handler.collect.selector;
        s[7] = Handler.movePrice.selector;
        targetSelector(FuzzSelector(address(handler), s));
    }

    function _bal(MockERC20 t) internal view returns (uint256) {
        return t.balanceOf(address(vault)) + pm.balanceOf(address(vault), uint256(uint160(address(t))));
    }

    function invariant_capsHold() public view {
        assertLe(stdMath.abs(vault.inventory()), CAP);
        assertLe(stdMath.abs(vault.netDelta()), CAP);
    }

    function invariant_inventoryIsTheSwapFlow() public view {
        assertEq(vault.inventory(), handler.flow());
    }

    function invariant_hypeIsConserved() public view {
        assertEq(int256(_bal(hype)), handler.held());
    }

    /// No swap, deposit or exit may take value from the depositors who stay. 1 unit (0.000001 USDC) is rounding.
    function invariant_sharePriceNeverFallsAtAFixedMid() public view {
        assertLe(handler.worstDrop(), 1);
    }

    /// Guards against a run that proves nothing because every swap was refused. Short replays of a saved failure pass.
    function afterInvariant() public view {
        if (handler.swaps() + handler.refused() >= 10) assertGt(handler.swaps(), 0);
    }
}
