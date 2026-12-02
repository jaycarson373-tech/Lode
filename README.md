# Lode

**A (3,3) token backed by a Hyperliquid-oriented treasury, with its NAV marked live from HyperCore
precompiles — so a Uniswap v4 pool can track it instead of a trusted feed.**

Lode holds a reserve asset plus Hyperliquid-oriented positions, and defines `$LODE`'s net asset
value from them. Anyone can **mint** `$LODE` at `backing × (1 + premium)` or **redeem** it for
`backing` of the reserve asset. The mint premium stays in the treasury, so **backing-per-token only
ratchets up** as people mint — the reflexive (3,3) accrual — while the NAV itself moves with the
treasury's Hyperliquid holdings, priced block-by-block via the **HyperCore precompiles on Elysium**.

Because both mint and redeem quote off NAV, a Uniswap v4 pool is pegged to NAV by arbitrage: the
market price can't fall below the redeem floor or rise above the mint ceiling. That's the piece from
the design this is modeled on — *"(3,3), but with a Hyperliquid-oriented treasury, its NAV tracked by
a univ4 pool through precompiles on Elysium."* (Pegisium's dynamic-fee ve(3,3) is the sibling idea;
this is the NAV-backed treasury half.)

## How it works

```
         deposit reserve                        read prices (HyperCore precompiles)
   mint ─────────────────▶ ┌───────────────────┐ ◀───────────────── IHyperCoreOracle
        backing×(1+prem)   │  LodeTreasury   │
                           │  NAV = idle reserve│  nav() / backingPerToken()
   redeem ◀──────────────  │   + Σ qty·markPx   │ ───────────────▶ a Uniswap v4 pool tracks NAV
        backing (floor)    └─────────┬──────────┘                   (arb keeps price in [floor, ceil])
                                     │ keeper: deployReserve → bridge → HL positions
                                     ▼            setHolding(index, qty)
                              Hyperliquid book
```

- **NAV** = idle reserve + Σ (holding quantity × HyperCore mark price). The price comes straight from
  HyperCore via the precompile oracle, so the mark is the market's, not a committee's.
- **Mint** charges `backing × (1 + premium)`; the premium is retained, lifting backing for every
  existing holder (reflexive appreciation — the "(3,3)").
- **Redeem** pays `backing` of the reserve asset (the floor), queued and settled from idle reserve;
  the keeper returns capital from the bridge when positions are closed.
- **Peg**: arbitrageurs keep any v4 pool's price between the redeem floor and the mint ceiling, so
  the pool "tracks NAV through the precompiles."

## Contracts

| Path | Role |
| --- | --- |
| `src/LodeToken.sol` | `$LODE` — ERC-20; mint/burn restricted to the treasury |
| `src/LodeTreasury.sol` | Reserve + Hyperliquid holdings, NAV via precompiles, mint/redeem at NAV with a retained premium, redemption queue, keeper treasury ops |
| `src/interfaces/IHyperCoreOracle.sol` | HyperCore precompile price read (`markPx`) |

## Build & test

```bash
forge install foundry-rs/forge-std
forge build --sizes
forge test -vvv
```

CI runs the full build + test suite on every push.

## Deploy to Elysium (chainId 99901)

```bash
export PRIVATE_KEY=0x... RESERVE=0x... ORACLE=0x...   # ORACLE = HyperCore precompile adapter
forge script script/Deploy.s.sol --rpc-url elysium --broadcast --private-key $PRIVATE_KEY
```

## Notes & trust boundary

- `IHyperCoreOracle` is backed on mainnet by the HyperCore read-precompile adapter; an adapter
  normalizes the precompile's native price scaling to 1e18.
- The keeper opens/closes Hyperliquid positions and reports holdings; NAV is priced from the
  precompiles, and every reserve flow is an on-chain event. A production deployment constrains the
  keeper with holding caps, a staleness/deviation guard on marks, and a timelock.
- A staked (3,3) wrapper (distribute treasury surplus as rebases) is a natural extension on top of
  the retained-premium accrual used here.

## License

MIT
