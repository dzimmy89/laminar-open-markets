// Pyth price posting (internal security review findings LC-1 and LC-2).
//
// A Laminar composite oracle prices a token from three sources with a quorum of two: a Chainlink path, a 30 minute
// Uniswap TWAP, and Pyth. Pyth only holds a price on chain when someone posts one. Without it, two things go wrong:
// when Chainlink and the TWAP disagree (a fast fall) the liquidation price is the higher, stale one, and when either
// of them fails the composite has no price at all. So before it looks for liquidations the bot checks each composite
// of its live markets and posts a fresh Pyth price for the ones that are unsettled or have no quorum.
//
// Everything here is permissionless: anyone may post a Pyth update. The bot only posts to the one Pyth contract it is
// configured with, and only for composites of markets the operator listed in LIVE_MARKETS.
import { getAddress, parseAbi, zeroAddress, type Address, type Hex, type PublicClient } from "viem";

export const pythAbi = parseAbi([
  "struct Price { int64 price; uint64 conf; int32 expo; uint256 publishTime; }",
  "function getUpdateFee(bytes[] updateData) view returns (uint256)",
  "function updatePriceFeeds(bytes[] updateData) payable",
  "function getPriceUnsafe(bytes32 id) view returns (Price)",
]);

export const adapterAbi = parseAbi([
  "function name() view returns (string)",
  "function providers() view returns (address[])",
  "function base() view returns (address)",
  "function quote() view returns (address)",
  "function pyth() view returns (address)",
  "function feedId() view returns (bytes32)",
  "function assetLeg() view returns (address)",
  "function oracleOf(address asset) view returns (address)",
  "function decimals() view returns (uint8)",
  "function getQuotes(uint256 inAmount, address base, address quote) view returns (uint256 bid, uint256 ask)",
]);

/** One Pyth feed behind one composite oracle. */
export interface PythSource {
  composite: Address;
  base: Address;
  quote: Address;
  /** One whole `base` token. */
  unit: bigint;
  pyth: Address;
  feedId: Hex;
}

/** Fetches signed updates for the feed ids, as the `bytes[]` that `updatePriceFeeds` takes. */
export type FetchUpdate = (ids: readonly Hex[]) => Promise<Hex[]>;

/** The price service request for the latest signed update of `ids`. */
export function hermesUrl(base: string, ids: readonly Hex[]): string {
  const q = ids.map((id) => `ids%5B%5D=${id}`).join("&");
  return `${base.replace(/\/+$/, "")}/v2/updates/price/latest?${q}&encoding=hex&parsed=false`;
}

/** The update blobs of a price service answer. Throws on anything that is not hex. */
export function parseHermes(body: unknown): Hex[] {
  const data = (body as { binary?: { data?: unknown } } | null)?.binary?.data;
  if (!Array.isArray(data) || data.length === 0) throw new Error("price service answer holds no update");
  return data.map((d) => {
    if (typeof d !== "string" || !/^(0x)?([0-9a-fA-F]{2})+$/.test(d)) throw new Error("price service update is not hex");
    return (d.startsWith("0x") ? d : `0x${d}`) as Hex;
  });
}

/**
 * Pyth's own Hermes has asked for an API key on its update requests since August 2026 (401 without one). `apiKey` is
 * sent as a bearer token; without one the request goes out as before, for an endpoint that needs none.
 */
export function hermesFetcher(base: string, apiKey?: string, timeoutMs = 10_000, fetchImpl: typeof fetch = fetch): FetchUpdate {
  return async (ids) => {
    const res = await fetchImpl(hermesUrl(base, ids), { headers: apiKey ? { authorization: `Bearer ${apiKey}` } : {}, signal: AbortSignal.timeout(timeoutMs) });
    if (res.status === 401 || res.status === 403) throw new Error(`price service refused the request (${res.status}): set PYTH_API_KEY`);
    if (!res.ok) throw new Error(`price service answered ${res.status}`);
    return parseHermes(await res.json());
  };
}

/**
 * The Pyth feeds behind one price adapter: a `LaminarCompositeOracle`, or a `LaminarPTOracle` (its asset leg is the
 * composite). Any other adapter, and any read that fails, gives none. Names are what the contracts report, so this is
 * only meaningful for adapters of markets the operator has read (LIVE_MARKETS).
 */
export async function sourcesOfAdapter(client: PublicClient, adapter: Address): Promise<PythSource[]> {
  const read = <T>(address: Address, functionName: string, args: readonly unknown[] = []) =>
    client.readContract({ address, abi: adapterAbi, functionName, args } as never) as Promise<T>;
  try {
    let composite = adapter;
    if ((await read<string>(adapter, "name")) === "LaminarPTOracle") composite = await read<Address>(adapter, "assetLeg");
    if (composite === zeroAddress) return [];
    if ((await read<string>(composite, "name")) !== "LaminarCompositeOracle") return [];
    const [base, quote, providers] = await Promise.all([
      read<Address>(composite, "base"),
      read<Address>(composite, "quote"),
      read<readonly Address[]>(composite, "providers"),
    ]);
    let decimals = 18;
    try {
      decimals = Number(await read<number>(base, "decimals"));
    } catch {
      // a denomination with no token (USD, BTC) counts 18 decimals, as in the price adapters
    }
    const out: PythSource[] = [];
    for (const p of providers) {
      try {
        if ((await read<string>(p, "name")) !== "PythOracle") continue;
        const [pyth, feedId] = await Promise.all([read<Address>(p, "pyth"), read<Hex>(p, "feedId")]);
        out.push({ composite: getAddress(composite), base, quote, unit: 10n ** BigInt(decimals), pyth: getAddress(pyth), feedId });
      } catch {
        // not a Pyth adapter after all
      }
    }
    return out;
  } catch {
    return [];
  }
}

/** The Pyth feeds behind every asset a market oracle prices. `assets` are tokens, not escrow vaults. */
export async function sourcesOfMarket(client: PublicClient, marketOracle: Address, assets: readonly Address[]): Promise<PythSource[]> {
  const out = new Map<string, PythSource>();
  for (const asset of assets) {
    let adapter: Address;
    try {
      adapter = await client.readContract({ address: marketOracle, abi: adapterAbi, functionName: "oracleOf", args: [asset] });
    } catch {
      continue;
    }
    if (adapter === zeroAddress) continue;
    for (const s of await sourcesOfAdapter(client, adapter)) out.set(`${s.composite}:${s.feedId}`, s);
  }
  return [...out.values()];
}

/**
 * Why a composite needs a Pyth price now, or undefined when it is settled: "no quorum" when it cannot price at all
 * (fewer than two sources answer), "unsettled" when its sources disagree (bid below ask).
 */
export async function needsPyth(client: PublicClient, s: PythSource): Promise<"no quorum" | "unsettled" | undefined> {
  try {
    const [bid, ask] = await client.readContract({
      address: s.composite,
      abi: adapterAbi,
      functionName: "getQuotes",
      args: [s.unit, s.base, s.quote],
    });
    return bid < ask ? "unsettled" : undefined;
  } catch {
    return "no quorum";
  }
}
