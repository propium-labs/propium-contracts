# Changelog

Versions follow semver. A tag `vX.Y.Z` publishes a GitHub release with the notes below and the vault ABI.

## v0.5.0

- Invariant tests (`test/PropiumVault.invariant.t.sol`): random sequences of sells, buys, USDC and HYPE deposits, withdrawals, pro-rata exits, `collect` and price moves. They check that the inventory and net delta caps hold, that `inventory` equals the swap flow, that HYPE is conserved, and that no action lowers the share price of the depositors who stay at an unchanged mid (1 unit of rounding allowed). 64 runs of 100 calls in `forge test` and in CI.
- The invariants were checked against three broken copies of the vault (a swap that pays above mid, no caps, a pro-rata exit that pays 0.1% too much). Each one fails.
- README names the HyperCore read precompile, `EL1Read`. Support for it is in progress.
- No contract change: the deployed vault and router are the same.

## v0.4.0

- Mainnet fork tests (`test/fork/LiveVault.t.sol`, `make fork-test`): 8 tests run the deployed `PropiumVault` and `PropiumRouter` on a local fork of Elysium mainnet, priced by the live signed feed. They cover a deposit of both tokens, a sell and a buy at the contract's own quote, a pro-rata withdraw, the owner's hard caps (fee 101 bp, skew 201 bp, max age 61 s all revert), an exit while paused, the 100 HYPE inventory cap and a stale price. Nothing is broadcast. `forge test` alone skips the file.
- README: the hedging row now states both open items, the CoreWriter keeper lane and hedge P&L in the NAV. The live vault runs skew-only.
- README and docs say "verified on Sourcify" for the deployed bytecode.
- README lists a known issue: `navPerShare()` returns 10^12 instead of 10^6 while the vault has no shares. Display only; deposits and withdrawals use ERC-4626 conversions.

## v0.3.0

- `PropiumRouter`: exact-input swaps against the vault's single pool. Pulls the input from the caller, settles with the PoolManager and pays the output in one call. Checks `minOut` and a deadline, and passes the signed price through as `hookData`. Only the PoolManager can call its unlock callback.
- The deploy script deploys the router after the vault. ABI at `abi/PropiumRouter.json`, attached to the release.
- Four router tests: both directions at the contract's quote, `minOut` and deadline, signed price in `hookData`, callback access (26 tests).
- `make plan` / `make deploy` use the `propium-deployer` keystore with a password file; `make address` and `make balance` show the deployer.
- README records the canonical Elysium USDC and WHYPE and the launch parameters: fee 10 bp, skew 20 bp, max age 60 s, max inventory and max net delta 100 HYPE, skew-only.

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
