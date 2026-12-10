// The bot: discover markets and borrowers from the factory and logs, price every open position, liquidate the ones
// that pay. Stateless across restarts except for what it re-reads from the chain.
import {
  createPublicClient,
  createWalletClient,
  getAddress,
  http,
  maxUint256,
  type Address,
  type Chain,
  type PublicClient,
  type WalletClient,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { erc20Abi, evaultAbi, evcAbi, factoryAbi, oracleAbi } from "./abi.ts";
import type { Config } from "./config.ts";
import { buildBatch, collateralsToCheck, coverGas, plan, type Opportunity, type Plan } from "./plan.ts";
import { hermesFetcher, needsPyth, pythAbi, sourcesOfMarket, type FetchUpdate, type PythSource } from "./pyth.ts";

export interface MarketInfo {
  address: Address;
  asset: Address;
  oracle: Address;
  unitOfAccount: Address;
  collaterals: Address[];
  evc: Address;
}

export type Log = (event: string, fields: Record<string, unknown>) => void;

/** Prices `wei` of gas in a market's unit of account; undefined when it cannot. */
export type GasValue = (m: MarketInfo, wei: bigint) => Promise<{ value: bigint; oracle: Address } | undefined>;

export const jsonLog: Log = (event, fields) => {
  console.log(
    JSON.stringify({ t: new Date().toISOString(), event, ...fields }, (_k, v) =>
      typeof v === "bigint" ? v.toString() : v,
    ),
  );
};

const evcOfAbi = [
  { type: "function", name: "EVC", stateMutability: "view", inputs: [], outputs: [{ type: "address" }] },
] as const;

export interface RoundResult {
  markets: number;
  borrowers: number;
  candidates: number;
  plans: Plan[];
  sent: string[];
  skipped: { market: Address; violator: Address; reason: string }[];
  /** Pyth posts sent this round (transaction hashes). */
  pythPosted: string[];
}

export class Liquidator {
  readonly cfg: Config;
  readonly client: PublicClient;
  readonly wallet?: WalletClient;
  readonly account: Address;
  readonly log: Log;
  readonly markets = new Map<Address, MarketInfo>();
  readonly borrowers = new Map<Address, Set<Address>>();
  private nextBlock: bigint;
  private approved = new Set<string>();
  private readonly now: () => number;
  private gasDay = "";
  private gasSpent = 0n;
  private pythGasSpent = 0n;
  private readonly pythSources = new Map<Address, PythSource[]>();
  /** When the bot last posted each feed, in ms, keyed by feed id. */
  private readonly pythLast = new Map<string, number>();
  private readonly fetchUpdate: FetchUpdate;

  /** Prices `wei` of gas in the market's unit of account; tests on a chain with no ETH price pass their own. */
  private readonly priceGas?: GasValue;

  constructor(
    cfg: Config,
    opts: { chain?: Chain; log?: Log; now?: () => number; gasValue?: GasValue; fetchUpdate?: FetchUpdate } = {},
  ) {
    this.cfg = cfg;
    this.fetchUpdate = opts.fetchUpdate ?? hermesFetcher(cfg.hermesUrl, cfg.pythApiKey);
    this.priceGas = opts.gasValue;
    this.now = opts.now ?? Date.now;
    this.log = opts.log ?? jsonLog;
    this.client = createPublicClient({ chain: opts.chain, transport: http(cfg.rpcUrl) }) as PublicClient;
    if (cfg.mode === "live" && cfg.privateKey) {
      const acct = privateKeyToAccount(cfg.privateKey);
      this.wallet = createWalletClient({ account: acct, chain: opts.chain, transport: http(cfg.rpcUrl) });
      this.account = acct.address;
    } else {
      this.account = cfg.shadowLiquidator;
    }
    this.nextBlock = cfg.fromBlock;
  }

  /** New markets since the last call. Markets never change after creation, so each is read once. */
  async syncMarkets(): Promise<void> {
    const n = await this.client.readContract({ address: this.cfg.factory, abi: factoryAbi, functionName: "marketCount" });
    for (let i = BigInt(this.markets.size); i < n; i++) {
      const address = await this.client.readContract({
        address: this.cfg.factory,
        abi: factoryAbi,
        functionName: "marketAt",
        args: [i],
      });
      const [asset, oracle, unitOfAccount, collaterals, evc] = await Promise.all([
        this.client.readContract({ address, abi: evaultAbi, functionName: "asset" }),
        this.client.readContract({ address, abi: evaultAbi, functionName: "oracle" }),
        this.client.readContract({ address, abi: evaultAbi, functionName: "unitOfAccount" }),
        this.client.readContract({ address, abi: evaultAbi, functionName: "LTVList" }),
        this.client.readContract({ address, abi: evcOfAbi, functionName: "EVC" }),
      ]);
      this.markets.set(address, { address, asset, oracle, unitOfAccount, collaterals: [...collaterals], evc });
      this.borrowers.set(address, new Set());
      this.log("market", { market: address, asset, collaterals });
    }
  }

  /** Accounts that took on debt (borrowed, or took it over in a liquidation) since the last call. */
  async syncBorrowers(): Promise<void> {
    if (this.markets.size === 0) return;
    const head = await this.client.getBlockNumber();
    const addresses = [...this.markets.keys()];
    for (let from = this.nextBlock; from <= head; from += this.cfg.logChunk) {
      const to = from + this.cfg.logChunk - 1n < head ? from + this.cfg.logChunk - 1n : head;
      const [borrows, liqs] = await Promise.all([
        this.client.getContractEvents({ address: addresses, abi: evaultAbi, eventName: "Borrow", fromBlock: from, toBlock: to }),
        this.client.getContractEvents({
          address: addresses,
          abi: evaultAbi,
          eventName: "Liquidate",
          fromBlock: from,
          toBlock: to,
        }),
      ]);
      for (const e of borrows) this.borrowers.get(getAddress(e.address))?.add(getAddress(e.args.account!));
      for (const e of liqs) this.borrowers.get(getAddress(e.address))?.add(getAddress(e.args.liquidator!));
      // Saved per chunk: a failed call later in a long first scan resumes here, not at FROM_BLOCK.
      this.nextBlock = to + 1n;
    }
  }

  /** Gas paid for today (UTC), in wei. */
  spentToday(): bigint {
    const day = new Date(this.now()).toISOString().slice(0, 10);
    if (day !== this.gasDay) {
      this.gasDay = day;
      this.gasSpent = 0n;
      this.pythGasSpent = 0n;
    }
    return this.gasSpent;
  }

  /** Gas paid for Pyth posts today (UTC), in wei. It has its own budget, so posting cannot starve liquidations. */
  pythSpentToday(): bigint {
    this.spentToday();
    return this.pythGasSpent;
  }

  /** The Pyth feeds behind a market's composite oracles. Markets never change, so each is read once. */
  private async pythSourcesOf(m: MarketInfo): Promise<PythSource[]> {
    const known = this.pythSources.get(m.address);
    if (known) return known;
    const assets = [m.asset];
    for (const escrow of m.collaterals) {
      try {
        assets.push(await this.client.readContract({ address: escrow, abi: evaultAbi, functionName: "asset" }));
      } catch {
        // an unreadable collateral has no feed to post
      }
    }
    const all = await sourcesOfMarket(this.client, m.oracle, assets);
    const mine = all.filter((s) => s.pyth === this.cfg.pyth);
    for (const s of all) {
      if (s.pyth !== this.cfg.pyth) this.log("pyth_ignored", { market: m.address, composite: s.composite, pyth: s.pyth });
    }
    this.pythSources.set(m.address, mine);
    return mine;
  }

  /**
   * Before looking for liquidations: for every market the bot may act in that has borrowers, post a fresh Pyth price
   * for each composite oracle that is unsettled (its sources disagree, so a fast fall is priced at the stale, higher
   * quote) or has no quorum (one source failed, so nothing can be priced). Review LC-1 and LC-2. One transaction for
   * all feeds that need it. Never fatal: a failure is logged and the round goes on.
   */
  async postPyth(): Promise<string[]> {
    if (!this.cfg.pythPost) return [];
    try {
      const need = new Map<string, { s: PythSource; reason: string }>();
      for (const [market, set] of this.borrowers) {
        if (set.size === 0) continue;
        if (this.cfg.mode === "live" && !this.cfg.liveMarkets.has(getAddress(market))) continue;
        for (const s of await this.pythSourcesOf(this.markets.get(market)!)) {
          if (need.has(s.feedId)) continue;
          const reason = await needsPyth(this.client, s);
          if (reason) need.set(s.feedId, { s, reason });
        }
      }
      if (need.size === 0) return [];
      // Leave out a feed the bot posted, or anyone posted, less than the interval ago: a newer price would not settle
      // what that one did not.
      const chainNow = Number((await this.client.getBlock()).timestamp) * 1000;
      const due: { s: PythSource; reason: string }[] = [];
      for (const n of need.values()) {
        if (this.now() - (this.pythLast.get(n.s.feedId) ?? -Infinity) < this.cfg.pythMinIntervalMs) continue;
        try {
          const p = await this.client.readContract({ address: this.cfg.pyth, abi: pythAbi, functionName: "getPriceUnsafe", args: [n.s.feedId] });
          if (chainNow - Number(p.publishTime) * 1000 < this.cfg.pythMinIntervalMs) continue;
        } catch {
          // no price on chain yet for this feed: post
        }
        due.push(n);
      }
      if (due.length === 0) return [];
      const fields = { feeds: due.map((n) => n.s.feedId), composites: due.map((n) => n.s.composite), reasons: due.map((n) => n.reason) };
      if (this.cfg.mode !== "live") {
        this.log("pyth_needed", { ...fields, mode: this.cfg.mode });
        return [];
      }
      const wallet = this.wallet!;
      const gasPrice = await this.client.getGasPrice();
      if (gasPrice > this.cfg.maxGasPriceWei) {
        this.log("pyth_skipped", { ...fields, reason: `gas price ${gasPrice} above cap` });
        return [];
      }
      if (this.pythSpentToday() + this.cfg.pythMaxGas * gasPrice > this.cfg.pythDailyGasWei) {
        this.log("pyth_skipped", { ...fields, reason: "daily Pyth gas budget spent" });
        return [];
      }
      const data = await this.fetchUpdate(due.map((n) => n.s.feedId));
      const fee = await this.client.readContract({ address: this.cfg.pyth, abi: pythAbi, functionName: "getUpdateFee", args: [data] });
      if (fee > this.cfg.pythMaxFeeWei) {
        this.log("pyth_skipped", { ...fields, reason: `update fee ${fee} above PYTH_MAX_FEE_WEI` });
        return [];
      }
      const { request } = await this.client.simulateContract({
        account: wallet.account!,
        address: this.cfg.pyth,
        abi: pythAbi,
        functionName: "updatePriceFeeds",
        args: [data],
        value: fee,
        gas: this.cfg.pythMaxGas,
      });
      const hash = await wallet.writeContract(request);
      for (const n of due) this.pythLast.set(n.s.feedId, this.now());
      let receipt;
      try {
        receipt = await this.client.waitForTransactionReceipt({ hash, timeout: this.cfg.receiptTimeoutMs });
      } catch (err) {
        this.pythGasSpent += this.cfg.pythMaxGas * gasPrice;
        this.log("pyth_receipt_timeout", { ...fields, hash, error: shortError(err) });
        return [];
      }
      this.pythGasSpent += receipt.gasUsed * receipt.effectiveGasPrice;
      this.log(receipt.status === "success" ? "pyth_posted" : "pyth_reverted", {
        ...fields,
        hash,
        fee,
        gasUsed: receipt.gasUsed,
        pythSpentToday: this.pythSpentToday(),
      });
      return receipt.status === "success" ? [hash] : [];
    } catch (err) {
      this.log("pyth_failed", { error: shortError(err) });
      return [];
    }
  }

  private spend(wei: bigint): void {
    this.spentToday();
    this.gasSpent += wei;
  }

  /** Every (borrower, collateral) pair EVK says can be liquidated right now. Drops borrowers with no debt. */
  async findOpportunities(): Promise<Opportunity[]> {
    const out: Opportunity[] = [];
    for (const [market, set] of this.borrowers) {
      const info = this.markets.get(market)!;
      for (const violator of [...set]) {
        if (violator === this.account) continue;
        let debt: bigint;
        try {
          debt = await this.client.readContract({ address: market, abi: evaultAbi, functionName: "debtOf", args: [violator] });
        } catch (err) {
          this.log("check_failed", { market, violator, error: shortError(err) });
          continue;
        }
        if (debt === 0n) {
          set.delete(violator); // re-added by its next Borrow event
          continue;
        }
        // only the collaterals this violator enabled: for any other one EVK reverts E_CollateralDisabled
        let enabled: readonly Address[];
        try {
          enabled = await this.client.readContract({ address: info.evc, abi: evcAbi, functionName: "getCollaterals", args: [violator] });
        } catch (err) {
          this.log("check_failed", { market, violator, error: shortError(err) });
          continue;
        }
        for (const collateral of collateralsToCheck(info.collaterals, enabled)) {
          try {
            const [maxRepay, maxYield] = await this.client.readContract({
              address: market,
              abi: evaultAbi,
              functionName: "checkLiquidation",
              args: [this.account, violator, collateral],
            });
            if (maxRepay > 0n && maxYield > 0n) out.push({ market, violator, collateral, maxRepay, maxYield });
          } catch (err) {
            // A reverting oracle (stale or dead feed) makes the position unpriceable: nobody can liquidate it now.
            this.log("check_failed", { market, violator, collateral, error: shortError(err) });
          }
        }
      }
    }
    return out;
  }

  async price(o: Opportunity): Promise<{ maxYieldValue: bigint; maxRepayValue: bigint }> {
    const m = this.markets.get(o.market)!;
    const q = (amount: bigint, base: Address) =>
      this.client.readContract({ address: m.oracle, abi: oracleAbi, functionName: "getQuote", args: [amount, base, m.unitOfAccount] });
    const [maxYieldValue, maxRepayValue] = await Promise.all([
      q(o.maxYield, o.collateral),
      getAddress(m.asset) === getAddress(m.unitOfAccount) ? Promise.resolve(o.maxRepay) : q(o.maxRepay, m.asset),
    ]);
    return { maxYieldValue, maxRepayValue };
  }

  /** One full pass. Safe to call repeatedly. */
  async runOnce(): Promise<RoundResult> {
    await this.syncMarkets();
    await this.syncBorrowers();
    const pythPosted = await this.postPyth();
    const opps = await this.findOpportunities();
    const res: RoundResult = {
      markets: this.markets.size,
      borrowers: [...this.borrowers.values()].reduce((a, s) => a + s.size, 0),
      candidates: opps.length,
      plans: [],
      sent: [],
      skipped: [],
      pythPosted,
    };
    const busy = new Set<string>();
    for (const o of opps) {
      const key = `${o.market}:${o.violator}`;
      if (busy.has(key)) continue; // one liquidation per position per round; the next round re-reads it
      const m = this.markets.get(o.market)!;
      // Anyone can create a market, so its tokens and oracle are untrusted: a failure here must cost this position
      // only, never the round (a token whose balanceOf reverts would otherwise stop every liquidation).
      try {
        const balance = await this.client.readContract({ address: m.asset, abi: erc20Abi, functionName: "balanceOf", args: [this.account] });
        const pricing = await this.price(o);
        const p = plan(o, pricing, balance, this.cfg.minProfitBps, this.cfg.yieldToleranceBps);
        // the gas-cost floor: the expected gas (LIQUIDATION_GAS, not the MAX_GAS limit) at today's gas price
        const gasPrice = await this.client.getGasPrice();
        const gasUnits = this.cfg.liquidationGas;
        const g = "skip" in p && p.profitValue === undefined ? undefined : await this.gasValue(m, gasUnits * gasPrice);
        const gasFields = { gasUnits, gasPrice, gasCostValue: g?.value, gasPricedBy: g?.oracle };
        if ("skip" in p) {
          res.skipped.push({ market: o.market, violator: o.violator, reason: p.skip });
          this.log("skip", { ...o, reason: p.skip, profitValue: p.profitValue, ...gasFields });
          continue;
        }
        if (g === undefined) {
          const reason = "the gas cost cannot be priced (no oracle of this unit of account prices WETH)";
          res.skipped.push({ market: o.market, violator: o.violator, reason });
          this.log("skip", { ...o, reason, profitValue: p.profitValue, ...gasFields });
          continue;
        }
        const c = coverGas(p, g.value);
        if ("skip" in c) {
          res.skipped.push({ market: o.market, violator: o.violator, reason: c.skip });
          this.log("skip", { ...o, reason: c.skip, profitValue: p.profitValue, ...gasFields });
          continue;
        }
        res.plans.push(c);
        busy.add(key);
        this.log("opportunity", { ...c, ...gasFields, mode: this.cfg.mode });
        if (this.cfg.mode !== "live") continue;
        if (!this.cfg.liveMarkets.has(getAddress(o.market))) {
          res.skipped.push({ market: o.market, violator: o.violator, reason: "market is not in LIVE_MARKETS" });
          this.log("skip", { market: o.market, violator: o.violator, reason: "market is not in LIVE_MARKETS" });
          continue;
        }
        const hash = await this.execute(m, c);
        if (hash) res.sent.push(hash);
      } catch (err) {
        res.skipped.push({ market: o.market, violator: o.violator, reason: shortError(err) });
        this.log("position_failed", { market: o.market, violator: o.violator, error: shortError(err) });
      }
    }
    return res;
  }

  /**
   * `wei` of gas in the market's unit of account, priced as WETH by the market's own oracle, or, where that oracle
   * has no WETH, by another known market's oracle with the same unit of account. Undefined when none prices it.
   */
  async gasValue(m: MarketInfo, wei: bigint): Promise<{ value: bigint; oracle: Address } | undefined> {
    if (this.priceGas) return this.priceGas(m, wei);
    const others = [...this.markets.values()].filter((x) => x.unitOfAccount === m.unitOfAccount).map((x) => x.oracle);
    for (const oracle of [...new Set([m.oracle, ...others])]) {
      try {
        const value = await this.client.readContract({ address: oracle, abi: oracleAbi, functionName: "getQuote", args: [wei, this.cfg.weth, m.unitOfAccount] });
        return { value, oracle };
      } catch {
        // this oracle has no WETH (or its feed is stale): try the next
      }
    }
    return undefined;
  }

  private async execute(m: MarketInfo, p: Plan): Promise<string | undefined> {
    const wallet = this.wallet!;
    const skip = (reason: string) => {
      this.log("skip", { market: p.market, violator: p.violator, reason });
      return undefined;
    };
    const gasPrice = await this.client.getGasPrice();
    if (gasPrice > this.cfg.maxGasPriceWei) return skip(`gas price ${gasPrice} above cap`);
    // Worst case for this transaction against what is left of today's budget, before anything is sent.
    if (this.spentToday() + this.cfg.maxGas * gasPrice > this.cfg.dailyGasWei) return skip("daily gas budget spent");
    await this.ensureApproval(m);
    const items = buildBatch(m.evc, this.account, p, this.cfg.redeemCollateral);
    let request;
    try {
      ({ request } = await this.client.simulateContract({
        account: wallet.account!,
        address: m.evc,
        abi: evcAbi,
        functionName: "batch",
        args: [items],
        gas: this.cfg.maxGas,
      }));
    } catch (err) {
      // Usually a competitor got there first, or the price moved: the next round re-reads the position.
      this.log("simulation_failed", { market: p.market, violator: p.violator, error: shortError(err) });
      return undefined;
    }
    const hash = await wallet.writeContract(request);
    let receipt;
    try {
      receipt = await this.client.waitForTransactionReceipt({ hash, timeout: this.cfg.receiptTimeoutMs });
    } catch (err) {
      // Not mined in time. It may still land; its worst cost is booked so the budget cannot be overrun.
      this.spend(this.cfg.maxGas * gasPrice);
      this.log("receipt_timeout", { market: p.market, violator: p.violator, hash, error: shortError(err) });
      return undefined;
    }
    this.spend(receipt.gasUsed * receipt.effectiveGasPrice);
    this.log(receipt.status === "success" ? "liquidated" : "reverted", {
      market: p.market,
      violator: p.violator,
      repay: p.repay,
      hash,
      gasUsed: receipt.gasUsed,
      spentToday: this.spentToday(),
    });
    return receipt.status === "success" ? hash : undefined;
  }

  /** The market pulls the repaid debt from the bot with transferFrom, so it needs an allowance once per market. */
  private async ensureApproval(m: MarketInfo): Promise<void> {
    const key = `${m.asset}:${m.address}`;
    if (this.approved.has(key)) return;
    const allowance = await this.client.readContract({
      address: m.asset,
      abi: erc20Abi,
      functionName: "allowance",
      args: [this.account, m.address],
    });
    if (allowance < maxUint256 / 2n) {
      const wallet = this.wallet!;
      const hash = await wallet.writeContract({
        account: wallet.account!,
        chain: wallet.chain,
        address: m.asset,
        abi: erc20Abi,
        functionName: "approve",
        args: [m.address, maxUint256],
      });
      const receipt = await this.client.waitForTransactionReceipt({ hash, timeout: this.cfg.receiptTimeoutMs });
      this.spend(receipt.gasUsed * receipt.effectiveGasPrice);
      if (receipt.status !== "success") throw new Error(`approve of ${m.asset} reverted`);
      this.log("approved", { asset: m.asset, market: m.address, hash });
    }
    this.approved.add(key);
  }
}

/**
 * One line for the log. viem's message for a custom error puts the error on the next line ("...reverted with the
 * following signature:" then "0xa6e68d63"), so a first line that ends with a colon keeps the next non-empty one: the
 * reason (a stale feed, a disabled collateral) is the part an operator needs.
 */
export function shortError(err: unknown): string {
  const e = err as { shortMessage?: string; message?: string };
  const lines = [e.shortMessage, e.message].filter((x): x is string => typeof x === "string").join("\n").split("\n").map((l) => l.trim());
  const first = lines[0] ?? String(err);
  if (!first.endsWith(":")) return first;
  // the short message may stop at the colon: the full message repeats it and then gives the selector
  const next = lines.slice(1).find((l) => l !== "" && l !== first);
  return next ? `${first} ${next}` : first;
}
