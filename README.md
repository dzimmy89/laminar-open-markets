# Laminar Open Markets

Laminar Open Markets is a lending protocol where anyone can open a market for any asset, and no one can change it
afterwards. Not the creator, and not Laminar. More at [laminar.gg](https://laminar.gg).

Every market is a standard [Euler Vault Kit](https://github.com/euler-xyz/euler-vault-kit) vault, used exactly as
Euler wrote it. Nothing under `lib/` is forked or patched. This repository holds the thin layer Laminar adds around
it, the tests for that layer, and an open-source liquidation bot.

## Status

**In development. Not deployed on mainnet. Not independently audited.**

- The contracts run on a private, invite-only test network.
- The contracts were written by Claude, Anthropic's AI model, and reviewed by the same model. That is not an
  independent audit.
- A public contest with outside security researchers comes before any outside deposit.

Do not use this code with real funds.

## How a market works

A market lends one asset against up to ten kinds of collateral. Whoever creates it chooses the terms once. Creating a
market is a single transaction that anyone can send, and the factory gives up the vault's governor in that same
transaction.

```mermaid
flowchart LR
    C[Creator] -->|createMarket, one transaction| F[LaminarMarketFactory]
    F -->|deploys and freezes| V[EVK borrow vault<br/>governor = address 0]
    F -->|deploys| O[LaminarMarketOracle<br/>immutable]
    O --> P[Per-asset oracles<br/>e.g. LaminarCompositeOracle]
    V -->|LTV entries| E[Escrow vaults<br/>one per collateral asset, never lend]
    L[Lender] --> V
    B[Borrower] --> E
    B --> V
    Q[Anyone] -->|liquidate| V
```

- **Open creation.** No listing committee and no vote. The factory's checks stop broken markets, not risky ones.
- **Frozen at creation.** No owner, allowlist, pause or upgrade path in the factory or in anything it deploys.
- **Isolated risk.** Escrow vaults hold collateral and never lend, so bad debt stays inside the market that took it.
- **Open liquidation.** Liquidation is Euler's own, open to anyone.

## Contracts

| Contract | What it does |
|---|---|
| `src/markets/LaminarMarketFactory.sol` | Creates a market on unmodified EVK, configures it and renounces its governor in one transaction |
| `src/markets/LaminarMarketOracle.sol` | The immutable oracle of one market. Prices escrow-vault shares without a governor-set router |
| `src/oracle/LaminarCompositeOracle.sol` | Median of several independent price sources with a quorum. Sources that can be refreshed inside a transaction count for the quorum but never set the price |
| `src/markets/LaminarNullAdmin.sol` | Holds the admin role of EVK's `ProtocolConfig`. It has no functions, so the protocol fee settings are fixed for good |
| `src/markets/LaminarFeeRouter.sol` | The app's optional path into markets, which charges a capped fee. Calling the markets directly costs no router fee |
| `src/markets/LaminarFeeCollector.sol` | Receives the router's fees |
| `src/markets/intents/` | Cross-chain entry through NEAR Intents: a per-user position contract at a predictable address that receives collateral from another chain and opens the loan |

The only key that remains after deployment is the fee owner of `LaminarFeeRouter`. It sets fee rates under a fixed
cap, with a delay on any raise. It cannot pause anything, upgrade anything, or move a user's tokens or positions.

## Build and test

Requires [Foundry](https://getfoundry.sh).

```sh
git clone --recurse-submodules https://github.com/dzimmy89/laminar-open-markets
cd laminar-open-markets
forge build
forge test
```

`test/markets/` holds the unit, fuzz and invariant tests, run against locally deployed EVK vaults.
`test/contest/OpenMarketsPoC.t.sol` is a ready base for writing a proof of concept.

## Liquidation bot

`bots/open-markets-liquidator/` is a liquidation bot in TypeScript. It has no special rights: every call it makes is
public, and anyone can run it. See [its README](bots/open-markets-liquidator/README.md).

```sh
cd bots/open-markets-liquidator
npm ci
npm test
```

Its end-to-end tests deploy the real contracts to a local anvil chain, so they need Foundry installed. The private
keys in those tests are anvil's published default test keys.

## Licence

- Contracts, tests and scripts: Business Source License 1.1 (`BUSL-1.1`), as marked in each file.
- Liquidation bot: MIT, see `bots/open-markets-liquidator/LICENSE`.
- Code under `lib/` belongs to its own authors under its own licences.

## Disclaimer

This repository describes software in development. It is not an offer of securities, an invitation to invest, or a
promise of any return. Lending and borrowing can lose value, including through liquidation.
