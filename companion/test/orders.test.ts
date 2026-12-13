import { test } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { encodeGlobalModData, type LuaTable } from "../src/bin.ts";
import { ModDataPoller } from "../src/durable.ts";
import { EventStore, type Logger } from "../src/events.ts";
import { Orders, payloadHash } from "../src/orders.ts";
import crypto from "node:crypto";
import { BODY_MAX_BYTES, createServer, sign, type AccountSource, type WatermarkState } from "../src/server.ts";
import type { AccountRecord } from "../src/accounts.ts";

const silent: Logger = { info() {}, warn() {}, error() {} };
const noWatermark = (): WatermarkState => ({ durable: null, mtime: null, parsedAt: null, error: null, sizeBytes: null });

function tmpdir(): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), "eco-orders-"));
}

function writeLines(dir: string, name: string, lines: string[]): void {
  fs.appendFileSync(path.join(dir, name), lines.join("\r\n") + "\r\n");
}

const E1 = "1000";
const catConfig = (rateVersion: number, pointsPerCoin: number, enabled = true) => ({
  type: "exchange.config", epoch: E1, seq: 0, ts: 1,
  currencies: [
    { id: "survivor", enabled: true, marketUnit: true, balanceMax: 10000000, exchange: null },
    { id: "cat", enabled, marketUnit: false, balanceMax: 10000000, exchange: { pointsPerCoin, perOrderMin: 10, perOrderMax: 5000, perAccountDaily: 5000, serverDaily: 50000, rateVersion } },
  ],
});

const alice: AccountRecord = { username: "alice", steamid: "76561198000000001", lastConnection: null, characters: [] };
const accounts: AccountSource = {
  refreshedAt: 0,
  stats: () => ({}),
  forSteam: (id) => (id === alice.steamid ? [alice] : []),
  forUsername: () => null,
};

function setup(): { dir: string; store: EventStore; orders: Orders; inbox: string } {
  const dir = tmpdir();
  const store = new EventStore({ economyDir: dir, stateDir: path.join(dir, "state"), log: silent });
  const inbox = path.join(dir, "inbox");
  const orders = new Orders({ inboxDir: inbox, stateDir: path.join(dir, "state"), store, accounts, log: silent });
  return { dir, store, orders, inbox };
}

const good = { orderId: "ord-1", steamId64: alice.steamid, username: "alice", currency: "cat", points: 200, amount: 100, rateSnapshot: 2, rateVersion: 1 };

test("orders: projection, validation, inbox write, idempotency", () => {
  const { dir, store, orders, inbox } = setup();
  assert.equal(orders.currencies(), null, "no config yet");
  assert.equal(orders.create(good).status, 503, "no config -> unavailable");

  writeLines(dir, "events-20260908.json", [
    JSON.stringify({ type: "file.header", epoch: E1, realmId: "r", startedSeq: 0 }),
    JSON.stringify({ type: "server.started", epoch: E1, seq: 0, loadedSeq: 0, realmId: "r", ts: 1 }),
    JSON.stringify(catConfig(1, 2)),
  ]);
  store.poll();
  const cur = orders.currencies();
  assert.ok(cur !== null);
  assert.equal(cur.length, 2);
  assert.equal(cur[0]?.exchange, null, "survivor is not exchangeable");
  assert.deepEqual(cur[1]?.exchange, { pointsPerCoin: 2, perOrderMin: 10, perOrderMax: 5000, perAccountDaily: 5000, serverDaily: 50000, rateVersion: 1 });

  // refusals, each without touching the inbox
  assert.equal(orders.create("nope").status, 400);
  assert.equal(orders.create({ ...good, orderId: "bad id!" }).body.error, "invalid_orderId");
  assert.equal(orders.create({ ...good, steamId64: "x" }).body.error, "invalid_steamId64");
  assert.equal(orders.create({ ...good, username: "bob" }).status, 403, "username not bound to the steam id");
  assert.equal(orders.create({ ...good, currency: "gold" }).body.error, "unknown_currency");
  assert.equal(orders.create({ ...good, currency: "survivor" }).body.error, "unknown_currency", "not exchangeable counts as unknown");
  const stale = orders.create({ ...good, rateVersion: 7 });
  assert.equal(stale.status, 409);
  assert.equal(stale.body.error, "rate_changed");
  assert.ok(Array.isArray(stale.body.currencies), "the current projection travels with rate_changed");
  assert.equal(orders.create({ ...good, rateSnapshot: 3 }).body.error, "rate_changed");
  assert.equal(orders.create({ ...good, amount: 99 }).body.error, "amount_mismatch");
  assert.equal(orders.create({ ...good, points: 10, amount: 5 }).body.error, "order_range");
  assert.equal(orders.create({ ...good, points: 1.5, amount: 0 }).body.error, "invalid_amount");
  assert.equal(fs.existsSync(inbox), false, "nothing was written");

  // the good one
  const ok = orders.create(good);
  assert.equal(ok.status, 202);
  assert.equal(ok.body.status, "pending");
  const file = path.join(inbox, "ord-1.json");
  assert.ok(fs.existsSync(file));
  assert.equal(fs.readdirSync(inbox).filter((n) => n.endsWith(".tmp")).length, 0, "no tmp left behind");
  const written: unknown = JSON.parse(fs.readFileSync(file, "utf8"));
  assert.ok(typeof written === "object" && written !== null);
  const rec = written as Record<string, unknown>;
  assert.equal(rec.orderId, "ord-1");
  assert.equal(rec.username, "alice");
  assert.equal(rec.amount, 100);
  assert.equal(rec.rateSnapshot, 2);
  assert.equal(typeof rec.payloadHash, "string");
  assert.equal(orders.status("ord-1").status, "pending");

  // resend: same payload -> same answer, another payload -> conflict
  const again = orders.create(good);
  assert.equal(again.status, 202);
  assert.equal(again.body.duplicate, true);
  assert.equal(orders.create({ ...good, amount: 50, points: 100 }).body.error, "order_conflict");
  assert.equal(fs.readdirSync(inbox).length, 1);

  // the index survives a restart of the companion
  const orders2 = new Orders({ inboxDir: inbox, stateDir: path.join(dir, "state"), store, accounts, log: silent });
  orders2.loadIndex();
  assert.equal(orders2.create({ ...good, amount: 50, points: 100 }).body.error, "order_conflict", "the persisted index still knows the order");
});

test("orders: an optional source and its display name", () => {
  const { dir, store, orders, inbox } = setup();
  writeLines(dir, "events-20260908.json", [
    JSON.stringify({ type: "file.header", epoch: E1, realmId: "r", startedSeq: 0 }),
    JSON.stringify({ type: "server.started", epoch: E1, seq: 0, loadedSeq: 0, realmId: "r", ts: 1 }),
    JSON.stringify(catConfig(1, 2)),
  ]);
  store.poll();

  // an order without the new fields hashes exactly as the fields-free algorithm did, so a
  // caller resending an order it created before this change is not told it conflicts
  const req = good as Parameters<typeof payloadHash>[0];
  const legacy = [good.orderId, good.steamId64, good.username, good.currency, good.points, good.amount, good.rateSnapshot, good.rateVersion].join("\n");
  assert.equal(payloadHash(req), crypto.createHash("sha256").update(legacy).digest("hex"));
  assert.notEqual(payloadHash({ ...req, source: "discord" }), payloadHash(req), "naming the source is part of the payload");

  // refusals: every one is a 400 and writes nothing
  const qq = { ...good, orderId: "qq-1", source: "qq", sourceName: "QQ 機器人" };
  for (const source of ["QQ", "q_q", "", "1qq", "abcdefghijklmnopq", 7, null]) {
    assert.equal(orders.create({ ...qq, source }).body.error, "invalid_source", `source ${JSON.stringify(source)}`);
  }
  for (const sourceName of ["", "a\nb", "a\u2028b", " QQ", "QQ ", "x".repeat(33), 5, null]) {
    assert.equal(orders.create({ ...qq, sourceName }).body.error, "invalid_source", `name ${JSON.stringify(sourceName)}`);
  }
  const noPrefix = orders.create({ ...qq, orderId: "ord-9" });
  assert.equal(noPrefix.body.error, "invalid_orderId", "another source must prefix its order ids with <source>-");
  assert.equal(noPrefix.body.expectedPrefix, "qq-");
  assert.equal(fs.existsSync(inbox), false, "nothing was written");

  // a server older than sources books every order as Discord's: a named source waits for one that does not
  assert.equal(orders.sourcesSupported(), false);
  assert.equal(orders.create(qq).body.error, "source_unsupported");
  assert.equal(orders.create({ ...good, orderId: "ord-5", sourceName: "Watchcord" }).body.error, "source_unsupported", "a name alone needs the newer server too");
  assert.equal(fs.existsSync(inbox), false, "nothing was written for the old server");
  writeLines(dir, "events-20260908.json", [JSON.stringify({ ...catConfig(1, 2), sources: true })]);
  store.poll();
  assert.equal(orders.sourcesSupported(), true);

  // half of a surrogate pair would be an escape the game cannot read back: refused, while a whole
  // pair counts its two units like any other name
  assert.equal(orders.create({ ...qq, sourceName: "x".repeat(31) + "\ud83d" }).body.error, "invalid_source");
  assert.equal(orders.create({ ...qq, sourceName: "\udc00QQ" }).body.error, "invalid_source");
  assert.equal(orders.create({ ...qq, orderId: "qq-2", sourceName: "x".repeat(30) + "\u{1F600}" }).status, 202);

  // accepted: the file carries both fields; Discord may rename itself without a prefix
  assert.equal(orders.create({ ...qq, sourceName: "x".repeat(32) }).status, 202, "32 UTF-16 units is the limit");
  const rec = JSON.parse(fs.readFileSync(path.join(inbox, "qq-1.json"), "utf8")) as Record<string, unknown>;
  assert.equal(rec.source, "qq");
  assert.equal(rec.sourceName, "x".repeat(32));
  assert.equal(orders.create({ ...good, orderId: "ord-2", sourceName: "Watchcord" }).status, 202);
  assert.equal(orders.create({ ...good, orderId: "ord-3", source: "discord" }).status, 202, "naming discord needs no prefix");
  // a reason cut inside a surrogate pair keeps the file readable
  assert.equal(orders.create({ ...good, orderId: "ord-4", reason: "x".repeat(199) + "\u{1F600}" }).status, 202);
  const cut = JSON.parse(fs.readFileSync(path.join(inbox, "ord-4.json"), "utf8")) as Record<string, unknown>;
  assert.equal(cut.reason, "x".repeat(199) + "\uFFFD");
  const plain = JSON.parse(fs.readFileSync(path.join(inbox, "ord-2.json"), "utf8")) as Record<string, unknown>;
  assert.equal("source" in plain, false, "an absent source stays absent in the file");

  // a resend that adds, drops or renames the source is another payload
  assert.equal(orders.create({ ...qq, sourceName: "x".repeat(32) }).body.duplicate, true);
  assert.equal(orders.create({ ...qq, sourceName: "QQ" }).body.error, "order_conflict");
  assert.equal(orders.create({ ...good, orderId: "ord-2" }).body.error, "order_conflict");
  // a malformed resend of a known order is a conflict (do not refund), not the order it resembles
  // and not a plain refusal
  assert.equal(orders.create({ ...good, orderId: "ord-2", sourceName: "Watchcord", source: null }).body.error, "order_conflict");
  assert.equal(orders.create({ ...good, orderId: "ord-3", source: "discord", sourceName: null }).body.error, "order_conflict");
  assert.equal(orders.create({ ...good, orderId: "ord-3", source: "discord", sourceName: "" }).body.error, "order_conflict");
  assert.equal(orders.create({ ...good, orderId: "ord-2", sourceName: "Watchcord", username: "alice\ud800" }).body.error, "order_conflict");
  // the same shapes on an order nobody sent are plain refusals that write nothing
  assert.equal(orders.create({ ...good, orderId: "ord-9", username: "a\ud83d" }).body.error, "invalid_username");
  assert.equal(orders.create({ ...good, orderId: "ord-9", source: null }).body.error, "invalid_source");
  assert.equal(fs.existsSync(path.join(inbox, "ord-9.json")), false);
});

test("orders: an order the index lost and a login name with U+FFFD", () => {
  const dir = tmpdir();
  const store = new EventStore({ economyDir: dir, stateDir: path.join(dir, "state"), log: silent });
  const inbox = path.join(dir, "inbox");
  const replacement: AccountRecord = { username: "al\ufffdce", steamid: alice.steamid, lastConnection: null, characters: [] };
  const both: AccountSource = { ...accounts, forSteam: (id) => (id === alice.steamid ? [alice, replacement] : []) };
  const orders = new Orders({ inboxDir: inbox, stateDir: path.join(dir, "state"), store, accounts: both, log: silent });
  writeLines(dir, "events-20260908.json", [
    JSON.stringify({ type: "file.header", epoch: E1, realmId: "r", startedSeq: 0 }),
    JSON.stringify({ type: "server.started", epoch: E1, seq: 0, loadedSeq: 0, realmId: "r", ts: 1 }),
    JSON.stringify({ ...catConfig(1, 2), sources: true }),
  ]);
  store.poll();

  // hashed as UTF-8 a lone surrogate equals U+FFFD: the broken resend is the conflict, not a duplicate
  const fffd = { ...good, orderId: "ord-f", username: replacement.username };
  assert.equal(orders.create(fffd).status, 202);
  const broken = orders.create({ ...fffd, username: "al\ud800ce" });
  assert.equal(broken.status, 409);
  assert.equal(broken.body.error, "order_conflict");

  // the file reached the inbox but the index did not (a crash in between): GET knows it, so POST
  // never answers it as new, never writes over it and never says 400
  fs.writeFileSync(path.join(inbox, "ord-x.json"), JSON.stringify({ ...good, orderId: "ord-x" }) + "\n");
  assert.equal(orders.status("ord-x").status, "pending");
  const diff = orders.create({ ...good, orderId: "ord-x", amount: 50, points: 100 });
  assert.equal(diff.status, 409);
  assert.equal(diff.body.error, "order_conflict");
  const shape = orders.create({ ...good, orderId: "ord-x", source: null });
  assert.equal(shape.status, 409);
  assert.equal(shape.body.error, "order_conflict");
  const kept = JSON.parse(fs.readFileSync(path.join(inbox, "ord-x.json"), "utf8")) as Record<string, unknown>;
  assert.equal(kept.amount, 100, "the file is left as it was");

  // only the outcome is left (no index entry, no file): an order already paid is never taken again
  writeLines(dir, "events-20260908.json", [
    JSON.stringify({ type: "exchange.deposited", epoch: E1, seq: 3, ts: 2, orderId: "ord-y", username: "alice", currency: "cat", amount: 100, points: 200, txId: `${E1}:3` }),
  ]);
  store.poll();
  for (const resend of [{ ...good, orderId: "ord-y" }, { ...good, orderId: "ord-y", source: null }]) {
    const r = orders.create(resend);
    assert.equal(r.status, 409);
    assert.equal(r.body.error, "order_conflict");
  }
  assert.equal(fs.existsSync(path.join(inbox, "ord-y.json")), false, "no file for an order already paid");
});

test("orders: outcome events, durable sweep, rollback keeps the file", () => {
  const { dir, store, orders, inbox } = setup();
  writeLines(dir, "events-20260908.json", [
    JSON.stringify({ type: "file.header", epoch: E1, realmId: "r", startedSeq: 0 }),
    JSON.stringify({ type: "server.started", epoch: E1, seq: 0, loadedSeq: 0, realmId: "r", ts: 1 }),
    JSON.stringify(catConfig(1, 2)),
  ]);
  store.poll();
  assert.equal(orders.create(good).status, 202);
  assert.equal(orders.create({ ...good, orderId: "ord-2" }).status, 202);
  const f1 = path.join(inbox, "ord-1.json");
  const f2 = path.join(inbox, "ord-2.json");

  // Lua answers: ord-1 deposited at seq 5, ord-2 failed at seq 6
  writeLines(dir, "events-20260908.json", [
    JSON.stringify({ type: "exchange.deposited", epoch: E1, seq: 5, ts: 2, orderId: "ord-1", username: "alice", currency: "cat", amount: 100, points: 200, txId: `${E1}:5` }),
    JSON.stringify({ type: "exchange.failed", epoch: E1, seq: 6, ts: 3, orderId: "ord-2", reason: "daily_cap" }),
  ]);
  store.poll();
  let v = orders.status("ord-1");
  assert.equal(v.status, "deposited");
  assert.equal(v.durable, false);
  assert.equal(v.inbox, true);
  assert.equal(orders.status("ord-2").status, "failed");
  assert.equal(orders.sweep(), 0, "not durable yet: files stay");
  assert.ok(fs.existsSync(f1) && fs.existsSync(f2));

  // even if the event store already knows seq 5, an unsettled/unobserved .bin MUST NOT settle inbox files
  store.setDurable({ epoch: E1, seq: 5, realmId: "r" });
  assert.equal(orders.status("ord-1").durable, false, "event-only durability cannot settle an in-inbox order");
  assert.equal(orders.sweep(), 0, "no settled bin snapshot yet: files stay");
  assert.ok(fs.existsSync(f1) && fs.existsSync(f2));

  // realistic global_mod_data.bin carrying ord-1's ECExchange tombstone reaches seq 5
  const modDataBin = path.join(dir, "save", "global_mod_data.bin");
  fs.mkdirSync(path.dirname(modDataBin), { recursive: true });
  const economy: LuaTable = {
    schemaVersion: 1,
    meta: { realmId: "r", epoch: E1, seq: 5, loadedSeq: 0, history: {}, archive: {} },
    exchange: {
      tombstones: {
        "ord-1": { status: "deposited", epoch: E1, seq: 5, ts: 2, txId: `${E1}:5`, username: "alice", currency: "cat", amount: 100 },
      },
      count: 1,
      daily: {},
    },
  };
  fs.writeFileSync(modDataBin, encodeGlobalModData(253, new Map([["MinidoracatEconomy", economy]])));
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

  // first observation never settles
  assert.equal(poller.poll(), false, "first observation stages bin without settling");
  assert.equal(orders.status("ord-1").durable, false);
  assert.equal(orders.sweep(), 0, "unsettled first observation must not sweep");

  // second identical observation settles: ord-1 durable, ord-2 not
  assert.equal(poller.poll(), true, "second observation confirms settled bin");
  assert.equal(orders.sweep(), 1);
  assert.equal(fs.existsSync(f1), false, "durable outcome: file removed");
  assert.ok(fs.existsSync(f2), "failed at seq 6 is not durable yet");
  v = orders.status("ord-1");
  assert.equal(v.status, "deposited");
  assert.equal(v.durable, true);
  assert.equal(v.inbox, false);
  const resend = orders.create(good);
  assert.equal(resend.status, 200, "a resend after settlement answers with the outcome, never a new file");
  assert.equal(resend.body.status, "deposited");
  assert.equal(fs.existsSync(f1), false);

  // a crash before the save rolled ord-2's failure back: the outcome is void, the file stays
  const E2 = "2000";
  writeLines(dir, "events-20260908.json", [
    JSON.stringify({ type: "server.started", epoch: E2, seq: 5, loadedSeq: 5, realmId: "r", ts: 4 }),
    JSON.stringify(catConfig(1, 2)),
  ]);
  store.poll();
  v = orders.status("ord-2");
  assert.equal(v.status, "pending", "the rolled-back failure no longer counts");
  assert.equal(v.inbox, true);
  assert.equal(orders.sweep(), 0);
  assert.ok(fs.existsSync(f2), "Lua will replay the file after the restart");

  // the outcome left memory (index remembers it) -> still answered from the index
  const orders2 = new Orders({ inboxDir: inbox, stateDir: path.join(dir, "state"), store: { events: [], isDurable: () => false }, accounts, log: silent });
  orders2.loadIndex();
  const late = orders2.status("ord-1");
  assert.equal(late.status, "deposited");
  assert.equal(late.durable, true);
  assert.equal(orders2.status("nobody").status, "unknown");
});

test("http: /currencies, POST /orders, GET /orders/{id} with HMAC", async () => {
  const { dir, store, orders } = setup();
  writeLines(dir, "events-20260908.json", [
    JSON.stringify({ type: "file.header", epoch: E1, realmId: "r", startedSeq: 0 }),
    JSON.stringify({ type: "server.started", epoch: E1, seq: 0, loadedSeq: 0, realmId: "r", ts: 1 }),
    JSON.stringify(catConfig(1, 2)),
  ]);
  store.poll();
  const secret = "s3cret";
  const server = createServer({ config: { hmacSecret: secret, bind: "127.0.0.1" }, store, accounts, watermark: noWatermark, orders, log: silent });
  await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
  const address = server.address();
  assert.ok(address !== null && typeof address === "object");
  const port = address.port;
  const call = async (method: string, pathWithQuery: string, body = ""): Promise<{ status: number; body: Record<string, unknown> }> => {
    const ts = Math.floor(Date.now() / 1000);
    const headers: Record<string, string> = { "x-timestamp": String(ts), "x-signature": sign(secret, ts, method, pathWithQuery, body) };
    if (body !== "") headers["content-type"] = "application/json";
    const res = await fetch(`http://127.0.0.1:${port}${pathWithQuery}`, { method, headers, body: body === "" ? undefined : body });
    const parsed: unknown = await res.json();
    assert.ok(typeof parsed === "object" && parsed !== null);
    return { status: res.status, body: parsed as Record<string, unknown> };
  };
  try {
    const c = await call("GET", "/currencies");
    assert.equal(c.status, 200);
    assert.ok(Array.isArray(c.body.currencies) && c.body.currencies.length === 2);
    assert.equal(c.body.sources, false, "the projection says whether the server books named sources");
    const bad = await call("POST", "/orders", "{not json");
    assert.equal(bad.status, 400);
    const created = await call("POST", "/orders", JSON.stringify(good));
    assert.equal(created.status, 202);
    assert.equal(created.body.orderId, "ord-1");
    const st = await call("GET", "/orders/ord-1");
    assert.equal(st.status, 200);
    assert.equal(st.body.status, "pending");
    assert.equal((await call("GET", "/orders/nope")).status, 404);
    assert.equal((await call("GET", "/orders/bad%20id")).status, 400);
    const h = await call("GET", "/health");
    assert.deepEqual(h.body.orders, { inboxFiles: 1, indexed: 1 });
    const big = await call("POST", "/orders", JSON.stringify({ ...good, reason: "x".repeat(BODY_MAX_BYTES) }));
    assert.equal(big.status, 413, "an oversized body is refused before it is parsed");
    assert.equal(big.body.error, "body_too_large");
    // the cap is checked before the signature: an unsigned oversized body gets 413, not 401
    const unsigned = await fetch(`http://127.0.0.1:${port}/orders`, { method: "POST", body: "x".repeat(BODY_MAX_BYTES + 1) });
    assert.equal(unsigned.status, 413);
    await unsigned.arrayBuffer();
    const atCap = await call("POST", "/orders", "x".repeat(BODY_MAX_BYTES));
    assert.equal(atCap.status, 400, "a body of exactly the cap is read (and is not JSON)");
  } finally {
    server.close();
  }
});
