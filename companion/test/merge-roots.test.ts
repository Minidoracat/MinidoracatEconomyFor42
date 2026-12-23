import { test } from "node:test";
import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { run } from "../src/merge-roots.ts";
import { parseOrderRequest, payloadHash, type OrderRequest } from "../src/orders.ts";

const REALM = "realm-A";
const NOW = 3_000_000;
const j = (v: unknown): string => `${JSON.stringify(v)}\n`;
const ev = (epoch: string, type: string, extra: object = {}): string => j({ type, ts: Number(epoch) + 1, epoch, realmId: REALM, ...extra });
const sha = (b: Buffer): string => crypto.createHash("sha256").update(b).digest("hex");

interface Fixture {
  z: string;
  oldRoot: string;
  newRoot: string;
  out: string;
  tmp: string;
  put(root: string, rel: string, content: string | Buffer): string;
  run(extra?: string[]): { code: number; stdout: string; stderr: string };
  output(rel: string): Buffer;
  report(): Record<string, unknown>;
}

/** Two roots in the state the plan describes: old epochs 1000/1100, split epochs 2000/2100. */
function fixture(): Fixture {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "merge-roots-"));
  const z = path.join(tmp, "Zomboid");
  const oldRoot = path.join(z, "Lua", "MinidoracatEconomy");
  const newRoot = path.join(z, "mod_storage", "minidoracateconomyfor42", "MinidoracatEconomy");
  const out = path.join(tmp, "out");
  const put = (root: string, rel: string, content: string | Buffer): string => {
    const p = path.join(root, ...rel.split("/"));
    fs.mkdirSync(path.dirname(p), { recursive: true });
    fs.writeFileSync(p, content);
    return p;
  };
  put(z, "MinidoracatEconomy.switch", "");
  put(oldRoot, "epochs.json", j({ epoch: "1000", loadedSeq: 0, n: 1 }) + j({ epoch: "1100", loadedSeq: 5, n: 2 }));
  put(newRoot, "epochs.json", j({ epoch: "2000", loadedSeq: 9, n: 3 }) + j({ epoch: "2100", loadedSeq: 12, n: 4 }));
  put(oldRoot, "heartbeat.json", j({ ts: 1500, epoch: "1100", seq: 9, realmId: REALM }));
  put(newRoot, "heartbeat.json", j({ ts: 2500, epoch: "2100", seq: 14, realmId: REALM }));
  return {
    z, oldRoot, newRoot, out, tmp, put,
    run(extra = []) {
      let stdout = "", stderr = "";
      const code = run(["--old", oldRoot, "--new", newRoot, "--out", out, ...extra], {
        env: {}, now: NOW, stdout: (s) => { stdout += `${s}\n`; }, stderr: (s) => { stderr += `${s}\n`; },
      });
      return { code, stdout, stderr };
    },
    output: (rel) => fs.readFileSync(path.join(out, "MinidoracatEconomy", ...rel.split("/"))),
    report: () => JSON.parse(fs.readFileSync(path.join(out, "merge-report.json"), "utf8")) as Record<string, unknown>,
  };
}

function treeHash(root: string): string {
  const h = crypto.createHash("sha256");
  const visit = (dir: string): void => {
    for (const name of fs.readdirSync(dir).sort()) {
      const p = path.join(dir, name);
      if (fs.statSync(p).isDirectory()) visit(p);
      else h.update(`${path.relative(root, p)}\0`).update(fs.readFileSync(p));
    }
  };
  visit(root);
  return h.digest("hex");
}

function assertHold(f: Fixture, pattern: RegExp): void {
  const r = f.run();
  assert.equal(r.code, 2, r.stdout + r.stderr);
  assert.deepEqual(fs.readdirSync(f.out), ["merge-report.json"]);
  const holds = f.report().holds as { reason: string }[];
  assert.ok(holds.some((h) => pattern.test(h.reason)), JSON.stringify(holds));
}

test("T1 append files are old bytes followed by new bytes; sources untouched", () => {
  const f = fixture();
  const oldEv = f.put(f.oldRoot, "events-20251201.json", ev("1100", "file.header") + ev("1100", "tx.committed", { seq: 6 }));
  f.put(f.newRoot, "events-20251201.json", ev("2000", "file.header") + ev("2000", "exchange.deposited", { orderId: "ord1" }) + ev("2000", "tx.committed", { seq: 10 }));
  f.put(f.oldRoot, "audit/202512.json", ev("1100", "admin.x"));
  f.put(f.newRoot, "audit/202512.json", ev("2100", "admin.y"));
  const inbox = inboxFile(order("ord1"));
  f.put(f.oldRoot, "inbox/ord1.json", inbox);
  f.put(f.newRoot, "events-20251202.json", ev("2100", "server.started"));
  const before = [treeHash(f.oldRoot), treeHash(f.newRoot)];
  const r = f.run();
  assert.equal(r.code, 0, r.stdout + r.stderr);
  for (const rel of ["events-20251201.json", "audit/202512.json"]) {
    const o = fs.readFileSync(path.join(f.oldRoot, rel));
    const n = fs.readFileSync(path.join(f.newRoot, rel));
    const merged = f.output(rel);
    assert.deepEqual(merged, Buffer.concat([o, n]));
    assert.equal(sha(merged.subarray(0, o.length)), sha(o));
  }
  assert.deepEqual(f.output("events-20251202.json"), fs.readFileSync(path.join(f.newRoot, "events-20251202.json")));
  assert.deepEqual(f.output("inbox/ord1.json"), Buffer.from(inbox));
  assert.deepEqual(f.output("heartbeat.json"), fs.readFileSync(path.join(f.newRoot, "heartbeat.json")));
  assert.deepEqual([treeHash(f.oldRoot), treeHash(f.newRoot)], before);
  const report = f.report();
  assert.deepEqual(report.settledOrders, [{ orderId: "ord1", type: "exchange.deposited", epoch: "2000", inboxFileInOldRoot: true }]);
  assert.deepEqual(report.heartbeat, { ts: 2500, ageMs: NOW - 2500 });
  assert.equal((report.reviews as string[]).length, 0);
  const manifest = fs.readFileSync(path.join(f.out, "sha256-manifest.txt"), "utf8");
  assert.ok(manifest.includes(`${sha(f.output("events-20251201.json"))}  out/MinidoracatEconomy/events-20251201.json`));
  assert.ok(manifest.includes(`${sha(fs.readFileSync(oldEv))}  old/events-20251201.json`));
});

test("T2 missing LF, an old line from a split epoch, or another realm is a HOLD", () => {
  const noLf = fixture();
  noLf.put(noLf.oldRoot, "events-20251201.json", ev("1100", "a").trimEnd());
  noLf.put(noLf.newRoot, "events-20251201.json", ev("2000", "b"));
  assertHold(noLf, /does not end with LF/);

  const late = fixture();
  late.put(late.oldRoot, "receipts/alice/202512.json", ev("1100", "r") + ev("2000", "r"));
  late.put(late.newRoot, "receipts/alice/202512.json", ev("2100", "r"));
  assertHold(late, /^G2:/);

  const realm = fixture();
  realm.put(realm.newRoot, "events-20251203.json", j({ type: "x", epoch: "2000", realmId: "realm-B" }));
  assertHold(realm, /^G3:/);
});

test("T3 epochs.json: untrimmed is concatenated, trimmed takes the new root, a gap in n is a HOLD", () => {
  const plain = fixture();
  assert.equal(plain.run().code, 0);
  assert.deepEqual(plain.output("epochs.json"), Buffer.concat([
    fs.readFileSync(path.join(plain.oldRoot, "epochs.json")), fs.readFileSync(path.join(plain.newRoot, "epochs.json"))]));
  assert.equal((plain.report().splitEpochs as unknown[]).length, 2);

  const trimmed = fixture();
  const old60 = Array.from({ length: 60 }, (_, i) => j({ epoch: String(1000 + i), loadedSeq: i, n: i + 1 }));
  trimmed.put(trimmed.oldRoot, "epochs.json", old60.join(""));
  const newText = old60.slice(30).join("") + j({ epoch: "2000", loadedSeq: 70, n: 61, flagged: ["1059"] });
  trimmed.put(trimmed.newRoot, "epochs.json", newText);
  assert.equal(trimmed.run().code, 0);
  assert.equal(trimmed.output("epochs.json").toString(), newText);

  const gap = fixture();
  gap.put(gap.newRoot, "epochs.json", j({ epoch: "2000", loadedSeq: 9, n: 4 }));
  assertHold(gap, /not consecutive/);
});

const S1 = "76561198000000001";
const S4 = "76561198000000004";
const S5 = "76561198000000005";
const b = (rec: object): string => j({ v: 1, ...rec });

test("T4 legacy journals retain order, decisions and obsolete rows verbatim", () => {
  const f = fixture();
  const old = b({ k: "reserve", name: "alice", at: 500 }) + b({ k: "canon", name: "bob", at: 600 });
  const current = b({ k: "transfer", ticket: "old-ticket" })
    + b({ k: "bind", name: "alice", at: 2020, src: "TRANSFER", ticket: "old-ticket", sid: S1 })
    + b({ k: "release", name: "alice", at: 2050, by: "host", reason: "checked" })
    + b({ k: "disable", name: "carol", into: "bob", mergeId: "1000:2", at: 2150, by: "host", reason: "checked" });
  f.put(f.oldRoot, "identity/bindings.json", old);
  f.put(f.newRoot, "identity/bindings.json", current);
  assert.equal(f.run().code, 0);
  assert.equal(f.output("identity/bindings.json").toString(), old + current);
});

test("T5 ambiguous, partial and conflicting legacy state holds the cutover", () => {
  for (const row of [b({ k: "bind", name: "alice", sid: S1, at: 2050 }), b({ k: "unknown", name: "alice", at: 2050 }),
    b({ k: "release", name: "alice", at: 2050 }), b({ k: "reserve", name: "bob", at: 2100 }).trimEnd()]) {
    const f = fixture();
    f.put(f.oldRoot, "identity/bindings.json", b({ k: "reserve", name: "alice", at: 500 }));
    f.put(f.newRoot, "identity/bindings.json", row);
    assertHold(f, /bindings/);
  }
});

test("T6 entitlement journal keeps old lines when the new one is empty; the later memo wins", () => {
  const f = fixture();
  const journal = j({ k: "act", realm: REALM, src: "modx", acct: "alice", prod: "p", o: "o1", at: 900 });
  f.put(f.oldRoot, "entitlements-journal.json", journal);
  f.put(f.newRoot, "entitlements-journal.json", "");
  const oldMemo = j({ k: "set", o: "w1", f: "alice", at: 1, m: "old note" });
  const newMemo = j({ k: "set", o: "w1", f: "alice", at: 2, m: "new note" });
  f.put(f.oldRoot, "wanted-memos.json", oldMemo);
  f.put(f.newRoot, "wanted-memos.json", newMemo);
  assert.equal(f.run().code, 0);
  assert.equal(f.output("entitlements-journal.json").toString(), journal);
  const memos = f.output("wanted-memos.json").toString();
  assert.equal(memos, oldMemo + newMemo);
  const last = new Map<string, string>();
  for (const line of memos.split("\n").filter((l) => l !== "")) {
    const r = JSON.parse(line) as { o: string; f: string; m: string };
    last.set(`${r.o}/${r.f}`, r.m);
  }
  assert.equal(last.get("w1/alice"), "new note");
});

test("T7 older new heartbeat, newer old catalog, new-root durable.json and unknown shared files are HOLDs", () => {
  const hb = fixture();
  hb.put(hb.newRoot, "heartbeat.json", j({ ts: 1400, epoch: "2100", seq: 14, realmId: REALM }));
  assertHold(hb, /heartbeat is older/);

  const cat = fixture();
  const oldCat = cat.put(cat.oldRoot, "catalog.json", "{\"items\":[1]}\n");
  cat.put(cat.newRoot, "catalog.json", "{\"items\":[2]}\n");
  fs.utimesSync(oldCat, new Date(), new Date(Date.now() + 60_000));
  assertHold(cat, /modified after/);

  const durable = fixture();
  durable.put(durable.newRoot, "durable.json", j({ realmId: REALM, epoch: "2100", seq: 1, ts: 1 }));
  assertHold(durable, /unknown writer/);

  const unknown = fixture();
  unknown.put(unknown.oldRoot, "mystery.json", "a\n");
  unknown.put(unknown.newRoot, "mystery.json", "b\n");
  assertHold(unknown, /unknown file/);
});

test("T7g the heartbeat is one row of this realm, whichever root it comes from", () => {
  const beat = { ts: 2500, epoch: "2100", seq: 14, realmId: REALM };
  for (const both of [true, false]) {
    for (const text of [`${j(beat)}\n`, j({ ...beat, realmId: "other" }), j(beat) + j(beat)]) {
      const f = fixture();
      if (!both) fs.rmSync(path.join(f.oldRoot, "heartbeat.json"));
      f.put(f.oldRoot, "events-20260601.json", ev("1000", "server.note", {}));
      f.put(f.newRoot, "events-20260702.json", ev("2000", "server.note", {}));
      f.put(f.newRoot, "heartbeat.json", text);
      assertHold(f, /heartbeat\.json: not one row|another realm/);
    }
  }
});

test("T6a a paid slot of another realm is a HOLD, also where only the new root has the journal", () => {
  const f = fixture();
  f.put(f.newRoot, "entitlements-journal.json", j({ k: "off", realm: "other", src: "m", acct: "bob", prod: "p", gen: 3 }));
  assertHold(f, /entitlements-journal\.json.*another realm/);
});

test("T7a the default list the server wrote by itself never replaces the host's own", () => {
  for (const name of ["catalog.json", "whitelist.json"]) {
    const text = fs.readFileSync(new URL(`fixtures/default-${name}`, import.meta.url), "utf8");
    for (const written of [text, text.replaceAll("\n", "\r\n"), text.slice(0, -1)]) {
      const f = fixture();
      f.put(f.oldRoot, name, "{\"items\":[1]}\n");
      f.put(f.newRoot, name, written);
      assert.equal(f.run().code, 0, name);
      assert.equal(f.output(name).toString(), "{\"items\":[1]}\n");
    }
    const edited = fixture();
    edited.put(edited.oldRoot, name, text);
    edited.put(edited.newRoot, name, "{\"items\":[2]}\n");
    assert.equal(edited.run().code, 0, name);
    assert.equal(edited.output(name).toString(), "{\"items\":[2]}\n");
  }
});

test("T7e a default list an admin chose after the split stays; reading it again is no choice", () => {
  for (const [name, type] of [["catalog.json", "admin.catalog"], ["whitelist.json", "admin.whitelist"]] as const) {
    const text = fs.readFileSync(new URL(`fixtures/default-${name}`, import.meta.url), "utf8");
    for (const field of ["price", "reload"]) {
      const f = fixture();
      f.put(f.oldRoot, name, "{\"items\":[1]}\n");
      f.put(f.newRoot, name, text);
      f.put(f.newRoot, "events-20260702.json", ev("2000", type, { field }));
      assert.equal(f.run().code, 0, name);
      assert.equal(f.output(name).toString(), field === "price" ? text : "{\"items\":[1]}\n");
    }
  }
});

test("T7f a start that epochs.json does not list is a HOLD", () => {
  const byLedger = fixture();
  byLedger.put(byLedger.newRoot, "recovery/ledger/2050000.json", "{}\n");
  assertHold(byLedger, /2050000.*does not list/);
  const byEvent = fixture();
  byEvent.put(byEvent.newRoot, "events-20260702.json", ev("2050", "server.started", { loadedSeq: 9 }));
  assertHold(byEvent, /2050.*does not list/);
});

test("T7c source-caps.json in both roots follows the new root, unless the old one was edited later", () => {
  const f = fixture();
  const old = f.put(f.oldRoot, "source-caps.json", "{\"v\":1}\n");
  f.put(f.newRoot, "source-caps.json", "{\"v\":2}\n");
  assert.equal(f.run().code, 0);
  assert.equal(f.output("source-caps.json").toString(), "{\"v\":2}\n");
  fs.rmSync(f.out, { recursive: true });
  fs.utimesSync(old, new Date(), new Date(Date.now() + 60_000));
  assertHold(f, /source-caps\.json.*modified after/);
});

test("T7d a merge the MOD itself left unfinished is a HOLD", () => {
  const marked = fixture();
  marked.put(marked.newRoot, "migration-merge.json", "{\"end\":true}\n");
  marked.put(marked.newRoot, "migration-merge/half-1.json", "x\n");
  assertHold(marked, /start the server once/);
  const copies = fixture();
  copies.put(copies.newRoot, "migration-merge/half-1.json", "x\n");
  assertHold(copies, /move that folder to a backup/);
});

test("T7b a HOLD is resolved on copies of the roots, which go through every check again", () => {
  const f = fixture();
  f.put(f.oldRoot, "mystery.json", "a\n");
  f.put(f.newRoot, "mystery.json", "b\n");
  assert.equal(codeOf(f), 2);
  const manual = path.join(f.tmp, "manual");
  f.put(manual, "mystery.json", "decided\n");
  fs.rmSync(f.out, { recursive: true });
  assert.equal(codeOf(f, ["--manual", manual]), 1);
  assert.ok(!fs.existsSync(f.out));
  const c = copyFixture(f);
  fs.rmSync(path.join(c.oldRoot, "mystery.json"));
  c.put(c.newRoot, "mystery.json", "decided\n");
  const r = c.run();
  assert.equal(r.code, 0, r.stdout);
  assert.equal(c.output("mystery.json").toString(), "decided\n");
  assert.equal(fs.readFileSync(path.join(f.newRoot, "mystery.json"), "utf8"), "b\n");

  // a copy that keeps modification times keeps the "old root edited later" HOLD until the file is fixed
  const cat = fixture();
  const oldCat = cat.put(cat.oldRoot, "catalog.json", "{\"items\":[1]}\n");
  cat.put(cat.newRoot, "catalog.json", "{\"items\":[2]}\n");
  fs.utimesSync(oldCat, new Date(), new Date(Date.now() + 60_000));
  assertHold(copyFixture(cat), /modified after/);
});

test("T8 missing switch, --out inside a root, or a single root exits 1 with no output", () => {
  const noSwitch = fixture();
  fs.rmSync(path.join(noSwitch.z, "MinidoracatEconomy.switch"));
  assert.equal(noSwitch.run().code, 1);
  assert.ok(!fs.existsSync(noSwitch.out));

  const inside = fixture();
  const target = path.join(inside.oldRoot, "merged");
  const before = treeHash(inside.oldRoot);
  assert.equal(run(["--old", inside.oldRoot, "--new", inside.newRoot, "--out", target], { env: {}, stdout: () => {}, stderr: () => {} }), 1);
  assert.ok(!fs.existsSync(target));
  const modStorage = path.join(inside.z, "mod_storage", "elsewhere");
  assert.equal(run(["--old", inside.oldRoot, "--new", inside.newRoot, "--out", modStorage], { env: {}, stdout: () => {}, stderr: () => {} }), 1);
  assert.ok(!fs.existsSync(modStorage));
  assert.equal(treeHash(inside.oldRoot), before);

  const single = fixture();
  fs.rmSync(path.join(single.z, "mod_storage"), { recursive: true });
  assert.equal(single.run().code, 1);
  assert.ok(!fs.existsSync(single.out));
  assert.deepEqual(fs.readdirSync(single.tmp).sort(), ["Zomboid"]);
});

test("T9 --state: offset past the end, off a line boundary, or a bad prefix line is a HOLD", () => {
  const cases: [string, (text: string) => number, RegExp][] = [
    ["past", (t) => t.length + 10, /past the end/],
    ["unaligned", (t) => t.indexOf("\n") + 3, /line boundary/],
    ["badline", (t) => t.length, /not an event/],
  ];
  for (const [name, offsetOf, pattern] of cases) {
    const f = fixture();
    const text = ev("1100", "file.header") + (name === "badline" ? "garbage\n" : "") + ev("1100", "tx.committed");
    f.put(f.oldRoot, "events-20251201.json", text);
    const state = path.join(f.tmp, "state");
    f.put(state, "checkpoint.json", JSON.stringify({ file: "events-20251201.json", offset: offsetOf(text), nextIndex: 1, currentEpoch: "1100", loadedSeq: 5, realmId: REALM }));
    const r = f.run(["--state", state]);
    assert.equal(r.code, 2, name);
    assert.ok((f.report().holds as { reason: string }[]).some((h) => pattern.test(h.reason)), name);
  }
  const ok = fixture();
  const text = ev("1100", "file.header") + ev("1100", "tx.committed");
  ok.put(ok.oldRoot, "events-20251201.json", text);
  ok.put(ok.oldRoot, "companion-state/checkpoint.json", JSON.stringify({ file: "events-20251201.json", offset: text.length, nextIndex: 2, currentEpoch: "1100", loadedSeq: 5, realmId: REALM }));
  assert.equal(ok.run().code, 0);
  assert.ok(!fs.existsSync(path.join(ok.out, "MinidoracatEconomy", "companion-state")));
});

test("T10 CRLF files are carried byte for byte", () => {
  const f = fixture();
  const crlf = (s: string): string => s.replaceAll("\n", "\r\n");
  f.put(f.oldRoot, "epochs.json", crlf(j({ epoch: "1000", loadedSeq: 0, n: 1 }) + j({ epoch: "1100", loadedSeq: 5, n: 2 })));
  f.put(f.newRoot, "epochs.json", crlf(j({ epoch: "2000", loadedSeq: 9, n: 3 }) + j({ epoch: "2100", loadedSeq: 12, n: 4 })));
  f.put(f.oldRoot, "events-20251201.json", crlf(ev("1100", "a")));
  f.put(f.newRoot, "events-20251201.json", crlf(ev("2000", "b")));
  const oldB = crlf(b({ k: "bind", name: "alice", sid: S1, src: "LOGIN", at: 500 }));
  const newB = crlf(b({ k: "bind", name: "erin", sid: S4, src: "LOGIN", at: 2050 }) + b({ k: "bind", name: "frank", sid: S5, src: "NEWGAME", at: 2150 }));
  f.put(f.oldRoot, "identity/bindings.json", oldB);
  f.put(f.newRoot, "identity/bindings.json", newB);
  const r = f.run();
  assert.equal(r.code, 0, r.stdout);
  for (const rel of ["epochs.json", "events-20251201.json", "identity/bindings.json"]) {
    const expected = Buffer.concat([fs.readFileSync(path.join(f.oldRoot, rel)), fs.readFileSync(path.join(f.newRoot, rel))]);
    assert.deepEqual(f.output(rel), expected, rel);
  }
  assert.ok(f.output("heartbeat.json").equals(fs.readFileSync(path.join(f.newRoot, "heartbeat.json"))));
});

// ---------- round 1 review (M1-M10) ----------

function order(orderId: string, amount = 100): OrderRequest {
  return { orderId, steamId64: S1, username: "alice", currency: "survivor", points: amount, amount, rateSnapshot: 1, rateVersion: 1 };
}

function inboxFile(req: OrderRequest, hash: string | null = payloadHash(req)): string {
  return JSON.stringify({ ...req, ...(hash === null ? {} : { payloadHash: hash }), createdAt: 1 });
}

function codeOf(f: Fixture, extra: string[] = []): number {
  return f.run(extra).code;
}

function holdsOf(f: Fixture): string[] {
  return (f.report().holds as { reason: string }[]).map((h) => h.reason);
}

/** The documented way out of a HOLD: copy the whole Zomboid layout elsewhere and fix the copy. */
function copyFixture(f: Fixture): Fixture {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "merge-roots-copy-"));
  const z = path.join(tmp, "Zomboid");
  fs.cpSync(f.z, z, { recursive: true, preserveTimestamps: true });
  const oldRoot = path.join(z, "Lua", "MinidoracatEconomy");
  const newRoot = path.join(z, "mod_storage", "minidoracateconomyfor42", "MinidoracatEconomy");
  const out = path.join(tmp, "out");
  return {
    z, oldRoot, newRoot, out, tmp, put: f.put,
    run(extra = []) {
      let stdout = "", stderr = "";
      const code = run(["--old", oldRoot, "--new", newRoot, "--out", out, ...extra], {
        env: {}, now: NOW, stdout: (s) => { stdout += `${s}\n`; }, stderr: (s) => { stderr += `${s}\n`; },
      });
      return { code, stdout, stderr };
    },
    output: (rel) => fs.readFileSync(path.join(out, "MinidoracatEconomy", ...rel.split("/"))),
    report: () => JSON.parse(fs.readFileSync(path.join(out, "merge-report.json"), "utf8")) as Record<string, unknown>,
  };
}

test("M1 every carried path needs an output; a fixed copy is checked like the original", () => {
  const f = fixture();
  f.put(f.newRoot, "epochs.json", "{broken\n");
  f.put(f.oldRoot, "identity/bindings.json", b({ k: "bind", name: "alice", sid: S1, src: "LOGIN", at: 500 }));
  f.put(f.newRoot, "identity/bindings.json", b({ k: "bind", name: "erin", sid: S4, src: "LOGIN", at: 2050 }));
  assert.equal(codeOf(f), 2);
  assert.ok(holdsOf(f).some((h) => h.includes("identity/bindings.json")), JSON.stringify(holdsOf(f)));
  assert.ok(!fs.existsSync(path.join(f.out, "MinidoracatEconomy")));

  // A copy fixed into a broken chain still holds: the fix itself is checked.
  const c = copyFixture(f);
  c.put(c.newRoot, "epochs.json", j({ epoch: "2000", loadedSeq: 9, n: 3 }) + j({ epoch: "2100", loadedSeq: 12, n: 5 }));
  assert.equal(codeOf(c), 2);
  const fixed = copyFixture(f);
  fixed.put(fixed.newRoot, "epochs.json", j({ epoch: "2000", loadedSeq: 9, n: 3 }) + j({ epoch: "2100", loadedSeq: 12, n: 4 }));
  assert.equal(codeOf(fixed), 0, JSON.stringify(fs.existsSync(path.join(fixed.out, "merge-report.json")) ? holdsOf(fixed) : []));
});

test("M2 legacy wallet evidence does not depend on an identity export", () => {
  const f = fixture();
  const row = ev("2100", "identity.merged", { mergeId: "2100:5", alias: "alice", into: "bob", txId: "2100:5" });
  f.put(f.newRoot, "events-20251202.json", row);
  assert.equal(f.run().code, 0);
  assert.equal(f.output("events-20251202.json").toString(), row);
  const chain = fixture();
  chain.put(chain.newRoot, "events-20251202.json", row + ev("2100", "identity.merged", { mergeId: "2100:6", alias: "bob", into: "carol" }));
  assertHold(chain, /identity\.merged/);
  // rolled back with its world and done once more: the same two again, never two others
  const again = fixture();
  again.put(again.newRoot, "events-20251202.json", row + ev("2100", "identity.merged", { mergeId: "2100:6", alias: "alice", into: "bob" }));
  assert.equal(again.run().code, 0);
  const other = fixture();
  other.put(other.newRoot, "events-20251202.json", row + ev("2100", "identity.merged", { mergeId: "2100:6", alias: "alice", into: "carol" }));
  assertHold(other, /identity\.merged/);
});

test("M3 every carried NDJSON/JSON file is checked whatever branch it takes", () => {
  const cases: [string, (f: Fixture) => void, RegExp][] = [
    ["single-root events without LF", (f) => { f.put(f.newRoot, "events-20251203.json", ev("2000", "a").trimEnd()); }, /does not end with LF/],
    ["bad JSON line", (f) => { f.put(f.oldRoot, "events-20251201.json", ev("1100", "a")); f.put(f.newRoot, "events-20251201.json", "garbage\n"); }, /not a JSON object/],
    ["identical but bad", (f) => { f.put(f.oldRoot, "audit/202511.json", "x\n"); f.put(f.newRoot, "audit/202511.json", "x\n"); }, /not a JSON object/],
    ["newer catalog that does not parse", (f) => { f.put(f.oldRoot, "catalog.json", "{\"items\":[]}\n"); f.put(f.newRoot, "catalog.json", "{\"items\":[\n"); }, /does not parse/],
    ["empty old bindings", (f) => { f.put(f.oldRoot, "identity/bindings.json", ""); f.put(f.newRoot, "identity/bindings.json", b({ k: "bind", name: "erin", sid: S4, src: "LOGIN", at: 2050 })); }, /old root bindings is empty/],
    ["old-only receipts from a split epoch", (f) => { f.put(f.oldRoot, "receipts/bob/202512.json", ev("2000", "r")); }, /^G2:/],
    ["old-only per-epoch file of a split epoch", (f) => { f.put(f.oldRoot, "recovery/ledger/2100000.json", j({ t: "recovery.ledger", v: 1, k: "life", l: "a", s: 1, life: 1 })); }, /^G2:/],
  ];
  for (const [name, setup, pattern] of cases) {
    const f = fixture();
    setup(f);
    assert.equal(codeOf(f), 2, name);
    assert.ok(!fs.existsSync(path.join(f.out, "MinidoracatEconomy")), name);
    assert.ok(holdsOf(f).some((h) => pattern.test(h)), `${name}: ${JSON.stringify(holdsOf(f))}`);
  }
});

test("M4 inbox orders must verify against their payloadHash and the old index", () => {
  const mismatch = fixture();
  const state = path.join(mismatch.tmp, "state");
  mismatch.put(mismatch.oldRoot, "inbox/ord7.json", inboxFile(order("ord7", 200)));
  mismatch.put(state, "orders.json", JSON.stringify({ ord7: { hash: payloadHash(order("ord7", 100)), at: 1 } }));
  assert.equal(codeOf(mismatch, ["--state", state]), 2);
  assert.ok(holdsOf(mismatch).some((h) => /ord7.*index/.test(h)), JSON.stringify(holdsOf(mismatch)));

  // The candidate companion recovers an unindexed file whose recorded payloadHash verifies (reconcileInboxIndex).
  const unindexed = fixture();
  const st2 = path.join(unindexed.tmp, "state");
  unindexed.put(unindexed.oldRoot, "inbox/ord8.json", inboxFile(order("ord8")));
  unindexed.put(st2, "orders.json", "{}");
  assert.equal(codeOf(unindexed, ["--state", st2]), 0);

  const cases: [string, string, RegExp][] = [
    ["inbox/ord9.json", inboxFile(order("ord9"), null), /payloadHash/],
    ["inbox/ord9.json", inboxFile(order("other")), /orderId/],
    ["inbox/ord9.json", inboxFile(order("ord9"), "0".repeat(64)), /payloadHash/],
  ];
  for (const [rel, content, pattern] of cases) {
    const f = fixture();
    f.put(f.oldRoot, rel, content);
    assert.equal(codeOf(f), 2, content);
    assert.ok(holdsOf(f).some((h) => pattern.test(h)), JSON.stringify(holdsOf(f)));
  }

  const probe = fixture();
  probe.put(probe.newRoot, "inbox/ec-listing.txt", "probe\n");
  assert.equal(codeOf(probe), 0);
  assert.equal(probe.output("inbox/ec-listing.txt").toString(), "probe\n");
});

test("M5 a new append file repeating an old line is a HOLD", () => {
  const f = fixture();
  const shared = ev("1100", "tx.committed", { seq: 6 });
  f.put(f.oldRoot, "events-20251201.json", ev("1100", "file.header") + shared);
  f.put(f.newRoot, "events-20251201.json", shared + ev("2000", "tx.committed", { seq: 10 }));
  assert.equal(codeOf(f), 2);
  assert.ok(holdsOf(f).some((h) => /repeats an old-root line/.test(h)), JSON.stringify(holdsOf(f)));
});

test("M6 epochs chain must stay unique and ordered; the new root needs realm evidence", () => {
  const dup = fixture();
  dup.put(dup.newRoot, "epochs.json", j({ epoch: "2000", loadedSeq: 9, n: 3 }) + j({ epoch: "2000", loadedSeq: 10, n: 4 }));
  assert.equal(codeOf(dup), 2);
  assert.ok(holdsOf(dup).some((h) => /epochs\.json/.test(h)), JSON.stringify(holdsOf(dup)));

  const noRealm = fixture();
  noRealm.put(noRealm.newRoot, "heartbeat.json", j({ ts: 2500, epoch: "2100", seq: 14 }));
  assert.equal(codeOf(noRealm), 2);
  assert.ok(holdsOf(noRealm).some((h) => /^G3:/.test(h)), JSON.stringify(holdsOf(noRealm)));
});

test("M7 a directory where a file is expected is a HOLD", () => {
  const f = fixture();
  fs.mkdirSync(path.join(f.oldRoot, "identity", "bindings.json"), { recursive: true });
  f.put(f.newRoot, "identity/bindings.json", b({ k: "bind", name: "erin", sid: S4, src: "LOGIN", at: 2050 }));
  assert.equal(codeOf(f), 2);
  assert.ok(holdsOf(f).some((h) => /directory/.test(h)), JSON.stringify(holdsOf(f)));
});

test("M8 the old companion state must agree with the old root", () => {
  const text = ev("1100", "file.header") + ev("1100", "server.started", { loadedSeq: 5 }) + ev("1100", "tx.committed", { seq: 6 });
  const cp = { file: "events-20251201.json", offset: Buffer.byteLength(text), nextIndex: 2, currentEpoch: "1100", loadedSeq: 5, realmId: REALM };
  const cases: [string, (f: Fixture) => void, object, RegExp][] = [
    ["no nextIndex", () => {}, { nextIndex: undefined }, /malformed/],
    ["other realm", () => {}, { realmId: "realm-B" }, /realm/],
    ["earlier new events", (f) => { f.put(f.newRoot, "events-20251130.json", ev("2000", "a")); }, {}, /before the checkpoint/],
    ["bad orders.json", (f) => { f.put(path.join(f.tmp, "state"), "orders.json", "{\"x\":1}"); }, {}, /orders\.json/],
  ];
  for (const [name, setup, patch, pattern] of cases) {
    const f = fixture();
    f.put(f.oldRoot, "events-20251201.json", text);
    const state = path.join(f.tmp, "state");
    f.put(state, "checkpoint.json", JSON.stringify({ ...cp, ...patch }));
    setup(f);
    assert.equal(codeOf(f, ["--state", state]), 2, name);
    assert.ok(holdsOf(f).some((h) => pattern.test(h)), `${name}: ${JSON.stringify(holdsOf(f))}`);
  }
  const ok = fixture();
  ok.put(ok.oldRoot, "events-20251201.json", text);
  ok.put(path.join(ok.tmp, "state"), "checkpoint.json", JSON.stringify(cp));
  assert.equal(codeOf(ok, ["--state", path.join(ok.tmp, "state")]), 0);
});

test("M9 --out inside --state exits 1 before creating anything", () => {
  const f = fixture();
  const dir = path.join(f.tmp, "side");
  fs.mkdirSync(dir);
  const out = path.join(dir, "out");
  const code = run(["--old", f.oldRoot, "--new", f.newRoot, "--out", out, "--state", dir], { env: {}, stdout: () => {}, stderr: () => {} });
  assert.equal(code, 1);
  assert.deepEqual(fs.readdirSync(dir), []);
  assert.deepEqual(fs.readdirSync(f.tmp).sort(), ["Zomboid", "side"]);
});

test("R1 identity/whitelist.json is checked as the old companion's header/rows/end export", () => {
  // Exactly what d6575480 accounts.ts:253-256 writes: header, one {id,u,s} row per whitelist id, end line.
  const header = { type: "whitelist", v: 1, serverName: "srv", generatedAt: 1700, count: 2, invalidSteamIds: 1 };
  const rows = `${JSON.stringify({ id: 1, u: "alice", s: S1 })}\n${JSON.stringify({ id: 2, u: "bob", s: "" })}\n`;
  const full = `${JSON.stringify(header)}\n${rows}${JSON.stringify({ type: "end", count: 2 })}\n`;
  const ok = fixture();
  ok.put(ok.oldRoot, "identity/whitelist.json", full);
  assert.equal(codeOf(ok), 0);
  assert.equal(ok.output("identity/whitelist.json").toString(), full);

  const cases: [string, string][] = [
    ["truncated", `${JSON.stringify(header)}\n${rows}`],
    ["short", `${JSON.stringify(header)}\n${JSON.stringify({ id: 1, u: "alice", s: S1 })}\n${JSON.stringify({ type: "end", count: 2 })}\n`],
    ["no LF", full.trimEnd()],
  ];
  for (const [name, content] of cases) {
    const f = fixture();
    f.put(f.oldRoot, "identity/whitelist.json", content);
    assert.equal(codeOf(f), 2, name);
    assert.ok(holdsOf(f).some((h) => /whitelist/.test(h)), `${name}: ${JSON.stringify(holdsOf(f))}`);
  }
});

test("R2 the old companion's durable.json of a split epoch merges; another realm or an unknown epoch holds", () => {
  const durable = (rec: object): string => `${JSON.stringify({ realmId: REALM, epoch: "2100", seq: 3, ts: 2600, ...rec })}\n`;
  const ok = fixture();
  ok.put(ok.oldRoot, "durable.json", durable({}));
  ok.put(ok.oldRoot, "inbox/ord1.json", inboxFile(order("ord1")));
  assert.equal(codeOf(ok), 0, JSON.stringify(fs.existsSync(path.join(ok.out, "merge-report.json")) ? holdsOf(ok) : []));
  assert.equal(ok.output("durable.json").toString(), durable({}));

  const cases: [string, object][] = [["other realm", { realmId: "realm-B" }], ["unknown epoch", { epoch: "9999" }], ["bad seq", { seq: -1 }]];
  for (const [name, patch] of cases) {
    const f = fixture();
    f.put(f.oldRoot, "durable.json", durable(patch));
    assert.equal(codeOf(f), 2, name);
    assert.ok(holdsOf(f).some((h) => /durable\.json/.test(h)), `${name}: ${JSON.stringify(holdsOf(f))}`);
  }
});

test("R5 epochs: pre-counter lines only at the head, the first counted start is 1 after them", () => {
  const cases: [string, string, string][] = [
    ["counted after pre-counter lines starts at 2", j({ epoch: "1000", loadedSeq: 0 }) + j({ epoch: "1100", loadedSeq: 5, n: 2 }), j({ epoch: "2000", loadedSeq: 9, n: 3 }) + j({ epoch: "2100", loadedSeq: 12, n: 4 })],
    ["pre-counter line after a counted one", j({ epoch: "1000", loadedSeq: 0, n: 1 }) + j({ epoch: "1100", loadedSeq: 5 }), j({ epoch: "2000", loadedSeq: 9, n: 2 }) + j({ epoch: "2100", loadedSeq: 12, n: 3 })],
    ["a short file missing its first line", j({ epoch: "1100", loadedSeq: 5, n: 2 }), j({ epoch: "2000", loadedSeq: 9, n: 3 }) + j({ epoch: "2100", loadedSeq: 12, n: 4 })],
  ];
  for (const [name, oldText, newText] of cases) {
    const f = fixture();
    f.put(f.oldRoot, "epochs.json", oldText);
    f.put(f.newRoot, "epochs.json", newText);
    assert.equal(codeOf(f), 2, name);
    assert.ok(holdsOf(f).some((h) => /epochs\.json/.test(h)), `${name}: ${JSON.stringify(holdsOf(f))}`);
  }
  const legacy = fixture();
  legacy.put(legacy.oldRoot, "epochs.json", j({ epoch: "1000", loadedSeq: 0 }) + j({ epoch: "1100", loadedSeq: 5 }));
  legacy.put(legacy.newRoot, "epochs.json", j({ epoch: "2000", loadedSeq: 9, n: 1 }) + j({ epoch: "2100", loadedSeq: 12, n: 2 }));
  assert.equal(codeOf(legacy), 0);
});

test("R6 the checkpoint's epoch and loadedSeq must match the last start inside its prefix", () => {
  const text = ev("1100", "file.header") + ev("1100", "server.started", { loadedSeq: 5 }) + ev("1100", "tx.committed", { seq: 6 });
  const f = fixture();
  f.put(f.oldRoot, "events-20251201.json", text);
  const state = path.join(f.tmp, "state");
  // epoch 1000 / loadedSeq 0 agrees with epochs.json, but the prefix was written by the 1100 start
  f.put(state, "checkpoint.json", JSON.stringify({ file: "events-20251201.json", offset: Buffer.byteLength(text), nextIndex: 2, currentEpoch: "1000", loadedSeq: 0, realmId: REALM }));
  assert.equal(codeOf(f, ["--state", state]), 2);
  assert.ok(holdsOf(f).some((h) => /server\.started/.test(h)), JSON.stringify(holdsOf(f)));
});

test("R7 inbox files go through the candidate companion's content checks before the hash", () => {
  const f = fixture();
  const raw = { ...order("ord9"), sourceName: null };
  const parsed = parseOrderRequest(raw);
  assert.ok(parsed !== null);
  f.put(f.oldRoot, "inbox/ord9.json", JSON.stringify({ ...raw, payloadHash: payloadHash(parsed), createdAt: 1 }));
  assert.equal(codeOf(f), 2);
  assert.ok(holdsOf(f).some((h) => /ord9/.test(h)), JSON.stringify(holdsOf(f)));
});

test("R8 a linked checkpoint.json or orders.json in --state exits 1, even when dangling", (t) => {
  const f = fixture();
  const state = path.join(f.tmp, "state");
  fs.mkdirSync(state);
  const link = path.join(state, "orders.json");
  try {
    fs.symlinkSync(path.join(f.tmp, "missing.json"), link, "file");
  } catch {
    try {
      fs.symlinkSync(path.join(f.tmp, "missing-dir"), link, "junction");
    } catch (err) {
      t.skip(`cannot create a link here: ${String(err)}`);
      return;
    }
  }
  assert.equal(codeOf(f, ["--state", state]), 1);
  assert.ok(!fs.existsSync(f.out));

  // a junction higher up the --state path redirects it just the same
  const g = fixture();
  const real = path.join(g.tmp, "real");
  fs.mkdirSync(path.join(real, "sub"), { recursive: true });
  try {
    fs.symlinkSync(real, path.join(g.tmp, "linked"), "junction");
  } catch (err) {
    t.skip(`cannot create a junction here: ${String(err)}`);
    return;
  }
  assert.equal(codeOf(g, ["--state", path.join(g.tmp, "linked", "sub")]), 1);
  assert.ok(!fs.existsSync(g.out));
});
