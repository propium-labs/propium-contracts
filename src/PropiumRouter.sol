// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {SwapParams} from "v4-core/types/PoolOperation.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {PropiumVault} from "./PropiumVault.sol";

/// @title PropiumRouter
/// @notice Exact-input swaps against one Propium vault pool, with a minimum output and a deadline.
/// `hookData` carries the signed price update (abi.encode(PriceUpdate, sig)) or is empty if the vault's price is fresh.
/// Pulls the input from the caller and sends the output to the caller; holds no funds between calls.
contract PropiumRouter is IUnlockCallback {
    using SafeERC20 for IERC20;

    IPoolManager public immutable poolManager;
    address public immutable hype;
    PoolKey public key;

    error Expired();
    error TooLittleReceived(uint256 out);
    error NotPoolManager();

    constructor(PropiumVault vault) {
        poolManager = vault.poolManager();
        hype = address(vault.hype());
        address usdc = vault.asset();
        (address c0, address c1) = usdc < hype ? (usdc, hype) : (hype, usdc);
        key = PoolKey(Currency.wrap(c0), Currency.wrap(c1), 0, 1, IHooks(address(vault)));
    }

    /// @notice Sell `amountIn` of HYPE for USDC (`sellHype`) or USDC for HYPE. Approve this router for the input first.
    function swap(bool sellHype, uint256 amountIn, uint256 minOut, uint256 deadline, bytes calldata hookData)
        external
        returns (uint256 out)
    {
        if (block.timestamp > deadline) revert Expired();
        out = abi.decode(poolManager.unlock(abi.encode(msg.sender, sellHype, amountIn, hookData)), (uint256));
        if (out < minOut) revert TooLittleReceived(out);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        (address payer, bool sellHype, uint256 amountIn, bytes memory hookData) =
            abi.decode(data, (address, bool, uint256, bytes));
        PoolKey memory k = key;
        bool zeroForOne = sellHype == (Currency.unwrap(k.currency0) == hype);
        BalanceDelta d = poolManager.swap(
            k,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            hookData
        );
        (Currency cin, Currency cout) = zeroForOne ? (k.currency0, k.currency1) : (k.currency1, k.currency0);
        uint256 owed = uint256(-int256(zeroForOne ? d.amount0() : d.amount1()));
        uint256 out = uint256(int256(zeroForOne ? d.amount1() : d.amount0()));

        poolManager.sync(cin);
        IERC20(Currency.unwrap(cin)).safeTransferFrom(payer, address(poolManager), owed);
        poolManager.settle();
        poolManager.take(cout, payer, out);
        return abi.encode(out);
    }
}
