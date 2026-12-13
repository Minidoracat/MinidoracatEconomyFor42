import { test } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";
import { fileURLToPath } from "node:url";
import { Accounts } from "../src/accounts.ts";
import { encodeGlobalModData, type LuaTable } from "../src/bin.ts";
import {
  MOD_STORAGE_ID,
  SWITCH_MARKER,
  assertStorageReady,
  createStorageGuard,
  resolveConfig,
} from "../src/config.ts";
import { ModDataPoller } from "../src/durable.ts";
import { EventStore, type Logger } from "../src/events.ts";
import { INDEX_KEEP_MS, Orders, parseIndex, payloadHash } from "../src/orders.ts";
import { createServer, type AccountSource, type WatermarkState } from "../src/server.ts";
import type { AccountRecord } from "../src/accounts.ts";

const silent: Logger = { info() {}, warn() {}, error() {} };
const noWatermark = (): WatermarkState => ({ durable: null, mtime: null, parsedAt: null, error: null, sizeBytes: null });
const reportCli = fileURLToPath(new URL("../src/report-cli.ts", import.meta.url));
const daemonEntry = fileURLToPath(new URL("../src/index.ts", import.meta.url));
const ALICE_STEAM = "76561198000000001";
const alice: AccountRecord = { username: "alice", steamid: ALICE_STEAM, lastConnection: null, characters: [] };
const accountsStub: AccountSource = {
  refreshedAt: 0,
  stats: () => ({}),
  forSteam: (id) => (id === ALICE_STEAM ? [alice] : []),
  forUsername: (u) => (u === alice.username ? alice : null),
};
const E1 = "1000";
const E2 = "2000";
const E3 = "3000";
const goodOrder = {
  orderId: "ord-1",
  steamId64: ALICE_STEAM,
  username: "alice",
  currency: "cat",
  points: 200,
  amount: 100,
  rateSnapshot: 2,
  rateVersion: 1,
};

function tmpdir(prefix = "eco-rc4-"): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

function writeEvents(dir: string, name: string, lines: unknown[]): void {
  fs.mkdirSync(dir, { recursive: true });
  fs.appendFileSync(path.join(dir, name), lines.map((l) => JSON.stringify(l)).join("\n") + "\n");
}

function catConfig(epoch = E1, seq = 0, rateVersion = 1, pointsPerCoin = 2, realmId = "realm-a") {
  return {
    type: "exchange.config",
    realmId,
    epoch,
    seq,
    ts: 10,
    sources: true,
    currencies: [
      { id: "survivor", enabled: true, marketUnit: true, balanceMax: 10000000, exchange: null },
      {
        id: "cat",
        enabled: true,
        marketUnit: false,
        balanceMax: 10000000,
        exchange: {
          pointsPerCoin,
          perOrderMin: 10,
          perOrderMax: 5000,
          perAccountDaily: 5000,
          serverDaily: 50000,
          rateVersion,
        },
      },
    ],
  };
}

function linkDir(target: string, linkPath: string): void {
  fs.mkdirSync(path.dirname(linkPath), { recursive: true });
  fs.symlinkSync(target, linkPath, process.platform === "win32" ? "junction" : "dir");
}

function writeBin(
  file: string,
  meta: LuaTable,
  opts: { tombstones?: LuaTable; wallets?: LuaTable; worldVersion?: number; includeExchange?: boolean } = {},
): void {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const economy: LuaTable = { schemaVersion: 1, meta };
  if (opts.wallets !== undefined) economy.wallets = opts.wallets;
  if (opts.includeExchange !== false || opts.tombstones !== undefined) {
    economy.exchange = { tombstones: opts.tombstones ?? {}, count: Object.keys(opts.tombstones ?? {}).length, daily: {} };
  }
  const bytes = encodeGlobalModData(opts.worldVersion ?? 253, new Map([["MinidoracatEconomy", economy]]));
  fs.writeFileSync(file, bytes);
}

// ============================================================================
// 1. config.ts shared storage contract + guard enforcement across all modules
// ============================================================================

test("config: legacy defaults vs RC4 strict root and independent stateDir contract", () => {
  const root = tmpdir("eco-cfg-");
  try {
    const zomboid = path.join(root, "Zomboid");
    const legacyDir = path.join(zomboid, "Lua", "MinidoracatEconomy");
    const rc4Dir = path.join(zomboid, "mod_storage", MOD_STORAGE_ID, "MinidoracatEconomy");
    const extState = path.join(root, "companion-state");

    // Legacy default (unset ECONOMY_DIR and unset COMPANION_STATE_DIR)
    const legacy = resolveConfig({ ZOMBOID_DIR: zomboid });
    assert.equal(legacy.storageMode, "legacy");
    assert.equal(legacy.economyDir, legacyDir);
    assert.equal(legacy.otherEconomyDir, rc4Dir);
    assert.equal(legacy.stateDir, path.join(legacyDir, "companion-state"));
    assert.equal(legacy.stateDirDefaulted, true);

    // Legacy with explicit independent stateDir is allowed (pre-cutover state externalisation)
    const legacyExt = resolveConfig({ ZOMBOID_DIR: zomboid, ECONOMY_DIR: legacyDir, COMPANION_STATE_DIR: extState });
    assert.equal(legacyExt.storageMode, "legacy");
    assert.equal(legacyExt.stateDir, extState);

    // RC4 valid: explicit absolute ECONOMY_DIR + independent COMPANION_STATE_DIR
    const rc4 = resolveConfig({ ZOMBOID_DIR: zomboid, ECONOMY_DIR: rc4Dir, COMPANION_STATE_DIR: extState });
    assert.equal(rc4.storageMode, "rc4");
    assert.equal(rc4.economyDir, rc4Dir);
    assert.equal(rc4.otherEconomyDir, legacyDir);
    assert.equal(rc4.stateDir, extState);
    assert.equal(resolveConfig({ ZOMBOID_DIR: zomboid, HMAC_SECRET: " secret " }).hmacSecret, " secret ");

    // RC4 missing COMPANION_STATE_DIR refused
    assert.throws(() => resolveConfig({ ZOMBOID_DIR: zomboid, ECONOMY_DIR: rc4Dir }), /COMPANION_STATE_DIR is required/);

    // RC4 stateDir inside mod_storage, legacy root, Saves, db, or enclosing Zomboid refused
    for (const badState of [
      path.join(rc4Dir, "companion-state"),
      path.join(zomboid, "mod_storage", MOD_STORAGE_ID, "state"),
      path.join(zomboid, "mod_storage", "othermod", "state"),
      path.join(legacyDir, "companion-state"),
      path.join(zomboid, "Saves", "state"),
      path.join(zomboid, "db", "state"),
      zomboid,
      root,
    ]) {
      assert.throws(
        () => resolveConfig({ ZOMBOID_DIR: zomboid, ECONOMY_DIR: rc4Dir, COMPANION_STATE_DIR: badState }),
        `bad stateDir must fail: ${badState}`,
      );
    }

    // Unknown, relative, wrong-case, or traversal ECONOMY_DIR refused
    for (const badEconomy of [
      "mod_storage/minidoracateconomyfor42/MinidoracatEconomy",
      path.join(zomboid, "mod_storage", "MinidoracatEconomyFor42", "MinidoracatEconomy"),
      path.join(zomboid, "mod_storage", MOD_STORAGE_ID),
      path.join(root, "elsewhere", "MinidoracatEconomy"),
      `${zomboid}/Lua/MinidoracatEconomy/../../mod_storage/${MOD_STORAGE_ID}/MinidoracatEconomy`,
    ]) {
      assert.throws(
        () => resolveConfig({ ZOMBOID_DIR: zomboid, ECONOMY_DIR: badEconomy, COMPANION_STATE_DIR: extState }),
        `bad ECONOMY_DIR must fail: ${badEconomy}`,
      );
    }
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test("config: conflicting roots, .switch marker, and symlink/junction redirection are refused", () => {
  const root = tmpdir("eco-guard-");
  try {
    const zomboid = path.join(root, "Zomboid");
    const legacyDir = path.join(zomboid, "Lua", "MinidoracatEconomy");
    const rc4Dir = path.join(zomboid, "mod_storage", MOD_STORAGE_ID, "MinidoracatEconomy");
    const extState = path.join(root, "private-state");
    fs.mkdirSync(rc4Dir, { recursive: true });
    fs.mkdirSync(extState, { recursive: true });

    const rc4Cfg = resolveConfig({ ZOMBOID_DIR: zomboid, ECONOMY_DIR: rc4Dir, COMPANION_STATE_DIR: extState });
    assertStorageReady(rc4Cfg);

    // 1) .switch marker blocks startup / operations
    const sw = path.join(zomboid, SWITCH_MARKER);
    fs.writeFileSync(sw, "cutover\n");
    assert.throws(() => assertStorageReady(rc4Cfg), /MinidoracatEconomy\.switch/);
    fs.unlinkSync(sw);
    assertStorageReady(rc4Cfg);

    // 2) Opposite root existing blocks RC4 (even an empty directory)
    fs.mkdirSync(legacyDir, { recursive: true });
    assert.throws(() => assertStorageReady(rc4Cfg), /legacy economy root/);
    fs.rmSync(legacyDir, { recursive: true, force: true });
    assertStorageReady(rc4Cfg);

    // 3) Opposite root existing blocks legacy
    const legacyCfg = resolveConfig({ ZOMBOID_DIR: zomboid });
    assert.throws(() => assertStorageReady(legacyCfg), /RC4 economy root/);

    // 4) Symlink/junction from RC4 root pointing back to legacy (or elsewhere) is refused
    const decoy = path.join(root, "decoy-legacy");
    fs.mkdirSync(decoy, { recursive: true });
    fs.rmSync(rc4Dir, { recursive: true, force: true });
    linkDir(decoy, rc4Dir);
    assert.throws(() => assertStorageReady(rc4Cfg), /symbolic link|resolves to/);
    fs.rmSync(rc4Dir, { recursive: true, force: true });
    fs.mkdirSync(rc4Dir, { recursive: true });
    assertStorageReady(rc4Cfg);

    // 5) COMPANION_STATE_DIR symlinked back into RC4 storage root is refused
    const symState = path.join(root, "sym-state");
    linkDir(rc4Dir, symState);
    const symStateCfg = resolveConfig({ ZOMBOID_DIR: zomboid, ECONOMY_DIR: rc4Dir, COMPANION_STATE_DIR: symState });
    assert.throws(() => assertStorageReady(symStateCfg), /must be outside/);
    const otherMod = path.join(zomboid, "mod_storage", "anothermod");
    fs.mkdirSync(otherMod, { recursive: true });
    const alias = path.join(root, "other-alias");
    linkDir(otherMod, alias);
    assert.throws(() => assertStorageReady({ ...rc4Cfg, stateDir: alias }), /must be outside/);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test("storage guard: .switch and symlinked subdirs block writes in events, orders, accounts, durable, and report-cli", () => {
  const root = tmpdir("eco-subsystems-");
  try {
    const zomboid = path.join(root, "Zomboid");
    const rc4Dir = path.join(zomboid, "mod_storage", MOD_STORAGE_ID, "MinidoracatEconomy");
    const stateDir = path.join(root, "state");
    const modDataBin = path.join(zomboid, "Saves", "Multiplayer", "servertest", "global_mod_data.bin");
    const whitelistDb = path.join(zomboid, "db", "servertest.db");
    const playersDb = path.join(zomboid, "Saves", "Multiplayer", "servertest", "players.db");
    fs.mkdirSync(rc4Dir, { recursive: true });
    fs.mkdirSync(path.dirname(whitelistDb), { recursive: true });
    fs.mkdirSync(path.dirname(modDataBin), { recursive: true });

    const wl = new DatabaseSync(whitelistDb);
    wl.exec("CREATE TABLE whitelist (id INTEGER PRIMARY KEY, username TEXT, lastConnection TEXT, steamid TEXT)");
    wl.prepare("INSERT INTO whitelist VALUES (1, 'alice', '2026-12-13', ?)").run(alice.steamid);
    wl.close();

    const cfg = resolveConfig({ ZOMBOID_DIR: zomboid, ECONOMY_DIR: rc4Dir, COMPANION_STATE_DIR: stateDir });
    const guard = createStorageGuard(cfg);
    const store = new EventStore({ economyDir: cfg.economyDir, stateDir: cfg.stateDir, storageGuard: guard, log: silent });
    const orders = new Orders({
      inboxDir: path.join(cfg.economyDir, "inbox"),
      stateDir: cfg.stateDir,
      economyDir: cfg.economyDir,
      storageGuard: guard,
      store,
      accounts: accountsStub,
      log: silent,
    });
    const accounts = new Accounts({
      whitelistDb,
      playersDb,
      stateDir: cfg.stateDir,
      identityFile: path.join(cfg.economyDir, "identity", "whitelist.json"),
      serverName: "servertest",
      economyDir: cfg.economyDir,
      storageGuard: guard,
      log: silent,
    });
    const poller = new ModDataPoller({
      modDataBin,
      modDataTag: "MinidoracatEconomy",
      economyDir: cfg.economyDir,
      storageGuard: guard,
      expectedRealmId: () => store.authoritativeRealmId,
      onSettled: (snap) => {
        store.setDurable(snap.watermark, { history: snap.history });
        orders.setBinSnapshot(snap);
      },
      log: silent,
    });

    writeEvents(rc4Dir, "events-20250101.json", [
      { type: "file.header", schemaVersion: 1, realmId: "realm-a", epoch: E1, ts: Date.parse("2025-01-01T01:00:00Z") },
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, ts: Date.parse("2025-01-01T01:00:01Z") },
      catConfig(E1, 0),
    ]);
    fs.writeFileSync(path.join(rc4Dir, "epochs.json"), JSON.stringify({ epoch: E1, loadedSeq: 0, n: 1 }) + "\n");
    writeBin(modDataBin, { realmId: "realm-a", epoch: E1, seq: 5, loadedSeq: 0, history: {} }, {
      wallets: { alice: { survivor: { available: 0, reserved: 0 } } },
    });

    assert.equal(store.poll(), 3);
    assert.equal(orders.create(goodOrder).status, 202);
    // First observation of bin (not settled yet)
    assert.equal(poller.poll(), false);
    assert.equal(poller.state.durable, null);
    // First read of whitelist (waiting_stable)
    accounts.refresh();
    assert.equal(accounts.identity.status, "waiting_stable");

    // Place .switch marker: ALL five subsystems must refuse to write/advance!
    fs.writeFileSync(cfg.switchFile, "switching\n");

    // events
    writeEvents(rc4Dir, "events-20250101.json", [
      { type: "exchange.deposited", realmId: "realm-a", epoch: E1, seq: 5, ts: Date.parse("2025-01-01T02:00:00Z"), orderId: "ord-1", username: "alice", currency: "cat", amount: 100, points: 200, txId: `${E1}:5` },
    ]);
    const cpBefore = fs.readFileSync(store.checkpointPath, "utf8");
    assert.throws(() => store.poll(), /MinidoracatEconomy\.switch/);
    assert.equal(fs.readFileSync(store.checkpointPath, "utf8"), cpBefore);

    // orders create + sweep
    const ord2 = orders.create({ ...goodOrder, orderId: "ord-2" });
    assert.equal(ord2.status, 503);
    assert.equal(ord2.body.error, "inbox_unavailable");
    assert.equal(fs.existsSync(path.join(rc4Dir, "inbox", "ord-2.json")), false);
    assert.throws(() => orders.sweep(), /MinidoracatEconomy\.switch/);
    assert.equal(fs.existsSync(path.join(rc4Dir, "inbox", "ord-1.json")), true);

    // accounts
    accounts.refresh();
    assert.equal(accounts.identity.status, "write_failed");
    assert.equal(fs.existsSync(path.join(rc4Dir, "identity", "whitelist.json")), false);

    // durable.json (poll itself is guarded at entry: refuses to advance durable or write durable.json)
    assert.throws(() => poller.poll(), /MinidoracatEconomy\.switch/);
    assert.equal(poller.state.durable, null, "must not advance durable while .switch exists");
    assert.equal(store.durable, null, "must not push durable to store while .switch exists");
    assert.equal(fs.existsSync(path.join(rc4Dir, "durable.json")), false);
    assert.match(poller.state.publishError ?? "", /MinidoracatEconomy\.switch/);

    // report-cli
    const outDir = path.join(root, "reports-rc4");
    const runReport = (extra: NodeJS.ProcessEnv = {}) => spawnSync(
      process.execPath,
      [reportCli, "--date", "2025-01-01"],
      {
        cwd: root,
        env: {
          ...process.env,
          ZOMBOID_DIR: zomboid,
          SERVER_NAME: "servertest",
          ECONOMY_DIR: rc4Dir,
          COMPANION_STATE_DIR: stateDir,
          REPORT_TIME_ZONE: "UTC",
          REPORT_OUTPUT_DIR: outDir,
          POLL_MS: "1",
          ...extra,
        },
        encoding: "utf8",
        timeout: 20000,
      },
    );
    const blockedReport = runReport();
    assert.equal(blockedReport.status, 1, "report-cli must refuse while .switch exists");
    assert.equal(fs.existsSync(outDir), false, "must not create report output dir while blocked");

    // Remove .switch -> durable re-observes cleanly (2 polls) and publishes durable.json, accounts exports on second clean read, report succeeds
    fs.unlinkSync(cfg.switchFile);
    assert.equal(poller.poll(), false, "first clean poll after .switch removal stages observation");
    assert.equal(poller.poll(), true, "second clean poll settles and publishes durable.json");
    assert.equal(fs.existsSync(path.join(rc4Dir, "durable.json")), true);
    assert.equal(poller.state.publishError, null);

    // Symlinked identity subdir pointing outside economyDir must block identity export
    const outside = path.join(root, "outside");
    fs.mkdirSync(outside, { recursive: true });
    linkDir(outside, path.join(rc4Dir, "identity"));
    accounts.refresh();
    accounts.refresh();
    assert.equal(accounts.identity.status, "write_failed");
    assert.equal(fs.existsSync(path.join(outside, "whitelist.json")), false);
    fs.rmSync(path.join(rc4Dir, "identity"), { recursive: true, force: true });

    // Symlinked inbox subdir pointing outside economyDir must block order writes
    const outsideInbox = path.join(root, "outside-inbox");
    fs.mkdirSync(outsideInbox, { recursive: true });
    fs.rmSync(path.join(rc4Dir, "inbox"), { recursive: true, force: true });
    linkDir(outsideInbox, path.join(rc4Dir, "inbox"));
    const redirectedOrder = orders.create({ ...goodOrder, orderId: "ord-symlink" });
    assert.equal(redirectedOrder.status, 503);
    assert.equal(redirectedOrder.body.error, "inbox_unavailable");
    assert.equal(fs.existsSync(path.join(outsideInbox, "ord-symlink.json")), false);
    assert.throws(() => orders.sweep(), /symbolic link|resolves to/);
    fs.rmSync(path.join(rc4Dir, "inbox"), { recursive: true, force: true });

    // report-cli succeeds after cutover is clean, and refuses reusing an old legacy outputDir
    const okReport = runReport();
    assert.equal(okReport.status, 0, okReport.stderr + okReport.stdout);

    // Simulate an old legacy report in another outputDir -> RC4 must refuse overwriting it
    const legacyReports = path.join(root, "reports-legacy");
    fs.mkdirSync(legacyReports, { recursive: true });
    const oldJson = JSON.parse(fs.readFileSync(path.join(outDir, "2025-01-01.json"), "utf8")) as Record<string, unknown>;
    oldJson.sourceDirectory = path.join(zomboid, "Lua", "MinidoracatEconomy");
    fs.writeFileSync(path.join(legacyReports, "2025-01-01.md"), fs.readFileSync(path.join(outDir, "2025-01-01.md")));
    fs.writeFileSync(path.join(legacyReports, "2025-01-01.json"), JSON.stringify(oldJson));
    const reused = runReport({ REPORT_OUTPUT_DIR: legacyReports });
    assert.equal(reused.status, 1, "RC4 report must refuse legacy output dir");
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

// ============================================================================
// 2. EventStore crash rebuild (including legacy checkpoint), no cursor replay,
//    truncation, same-length replacement, realm/epoch/rollback durability
// ============================================================================

test("events: crash after checkpoint before sweep rebuilds exchange projections without replaying public cursor (legacy & new checkpoints)", () => {
  const dir = tmpdir("eco-rebuild-");
  try {
    const stateDir = path.join(dir, "state");
    const inbox = path.join(dir, "inbox");
    writeEvents(dir, "events-20261212.json", [
      { type: "file.header", schemaVersion: 1, realmId: "realm-a", epoch: E1, ts: 1 },
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, ts: 2 },
      catConfig(E1, 0),
      { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 1, txId: `${E1}:1`, ts: 3 },
      { type: "exchange.deposited", realmId: "realm-a", epoch: E1, seq: 2, ts: 4, orderId: "ord-1", username: "alice", currency: "cat", amount: 100, points: 200, txId: `${E1}:2` },
    ]);
    writeEvents(dir, "events-20261213.json", [
      { type: "file.header", schemaVersion: 1, realmId: "realm-a", epoch: E1, ts: 5 },
      { type: "exchange.failed", realmId: "realm-a", epoch: E1, seq: 3, ts: 6, orderId: "ord-2", reason: "daily_cap" },
    ]);

    const store1 = new EventStore({ economyDir: dir, stateDir, log: silent });
    const orders1 = new Orders({ inboxDir: inbox, stateDir, store: store1, accounts: accountsStub, log: silent });
    assert.equal(store1.poll(), 7);
    assert.equal(store1.nextIndex, 5);
    assert.equal(orders1.create({ ...goodOrder, orderId: "ord-3" }).status, 202);
    // Simulate inbox files still on disk for ord-1 & ord-2 (crash happened after checkpoint, before sweep!)
    const ord1Req = { ...goodOrder, orderId: "ord-1" };
    const ord2Req = { ...goodOrder, orderId: "ord-2" };
    fs.writeFileSync(path.join(inbox, "ord-1.json"), JSON.stringify({ ...ord1Req, payloadHash: payloadHash(ord1Req), createdAt: 1 }) + "\n");
    fs.writeFileSync(path.join(inbox, "ord-2.json"), JSON.stringify({ ...ord2Req, payloadHash: payloadHash(ord2Req), createdAt: 2 }) + "\n");

    // Strip prefixSha256 from checkpoint.json to simulate upgrading from a legacy checkpoint
    const cpPath = path.join(stateDir, "checkpoint.json");
    const legacyCp = JSON.parse(fs.readFileSync(cpPath, "utf8")) as Record<string, unknown>;
    delete legacyCp.prefixSha256;
    fs.writeFileSync(cpPath, JSON.stringify(legacyCp));

    // Restart companion
    const store2 = new EventStore({ economyDir: dir, stateDir, log: silent });
    store2.loadCheckpoint();
    assert.equal(store2.events.length, 0, "projection rebuild must not replay public ledger events");
    assert.equal(store2.nextIndex, 5, "public arrival index must stay unchanged");
    assert.equal(store2.poll(), 0, "no new bytes -> 0 ingested");
    assert.equal(store2.events.length, 0);

    // Upgraded checkpoint now persists prefixSha256
    const upgradedCp = JSON.parse(fs.readFileSync(cpPath, "utf8")) as Record<string, unknown>;
    assert.match(String(upgradedCp.prefixSha256 ?? ""), /^[0-9a-f]{64}$/);

    const orders2 = new Orders({ inboxDir: inbox, stateDir, store: store2, accounts: accountsStub, log: silent });
    orders2.loadIndex();
    assert.ok(orders2.currencies() !== null, "exchange.config projection rebuilt across day files");
    assert.equal(orders2.status("ord-1").status, "deposited");
    assert.equal(orders2.status("ord-1").durable, false);
    assert.equal(orders2.status("ord-2").status, "failed");

    // Event-only watermark without a settled .bin snapshot MUST NOT sweep lingering inbox files
    store2.setDurable({ realmId: "realm-a", epoch: E1, seq: 3 });
    assert.equal(orders2.status("ord-1").durable, false);
    assert.equal(orders2.status("ord-2").durable, false);
    assert.equal(orders2.sweep(), 0, "unobserved bin must not settle inbox files");
    assert.equal(fs.existsSync(path.join(inbox, "ord-1.json")), true);
    assert.equal(fs.existsSync(path.join(inbox, "ord-2.json")), true);

    // Realistic settled .bin carrying both ECExchange tombstones -> first poll stages, second settles
    const modDataBin = path.join(dir, "save", "global_mod_data.bin");
    writeBin(modDataBin, { realmId: "realm-a", epoch: E1, seq: 3, loadedSeq: 0, history: {}, archive: {} }, {
      tombstones: {
        "ord-1": { status: "deposited", epoch: E1, seq: 2, ts: 4, txId: `${E1}:2`, username: "alice", currency: "cat", amount: 100 },
        "ord-2": { status: "failed", epoch: E1, seq: 3, ts: 6, reason: "daily_cap" },
      },
    });
    const poller = new ModDataPoller({
      modDataBin,
      modDataTag: "MinidoracatEconomy",
      economyDir: dir,
      expectedRealmId: () => store2.authoritativeRealmId,
      onSettled: (snap) => {
        store2.setDurable(snap.watermark, { history: snap.history });
        orders2.setBinSnapshot(snap);
      },
      log: silent,
    });
    assert.equal(poller.poll(), false, "first observation must not settle");
    assert.equal(orders2.sweep(), 0);
    assert.equal(poller.poll(), true, "second observation settles");
    assert.equal(orders2.sweep(), 2);
    assert.equal(fs.existsSync(path.join(inbox, "ord-1.json")), false);
    assert.equal(fs.existsSync(path.join(inbox, "ord-2.json")), false);

    // Next real event continues seamlessly at idx:5 without replaying 0..4
    writeEvents(dir, "events-20261213.json", [
      { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 4, txId: `${E1}:4`, ts: 7 },
    ]);
    assert.equal(store2.poll(), 1);
    assert.equal(store2.events.length, 1);
    assert.equal(store2.events[0]?._idx, 5);
    assert.equal(store2.nextIndex, 6);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("events: detects content truncation and same-length replacement both live and across restart", () => {
  const dir = tmpdir("eco-replace-");
  try {
    const stateDir = path.join(dir, "state");
    const dayFile = path.join(dir, "events-20261213.json");
    const header = JSON.stringify({ type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, ts: 1 });
    const lineA = JSON.stringify({ type: "exchange.failed", realmId: "realm-a", epoch: E1, seq: 1, ts: 2, orderId: "ord-AAAA", reason: "cap1" });
    const lineB = JSON.stringify({ type: "exchange.failed", realmId: "realm-a", epoch: E1, seq: 1, ts: 2, orderId: "ord-BBBB", reason: "cap2" });
    assert.equal(Buffer.byteLength(lineA), Buffer.byteLength(lineB), "test precondition: identical byte length");

    fs.writeFileSync(dayFile, `${header}\n${lineA}\n`);
    const store = new EventStore({ economyDir: dir, stateDir, log: silent });
    assert.equal(store.poll(), 2);
    assert.ok(store.orderOutcome("ord-AAAA") !== null);
    assert.equal(store.orderOutcome("ord-BBBB"), null);
    const idxAfterFirst = store.nextIndex;

    // 1) Live same-length replacement
    fs.writeFileSync(dayFile, `${header}\n${lineB}\n`);
    assert.equal(store.poll(), 2, "same-length replacement must be detected and re-read");
    assert.equal(store.fileReplacements, 1);
    assert.equal(store.orderOutcome("ord-AAAA"), null, "stale projection from replaced file must vanish");
    assert.ok(store.orderOutcome("ord-BBBB") !== null);
    assert.equal(store.nextIndex, idxAfterFirst + 2, "public cursor never rewinds");

    // 2) Live truncation to 0 bytes (empty file)
    fs.writeFileSync(dayFile, "");
    assert.equal(store.poll(), 0);
    assert.equal(store.fileReplacements, 2);
    assert.equal(store.offset, 0);
    assert.equal(store.orderOutcome("ord-BBBB"), null);

    // Re-populate with lineA, persist checkpoint, then perform same-length replacement while stopped
    fs.writeFileSync(dayFile, `${header}\n${lineA}\n`);
    assert.equal(store.poll(), 2);
    const cpBeforeRestart = store.nextIndex;
    fs.writeFileSync(dayFile, `${header}\n${lineB}\n`);

    const store2 = new EventStore({ economyDir: dir, stateDir, log: silent });
    store2.loadCheckpoint();
    assert.equal(store2.fileReplacements, 1, "restart must detect offline same-length replacement via prefixSha256");
    assert.equal(store2.offset, 0);
    assert.equal(store2.nextIndex, cpBeforeRestart);
    assert.equal(store2.poll(), 2);
    assert.equal(store2.orderOutcome("ord-AAAA"), null);
    assert.ok(store2.orderOutcome("ord-BBBB") !== null);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("events: strict durability enforces realm, explicit epoch cutoff, and multi-crash rollback", () => {
  const dir = tmpdir("eco-dur-");
  try {
    const stateDir = path.join(dir, "state");
    writeEvents(dir, "events-20261213.json", [
      // Orphan/unknown epoch E0 before any startup evidence
      { type: "tx.committed", realmId: "realm-a", epoch: "500", seq: 1, txId: "500:1", ts: 1 },
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, ts: 2 },
      catConfig(E1, 0, 1, 2, "realm-a"),
      { type: "exchange.deposited", realmId: "realm-a", epoch: E1, seq: 1, ts: 3, orderId: "ord-1" },
      // Foreign realm events must not pollute projections or become durable
      { type: "server.started", realmId: "realm-foreign", epoch: "9999", seq: 0, loadedSeq: 0, ts: 4 },
      catConfig("9999", 0, 99, 999, "realm-foreign"),
      { type: "exchange.deposited", realmId: "realm-foreign", epoch: "9999", seq: 1, ts: 5, orderId: "ord-foreign" },
      // Crash 1: E2 loads seq 0 -> E1:1 rolled back
      { type: "server.started", realmId: "realm-a", epoch: E2, seq: 0, loadedSeq: 0, ts: 6 },
      { type: "exchange.deposited", realmId: "realm-a", epoch: E2, seq: 1, ts: 7, orderId: "ord-1" },
      // Crash 2: E3 loads seq 0 -> E2:1 also rolled back
      { type: "server.started", realmId: "realm-a", epoch: E3, seq: 0, loadedSeq: 0, ts: 8 },
      { type: "exchange.deposited", realmId: "realm-a", epoch: E3, seq: 1, ts: 9, orderId: "ord-1" },
    ]);

    const store = new EventStore({ economyDir: dir, stateDir, log: silent });
    store.poll();
    assert.equal(store.realmId, "realm-a");
    assert.equal(store.currentEpoch, E3);
    // Foreign exchange.config was ignored
    assert.equal(
      (store.latestExchangeConfig()?.currencies[1] as { exchange?: { rateVersion?: number } })?.exchange?.rateVersion,
      1,
    );
    assert.equal(store.orderOutcome("ord-foreign"), null);

    // Unknown epoch 500 is NOT durable merely because 500 !== currentEpoch
    const orphan = store.events.find((e) => e.txId === "500:1");
    assert.ok(orphan !== undefined);
    assert.equal(store.isDurable(orphan), false);

    // Foreign event is never durable
    const foreign = store.events.find((e) => e.orderId === "ord-foreign");
    assert.ok(foreign !== undefined);
    assert.equal(store.isDurable(foreign), false);

    // Both E1:1 and E2:1 were rolled back across consecutive unsaved crashes
    const depEvents = store.events.filter((e) => e.orderId === "ord-1");
    assert.equal(depEvents.length, 3);
    assert.equal(depEvents[0]?.rolledBack, true);
    assert.equal(depEvents[1]?.rolledBack, true);
    assert.equal(depEvents[2]?.rolledBack, false);
    assert.equal(store.isDurable(depEvents[2]!), false, "no settled bin watermark yet");

    // A settled bin, not an unconfirmed event, locks the authoritative realm.
    assert.equal(store.authoritativeRealmId, null);
    store.setDurable({ realmId: "realm-a", epoch: E3, seq: 1 }, { history: [{ epoch: "500", loadedSeq: 1 }] });
    store.setDurable({ realmId: "realm-foreign", epoch: E3, seq: 2 });
    assert.deepEqual(store.durable, { realmId: "realm-a", epoch: E3, seq: 1 });
    assert.equal(store.isDurable(depEvents[2]!), true);
    assert.equal(store.isDurable(orphan), true);
    assert.equal(store.isDurable(depEvents[0]!), false);
    assert.equal(store.isDurable(depEvents[1]!), false);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// ============================================================================
// 3. ModDataPoller settle gate + md.exchange.tombstones durable verification & cold recovery
// ============================================================================

test("durable: unsettled bin or active global_mod_data.tmp never reports durable; tombstones verify & cold-recover", () => {
  const dir = tmpdir("eco-bin-");
  try {
    const stateDir = path.join(dir, "state");
    const inbox = path.join(dir, "inbox");
    const modDataBin = path.join(dir, "save", "global_mod_data.bin");
    const modDataTmp = path.join(dir, "save", "global_mod_data.tmp");
    const store = new EventStore({ economyDir: dir, stateDir, log: silent });
    const orders = new Orders({ inboxDir: inbox, stateDir, store, accounts: accountsStub, log: silent });
    const poller = new ModDataPoller({
      modDataBin,
      modDataTag: "MinidoracatEconomy",
      economyDir: dir,
      expectedRealmId: () => store.authoritativeRealmId,
      onSettled: (snap) => {
        store.setDurable(snap.watermark, { history: snap.history });
        orders.setBinSnapshot(snap);
      },
      log: silent,
    });

    writeEvents(dir, "events-20261213.json", [
      { type: "file.header", schemaVersion: 1, realmId: "realm-a", epoch: E1, ts: 1 },
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, ts: 2 },
      catConfig(E1, 0),
    ]);
    store.poll();
    assert.equal(orders.create({ ...goodOrder, orderId: "ord-fail-same-seq" }).status, 202);
    assert.equal(orders.create({ ...goodOrder, orderId: "ord-cold" }).status, 202);

    // Case A: legacy failed order sharing seq=5 with an earlier save that does NOT contain its tombstone
    writeEvents(dir, "events-20261213.json", [
      { type: "exchange.failed", realmId: "realm-a", epoch: E1, seq: 5, ts: 3, orderId: "ord-fail-same-seq", reason: "daily_cap" },
    ]);
    store.poll();

    writeBin(modDataBin, { realmId: "realm-a", epoch: E1, seq: 5, loadedSeq: 0, history: {} }, {
      tombstones: {
        // Cold-recovery order is already in the save even though NO event line was ever emitted for it
        "ord-cold": { status: "deposited", epoch: E1, seq: 4, ts: 100, txId: `${E1}:4`, username: "alice", currency: "cat", amount: 100 },
      },
    });

    // 1) Startup / first poll MUST NOT report durable before settle
    assert.equal(poller.poll(), false);
    assert.equal(poller.state.durable, null);
    assert.equal(store.durable, null);
    assert.equal(orders.status("ord-cold").durable, false);
    assert.equal(fs.existsSync(path.join(dir, "durable.json")), false);

    // 2) Active global_mod_data.tmp resets settle wait
    fs.writeFileSync(modDataTmp, "writing");
    assert.equal(poller.poll(), false);
    assert.equal(poller.state.durable, null);
    fs.unlinkSync(modDataTmp);

    // 3) Two clean polls without .tmp settle the snapshot
    assert.equal(poller.poll(), false, "first clean poll after .tmp removal stages observation");
    assert.equal(poller.state.durable, null);
    assert.equal(poller.poll(), true, "second identical clean poll confirms settled");
    assert.deepEqual(poller.state.durable, { realmId: "realm-a", epoch: E1, seq: 5 });
    assert.equal(fs.existsSync(path.join(dir, "durable.json")), true);

    // 4) Cold recovery via bin tombstones (no event history needed!)
    const coldView = orders.status("ord-cold");
    assert.equal(coldView.status, "deposited");
    assert.equal(coldView.durable, true);
    assert.equal(coldView.event?.txId, `${E1}:4`);

    // 5) Shared-seq failed order WITHOUT tombstone in settled bin is REFUTED (not durable, inbox kept!)
    const staleFail = orders.status("ord-fail-same-seq");
    assert.equal(staleFail.status, "failed");
    assert.equal(staleFail.durable, false, "absent tombstone in settled bin refutes same-seq failure durability");
    assert.equal(orders.sweep(), 1, "only ord-cold swept; ord-fail-same-seq kept in inbox");
    assert.equal(fs.existsSync(path.join(inbox, "ord-cold.json")), false);
    assert.equal(fs.existsSync(path.join(inbox, "ord-fail-same-seq.json")), true);

    // 6) Next save writes ord-fail-same-seq tombstone -> after settle, it becomes durable and sweeps
    writeBin(modDataBin, { realmId: "realm-a", epoch: E1, seq: 6, loadedSeq: 0, history: {} }, {
      tombstones: {
        "ord-fail-same-seq": { status: "failed", epoch: E1, seq: 6, ts: 200, reason: "daily_cap" },
      },
    });
    assert.equal(poller.poll(), false, "new bin not settled yet");
    assert.equal(orders.status("ord-fail-same-seq").durable, false);
    assert.equal(poller.poll(), true, "new bin settled");
    assert.equal(orders.status("ord-fail-same-seq").durable, true);
    assert.equal(orders.sweep(), 1);
    assert.equal(fs.existsSync(path.join(inbox, "ord-fail-same-seq.json")), false);

    // 7) Watermark regression within same epoch is ignored
    writeBin(modDataBin, { realmId: "realm-a", epoch: E1, seq: 2, loadedSeq: 0, history: {} });
    poller.poll();
    poller.poll();
    assert.equal(poller.snapshot()?.watermark.seq, 6, "watermark must never go backwards");
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// ============================================================================
// 4. Orders: corrupt index, unsettled non-expiry, reserved names,
//    rename/index crash recovery, atomic persist-before-unlink & partial failure
// ============================================================================

test("orders: corrupt orders.json fails closed without treating as empty or overwriting", () => {
  const dir = tmpdir("eco-corrupt-");
  try {
    const stateDir = path.join(dir, "state");
    const inbox = path.join(dir, "inbox");
    fs.mkdirSync(stateDir, { recursive: true });
    const indexPath = path.join(stateDir, "orders.json");

    // Unit checks on parseIndex
    assert.throws(() => parseIndex([]));
    assert.throws(() => parseIndex(null));
    assert.throws(() => parseIndex({ "ord-1": { hash: "not-hex", at: 1 } }));
    assert.throws(() => parseIndex({ "ord-1": { hash: "", at: -1 } }));
    assert.throws(() => parseIndex({ "ord-1": { hash: "", at: 1, outcome: "bogus" } }));

    // Corrupt JSON on disk
    const broken = "{broken json";
    fs.writeFileSync(indexPath, broken);
    const store = new EventStore({ economyDir: dir, stateDir, log: silent });
    writeEvents(dir, "events-20261213.json", [
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, ts: 1 },
      catConfig(E1, 0),
      { type: "exchange.deposited", realmId: "realm-a", epoch: E1, seq: 1, ts: 2, orderId: "ord-1" },
    ]);
    store.poll();
    store.setDurable({ realmId: "realm-a", epoch: E1, seq: 1 });
    fs.mkdirSync(inbox, { recursive: true });
    fs.writeFileSync(path.join(inbox, "ord-1.json"), JSON.stringify(goodOrder) + "\n");

    const orders = new Orders({ inboxDir: inbox, stateDir, store, accounts: accountsStub, log: silent });
    assert.throws(() => orders.loadIndex(), /orders index corrupt/);
    assert.equal(fs.readFileSync(indexPath, "utf8"), broken, "corrupt file preserved untouched");
    assert.equal(orders.create(goodOrder).status, 503);
    assert.equal(orders.create(goodOrder).body.error, "index_unavailable");
    assert.equal(orders.sweep(), 0, "must not unlink inbox while index is corrupt");
    assert.equal(fs.existsSync(path.join(inbox, "ord-1.json")), true);
    assert.throws(() => orders.saveIndex(), /refusing to save orders index while corrupt/);
    assert.equal(fs.readFileSync(indexPath, "utf8"), broken);

    // Invalid UTF-8 bytes in orders.json
    const badUtf8 = Buffer.from([0x7b, 0xff, 0x7d]);
    fs.writeFileSync(indexPath, badUtf8);
    const orders2 = new Orders({ inboxDir: inbox, stateDir, store, accounts: accountsStub, log: silent });
    assert.throws(() => orders2.loadIndex(), /orders index corrupt/);
    assert.deepEqual(fs.readFileSync(indexPath), badUtf8);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("orders: unsettled and in-inbox entries never expire past INDEX_KEEP_MS", () => {
  const dir = tmpdir("eco-expiry-");
  try {
    const stateDir = path.join(dir, "state");
    const inbox = path.join(dir, "inbox");
    let now = 1_700_000_000_000;
    const store = new EventStore({ economyDir: dir, stateDir, log: silent });
    writeEvents(dir, "events-20261213.json", [
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, ts: 1 },
      catConfig(E1, 0),
    ]);
    store.poll();
    const orders = new Orders({ inboxDir: inbox, stateDir, store, accounts: accountsStub, log: silent, now: () => now });
    assert.equal(orders.create({ ...goodOrder, orderId: "ord-pending" }).status, 202);
    assert.equal(orders.create({ ...goodOrder, orderId: "ord-settled-gone" }).status, 202);
    assert.equal(orders.create({ ...goodOrder, orderId: "ord-settled-stuck" }).status, 202);

    // Settle ord-settled-gone and ord-settled-stuck through a real settled .bin snapshot
    writeEvents(dir, "events-20261213.json", [
      { type: "exchange.deposited", realmId: "realm-a", epoch: E1, seq: 1, ts: 2, orderId: "ord-settled-gone", username: "alice", currency: "cat", amount: 100, txId: `${E1}:1` },
      { type: "exchange.deposited", realmId: "realm-a", epoch: E1, seq: 2, ts: 3, orderId: "ord-settled-stuck", username: "alice", currency: "cat", amount: 100, txId: `${E1}:2` },
    ]);
    store.poll();
    store.setDurable({ realmId: "realm-a", epoch: E1, seq: 2 });
    assert.equal(orders.sweep(), 0, "event-only durability without settled .bin must not sweep");

    const modDataBin = path.join(dir, "save", "global_mod_data.bin");
    writeBin(modDataBin, { realmId: "realm-a", epoch: E1, seq: 2, loadedSeq: 0, history: {}, archive: {} }, {
      tombstones: {
        "ord-settled-gone": { status: "deposited", epoch: E1, seq: 1, ts: 2, txId: `${E1}:1`, username: "alice", currency: "cat", amount: 100 },
        "ord-settled-stuck": { status: "deposited", epoch: E1, seq: 2, ts: 3, txId: `${E1}:2`, username: "alice", currency: "cat", amount: 100 },
      },
    });
    const poller = new ModDataPoller({
      modDataBin,
      modDataTag: "MinidoracatEconomy",
      economyDir: dir,
      expectedRealmId: () => store.authoritativeRealmId,
      onSettled: (snap) => {
        store.setDurable(snap.watermark, { history: snap.history });
        orders.setBinSnapshot(snap);
      },
      log: silent,
    });
    assert.equal(poller.poll(), false, "first observation must not settle");
    assert.equal(orders.sweep(), 0);
    assert.equal(poller.poll(), true, "second observation settles");
    assert.equal(orders.sweep(), 2);
    // Simulate a lingering inbox file for ord-settled-stuck (e.g. previous unlink failed)
    const stuckReq = { ...goodOrder, orderId: "ord-settled-stuck" };
    fs.writeFileSync(path.join(inbox, "ord-settled-stuck.json"), JSON.stringify({ ...stuckReq, payloadHash: payloadHash(stuckReq), createdAt: now }) + "\n");

    // Advance past INDEX_KEEP_MS and trigger a saveIndex via a new order
    now += INDEX_KEEP_MS + 60_000;
    assert.equal(orders.create({ ...goodOrder, orderId: "ord-new" }).status, 202);

    const saved = JSON.parse(fs.readFileSync(path.join(stateDir, "orders.json"), "utf8")) as Record<string, unknown>;
    assert.ok("ord-pending" in saved, "unsettled order must never expire");
    assert.ok("ord-settled-stuck" in saved, "order with lingering inbox file must never expire");
    assert.equal("ord-settled-gone" in saved, false, "settled order with removed inbox expires past INDEX_KEEP_MS");
    assert.ok("ord-new" in saved);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("orders & http: reserved Windows/ModStorage device names are rejected without touching disk", async () => {
  const dir = tmpdir("eco-reserved-");
  try {
    const stateDir = path.join(dir, "state");
    const inbox = path.join(dir, "inbox");
    const store = new EventStore({ economyDir: dir, stateDir, log: silent });
    writeEvents(dir, "events-20261213.json", [
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, ts: 1 },
      catConfig(E1, 0),
    ]);
    store.poll();
    const orders = new Orders({ inboxDir: inbox, stateDir, store, accounts: accountsStub, log: silent });

    for (const bad of ["CON", "con", "PRN", "Aux", "nul", "COM1", "com9", "LPT1", "lpt9"]) {
      const r = orders.create({ ...goodOrder, orderId: bad });
      assert.equal(r.status, 400, `reserved ${bad} must be rejected`);
      assert.equal(r.body.error, "invalid_orderId");
      assert.equal(orders.status(bad).status, "unknown");
    }
    assert.equal(fs.existsSync(inbox), false, "no inbox created for reserved names");

    // Non-reserved names remain allowed
    assert.equal(orders.create({ ...goodOrder, orderId: "con-1" }).status, 202);
    assert.equal(orders.create({ ...goodOrder, orderId: "COM10" }).status, 202);

    // HTTP GET /orders/CON returns 400 invalid_orderId
    const server = createServer({ config: { hmacSecret: "", bind: "127.0.0.1" }, store, accounts: accountsStub, watermark: noWatermark, orders, log: silent });
    await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
    const addr = server.address();
    assert.ok(addr !== null && typeof addr === "object");
    try {
      for (const bad of ["CON", "nul", "Com1", "lpt9"]) {
        const res = await fetch(`http://127.0.0.1:${addr.port}/orders/${bad}`);
        assert.equal(res.status, 400);
        const body = (await res.json()) as Record<string, unknown>;
        assert.equal(body.error, "invalid_orderId");
      }
    } finally {
      server.close();
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("orders: crash between inbox creation and index save prevents overwrite and self-heals resends", (t) => {
  const dir = tmpdir("eco-crash-create-");
  try {
    const stateDir = path.join(dir, "state");
    const inbox = path.join(dir, "inbox");
    const store = new EventStore({ economyDir: dir, stateDir, log: silent });
    writeEvents(dir, "events-20261213.json", [
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, ts: 1 },
      catConfig(E1, 0),
    ]);
    store.poll();

    // Case 1: saveIndex fails right after inbox file lands (live partial failure)
    const orders = new Orders({ inboxDir: inbox, stateDir, store, accounts: accountsStub, log: silent });
    const unsupported = t.mock.method(fs, "linkSync", () => {
      throw Object.assign(new Error("no atomic publish"), { code: "ENOTSUP" });
    });
    const unavailable = orders.create(goodOrder);
    assert.equal(unavailable.status, 503);
    assert.equal(unavailable.body.error, "inbox_unavailable");
    assert.deepEqual(fs.readdirSync(inbox), []);
    unsupported.mock.restore();

    let failIndexRename = true;
    const origRename = fs.renameSync;
    t.mock.method(fs, "renameSync", (from: fs.PathLike, to: fs.PathLike) => {
      if (failIndexRename && path.basename(String(to)) === "orders.json") {
        throw new Error("injected orders.json save failure");
      }
      return origRename(from, to);
    });

    const first = orders.create(goodOrder);
    assert.equal(first.status, 503);
    assert.equal(first.body.error, "index_unavailable");
    const inboxFile = path.join(inbox, "ord-1.json");
    assert.equal(fs.existsSync(inboxFile), true, "live inbox file must never be deleted on index failure");
    const originalContent = fs.readFileSync(inboxFile, "utf8");

    // Different payload while index still failing -> 409 conflict, inbox untouched
    const conflict = orders.create({ ...goodOrder, amount: 50, points: 100 });
    assert.equal(conflict.status, 409);
    assert.equal(conflict.body.error, "order_conflict");
    assert.equal(fs.readFileSync(inboxFile, "utf8"), originalContent);

    // Same payload once index storage recovers -> persists index, returns duplicate 202, NEVER rewrites inbox
    failIndexRename = false;
    const retrySame = orders.create(goodOrder);
    assert.equal(retrySame.status, 202);
    assert.equal(retrySame.body.duplicate, true);
    assert.equal(fs.readFileSync(inboxFile, "utf8"), originalContent, "inbox file must not be rewritten");

    // Case 2: restart after inbox landed without orders.json having the entry
    fs.unlinkSync(path.join(stateDir, "orders.json"));
    const orders2 = new Orders({ inboxDir: inbox, stateDir, store, accounts: accountsStub, log: silent });
    orders2.loadIndex();
    assert.equal(fs.existsSync(path.join(stateDir, "orders.json")), true, "loadIndex self-healed verified inbox order");

    const resendSame = orders2.create(goodOrder);
    assert.equal(resendSame.status, 202);
    assert.equal(resendSame.body.duplicate, true);
    assert.equal(fs.readFileSync(inboxFile, "utf8"), originalContent, "verified resend must not rewrite inbox");

    const resendDiff = orders2.create({ ...goodOrder, amount: 50, points: 100 });
    assert.equal(resendDiff.status, 409);
    assert.equal(resendDiff.body.error, "order_conflict");
    assert.equal(fs.readFileSync(inboxFile, "utf8"), originalContent);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("orders: sweep persists terminal outcome BEFORE unlinking inbox, and self-heals partial unlink failure across restart", (t) => {
  const dir = tmpdir("eco-sweep-atomic-");
  try {
    const stateDir = path.join(dir, "state");
    const inbox = path.join(dir, "inbox");
    const store = new EventStore({ economyDir: dir, stateDir, log: silent });
    writeEvents(dir, "events-20261213.json", [
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, ts: 1 },
      catConfig(E1, 0),
    ]);
    store.poll();
    const orders = new Orders({ inboxDir: inbox, stateDir, store, accounts: accountsStub, log: silent });
    assert.equal(orders.create({ ...goodOrder, orderId: "ord-1" }).status, 202);
    assert.equal(orders.create({ ...goodOrder, orderId: "ord-2" }).status, 202);

    writeEvents(dir, "events-20261213.json", [
      { type: "exchange.deposited", realmId: "realm-a", epoch: E1, seq: 1, ts: 2, orderId: "ord-1", username: "alice", currency: "cat", amount: 100, txId: `${E1}:1` },
      { type: "exchange.failed", realmId: "realm-a", epoch: E1, seq: 2, ts: 3, orderId: "ord-2", reason: "daily_cap" },
    ]);
    store.poll();
    store.setDurable({ realmId: "realm-a", epoch: E1, seq: 2 });
    assert.equal(orders.sweep(), 0, "unobserved bin must not settle inbox files");

    const modDataBin = path.join(dir, "save", "global_mod_data.bin");
    writeBin(modDataBin, { realmId: "realm-a", epoch: E1, seq: 2, loadedSeq: 0, history: {}, archive: {} }, {
      tombstones: {
        "ord-1": { status: "deposited", epoch: E1, seq: 1, ts: 2, txId: `${E1}:1`, username: "alice", currency: "cat", amount: 100 },
        "ord-2": { status: "failed", epoch: E1, seq: 2, ts: 3, reason: "daily_cap" },
      },
    });
    const poller = new ModDataPoller({
      modDataBin,
      modDataTag: "MinidoracatEconomy",
      economyDir: dir,
      expectedRealmId: () => store.authoritativeRealmId,
      onSettled: (snap) => {
        store.setDurable(snap.watermark, { history: snap.history });
        orders.setBinSnapshot(snap);
      },
      log: silent,
    });
    assert.equal(poller.poll(), false, "first observation must not settle");
    assert.equal(orders.sweep(), 0);
    assert.equal(poller.poll(), true, "second observation settles");

    // 1) If persisting terminal outcome to orders.json fails, ZERO inbox files are deleted!
    let failIndex = true;
    let failUnlinkOrd1 = false;
    const origRename = fs.renameSync;
    const origUnlink = fs.unlinkSync;
    t.mock.method(fs, "renameSync", (from: fs.PathLike, to: fs.PathLike) => {
      if (failIndex && path.basename(String(to)) === "orders.json") {
        throw new Error("injected saveIndex failure in sweep");
      }
      return origRename(from, to);
    });
    t.mock.method(fs, "unlinkSync", (p: fs.PathLike) => {
      if (failUnlinkOrd1 && path.basename(String(p)) === "ord-1.json") {
        const err: NodeJS.ErrnoException = new Error("injected EACCES");
        err.code = "EACCES";
        throw err;
      }
      return origUnlink(p);
    });

    assert.equal(orders.sweep(), 0, "saveIndex failure must abort before unlinking any inbox file");
    assert.equal(fs.existsSync(path.join(inbox, "ord-1.json")), true);
    assert.equal(fs.existsSync(path.join(inbox, "ord-2.json")), true);

    // 2) saveIndex succeeds, then partial unlink fails on ord-1 while ord-2 succeeds
    failIndex = false;
    failUnlinkOrd1 = true;
    assert.equal(orders.sweep(), 1);
    assert.equal(fs.existsSync(path.join(inbox, "ord-1.json")), true, "ord-1 unlink failed");
    assert.equal(fs.existsSync(path.join(inbox, "ord-2.json")), false, "ord-2 unlinked");

    // Both terminal outcomes are ALREADY persisted on disk in orders.json
    const persisted = JSON.parse(fs.readFileSync(path.join(stateDir, "orders.json"), "utf8")) as Record<string, { outcome?: string }>;
    assert.equal(persisted["ord-1"]?.outcome, "deposited");
    assert.equal(persisted["ord-2"]?.outcome, "failed");

    // 3) Restart with an empty event store (no events, no bin) -> self-heals the lingering ord-1.json!
    failUnlinkOrd1 = false;
    const restarted = new Orders({
      inboxDir: inbox,
      stateDir,
      store: { events: [], isDurable: () => false },
      accounts: accountsStub,
      log: silent,
    });
    restarted.loadIndex();
    assert.equal(restarted.status("ord-1").status, "deposited");
    assert.equal(restarted.status("ord-1").durable, true);
    assert.equal(restarted.sweep(), 1, "restarted sweep removes lingering inbox file using persisted outcome");
    assert.equal(fs.existsSync(path.join(inbox, "ord-1.json")), false);

    // Same-content resend after self-heal returns 200 deposited; different-content returns 409
    const dup = restarted.create({ ...goodOrder, orderId: "ord-1" });
    assert.equal(dup.status, 200);
    assert.equal(dup.body.status, "deposited");
    assert.equal(dup.body.durable, true);
    assert.equal(dup.body.duplicate, true);
    assert.equal(restarted.create({ ...goodOrder, orderId: "ord-1", amount: 50, points: 100 }).status, 409);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("daemon entrypoint: refuses to start on .switch, conflicting roots, missing RC4 stateDir, or corrupt orders.json without touching disk", () => {
  const root = tmpdir("eco-daemon-gate-");
  try {
    const zomboid = path.join(root, "Zomboid");
    const legacyDir = path.join(zomboid, "Lua", "MinidoracatEconomy");
    const rc4Dir = path.join(zomboid, "mod_storage", MOD_STORAGE_ID, "MinidoracatEconomy");
    const stateDir = path.join(root, "private-state");
    fs.mkdirSync(rc4Dir, { recursive: true });

    const runDaemon = (extra: NodeJS.ProcessEnv) => {
      const env: NodeJS.ProcessEnv = { ...process.env };
      for (const k of ["ZOMBOID_DIR", "SERVER_NAME", "ECONOMY_DIR", "COMPANION_STATE_DIR", "BIND", "PORT", "HMAC_SECRET"]) delete env[k];
      return spawnSync(process.execPath, [daemonEntry], {
        cwd: root,
        env: { ...env, ZOMBOID_DIR: zomboid, SERVER_NAME: "servertest", BIND: "127.0.0.1", PORT: "0", ...extra },
        encoding: "utf8",
        timeout: 15000,
      });
    };

    const preflight = () => spawnSync(process.execPath, [daemonEntry, "--check-storage-names"], {
      cwd: root, encoding: "utf8", timeout: 15000,
      env: { ...process.env, ZOMBOID_DIR: zomboid, ECONOMY_DIR: rc4Dir, COMPANION_STATE_DIR: stateDir },
    });
    const receipts = path.join(rc4Dir, "receipts");
    fs.mkdirSync(path.join(receipts, "acct.AUX"), { recursive: true });
    assert.equal(preflight().status, 0);
    const moved = path.join(root, "redirected");
    fs.renameSync(rc4Dir, moved);
    assert.match(preflight().stderr, /ENOENT|Missing exchange directory/);
    linkDir(moved, rc4Dir);
    assert.match(preflight().stderr, /symbolic link|resolves to/);
    fs.rmSync(rc4Dir, { recursive: true, force: true });
    fs.renameSync(moved, rc4Dir);
    const deviceDir = path.toNamespacedPath(path.join(receipts, "AUX"));
    fs.mkdirSync(deviceDir);
    assert.match(preflight().stderr, /receipts\/AUX/);
    fs.rmdirSync(deviceDir);
    fs.mkdirSync(path.join(rc4Dir, "inbox"));
    const oldOrder = path.toNamespacedPath(path.join(rc4Dir, "inbox", "com3.json"));
    fs.writeFileSync(oldOrder, "{}");
    assert.match(preflight().stderr, /inbox\/com3.json/);
    assert.equal(fs.readFileSync(oldOrder, "utf8"), "{}");
    fs.unlinkSync(oldOrder);
    assert.equal(fs.existsSync(stateDir), false);

    // 1) RC4 without COMPANION_STATE_DIR
    const noState = runDaemon({ ECONOMY_DIR: rc4Dir });
    assert.notEqual(noState.status, 0);
    assert.equal(fs.existsSync(stateDir), false);

    // 2) .switch present -> exits before creating stateDir
    const sw = path.join(zomboid, SWITCH_MARKER);
    fs.writeFileSync(sw, "cutover\n");
    assert.equal(preflight().status, 0, "the offline check works while the switch is held");
    const withSwitch = runDaemon({ ECONOMY_DIR: rc4Dir, COMPANION_STATE_DIR: stateDir });
    assert.notEqual(withSwitch.status, 0);
    assert.equal(fs.existsSync(stateDir), false, "must not create stateDir while .switch exists");
    fs.unlinkSync(sw);

    // 3) Conflicting opposite root -> exits before creating stateDir
    fs.mkdirSync(legacyDir, { recursive: true });
    const withConflict = runDaemon({ ECONOMY_DIR: rc4Dir, COMPANION_STATE_DIR: stateDir });
    assert.notEqual(withConflict.status, 0);
    assert.equal(fs.existsSync(stateDir), false, "must not create stateDir when opposite root exists");
    fs.rmSync(legacyDir, { recursive: true, force: true });

    // 4) Corrupt orders.json -> exits without overwriting orders.json
    fs.mkdirSync(stateDir, { recursive: true });
    const badOrders = "{corrupt";
    fs.writeFileSync(path.join(stateDir, "orders.json"), badOrders);
    const withCorrupt = runDaemon({ ECONOMY_DIR: rc4Dir, COMPANION_STATE_DIR: stateDir });
    assert.notEqual(withCorrupt.status, 0);
    assert.equal(fs.readFileSync(path.join(stateDir, "orders.json"), "utf8"), badOrders);

    fs.unlinkSync(path.join(stateDir, "orders.json"));
    const checkpoint = path.join(stateDir, "checkpoint.json");
    fs.writeFileSync(checkpoint, "{truncated");
    const corruptCursor = runDaemon({ ECONOMY_DIR: rc4Dir, COMPANION_STATE_DIR: stateDir });
    assert.notEqual(corruptCursor.status, 0);
    assert.match(corruptCursor.stderr, /checkpoint/i);
    assert.equal(fs.readFileSync(checkpoint, "utf8"), "{truncated");
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});
