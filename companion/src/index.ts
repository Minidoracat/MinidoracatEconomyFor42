// Entry point: node src/index.ts  (Node >= 24 strips the types itself; see config.ts for env vars)
import fs from "node:fs";
import path from "node:path";
import { Accounts } from "./accounts.ts";
import { assertSafeChildPath, assertStorageReady, createStorageGuard, resolveConfig } from "./config.ts";
import { ModDataPoller } from "./durable.ts";
import { EventStore, errorCode, errorMessage, type Logger } from "./events.ts";
import { isReservedOrderId, Orders } from "./orders.ts";
import { createServer } from "./server.ts";

const log: Logger = {
  info: (m) => console.log(`[companion] ${m}`),
  warn: (m) => console.warn(`[companion] WARN ${m}`),
  error: (m) => console.error(`[companion] ERROR ${m}`),
};

const config = resolveConfig();

// Offline check also works with the switch marker in place. Never write or start the daemon here.
const checkNames = process.argv.includes("--check-storage-names");
assertStorageReady(config, checkNames);
if (checkNames || config.storageMode === "rc4") {
  if (checkNames && !fs.statSync(config.economyDir).isDirectory()) throw new Error("Missing exchange directory");
  const conflicts: string[] = [];
  for (const dir of ["receipts", "market", "recovery", "inbox"]) {
    const source = path.join(config.economyDir, dir);
    assertSafeChildPath(config.economyDir, source, dir);
    try {
      for (const name of fs.readdirSync(source)) {
        if (isReservedOrderId(name.split(".", 1)[0] ?? "")) conflicts.push(`${dir}/${name}`);
      }
    } catch (err) {
      if (errorCode(err) !== "ENOENT") throw err;
    }
  }
  if (conflicts.length) throw new Error(`Reserved storage names; reconcile before starting: ${conflicts.join(", ")}`);
  if (checkNames) {
    log.info("No reserved storage names");
    process.exit(0);
  }
}
const storageGuard = createStorageGuard(config);

const store = new EventStore({
  economyDir: config.economyDir,
  stateDir: config.stateDir,
  maxEvents: config.maxEventsInMemory,
  storageGuard,
  log,
});
const accounts = new Accounts({
  whitelistDb: config.whitelistDb,
  playersDb: config.playersDb,
  stateDir: config.stateDir,
  identityFile: path.join(config.economyDir, "identity", "whitelist.json"),
  serverName: config.serverName,
  economyDir: config.economyDir,
  storageGuard,
  log,
});
const orders = new Orders({
  inboxDir: path.join(config.economyDir, "inbox"),
  stateDir: config.stateDir,
  economyDir: config.economyDir,
  storageGuard,
  store,
  accounts,
  log,
});
const poller = new ModDataPoller({
  modDataBin: config.modDataBin,
  modDataTag: config.modDataTag,
  economyDir: config.economyDir,
  storageGuard,
  expectedRealmId: () => store.authoritativeRealmId,
  onSettled: (snap) => {
    store.setDurable(snap.watermark, { history: snap.history });
    orders.setBinSnapshot(snap);
  },
  log,
});

// ---- main ----
fs.mkdirSync(config.stateDir, { recursive: true });
store.loadCheckpoint();
orders.loadIndex();
log.info(`storageMode=${config.storageMode} economyDir=${config.economyDir}`);
log.info(`stateDir=${config.stateDir}`);
log.info(`modData=${config.modDataBin}`);
log.info(`checkpoint file=${store.file ?? "-"} offset=${store.offset} nextIndex=${store.nextIndex}`);

const first = store.poll();
log.info(`ingested ${first} events on start (${store.events.length} in memory)`);
// Startup poll only observes global_mod_data.bin; durable state advances only after settle.
poller.poll();
accounts.refresh();
try { orders.sweep(); } catch (err) { log.error(`initial inbox sweep failed: ${errorMessage(err)}`); }

const pollTimer = setInterval(() => {
  try { store.poll(); } catch (err) { log.error(`poll failed: ${errorMessage(err)}`); }
  try { poller.poll(); } catch (err) { log.error(`moddata poll failed: ${errorMessage(err)}`); }
  // inbox files whose outcome is durable are done: persist terminal outcome then delete file
  try { orders.sweep(); } catch (err) { log.error(`inbox sweep failed: ${errorMessage(err)}`); }
}, config.pollMs).unref();
const accountsTimer = setInterval(() => accounts.refresh(), config.accountsRefreshMs).unref();

const server = createServer({ config, store, accounts, watermark: () => poller.state, orders, log });
server.listen(config.port, config.bind, () => {
  log.info(`listening on http://${config.bind}:${config.port}`);
});

let stopping = false;
function shutdown(): void {
  if (stopping) return;
  stopping = true;
  log.info("shutting down");
  clearInterval(pollTimer);
  clearInterval(accountsTimer);
  server.close(() => process.exit(0));
  try {
    store.saveCheckpoint();
    orders.saveIndex();
    setTimeout(() => process.exit(0), 2000).unref();
  } catch (err) {
    log.error(`shutdown failed: ${errorMessage(err)}`);
    process.exit(1);
  }
}
process.on("SIGINT", shutdown);
process.on("SIGTERM", shutdown);
