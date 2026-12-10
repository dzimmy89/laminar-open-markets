// Entry point: `node src/main.ts`. See README.md for the environment variables.
import { loadConfig } from "./config.ts";
import { Liquidator, jsonLog, shortError } from "./bot.ts";

const cfg = loadConfig();
const bot = new Liquidator(cfg);
jsonLog("start", { mode: cfg.mode, factory: cfg.factory, account: bot.account, fromBlock: cfg.fromBlock });

let stopping = false;
process.on("SIGINT", () => (stopping = true));
process.on("SIGTERM", () => (stopping = true));

while (!stopping) {
  try {
    const r = await bot.runOnce();
    jsonLog("round", {
      markets: r.markets,
      borrowers: r.borrowers,
      candidates: r.candidates,
      plans: r.plans.length,
      sent: r.sent.length,
      pythPosted: r.pythPosted.length,
    });
  } catch (err) {
    jsonLog("round_failed", { error: shortError(err) });
  }
  await new Promise((r) => setTimeout(r, cfg.pollMs));
}
jsonLog("stop", {});
