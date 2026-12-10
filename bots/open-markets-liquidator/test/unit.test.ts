import { test } from "node:test";
import assert from "node:assert/strict";
import { decodeFunctionData, getAddress, maxUint256, zeroAddress, type Address } from "viem";
import { evaultAbi, evcAbi } from "../src/abi.ts";
import { loadConfig } from "../src/config.ts";
import { buildBatch, collateralsToCheck, coverGas, plan, type Opportunity, type Plan } from "../src/plan.ts";
import { shortError } from "../src/bot.ts";
import { hermesFetcher, hermesUrl, parseHermes } from "../src/pyth.ts";

const A = (n: number): Address => getAddress(`0x${n.toString(16).padStart(40, "0")}`);
const opp: Opportunity = { market: A(1), violator: A(2), collateral: A(3), maxRepay: 10_000n, maxYield: 2_000n };

test("plan: full repay when the balance covers it, profit and min yield from the quote", () => {
  const p = plan(opp, { maxYieldValue: 11_000n, maxRepayValue: 10_000n }, 50_000n, 50n, 10n) as Plan;
  assert.equal(p.repay, 10_000n);
  assert.equal(p.expectedYield, 2_000n);
  assert.equal(p.minYield, 1_998n);
  assert.equal(p.profitValue, 1_000n);
});

test("plan: a partial repay scales yield and value with the balance", () => {
  const p = plan(opp, { maxYieldValue: 11_000n, maxRepayValue: 10_000n }, 2_500n, 50n, 0n) as Plan;
  assert.equal(p.repay, 2_500n);
  assert.equal(p.expectedYield, 500n);
  assert.equal(p.minYield, 500n);
  assert.equal(p.repayValue, 2_500n);
  assert.equal(p.yieldValue, 2_750n);
});

test("plan: skips unprofitable, empty-balance, dust and non-liquidatable cases", () => {
  assert.ok("skip" in plan(opp, { maxYieldValue: 10_040n, maxRepayValue: 10_000n }, 50_000n, 50n, 10n));
  assert.ok("skip" in plan(opp, { maxYieldValue: 9_000n, maxRepayValue: 10_000n }, 50_000n, 0n, 10n));
  assert.ok("skip" in plan(opp, { maxYieldValue: 11_000n, maxRepayValue: 10_000n }, 0n, 50n, 10n));
  assert.ok("skip" in plan({ ...opp, maxRepay: 0n }, { maxYieldValue: 1n, maxRepayValue: 0n }, 1n, 0n, 0n));
  assert.ok("skip" in plan(opp, { maxYieldValue: 11_000n, maxRepayValue: 10_000n }, 4n, 0n, 0n)); // yield rounds to 0
});

test("plan: exactly at the profit floor is accepted", () => {
  const p = plan(opp, { maxYieldValue: 10_050n, maxRepayValue: 10_000n }, 50_000n, 50n, 0n);
  assert.ok(!("skip" in p));
});

test("buildBatch: controller, liquidate, repay all, release, redeem, in that order, and no collateral enabled", () => {
  const evc = A(9);
  const liq = A(8);
  const p = plan(opp, { maxYieldValue: 11_000n, maxRepayValue: 10_000n }, 50_000n, 0n, 0n) as Plan;
  const items = buildBatch(evc, liq, p, true);
  assert.equal(items.length, 5);
  const evcCalls = items.slice(0, 1).map((i) => decodeFunctionData({ abi: evcAbi, data: i.data }));
  assert.deepEqual(
    evcCalls.map((c) => [c.functionName, c.args]),
    [
      // OM-R2 L-3: the EVC keeps at most 10 collaterals per account, so the bot never enables one.
      ["enableController", [liq, opp.market]],
    ],
  );
  for (const i of items.slice(0, 1)) {
    assert.equal(i.targetContract, evc);
    assert.equal(i.onBehalfOfAccount, zeroAddress, "EVC self-calls must name no account");
  }
  const rest = items.slice(1).map((i) => ({ i, c: decodeFunctionData({ abi: evaultAbi, data: i.data }) }));
  assert.deepEqual(rest[0]!.c.args, [opp.violator, opp.collateral, p.repay, p.minYield]);
  assert.equal(rest[0]!.c.functionName, "liquidate");
  assert.deepEqual([rest[1]!.c.functionName, rest[1]!.c.args], ["repay", [maxUint256, liq]]);
  assert.equal(rest[2]!.c.functionName, "disableController");
  assert.deepEqual([rest[3]!.c.functionName, rest[3]!.c.args], ["redeem", [maxUint256, liq, liq]]);
  assert.equal(rest[3]!.i.targetContract, opp.collateral);
  for (const { i } of rest) assert.equal(i.onBehalfOfAccount, liq);
  assert.equal(buildBatch(evc, liq, p, false).length, 4);
});

test("config: shadow by default, live needs a key, bad values refused", () => {
  const base = { RPC_URL: "http://x", FACTORY: A(5) };
  const c = loadConfig(base);
  assert.equal(c.mode, "shadow");
  assert.equal(c.privateKey, undefined);
  assert.throws(() => loadConfig({ ...base, MODE: "live" }), /PRIVATE_KEY/);
  assert.throws(() => loadConfig({ ...base, MODE: "yolo" }), /MODE/);
  assert.throws(() => loadConfig({ RPC_URL: "http://x", FACTORY: "nope" }), /not an address/);
  assert.throws(() => loadConfig({ ...base, YIELD_TOLERANCE_BPS: "10000" }), /\[0, 10000\)/);
  const live = loadConfig({ ...base, MODE: "live", PRIVATE_KEY: `0x${"11".repeat(32)}` });
  assert.equal(live.mode, "live");
  // A key given in shadow mode is never kept.
  assert.equal(loadConfig({ ...base, PRIVATE_KEY: `0x${"11".repeat(32)}` }).privateKey, undefined);
});

test("config: live markets, gas limit, daily budget and receipt timeout (OM-R2 L-1, L-4, L-5)", () => {
  const base = { RPC_URL: "http://x", FACTORY: `0x${"22".repeat(20)}` };
  const d = loadConfig(base);
  assert.equal(d.liveMarkets.size, 0, "no market is live unless listed");
  assert.equal(d.maxGas, 3_000_000n);
  assert.equal(d.dailyGasWei, 5n * 10n ** 17n);
  assert.equal(d.receiptTimeoutMs, 180_000);
  const m1 = `0x${"aa".repeat(20)}`;
  const c = loadConfig({ ...base, LIVE_MARKETS: ` ${m1}, 0x${"bb".repeat(20)} `, DAILY_GAS_ETH: "0.05", MAX_GAS: "900000" });
  assert.equal(c.liveMarkets.size, 2);
  assert.ok(c.liveMarkets.has(getAddress(m1)));
  assert.equal(c.dailyGasWei, 5n * 10n ** 16n);
  assert.equal(c.maxGas, 900_000n);
  assert.throws(() => loadConfig({ ...base, LIVE_MARKETS: "nope" }), /LIVE_MARKETS is not an address/);
  assert.throws(() => loadConfig({ ...base, DAILY_GAS_ETH: "1e3" }), /DAILY_GAS_ETH/);
  assert.throws(() => loadConfig({ ...base, MAX_GAS: "0" }), /MAX_GAS/);
});

test("collateralsToCheck: only the market's collaterals the violator enabled, in market order, any case", () => {
  const a = getAddress("0x2056ecd95e3cf2f9530b63da7fbc1ea1dbfd65ff");
  const b = getAddress("0x31fe31c717471aed526502b7f8819e08faa1dc88");
  const other = getAddress("0x44a714534b085baa2663c7b9d9faa945f4b9d7d0");
  assert.deepEqual(collateralsToCheck([a, b], [a.toLowerCase() as Address]), [a]);
  assert.deepEqual(collateralsToCheck([a, b], [other, b, a]), [a, b]);
  assert.deepEqual(collateralsToCheck([a, b], []), []);
  assert.deepEqual(collateralsToCheck([a], [other]), []);
});

test("shortError keeps the custom error selector viem puts on the next line", () => {
  const sig = 'The contract function "checkLiquidation" reverted with the following signature:';
  assert.equal(shortError({ shortMessage: `${sig}\n0xa6e68d63` }), `${sig} 0xa6e68d63`);
  assert.equal(shortError({ shortMessage: sig, message: `${sig}\n0x9b559a75\n\nUnable to decode signature "0x9b559a75"` }), `${sig} 0x9b559a75`);
  assert.equal(shortError({ shortMessage: "execution reverted\ndetails" }), "execution reverted");
  assert.equal(shortError(new Error("boom")), "boom");
  assert.equal(shortError({ shortMessage: sig }), sig);
});

test("coverGas: the default floor is the expected gas cost; a skip carries the profit for the log", () => {
  const o: Opportunity = { market: zeroAddress, violator: zeroAddress, collateral: zeroAddress, maxRepay: 1000n, maxYield: 1000n };
  const p = plan(o, { maxYieldValue: 1010n, maxRepayValue: 1000n }, 1000n, 0n, 10n);
  assert.ok(!("skip" in p));
  const pl = p as Plan;
  assert.equal(pl.profitValue, 10n);
  assert.deepEqual(coverGas(pl, 10n), { skip: "profit 10 does not cover gas 10", profitValue: 10n, repayValue: 1000n });
  const ok = coverGas(pl, 9n);
  assert.ok(!("skip" in ok) && ok.gasCostValue === 9n && ok.repay === 1000n);
});

test("plan with MIN_PROFIT_BPS 0: any profit goes on to the gas floor; no profit is skipped with its value", () => {
  const o: Opportunity = { market: zeroAddress, violator: zeroAddress, collateral: zeroAddress, maxRepay: 1000n, maxYield: 1000n };
  assert.ok(!("skip" in plan(o, { maxYieldValue: 1001n, maxRepayValue: 1000n }, 1000n, 0n, 10n)));
  const none = plan(o, { maxYieldValue: 1000n, maxRepayValue: 1000n }, 1000n, 0n, 10n);
  assert.ok("skip" in none && none.profitValue === 0n && none.repayValue === 1000n);
  const under = plan(o, { maxYieldValue: 1004n, maxRepayValue: 1000n }, 1000n, 50n, 10n);
  assert.ok("skip" in under && under.profitValue === 4n && /below 50 bps/.test(under.skip));
});

test("config: the profit floor defaults to 0 (gas only); LIQUIDATION_GAS and WETH have defaults; MAX_GAS stays the limit", () => {
  const c = loadConfig({ RPC_URL: "http://x", FACTORY: "0x802851aaD4d2fAb33d713Cde2b5cd39dA1104bD4" });
  assert.equal(c.minProfitBps, 0n);
  assert.equal(c.liquidationGas, 600000n);
  assert.equal(c.maxGas, 3000000n);
  assert.equal(c.weth, "0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2");
  assert.equal(loadConfig({ RPC_URL: "http://x", FACTORY: "0x802851aaD4d2fAb33d713Cde2b5cd39dA1104bD4", MIN_PROFIT_BPS: "25" }).minProfitBps, 25n);
});

test("pyth: the price service request names every feed, and only hex updates are accepted", () => {
  const ids = [`0x${"ab".repeat(32)}`, `0x${"cd".repeat(32)}`] as const;
  assert.equal(
    hermesUrl("https://hermes.example/", ids),
    `https://hermes.example/v2/updates/price/latest?ids%5B%5D=${ids[0]}&ids%5B%5D=${ids[1]}&encoding=hex&parsed=false`,
  );
  assert.deepEqual(parseHermes({ binary: { encoding: "hex", data: ["504e41", "0x00ff"] } }), ["0x504e41", "0x00ff"]);
  assert.throws(() => parseHermes({ binary: { data: [] } }), /no update/);
  assert.throws(() => parseHermes({}), /no update/);
  assert.throws(() => parseHermes(null), /no update/);
  assert.throws(() => parseHermes({ binary: { data: ["zz"] } }), /not hex/);
  assert.throws(() => parseHermes({ binary: { data: ["abc"] } }), /not hex/);
  assert.throws(() => parseHermes({ binary: { data: [7] } }), /not hex/);
});

test("config: Pyth posting is on by default, to mainnet Pyth, with its own gas budget and a fee cap (LC-1, LC-2)", () => {
  const base = { RPC_URL: "http://x", FACTORY: A(5) };
  const d = loadConfig(base);
  assert.equal(d.pythPost, true);
  assert.equal(d.pyth, getAddress("0x4305FB66699C3B2702D4d05CF36551390A4c69C6"));
  assert.equal(d.hermesUrl, "https://hermes.pyth.network");
  assert.equal(d.pythMinIntervalMs, 120_000);
  assert.equal(d.pythMaxGas, 1_500_000n);
  assert.equal(d.pythDailyGasWei, 10n ** 17n);
  assert.equal(d.pythMaxFeeWei, 10n ** 15n);
  assert.equal(loadConfig({ ...base, PYTH_POST: "false" }).pythPost, false);
  assert.throws(() => loadConfig({ ...base, PYTH_POST: "yes" }), /PYTH_POST/);
  assert.throws(() => loadConfig({ ...base, PYTH: "nope" }), /PYTH is not an address/);
  assert.throws(() => loadConfig({ ...base, HERMES_URL: "hermes" }), /HERMES_URL/);
  assert.throws(() => loadConfig({ ...base, PYTH_DAILY_GAS_ETH: "x" }), /PYTH_DAILY_GAS_ETH/);
  assert.throws(() => loadConfig({ ...base, PYTH_MAX_GAS: "0" }), /PYTH_MAX_GAS/);
});

test("the price service gets the API key as a bearer token, and a refusal names the missing key", async () => {
  const seen: (string | null)[] = [];
  const ok: typeof fetch = async (_u, init) => {
    seen.push(new Headers(init?.headers).get("authorization"));
    return new Response(JSON.stringify({ binary: { data: ["00ff"] } }));
  };
  assert.deepEqual(await hermesFetcher("https://hermes.example", "k", 1_000, ok)(["0xaa"]), ["0x00ff"]);
  assert.deepEqual(await hermesFetcher("https://hermes.example", undefined, 1_000, ok)(["0xaa"]), ["0x00ff"]);
  assert.deepEqual(seen, ["Bearer k", null]);
  await assert.rejects(hermesFetcher("https://hermes.example", undefined, 1_000, async () => new Response("unauthorized", { status: 401 }))(["0xaa"]), /PYTH_API_KEY/);
  assert.equal(loadConfig({ RPC_URL: "http://x", FACTORY: "0x0000000000000000000000000000000000000001", PYTH_API_KEY: "k" }).pythApiKey, "k");
});
