// The Pyth poster end to end on a local anvil chain (review LC-1 and LC-2,
// of an internal security review): a real Open Markets market whose collateral is priced as at
// launch, by a LaminarCompositeOracle with a quorum of 2 over two push sources and the stock Pyth adapter (fixture
// script PythPosterFixture). Skips when anvil or forge is not installed.
import { after, before, test } from "node:test";
import assert from "node:assert/strict";
import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { createPublicClient, createTestClient, createWalletClient, getAddress, http, keccak256, parseAbi, toHex, zeroAddress, type Address, type Hex } from "viem";
import { foundry } from "viem/chains";
import { privateKeyToAccount } from "viem/accounts";
import { Liquidator, type Log } from "../src/bot.ts";
import { loadConfig } from "../src/config.ts";
import { needsPyth, sourcesOfAdapter } from "../src/pyth.ts";

const here = dirname(fileURLToPath(import.meta.url));
const repo = join(here, "..", "..", "..");
const bin = (n: string) => join(process.env.HOME ?? "", ".foundry", "bin", n);
const which = (n: string) => (spawnSync(n, ["--version"]).status === 0 ? n : spawnSync(bin(n), ["--version"]).status === 0 ? bin(n) : undefined);
const anvilBin = which("anvil");
const forgeBin = which("forge");
const skip = !anvilBin || !forgeBin ? "anvil or forge not installed" : false;

const KEYS = [
  "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80",
  "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d",
  "0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a",
  "0x47e179ec197488593b187f80a00eb0da91f1b9d0b13f8733639f19c30a34926a",
] as const satisfies readonly Hex[];
const PERMIT2 = "0x000000000022D473030F116dDEE9F6B43aC78BA3";
const USD = getAddress("0x0000000000000000000000000000000000000348");
const FEED = keccak256(toHex("WBTC/USD"));
const port = 19_545 + Math.floor(Math.random() * 1000);
const rpcUrl = `http://127.0.0.1:${port}`;

let anvil: ChildProcess | undefined;
const fx: Record<string, Address> = {};
const liquidator = privateKeyToAccount(KEYS[3]);
const borrower = privateKeyToAccount(KEYS[2]).address;

const pub = createPublicClient({ chain: foundry, transport: http(rpcUrl) });
const testClient = createTestClient({ chain: foundry, mode: "anvil", transport: http(rpcUrl) });
const admin = createWalletClient({ account: privateKeyToAccount(KEYS[0]), chain: foundry, transport: http(rpcUrl) });
const abi = parseAbi([
  "function setPrice(uint256)",
  "function setDead(bool)",
  "function debtOf(address) view returns (uint256)",
  "function getQuote(uint256, address, address) view returns (uint256)",
  "function createPriceFeedUpdateData(bytes32 id, int64 price, uint64 conf, int32 expo, int64 emaPrice, uint64 emaConf, uint64 publishTime) pure returns (bytes)",
]);

const logs: { event: string; fields: Record<string, unknown> }[] = [];
const log: Log = (event, fields) => logs.push({ event, fields });
const events = (e: string) => logs.filter((l) => l.event === e);

// The price service stand-in: a signed-update blob for the mock Pyth, at `pythUsd`, stamped with the chain's clock.
let pythUsd = 50_000n;
let fetched: Hex[][] = [];
const fetchUpdate = async (ids: readonly Hex[]): Promise<Hex[]> => {
  fetched.push([...ids]);
  const now = (await pub.getBlock()).timestamp;
  const price = pythUsd * 10n ** 8n;
  return Promise.all(
    ids.map((id) => pub.readContract({ address: fx.pyth!, abi, functionName: "createPriceFeedUpdateData", args: [id, price, 0n, -8, price, 0n, now] })),
  );
};

const bot = (mode: "shadow" | "live", extra: Record<string, string> = {}) =>
  new Liquidator(
    loadConfig({
      LIVE_MARKETS: fx.market,
      PYTH: fx.pyth,
      ...extra,
      RPC_URL: rpcUrl,
      FACTORY: fx.factory,
      MODE: mode,
      PRIVATE_KEY: KEYS[3],
      SHADOW_LIQUIDATOR: liquidator.address,
      LOG_CHUNK: "50",
    }),
    { chain: foundry, log, fetchUpdate, gasValue: async () => ({ value: 10n ** 18n, oracle: zeroAddress }) },
  );
const wbtcUsd = () => pub.readContract({ address: fx.composite!, abi, functionName: "getQuote", args: [10n ** 8n, fx.wbtc!, USD] });
const set = async (oracle: Address, functionName: "setPrice" | "setDead", arg: bigint | boolean) => {
  const hash = await admin.writeContract({ address: oracle, abi, functionName, args: [arg] } as never);
  await pub.waitForTransactionReceipt({ hash });
};

before(async () => {
  if (skip) return;
  anvil = spawn(anvilBin!, ["--port", String(port), "--silent", "--code-size-limit", "60000"], { stdio: "ignore" });
  for (let i = 0; ; i++) {
    try {
      await pub.getBlockNumber();
      break;
    } catch {
      if (i > 100) throw new Error("anvil did not start");
      await new Promise((r) => setTimeout(r, 100));
    }
  }
  const src = readFileSync(join(repo, "lib/euler-vault-kit/lib/permit2/test/utils/DeployPermit2.sol"), "utf8");
  const code = src.match(/hex"([0-9a-f]+)"/)![1]!;
  await testClient.setCode({ address: PERMIT2, bytecode: `0x${code}` });
  const run = spawnSync(
    forgeBin!,
    ["script", "test/markets/fixtures/PythPosterFixture.s.sol:PythPosterFixture", "--rpc-url", rpcUrl, "--broadcast", "--slow", "-vv", "--gas-estimate-multiplier", "300"],
    // 300: the composite oracle refuses to quote unless every source can get its full gas stipend, so a borrow needs
    // a higher gas limit than it uses, and forge's default limit (130% of the simulated use) is too low.
    {
      cwd: repo,
      encoding: "utf8",
      env: { ...process.env, FOUNDRY_OFFLINE: "false", DEPLOYER_KEY: KEYS[0], LENDER_KEY: KEYS[1], BORROWER_KEY: KEYS[2], LIQUIDATOR: liquidator.address },
      maxBuffer: 64 * 1024 * 1024,
    },
  );
  for (const m of run.stdout.matchAll(/FIXTURE (\w+) (0x[0-9a-fA-F]{40})/g)) fx[m[1]!] = getAddress(m[2]!);
  if (run.status !== 0 || !fx.factory || !fx.composite) throw new Error(`fixture failed:\n${run.stdout}\n${run.stderr}`);
  await testClient.increaseTime({ seconds: 10 });
  await testClient.mine({ blocks: 1 });
});

after(() => anvil?.kill());

test("the feeds behind a composite, and behind a PT oracle's asset leg, are found; another adapter has none", { skip }, async () => {
  const direct = await sourcesOfAdapter(pub, fx.composite!);
  assert.equal(direct.length, 1);
  assert.deepEqual(
    { composite: direct[0]!.composite, pyth: direct[0]!.pyth, feedId: direct[0]!.feedId, unit: direct[0]!.unit, base: getAddress(direct[0]!.base) },
    { composite: fx.composite, pyth: fx.pyth, feedId: FEED, unit: 10n ** 8n, base: fx.wbtc },
  );
  assert.deepEqual(await sourcesOfAdapter(pub, fx.ptShape!), direct);
  assert.deepEqual(await sourcesOfAdapter(pub, fx.chainlink!), []);
  assert.deepEqual(await sourcesOfAdapter(pub, fx.wbtc!), []);
  assert.equal(await needsPyth(pub, direct[0]!), undefined, "two push sources that agree are settled");
});

test("a settled book: nothing is fetched or posted", { skip }, async () => {
  const r = await bot("live").runOnce();
  assert.equal(r.borrowers, 1);
  assert.equal(r.candidates, 0);
  assert.deepEqual(r.pythPosted, []);
  assert.equal(fetched.length, 0);
});

test("LC-1: BTC falls on Chainlink only; without a Pyth price the position cannot be liquidated", { skip }, async () => {
  // 1 WBTC against 44k USDC, liquidation LTV 80%. Chainlink says 50k (40k of borrowing room: under water), the
  // lagging TWAP still says 60k. The composite's liquidation price is the higher of the two.
  await set(fx.chainlink!, "setPrice", 50_000n * 10n ** 18n);
  assert.equal(await wbtcUsd(), 60_000n * 10n ** 18n);
  const r = await bot("live", { PYTH_POST: "false" }).runOnce();
  assert.equal(r.candidates, 0);
  assert.deepEqual(r.pythPosted, []);
  assert.equal(fetched.length, 0);
});

test("shadow mode says a Pyth price is needed and sends nothing", { skip }, async () => {
  logs.length = 0;
  const r = await bot("shadow").runOnce();
  assert.deepEqual(r.pythPosted, []);
  assert.equal(fetched.length, 0);
  const needed = events("pyth_needed");
  assert.equal(needed.length, 1);
  assert.deepEqual(needed[0]!.fields.feeds, [FEED]);
  assert.deepEqual(needed[0]!.fields.reasons, ["unsettled"]);
});

test("the bot posts only to the Pyth contract it is configured with", { skip }, async () => {
  logs.length = 0;
  const r = await bot("live", { PYTH: "0x4305FB66699C3B2702D4d05CF36551390A4c69C6" }).runOnce();
  assert.deepEqual(r.pythPosted, []);
  assert.equal(fetched.length, 0);
  assert.equal(events("pyth_ignored").length, 1);
});

test("an update fee above PYTH_MAX_FEE_WEI is not paid", { skip }, async () => {
  logs.length = 0;
  const r = await bot("live", { PYTH_MAX_FEE_WEI: "0" }).runOnce();
  assert.deepEqual(r.pythPosted, []);
  assert.match(String(events("pyth_skipped")[0]?.fields.reason), /PYTH_MAX_FEE_WEI/);
  fetched = [];
});

test("LC-1 fixed: live mode posts the Pyth price and liquidates in the same round", { skip }, async () => {
  logs.length = 0;
  const debtBefore = await pub.readContract({ address: fx.market!, abi, functionName: "debtOf", args: [borrower] });
  const b = bot("live");
  const r = await b.runOnce();
  assert.equal(r.pythPosted.length, 1);
  assert.deepEqual(fetched, [[FEED]]);
  assert.equal(await wbtcUsd(), 50_000n * 10n ** 18n, "the median of three prices the fall");
  assert.equal(r.candidates, 1);
  assert.equal(r.sent.length, 1);
  assert.ok((await pub.readContract({ address: fx.market!, abi, functionName: "debtOf", args: [borrower] })) < debtBefore);
  assert.ok(b.pythSpentToday() > 0n, "the post is booked against the Pyth gas budget");
  assert.equal(events("pyth_posted").length, 1);

  // The sources still disagree, and the price just posted is fresh: the same bot does not post again.
  const again = await b.runOnce();
  assert.deepEqual(again.pythPosted, []);
  // Nor does a restarted bot, which sees the fresh price on chain.
  const restarted = await bot("live").runOnce();
  assert.deepEqual(restarted.pythPosted, []);
  assert.equal(fetched.length, 1);
});

test("LC-2 fixed: one push source dead and the Pyth price gone stale means no price; the bot posts and pricing is back", { skip }, async () => {
  await set(fx.twap!, "setDead", true);
  await testClient.increaseTime({ seconds: 700 }); // past the adapter's 10 minutes
  await testClient.mine({ blocks: 1 });
  await assert.rejects(wbtcUsd(), "one source of three is below the quorum");
  logs.length = 0;
  fetched = [];
  const r = await bot("live").runOnce();
  assert.equal(r.pythPosted.length, 1);
  assert.deepEqual(events("pyth_posted")[0]!.fields.reasons, ["no quorum"]);
  assert.equal(await wbtcUsd(), 50_000n * 10n ** 18n);
});

test("the Pyth gas budget stops posting once it is spent", { skip }, async () => {
  await testClient.increaseTime({ seconds: 700 });
  await testClient.mine({ blocks: 1 });
  logs.length = 0;
  fetched = [];
  const r = await bot("live", { PYTH_DAILY_GAS_ETH: "0" }).runOnce();
  assert.deepEqual(r.pythPosted, []);
  assert.equal(fetched.length, 0);
  assert.match(String(events("pyth_skipped")[0]?.fields.reason), /budget/);
});
