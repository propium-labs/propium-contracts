# propium-contracts

PropAMM vault for Elysium (chain 99901). One contract, `PropiumVault`, is both:

- an **ERC-4626 vault** (asset USDC; HYPE deposits via `depositHype`, valued at the fresh mid), and
- the **Uniswap v4 hook** that owns all liquidity of the USDC/WHYPE pool. Outside LPs are blocked.

Each swap is priced at the signed HyperCore mid, moved against the trader by
hedge slippage for that size + inventory skew + fee:

```
out = mid × (1 ∓ (slippage(size) + feeBps + skew))
```

## Status

| Part | Status |
|---|---|
| Vault + hook, caps, events | Written and tested (`forge test`, 26 tests incl. fuzz and a live-feed interop check) |
| Invariant tests | Written and passing: 4 properties checked after random sequences of swaps, deposits, exits and price moves (6,400 calls per run). See [Invariants](#invariants) |
| Mainnet fork tests | `make fork-test`: 8 tests against the deployed vault and router on a local fork of Elysium mainnet, priced by the live signed feed. Deposit, sell, buy, pro-rata withdraw, owner caps, exit while paused, inventory cap, stale price. Nothing is broadcast |
| `PropiumRouter` | Written and tested: exact-input swaps against the vault pool with `minOut`, a deadline and the signed price in `hookData`. Deployed by the same script |
| Deploy script | Run end to end on an Elysium mainnet fork with the real PoolManager, USDC and WHYPE: deploy, USDC deposit, WHYPE sell, `HedgeIntent`, keeper fill report |
| Mainnet deployment | **Live** (2026-12-07, block 19371859): `PropiumVault` `0x21A1D8904b760c49812C6fB6bf7a8d3941f66888`, `PropiumRouter` `0x991FCdC6c27342F7946cE3a769dD87b132F99AF9`, both verified on Sourcify (deployed bytecode matches the source). Parameters: fee 10 bp, skew 20 bp, max age 60 s, max inventory and max net delta 100 HYPE, skew-only (no keeper). Unaudited |
| App flow | dapp.propium.app/vault: deposit, swap and withdraw against the live vault (run end to end on an Elysium mainnet fork first) |
| Signed price feed (v1) | Live: `https://dapp.propium.app/api/feed`, signer `0x8c11043AEec8b33855aD6cd4e789C5de9F8B5c93` |
| Hedging | In progress: the contract emits `HedgeIntent` and accepts `reportHedgeFill` from a keeper. Live hedging needs the Elysium CoreWriter keeper lane (ArbOS upgrade) and hedge P&L counted in the vault NAV. Until then the live vault runs skew-only, with no keeper |
| HyperCore read precompile (`EL1Read`) | In progress, same upgrade. Until then the vault reads the signed price feed |
| Audit | In progress. Unaudited: do not deposit what you cannot afford to lose |

## Limits enforced in the contract

- `maxInventory`, `maxNetDelta`: swaps that would pass them revert.
- `maxAge` (≤ 60 s): quoting, share-priced deposits and USDC withdrawals stop when the price is stale.
- Hard caps on owner parameters: fee ≤ 100 bps, skew ≤ 200 bps, hedge price limit ≤ 300 bps.
- `redeemProRata` returns a slice of both tokens and works while paused or stale.
- Exact-output swaps are rejected (v1 prices exact input only).

## Invariants

`test/PropiumVault.invariant.t.sol` calls the vault and router in random order with random sizes, at the live fee, skew,
max age and hedge limit. After every call it checks:

- `|inventory|` and `|net delta|` never pass their caps.
- `inventory` equals the HYPE that swaps moved, to the wei.
- The vault's HYPE (tokens plus PoolManager claims) equals deposits + swap flow - exits, to the wei.
- At an unchanged mid, no swap, deposit or exit lowers the share price of the depositors who stay, beyond 1 unit (0.000001 USDC) of rounding.

They do not cover a mid that moves against the vault: inventory risk is real, and the share price can fall with HYPE.
For a longer run: `FOUNDRY_INVARIANT_RUNS=512 forge test --match-path test/PropiumVault.invariant.t.sol`.

## Known issues

- `navPerShare()` returns 10^12 instead of 10^6 (1.000000 USDC) while the vault has no shares. It is a display function only: deposits and withdrawals use ERC-4626 `convertToShares` / `convertToAssets`, which are correct. Read the share price with `convertToAssets(1e12)`. The live contract cannot change; the fix ships with the next deployment.

## Signed price feed

`PriceUpdate(uint64 coreHeight, uint64 timestamp, uint128 mid, uint64[4] sizeUsd, uint32[4] slipBps)`,
EIP-712 domain `Propium` / `1` / chain 99901 / the vault address. `mid` is USD per HYPE with 18 decimals,
`slipBps` are hundredths of a bp at each size. Post it with `pushPrice`, or pass
`abi.encode(update, signature)` as swap `hookData` (the feed returns it ready-made as `hookData`).
In v1 `coreHeight` carries HyperCore's book time in ms.

## Events

`Quote`, `InventoryUpdated`, `HedgeIntent`, `HedgeFilled`, `PriceUpdated`, `Paused`, `ParamsSet`, `SignerSet`, `KeeperSet`.

## Use

```sh
forge test
make fork-test            # the deployed vault on a local Elysium mainnet fork, live signed feed (ARGS=-vv prints each result)
# live feed interop (address is the test hook address):
FEED_HOOKDATA=$(curl -s "https://dapp.propium.app/api/feed?vault=0x6ad546949f852fa1ea65c92c52dce5cf543ca888" | jq -r .hookData) forge test --mt test_liveFeed
make plan    # simulate on Elysium
make deploy  # broadcast + Sourcify verify
```

Deploy config lives outside the repo in `~/.config/propium/contracts.env`: `POOL_MANAGER`
(Elysium Uniswap v4 PoolManager `0xe2e105d3f7209a9da11f83ccf3e7398a753823f1`), `USDC`
(`0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65`), `WHYPE` (`0xbA876237B0F021A6c6D852d6c26E107997cC5E81`), `OWNER`,
`FEED_SIGNER`, `KEEPER`, `FEE_BPS`, `SKEW_BPS`, `MAX_AGE`, `MAX_INVENTORY`, `MAX_NET_DELTA`,
`HEDGE_THRESHOLD`, `HEDGE_LIMIT_BPS`. USDC and WHYPE are the canonical tokens from Elysium's
[contract addresses](https://elysium.kinetiq.xyz/docs/contract-addresses) page; look-alike WHYPE tokens exist.
Deployer: `make wallet`, then `cast wallet import propium-deployer --interactive`.

## ABI

`abi/PropiumVault.json` is the vault ABI (`make abi` refreshes it). Every GitHub release also attaches it.

## Releases

Tags `vX.Y.Z` publish a GitHub release with the matching `CHANGELOG.md` section. See [CHANGELOG.md](CHANGELOG.md).

Security reports: see [SECURITY.md](SECURITY.md).

License: MIT.
