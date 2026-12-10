// Configuration from environment variables. The bot starts in shadow mode: it finds and prices liquidations and
// logs them, and sends nothing unless MODE=live and PRIVATE_KEY are both set.
import { getAddress, isAddress, type Address, type Hex } from "viem";

export type Mode = "shadow" | "live";

export interface Config {
  rpcUrl: string;
  factory: Address;
  fromBlock: bigint;
  mode: Mode;
  privateKey?: Hex;
  /** Account whose position limits are used in shadow mode (any address; defaults to a fixed dummy). */
  shadowLiquidator: Address;
  /** Optional extra floor: smallest profit as a share of the repaid value, in basis points (default 0: none). The
   *  default floor is the expected gas cost. */
  minProfitBps: bigint;
  /** Gas units one liquidation is expected to use, for the gas-cost floor (the send's limit is maxGas). */
  liquidationGas: bigint;
  /** The token whose price prices gas (ETH): WETH. */
  weth: Address;
  /** Accepted shortfall of the received collateral against the quote at simulation time, in basis points. */
  yieldToleranceBps: bigint;
  /** Do not send when the gas price is above this, in wei. */
  maxGasPriceWei: bigint;
  /** Gas limit of one liquidation. With `maxGasPriceWei` it bounds what one transaction can cost. */
  maxGas: bigint;
  /** Gas the bot may pay for in one UTC day, in wei. Nothing is sent once it is spent. */
  dailyGasWei: bigint;
  /** How long to wait for a receipt before the round moves on, in ms. */
  receiptTimeoutMs: number;
  /**
   * The markets the bot may send to in live mode. Anyone can create a market and choose its oracle, and the bot
   * prices a liquidation with that oracle, so it only spends money in markets the operator has read and listed.
   * Every other market is still watched and logged.
   */
  liveMarkets: ReadonlySet<Address>;
  /** Redeem the seized escrow shares to the underlying token in the same transaction. */
  redeemCollateral: boolean;
  pollMs: number;
  logChunk: bigint;
  /** Post a fresh Pyth price for a live market's composite oracle that is unsettled or has no quorum (LC-1, LC-2). */
  pythPost: boolean;
  /** The only Pyth contract the bot posts to. A composite whose Pyth adapter names another one is left alone. */
  pyth: Address;
  /** Pyth's price service, where the signed updates come from. */
  hermesUrl: string;
  /** The key Pyth's price service asks for on update requests; sent as a bearer token. */
  pythApiKey?: string;
  /** Do not post for a feed again, or over a price someone else posted, sooner than this, in ms. */
  pythMinIntervalMs: number;
  /** Gas limit of one Pyth post. */
  pythMaxGas: bigint;
  /** Gas the bot may pay for Pyth posts in one UTC day, in wei, apart from `dailyGasWei`. */
  pythDailyGasWei: bigint;
  /** The largest update fee the bot pays Pyth for one post, in wei. */
  pythMaxFeeWei: bigint;
}

function req(env: NodeJS.ProcessEnv, k: string): string {
  const v = env[k];
  if (v === undefined || v === "") throw new Error(`missing ${k}`);
  return v;
}

function addr(v: string, k: string): Address {
  if (!isAddress(v)) throw new Error(`${k} is not an address: ${v}`);
  return getAddress(v);
}

function ethToWei(v: string, k = "DAILY_GAS_ETH"): bigint {
  if (!/^\d+(\.\d{1,18})?$/.test(v)) throw new Error(`${k} is not a decimal amount: ${v}`);
  const [whole, frac = ""] = v.split(".");
  return BigInt(whole!) * 10n ** 18n + BigInt(frac.padEnd(18, "0"));
}

export function loadConfig(env: NodeJS.ProcessEnv = process.env): Config {
  const mode = (env.MODE ?? "shadow") as Mode;
  if (mode !== "shadow" && mode !== "live") throw new Error(`MODE must be shadow or live, got ${mode}`);
  const privateKey = env.PRIVATE_KEY as Hex | undefined;
  if (mode === "live" && (privateKey === undefined || !/^0x[0-9a-fA-F]{64}$/.test(privateKey))) {
    throw new Error("MODE=live needs PRIVATE_KEY (0x + 64 hex)");
  }
  const minProfitBps = BigInt(env.MIN_PROFIT_BPS ?? "0");
  const yieldToleranceBps = BigInt(env.YIELD_TOLERANCE_BPS ?? "10");
  if (minProfitBps < 0n || yieldToleranceBps < 0n || yieldToleranceBps >= 10_000n) {
    throw new Error("MIN_PROFIT_BPS and YIELD_TOLERANCE_BPS must be in [0, 10000)");
  }
  const liveMarkets = new Set(
    (env.LIVE_MARKETS ?? "")
      .split(",")
      .map((v) => v.trim())
      .filter(Boolean)
      .map((v) => addr(v, "LIVE_MARKETS")),
  );
  const maxGas = BigInt(env.MAX_GAS ?? "3000000");
  const dailyGasWei = ethToWei(env.DAILY_GAS_ETH ?? "0.5");
  const receiptTimeoutMs = Number(env.RECEIPT_TIMEOUT_MS ?? "180000");
  if (maxGas <= 0n || !(receiptTimeoutMs > 0)) throw new Error("MAX_GAS and RECEIPT_TIMEOUT_MS must be positive");
  const pythPost = env.PYTH_POST ?? "true";
  if (pythPost !== "true" && pythPost !== "false") throw new Error(`PYTH_POST must be true or false, got ${pythPost}`);
  const hermesUrl = env.HERMES_URL ?? "https://hermes.pyth.network";
  if (!/^https?:\/\//.test(hermesUrl)) throw new Error(`HERMES_URL is not a URL: ${hermesUrl}`);
  const pythMinIntervalMs = Number(env.PYTH_MIN_INTERVAL_MS ?? "120000");
  const pythMaxGas = BigInt(env.PYTH_MAX_GAS ?? "1500000");
  if (!(pythMinIntervalMs >= 0) || pythMaxGas <= 0n) throw new Error("PYTH_MIN_INTERVAL_MS and PYTH_MAX_GAS must be positive");
  return {
    maxGas,
    liquidationGas: BigInt(env.LIQUIDATION_GAS ?? "600000"),
    weth: addr(env.WETH ?? "0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2", "WETH"),
    dailyGasWei,
    receiptTimeoutMs,
    liveMarkets,
    rpcUrl: req(env, "RPC_URL"),
    factory: addr(req(env, "FACTORY"), "FACTORY"),
    fromBlock: BigInt(env.FROM_BLOCK ?? "0"),
    mode,
    privateKey: mode === "live" ? privateKey : undefined,
    shadowLiquidator: addr(env.SHADOW_LIQUIDATOR ?? "0x000000000000000000000000000000000000dEaD", "SHADOW_LIQUIDATOR"),
    minProfitBps,
    yieldToleranceBps,
    maxGasPriceWei: BigInt(env.MAX_GAS_PRICE_WEI ?? "200000000000"), // 200 gwei
    redeemCollateral: (env.REDEEM_COLLATERAL ?? "true") === "true",
    pollMs: Number(env.POLL_MS ?? "12000"),
    logChunk: BigInt(env.LOG_CHUNK ?? "5000"),
    pythPost: pythPost === "true",
    pyth: addr(env.PYTH ?? "0x4305FB66699C3B2702D4d05CF36551390A4c69C6", "PYTH"),
    hermesUrl,
    pythApiKey: env.PYTH_API_KEY || undefined,
    pythMinIntervalMs,
    pythMaxGas,
    pythDailyGasWei: ethToWei(env.PYTH_DAILY_GAS_ETH ?? "0.1", "PYTH_DAILY_GAS_ETH"),
    pythMaxFeeWei: BigInt(env.PYTH_MAX_FEE_WEI ?? "1000000000000000"), // 0.001 ETH; mainnet charges 1 wei a feed
  };
}
