import { test } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { encodeGlobalModData, type LuaTable } from "../src/bin.ts";
import { createStorageGuard, resolveConfig } from "../src/config.ts";
import { ModDataPoller, type BinSnapshot } from "../src/durable.ts";
import { EventStore, type Logger } from "../src/events.ts";
import { INDEX_KEEP_MS, Orders, payloadHash } from "../src/orders.ts";
import { createServer, type AccountSource, type WatermarkState } from "../src/server.ts";
import type { AccountRecord } from "../src/accounts.ts";

const E1 = "1000";
const E2 = "2000";
const E3 = "3000";
const ALICE_STEAM = "76561198000000001";
const alice: AccountRecord = { username: "alice", steamid: ALICE_STEAM, lastConnection: null, characters: [] };
const accountsStub: AccountSource = {
  refreshedAt: 0,
  stats: () => ({}),
  forSteam: (id) => (id === ALICE_STEAM ? [alice] : []),
  forUsername: (u) => (u === alice.username ? alice : null),
};
const noWatermark = (): WatermarkState => ({ durable: null, mtime: null, parsedAt: null, error: null, sizeBytes: null });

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

function makeLogger(): { log: Logger; infos: string[]; warns: string[]; errors: string[] } {
  const infos: string[] = [];
  const warns: string[] = [];
  const errors: string[] = [];
  return {
    infos,
    warns,
    errors,
    log: {
      info: (m) => infos.push(m),
      warn: (m) => warns.push(m),
      error: (m) => errors.push(m),
    },
  };
}

function tmpdir(prefix = "eco-rec-"): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

function writeEvents(dir: string, name: string, lines: unknown[]): void {
  fs.mkdirSync(dir, { recursive: true });
  fs.appendFileSync(path.join(dir, name), lines.map((l) => JSON.stringify(l)).join("\n") + "\n");
}

function catConfig(epoch = E1, seq = 0, realmId = "realm-a") {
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
          pointsPerCoin: 2,
          perOrderMin: 10,
          perOrderMax: 5000,
          perAccountDaily: 5000,
          serverDaily: 50000,
          rateVersion: 1,
        },
      },
    ],
  };
}

function writeBin(
  file: string,
  meta: LuaTable,
  opts: { tombstones?: LuaTable; includeExchange?: boolean } = {},
): void {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const economy: LuaTable = { schemaVersion: 1, meta };
  if (opts.includeExchange !== false || opts.tombstones !== undefined) {
    economy.exchange = { tombstones: opts.tombstones ?? {}, count: Object.keys(opts.tombstones ?? {}).length, daily: {} };
  }
  fs.writeFileSync(file, encodeGlobalModData(253, new Map([["MinidoracatEconomy", economy]])));
}

async function startHttp(store: EventStore, orders: Orders): Promise<{
  close: () => void;
  get: (p: string) => Promise<{ status: number; body: Record<string, unknown> }>;
  post: (p: string, body: unknown) => Promise<{ status: number; body: Record<string, unknown> }>;
}> {
  const { log } = makeLogger();
  const server = createServer({ config: { hmacSecret: "", bind: "127.0.0.1" }, store, accounts: accountsStub, watermark: noWatermark, orders, log });
  await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
  const addr = server.address();
  assert.ok(addr !== null && typeof addr === "object");
  const base = `http://127.0.0.1:${addr.port}`;
  const req = async (method: string, p: string, body?: unknown) => {
    const res = await fetch(`${base}${p}`, {
      method,
      headers: body !== undefined ? { "content-type": "application/json" } : undefined,
      body: body !== undefined ? JSON.stringify(body) : undefined,
    });
    const parsed: unknown = await res.json();
    assert.ok(typeof parsed === "object" && parsed !== null);
    return { status: res.status, body: parsed as Record<string, unknown> };
  };
  return {
    close: () => server.close(),
    get: (p) => req("GET", p),
    post: (p, b) => req("POST", p, b),
  };
}

// ============================================================================
// 1. Blocking 1 & 2: legacy shared-seq unsaved failure + checkpoint rebuild
//    before settled .bin + shared /ledger and /orders durability check
// ============================================================================

test("prior-epoch shared-seq failure without tombstone never settles on rebuild, .tmp, or first poll; /ledger agrees with /orders", async () => {
  const dir = tmpdir("eco-b12-");
  try {
    const stateDir = path.join(dir, "state");
    const inbox = path.join(dir, "inbox");
    const modDataBin = path.join(dir, "save", "global_mod_data.bin");
    const modDataTmp = path.join(dir, "save", "global_mod_data.tmp");
    const { log } = makeLogger();

    // Epoch A saved at seq=5; then legacy fail() rejected ord-1 at shared seq=5 and crashed WITHOUT saving tombstone.
    // Consecutive starts prove the cutoff for ordinary ledger entries, not for the legacy failure.
    writeEvents(dir, "events-20261213.json", [
      { type: "file.header", schemaVersion: 1, realmId: "realm-a", epoch: E1, ts: 1 },
      { type: "server.started", realmId: "realm-a", epoch: E1, startIndex: 1, seq: 0, loadedSeq: 0, ts: 2 },
      catConfig(E1, 0),
    ]);
    const store1 = new EventStore({ economyDir: dir, stateDir, log });
    const orders1 = new Orders({ inboxDir: inbox, stateDir, store: store1, accounts: accountsStub, log });
    store1.poll();
    assert.equal(orders1.create(goodOrder).status, 202);

    writeEvents(dir, "events-20261213.json", [
      { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 5, txId: `${E1}:5`, ts: 10 },
      { type: "exchange.failed", realmId: "realm-a", epoch: E1, seq: 5, ts: 11, orderId: "ord-1", reason: "daily_cap" },
      { type: "server.started", realmId: "realm-a", epoch: E2, startIndex: 2, seq: 5, loadedSeq: 5, ts: 20 },
      catConfig(E2, 5),
    ]);
    store1.poll();

    // Daemon restarts: loadCheckpoint rebuilds projections, poller only runs its first observation,
    // and startup calls orders.sweep() before any settled .bin exists!
    const store2 = new EventStore({ economyDir: dir, stateDir, log });
    store2.loadCheckpoint();
    const orders2 = new Orders({ inboxDir: inbox, stateDir, store: store2, accounts: accountsStub, log });
    orders2.loadIndex();
    const poller = new ModDataPoller({
      modDataBin,
      modDataTag: "MinidoracatEconomy",
      economyDir: dir,
      expectedRealmId: () => store2.authoritativeRealmId,
      onSettled: (snap) => {
        store2.setDurable(snap.watermark, { history: snap.history });
        orders2.setBinSnapshot(snap);
      },
      log,
    });

    // EventStore's generic rule sees E1 cutoff=5 (from E2 loadedSeq=5), so store2.isDurable(evA) is true!
    const evA = store2.orderOutcome("ord-1");
    assert.ok(evA !== null);
    assert.equal(store2.isDurable(evA), true, "precondition: generic EventStore sees seq 5 <= cutoff 5");

    // Write the epoch A/B seq=5 save (NO tombstone for ord-1) and run only first observation
    writeBin(modDataBin, {
      realmId: "realm-a",
      epoch: E2,
      seq: 5,
      loadedSeq: 5,
      history: { 1: { epoch: E1, loadedSeq: 5 } },
      archive: {},
    });
    assert.equal(poller.poll(), false, "first observation must not settle");

    // Orders MUST NOT trust store2.isDurable(evA) while inbox exists and no verified tombstone is settled!
    assert.equal(orders2.status("ord-1").status, "failed");
    assert.equal(orders2.status("ord-1").durable, false);
    assert.equal(orders2.sweep(), 0, "startup sweep before settled .bin must not delete inbox");
    assert.equal(fs.existsSync(path.join(inbox, "ord-1.json")), true);

    // Also verify HTTP GET /ledger and GET /orders/ord-1 agree (using a live store where evA is in the ring)
    const http = await startHttp(store1, orders1);
    try {
      const ordView = await http.get("/orders/ord-1");
      assert.equal(ordView.status, 200);
      assert.equal(ordView.body.durable, false);

      const ledger1 = await http.get("/ledger?after=&limit=50");
      assert.equal(ledger1.status, 200);
      const ledgerEvents = ledger1.body.events as Array<Record<string, unknown>>;
      const failLine = ledgerEvents.find((e) => e.type === "exchange.failed" && e.orderId === "ord-1");
      assert.ok(failLine !== undefined);
      assert.equal(failLine.durable, false, "GET /ledger must share orders durability check and report false");
      // Non-order tx.committed at E1:5 still uses EventStore.isDurable -> true
      const txLine = ledgerEvents.find((e) => e.type === "tx.committed" && e.txId === `${E1}:5`);
      assert.ok(txLine !== undefined);
      assert.equal(txLine.durable, true, "non-order ledger events retain generic EventStore durability");

      // Active .tmp keeps snapshot unsettled
      fs.writeFileSync(modDataTmp, "saving");
      assert.equal(poller.poll(), false);
      assert.equal(orders2.sweep(), 0);
      fs.unlinkSync(modDataTmp);

      // Even after the seq=5 .bin settles without a tombstone, ord-1 stays unsettled
      assert.equal(poller.poll(), false);
      assert.equal(poller.poll(), true);
      assert.equal(orders2.status("ord-1").durable, false);
      assert.equal(orders2.sweep(), 0);
      assert.equal(fs.existsSync(path.join(inbox, "ord-1.json")), true);

      // Now epoch B replays ord-1, deposits at seq=6, writes real tombstone and event
      writeEvents(dir, "events-20261213.json", [
        { type: "exchange.deposited", realmId: "realm-a", epoch: E2, seq: 6, ts: 30, orderId: "ord-1", username: "alice", currency: "cat", amount: 100, points: 200, txId: `${E2}:6` },
      ]);
      store1.poll();
      store2.poll();
      writeBin(modDataBin, {
        realmId: "realm-a",
        epoch: E2,
        seq: 6,
        loadedSeq: 5,
        history: { 1: { epoch: E1, loadedSeq: 5 } },
        archive: {},
      }, {
        tombstones: {
          "ord-1": { status: "deposited", epoch: E2, seq: 6, ts: 30, txId: `${E2}:6`, username: "alice", currency: "cat", amount: 100 },
        },
      });
      // First observation of new .bin still does NOT settle
      assert.equal(poller.poll(), false);
      assert.equal(orders2.status("ord-1").durable, false);
      assert.equal(orders2.sweep(), 0);

      // Second observation settles
      assert.equal(poller.poll(), true);
      const snap = poller.snapshot();
      assert.ok(snap !== null);
      orders1.setBinSnapshot(snap);
      store1.setDurable(snap.watermark, { history: snap.history });

      const settledView = await http.get("/orders/ord-1");
      assert.equal(settledView.body.status, "deposited");
      assert.equal(settledView.body.durable, true);
      assert.equal((settledView.body.event as Record<string, unknown>).txId, `${E2}:6`);

      const ledger2 = await http.get("/ledger?after=&limit=50");
      const evs2 = ledger2.body.events as Array<Record<string, unknown>>;
      const oldFail2 = evs2.find((e) => e.type === "exchange.failed" && e.epoch === E1);
      const newDep2 = evs2.find((e) => e.type === "exchange.deposited" && e.epoch === E2);
      assert.equal(oldFail2?.durable, false, "stale E1:5 failure remains durable=false on /ledger");
      assert.equal(newDep2?.durable, true, "verified E2:6 deposit is durable=true on /ledger");

      assert.equal(orders2.sweep(), 1);
      assert.equal(fs.existsSync(path.join(inbox, "ord-1.json")), false);
    } finally {
      http.close();
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// ============================================================================
// 2. Real ECExchange tombstone validation & cross-epoch history/archive bounds
// ============================================================================

test("tombstone validation: rejects malformed, out-of-bounds, foreign-realm, and unpruned-unknown-epoch tombstones; accepts valid history/archive/pruned cross-epoch tombstones", () => {
  const dir = tmpdir("eco-tomb-");
  try {
    const stateDir = path.join(dir, "state");
    const inbox = path.join(dir, "inbox");
    const modDataBin = path.join(dir, "save", "global_mod_data.bin");
    const { log } = makeLogger();

    writeEvents(dir, "events-20261213.json", [
      { type: "file.header", schemaVersion: 1, realmId: "realm-a", epoch: E1, ts: 1 },
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, ts: 2 },
      catConfig(E1, 0),
    ]);
    const store = new EventStore({ economyDir: dir, stateDir, log });
    const orders = new Orders({ inboxDir: inbox, stateDir, store, accounts: accountsStub, log });
    store.poll();
    assert.equal(orders.create({ ...goodOrder, orderId: "ord-bad" }).status, 202);
    assert.equal(orders.create({ ...goodOrder, orderId: "ord-hist" }).status, 202);
    assert.equal(orders.create({ ...goodOrder, orderId: "ord-arch" }).status, 202);
    assert.equal(orders.create({ ...goodOrder, orderId: "ord-pruned" }).status, 202);

    const settleBin = (meta: LuaTable, tombstones: LuaTable): void => {
      writeBin(modDataBin, meta, { tombstones });
      const poller = new ModDataPoller({
        modDataBin,
        modDataTag: "MinidoracatEconomy",
        economyDir: dir,
        expectedRealmId: () => store.authoritativeRealmId,
        onSettled: (snap) => {
          store.setDurable(snap.watermark, { history: snap.history });
          orders.setBinSnapshot(snap);
        },
        log,
      });
      poller.poll();
      poller.poll();
    };

    // 1) Invalid tombstone shapes must NEVER settle ord-bad
    const badTombstones: LuaTable[] = [
      // Missing ts
      { status: "deposited", epoch: E1, seq: 2, txId: `${E1}:2`, username: "alice", currency: "cat", amount: 100 },
      // Missing epoch
      { status: "deposited", seq: 2, ts: 10, txId: `${E1}:2`, username: "alice", currency: "cat", amount: 100 },
      // Missing seq
      { status: "deposited", epoch: E1, ts: 10, txId: `${E1}:2`, username: "alice", currency: "cat", amount: 100 },
      // Deposited missing txId
      { status: "deposited", epoch: E1, seq: 2, ts: 10, username: "alice", currency: "cat", amount: 100 },
      // Deposited amount=0
      { status: "deposited", epoch: E1, seq: 2, ts: 10, txId: `${E1}:2`, username: "alice", currency: "cat", amount: 0 },
      // Deposited seq=0
      { status: "deposited", epoch: E1, seq: 0, ts: 10, txId: `${E1}:0`, username: "alice", currency: "cat", amount: 100 },
      // Deposited missing username
      { status: "deposited", epoch: E1, seq: 2, ts: 10, txId: `${E1}:2`, currency: "cat", amount: 100 },
      // Failed missing reason
      { status: "failed", epoch: E1, seq: 2, ts: 10 },
      // Same-epoch seq > watermark.seq (5)
      { status: "deposited", epoch: E1, seq: 6, ts: 10, txId: `${E1}:6`, username: "alice", currency: "cat", amount: 100 },
      // Prior epoch in history (loadedSeq=4) but tomb.seq=5 > 4
      { status: "deposited", epoch: "900", seq: 5, ts: 10, txId: "900:5", username: "alice", currency: "cat", amount: 100 },
      // Prior epoch in archive (loadedSeq=3) but tomb.seq=4 > 3
      { status: "deposited", epoch: "800", seq: 4, ts: 10, txId: "800:4", username: "alice", currency: "cat", amount: 100 },
      // Unknown epoch when history is NOT full (<20)
      { status: "deposited", epoch: "700", seq: 1, ts: 10, txId: "700:1", username: "alice", currency: "cat", amount: 100 },
    ];

    for (const bad of badTombstones) {
      settleBin(
        {
          realmId: "realm-a",
          epoch: E1,
          seq: 5,
          loadedSeq: 4,
          history: { 1: { epoch: "900", loadedSeq: 4 } },
          archive: { "800": 3 },
        },
        { "ord-bad": bad },
      );
      assert.equal(orders.status("ord-bad").durable, false, `bad tombstone must not settle: ${JSON.stringify(bad)}`);
      assert.equal(orders.sweep(), 0);
    }

    // 2) Foreign realm snapshot is rejected
    const foreignSnap: BinSnapshot = {
      watermark: { realmId: "realm-foreign", epoch: E1, seq: 10 },
      loadedSeq: 0,
      history: [],
      historyConflicts: new Set(),
      archive: new Map(),
      hasArchive: true,
      tombstones: new Map([
        ["ord-bad", { status: "deposited", epoch: E1, seq: 2, ts: 10, txId: `${E1}:2`, username: "alice", currency: "cat", amount: 100 }],
      ]),
    };
    orders.setBinSnapshot(foreignSnap);
    assert.equal(orders.status("ord-bad").durable, false, "foreign realm bin snapshot must be ignored");

    // 3) Legacy pruned history (20 entries, no archive table):
    //    - tomb.seq > minHistoryLoadedSeq (10) -> rejected
    //    - tomb.epoch >= minHistoryEpoch (2000) -> rejected
    //    - tomb.epoch="1000" < 2000 and tomb.seq=8 <= 10 -> accepted!
    const fullHistory: LuaTable = {};
    for (let i = 1; i <= 20; i++) {
      fullHistory[i] = { epoch: String(2000 + i - 1), loadedSeq: 10 + i - 1 };
    }
    settleBin(
      { realmId: "realm-a", epoch: "2020", seq: 40, loadedSeq: 30, history: fullHistory },
      {
        "ord-bad": { status: "deposited", epoch: "1000", seq: 11, ts: 10, txId: "1000:11", username: "alice", currency: "cat", amount: 100 },
        "ord-pruned": { status: "deposited", epoch: "1000", seq: 8, ts: 10, txId: "1000:8", username: "alice", currency: "cat", amount: 100 },
      },
    );
    assert.equal(orders.status("ord-bad").durable, false, "pruned-epoch tombstone above min history loadedSeq must be rejected");
    assert.equal(orders.status("ord-pruned").durable, true, "pruned legacy cross-epoch tombstone within bounds settles");

    settleBin(
      { realmId: "realm-a", epoch: "2020", seq: 40, loadedSeq: 30, history: fullHistory },
      {
        "ord-bad": { status: "deposited", epoch: "2500", seq: 5, ts: 10, txId: "2500:5", username: "alice", currency: "cat", amount: 100 },
      },
    );
    assert.equal(orders.status("ord-bad").durable, false, "unknown epoch newer than oldest history entry must be rejected");

    // 4) Valid cross-epoch tombstones in history & archive settle cleanly
    settleBin(
      {
        realmId: "realm-a",
        epoch: E3,
        seq: 20,
        loadedSeq: 15,
        history: { 1: { epoch: E2, loadedSeq: 12 } },
        archive: { [E1]: 5 },
      },
      {
        "ord-hist": { status: "deposited", epoch: E2, seq: 12, ts: 20, txId: `${E2}:12`, username: "alice", currency: "cat", amount: 100 },
        "ord-arch": { status: "failed", epoch: E1, seq: 5, ts: 10, reason: "daily_cap" },
      },
    );
    assert.equal(orders.status("ord-hist").status, "deposited");
    assert.equal(orders.status("ord-hist").durable, true);
    assert.equal(orders.status("ord-arch").status, "failed");
    assert.equal(orders.status("ord-arch").durable, true);
    assert.equal(orders.sweep(), 2);
    assert.equal(fs.existsSync(path.join(inbox, "ord-hist.json")), false);
    assert.equal(fs.existsSync(path.join(inbox, "ord-arch.json")), false);
    assert.equal(fs.existsSync(path.join(inbox, "ord-bad.json")), true);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// ============================================================================
// 3. Tombstone vs event matching (epoch/seq/tx): never attach stale event details
// ============================================================================

test("tombstone event matching: compares epoch/seq/txId/reason and never returns stale details", async () => {
  const dir = tmpdir("eco-match-");
  try {
    const stateDir = path.join(dir, "state");
    const inbox = path.join(dir, "inbox");
    const modDataBin = path.join(dir, "save", "global_mod_data.bin");
    const { log } = makeLogger();

    writeEvents(dir, "events-20261213.json", [
      { type: "file.header", schemaVersion: 1, realmId: "realm-a", epoch: E1, ts: 1 },
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, ts: 2 },
      catConfig(E1, 0),
      // Stale event from E1 with same status ("deposited") but different epoch/seq/txId
      { type: "exchange.deposited", realmId: "realm-a", epoch: E1, seq: 4, ts: 5, orderId: "ord-1", username: "alice", currency: "cat", amount: 100, points: 200, txId: `${E1}:4`, rateSnapshot: 2 },
      // Stale failed event from E1 with old reason
      { type: "exchange.failed", realmId: "realm-a", epoch: E1, seq: 5, ts: 6, orderId: "ord-2", reason: "rate_mismatch" },
      { type: "server.started", realmId: "realm-a", epoch: E2, seq: 5, loadedSeq: 5, ts: 10 },
      catConfig(E2, 5),
    ]);

    const store = new EventStore({ economyDir: dir, stateDir, log });
    const orders = new Orders({ inboxDir: inbox, stateDir, store, accounts: accountsStub, log });
    store.poll();
    // Write inbox files so both orders exist
    const req1 = { ...goodOrder, orderId: "ord-1" };
    const req2 = { ...goodOrder, orderId: "ord-2" };
    fs.mkdirSync(inbox, { recursive: true });
    fs.writeFileSync(path.join(inbox, "ord-1.json"), JSON.stringify({ ...req1, payloadHash: payloadHash(req1), createdAt: 1 }) + "\n");
    fs.writeFileSync(path.join(inbox, "ord-2.json"), JSON.stringify({ ...req2, payloadHash: payloadHash(req2), createdAt: 2 }) + "\n");

    writeBin(modDataBin, {
      realmId: "realm-a",
      epoch: E2,
      seq: 7,
      loadedSeq: 5,
      history: { 1: { epoch: E1, loadedSeq: 5 } },
      archive: {},
    }, {
      tombstones: {
        "ord-1": { status: "deposited", epoch: E2, seq: 6, ts: 20, txId: `${E2}:6`, username: "alice", currency: "cat", amount: 100 },
        "ord-2": { status: "failed", epoch: E2, seq: 7, ts: 21, reason: "daily_cap" },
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
      log,
    });
    poller.poll();
    poller.poll();

    const http = await startHttp(store, orders);
    try {
      const v1 = await http.get("/orders/ord-1");
      assert.equal(v1.body.status, "deposited");
      assert.equal(v1.body.durable, true);
      const ev1 = v1.body.event as Record<string, unknown>;
      assert.equal(ev1.epoch, E2, "must not attach stale E1 event epoch");
      assert.equal(ev1.seq, 6, "must not attach stale E1 event seq");
      assert.equal(ev1.txId, `${E2}:6`, "must not attach stale E1 txId");
      assert.equal("rateSnapshot" in ev1, false, "must synthesize from tombstone instead of borrowing stale E1 details");

      const v2 = await http.get("/orders/ord-2");
      const ev2 = v2.body.event as Record<string, unknown>;
      assert.equal(ev2.epoch, E2);
      assert.equal(ev2.seq, 7);
      assert.equal(ev2.reason, "daily_cap", "must not borrow stale E1 failure reason");

      const ledger = await http.get("/ledger?after=&limit=50");
      const evs = ledger.body.events as Array<Record<string, unknown>>;
      assert.equal(evs.find((e) => e.orderId === "ord-1" && e.epoch === E1)?.durable, false);
      assert.equal(evs.find((e) => e.orderId === "ord-2" && e.epoch === E1)?.durable, false);

      // Once the matching E2:6 event arrives, GET /orders/ord-1 attaches its full details and /ledger marks it durable=true
      writeEvents(dir, "events-20261213.json", [
        { type: "exchange.deposited", realmId: "realm-a", epoch: E2, seq: 6, ts: 20, orderId: "ord-1", username: "alice", currency: "cat", amount: 100, points: 200, txId: `${E2}:6`, rateSnapshot: 2 },
      ]);
      store.poll();
      const v1Full = await http.get("/orders/ord-1");
      assert.equal((v1Full.body.event as Record<string, unknown>).txId, `${E2}:6`);
      assert.equal((v1Full.body.event as Record<string, unknown>).points, 200);
      const ledgerAfter = await http.get("/ledger?after=&limit=50");
      const evsAfter = ledgerAfter.body.events as Array<Record<string, unknown>>;
      assert.equal(evsAfter.find((e) => e.orderId === "ord-1" && e.epoch === E1)?.durable, false);
      assert.equal(evsAfter.find((e) => e.orderId === "ord-1" && e.epoch === E2)?.durable, true);
    } finally {
      http.close();
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// ============================================================================
// 4. Persisted terminal outcome protection & conflicting new evidence hold/alert
// ============================================================================

test("terminal index protection: older unsaved A failure never reverses settled B deposit after tombstone prune; conflicting newer evidence holds & alerts", async () => {
  const dir = tmpdir("eco-term-");
  try {
    const stateDir = path.join(dir, "state");
    const inbox = path.join(dir, "inbox");
    const modDataBin = path.join(dir, "save", "global_mod_data.bin");
    const { log, errors } = makeLogger();
    let now = Date.now();

    writeEvents(dir, "events-20261213.json", [
      { type: "file.header", schemaVersion: 1, realmId: "realm-a", epoch: E1, ts: 1 },
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, ts: 2 },
      catConfig(E1, 0),
    ]);
    const store = new EventStore({ economyDir: dir, stateDir, log });
    const orders = new Orders({ inboxDir: inbox, stateDir, store, accounts: accountsStub, log, now: () => now });
    store.poll();
    assert.equal(orders.create(goodOrder).status, 202);

    // Epoch A emits unsaved failed at shared seq=5 and crashes; epoch B loads seq=5.
    // Epoch B deposits ord-1 (seq=6) in world save, but its exchange.deposited event line is LOST!
    writeEvents(dir, "events-20261213.json", [
      { type: "exchange.failed", realmId: "realm-a", epoch: E1, seq: 5, ts: 5, orderId: "ord-1", reason: "daily_cap" },
      { type: "server.started", realmId: "realm-a", epoch: E2, seq: 5, loadedSeq: 5, ts: 10 },
      catConfig(E2, 5),
    ]);
    store.poll();

    const poller = new ModDataPoller({
      modDataBin,
      modDataTag: "MinidoracatEconomy",
      economyDir: dir,
      expectedRealmId: () => store.authoritativeRealmId,
      onSettled: (snap) => {
        store.setDurable(snap.watermark, { history: snap.history });
        orders.setBinSnapshot(snap);
      },
      log,
      now: () => now,
    });

    // Epoch B saves the deposited tombstone; companion settles and sweeps ord-1.json
    writeBin(modDataBin, {
      realmId: "realm-a",
      epoch: E2,
      seq: 6,
      loadedSeq: 5,
      history: { 1: { epoch: E1, loadedSeq: 5 } },
      archive: {},
    }, {
      tombstones: {
        "ord-1": { status: "deposited", epoch: E2, seq: 6, ts: 15, txId: `${E2}:6`, username: "alice", currency: "cat", amount: 100 },
      },
    });
    poller.poll();
    poller.poll();
    assert.equal(orders.sweep(), 1);
    assert.equal(fs.existsSync(path.join(inbox, "ord-1.json")), false);

    // Lua prunes the tombstone once inbox file is gone; next save at seq=7 has empty tombstones.
    // Meanwhile the old E1:5 exchange.failed event is STILL in store projections (and store.isDurable === true)!
    writeBin(modDataBin, {
      realmId: "realm-a",
      epoch: E2,
      seq: 7,
      loadedSeq: 5,
      history: { 1: { epoch: E1, loadedSeq: 5 } },
      archive: {},
    }, { tombstones: {} });
    poller.poll();
    poller.poll();

    const http = await startHttp(store, orders);
    try {
      const view = await http.get("/orders/ord-1");
      assert.equal(view.status, 200);
      assert.equal(view.body.status, "deposited", "settled deposited outcome must NOT flip back to older failed");
      assert.equal(view.body.durable, true);
      assert.equal(view.body.held, undefined);
      assert.equal(view.body.event, undefined, "stale E1:5 failed event must not be attached");
      assert.equal(errors.length, 0, "expected older lingering event does not trigger false conflict alert");

      const ledger = await http.get("/ledger?after=&limit=50");
      const oldFail = (ledger.body.events as Array<Record<string, unknown>>).find((e) => e.type === "exchange.failed");
      assert.equal(oldFail?.durable, false, "/ledger must mark older contradicted E1:5 failure as durable=false");

      // Now simulate conflicting NEWER evidence (world rewind -> epoch E3 produces a failed tombstone for ord-1)
      writeEvents(dir, "events-20261213.json", [
        { type: "server.started", realmId: "realm-a", epoch: E3, seq: 5, loadedSeq: 5, ts: 30 },
        { type: "exchange.failed", realmId: "realm-a", epoch: E3, seq: 6, ts: 31, orderId: "ord-1", reason: "account_frozen" },
      ]);
      store.poll();
      writeBin(modDataBin, {
        realmId: "realm-a",
        epoch: E3,
        seq: 6,
        loadedSeq: 5,
        history: { 1: { epoch: E1, loadedSeq: 5 }, 2: { epoch: E2, loadedSeq: 5 } },
        archive: {},
      }, {
        tombstones: {
          "ord-1": { status: "failed", epoch: E3, seq: 6, ts: 31, reason: "account_frozen" },
        },
      });
      poller.poll();
      poller.poll();

      const heldView = await http.get("/orders/ord-1");
      assert.equal(heldView.status, 200);
      assert.equal(heldView.body.status, "deposited", "persisted outcome is held, not silently flipped");
      assert.equal(heldView.body.durable, false, "held order must never report durable=true");
      assert.equal(heldView.body.held, true);
      assert.match(String(heldView.body.conflict ?? ""), /conflicting_tombstone/);
      assert.ok(errors.some((e) => e.includes("ord-1") && e.includes("held")), "conflict must log an error alert");

      // /ledger also reports durable=false for the conflicting event
      const ledgerConflict = await http.get("/ledger?after=&limit=50");
      const newFail = (ledgerConflict.body.events as Array<Record<string, unknown>>).find((e) => e.epoch === E3 && e.orderId === "ord-1");
      assert.equal(newFail?.durable, false);

      // sweep() persists the conflict hold into orders.json and refuses to expire it past INDEX_KEEP_MS
      orders.sweep();
      now += INDEX_KEEP_MS + 60_000;
      assert.equal(orders.create({ ...goodOrder, orderId: "ord-keep-check" }).status, 202);

      // Restart with empty store and empty bin -> conflict hold survives restart!
      const restarted = new Orders({
        inboxDir: inbox,
        stateDir,
        store: { events: [], isDurable: () => false },
        accounts: accountsStub,
        log,
      });
      restarted.loadIndex();
      const afterRestart = restarted.status("ord-1");
      assert.equal(afterRestart.status, "deposited");
      assert.equal(afterRestart.durable, false);
      assert.equal(afterRestart.held, true);
      assert.ok(afterRestart.conflict !== undefined);
    } finally {
      http.close();
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("terminal index protection: newer-epoch conflicting event without tombstone also holds & alerts", () => {
  const dir = tmpdir("eco-term-ev-");
  try {
    const stateDir = path.join(dir, "state");
    const inbox = path.join(dir, "inbox");
    const { log, errors } = makeLogger();
    fs.mkdirSync(stateDir, { recursive: true });
    const req = { ...goodOrder, orderId: "ord-1" };
    fs.writeFileSync(
      path.join(stateDir, "orders.json"),
      JSON.stringify({
        "ord-1": { hash: payloadHash(req), at: 1, outcome: "deposited", settledAt: 10, epoch: E2, seq: 6, txId: `${E2}:6` },
      }),
    );
    writeEvents(dir, "events-20261213.json", [
      { type: "file.header", schemaVersion: 1, realmId: "realm-a", epoch: E3, ts: 20 },
      { type: "server.started", realmId: "realm-a", epoch: E3, seq: 5, loadedSeq: 5, ts: 21 },
      { type: "exchange.failed", realmId: "realm-a", epoch: E3, seq: 7, ts: 22, orderId: "ord-1", reason: "daily_cap" },
    ]);
    const store = new EventStore({ economyDir: dir, stateDir, log });
    store.poll();
    const orders = new Orders({ inboxDir: inbox, stateDir, store, accounts: accountsStub, log });
    orders.loadIndex();

    const view = orders.status("ord-1");
    assert.equal(view.status, "deposited");
    assert.equal(view.durable, false);
    assert.equal(view.held, true);
    assert.match(view.conflict ?? "", /conflicting_event/);
    assert.ok(errors.some((m) => m.includes("ord-1")));
    const ev = store.orderOutcome("ord-1");
    assert.ok(ev !== null);
    assert.equal(orders.isOrderEventDurable(ev), false);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

for (const known of [true, false]) test(`a settled order file that comes back after a restart is answered with the payment's own epoch and seq, and settles again (${known ? "outcome still indexed" : "outcome not indexed"})`, () => {
  const dir = tmpdir("eco-term-again-");
  try {
    const stateDir = path.join(dir, "state");
    const inbox = path.join(dir, "inbox");
    const modDataBin = path.join(dir, "save", "global_mod_data.bin");
    const { log, errors } = makeLogger();
    const paid = { epoch: E1, seq: 6, txId: `${E1}:6`, username: "alice", account: "alice", currency: "cat", amount: 100, source: "discord" };
    fs.mkdirSync(stateDir, { recursive: true });
    fs.mkdirSync(inbox, { recursive: true });
    const hash = payloadHash(goodOrder);
    fs.writeFileSync(path.join(stateDir, "orders.json"),
      JSON.stringify({ "ord-1": { hash, at: 1, ...(known && { outcome: "deposited", settledAt: 10, epoch: E1, seq: 6, txId: paid.txId }) } }));
    fs.writeFileSync(path.join(inbox, "ord-1.json"), JSON.stringify({ ...goodOrder, payloadHash: hash, createdAt: 1 }));
    // ECExchange writes the second answer in epoch E2, long after seq 6.
    writeEvents(dir, "events-20261213.json", [
      { type: "file.header", schemaVersion: 1, realmId: "realm-a", epoch: E2, ts: 20 },
      { type: "server.started", realmId: "realm-a", epoch: E2, seq: 9, loadedSeq: 9, ts: 21 },
      { type: "exchange.deposited", realmId: "realm-a", ts: 22, orderId: "ord-1", creditSeq: 6, ...paid },
    ]);
    const store = new EventStore({ economyDir: dir, stateDir, log });
    const orders = new Orders({ inboxDir: inbox, stateDir, store, accounts: accountsStub, log });
    orders.loadIndex();
    store.poll();
    const told = store.orderOutcome("ord-1");
    assert.deepEqual([told?.epoch, told?.seq, told?.txId], [E1, 6, paid.txId]);
    assert.equal(orders.status("ord-1").held, undefined);
    const poller = new ModDataPoller({
      modDataBin, modDataTag: "MinidoracatEconomy", economyDir: dir, expectedRealmId: () => store.authoritativeRealmId, log,
      onSettled: (snap) => {
        store.setDurable(snap.watermark, { history: snap.history });
        orders.setBinSnapshot(snap);
      },
    });
    writeBin(modDataBin, { realmId: "realm-a", epoch: E2, seq: 12, loadedSeq: 9, history: { 1: { epoch: E1, loadedSeq: 9 } }, archive: {} },
      { tombstones: { "ord-1": { status: "deposited", ts: 22, ...paid } } });
    poller.poll();
    poller.poll();

    const view = orders.status("ord-1");
    assert.deepEqual([view.status, view.durable, view.held, view.conflict], ["deposited", true, undefined, undefined]);
    assert.equal(orders.sweep(), 1);
    assert.equal(fs.existsSync(path.join(inbox, "ord-1.json")), false);
    assert.deepEqual(errors, []);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// ============================================================================
// 5. Lingering inbox verification (content + payloadHash) & legacy inbox support
// ============================================================================

test("sweep inbox verification: refuses to delete lingering/unverified files with mismatched or missing hash; accepts verified legacy inbox", () => {
  const dir = tmpdir("eco-verify-inbox-");
  try {
    const stateDir = path.join(dir, "state");
    const inbox = path.join(dir, "inbox");
    const modDataBin = path.join(dir, "save", "global_mod_data.bin");
    const { log, warns, errors } = makeLogger();
    fs.mkdirSync(stateDir, { recursive: true });
    fs.mkdirSync(inbox, { recursive: true });

    const reqTampered = { ...goodOrder, orderId: "ord-tampered" };
    const reqEmptyIdx = { ...goodOrder, orderId: "ord-empty-idx" };
    const reqBadJson = { ...goodOrder, orderId: "ord-bad-json" };
    const reqNoFileHash = { ...goodOrder, orderId: "ord-no-filehash" };
    const reqLegacyOk = { ...goodOrder, orderId: "ord-legacy-ok" };
    const reqMissingIdxBad = { ...goodOrder, orderId: "ord-noidx-bad" };
    const reqMissingIdxOk = { ...goodOrder, orderId: "ord-noidx-ok" };
    const different = { ...goodOrder, orderId: "ord-wrong-account" };
    fs.writeFileSync(path.join(inbox, "ord-wrong-account.json"), JSON.stringify({ ...different, payloadHash: payloadHash(different), createdAt: 5 }) + "\n");

    fs.writeFileSync(
      path.join(stateDir, "orders.json"),
      JSON.stringify({
        "ord-tampered": { hash: payloadHash(reqTampered), at: 1, outcome: "deposited", settledAt: 2, epoch: E1, seq: 1, txId: `${E1}:1` },
        "ord-empty-idx": { hash: "", at: 1, outcome: "deposited", settledAt: 2, epoch: E1, seq: 2, txId: `${E1}:2` },
        "ord-bad-json": { hash: payloadHash(reqBadJson), at: 1, outcome: "failed", settledAt: 2, epoch: E1, seq: 3, reason: "daily_cap" },
        "ord-no-filehash": { hash: payloadHash(reqNoFileHash), at: 1, outcome: "deposited", settledAt: 2, epoch: E1, seq: 4, txId: `${E1}:4` },
        "ord-legacy-ok": { hash: payloadHash(reqLegacyOk), at: 1, outcome: "deposited", settledAt: 2, epoch: E1, seq: 5, txId: `${E1}:5` },
      }),
    );

    // 1) Tampered amount (hash mismatches index)
    const tamperedContent = { ...reqTampered, amount: 999, points: 1998 };
    fs.writeFileSync(path.join(inbox, "ord-tampered.json"), JSON.stringify({ ...tamperedContent, payloadHash: payloadHash(tamperedContent) }) + "\n");
    // 2) Index has empty hash -> cannot verify lingering file
    fs.writeFileSync(path.join(inbox, "ord-empty-idx.json"), JSON.stringify({ ...reqEmptyIdx, payloadHash: payloadHash(reqEmptyIdx) }) + "\n");
    // 3) Corrupt JSON lingering file
    fs.writeFileSync(path.join(inbox, "ord-bad-json.json"), "{not-valid-json");
    // 4) Lingering file missing embedded payloadHash field -> cannot verify embedded payloadHash
    fs.writeFileSync(path.join(inbox, "ord-no-filehash.json"), JSON.stringify(reqNoFileHash) + "\n");
    // 5) Real legacy v0.1 inbox file (no source/sourceName, has embedded payloadHash matching index) -> verified!
    fs.writeFileSync(path.join(inbox, "ord-legacy-ok.json"), JSON.stringify({ ...reqLegacyOk, payloadHash: payloadHash(reqLegacyOk), createdAt: 1 }) + "\n");
    // 6) Missing index + tombstone present, but inbox file lacks embedded payloadHash -> cannot verify
    fs.writeFileSync(path.join(inbox, "ord-noidx-bad.json"), JSON.stringify(reqMissingIdxBad) + "\n");
    // 7) Missing index + tombstone present, inbox file carries self-consistent payloadHash matching tombstone -> verified!
    fs.writeFileSync(path.join(inbox, "ord-noidx-ok.json"), JSON.stringify({ ...reqMissingIdxOk, payloadHash: payloadHash(reqMissingIdxOk), createdAt: 5 }) + "\n");

    writeEvents(dir, "events-20261213.json", [
      { type: "file.header", schemaVersion: 1, realmId: "realm-a", epoch: E1, ts: 1 },
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, ts: 2 },
      catConfig(E1, 0),
    ]);
    const store = new EventStore({ economyDir: dir, stateDir, log });
    store.poll();
    const orders = new Orders({ inboxDir: inbox, stateDir, store, accounts: accountsStub, log });
    orders.loadIndex();
    // Keep ord-noidx-ok out of index before sweep to test missing-index settlement path
    // (reconcileInboxIndex already recovered ord-noidx-ok; remove it from orders.json and reload a bare file)
    const rawIdx = JSON.parse(fs.readFileSync(path.join(stateDir, "orders.json"), "utf8")) as Record<string, unknown>;
    delete rawIdx["ord-noidx-ok"];
    fs.writeFileSync(path.join(stateDir, "orders.json"), JSON.stringify(rawIdx));
    const ordersClean = new Orders({ inboxDir: inbox, stateDir, store, accounts: accountsStub, log });
    // Load index before ord-noidx-ok exists, then place it to simulate post-start missing index
    fs.unlinkSync(path.join(inbox, "ord-noidx-ok.json"));
    ordersClean.loadIndex();
    fs.writeFileSync(path.join(inbox, "ord-noidx-ok.json"), JSON.stringify({ ...reqMissingIdxOk, payloadHash: payloadHash(reqMissingIdxOk), createdAt: 5 }) + "\n");

    writeBin(modDataBin, { realmId: "realm-a", epoch: E1, seq: 10, loadedSeq: 0, history: {}, archive: {} }, {
      tombstones: {
        "ord-wrong-account": { status: "deposited", epoch: E1, seq: 7, ts: 7, txId: `${E1}:7`, username: "bob", currency: "cat", amount: 100 },
        "ord-noidx-bad": { status: "deposited", epoch: E1, seq: 8, ts: 8, txId: `${E1}:8`, username: "alice", currency: "cat", amount: 100 },
        "ord-noidx-ok": { status: "deposited", epoch: E1, seq: 9, ts: 9, txId: `${E1}:9`, username: "alice", currency: "cat", amount: 100 },
      },
    });
    const poller = new ModDataPoller({
      modDataBin,
      modDataTag: "MinidoracatEconomy",
      economyDir: dir,
      expectedRealmId: () => store.authoritativeRealmId,
      onSettled: (snap) => {
        store.setDurable(snap.watermark, { history: snap.history });
        ordersClean.setBinSnapshot(snap);
      },
      log,
    });
    poller.poll();
    poller.poll();

    assert.equal(ordersClean.sweep(), 2, "only ord-legacy-ok and ord-noidx-ok should be deleted");
    assert.equal(ordersClean.status("ord-wrong-account").durable, false);
    assert.equal(fs.existsSync(path.join(inbox, "ord-wrong-account.json")), true);
    const restarted = new Orders({ inboxDir: inbox, stateDir, store, accounts: accountsStub, log });
    restarted.loadIndex();
    assert.equal(restarted.status("ord-wrong-account").held, true, "conflict survives without a terminal outcome or live bin");
    assert.equal(fs.existsSync(path.join(inbox, "ord-tampered.json")), true, "tampered lingering file must stay");
    assert.equal(fs.existsSync(path.join(inbox, "ord-empty-idx.json")), true, "empty-hash index lingering file must stay");
    assert.equal(fs.existsSync(path.join(inbox, "ord-bad-json.json")), true, "corrupt lingering file must stay");
    assert.equal(fs.existsSync(path.join(inbox, "ord-no-filehash.json")), true, "lingering file without embedded payloadHash must stay");
    assert.equal(fs.existsSync(path.join(inbox, "ord-noidx-bad.json")), true, "unhashed missing-index file must stay");
    assert.equal(fs.existsSync(path.join(inbox, "ord-legacy-ok.json")), false, "verified legacy inbox file removed");
    assert.equal(fs.existsSync(path.join(inbox, "ord-noidx-ok.json")), false, "verified self-hashed missing-index file removed");
    for (const id of ["ord-empty-idx", "ord-bad-json", "ord-no-filehash", "ord-noidx-bad"]) {
      assert.ok(warns.some(m => m.includes(id)), `unverifiable ${id} must log a warning`);
    }
    for (const id of ["ord-tampered", "ord-wrong-account"]) {
      assert.ok(errors.some(m => m.includes(id)), `conflicting ${id} must log an error`);
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("default mod_storage inbox root settles an order end to end", () => {
  const root = tmpdir("eco-default-root-");
  try {
    const zomboid = path.join(root, "Zomboid");
    const cfg = resolveConfig({ ZOMBOID_DIR: zomboid, COMPANION_STATE_DIR: path.join(root, "state") });
    assert.equal(cfg.economyDir, path.join(zomboid, "mod_storage", "minidoracateconomyfor42", "MinidoracatEconomy"));
    const guard = createStorageGuard(cfg);
    const { log } = makeLogger();

    fs.mkdirSync(cfg.economyDir, { recursive: true });
    writeEvents(cfg.economyDir, "events-20261213.json", [
      { type: "file.header", schemaVersion: 1, realmId: "realm-legacy", epoch: E1, ts: 1 },
      { type: "server.started", realmId: "realm-legacy", epoch: E1, seq: 0, loadedSeq: 0, ts: 2 },
      catConfig(E1, 0, "realm-legacy"),
    ]);

    const store = new EventStore({ economyDir: cfg.economyDir, stateDir: cfg.stateDir, storageGuard: guard, log });
    const orders = new Orders({
      inboxDir: path.join(cfg.economyDir, "inbox"),
      stateDir: cfg.stateDir,
      economyDir: cfg.economyDir,
      storageGuard: guard,
      store,
      accounts: accountsStub,
      log,
    });
    orders.loadIndex();
    store.poll();
    assert.equal(orders.create(goodOrder).status, 202);
    const inboxFile = path.join(cfg.economyDir, "inbox", "ord-1.json");
    assert.equal(fs.existsSync(inboxFile), true);

    writeBin(cfg.modDataBin, { realmId: "realm-legacy", epoch: E1, seq: 1, loadedSeq: 0, history: {} }, {
      tombstones: {
        "ord-1": { status: "deposited", epoch: E1, seq: 1, ts: 5, txId: `${E1}:1`, username: "alice", currency: "cat", amount: 100 },
      },
    });
    const poller = new ModDataPoller({
      modDataBin: cfg.modDataBin,
      modDataTag: cfg.modDataTag,
      economyDir: cfg.economyDir,
      storageGuard: guard,
      expectedRealmId: () => store.authoritativeRealmId,
      onSettled: (snap) => {
        store.setDurable(snap.watermark, { history: snap.history });
        orders.setBinSnapshot(snap);
      },
      log,
    });
    assert.equal(poller.poll(), false);
    assert.equal(orders.sweep(), 0);
    assert.equal(poller.poll(), true);
    assert.equal(orders.sweep(), 1);
    assert.equal(fs.existsSync(inboxFile), false);
    assert.equal(orders.status("ord-1").status, "deposited");
    assert.equal(orders.status("ord-1").durable, true);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

// ============================================================================
// 6. Historical reserved-name orderIds: visible when settled, startup refused
//    when open or present on disk, new reserved-name orders still refused
// ============================================================================

test("reserved-name legacy orders: settled history stays visible; open entry or disk file aborts startup; new orders rejected", async (t) => {
  const dir = tmpdir("eco-reserved-hist-");
  try {
    const stateDir = path.join(dir, "state");
    const inbox = path.join(dir, "inbox");
    fs.mkdirSync(stateDir, { recursive: true });
    fs.mkdirSync(inbox, { recursive: true });
    const { log, errors } = makeLogger();
    const store = new EventStore({ economyDir: dir, stateDir, log });
    writeEvents(dir, "events-20261213.json", [
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, ts: 1 },
      catConfig(E1, 0),
    ]);
    store.poll();

    // Case A: settled historical reserved-name ID ("CON") with NO inbox file -> allowed & visible, NOT hidden!
    const conReq = { ...goodOrder, orderId: "CON" };
    const settledIndex = JSON.stringify({
      CON: { hash: payloadHash(conReq), at: 100, outcome: "deposited", settledAt: 200, epoch: E1, seq: 1, txId: `${E1}:1` },
    });
    fs.writeFileSync(path.join(stateDir, "orders.json"), settledIndex);

    const orders = new Orders({ inboxDir: inbox, stateDir, store, accounts: accountsStub, log });
    orders.loadIndex();
    assert.equal(orders.status("CON").status, "deposited");
    assert.equal(orders.status("CON").durable, true);

    const http = await startHttp(store, orders);
    try {
      const getCon = await http.get("/orders/CON");
      assert.equal(getCon.status, 200, "historical settled CON must not be hidden");
      assert.equal(getCon.body.status, "deposited");
      assert.equal(getCon.body.durable, true);

      // Resend same payload -> 200 duplicate (no disk write); different payload -> 409 conflict
      const dupCon = await http.post("/orders", conReq);
      assert.equal(dupCon.status, 200);
      assert.equal(dupCon.body.duplicate, true);
      const diffCon = await http.post("/orders", { ...conReq, amount: 50, points: 100 });
      assert.equal(diffCon.status, 409);
      assert.equal(diffCon.body.error, "order_conflict");

      // Brand-new reserved-name order ("PRN") is still rejected with 400
      const newPrn = await http.post("/orders", { ...goodOrder, orderId: "PRN" });
      assert.equal(newPrn.status, 400);
      assert.equal(newPrn.body.error, "invalid_orderId");
      assert.equal((await http.get("/orders/PRN")).status, 400);
    } finally {
      http.close();
    }

    // Case B: unsettled (open) reserved-name entry in orders.json -> loadIndex() MUST fail closed & throw!
    const openIndex = JSON.stringify({ CON: { hash: payloadHash(conReq), at: 100 } });
    fs.writeFileSync(path.join(stateDir, "orders.json"), openIndex);
    const ordersOpen = new Orders({ inboxDir: inbox, stateDir, store, accounts: accountsStub, log });
    assert.throws(() => ordersOpen.loadIndex(), /reserved-name legacy order/);
    assert.equal(fs.readFileSync(path.join(stateDir, "orders.json"), "utf8"), openIndex, "orders.json untouched");
    assert.equal(ordersOpen.create(goodOrder).status, 503);
    assert.equal(ordersOpen.sweep(), 0);
    assert.ok(errors.some((e) => e.includes("CON")));

    // Case C: reserved-name inbox file present on disk (e.g. Linux CON.json) -> loadIndex() MUST fail closed & throw!
    fs.writeFileSync(path.join(stateDir, "orders.json"), settledIndex);
    const origReaddir = fs.readdirSync;
    t.mock.method(fs, "readdirSync", ((p: fs.PathLike, ...rest: unknown[]) => {
      if (path.resolve(String(p)) === path.resolve(inbox)) {
        return ["CON.json", "ord-normal.json"];
      }
      return (origReaddir as (...args: unknown[]) => unknown)(p, ...rest);
    }) as typeof fs.readdirSync);

    const ordersDisk = new Orders({ inboxDir: inbox, stateDir, store, accounts: accountsStub, log });
    assert.throws(() => ordersDisk.loadIndex(), /CON\.json/);
    assert.equal(ordersDisk.create(goodOrder).status, 503);
    assert.equal(ordersDisk.sweep(), 0);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// ============================================================================
// 7. durable.ts: stat fast-path skips full read/hash for unchanged files,
//    while preserving same-length replacement, two-poll stability & pending retry
// ============================================================================

test("durable: unchanged settled bin skips full read/hash via stat; preserves same-length replacement, two-poll stability, and pending retry", (t) => {
  const dir = tmpdir("eco-durable-stat-");
  try {
    const modDataBin = path.join(dir, "save", "global_mod_data.bin");
    const { log } = makeLogger();
    let now = Date.now();
    let failDurableRename = true;

    const poller = new ModDataPoller({
      modDataBin,
      modDataTag: "MinidoracatEconomy",
      economyDir: dir,
      log,
      now: () => now,
      statTrustAgeMs: 2000,
    });

    const bytesA = encodeGlobalModData(253, new Map([["MinidoracatEconomy", {
      schemaVersion: 1,
      meta: { realmId: "realm-a", epoch: E1, seq: 5, loadedSeq: 0, history: {} },
      exchange: { tombstones: {}, count: 0, daily: {} },
    }]]));
    const bytesB = encodeGlobalModData(253, new Map([["MinidoracatEconomy", {
      schemaVersion: 1,
      meta: { realmId: "realm-a", epoch: E1, seq: 6, loadedSeq: 0, history: {} },
      exchange: { tombstones: {}, count: 0, daily: {} },
    }]]));
    assert.equal(bytesA.length, bytesB.length, "precondition: identical byte length");
    fs.mkdirSync(path.dirname(modDataBin), { recursive: true });
    fs.writeFileSync(modDataBin, bytesA);

    let openCount = 0;
    let readCount = 0;
    const tmpWrites: Array<{ file: string; flag: unknown }> = [];
    const origOpen = fs.openSync;
    const origRead = fs.readSync;
    const origWrite = fs.writeFileSync;
    const origRename = fs.renameSync;
    t.mock.method(fs, "openSync", (...args: Parameters<typeof fs.openSync>) => {
      if (path.resolve(String(args[0])) === path.resolve(modDataBin)) openCount++;
      return origOpen(...args);
    });
    t.mock.method(fs, "readSync", (...args: Parameters<typeof fs.readSync>) => {
      readCount++;
      return origRead(...args);
    });
    t.mock.method(fs, "writeFileSync", (file: fs.PathOrFileDescriptor, data: string | NodeJS.ArrayBufferView, options?: fs.WriteFileOptions) => {
      const p = String(file);
      if (path.dirname(path.resolve(p)) === path.resolve(dir) && path.basename(p).startsWith("durable.json.")) {
        tmpWrites.push({ file: path.basename(p), flag: typeof options === "object" && options !== null ? options.flag : undefined });
      }
      return origWrite(file, data, options);
    });
    t.mock.method(fs, "renameSync", (from: fs.PathLike, to: fs.PathLike) => {
      if (failDurableRename && path.basename(String(to)) === "durable.json") {
        throw new Error("injected durable.json rename failure");
      }
      return origRename(from, to);
    });

    // 1) Two-poll stability still reads on poll 1 (stage) and poll 2 (settle)
    assert.equal(poller.poll(), false);
    assert.equal(openCount, 1);
    assert.equal(poller.poll(), true);
    assert.equal(openCount, 2);
    assert.equal(poller.state.durable?.seq, 5);
    assert.ok(poller.state.pending !== null, "transient publish rename failure retains pending");
    assert.equal(fs.readdirSync(dir).filter((n) => n.endsWith(".tmp")).length, 0, "failed publish leaves no leftover temp file");
    assert.equal(fs.existsSync(path.join(dir, "durable.json.tmp")), false, "never uses fixed durable.json.tmp");
    assert.equal(tmpWrites.length, 1);
    assert.notEqual(tmpWrites[0]?.file, "durable.json.tmp", "temp file must be randomized");
    assert.equal(tmpWrites[0]?.flag, "wx", "temp file must be created exclusively with flag wx");

    // 2) Advance past racy window (2500ms): first post-racy verification promotes verifiedAt,
    //    then all subsequent unchanged polls do ZERO openSync/readSync!
    now += 2500;
    assert.equal(poller.poll(), false);
    assert.equal(openCount, 3, "one post-racy confirmation verifies no in-quantum overwrite happened");
    const readsAfterConfirm = readCount;

    // Clear transient rename failure: pending retry succeeds on the stat-only fast path with ZERO bin reads!
    failDurableRename = false;
    assert.equal(poller.poll(), false);
    assert.equal(openCount, 3, "stat fast-path must NOT open/read unchanged bin");
    assert.equal(readCount, readsAfterConfirm, "stat fast-path must NOT readSync unchanged bin");
    assert.equal(poller.state.pending, null, "pending publish retried and cleared");
    assert.equal(poller.state.published?.seq, 5);
    assert.equal(fs.existsSync(path.join(dir, "durable.json")), true);
    assert.equal(fs.readdirSync(dir).filter((n) => n.endsWith(".tmp")).length, 0);

    // Many more unchanged polls cost ZERO reads
    for (let i = 0; i < 5; i++) {
      now += 2000;
      assert.equal(poller.poll(), false);
    }
    assert.equal(openCount, 3);
    assert.equal(readCount, readsAfterConfirm);

    // 3) Same-length replacement even with mtime restored to the old value is STILL detected (ctimeNs changes)!
    const beforeReplace = fs.statSync(modDataBin);
    fs.writeFileSync(modDataBin, bytesB);
    fs.utimesSync(modDataBin, beforeReplace.atime, beforeReplace.mtime);

    // Must still enforce two-poll stability on the replacement: first poll stages only, second settles
    assert.equal(poller.poll(), false, "first observation of same-length replacement must not settle immediately");
    assert.equal(poller.state.durable?.seq, 5);
    assert.equal(poller.poll(), true, "second observation of same-length replacement settles");
    assert.equal(poller.state.durable?.seq, 6);
    assert.equal(poller.state.published?.seq, 6);

    // 4) Same-length replacement inside the immediate racy window (within milliseconds of settle)
    const bytesC = encodeGlobalModData(253, new Map([["MinidoracatEconomy", {
      schemaVersion: 1,
      meta: { realmId: "realm-a", epoch: E1, seq: 7, loadedSeq: 0, history: {} },
      exchange: { tombstones: {}, count: 0, daily: {} },
    }]]));
    assert.equal(bytesC.length, bytesB.length);
    fs.writeFileSync(modDataBin, bytesC);
    assert.equal(poller.poll(), false, "racy same-length replacement detected and staged");
    assert.equal(poller.state.durable?.seq, 6);
    assert.equal(poller.poll(), true, "second poll settles seq=7");
    assert.equal(poller.state.durable?.seq, 7);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("ledger consistency without index/tombstone: superseded prior-epoch failure is not durable alongside newer durable deposit", async () => {
  const dir = tmpdir("eco-ledger-multi-");
  try {
    const stateDir = path.join(dir, "state");
    const inbox = path.join(dir, "inbox");
    const { log } = makeLogger();
    writeEvents(dir, "events-20261213.json", [
      { type: "file.header", schemaVersion: 1, realmId: "realm-a", epoch: E1, ts: 1 },
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, ts: 2 },
      catConfig(E1, 0),
      { type: "exchange.failed", realmId: "realm-a", epoch: E1, seq: 5, ts: 5, orderId: "ord-aged", reason: "daily_cap" },
      { type: "server.started", realmId: "realm-a", epoch: E2, seq: 5, loadedSeq: 5, ts: 10 },
      { type: "exchange.deposited", realmId: "realm-a", epoch: E2, seq: 6, ts: 11, orderId: "ord-aged", username: "alice", currency: "cat", amount: 100, txId: `${E2}:6` },
    ]);
    const store = new EventStore({ economyDir: dir, stateDir, log });
    store.poll();
    store.setDurable({ realmId: "realm-a", epoch: E2, seq: 6 }, { history: [{ epoch: E1, loadedSeq: 5 }] });
    const orders = new Orders({ inboxDir: inbox, stateDir, store, accounts: accountsStub, log });
    orders.loadIndex();

    const http = await startHttp(store, orders);
    try {
      const ledger = await http.get("/ledger?after=&limit=50");
      const evs = ledger.body.events as Array<Record<string, unknown>>;
      const oldFail = evs.find((e) => e.type === "exchange.failed" && e.orderId === "ord-aged");
      const newDep = evs.find((e) => e.type === "exchange.deposited" && e.orderId === "ord-aged");
      assert.equal(oldFail?.durable, false, "older superseded failed event must not report durable=true on /ledger");
      assert.equal(newDep?.durable, true, "authoritative deposited event reports durable=true");
    } finally {
      http.close();
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// ============================================================================
// 8. Sweep never swallows storageGuard; poller guards at entry;
//    publishPending uses randomized wx temp file with safe child path checks
// ============================================================================

test("I2/S2: Orders.sweep never swallows storageGuard failure during saveIndex or unlink phases", (t) => {
  const dir = tmpdir("eco-i2-sweep-");
  try {
    const stateDir = path.join(dir, "state");
    const inbox = path.join(dir, "inbox");
    const modDataBin = path.join(dir, "save", "global_mod_data.bin");
    const { log } = makeLogger();
    let guardError: string | null = null;
    const guard = (): void => {
      if (guardError !== null) throw new Error(guardError);
    };

    writeEvents(dir, "events-20261213.json", [
      { type: "file.header", schemaVersion: 1, realmId: "realm-a", epoch: E1, ts: 1 },
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, ts: 2 },
      catConfig(E1, 0),
    ]);
    const store = new EventStore({ economyDir: dir, stateDir, log });
    store.poll();
    const orders = new Orders({ inboxDir: inbox, stateDir, economyDir: dir, storageGuard: guard, store, accounts: accountsStub, log });
    assert.equal(orders.create({ ...goodOrder, orderId: "ord-1" }).status, 202);
    assert.equal(orders.create({ ...goodOrder, orderId: "ord-2" }).status, 202);

    writeBin(modDataBin, { realmId: "realm-a", epoch: E1, seq: 2, loadedSeq: 0, history: {}, archive: {} }, {
      tombstones: {
        "ord-1": { status: "deposited", epoch: E1, seq: 1, ts: 2, txId: `${E1}:1`, username: "alice", currency: "cat", amount: 100 },
        "ord-2": { status: "deposited", epoch: E1, seq: 2, ts: 3, txId: `${E1}:2`, username: "alice", currency: "cat", amount: 100 },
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
      log,
    });
    poller.poll();
    poller.poll();

    // Case 1: storageGuard trips inside saveIndex() during sweep -> must roll back AND rethrow (never swallow!)
    const origWrite = fs.writeFileSync;
    let tripBeforeSaveIndex = true;
    t.mock.method(fs, "writeFileSync", (file: fs.PathOrFileDescriptor, data: string | NodeJS.ArrayBufferView, options?: fs.WriteFileOptions) => {
      if (tripBeforeSaveIndex && path.basename(String(file)).startsWith("orders.json.")) {
        guardError = "MinidoracatEconomy.switch appeared during saveIndex";
        throw new Error(guardError);
      }
      return origWrite(file, data, options);
    });
    assert.throws(() => orders.sweep(), /MinidoracatEconomy\.switch appeared during saveIndex/);
    assert.equal(fs.existsSync(path.join(inbox, "ord-1.json")), true, "no inbox deleted when guard trips before saveIndex");
    assert.equal(fs.existsSync(path.join(inbox, "ord-2.json")), true);

    // Case 2: storageGuard trips right before unlinking inbox files (after saveIndex succeeded) -> must throw & stop!
    tripBeforeSaveIndex = false;
    guardError = null;
    const origRename = fs.renameSync;
    let tripAfterSaveIndex = true;
    t.mock.method(fs, "renameSync", (from: fs.PathLike, to: fs.PathLike) => {
      const res = origRename(from, to);
      if (tripAfterSaveIndex && path.basename(String(to)) === "orders.json") {
        tripAfterSaveIndex = false;
        guardError = "MinidoracatEconomy.switch appeared before unlink";
      }
      return res;
    });
    assert.throws(() => orders.sweep(), /MinidoracatEconomy\.switch appeared before unlink/);
    assert.equal(fs.existsSync(path.join(inbox, "ord-1.json")), true, "unlink aborted immediately when storageGuard failed");
    assert.equal(fs.existsSync(path.join(inbox, "ord-2.json")), true);

    // Once guard clears, sweep self-heals and deletes both verified lingering inbox files
    guardError = null;
    assert.equal(orders.sweep(), 2);
    assert.equal(fs.existsSync(path.join(inbox, "ord-1.json")), false);
    assert.equal(fs.existsSync(path.join(inbox, "ord-2.json")), false);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("I2/S2: ModDataPoller.poll guards at entry before reading .bin and publishPending uses safe randomized wx temp path", (t) => {
  const dir = tmpdir("eco-i2-durable-");
  try {
    const economyDir = path.join(dir, "economy");
    const modDataBin = path.join(dir, "save", "global_mod_data.bin");
    fs.mkdirSync(economyDir, { recursive: true });
    writeBin(modDataBin, { realmId: "realm-a", epoch: E1, seq: 5, loadedSeq: 0, history: {} });

    const { log } = makeLogger();
    let guardBlocked = false;
    let settledCount = 0;
    const poller = new ModDataPoller({
      modDataBin,
      modDataTag: "MinidoracatEconomy",
      economyDir,
      storageGuard: () => {
        if (guardBlocked) throw new Error("MinidoracatEconomy.switch active");
      },
      onSettled: () => {
        settledCount++;
      },
      log,
    });

    let binOpens = 0;
    const origOpen = fs.openSync;
    t.mock.method(fs, "openSync", (...args: Parameters<typeof fs.openSync>) => {
      if (path.resolve(String(args[0])) === path.resolve(modDataBin)) binOpens++;
      return origOpen(...args);
    });

    // Stage first observation cleanly
    assert.equal(poller.poll(), false);
    assert.equal(binOpens, 1);

    // Activate guard: poll MUST fail at entry without opening .bin, advancing durable, or invoking onSettled
    guardBlocked = true;
    assert.throws(() => poller.poll(), /MinidoracatEconomy\.switch active/);
    assert.equal(binOpens, 1, "guarded poll must not read .bin");
    assert.equal(settledCount, 0, "guarded poll must not advance or invoke onSettled");
    assert.equal(poller.state.durable, null);
    assert.equal(fs.existsSync(path.join(economyDir, "durable.json")), false);

    // Clear guard: prior observation was cleared by the guard fault, so 2 fresh clean polls are required
    guardBlocked = false;
    assert.equal(poller.poll(), false, "first clean poll after guard clears only stages");
    assert.equal(settledCount, 0);
    assert.equal(poller.poll(), true, "second clean poll settles and publishes");
    assert.equal(settledCount, 1);
    assert.equal(fs.existsSync(path.join(economyDir, "durable.json")), true);
    assert.equal(fs.existsSync(path.join(economyDir, "durable.json.tmp")), false, "no fixed durable.json.tmp left");
    assert.equal(fs.readdirSync(economyDir).filter((n) => n.endsWith(".tmp")).length, 0);

    // Pre-existing durable.json.tmp does not interfere and is never overwritten by publishPending
    const fixedTmp = path.join(economyDir, "durable.json.tmp");
    fs.writeFileSync(fixedTmp, "untouched-marker\n");
    writeBin(modDataBin, { realmId: "realm-a", epoch: E1, seq: 6, loadedSeq: 0, history: {} });
    assert.equal(poller.poll(), false);
    assert.equal(poller.poll(), true);
    assert.equal(poller.state.published?.seq, 6);
    assert.equal(fs.readFileSync(fixedTmp, "utf8"), "untouched-marker\n", "publishPending must not touch fixed durable.json.tmp");
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
