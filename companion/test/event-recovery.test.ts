import { test } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { encodeGlobalModData, type LuaTable } from "../src/bin.ts";
import { ModDataPoller } from "../src/durable.ts";
import { EventStore, type Logger } from "../src/events.ts";
import { createServer, type AccountSource, type WatermarkState } from "../src/server.ts";

const silent: Logger = { info() {}, warn() {}, error() {} };
const noWatermark = (): WatermarkState => ({ durable: null, mtime: null, parsedAt: null, error: null, sizeBytes: null });
const accountsStub: AccountSource = {
  refreshedAt: 0,
  stats: () => ({}),
  forSteam: () => [],
  forUsername: () => null,
};

const E1 = "1000";
const E2 = "2000";
const E3 = "3000";

function tmpdir(prefix = "eco-evrec-"): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

function writeEvents(dir: string, name: string, lines: unknown[], eol = "\n"): void {
  fs.mkdirSync(dir, { recursive: true });
  fs.appendFileSync(path.join(dir, name), lines.map((l) => JSON.stringify(l)).join(eol) + eol);
}

function catConfig(epoch: string, seq: number, rateVersion: number, realmId = "realm-a") {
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
          rateVersion,
        },
      },
    ],
  };
}

// ============================================================================
// 1. Cross-epoch durability evidence (review item 1)
// ============================================================================

test("durability: stream-adjacent server.started without startIndex or with skipped startIndex never proves prior epoch durable", () => {
  const dir = tmpdir("eco-dur-adj-");
  try {
    // Case A: legacy server.started without startIndex -> E2.loadedSeq rolls back seq > 2,
    // but does NOT prove E1:1..2 durable once watermark moves on (or without bin watermark).
    const dirA = path.join(dir, "legacy-no-index");
    writeEvents(dirA, "events-20261212.json", [
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, ts: 1 },
      { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 1, txId: `${E1}:1`, ts: 2 },
      { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 2, txId: `${E1}:2`, ts: 3 },
      { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 3, txId: `${E1}:3`, ts: 4 },
      { type: "server.started", realmId: "realm-a", epoch: E2, seq: 2, loadedSeq: 2, ts: 5 },
      { type: "tx.committed", realmId: "realm-a", epoch: E2, seq: 3, txId: `${E2}:3`, ts: 6 },
    ]);
    const storeA = new EventStore({ economyDir: dirA, stateDir: path.join(dirA, "state"), log: silent });
    storeA.poll();
    storeA.setDurable({ realmId: "realm-a", epoch: E2, seq: 3 });

    const pageA = storeA.ledger("", 20);
    assert.ok(pageA !== null);
    assert.equal(pageA.events.find((e) => e.txId === `${E1}:1`)?.durable, false, "no startIndex: E1:1 not proven durable");
    assert.equal(pageA.events.find((e) => e.txId === `${E1}:2`)?.durable, false, "no startIndex: E1:2 not proven durable");
    assert.equal(pageA.events.find((e) => e.txId === `${E1}:3`)?.rolledBack, true);
    assert.equal(pageA.events.find((e) => e.txId === `${E1}:3`)?.durable, false);
    assert.equal(pageA.events.find((e) => e.txId === `${E2}:3`)?.durable, true);

    // Explicit bin history later proves E1 up to seq 2
    storeA.setDurable({ realmId: "realm-a", epoch: E2, seq: 3 }, { history: [{ epoch: E1, loadedSeq: 2 }] });
    const pageA2 = storeA.ledger("", 20);
    assert.equal(pageA2?.events.find((e) => e.txId === `${E1}:2`)?.durable, true, "bin meta.history proves E1:2 durable");
    assert.equal(pageA2?.events.find((e) => e.txId === `${E1}:3`)?.durable, false);

    // Case B: skipped startIndex (1 -> 3, missing startIndex 2) must NEVER forge E1 durability
    const dirB = path.join(dir, "skipped-index");
    writeEvents(dirB, "events-20261212.json", [
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, startIndex: 1, ts: 1 },
      { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 5, txId: `${E1}:5`, ts: 2 },
    ]);
    // E2 (startIndex 2, loadedSeq 0, saved seq 10) rotated/lost -> only E3 (startIndex 3, loadedSeq 10) is seen
    writeEvents(dirB, "events-20261213.json", [
      { type: "server.started", realmId: "realm-a", epoch: E3, seq: 10, loadedSeq: 10, startIndex: 3, ts: 10 },
      { type: "tx.committed", realmId: "realm-a", epoch: E3, seq: 11, txId: `${E3}:11`, ts: 11 },
    ]);
    const storeB = new EventStore({ economyDir: dirB, stateDir: path.join(dirB, "state"), log: silent });
    storeB.poll();
    storeB.setDurable({ realmId: "realm-a", epoch: E3, seq: 11 });
    const txE1 = storeB.events.find((e) => e.txId === `${E1}:5`);
    assert.ok(txE1 !== undefined);
    assert.equal(storeB.isDurable(txE1), false, "gap 1 -> 3 cannot attribute E3.loadedSeq=10 to E1");

    // When settled bin meta.history reveals E1 crashed at loadedSeq=0, E1:5 becomes rolledBack
    storeB.setDurable({ realmId: "realm-a", epoch: E3, seq: 11 }, { history: [{ epoch: E1, loadedSeq: 0 }] });
    assert.equal(txE1.rolledBack, true);
    assert.equal(storeB.isDurable(txE1), false);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("durability: contiguous startIndex, epoch.rolledback, conflicts, and out-of-order starts", () => {
  const dir = tmpdir("eco-dur-proof-");
  try {
    // 1) Contiguous startIndex (1 -> 2) proves prior epoch durable, and later conflicting startIndex revokes it
    const dir1 = path.join(dir, "contiguous-and-conflict");
    writeEvents(dir1, "events-20261212.json", [
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, startIndex: 1, ts: 1 },
      { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 4, txId: `${E1}:4`, ts: 2 },
      { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 5, txId: `${E1}:5`, ts: 3 },
      { type: "server.started", realmId: "realm-a", epoch: E2, seq: 4, loadedSeq: 4, startIndex: 2, ts: 4 },
    ]);
    const store1 = new EventStore({ economyDir: dir1, stateDir: path.join(dir1, "state"), log: silent });
    store1.poll();
    const e1s4 = store1.events.find((e) => e.txId === `${E1}:4`)!;
    const e1s5 = store1.events.find((e) => e.txId === `${E1}:5`)!;
    assert.equal(store1.isDurable(e1s4), true, "contiguous startIndex 1 -> 2 proves E1:4 durable");
    assert.equal(e1s5.rolledBack, true);
    assert.equal(store1.isDurable(e1s5), false);

    // Another epoch claims the same startIndex=2 -> counter conflict immediately withdraws adjacency proof
    writeEvents(dir1, "events-20261212.json", [
      { type: "server.started", realmId: "realm-a", epoch: "2001", seq: 4, loadedSeq: 4, startIndex: 2, ts: 5 },
    ]);
    store1.poll();
    assert.equal(store1.isDurable(e1s4), false, "conflicting startIndex=2 must withdraw adjacency durability");

    // 2) Invalid startIndex (0) and conflicting same-epoch loadedSeq cannot prove durability
    const dir2 = path.join(dir, "invalid-startIndex");
    writeEvents(dir2, "events-20261212.json", [
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, startIndex: 1, ts: 1 },
      { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 2, txId: `${E1}:2`, ts: 2 },
      { type: "server.started", realmId: "realm-a", epoch: E2, seq: 2, loadedSeq: 2, startIndex: 0, ts: 3 },
      { type: "server.started", realmId: "realm-a", epoch: E2, seq: 2, loadedSeq: 2, startIndex: 2, ts: 4 },
    ]);
    const store2 = new EventStore({ economyDir: dir2, stateDir: path.join(dir2, "state"), log: silent });
    store2.poll();
    assert.equal(store2.isDurable(store2.events.find((e) => e.txId === `${E1}:2`)!), false, "invalid startIndex poisons startup evidence");

    // 3) Explicit same-realm epoch.rolledback vs foreign / realm-less epoch.rolledback vs conflicting bin history
    const dir3 = path.join(dir, "rollback-evidence");
    writeEvents(dir3, "events-20261212.json", [
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, ts: 1 },
      { type: "tx.committed", realmId: "realm-a", epoch: "900", seq: 3, txId: "900:3", ts: 2 },
      { type: "tx.committed", realmId: "realm-a", epoch: "900", seq: 4, txId: "900:4", ts: 3 },
      { type: "tx.committed", realmId: "realm-a", epoch: "901", seq: 2, txId: "901:2", ts: 4 },
      { type: "tx.committed", realmId: "realm-a", epoch: "902", seq: 2, txId: "902:2", ts: 5 },
      // Foreign epoch.rolledback ignored
      { type: "epoch.rolledback", realmId: "realm-foreign", crashedEpoch: "901", fromSeq: 3, ts: 6 },
      // Realm-less epoch.rolledback cannot grant durability (conservative rollback only)
      { type: "epoch.rolledback", crashedEpoch: "902", fromSeq: 3, ts: 7 },
      // Same-realm explicit epoch.rolledback proves cutoff=3 for epoch 900
      { type: "epoch.rolledback", realmId: "realm-a", crashedEpoch: "900", fromSeq: 4, ts: 8 },
    ]);
    const store3 = new EventStore({ economyDir: dir3, stateDir: path.join(dir3, "state"), log: silent });
    store3.poll();
    assert.equal(store3.isDurable(store3.events.find((e) => e.txId === "900:3")!), true, "same-realm epoch.rolledback proves <= fromSeq-1");
    assert.equal(store3.events.find((e) => e.txId === "900:4")?.rolledBack, true);
    assert.equal(store3.isDurable(store3.events.find((e) => e.txId === "900:4")!), false);
    assert.equal(store3.isDurable(store3.events.find((e) => e.txId === "901:2")!), false, "foreign epoch.rolledback must not prove durable");
    assert.equal(store3.isDurable(store3.events.find((e) => e.txId === "902:2")!), false, "realm-less epoch.rolledback must not prove durable");

    // Conflicting bin history (cutoff=1 vs epoch.rolledback cutoff=3) disables durability
    store3.setDurable({ realmId: "realm-a", epoch: E1, seq: 1 }, { history: [{ epoch: "900", loadedSeq: 1 }] });
    assert.equal(store3.isDurable(store3.events.find((e) => e.txId === "900:3")!), false, "conflicting cutoff evidence must fail closed");

    // Watermark exceeding proven cutoff on same epoch fails closed
    store3.setDurable({ realmId: "realm-a", epoch: "900", seq: 10 });
    assert.equal(store3.isDurable(store3.events.find((e) => e.txId === "900:3")!), false, "bin seq > rollback cutoff is contradictory");

    // 4) Out-of-order older startIndex arriving after newer startIndex does not rewind currentEpoch
    const dir4 = path.join(dir, "out-of-order");
    writeEvents(dir4, "events-20261212.json", [
      { type: "server.started", realmId: "realm-a", epoch: E2, seq: 5, loadedSeq: 5, startIndex: 2, ts: 20 },
      { type: "tx.committed", realmId: "realm-a", epoch: E2, seq: 6, txId: `${E2}:6`, ts: 21 },
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, startIndex: 1, ts: 10 },
      { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 5, txId: `${E1}:5`, ts: 11 },
      { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 6, txId: `${E1}:6`, ts: 12 },
    ]);
    const store4 = new EventStore({ economyDir: dir4, stateDir: path.join(dir4, "state"), log: silent });
    store4.poll();
    assert.equal(store4.currentEpoch, E2, "older startIndex must not rewind currentEpoch");
    assert.equal(store4.events.find((e) => e.txId === `${E2}:6`)?.rolledBack, false, "older startIndex must not roll back newer epoch");
    assert.equal(store4.isDurable(store4.events.find((e) => e.txId === `${E1}:5`)!), true);
    assert.equal(store4.events.find((e) => e.txId === `${E1}:6`)?.rolledBack, true);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// ============================================================================
// 2. Corrupt/unreadable checkpoint vs ENOENT & legacy checkpoint verification (review items 4, 5)
// ============================================================================

test("checkpoint: ENOENT starts fresh; corrupt/malformed/bad-hash/unreadable fails closed and preserves original file", () => {
  const dir = tmpdir("eco-cp-corrupt-");
  try {
    const economyDir = path.join(dir, "econ");
    writeEvents(economyDir, "events-20261213.json", [
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, startIndex: 1, ts: 1 },
      { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 1, txId: `${E1}:1`, ts: 2 },
    ]);

    // ENOENT (missing checkpoint) starts cleanly from scratch
    const freshState = path.join(dir, "state-fresh");
    const fresh = new EventStore({ economyDir, stateDir: freshState, log: silent });
    fresh.loadCheckpoint();
    assert.equal(fresh.checkpointError, null);
    assert.equal(fresh.poll(), 2);

    const corruptPayloads: { label: string; bytes: Buffer }[] = [
      { label: "truncated JSON", bytes: Buffer.from('{"file":"events-20261213.json"', "utf8") },
      { label: "invalid UTF-8", bytes: Buffer.from([0x7b, 0xff, 0x7d]) },
      { label: "array root", bytes: Buffer.from("[]", "utf8") },
      { label: "bad prefixSha256 format", bytes: Buffer.from(JSON.stringify({ file: "events-20261213.json", offset: 10, nextIndex: 1, currentEpoch: E1, loadedSeq: 0, realmId: "realm-a", prefixSha256: "not-a-sha" })) },
      { label: "non-null hash at offset 0", bytes: Buffer.from(JSON.stringify({ file: "events-20261213.json", offset: 0, nextIndex: 0, currentEpoch: null, loadedSeq: 0, realmId: null, prefixSha256: "a".repeat(64) })) },
      { label: "traversal file name", bytes: Buffer.from(JSON.stringify({ file: "../evil.json", offset: 10, nextIndex: 1, currentEpoch: E1, loadedSeq: 0, realmId: "realm-a" })) },
      { label: "empty file with positive offset", bytes: Buffer.from(JSON.stringify({ file: "", offset: 10, nextIndex: 1, currentEpoch: E1, loadedSeq: 0, realmId: "realm-a" })) },
      { label: "negative nextIndex", bytes: Buffer.from(JSON.stringify({ file: "events-20261213.json", offset: 0, nextIndex: -1, currentEpoch: E1, loadedSeq: 0, realmId: "realm-a" })) },
    ];

    for (let i = 0; i < corruptPayloads.length; i++) {
      const { label, bytes } = corruptPayloads[i]!;
      const stateDir = path.join(dir, `state-bad-${i}`);
      fs.mkdirSync(stateDir, { recursive: true });
      const cpPath = path.join(stateDir, "checkpoint.json");
      fs.writeFileSync(cpPath, bytes);

      const store = new EventStore({ economyDir, stateDir, log: silent });
      assert.throws(() => store.loadCheckpoint(), /checkpoint/, `${label}: loadCheckpoint must throw`);
      assert.ok(store.checkpointError !== null, `${label}: checkpointError recorded`);
      assert.deepEqual(fs.readFileSync(cpPath), bytes, `${label}: original file preserved untouched`);
      assert.throws(() => store.poll(), /checkpoint is invalid/, `${label}: poll refused`);
      assert.throws(() => store.saveCheckpoint(), /checkpoint is invalid/, `${label}: saveCheckpoint refused`);
      assert.throws(() => store.ledger("", 10), /checkpoint is invalid/, `${label}: ledger refused`);
      assert.deepEqual(fs.readFileSync(cpPath), bytes, `${label}: original file still untouched after refused calls`);
    }

    // Unreadable checkpoint (directory at checkpoint.json -> EISDIR, distinct from ENOENT)
    const dirState = path.join(dir, "state-eisdir");
    fs.mkdirSync(path.join(dirState, "checkpoint.json"), { recursive: true });
    const unreadable = new EventStore({ economyDir, stateDir: dirState, log: silent });
    assert.throws(() => unreadable.loadCheckpoint(), /checkpoint unreadable/);
    assert.throws(() => unreadable.poll(), /checkpoint is invalid/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("checkpoint: legacy checkpoint without hash refuses contradicting content and refuses older day file authority", () => {
  const dir = tmpdir("eco-cp-legacy-");
  try {
    // Helper to produce a valid legacy checkpoint (without prefixSha256)
    const makeBase = (sub: string) => {
      const root = path.join(dir, sub);
      const econ = path.join(root, "econ");
      const state = path.join(root, "state");
      writeEvents(econ, "events-20261212.json", [
        { type: "file.header", schemaVersion: 1, realmId: "realm-a", epoch: E1, startedSeq: 0, ts: 1 },
        { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, startIndex: 1, ts: 2 },
        catConfig(E1, 0, 1, "realm-a"),
      ]);
      writeEvents(econ, "events-20261213.json", [
        { type: "file.header", schemaVersion: 1, realmId: "realm-a", epoch: E1, startedSeq: 0, ts: 3 },
        { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 1, txId: `${E1}:1`, ts: 4 },
        { type: "exchange.failed", realmId: "realm-a", epoch: E1, seq: 2, ts: 5, orderId: "ord-AAAA", reason: "cap1" },
      ]);
      const s1 = new EventStore({ economyDir: econ, stateDir: state, log: silent });
      s1.poll();
      const cpPath = path.join(state, "checkpoint.json");
      const cp = JSON.parse(fs.readFileSync(cpPath, "utf8")) as Record<string, unknown>;
      delete cp.prefixSha256;
      const legacyText = JSON.stringify(cp);
      fs.writeFileSync(cpPath, legacyText);
      return { econ, state, cpPath, cp, legacyText, day2: path.join(econ, "events-20261213.json") };
    };

    // 1) Legacy cpFile replaced with foreign realm content (exact length & newline boundary) -> refused, original checkpoint preserved
    {
      const { econ, state, cpPath, cp, legacyText, day2 } = makeBase("foreign-realm");
      const targetLen = Number(cp.offset);
      const prefix = '{"type":"server.started","realmId":"realm-evil","epoch":"1000","seq":0,"loadedSeq":0,"pad":"';
      const suffix = '"}\n';
      const padLen = targetLen - Buffer.byteLength(prefix) - Buffer.byteLength(suffix);
      assert.ok(padLen >= 0);
      const replacement = prefix + "x".repeat(padLen) + suffix;
      assert.equal(Buffer.byteLength(replacement), targetLen);
      fs.writeFileSync(day2, replacement);
      const s = new EventStore({ economyDir: econ, stateDir: state, log: silent });
      assert.throws(() => s.loadCheckpoint(), /realmId/);
      assert.equal(fs.readFileSync(cpPath, "utf8"), legacyText);
      assert.throws(() => s.poll(), /checkpoint is invalid/);
    }

    // 2) Legacy cpFile replaced with contradicting epoch/loadedSeq (exact same offset & newline boundary) -> refused
    {
      const { econ, state, cpPath, cp, legacyText, day2 } = makeBase("wrong-epoch");
      const targetLen = Number(cp.offset);
      const prefix = '{"type":"server.started","realmId":"realm-a","epoch":"9999","seq":50,"loadedSeq":50,"pad":"';
      const suffix = '"}\n';
      const padLen = targetLen - Buffer.byteLength(prefix) - Buffer.byteLength(suffix);
      assert.ok(padLen >= 0);
      const replacement = prefix + "p".repeat(padLen) + suffix;
      assert.equal(Buffer.byteLength(replacement), targetLen);
      fs.writeFileSync(day2, replacement);
      const s = new EventStore({ economyDir: econ, stateDir: state, log: silent });
      assert.throws(() => s.loadCheckpoint(), /contradicts/);
      assert.equal(fs.readFileSync(cpPath, "utf8"), legacyText, "legacy checkpoint preserved untouched");
    }

    // 3) Legacy cpFile truncated (size < cpOffset) -> refused, NOT silently overwritten from zero
    {
      const { econ, state, cpPath, legacyText, day2 } = makeBase("truncated");
      fs.writeFileSync(day2, '{"type":"file.header","realmId":"realm-a","epoch":"1000"}\n');
      const s = new EventStore({ economyDir: econ, stateDir: state, log: silent });
      assert.throws(() => s.loadCheckpoint(), /contradicts .* size/);
      assert.equal(fs.readFileSync(cpPath, "utf8"), legacyText);
    }

    // 4) Legacy cpFile offset no longer ends on newline -> refused, original checkpoint preserved
    {
      const { econ, state, cpPath, cp, legacyText, day2 } = makeBase("broken-boundary");
      const orig = fs.readFileSync(day2);
      const mutated = Buffer.from(orig);
      mutated[Number(cp.offset) - 1] = 0x20; // replace '\n' with space
      fs.writeFileSync(day2, Buffer.concat([mutated, Buffer.from("\n")]));
      const s = new EventStore({ economyDir: econ, stateDir: state, log: silent });
      assert.throws(() => s.loadCheckpoint(), /line boundary/);
      assert.equal(fs.readFileSync(cpPath, "utf8"), legacyText);
    }

    // 5) Legacy cpFile has valid JSON/newline/realm/epoch, but event count exceeds checkpoint nextIndex (4) -> refused
    {
      const { econ, state, cpPath, cp, legacyText, day2 } = makeBase("count-exceeds");
      const targetLen = Number(cp.offset);
      const shortLine = '{"type":"x","realmId":"realm-a","epoch":"1000"}';
      const lines = [shortLine, shortLine, shortLine, shortLine]; // 4 lines = 192 bytes
      const prefix = lines.join("\n") + "\n";
      const padBase = '{"type":"x","realmId":"realm-a","epoch":"1000","p":"';
      const padTail = '"}\n';
      const rem = targetLen - Buffer.byteLength(prefix) - Buffer.byteLength(padBase) - Buffer.byteLength(padTail);
      assert.ok(rem >= 0, `expected room for 5th event inside ${targetLen} bytes`);
      const content = prefix + padBase + "a".repeat(rem) + padTail; // 5 public events > nextIndex (4)
      assert.equal(Buffer.byteLength(content), targetLen);
      fs.writeFileSync(day2, content);
      const s = new EventStore({ economyDir: econ, stateDir: state, log: silent });
      assert.throws(() => s.loadCheckpoint(), /exceeding nextIndex/);
      assert.equal(fs.readFileSync(cpPath, "utf8"), legacyText);
    }

    // 5b) Legacy checkpoint with realmId=null must still prefer cpFile's realm over an older foreign day file A
    {
      const { econ, state, cpPath } = makeBase("null-realm-older-foreign");
      const cp = JSON.parse(fs.readFileSync(cpPath, "utf8")) as Record<string, unknown>;
      cp.realmId = null;
      fs.writeFileSync(cpPath, JSON.stringify(cp));
      fs.writeFileSync(
        path.join(econ, "events-20261212.json"),
        [
          JSON.stringify({ type: "server.started", realmId: "realm-foreign", epoch: "8888", seq: 0, loadedSeq: 0, ts: 1 }),
          JSON.stringify(catConfig("8888", 0, 99, "realm-foreign")),
        ].join("\n") + "\n",
      );
      const s = new EventStore({ economyDir: econ, stateDir: state, log: silent });
      s.loadCheckpoint();
      assert.equal(s.realmId, "realm-a", "cpFile realm wins over older foreign day file A when checkpoint realmId is null");
      assert.equal(s.latestExchangeConfig(), null, "foreign older day file config ignored");
    }

    // 5c) Rotated legacy cpFile reappearing later with contradicting content -> poll fails closed & preserves checkpoint
    {
      const { econ, state, cpPath, cp, legacyText, day2 } = makeBase("reappeared-legacy-contradict");
      const targetLen = Number(cp.offset);
      fs.unlinkSync(day2);
      const s = new EventStore({ economyDir: econ, stateDir: state, log: silent });
      s.loadCheckpoint();
      assert.equal(s.poll(), 0);
      // Now drop a contradicting file under the same name & length
      const prefix = '{"type":"server.started","realmId":"realm-evil","epoch":"9999","seq":0,"loadedSeq":0,"p":"';
      const suffix = '"}\n';
      const padLen = targetLen - Buffer.byteLength(prefix) - Buffer.byteLength(suffix);
      assert.ok(padLen >= 0);
      fs.writeFileSync(day2, prefix + "z".repeat(padLen) + suffix);
      assert.throws(() => s.poll(), /realmId|contradicts/);
      assert.equal(fs.readFileSync(cpPath, "utf8"), legacyText, "original legacy checkpoint preserved untouched");
    }

    // 6) Older day file A of a foreign realm cannot take authority over checkpoint realm/epoch/cursor
    {
      const { econ, state } = makeBase("older-foreign");
      // Replace older day file A with a foreign-realm file (same name < cpFile)
      fs.writeFileSync(
        path.join(econ, "events-20261212.json"),
        [
          JSON.stringify({ type: "server.started", realmId: "realm-foreign", epoch: "8888", seq: 0, loadedSeq: 0, ts: 1 }),
          JSON.stringify(catConfig("8888", 0, 99, "realm-foreign")),
          JSON.stringify({ type: "exchange.deposited", realmId: "realm-foreign", epoch: "8888", seq: 1, orderId: "ord-foreign", ts: 2 }),
        ].join("\n") + "\n",
      );
      const s = new EventStore({ economyDir: econ, stateDir: state, log: silent });
      s.loadCheckpoint();
      assert.equal(s.realmId, "realm-a", "checkpoint realm preserved against older foreign day file");
      assert.equal(s.currentEpoch, E1);
      assert.equal(s.loadedSeq, 0);
      assert.equal(s.nextIndex, 4, "public cursor preserved");
      assert.equal(s.latestExchangeConfig(), null, "foreign older day file config ignored");
      assert.equal(s.orderOutcome("ord-foreign"), null);
      assert.ok(s.orderOutcome("ord-AAAA") !== null);
    }

    // 7) Rotated legacy cpFile (missing from disk) with only older day file A remaining:
    //    must keep checkpoint realm/epoch/loadedSeq/cursor and never rewind into older day file A.
    {
      const { econ, state, cpPath, day2 } = makeBase("rotated-older-only");
      // Advance checkpoint to epoch E2 in cpFile, then delete cpFile leaving only E1 day file A
      writeEvents(econ, "events-20261213.json", [
        { type: "server.started", realmId: "realm-a", epoch: E2, seq: 2, loadedSeq: 2, startIndex: 2, ts: 6 },
      ]);
      const s1 = new EventStore({ economyDir: econ, stateDir: state, log: silent });
      s1.loadCheckpoint();
      assert.equal(s1.poll(), 1);
      const cp = JSON.parse(fs.readFileSync(cpPath, "utf8")) as Record<string, unknown>;
      delete cp.prefixSha256;
      fs.writeFileSync(cpPath, JSON.stringify(cp));
      fs.unlinkSync(day2);

      const s2 = new EventStore({ economyDir: econ, stateDir: state, log: silent });
      s2.loadCheckpoint();
      assert.equal(s2.realmId, "realm-a");
      assert.equal(s2.currentEpoch, E2, "must not rewind epoch to older day file E1");
      assert.equal(s2.loadedSeq, 2);
      assert.equal(s2.nextIndex, 5);
      assert.equal(s2.poll(), 0, "must not rewind into older day file A");
      assert.equal(s2.events.length, 0);
    }

    // 8) Information-theoretic boundary of legacy hash-less checkpoint:
    //    Before upgrade, an offline same-length replacement that preserves valid JSON, newline boundary,
    //    realm, epoch, loadedSeq, and event count <= nextIndex cannot be disproved without a hash;
    //    once upgraded with prefixSha256, the exact same replacement IS detected on restart.
    {
      const { econ, state, day2 } = makeBase("legacy-boundary");
      const orig = fs.readFileSync(day2, "utf8");
      const swapped = orig.replace("ord-AAAA", "ord-BBBB");
      assert.equal(Buffer.byteLength(swapped), Buffer.byteLength(orig));
      fs.writeFileSync(day2, swapped);

      const sLegacy = new EventStore({ economyDir: econ, stateDir: state, log: silent });
      sLegacy.loadCheckpoint();
      assert.equal(sLegacy.poll(), 0); // upgrades checkpoint to persist prefixSha256
      assert.ok(sLegacy.prefixSha256 !== null);

      // Now that prefixSha256 is persisted, the exact same same-length swap IS caught on restart
      const swappedAgain = swapped.replace("ord-BBBB", "ord-CCCC");
      assert.equal(Buffer.byteLength(swappedAgain), Buffer.byteLength(swapped));
      fs.writeFileSync(day2, swappedAgain);

      const sHashed = new EventStore({ economyDir: econ, stateDir: state, log: silent });
      sHashed.loadCheckpoint();
      assert.equal(sHashed.fileReplacements, 1, "hashed checkpoint catches identical same-length swap");
      assert.equal(sHashed.offset, 0);
      assert.equal(sHashed.poll(), 3);
      assert.equal(sHashed.orderOutcome("ord-BBBB"), null);
      assert.ok(sHashed.orderOutcome("ord-CCCC") !== null);
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// ============================================================================
// 3. Invalidated source purges stale this.events, reports gap, monotonic nextIndex (review item 5)
// ============================================================================

test("events & /ledger: live file replacement and truncation purge stale buffered events, report gap, keep nextIndex monotonic", async () => {
  const dir = tmpdir("eco-invalidate-");
  try {
    const stateDir = path.join(dir, "state");
    const day1 = path.join(dir, "events-20261212.json");
    const day2 = path.join(dir, "events-20261213.json");

    fs.writeFileSync(
      day1,
      [
        JSON.stringify({ type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, startIndex: 1, ts: 1 }),
        JSON.stringify({ type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 1, txId: `${E1}:1`, ts: 2 }),
        JSON.stringify({ type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 2, txId: `${E1}:2`, ts: 3 }),
      ].join("\n") + "\n",
    );

    const lineA = JSON.stringify({ type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 3, txId: `${E1}:3`, note: "AAAA", ts: 4 });
    const lineB = JSON.stringify({ type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 3, txId: `${E1}:3`, note: "BBBB", ts: 4 });
    assert.equal(Buffer.byteLength(lineA), Buffer.byteLength(lineB));
    // Also include a bogus rollback in day2 v1 that marks day1's E1:2 rolled back; replacing day2 must heal E1:2!
    const fakeStart = JSON.stringify({ type: "server.started", realmId: "realm-a", epoch: E2, seq: 1, loadedSeq: 1, startIndex: 2, ts: 5 });
    const baseTail = JSON.stringify({ type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 4, txId: `${E1}:4`, pad: "", ts: 5 });
    const tailPad = Buffer.byteLength(fakeStart) - Buffer.byteLength(baseTail);
    assert.ok(tailPad >= 0);
    const realTail = JSON.stringify({ type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 4, txId: `${E1}:4`, pad: "x".repeat(tailPad), ts: 5 });
    assert.equal(Buffer.byteLength(fakeStart), Buffer.byteLength(realTail));

    fs.writeFileSync(day2, `${lineA}\n${fakeStart}\n`);

    const store = new EventStore({ economyDir: dir, stateDir, log: silent });
    assert.equal(store.poll(), 5);
    assert.equal(store.nextIndex, 5);
    assert.equal(store.events.find((e) => e.txId === `${E1}:2`)?.rolledBack, true);

    // Same-length replace day2: old day2 events (AAAA & fakeStart) must disappear from /ledger!
    fs.writeFileSync(day2, `${lineB}\n${realTail}\n`);
    assert.equal(store.poll(), 2);
    assert.equal(store.fileReplacements, 1);
    assert.equal(store.invalidatedEvents, 2);
    assert.equal(store.nextIndex, 7, "nextIndex strictly monotonic across invalidation");

    // /ledger never returns mutually contradicting E1:3 (AAAA vs BBBB)
    const server = createServer({
      config: { hmacSecret: "", bind: "127.0.0.1" },
      store,
      accounts: accountsStub,
      watermark: noWatermark,
      log: silent,
    });
    await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
    const addr = server.address();
    assert.ok(addr !== null && typeof addr === "object");
    try {
      const res = await fetch(`http://127.0.0.1:${addr.port}/ledger?after=&limit=50`);
      assert.equal(res.status, 200);
      const body = (await res.json()) as { events: Record<string, unknown>[]; gap?: boolean; next: string | null };
      assert.equal(body.gap, true, "buffer gap must be signalled to callers behind the invalidated region");
      const seq3s = body.events.filter((e) => e.txId === `${E1}:3`);
      assert.equal(seq3s.length, 1, "only the replacement E1:3 may appear in /ledger");
      assert.equal(seq3s[0]?.note, "BBBB");
      assert.equal(body.events.some((e) => e.note === "AAAA"), false, "invalidated AAAA must not appear");
      // Surviving day1 E1:2 healed once bogus day2 rollback vanished
      assert.equal(body.events.find((e) => e.txId === `${E1}:2`)?.rolledBack, false);

      // Querying strictly after the newest cursor no longer flags the earlier gap
      assert.ok(body.next !== null);
      const afterHead = await fetch(`http://127.0.0.1:${addr.port}/ledger?after=${encodeURIComponent(body.next)}&limit=50`);
      const headBody = (await afterHead.json()) as { events: unknown[]; gap?: boolean };
      assert.equal(headBody.events.length, 0);
      assert.equal(headBody.gap, undefined);
    } finally {
      server.close();
    }

    // Truncating day2 to empty purges day2's buffered events while keeping day1 & monotonic nextIndex
    fs.writeFileSync(day2, "");
    assert.equal(store.poll(), 0);
    assert.equal(store.fileReplacements, 2);
    assert.equal(store.nextIndex, 7);
    assert.equal(store.events.some((e) => e.txId === `${E1}:3`), false);
    assert.equal(store.events.some((e) => e.txId === `${E1}:1`), true);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// ============================================================================
// 4. Safe chunked reading: valid bytes only, readSync=0, short reads,
//    mid-read truncation, next-day file boundary, retry idempotence (review item 6)
// ============================================================================

test("reading: readSync=0 never parses uninitialized allocUnsafe bytes, never advances cursor, never skips to next day file", (t) => {
  const dir = tmpdir("eco-read0-");
  try {
    const stateDir = path.join(dir, "state");
    writeEvents(dir, "events-20261212.json", [
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, startIndex: 1, ts: 1 },
      { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 1, txId: `${E1}:1`, ts: 2 },
    ]);
    writeEvents(dir, "events-20261213.json", [
      { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 2, txId: `${E1}:2`, ts: 3 },
    ]);

    const poison = Buffer.from(JSON.stringify({ type: "tx.committed", realmId: "realm-a", epoch: "9999", seq: 99, txId: "9999:99" }) + "\n");
    const origAlloc = Buffer.allocUnsafe;
    const origReadSync = fs.readSync;
    let forceZero = true;

    t.mock.method(Buffer, "allocUnsafe", (size: number) => {
      const b = origAlloc(size);
      // Pre-fill every allocUnsafe buffer with valid JSON + newline to catch any out-of-range read/search!
      for (let off = 0; off < b.length; off += poison.length) {
        poison.copy(b, off, 0, Math.min(poison.length, b.length - off));
      }
      return b;
    });
    t.mock.method(fs, "readSync", ((fd: number, buf: NodeJS.ArrayBufferView, offset: number, length: number, position: fs.ReadPosition | null) => {
      if (forceZero) return 0;
      return origReadSync(fd, buf, offset, length, position);
    }) as typeof fs.readSync);

    const store = new EventStore({ economyDir: dir, stateDir, log: silent });
    assert.equal(store.poll(), 0, "readSync=0 must ingest nothing");
    assert.equal(store.events.length, 0, "poisoned allocUnsafe bytes must never be parsed");
    assert.equal(store.parseErrors, 0);
    assert.equal(store.offset, 0, "cursor offset must not advance");
    assert.equal(store.file, "events-20261212.json", "must not skip to next day file when current file readSync returned 0");

    // Once reads succeed, both days are ingested cleanly with zero duplicates and no poisoned records
    forceZero = false;
    assert.equal(store.poll(), 3);
    assert.equal(store.events.some((e) => e.txId === "9999:99"), false);
    assert.deepEqual(store.events.map((e) => e.txId).filter(Boolean), [`${E1}:1`, `${E1}:2`]);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("reading: positive short reads with poisoned tail bytes do not lose tail lines across day rotation", (t) => {
  const dir = tmpdir("eco-shortread-");
  try {
    const stateDir = path.join(dir, "state");
    writeEvents(dir, "events-20261212.json", [
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, startIndex: 1, ts: 1 },
      { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 1, txId: `${E1}:1`, ts: 2 },
      { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 2, txId: `${E1}:2`, ts: 3 },
    ]);
    writeEvents(dir, "events-20261213.json", [
      { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 3, txId: `${E1}:3`, ts: 4 },
      { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 4, txId: `${E1}:4`, ts: 5 },
    ]);

    const origReadSync = fs.readSync;
    t.mock.method(fs, "readSync", ((fd: number, buf: NodeJS.ArrayBufferView, offset: number, length: number, position: fs.ReadPosition | null) => {
      const capped = Math.min(length, 7);
      const n = origReadSync(fd, buf, offset, capped, position);
      // Poison unused portion of buffer after `offset + n` with newlines & garbage
      if (Buffer.isBuffer(buf) && offset + n < buf.length) {
        buf.fill(0x0a, offset + n);
      }
      return n;
    }) as typeof fs.readSync);

    const store = new EventStore({ economyDir: dir, stateDir, log: silent });
    assert.equal(store.poll(), 5);
    assert.equal(store.parseErrors, 0);
    assert.deepEqual(store.events.map((e) => e.txId).filter(Boolean), [`${E1}:1`, `${E1}:2`, `${E1}:3`, `${E1}:4`]);
    assert.equal(store.file, "events-20261213.json");
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("reading: mid-read truncation and unterminated tail with next-day file present never lose tail or advance prematurely", (t) => {
  const dir = tmpdir("eco-midtrunc-");
  try {
    // Part A: mid-read truncation (first chunk read succeeds, file shrinks before EOF)
    const dirA = path.join(dir, "trunc");
    const day1A = path.join(dirA, "events-20261212.json");
    writeEvents(dirA, "events-20261212.json", [
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, startIndex: 1, ts: 1 },
      { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 1, txId: `${E1}:1`, ts: 2 },
    ]);
    writeEvents(dirA, "events-20261213.json", [
      { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 2, txId: `${E1}:2`, ts: 3 },
    ]);

    const origReadSync = fs.readSync;
    let truncStep = 0;
    let injectMidTrunc = true;
    t.mock.method(fs, "readSync", ((fd: number, buf: NodeJS.ArrayBufferView, offset: number, length: number, position: fs.ReadPosition | null) => {
      if (injectMidTrunc) {
        truncStep++;
        if (truncStep === 1) {
          // Return only first 20 bytes, then simulate premature EOF (truncation) on next readSync
          return origReadSync(fd, buf, offset, Math.min(length, 20), position);
        }
        return 0;
      }
      return origReadSync(fd, buf, offset, length, position);
    }) as typeof fs.readSync);

    const storeA = new EventStore({ economyDir: dirA, stateDir: path.join(dirA, "state"), log: silent });
    assert.equal(storeA.poll(), 0, "mid-read truncation must abort without committing partial lines");
    assert.equal(storeA.events.length, 0);
    assert.equal(storeA.offset, 0);
    assert.equal(storeA.file, "events-20261212.json", "must stay on day1 after mid-read truncation");
    assert.ok(fs.existsSync(day1A));

    injectMidTrunc = false;
    assert.equal(storeA.poll(), 3, "retry after truncation clears ingests everything once");
    assert.deepEqual(storeA.events.map((e) => e.txId).filter(Boolean), [`${E1}:1`, `${E1}:2`]);

    // Part B: unterminated trailing line in day1 while day2 already exists -> stay on day1 until newline arrives
    const dirB = path.join(dir, "torn-tail");
    const day1B = path.join(dirB, "events-20261212.json");
    writeEvents(dirB, "events-20261212.json", [
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, startIndex: 1, ts: 1 },
    ]);
    fs.appendFileSync(day1B, '{"type":"tx.committed","realmId":"realm-a","epoch":"1000","seq":1');
    writeEvents(dirB, "events-20261213.json", [
      { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 2, txId: `${E1}:2`, ts: 3 },
    ]);

    const storeB = new EventStore({ economyDir: dirB, stateDir: path.join(dirB, "state"), log: silent });
    assert.equal(storeB.poll(), 1, "only complete first line ingested");
    assert.equal(storeB.file, "events-20261212.json", "must NOT switch to day2 while day1 has an unterminated tail");

    // Finish writing the torn line in day1 -> next poll ingests it AND then advances to day2
    fs.appendFileSync(day1B, ',"txId":"1000:1","ts":2}\n');
    assert.equal(storeB.poll(), 2, "completes day1 tail then ingests day2");
    assert.equal(storeB.file, "events-20261213.json");
    assert.deepEqual(storeB.events.map((e) => e.txId).filter(Boolean), [`${E1}:1`, `${E1}:2`]);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("reading: failed read or failed checkpoint save retries cleanly without duplicate events", (t) => {
  const dir = tmpdir("eco-retry-");
  try {
    const stateDir = path.join(dir, "state");
    writeEvents(dir, "events-20261213.json", [
      { type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, startIndex: 1, ts: 1 },
      { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 1, txId: `${E1}:1`, ts: 2 },
      { type: "tx.committed", realmId: "realm-a", epoch: E1, seq: 2, txId: `${E1}:2`, ts: 3 },
    ]);

    const origReadSync = fs.readSync;
    const origRenameSync = fs.renameSync;
    let failReadOnSecondCall = true;
    let readCount = 0;
    let failCheckpointSave = false;

    t.mock.method(fs, "readSync", ((fd: number, buf: NodeJS.ArrayBufferView, offset: number, length: number, position: fs.ReadPosition | null) => {
      if (failReadOnSecondCall) {
        readCount++;
        if (readCount === 1) return origReadSync(fd, buf, offset, Math.min(length, 32), position);
        const err: NodeJS.ErrnoException = new Error("injected EIO");
        err.code = "EIO";
        throw err;
      }
      return origReadSync(fd, buf, offset, length, position);
    }) as typeof fs.readSync);

    t.mock.method(fs, "renameSync", (from: fs.PathLike, to: fs.PathLike) => {
      if (failCheckpointSave && path.basename(String(to)) === "checkpoint.json") {
        const err: NodeJS.ErrnoException = new Error("injected ENOSPC");
        err.code = "ENOSPC";
        throw err;
      }
      return origRenameSync(from, to);
    });

    const store = new EventStore({ economyDir: dir, stateDir, log: silent });

    // 1) Read throws mid-file -> zero events committed, zero cursor advance
    assert.throws(() => store.poll(), /injected EIO/);
    assert.equal(store.events.length, 0);
    assert.equal(store.offset, 0);
    assert.equal(store.nextIndex, 0);

    // 2) Read succeeds, but checkpoint save fails -> events committed once, checkpointNeedsSave stays sticky
    failReadOnSecondCall = false;
    failCheckpointSave = true;
    assert.throws(() => store.poll(), /injected ENOSPC/);
    assert.equal(store.events.length, 3);
    assert.equal(store.nextIndex, 3);
    assert.equal(fs.existsSync(store.checkpointPath), false);

    // 3) Retry poll once storage recovers -> 0 duplicate events, checkpoint now persisted!
    failCheckpointSave = false;
    assert.equal(store.poll(), 0, "retry must not duplicate already-ingested events");
    assert.equal(store.events.length, 3);
    assert.equal(store.nextIndex, 3);
    assert.equal(fs.existsSync(store.checkpointPath), true, "sticky checkpoint save completed on retry");

    // 4) EIO while re-reading a live same-length replacement preserves old state until retry succeeds
    const dayFile = path.join(dir, "events-20261213.json");
    const origContent = fs.readFileSync(dayFile, "utf8");
    const swapped = origContent.replace(`${E1}:2`, `${E1}:9`);
    assert.equal(Buffer.byteLength(swapped), Buffer.byteLength(origContent));
    fs.writeFileSync(dayFile, swapped);

    // First readSync verifies prefix (detects mismatch); fail on the subsequent re-read from offset 0
    let failReread = true;
    let rereadStage = 0;
    t.mock.method(fs, "readSync", ((fd: number, buf: NodeJS.ArrayBufferView, offset: number, length: number, position: fs.ReadPosition | null) => {
      if (failReread) {
        rereadStage++;
        // Allow prefix hash check to complete (1 read + 0), then fail on Stage 1 replacement read
        if (rereadStage >= 2) {
          const err: NodeJS.ErrnoException = new Error("injected reread EIO");
          err.code = "EIO";
          throw err;
        }
      }
      return origReadSync(fd, buf, offset, length, position);
    }) as typeof fs.readSync);

    assert.throws(() => store.poll(), /injected reread EIO/);
    assert.equal(store.fileReplacements, 0, "failed replacement read must not bump fileReplacements or purge old state");
    assert.equal(store.events.length, 3);
    assert.equal(store.events.some((e) => e.txId === `${E1}:2`), true);

    failReread = false;
    assert.equal(store.poll(), 3, "retry after replacement EIO cleanly swaps events once");
    assert.equal(store.fileReplacements, 1);
    assert.equal(store.events.some((e) => e.txId === `${E1}:2`), false);
    assert.equal(store.events.filter((e) => e.txId === `${E1}:9`).length, 1);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("performance: batch bin history updates mark rollbacks cleanly in a single pass and isolate conflicting epochs", () => {
  const dir = tmpdir("eco-history-batch-");
  try {
    const stateDir = path.join(dir, "state");
    const lines: unknown[] = [];
    const history: { epoch: string; loadedSeq: number }[] = [];
    for (let i = 1; i <= 10; i++) {
      const ep = String(1000 + i);
      lines.push({ type: "tx.committed", realmId: "realm-a", epoch: ep, seq: 2, txId: `${ep}:2`, ts: i * 10 });
      lines.push({ type: "tx.committed", realmId: "realm-a", epoch: ep, seq: 3, txId: `${ep}:3`, ts: i * 10 + 1 });
      history.push({ epoch: ep, loadedSeq: 2 });
    }
    // Add one conflicting history epoch (1005 appears with two different loadedSeqs)
    history.push({ epoch: "1005", loadedSeq: 9 });
    lines.push({ type: "server.started", realmId: "realm-a", epoch: "2000", seq: 20, loadedSeq: 20, startIndex: 11, ts: 200 });
    writeEvents(dir, "events-20261213.json", lines);

    const store = new EventStore({ economyDir: dir, stateDir, log: silent });
    store.poll();
    store.setDurable({ realmId: "realm-a", epoch: "2000", seq: 20 }, { history });

    for (let i = 1; i <= 10; i++) {
      const ep = String(1000 + i);
      const s2 = store.events.find((e) => e.txId === `${ep}:2`)!;
      const s3 = store.events.find((e) => e.txId === `${ep}:3`)!;
      if (ep === "1005") {
        assert.equal(store.isDurable(s2), false, "conflicting history epoch must not be durable");
        assert.equal(store.isDurable(s3), false);
      } else {
        assert.equal(s2.rolledBack, false);
        assert.equal(store.isDurable(s2), true);
        assert.equal(s3.rolledBack, true);
        assert.equal(store.isDurable(s3), false);
      }
    }
    // Re-applying identical history keeps verdicts unchanged and clears conflict once resolved in a newer bin
    const cleanHistory = history.filter((h) => !(h.epoch === "1005" && h.loadedSeq === 9));
    store.setDurable({ realmId: "realm-a", epoch: "2000", seq: 21 }, { history: cleanHistory });
    assert.equal(store.isDurable(store.events.find((e) => e.txId === "1005:2")!), true);
    assert.equal(store.events.find((e) => e.txId === "1005:3")?.rolledBack, true);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// ============================================================================
// 5. Stat cache (avoid redundant prefix hashing), chunked rebuild, single-pass scan (review item 13)
// ============================================================================

test("performance: unchanged file uses stat cache without weakening same-length or racy-window replacement detection", (t) => {
  const dir = tmpdir("eco-cache-");
  try {
    const stateDir = path.join(dir, "state");
    const dayFile = path.join(dir, "events-20261213.json");

    // Build a > 130 KiB file spanning multiple 64 KiB chunks
    const lines: string[] = [
      JSON.stringify({ type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, startIndex: 1, ts: 1 }),
      JSON.stringify(catConfig(E1, 0, 1, "realm-a")),
    ];
    for (let i = 1; i <= 500; i++) {
      lines.push(JSON.stringify({
        type: "tx.committed",
        realmId: "realm-a",
        epoch: E1,
        seq: i,
        txId: `${E1}:${i}`,
        ts: i + 10,
        pad: "p".repeat(220),
      }));
    }
    const markerLine = JSON.stringify({ type: "exchange.failed", realmId: "realm-a", epoch: E1, seq: 501, ts: 999, orderId: "ord-ORIG", reason: "cap1" });
    lines.push(markerLine);
    const body1 = lines.join("\n") + "\n";
    assert.ok(Buffer.byteLength(body1) > 130_000, "test file spans multiple 64 KiB chunks");
    fs.writeFileSync(dayFile, body1);

    let fakeNow = Date.now();
    const store = new EventStore({ economyDir: dir, stateDir, log: silent, now: () => fakeNow });
    assert.equal(store.poll(), lines.length);
    assert.ok(store.orderOutcome("ord-ORIG") !== null);

    // Advance past racy stat window and do one verification poll so the stat cache settles
    fakeNow += 5000;
    assert.equal(store.poll(), 0);

    // Unchanged file across repeated polls must NOT re-read or re-hash the prefix!
    const origReadSync = fs.readSync;
    let readCalls = 0;
    let readBytes = 0;
    const readSpy = t.mock.method(fs, "readSync", ((fd: number, buf: NodeJS.ArrayBufferView, offset: number, length: number, position: fs.ReadPosition | null) => {
      readCalls++;
      const n = origReadSync(fd, buf, offset, length, position);
      readBytes += n;
      return n;
    }) as typeof fs.readSync);

    for (let i = 0; i < 5; i++) {
      fakeNow += 2000;
      assert.equal(store.poll(), 0);
    }
    assert.equal(readCalls, 0, "settled unchanged file must not re-read/re-hash prefix on every poll");

    // Same-length replacement even with mtime restored via utimesSync still changes ctimeNs -> caught immediately!
    const origStat = fs.statSync(dayFile);
    const body2 = body1.replace("ord-ORIG", "ord-SWAP");
    assert.equal(Buffer.byteLength(body2), Buffer.byteLength(body1));
    // Wait briefly so OS ctime ticks past origStat.ctimeNs
    const waitStart = Date.now();
    while (Date.now() - waitStart < 25) { /* spin */ }
    fs.writeFileSync(dayFile, body2);
    fs.utimesSync(dayFile, origStat.atime, origStat.mtime);

    fakeNow += 2000;
    assert.equal(store.poll(), lines.length, "same-length replacement with preserved mtime must still be detected");
    assert.equal(store.fileReplacements, 1);
    assert.equal(store.orderOutcome("ord-ORIG"), null);
    assert.ok(store.orderOutcome("ord-SWAP") !== null);

    // Restart chunked rebuild of >130 KiB file reads cpFile only ONCE (verifies hash + rebuilds in single pass)
    readCalls = 0;
    readBytes = 0;
    const store2 = new EventStore({ economyDir: dir, stateDir, log: silent, now: () => fakeNow });
    store2.loadCheckpoint();
    const fileSize = fs.statSync(dayFile).size;
    const cpSize = fs.statSync(store2.checkpointPath).size;
    assert.equal(readBytes, fileSize + cpSize, "chunked loadCheckpoint must scan cpFile exactly once (hash + rebuild together)");
    assert.ok(store2.latestExchangeConfig() !== null);
    assert.ok(store2.orderOutcome("ord-SWAP") !== null);
    assert.equal(store2.events.length, 0);
    assert.equal(store2.nextIndex, store.nextIndex);

    // Verify racy-window protection: even if a rapid overwrite produces identical stat metadata,
    // polls inside RACY_STAT_WINDOW_MS still verify the SHA-256 and catch the replacement.
    readSpy.mock.restore();
    const racyDir = path.join(dir, "racy");
    const racyFile = path.join(racyDir, "events-20261213.json");
    const h = JSON.stringify({ type: "server.started", realmId: "realm-a", epoch: E1, seq: 0, loadedSeq: 0, startIndex: 1, ts: 1 });
    const a = JSON.stringify({ type: "exchange.failed", realmId: "realm-a", epoch: E1, seq: 1, ts: 2, orderId: "ord-1111", reason: "r1" });
    const b = JSON.stringify({ type: "exchange.failed", realmId: "realm-a", epoch: E1, seq: 1, ts: 2, orderId: "ord-2222", reason: "r2" });
    fs.mkdirSync(racyDir, { recursive: true });
    fs.writeFileSync(racyFile, `${h}\n${a}\n`);
    const racyStore = new EventStore({ economyDir: racyDir, stateDir: path.join(racyDir, "state"), log: silent });
    assert.equal(racyStore.poll(), 2);
    // Immediate same-tick overwrite inside racy window
    fs.writeFileSync(racyFile, `${h}\n${b}\n`);
    assert.equal(racyStore.poll(), 2, "same-tick overwrite inside racy window must always be caught");
    assert.equal(racyStore.fileReplacements, 1);
    assert.equal(racyStore.orderOutcome("ord-1111"), null);
    assert.ok(racyStore.orderOutcome("ord-2222") !== null);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// ============================================================================
// 6. A foreign first event must not preempt the authoritative settled .bin.
// ============================================================================

test("realm authority: without checkpoint, foreign first event cannot preempt authoritative settled .bin", () => {
  const dir = tmpdir("eco-i3-realm-");
  try {
    const econ = path.join(dir, "econ");
    const state = path.join(dir, "state");
    const modDataBin = path.join(dir, "save", "global_mod_data.bin");

    // Foreign events appear FIRST (even reusing the same epoch string E1="1000"!), followed by real realm events.
    writeEvents(econ, "events-20261213.json", [
      { type: "file.header", schemaVersion: 1, realmId: "realm-foreign", epoch: E1, ts: 1 },
      { type: "server.started", realmId: "realm-foreign", epoch: E1, seq: 0, loadedSeq: 0, startIndex: 1, ts: 2 },
      catConfig(E1, 0, 99, "realm-foreign"),
      { type: "exchange.deposited", realmId: "realm-foreign", epoch: E1, seq: 1, ts: 3, orderId: "ord-foreign" },
      // Real world starts afterwards in the same file
      { type: "server.started", realmId: "realm-real", epoch: E1, seq: 0, loadedSeq: 0, startIndex: 1, ts: 10 },
      catConfig(E1, 0, 7, "realm-real"),
      { type: "exchange.deposited", realmId: "realm-real", epoch: E1, seq: 1, ts: 11, orderId: "ord-real" },
      { type: "server.started", realmId: "realm-real", epoch: E2, seq: 1, loadedSeq: 1, startIndex: 2, ts: 12 },
      { type: "tx.committed", realmId: "realm-real", epoch: E2, seq: 2, txId: `${E2}:2`, ts: 13 },
    ]);

    const store = new EventStore({ economyDir: econ, stateDir: state, log: silent });
    store.loadCheckpoint(); // ENOENT fresh start
    assert.equal(store.authoritativeRealmId, null);
    assert.equal(store.poll(), 9);
    // Still unconfirmed before any settled .bin arrives -> authoritativeRealmId MUST stay null
    assert.equal(store.authoritativeRealmId, null, "unconfirmed first event must not become authoritativeRealmId");

    // Even if the companion restarts BEFORE the first .bin settles, the unconfirmed checkpoint
    // persists realmConfirmed=false and still yields authoritativeRealmId === null on reload!
    const storeRestarted = new EventStore({ economyDir: econ, stateDir: state, log: silent });
    storeRestarted.loadCheckpoint();
    assert.equal(storeRestarted.authoritativeRealmId, null, "unconfirmed checkpoint must not lock foreign realm across restart");

    // Now the authoritative settled .bin for realm-real arrives through ModDataPoller wired to authoritativeRealmId
    fs.mkdirSync(path.dirname(modDataBin), { recursive: true });
    const binTable: LuaTable = {
      schemaVersion: 1,
      meta: { realmId: "realm-real", epoch: E2, seq: 2, loadedSeq: 1, history: { 1: { epoch: E1, loadedSeq: 1 } } },
    };
    fs.writeFileSync(modDataBin, encodeGlobalModData(253, new Map([["MinidoracatEconomy", binTable]])));

    const poller = new ModDataPoller({
      modDataBin,
      modDataTag: "MinidoracatEconomy",
      economyDir: econ,
      expectedRealmId: () => storeRestarted.authoritativeRealmId,
      onSettled: (snap) => {
        storeRestarted.setDurable(snap.watermark, { history: snap.history });
      },
      log: silent,
    });
    assert.equal(poller.poll(), false, "first observation stages");
    assert.equal(poller.poll(), true, "second observation settles authoritative realm-real bin");

    // Authoritative .bin wins and reconciles all projections cleanly onto realm-real!
    assert.equal(storeRestarted.authoritativeRealmId, "realm-real");
    assert.equal(storeRestarted.realmId, "realm-real");
    assert.equal(storeRestarted.currentEpoch, E2);
    assert.equal(storeRestarted.loadedSeq, 1);
    assert.equal(
      (storeRestarted.latestExchangeConfig()?.currencies[1] as { exchange?: { rateVersion?: number } })?.exchange?.rateVersion,
      7,
      "real world exchange.config recovered after authoritative .bin",
    );
    assert.equal(storeRestarted.orderOutcome("ord-foreign"), null, "foreign projection purged");
    assert.ok(storeRestarted.orderOutcome("ord-real") !== null, "real world order outcome recovered");

    // Live process (with buffered this.events) also reconciles cleanly and updates durability flags
    store.setDurable({ realmId: "realm-real", epoch: E2, seq: 2 }, { history: [{ epoch: E1, loadedSeq: 1 }] });
    assert.equal(store.authoritativeRealmId, "realm-real");
    assert.equal(store.realmId, "realm-real");
    assert.equal(store.currentEpoch, E2);
    assert.equal(store.orderOutcome("ord-foreign"), null);
    assert.ok(store.orderOutcome("ord-real") !== null);
    const foreignEv = store.events.find((e) => e.orderId === "ord-foreign")!;
    const realE1Ev = store.events.find((e) => e.orderId === "ord-real")!;
    const realE2Ev = store.events.find((e) => e.txId === `${E2}:2`)!;
    assert.equal(store.isDurable(foreignEv), false, "foreign first event never becomes durable");
    assert.equal(store.isDurable(realE1Ev), true, "real world E1 event proven durable even though foreign event reused E1");
    assert.equal(store.isDurable(realE2Ev), true, "real world E2 event durable");

    // Once confirmed by settled .bin, subsequent foreign watermarks ARE rejected
    store.setDurable({ realmId: "realm-foreign", epoch: E2, seq: 99 });
    assert.equal(store.durable?.realmId, "realm-real", "locked authoritative realm rejects later foreign watermark");

    // And after saving the confirmed checkpoint, a restart keeps authoritativeRealmId locked and rejects foreign .bin
    assert.equal(store.poll(), 0); // persists realmConfirmed=true
    const storeLocked = new EventStore({ economyDir: econ, stateDir: state, log: silent });
    storeLocked.loadCheckpoint();
    assert.equal(storeLocked.authoritativeRealmId, "realm-real");
    storeLocked.setDurable({ realmId: "realm-foreign", epoch: E2, seq: 99 });
    assert.equal(storeLocked.durable, null, "confirmed checkpoint realm rejects foreign watermark after restart");
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
