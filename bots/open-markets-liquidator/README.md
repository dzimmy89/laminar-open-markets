# Laminar Open Markets liquidation bot

An open-source liquidation bot for Laminar Open Markets (`src/markets/`). It has **no special rights**: every call it
makes is public, so anyone can run it, and Laminar runs it only as a best-effort backstop. Liquidations are first come,
first served, and the bot competes with everyone else.

## What it does

Each round (every `POLL_MS`):

1. Reads every market from `LaminarMarketFactory` (`marketCount`, `marketAt`) and each market's collaterals. Markets
   are frozen at creation, so each is read once.
2. Collects borrowers from each market's `Borrow` events, and liquidators who took on debt from `Liquidate` events.
3. Posts Pyth where it is needed (below).
4. For every borrower with debt and every collateral it enabled on the EVC (EVK refuses the others with `E_CollateralDisabled`), asks EVK `checkLiquidation(bot, borrower, escrow)`. A reverting
   oracle (stale or dead feed) is logged and skipped: nobody can liquidate that position until the feed is back.
5. Prices the offer with the market's own oracle (mid price, as EVK does for liquidation) and sizes it to the bot's
   balance of the borrow asset. It acts as soon as the profit at the mid is above the gas the
   liquidation is expected to cost: `LIQUIDATION_GAS` (expected use, not the `MAX_GAS` limit) times the current gas
   price, priced as WETH in the market's unit of account by the market's own oracle (or another market's oracle with
   the same unit of account when that one has no WETH; a gas cost no oracle prices is a skip). `MIN_PROFIT_BPS` adds
   an optional floor as bps of the repaid value. Every `skip` and `opportunity` line carries `profitValue`,
   `gasUnits`, `gasPrice`, `gasCostValue` and `gasPricedBy`.
6. In live mode, sends one EVC batch as a single transaction:
   `enableController`, then `liquidate(borrower, escrow, repay, minYield)`, then `repay(max)`
   from the bot's own balance, then `disableController`, then optionally `redeem(max)` of the seized escrow shares to
   the underlying token. The bot's account is checked once, at the end, when it has no debt. The transaction is
   simulated first; a lost race or a moved price just shows up as `simulation_failed` and the next round re-reads.

The bot pays with the borrow asset it holds and receives collateral at EVK's liquidation discount. It does not sell
that collateral; the operator decides what to do with it. Bad debt left after a full seizure is written off by EVK
inside that market only.

## Posting Pyth prices

Laminar's launch markets price each token with a `LaminarCompositeOracle`: a Chainlink path, a 30 minute Uniswap
TWAP and Pyth, of which two must answer. Pyth only has a price on Ethereum when someone posts one, and nobody is
obliged to. Without a fresh Pyth price (findings LC-1 and LC-2 of an internal security review):

- when a token falls fast, Chainlink and the TWAP disagree, the oracle's liquidation price is the higher, stale one,
  and positions that are under water cannot be liquidated until the TWAP catches up;
- when either of the two fails, the oracle has no price at all and nothing that touches the token works.

So each round, before it looks for liquidations, the bot reads every composite oracle of the markets in
`LIVE_MARKETS` that have borrowers (also the composite behind a `LaminarPTOracle`). For each one that is unsettled
(bid below ask) or has no quorum, it fetches the signed price from Pyth's price service and posts it with
`updatePriceFeeds`, all feeds in one transaction. It does not post a feed again, or over a price someone else posted,
within `PYTH_MIN_INTERVAL_MS`. It posts only to the `PYTH` contract, pays at most `PYTH_MAX_FEE_WEI` in update fee,
and has its own daily gas budget so posting can never use up the liquidation budget. In shadow mode it logs
`pyth_needed` and sends nothing. Posting is public: anyone else may do the same.

## Running it

```sh
npm ci
RPC_URL=https://... FACTORY=0x... FROM_BLOCK=<factory deploy block> npm start             # shadow mode: logs only
MODE=live PRIVATE_KEY=0x... RPC_URL=... FACTORY=... FROM_BLOCK=... npm start              # sends transactions
```

| Variable | Default | Meaning |
|---|---|---|
| `RPC_URL` | required | Ethereum JSON-RPC endpoint |
| `FACTORY` | required | `LaminarMarketFactory` address |
| `FROM_BLOCK` | 0 | First block to scan for borrowers (the factory's deploy block) |
| `MODE` | `shadow` | `shadow` logs opportunities; `live` sends |
| `PRIVATE_KEY` | none | Live mode only. Use a dedicated hot key that holds only the float you want to commit |
| `SHADOW_LIQUIDATOR` | `0x…dEaD` | The address whose view `checkLiquidation` uses in shadow mode |
| `MIN_PROFIT_BPS` | 0 | Optional extra floor: smallest profit, as bps of the repaid value. The default floor is the expected gas cost |
| `LIQUIDATION_GAS` | 600000 | Gas units a liquidation is expected to use, for the gas-cost floor (the lab drill's used 430,000 to 530,000) |
| `WETH` | mainnet WETH | The token whose price prices gas |
| `YIELD_TOLERANCE_BPS` | 10 | Accepted shortfall of the seized collateral against the quote |
| `MAX_GAS_PRICE_WEI` | 200 gwei | Do not send above this gas price |
| `LIVE_MARKETS` | none | Live mode only: comma-separated markets the bot may send to. Empty means it sends nothing |
| `MAX_GAS` | 3000000 | Gas limit of one liquidation |
| `DAILY_GAS_ETH` | 0.5 | Gas the bot may pay for in one UTC day; nothing is sent once it is spent |
| `RECEIPT_TIMEOUT_MS` | 180000 | How long to wait for a receipt |
| `REDEEM_COLLATERAL` | `true` | Redeem seized escrow shares to the token in the same transaction |
| `POLL_MS` | 12000 | Time between rounds |
| `LOG_CHUNK` | 5000 | Block range per `eth_getLogs` call |
| `PYTH_POST` | `true` | Post Pyth prices for unsettled or quorum-less composite oracles of live markets |
| `PYTH` | mainnet Pyth | The only Pyth contract the bot posts to |
| `HERMES_URL` | `https://hermes.pyth.network` | Pyth's price service |
| `PYTH_API_KEY` | none | The key Pyth's price service asks for on update requests (it answers 401 without one since August 2026) |
| `PYTH_MIN_INTERVAL_MS` | 120000 | Shortest time between two posts of one feed |
| `PYTH_MAX_GAS` | 1500000 | Gas limit of one post |
| `PYTH_DAILY_GAS_ETH` | 0.1 | Gas the bot may pay for posts in one UTC day, apart from `DAILY_GAS_ETH` |
| `PYTH_MAX_FEE_WEI` | 0.001 ETH | Largest update fee paid to Pyth for one post (mainnet charges 1 wei a feed) |

Logs are one JSON object per line (`market`, `opportunity`, `skip`, `liquidated`, `simulation_failed`,
`check_failed`, `position_failed`, `receipt_timeout`, `round`, and for Pyth `pyth_needed`, `pyth_posted`,
`pyth_skipped`, `pyth_ignored`, `pyth_reverted`, `pyth_receipt_timeout`, `pyth_failed`).

## Operating notes

- **List a market in `LIVE_MARKETS` only after reading it.** Anyone can create a market and choose its oracle, and
  the bot values the collateral it buys with that oracle. In a market with a dishonest oracle the bot would pay real
  money for a worthless token. Check the oracle of every asset and the collateral tokens first. Unlisted markets are
  still watched and logged.

- Keep the bot's account free of other EVK debt: it enables a market as its controller inside the batch and releases
  it at the end.
- The first live liquidation on a market sends one `approve` of the borrow asset to that market.
- Fund the account with the borrow assets of the markets you want to cover, and ETH for gas.
- Not handled yet: flash-loan or swap-funded liquidations (capital-free), private transaction relays, and selling
  the seized collateral. These are deliberate omissions for the first version.

## Tests

```sh
npm test
```

`test/unit.test.ts` covers sizing, the profit floor and the exact batch. `test/local-chain.test.ts` starts anvil,
deploys the real Open Markets contracts with `test/markets/fixtures/LiqbotFixture.s.sol`, and checks a healthy book,
a dead feed, a BTC drop in shadow mode (nothing sent), and a live liquidation that leaves the bot with no debt, no
controller and the WBTC bought at a discount. `test/pyth.local.test.ts` does the same with
`test/markets/fixtures/PythPosterFixture.s.sol`, where WBTC is priced by a real composite oracle over two push sources
and a mock Pyth: a fall the oracle hides until the bot posts Pyth, then the liquidation; a dead source; the limits.
Both skip when anvil or forge is not installed.
