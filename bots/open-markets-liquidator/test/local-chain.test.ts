// End to end on a local anvil chain: the real Open Markets deployment and a real EVK market (fixture script), the
// bot in shadow mode and then live. Skips when anvil or forge is not installed.
import { after, before, test } from "node:test";
import assert from "node:assert/strict";
import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { createPublicClient, createTestClient, createWalletClient, getAddress, http, parseAbi, zeroAddress, type Address, type Hex } from "viem";
import { foundry } from "viem/chains";
import { privateKeyToAccount } from "viem/accounts";
import { Liquidator, type Log } from "../src/bot.ts";
import { loadConfig } from "../src/config.ts";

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
  "0x7c852118294e51e653712a81e05800f419141751be58f605c371e15141b007a6",
  "0x47e179ec197488593b187f80a00eb0da91f1b9d0b13f8733639f19c30a34926a",
] as const satisfies readonly Hex[];
const PERMIT2 = "0x000000000022D473030F116dDEE9F6B43aC78BA3";
const port = 18_545 + Math.floor(Math.random() * 1000);
const rpcUrl = `http://127.0.0.1:${port}`;

let anvil: ChildProcess | undefined;
const fx: Record<string, Address> = {};
const liquidator = privateKeyToAccount(KEYS[4]);
const borrower = privateKeyToAccount(KEYS[2]).address;
const borrower2 = privateKeyToAccount(KEYS[3]).address;

const pub = createPublicClient({ chain: foundry, transport: http(rpcUrl) });
const testClient = createTestClient({ chain: foundry, mode: "anvil", transport: http(rpcUrl) });
const admin = createWalletClient({ account: privateKeyToAccount(KEYS[0]), chain: foundry, transport: http(rpcUrl) });
const abi = parseAbi([
  "function setPrice(uint256)",
  "function setDead(bool)",
  "function debtOf(address) view returns (uint256)",
  "function balanceOf(address) view returns (uint256)",
  "function getControllers(address) view returns (address[])",
  "function getCollaterals(address) view returns (address[])",
  "function allowance(address, address) view returns (uint256)",
]);

const logs: { event: string; fields: Record<string, unknown> }[] = [];
const log: Log = (event, fields) => logs.push({ event, fields });
// The fixture's oracles price only USDC and WBTC, so this chain has no ETH price: the tests value the gas themselves,
// at 1 USD (1e18 in the USD unit of account) unless a test says otherwise.
let gasUsd = 10n ** 18n;
const bot = (mode: "shadow" | "live", extra: Record<string, string> = {}, Cls: typeof Liquidator = Liquidator) =>
  new Cls(
    loadConfig({
      LIVE_MARKETS: fx.market,
      ...extra,
      RPC_URL: rpcUrl,
      FACTORY: fx.factory,
      MODE: mode,
      PRIVATE_KEY: KEYS[4],
      SHADOW_LIQUIDATOR: liquidator.address,
      LOG_CHUNK: "50",
    }),
    { chain: foundry, log, gasValue: async () => ({ value: gasUsd, oracle: zeroAddress }) },
  );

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
    ["script", "test/markets/fixtures/LiqbotFixture.s.sol:LiqbotFixture", "--rpc-url", rpcUrl, "--broadcast", "--slow", "-vv"],
    {
      cwd: repo,
      encoding: "utf8",
      env: {
        ...process.env,
        FOUNDRY_OFFLINE: "false",
        DEPLOYER_KEY: KEYS[0],
        LENDER_KEY: KEYS[1],
        BORROWER_KEY: KEYS[2],
        BORROWER2_KEY: KEYS[3],
        LIQUIDATOR: liquidator.address,
      },
      maxBuffer: 64 * 1024 * 1024,
    },
  );
  for (const m of run.stdout.matchAll(/FIXTURE (\w+) (0x[0-9a-fA-F]{40})/g)) fx[m[1]!] = getAddress(m[2]!);
  if (!fx.factory) throw new Error(`fixture failed:\n${run.stdout}\n${run.stderr}`);
  await testClient.increaseTime({ seconds: 10 });
  await testClient.mine({ blocks: 1 });
});

after(() => anvil?.kill());

test("healthy book: the bot finds the market and both borrowers and plans nothing", { skip }, async () => {
  const r = await bot("shadow").runOnce();
  assert.equal(r.markets, 1);
  assert.equal(r.borrowers, 2);
  assert.equal(r.candidates, 0);
  assert.equal(r.plans.length, 0);
});

test("a dead feed is logged, not fatal", { skip }, async () => {
  await admin.writeContract({ address: fx.wbtcOracle!, abi, functionName: "setDead", args: [true] });
  logs.length = 0;
  const r = await bot("shadow").runOnce();
  assert.equal(r.candidates, 0);
  assert.ok(logs.some((l) => l.event === "check_failed"));
  await admin.writeContract({ address: fx.wbtcOracle!, abi, functionName: "setDead", args: [false] });
});

test("BTC falls: shadow mode plans the liquidation and sends nothing", { skip }, async () => {
  // 1 WBTC at 50k: 40k at the 80% liquidation LTV < 44k debt; the 30k borrower stays healthy.
  await admin.writeContract({ address: fx.wbtcOracle!, abi, functionName: "setPrice", args: [50_000n * 10n ** 18n] });
  const before = await pub.readContract({ address: fx.market!, abi, functionName: "debtOf", args: [borrower] });
  const r = await bot("shadow").runOnce();
  assert.equal(r.candidates, 1);
  assert.equal(r.plans.length, 1);
  assert.equal(r.plans[0]!.violator, borrower);
  assert.equal(r.sent.length, 0);
  assert.ok(r.plans[0]!.profitValue > 0n);
  assert.equal(await pub.readContract({ address: fx.market!, abi, functionName: "debtOf", args: [borrower] }), before);
});

test("the gas floor: a liquidation whose profit does not cover its gas is skipped, with both on the line", { skip }, async () => {
  const profit = (await bot("shadow").runOnce()).plans[0]!.profitValue;
  gasUsd = profit; // gas exactly as dear as the profit: not covered
  logs.length = 0;
  const r = await bot("shadow").runOnce();
  gasUsd = 10n ** 18n;
  assert.equal(r.plans.length, 0);
  const line = logs.find((l) => l.event === "skip" && l.fields.violator === borrower)!;
  assert.match(String(line.fields.reason), /does not cover gas/);
  assert.equal(line.fields.gasCostValue, profit);
  assert.equal(line.fields.profitValue, profit);
  assert.equal(line.fields.gasUnits, 600000n);
});

test("live mode sends nothing to a market that is not in LIVE_MARKETS (OM-R2 L-1)", { skip }, async () => {
  logs.length = 0;
  const r = await bot("live", { LIVE_MARKETS: "" }).runOnce();
  assert.equal(r.plans.length, 1, "still priced and logged");
  assert.equal(r.sent.length, 0);
  assert.ok(r.skipped.some((s) => s.reason === "market is not in LIVE_MARKETS"));
  assert.equal(await pub.readContract({ address: fx.usdc!, abi, functionName: "allowance", args: [liquidator.address, fx.market!] }), 0n, "no approval either");
});

test("live mode sends nothing once the daily gas budget is spent (OM-R2 L-4)", { skip }, async () => {
  logs.length = 0;
  const r = await bot("live", { DAILY_GAS_ETH: "0" }).runOnce();
  assert.equal(r.sent.length, 0);
  assert.ok(logs.some((l) => l.event === "skip" && l.fields.reason === "daily gas budget spent"));
});

test("a position whose pricing fails is skipped and the round goes on (OM-R2 L-2)", { skip }, async () => {
  class Broken extends Liquidator {
    override async price(): Promise<never> {
      throw new Error("hostile oracle");
    }
  }
  logs.length = 0;
  const r = await bot("live", {}, Broken).runOnce();
  assert.equal(r.candidates, 1);
  assert.equal(r.sent.length, 0);
  assert.deepEqual(r.skipped.map((s) => s.reason), ["hostile oracle"]);
  assert.ok(logs.some((l) => l.event === "position_failed"));
});

test("live mode liquidates in one batch and ends with no debt and the collateral redeemed", { skip }, async () => {
  const debtBefore = await pub.readContract({ address: fx.market!, abi, functionName: "debtOf", args: [borrower] });
  const usdcBefore = await pub.readContract({ address: fx.usdc!, abi, functionName: "balanceOf", args: [liquidator.address] });
  // Hold the chain clock at the timestamp debtBefore was read at: anvil stamps blocks with the wall clock, and a
  // second ticking over before the batch accrues interest the batch's repay-all pays on top of debtBefore. The bot
  // mines two blocks, the USDC allowance and then the batch, so pinning the next block alone leaves the batch on
  // the wall clock again.
  await testClient.setBlockTimestampInterval({ interval: 0 });
  const b = bot("live");
  const r = await b.runOnce().finally(() => testClient.removeBlockTimestampInterval());
  assert.equal(r.sent.length, 1);
  assert.ok(b.spentToday() > 0n, "the gas paid is booked against the daily budget");
  // OM-R2 L-3: the seized escrow vault is not left enabled as the bot's collateral (the EVC allows only 10).
  assert.deepEqual(await pub.readContract({ address: fx.evc!, abi, functionName: "getCollaterals", args: [liquidator.address] }), []);
  const debtAfter = await pub.readContract({ address: fx.market!, abi, functionName: "debtOf", args: [borrower] });
  const usdcAfter = await pub.readContract({ address: fx.usdc!, abi, functionName: "balanceOf", args: [liquidator.address] });
  const repaid = usdcBefore - usdcAfter;
  assert.ok(repaid > 0n && debtBefore - debtAfter >= repaid - 1n, "the bot's USDC repaid the violator's debt");
  assert.equal(await pub.readContract({ address: fx.market!, abi, functionName: "debtOf", args: [liquidator.address] }), 0n);
  assert.deepEqual(await pub.readContract({ address: fx.evc!, abi, functionName: "getControllers", args: [liquidator.address] }), []);
  assert.equal(await pub.readContract({ address: fx.escrow!, abi, functionName: "balanceOf", args: [liquidator.address] }), 0n);
  const wbtc = await pub.readContract({ address: fx.wbtc!, abi, functionName: "balanceOf", args: [liquidator.address] });
  // Seized WBTC is worth more than the USDC paid: 1 WBTC = 50,000 USDC; 6 vs 8 decimals.
  assert.ok(wbtc * 50_000n * 10n ** 6n > repaid * 10n ** 8n, `bought at a discount: ${wbtc} sat for ${repaid}`);
  // The healthy borrower was not touched.
  assert.ok((await pub.readContract({ address: fx.market!, abi, functionName: "debtOf", args: [borrower2] })) >= 30_000n * 10n ** 6n);
});
