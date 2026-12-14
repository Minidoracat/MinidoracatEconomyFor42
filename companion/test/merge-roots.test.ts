import { test } from "node:test";
import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { run } from "../src/merge-roots.ts";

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
  f.put(f.newRoot, "events-20251201.json", ev("2000", "file.header") + ev("2000", "exchange.deposited", { orderId: "ord1" }) + "not json\n");
  f.put(f.oldRoot, "audit/202512.json", ev("1100", "admin.x"));
  f.put(f.newRoot, "audit/202512.json", ev("2100", "admin.y"));
  f.put(f.oldRoot, "inbox/ord1.json", "{}");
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
  assert.deepEqual(f.output("inbox/ord1.json"), Buffer.from("{}"));
  assert.deepEqual(f.output("heartbeat.json"), fs.readFileSync(path.join(f.newRoot, "heartbeat.json")));
  assert.deepEqual([treeHash(f.oldRoot), treeHash(f.newRoot)], before);
  const report = f.report();
  assert.deepEqual(report.settledOrders, [{ orderId: "ord1", type: "exchange.deposited", epoch: "2000", inboxFileInOldRoot: true }]);
  assert.deepEqual(report.heartbeat, { ts: 2500, ageMs: NOW - 2500 });
  assert.equal((report.reviews as string[]).length, 1);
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
const S2 = "76561198000000002";
const S3 = "76561198000000003";
const S4 = "76561198000000004";
const S5 = "76561198000000005";
const ROUNDED = "76561198000000016";
const EXACT_OF_ROUNDED = "76561198000000017";
const b = (rec: object): string => j({ v: 1, ...rec });

/** Last-wins replay of the fields the assertions need (ECIdentity.lua apply). */
function replay(text: string): { names: Map<string, string>; disputes: Map<string, string>; canon: Map<string, string> } {
  const names = new Map<string, string>(), disputes = new Map<string, string>(), canon = new Map<string, string>();
  for (const line of text.split("\n").filter((l) => l !== "")) {
    const r = JSON.parse(line) as Record<string, string | boolean>;
    if (r.k === "bind") names.set(r.name as string, r.sid as string);
    if (r.k === "reserve") names.set(r.name as string, "reserved");
    if (r.k === "conflict") { if (r.clear === true) disputes.delete(r.name as string); else disputes.set(r.name as string, r.sid as string); }
    if (r.k === "canon" && (!canon.has(r.sid as string) || r.replace === true)) canon.set(r.sid as string, r.name as string);
  }
  return { names, disputes, canon };
}

test("T4 bindings: segment A verbatim, later lines filtered against the old root", () => {
  const f = fixture();
  const oldText = b({ k: "import", at: 500, by: "admin", src: "IMPORT" })
    + b({ k: "bind", name: "alice", sid: S1, exact: true, src: "IMPORT", at: 500 })
    + b({ k: "reserve", name: "bob", src: "IMPORT", at: 500 })
    + b({ k: "bind", name: "carol", sid: S2, exact: true, src: "IMPORT", at: 500 })
    + b({ k: "conflict", name: "carol", sid: S3, reason: "SID_MISMATCH", src: "IMPORT", at: 500 })
    + b({ k: "canon", sid: S1, name: "alice", rule: "admin", src: "ADMIN", at: 600 })
    + b({ k: "bind", name: "dave", sid: ROUNDED, src: "NEWGAME", at: 700 });
  const segA = b({ k: "bind", name: "erin", sid: S4, exact: true, src: "COMPANION", at: 2050 });
  const same = b({ k: "bind", name: "alice", sid: S1, exact: true, src: "COMPANION", at: 2110 });
  const fresh = b({ k: "bind", name: "frank", sid: S5, exact: true, src: "COMPANION", at: 2110 });
  const upgrade = b({ k: "bind", name: "dave", sid: EXACT_OF_ROUNDED, exact: true, src: "COMPANION", from: "NEWGAME", at: 2110 });
  const reservedClash = b({ k: "bind", name: "bob", sid: S2, exact: true, src: "COMPANION", at: 2110 });
  const sidClash = b({ k: "bind", name: "carol", sid: S3, exact: true, src: "COMPANION", at: 2110 });
  const conflictClear = b({ k: "conflict", name: "carol", clear: true, src: "COMPANION", at: 2110 });
  const reimport = b({ k: "import", at: 2110, by: "companion", src: "COMPANION", gen: 1 });
  const autoPrimary = b({ k: "primary", sid: S5, name: "frank", rule: "single", src: "POLICY", at: 2120 });
  const adminClash = b({ k: "canon", sid: S1, name: "zed", rule: "admin", src: "ADMIN", replace: true, at: 2130 });
  const adminNew = b({ k: "canon", sid: S5, name: "frank", rule: "admin", src: "ADMIN", at: 2140 });
  f.put(f.oldRoot, "identity/bindings.json", oldText);
  f.put(f.newRoot, "identity/bindings.json",
    segA + same + fresh + upgrade + reservedClash + sidClash + conflictClear + reimport + autoPrimary + adminClash + adminNew);
  const r = f.run();
  assert.equal(r.code, 0, r.stdout + r.stderr);
  const merged = f.output("identity/bindings.json").toString();
  assert.equal(merged, oldText + segA + fresh + upgrade + adminNew);
  const st = replay(merged);
  assert.equal(st.names.get("bob"), "reserved");
  assert.equal(st.names.get("carol"), S2);
  assert.equal(st.disputes.get("carol"), S3);
  assert.equal(st.canon.get(S1), "alice");
  assert.equal(st.names.get("dave"), EXACT_OF_ROUNDED);
  const bindings = f.report().bindings as { stats: Record<string, number>; contradictions: { name: string; kind: string }[] };
  assert.deepEqual(bindings.contradictions.map((c) => `${c.kind}:${c.name}`).sort(), ["bind:bob", "bind:carol", "canon:zed"]);
  assert.equal(bindings.stats.segmentA, 1);
  assert.equal(bindings.stats.droppedSameAsOld, 1);
  assert.ok(!r.stdout.includes("7656119"), "stdout must not carry SteamIDs");
});

test("T5 bindings: a later import while the old root was never imported, or a bad new line, is a HOLD", () => {
  const imp = fixture();
  imp.put(imp.oldRoot, "identity/bindings.json", b({ k: "bind", name: "alice", sid: S1, src: "LOGIN", at: 500 }));
  imp.put(imp.newRoot, "identity/bindings.json", b({ k: "bind", name: "erin", sid: S4, src: "LOGIN", at: 2050 })
    + b({ k: "import", at: 2110, by: "companion", src: "COMPANION" }));
  assertHold(imp, /never imported/);

  const bad = fixture();
  bad.put(bad.oldRoot, "identity/bindings.json", b({ k: "bind", name: "alice", sid: S1, src: "LOGIN", at: 500 }));
  bad.put(bad.newRoot, "identity/bindings.json", b({ k: "bind", name: "erin", sid: S4, src: "LOGIN", at: 2050 }) + "{\"v\":1,\"k\":\"bind\"\n");
  assertHold(bad, /line 2 is malformed/);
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

test("T7b a --manual file resolves its path's HOLD and is carried verbatim", () => {
  const f = fixture();
  f.put(f.oldRoot, "mystery.json", "a\n");
  f.put(f.newRoot, "mystery.json", "b\n");
  const manual = path.join(f.tmp, "manual");
  f.put(manual, "mystery.json", "decided\n");
  const r = f.run(["--manual", manual]);
  assert.equal(r.code, 0, r.stdout);
  assert.equal(f.output("mystery.json").toString(), "decided\n");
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
