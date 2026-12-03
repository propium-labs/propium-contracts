// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {PoolManager} from "v4-core/PoolManager.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PropiumVault} from "../src/PropiumVault.sol";

/// Checks a live /api/feed response verifies on-chain. Run:
/// FEED_HOOKDATA=$(curl -s "https://dapp.propium.app/api/feed?vault=<HOOK>" | jq -r .hookData) forge test --mt test_liveFeed
contract FeedInteropTest is Test {
    address constant SIGNER = 0x8c11043AEec8b33855aD6cd4e789C5de9F8B5c93;
    uint160 constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
            | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
    );

    function hookAddress() public pure returns (address) {
        return address((uint160(uint256(keccak256("propium"))) & ~uint160(0x3FFF)) | FLAGS);
    }

    function test_liveFeed() public {
        bytes memory data = vm.envOr("FEED_HOOKDATA", bytes(""));
        if (data.length == 0) return; // skipped without a live sample
        vm.chainId(99901);
        (PropiumVault.PriceUpdate memory u, bytes memory sig) = abi.decode(data, (PropiumVault.PriceUpdate, bytes));
        vm.warp(u.timestamp + 1);
        PropiumVault.Params memory p = PropiumVault.Params(10, 20, 5, 5_000e18, 5_000e18, 1_000e18, 50);
        deployCodeTo(
            "PropiumVault.sol:PropiumVault",
            abi.encode(new PoolManager(address(this)), IERC20(address(new MockERC20("U", "U", 6))), IERC20(address(new MockERC20("H", "H", 18))), uint8(18), address(this), SIGNER, p),
            hookAddress()
        );
        PropiumVault(hookAddress()).pushPrice(u, sig);
        assertEq(PropiumVault(hookAddress()).price().mid, u.mid);
        assertGt(PropiumVault(hookAddress()).freshMid(), 0);
    }
}
