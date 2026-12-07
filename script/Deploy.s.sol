// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PropiumVault} from "../src/PropiumVault.sol";
import {PropiumRouter} from "../src/PropiumRouter.sol";

/// Env: POOL_MANAGER, USDC, WHYPE, OWNER, FEED_SIGNER, KEEPER (optional), and the Params fields.
/// `make plan` simulates, `make deploy` broadcasts.
contract Deploy is Script {
    address constant CREATE2 = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    uint160 constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
            | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
    );

    function run() external {
        IPoolManager pm = IPoolManager(vm.envAddress("POOL_MANAGER"));
        address usdc = vm.envAddress("USDC");
        address whype = vm.envAddress("WHYPE");
        PropiumVault.Params memory p = PropiumVault.Params({
            feeBps: uint16(vm.envUint("FEE_BPS")),
            skewBps: uint16(vm.envUint("SKEW_BPS")),
            maxAge: uint32(vm.envUint("MAX_AGE")),
            maxInventory: uint128(vm.envUint("MAX_INVENTORY")),
            maxNetDelta: uint128(vm.envUint("MAX_NET_DELTA")),
            hedgeThreshold: uint128(vm.envUint("HEDGE_THRESHOLD")),
            hedgeLimitBps: uint16(vm.envUint("HEDGE_LIMIT_BPS"))
        });
        vm.startBroadcast();
        address deployer = msg.sender;
        bytes memory code = abi.encodePacked(
            type(PropiumVault).creationCode,
            abi.encode(pm, IERC20(usdc), IERC20(whype), uint8(18), deployer, vm.envAddress("FEED_SIGNER"), p)
        );

        // Mine a salt so the address carries exactly the hook's permission bits.
        bytes32 h = keccak256(code);
        bytes32 salt;
        address hook;
        for (uint256 i;; ++i) {
            salt = bytes32(i);
            hook = address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), CREATE2, salt, h)))));
            if (uint160(hook) & Hooks.ALL_HOOK_MASK == FLAGS && hook.code.length == 0) break;
        }

        (bool ok,) = CREATE2.call(abi.encodePacked(salt, code));
        require(ok && hook.code.length > 0, "create2 failed");
        (Currency c0, Currency c1) =
            usdc < whype ? (Currency.wrap(usdc), Currency.wrap(whype)) : (Currency.wrap(whype), Currency.wrap(usdc));
        pm.initialize(PoolKey(c0, c1, 0, 1, IHooks(hook)), TickMath.getSqrtPriceAtTick(0));
        address keeper = vm.envOr("KEEPER", address(0));
        if (keeper != address(0)) PropiumVault(hook).setKeeper(keeper);
        address owner = vm.envAddress("OWNER");
        if (owner != deployer) PropiumVault(hook).transferOwnership(owner); // owner must acceptOwnership()
        PropiumRouter router = new PropiumRouter(PropiumVault(hook));
        vm.stopBroadcast();

        console2.log("PropiumVault", hook);
        console2.log("PropiumRouter", address(router));
    }
}
