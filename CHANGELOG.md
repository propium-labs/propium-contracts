# Changelog

Versions follow semver. A tag `vX.Y.Z` publishes a GitHub release with the notes below and the vault ABI.

## v0.1.0

- `PropiumVault`: ERC-4626 vault (USDC) and Uniswap v4 hook for the USDC/WHYPE pool in one contract.
- Quotes at the signed HyperCore mid, moved against the trader by hedge slippage for the size, inventory skew and fee.
- Signed price updates (EIP-712 `PriceUpdate`) through `pushPrice` or swap `hookData`.
- Caps: max inventory, max net delta, max price age (hard cap 60 s), fee ≤ 100 bps, skew ≤ 200 bps, hedge limit ≤ 300 bps.
- `HedgeIntent` above the hedge threshold, `reportHedgeFill` from the keeper.
- `redeemProRata` works while paused or stale.
- Deploy script with CREATE2 hook address mining, run on an Elysium mainnet fork.
- Unaudited. Mainnet deployment in progress.
