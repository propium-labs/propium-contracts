# Changelog

Versions follow semver. A tag `vX.Y.Z` publishes a GitHub release with the notes below and the vault ABI.

## v0.2.2

- Correction to v0.2.1: the deployed `PropiumVault` (default compiler profile) was already 18,192 bytes, under the EIP-170 limit. The 24,800-byte artifact that failed CI is `PropiumVault.v4core.json`, an extra build from the PoolManager compiler profile that is never deployed. Optimizer runs are back to 200.
- CI now checks the deployed artifact's size directly instead of `forge build --sizes`.

## v0.2.1

- Lowered optimizer runs to 50 after `forge build --sizes` failed in CI. This was based on a misread of the size table; see v0.2.2.

## v0.2.0

- ABI committed at `abi/PropiumVault.json` (`make abi`) and attached to every release.
- New tests: net delta cap and hedge offset, signer rotation, hedge fill needs the open nonce, owner-only setters, fuzz that buys never beat the mid (22 tests).
- CI runs `forge build` and `forge test` on every push and pull request.
- MIT license file and security policy.

## v0.1.0

- `PropiumVault`: ERC-4626 vault (USDC) and Uniswap v4 hook for the USDC/WHYPE pool in one contract.
- Quotes at the signed HyperCore mid, moved against the trader by hedge slippage for the size, inventory skew and fee.
- Signed price updates (EIP-712 `PriceUpdate`) through `pushPrice` or swap `hookData`.
- Caps: max inventory, max net delta, max price age (hard cap 60 s), fee ≤ 100 bps, skew ≤ 200 bps, hedge limit ≤ 300 bps.
- `HedgeIntent` above the hedge threshold, `reportHedgeFill` from the keeper.
- `redeemProRata` works while paused or stale.
- Deploy script with CREATE2 hook address mining, run on an Elysium mainnet fork.
- Unaudited. Mainnet deployment in progress.
