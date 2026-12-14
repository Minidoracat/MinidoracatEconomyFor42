// Offline merge of a split storage root: a server that ran the 42.22.2 MOD on engine 42.23 has the
// old tree <zomboid>/Lua/MinidoracatEconomy and the new tree <zomboid>/mod_storage/.../MinidoracatEconomy,
// with appends since the engine update in the new tree. This tool reads both (never writes, moves or
// deletes them) and builds one tree in a fresh --out directory; anything it cannot decide is a HOLD.
//
//   node --env-file-if-exists=.env src/merge-roots.ts --out <dir> [--old <dir>] [--new <dir>]
//        [--state <old companion state dir>]
//
// Exit 1: precondition failed, nothing written. Exit 2: HOLD, only the report is written.
// A HOLD is resolved on copies, never through a side channel: copy the whole <zomboid> layout
// (both roots and the switch marker) elsewhere, fix the copies, and rerun with --old/--new pointing
// at them, so the fixed files go through every check again.
// Exit 0: <out>/MinidoracatEconomy, <out>/merge-report.json, <out>/sha256-manifest.txt.
// Every output file is a byte slice or concatenation of source bytes; nothing is re-serialized.
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { parseArgs } from "node:util";
import {
  assertNoSymlinkSegments, containsPath, ECONOMY_SUBDIR, LEGACY_SEGMENTS, pathsOverlap, RC4_SEGMENTS, realDestination, samePath, SWITCH_MARKER,
} from "./config.ts";
import { errorCode, errorMessage, isCheckpoint } from "./events.ts";
import { isReservedOrderId, parseIndex, verifyInboxContent } from "./orders.ts";

type Json = Record<string, unknown>;

interface Hold {
  reason: string;
}

interface Line {
  start: number;
  /** Exclusive, after the LF when there is one. */
  end: number;
  /** Without CR/LF; null when the bytes are not UTF-8. */
  text: string | null;
}

interface Layout {
  zomboidDir: string;
  oldRoot: string;
  newRoot: string;
  out: string;
  state?: string;
}

interface EpochRec {
  epoch: string;
  loadedSeq: number;
  n?: number;
  flagged?: string[];
}

interface IdRec {
  k: string;
  at: number | undefined;
  src: string;
  name: string;
  sid: string;
  sidNum: number;
  exact: boolean;
  rule: unknown;
  replace: boolean;
}

interface Binding {
  reserved: boolean;
  text: string;
  sid: number;
  exact: boolean;
}

interface Decision {
  name: string;
  admin: boolean;
}

interface IdState {
  names: Map<string, Binding>;
  /** Names currently bound per SteamID (ECIdentity bySid), for the one-account rule of first sight. */
  bySid: Map<number, Set<string>>;
  canon: Map<string, Decision>;
  primaries: Map<string, Decision>;
  imported: boolean;
}

interface Tree {
  files: Map<string, string>;
  dirs: Set<string>;
}

/** The part of the old companion's orders.json (orders.ts parseIndex) the inbox check needs. */
type OrderIndex = Map<string, { hash: string }>;

interface FileEntry {
  path: string;
  class: string;
  rule: string;
  oldBytes?: number;
  newBytes?: number;
  outBytes?: number;
  oldLines?: number;
  newLines?: number;
  outLines?: number;
}

export interface RunOptions {
  env?: NodeJS.ProcessEnv;
  now?: number;
  stdout?: (line: string) => void;
  stderr?: (line: string) => void;
}

const REPORT_FILE = "merge-report.json";
const MANIFEST_FILE = "sha256-manifest.txt";
const STATE_SUBDIR = "companion-state";
const EVENT_FILE = /^events-\d{8}\.json$/;
const APPEND = /^(?:events-\d{8}\.json|audit\/\d{6}\.json|(?:market|receipts|recovery)\/[^/]+\/\d{6}\.json)$/;
const PER_EPOCH = /^recovery\/(?:ledger|parts)\/\d{7,}\.json$/;
// Written by the old companion or the host, never by the old MOD: one in the new root has an unknown writer.
// inbox/ec-listing.txt is the MOD's own listing probe (ECExchange.lua PROBE), not an order.
const OLD_ONLY = /^(?:durable\.json|identity\/whitelist\.json|inbox\/(?!ec-listing\.txt$).+|icons\/.+)$/;
const INBOX_ORDER = /^inbox\/([^/]+)\.json$/;
const NEW_WINS = new Set(["catalog.json", "whitelist.json"]);
const RESERVED_DIRS = new Set(["receipts", "market", "recovery", "inbox"]);
const BINDINGS = "identity/bindings.json";
const EPOCHS = "epochs.json";
const ENTITLEMENTS = "entitlements-journal.json";
const MEMOS = "wanted-memos.json";
const HEARTBEAT = "heartbeat.json";
const NDJSON = new Set(["append", "per-epoch", EPOCHS, BINDINGS, ENTITLEMENTS, MEMOS]);
const JSON_DOCS = new Set(["catalog.json", "whitelist.json", HEARTBEAT, "durable.json"]);
const DURABLE = "durable.json";
const ID_WHITELIST = "identity/whitelist.json";
const HOLD_HINT = "To resolve a HOLD, copy the whole zomboid layout (both roots and the switch marker) elsewhere keeping modification times (cp -a, robocopy /COPY:DAT /DCOPY:T), fix the copies, and rerun with --old/--new pointing at them and a new --out.";
// Mirrors ECServer.lua S.EPOCHS_KEEP / 2, ECIdentity.lua Id.MAX_LINES, ECEntitlements.lua E.JOURNAL_MAX_LINES.
const EPOCHS_TRIM_KEEP = 30;
const BINDINGS_MAX_LINES = 100000;
const JOURNAL_MAX_LINES = 10000;
const SID_EXACT = /^7656119\d{10}$/;
const SID_DIGITS = /^\d+$/;
const CONTROL = /[\u0000-\u001f\u007f-\u009f]/;
const UTF8 = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });

// ---------- bytes and lines ----------

function lines(buf: Buffer): Line[] {
  const out: Line[] = [];
  let start = 0;
  while (start < buf.length) {
    const nl = buf.indexOf(0x0a, start);
    const end = nl < 0 ? buf.length : nl + 1;
    let stop = nl < 0 ? buf.length : nl;
    if (stop > start && buf[stop - 1] === 0x0d) stop--;
    let text: string | null;
    try { text = UTF8.decode(buf.subarray(start, stop)); } catch { text = null; }
    out.push({ start, end, text });
    start = end;
  }
  return out;
}

function lineCount(buf: Buffer): number {
  let n = 0;
  for (let i = buf.indexOf(0x0a); i >= 0; i = buf.indexOf(0x0a, i + 1)) n++;
  return buf.length > 0 && buf[buf.length - 1] !== 0x0a ? n + 1 : n;
}

function endsLF(buf: Buffer): boolean {
  return buf.length === 0 || buf[buf.length - 1] === 0x0a;
}

function isObj(v: unknown): v is Json {
  return typeof v === "object" && v !== null && !Array.isArray(v);
}

function record(text: string | null): Json | null {
  if (text === null) return null;
  try {
    const v: unknown = JSON.parse(text);
    return isObj(v) ? v : null;
  } catch {
    return null;
  }
}

function sha256(buf: Buffer): string {
  return crypto.createHash("sha256").update(buf).digest("hex");
}

function isInt(v: unknown, lo: number): v is number {
  return typeof v === "number" && Number.isInteger(v) && v >= lo;
}

function isDir(p: string): boolean {
  try { return fs.statSync(p).isDirectory(); } catch { return false; }
}

function existsAny(p: string): boolean {
  try { fs.lstatSync(p); return true; } catch { return false; }
}

/** rel ("a/b.json") -> absolute path; symbolic links and special files are holds, not followed. */
function walk(root: string, label: string, hold: (reason: string) => void): Tree {
  const files = new Map<string, string>();
  const dirs = new Set<string>();
  const visit = (dir: string, rel: string): void => {
    for (const d of fs.readdirSync(dir, { withFileTypes: true })) {
      const r = rel === "" ? d.name : `${rel}/${d.name}`;
      const abs = path.join(dir, d.name);
      if (d.isSymbolicLink()) hold(`${label} tree has a symbolic link at ${r}`);
      else if (d.isDirectory()) { dirs.add(r); visit(abs, r); }
      else if (d.isFile()) files.set(r, abs);
      else hold(`${label} tree has a special file at ${r}`);
    }
  };
  visit(root, "");
  return { files, dirs };
}

function classOf(rel: string): string {
  if (rel.startsWith(`${STATE_SUBDIR}/`)) return STATE_SUBDIR;
  if (rel === "identity/merge-plan.json") return "merge-plan";
  if (OLD_ONLY.test(rel)) return "companion/host";
  if (PER_EPOCH.test(rel)) return "per-epoch";
  if (APPEND.test(rel)) return "append";
  if (rel === EPOCHS || rel === BINDINGS || rel === ENTITLEMENTS || rel === MEMOS || rel === HEARTBEAT || NEW_WINS.has(rel)) return rel;
  return "other";
}

// ---------- epochs.json (old ECServer.lua:386-399 trim, candidate ECServer.lua:295-309 parse) ----------

function parseEpochs(buf: Buffer): EpochRec[] | null {
  const out: EpochRec[] = [];
  for (const l of lines(buf)) {
    const r = record(l.text);
    if (r === null) return null;
    const { epoch, loadedSeq, n, flagged } = r;
    if (typeof epoch !== "string" || epoch === "" || !isInt(loadedSeq, 0)) return null;
    if (n !== undefined && !isInt(n, 1)) return null;
    if (flagged !== undefined && !(Array.isArray(flagged) && flagged.every((e) => typeof e === "string"))) return null;
    out.push({ epoch, loadedSeq, ...(n === undefined ? {} : { n }), ...(flagged === undefined ? {} : { flagged: flagged as string[] }) });
  }
  return out;
}

/**
 * The chain must read like ECServer wrote it: each epoch once, ascending. Lines without `n` are
 * pre-counter history and can only lead the file. Every start writes n = 1 + the largest n in the
 * file (candidate ECServer.lua:390-395, old :386-391), so the first counted line after pre-counter
 * lines is 1; a trim keeps the newest EPOCHS_TRIM_KEEP lines plus the new start with their numbers,
 * so only a file of more lines than that may start above 1. Each later counted line is the previous + 1.
 */
function chainProblem(recs: EpochRec[]): string | undefined {
  if (recs.length === 0) return "no epoch line";
  const seen = new Set<string>();
  let prev: EpochRec | undefined;
  for (const r of recs) {
    if (seen.has(r.epoch)) return `epoch ${r.epoch} appears twice`;
    seen.add(r.epoch);
    if (prev !== undefined && !(Number(r.epoch) > Number(prev.epoch))) return `epoch ${r.epoch} does not follow ${prev.epoch}`;
    if (r.n === undefined) {
      if (prev?.n !== undefined) return `epoch ${r.epoch} has no start number after counted lines`;
    } else if (prev === undefined) {
      if (r.n !== 1 && recs.length <= EPOCHS_TRIM_KEEP) return `first start number is ${r.n} in a file too short to be trimmed`;
    } else if (prev.n === undefined) {
      if (r.n !== 1) return `first start number after pre-counter lines is ${r.n}, not 1`;
    } else if (r.n !== prev.n + 1) return `start number ${r.n} does not follow ${prev.n}`;
    prev = r;
  }
  return undefined;
}

function sameEpoch(a: EpochRec, b: EpochRec): boolean {
  return a.epoch === b.epoch && a.loadedSeq === b.loadedSeq && a.n === b.n && JSON.stringify(a.flagged ?? null) === JSON.stringify(b.flagged ?? null);
}

interface EpochPlan {
  split: EpochRec[];
  /** Split epochs as numbers, ascending; [0] is E1. */
  splitNums: number[];
  out?: Buffer;
  rule: string;
}

function planEpochs(oldBuf: Buffer | undefined, newBuf: Buffer | undefined, hold: (reason: string, p?: string) => void): EpochPlan | undefined {
  if (newBuf === undefined) {
    hold("new root has no epochs.json: the split epochs cannot be determined");
    return undefined;
  }
  const oldRecs = oldBuf === undefined ? [] : parseEpochs(oldBuf);
  const newRecs = parseEpochs(newBuf);
  // Everything downstream (G2, bindings segments) depends on the split epochs, so these are global.
  if (oldRecs === null || newRecs === null) {
    hold(`epochs.json: ${oldRecs === null ? "old" : "new"} root has a malformed or empty line`);
    return undefined;
  }
  const oldSet = new Set(oldRecs.map((r) => r.epoch));
  let k = 0;
  while (k < newRecs.length && oldSet.has(newRecs[k]?.epoch ?? "")) k++;
  const split = newRecs.slice(k);
  if (split.length === 0 || split.some((r) => oldSet.has(r.epoch))) {
    hold("epochs.json: no split epoch, or old-root epochs interleaved with split epochs in the new root");
    return undefined;
  }
  const splitNums = split.map((r) => Number(r.epoch)).sort((a, b) => a - b);
  if (splitNums.some((e) => !Number.isFinite(e))) {
    hold("epochs.json: a split epoch is not numeric");
    return undefined;
  }
  const e1 = splitNums[0] ?? Infinity;
  const g1 = oldRecs.some((r) => !(Number(r.epoch) < e1));
  if (g1) hold("G1: an old-root epoch is not older than the first split epoch (42.22.2 ran again after 42.23)");
  const oldMax = oldRecs.reduce((m, r) => Math.max(m, r.n ?? 0), 0);
  const gap = split.some((r, i) => r.n !== oldMax + 1 + i);
  if (gap) hold(`epochs.json: split-epoch start numbers are not consecutive from ${oldMax + 1}`, EPOCHS);
  const chain = g1 || gap ? undefined : chainProblem([...oldRecs, ...split]);
  if (chain !== undefined) {
    hold(`epochs.json: ${chain}`);
    return undefined;
  }
  // The file the merged tree carries must pass the same chain check on its own.
  const done = (out: Buffer, rule: string): EpochPlan | undefined => {
    const recs = parseEpochs(out);
    const problem = recs === null ? "a line is not an epoch record" : chainProblem(recs);
    if (problem === undefined) return { split, splitNums, out, rule };
    hold(`epochs.json: the merged file: ${problem}`);
    return undefined;
  };
  if (oldBuf === undefined) return done(newBuf, "new only");
  if (!endsLF(oldBuf) || !endsLF(newBuf)) {
    hold("epochs.json: a file does not end with LF", EPOCHS);
    return { split, splitNums, rule: "HOLD" };
  }
  if (k === 0) return done(Buffer.concat([oldBuf, newBuf]), "old + new (not trimmed)");
  if (k === EPOCHS_TRIM_KEEP && oldRecs.length >= 2 * EPOCHS_TRIM_KEEP
    && newRecs.slice(0, k).every((r, i) => { const o = oldRecs[oldRecs.length - k + i]; return o !== undefined && sameEpoch(r, o); })) {
    return done(newBuf, "new (trimmed: first 30 lines are the old tail)");
  }
  hold(`epochs.json: new root starts with ${k} old-root lines (expected 0, or ${EPOCHS_TRIM_KEEP} after a trim)`, EPOCHS);
  return { split, splitNums, rule: "HOLD" };
}

// ---------- identity/bindings.json (ECIdentity.lua apply, old :306-353) ----------

function validName(v: unknown): v is string {
  return typeof v === "string" && v !== "" && v.length <= 64 && !CONTROL.test(v);
}

function sidOf(text: string, exactOnly: boolean): number | undefined {
  if (text.length > 19 || !(exactOnly ? SID_EXACT : SID_DIGITS).test(text)) return undefined;
  const v = Number(text);
  return v > 0 && Number.isFinite(v) && Number.isInteger(v) ? v : undefined;
}

/** The record ECIdentity's apply() accepts, or null where it returns false. */
function idRec(r: Json | null): IdRec | null {
  if (r === null || r.v !== 1) return null;
  const sid = typeof r.sid === "string" ? r.sid : "";
  const base: IdRec = {
    k: typeof r.k === "string" ? r.k : "", at: typeof r.at === "number" ? r.at : undefined,
    src: typeof r.src === "string" ? r.src : "?", name: "", sid, sidNum: 0,
    exact: r.exact === true, rule: r.rule, replace: r.replace === true,
  };
  if (base.k === "import") return base;
  if (base.k === "primary" || base.k === "canon") {
    const sidNum = sidOf(sid, base.k === "canon");
    return sidNum === undefined || !validName(r.name) ? null : { ...base, name: r.name, sidNum };
  }
  if (!validName(r.name)) return null;
  const name = r.name;
  if (base.k === "bind") {
    const sidNum = sidOf(sid, false);
    return sidNum === undefined ? null : { ...base, name, sidNum };
  }
  if (base.k === "reserve") return { ...base, name };
  if (base.k === "conflict") {
    if (r.clear === true) return { ...base, name };
    return sidOf(sid, true) === undefined || typeof r.reason !== "string" ? null : { ...base, name };
  }
  return null;
}

function newIdState(): IdState {
  return { names: new Map(), bySid: new Map(), canon: new Map(), primaries: new Map(), imported: false };
}

function setName(st: IdState, name: string, b: Binding): void {
  const prev = st.names.get(name);
  if (prev !== undefined && !prev.reserved) st.bySid.get(prev.sid)?.delete(name);
  st.names.set(name, b);
  if (b.reserved) return;
  let set = st.bySid.get(b.sid);
  if (set === undefined) { set = new Set(); st.bySid.set(b.sid, set); }
  set.add(name);
}

function idApply(st: IdState, r: IdRec): void {
  const decision = { name: r.name, admin: r.rule === "admin" };
  if (r.k === "import") st.imported = true;
  else if (r.k === "primary") st.primaries.set(r.sid, decision);
  else if (r.k === "canon") { if (!st.canon.has(r.sid) || r.replace) st.canon.set(r.sid, decision); }
  else if (r.k === "bind") setName(st, r.name, { reserved: false, text: r.sid, sid: r.sidNum, exact: r.exact });
  else if (r.k === "reserve") setName(st, r.name, { reserved: true, text: "", sid: 0, exact: false });
}

function replayBindings(buf: Buffer | undefined): IdState {
  const st = newIdState();
  for (const l of buf === undefined ? [] : lines(buf)) {
    const r = idRec(record(l.text));
    if (r !== null) idApply(st, r);
  }
  return st;
}

/**
 * SteamID64 values exceed 2^53, so neighbouring ids share one double (the "rounded" bindings of
 * ECIdentity): an exact binding is compared by its text, a rounded one by number.
 */
function sameSteam(b: Binding, text: string): boolean {
  return b.exact && SID_EXACT.test(text) ? b.text === text : b.sid === sidOf(text, false);
}

function otherNameOnSid(st: IdState, sid: number, name: string): string | undefined {
  for (const n of st.bySid.get(sid) ?? []) if (n !== name) return n;
  return undefined;
}

interface BindingsPlan {
  out?: Buffer;
  rule: string;
  stats: Json;
  contradictions: Json[];
}

/**
 * Old root wins (plan 2.3, D2): segment A (the lines of the start that created the new file, which
 * still saw the whole old file) is a continuation; later lines were written against the shadowed
 * new file only and are filtered against the replay of old + A.
 */
function planBindings(o: Buffer, n: Buffer, splitNums: number[], hold: (reason: string, p?: string) => void): BindingsPlan {
  const st = newIdState();
  const contradictions: Json[] = [];
  const oldLines = lines(o);
  let oldBad = 0;
  for (const l of oldLines) {
    const r = idRec(record(l.text));
    if (r === null) oldBad++;
    else idApply(st, r);
  }
  const newLines = lines(n);
  const recs: IdRec[] = [];
  let lastAt = -Infinity;
  for (let i = 0; i < newLines.length; i++) {
    const r = idRec(record(newLines[i]?.text ?? null));
    if (r === null || r.at === undefined) {
      hold(`${BINDINGS}: new root line ${i + 1} is malformed or of an unknown kind`, BINDINGS);
      return { rule: "HOLD", stats: {}, contradictions };
    }
    if (r.at < lastAt) {
      hold(`${BINDINGS}: new root line ${i + 1} goes back in time`, BINDINGS);
      return { rule: "HOLD", stats: {}, contradictions };
    }
    lastAt = r.at;
    recs.push(r);
  }
  if (!endsLF(o) || !endsLF(n)) {
    hold(`${BINDINGS}: a file does not end with LF`, BINDINGS);
    return { rule: "HOLD", stats: {}, contradictions };
  }
  let aEnd = 0;
  const firstAt = recs[0]?.at;
  if (firstAt !== undefined) {
    const idx = splitNums.findLastIndex((e) => e <= firstAt);
    if (idx < 0) {
      hold(`${BINDINGS}: the first new-root line predates the first split epoch`, BINDINGS);
      return { rule: "HOLD", stats: {}, contradictions };
    }
    const next = splitNums[idx + 1] ?? Infinity;
    while (aEnd < recs.length && (recs[aEnd]?.at ?? Infinity) < next) aEnd++;
  }
  for (let i = 0; i < aEnd; i++) idApply(st, recs[i] as IdRec);
  const damaged = oldBad > 0 && !st.imported;
  const pieces: Buffer[] = [o, n.subarray(0, newLines[aEnd - 1]?.end ?? 0)];
  let kept = 0, same = 0, policy = 0;
  for (let i = aEnd; i < recs.length; i++) {
    const r = recs[i] as IdRec;
    let keep = false;
    let clash: string | undefined;
    if (r.k === "import") {
      if (!st.imported) hold(`${BINDINGS}: a later split-epoch start imported while the old root was never imported`, BINDINGS);
      policy++;
    } else if (r.k === "conflict") {
      policy++;
    } else if (r.k === "canon" || r.k === "primary") {
      if (r.rule !== "admin") policy++;
      else {
        // An admin decision only counts for a name the merged state binds to that SteamID; a canon
        // is keyed by the exact SteamID text (ECIdentity.lua settle), never by the rounded number.
        const b = st.names.get(r.name);
        const cur = (r.k === "canon" ? st.canon : st.primaries).get(r.sid);
        const bound = b !== undefined && !b.reserved && (r.k === "canon" ? b.exact && b.text === r.sid : sameSteam(b, r.sid));
        if (!bound) clash = r.k === "canon" ? "name has no exact binding to this SteamID in the merged bindings" : "name not bound to this SteamID in the merged bindings";
        else if (cur?.admin === true) {
          if (cur.name === r.name) same++;
          else clash = `${r.k} already decided by an admin as ${cur.name}`;
        } else if (r.k === "canon" && cur !== undefined && !r.replace) clash = `canon without replace cannot override ${cur.name}`;
        else keep = true;
      }
    } else if (r.k === "bind") {
      const b = st.names.get(r.name);
      if (b === undefined) {
        // The multi-account sandbox option is not on disk; assume the default (off), as firstSight does.
        const other = r.src === "LOGIN" ? otherNameOnSid(st, r.sidNum, r.name) : undefined;
        if (r.src === "LOGIN" && (st.imported || damaged)) clash = "first sight after an import (strict mode)";
        else if (other !== undefined) clash = `first sight of a SteamID already bound to ${other} (one account)`;
        else keep = true;
      } else if (b.reserved) clash = "reserved";
      else if (b.text === r.sid && b.exact === r.exact) same++;
      else if (!b.exact && r.exact && b.sid === r.sidNum) keep = true;
      else clash = `bound to ${b.text}${b.exact ? "" : " (rounded)"}`;
    } else if (r.k === "reserve") {
      const b = st.names.get(r.name);
      if (b === undefined) keep = true;
      else if (b.reserved) same++;
      else clash = `bound to ${b.text}`;
    }
    if (keep) {
      idApply(st, r);
      const l = newLines[i] as Line;
      pieces.push(n.subarray(l.start, l.end));
      kept++;
    }
    if (clash !== undefined) contradictions.push({ line: i + 1, kind: r.k, name: r.name, sid: r.sid, src: r.src, rule: r.rule ?? null, state: clash });
  }
  if (oldLines.length + newLines.length > BINDINGS_MAX_LINES) hold(`${BINDINGS}: more than ${BINDINGS_MAX_LINES} lines`, BINDINGS);
  const stats = {
    oldLines: oldLines.length, oldUnusableLines: oldBad, oldImported: damaged || st.imported,
    newLines: newLines.length, segmentA: aEnd, kept, droppedSameAsOld: same, droppedRecomputed: policy,
    contradictions: contradictions.length,
  };
  return { out: Buffer.concat(pieces), rule: "old + segment A + filtered later lines (old root wins)", stats, contradictions };
}

// ---------- line formats of the other concatenated files ----------

function luaInt(v: unknown): boolean {
  return typeof v === "number" && Number.isInteger(v) && v > -1e15 && v < 1e15;
}

/** ECEntitlements.lua parseLine. */
function entitlementOk(r: Json | null): r is Json {
  if (r === null || typeof r.realm !== "string" || typeof r.src !== "string" || typeof r.acct !== "string" || typeof r.prod !== "string") return false;
  if (r.k === "act") return typeof r.o === "string" && luaInt(r.at);
  return r.k === "off" && luaInt(r.gen);
}

/** Candidate ECWanted.lua memoLoad: any other line stops the memo writer. */
function memoOk(r: Json | null): boolean {
  if (r === null || typeof r.o !== "string" || typeof r.f !== "string") return false;
  return (r.k === "set" && typeof r.m === "string" && typeof r.at === "number") || r.k === "del";
}

/** Format problem of a file about to be written (whatever rule produced it), or undefined. */
function integrity(rel: string, buf: Buffer): string | undefined {
  const cls = classOf(rel);
  if (NDJSON.has(cls)) {
    if (!endsLF(buf)) return "does not end with LF";
    const ls = lines(buf);
    // ECEntitlements parseLine skips a blank line; every other reader stops or skips silently.
    const bad = ls.findIndex((l) => !(cls === ENTITLEMENTS && l.text === "") && record(l.text) === null);
    if (bad >= 0) return `line ${bad + 1} is not a JSON object in strict UTF-8`;
    if (cls === EPOCHS && parseEpochs(buf) === null) return "a line is not an epoch record";
    if (cls === BINDINGS && ls.length > BINDINGS_MAX_LINES) return `more than ${BINDINGS_MAX_LINES} lines`;
    if (cls === ENTITLEMENTS && ls.length > JOURNAL_MAX_LINES) return `more than ${JOURNAL_MAX_LINES} lines`;
    if (cls === ENTITLEMENTS && ls.some((l) => l.text !== "" && !entitlementOk(record(l.text)))) return "a line the server would refuse";
    if (cls === MEMOS && ls.some((l) => !memoOk(record(l.text)))) return "a line the server would refuse";
    return undefined;
  }
  if (rel === ID_WHITELIST) return whitelistProblem(buf);
  if (JSON_DOCS.has(rel)) {
    let v: unknown;
    try { v = JSON.parse(UTF8.decode(buf)); } catch { return "does not parse as strict UTF-8 JSON"; }
    if (rel === HEARTBEAT && !(isObj(v) && typeof v.ts === "number")) return "has no ts";
  }
  return undefined;
}

/** The old companion's identity export (d6575480 accounts.ts:253-256): header, `count` {id,u,s} rows, end line. */
function whitelistProblem(buf: Buffer): string | undefined {
  if (!endsLF(buf)) return "does not end with LF";
  const ls = lines(buf);
  if (ls.some((l) => l.text === null)) return "is not strict UTF-8";
  const recs = ls.map((l) => record(l.text));
  const head = recs[0];
  const end = recs[recs.length - 1];
  if (recs.length < 2 || head?.type !== "whitelist" || head.v !== 1 || !isInt(head.count, 0)) return "has no whitelist header line";
  if (end?.type !== "end" || end.count !== head.count) return "has no end line with the header's count (truncated?)";
  const rows = recs.slice(1, -1);
  if (rows.length !== head.count) return `has ${rows.length} rows where the header says ${head.count}`;
  const bad = rows.findIndex((r) => r === null || !Number.isSafeInteger(r.id) || typeof r.u !== "string" || typeof r.s !== "string");
  return bad < 0 ? undefined : `row ${bad + 1} is not an {id,u,s} record`;
}

/**
 * The old companion keeps writing the world save's watermark into the old root after the split
 * (d6575480 index.ts publishPending), so its epoch may be a split epoch; it must still be this
 * world's: the old realm, an epoch either root knows, a non-negative integer seq.
 */
function durableProblem(buf: Buffer, realm: string | undefined, epochs: Set<string>): string | undefined {
  let v: unknown;
  try { v = JSON.parse(UTF8.decode(buf)); } catch { return "does not parse as strict UTF-8 JSON"; }
  if (!isObj(v)) return "is not a JSON object";
  if (realm === undefined || v.realmId !== realm) return "realmId is not the old root's realm";
  if (typeof v.epoch !== "string" || !epochs.has(v.epoch)) return "epoch is not in either root's epochs.json";
  if (!isInt(v.seq, 0) || !Number.isSafeInteger(v.seq)) return "seq is not a non-negative integer";
  return undefined;
}

/**
 * An old-root inbox order must be one the candidate companion verifies (orders.ts
 * verifyInboxContent, the content half of readVerifiedInboxFile) with a recorded payloadHash
 * and, when the old index knows the order, the same payload.
 */
function inboxProblem(orderId: string, buf: Buffer, index: OrderIndex | undefined): string | undefined {
  let raw: unknown;
  try { raw = JSON.parse(UTF8.decode(buf)); } catch { return "is not strict UTF-8 JSON"; }
  const content = verifyInboxContent(orderId, raw);
  if (content === null) return `is an order file the companion refuses (shape, orderId ${orderId}, fields or payloadHash)`;
  if (!content.hasRecordedHash) return "has no recorded payloadHash, so the companion cannot verify it";
  const known = index?.get(orderId);
  if (known !== undefined && known.hash !== content.hash) {
    return `the old companion index (orders.json) records ${known.hash === "" ? "no" : "another"} payloadHash for ${orderId}`;
  }
  return undefined;
}

/** G4: what the candidate companion refuses to start with. */
function g4(label: string, rel: string, size: number, hold: (reason: string) => void): void {
  if (rel.endsWith(".pending.json") && size > 0) hold(`G4: ${label} has a non-empty ${rel}`);
  const segs = rel.split("/");
  if (RESERVED_DIRS.has(segs[0] ?? "") && segs.slice(1).some((s) => isReservedOrderId(s.split(".", 1)[0] ?? ""))) {
    hold(`G4: ${label} has a reserved name in ${rel}`);
  }
}

// ---------- companion state (plan 2.2: the checkpoint must stay valid against the old root bytes) ----------

interface StateCheck {
  info: Json;
  index?: OrderIndex;
  /** The checkpoint's cursor into the old root, when it is in range. */
  cursor?: { file: string; offset: number };
}

/**
 * Strict UTF-8 JSON of a state file, or the reason it is not; absent only when lstat says ENOENT.
 * A link (dangling or not) or a non-file throws: the state must not be redirected (exit 1).
 */
function readStateJson(p: string): { value: unknown } | { error: string } | undefined {
  let st: fs.Stats;
  try { st = fs.lstatSync(p); } catch (err) {
    if (errorCode(err) === "ENOENT") return undefined;
    throw new Error(`cannot inspect ${p}: ${errorMessage(err)}`, { cause: err });
  }
  if (!st.isFile()) throw new Error(`${p} is a link or not a regular file; refusing redirected state`);
  let bytes: Buffer;
  try { bytes = fs.readFileSync(p); } catch (err) { return { error: errorMessage(err) }; }
  try { return { value: JSON.parse(UTF8.decode(bytes)) as unknown }; } catch (err) { return { error: errorMessage(err) }; }
}

/**
 * Read-only version of the candidate companion's legacy checkpoint load (events.ts
 * loadLegacyCheckpointFromFd): the cursor, counters, epoch and realm must still describe the old root.
 */
function checkState(
  dir: string, oldFiles: Map<string, string>, newFiles: Map<string, string>,
  oldRealm: string | undefined, oldEpochs: EpochRec[], hold: (reason: string) => void,
): StateCheck {
  const present = fs.readdirSync(dir).sort();
  const result: StateCheck = { info: { dir, files: present, checkpoint: "absent" } };
  const orders = readStateJson(path.join(dir, "orders.json"));
  if (orders !== undefined) {
    try {
      if ("error" in orders) throw new Error(orders.error);
      result.index = parseIndex(orders.value);
    } catch (err) {
      hold(`state: orders.json does not parse: ${errorMessage(err)}`);
    }
  }
  const raw = readStateJson(path.join(dir, "checkpoint.json"));
  if (raw === undefined) return result;
  if ("error" in raw || !isCheckpoint(raw.value)) {
    hold("state: checkpoint.json is malformed");
    result.info.checkpoint = "malformed";
    return result;
  }
  const cp = raw.value;
  result.info.checkpoint = { file: cp.file, offset: cp.offset, nextIndex: cp.nextIndex, currentEpoch: cp.currentEpoch ?? null };
  const cpRealm = cp.realmId ?? null;
  if (cpRealm !== null && oldRealm !== undefined && cpRealm !== oldRealm) hold("state: checkpoint realm differs from the old root's realm");
  const cpEpoch = cp.currentEpoch ?? null;
  if (cpEpoch !== null) {
    const rec = oldEpochs.find((r) => r.epoch === cpEpoch);
    if (rec === undefined) hold(`state: checkpoint epoch ${cpEpoch} is not in the old root's epochs.json`);
    else if (cp.loadedSeq !== undefined && cp.loadedSeq !== rec.loadedSeq) hold(`state: checkpoint loadedSeq ${cp.loadedSeq} differs from epochs.json (${rec.loadedSeq}) for epoch ${cpEpoch}`);
  }
  const file = cp.file;
  if (file === "") return result;
  for (const rel of newFiles.keys()) {
    if (EVENT_FILE.test(rel) && rel < file) hold(`state: new root has ${rel}, a day file before the checkpoint file ${file}`);
  }
  const abs = oldFiles.get(file);
  if (abs === undefined) {
    hold(`state: checkpoint names ${file}, which is not in the old root`);
    return result;
  }
  const buf = fs.readFileSync(abs);
  const offset = cp.offset;
  if (offset > buf.length) hold(`state: checkpoint offset ${offset} is past the end of ${file} (${buf.length} bytes)`);
  else if (offset > 0 && buf[offset - 1] !== 0x0a) hold(`state: checkpoint offset ${offset} is not at a line boundary of ${file}`);
  else {
    result.cursor = { file, offset };
    const prefix = buf.subarray(0, offset);
    const recs = lines(prefix).map((l) => record(l.text));
    const bad = recs.findIndex((r) => typeof r?.type !== "string");
    if (bad >= 0) hold(`state: line ${bad + 1} of the checkpointed prefix of ${file} is not an event`);
    else {
      const events = recs as Json[];
      const publicCount = events.filter((r) => r.type !== "file.header").length;
      if (publicCount > cp.nextIndex) hold(`state: checkpoint nextIndex ${cp.nextIndex} is below the ${publicCount} events of its prefix`);
      if (cpRealm !== null && events.some((r) => r.realmId !== undefined && r.realmId !== cpRealm)) hold(`state: the checkpointed prefix of ${file} has another realm`);
      if (typeof cp.prefixSha256 === "string" && cp.prefixSha256 !== sha256(prefix)) hold(`state: checkpoint prefixSha256 does not match ${file}`);
      startProblems(events, cpEpoch, cp.loadedSeq ?? 0).forEach((p) => hold(`state: ${file}: ${p}`));
    }
  }
  return result;
}

/**
 * The start facts of the checkpointed prefix against the checkpoint's epoch/loadedSeq, as
 * events.ts loadLegacyCheckpointFromFd judges them within the checkpoint file (no projection rebuild).
 */
function startProblems(events: Json[], cpEpoch: string | null, cpLoadedSeq: number): string[] {
  const out: string[] = [];
  let lastStart: Json | undefined;
  let trailing: string | undefined;
  for (const r of events) {
    const epoch = typeof r.epoch === "string" && r.epoch !== "" ? r.epoch : undefined;
    if (epoch !== undefined) trailing = epoch;
    if (r.type === "server.started" && epoch !== undefined && isInt(r.loadedSeq, 0)) lastStart = r;
    if (cpEpoch === null || epoch !== cpEpoch) continue;
    if (r.type === "file.header" && isInt(r.startedSeq, 0) && r.startedSeq !== cpLoadedSeq) out.push(`file.header startedSeq ${r.startedSeq} differs from the checkpoint loadedSeq ${cpLoadedSeq}`);
    if (isInt(r.seq, 0) && r.seq < cpLoadedSeq) out.push(`an event seq ${r.seq} of epoch ${cpEpoch} is below the checkpoint loadedSeq ${cpLoadedSeq}`);
  }
  if (lastStart !== undefined && (lastStart.epoch !== cpEpoch || lastStart.loadedSeq !== cpLoadedSeq)) {
    out.push(`the last server.started (${String(lastStart.epoch)}, loadedSeq ${String(lastStart.loadedSeq)}) differs from the checkpoint (${String(cpEpoch)}, loadedSeq ${cpLoadedSeq})`);
  }
  if (cpEpoch !== null && trailing !== undefined && trailing !== cpEpoch) out.push(`the trailing epoch ${trailing} differs from the checkpoint epoch ${cpEpoch}`);
  return out;
}

// ---------- the merge ----------

interface Merge {
  holds: Hold[];
  outputs: Map<string, Buffer>;
  report: Json;
  oldFiles: Map<string, string>;
  newFiles: Map<string, string>;
}

function epochOf(r: Json | null): number | undefined {
  const e = r?.epoch;
  return typeof e === "string" || typeof e === "number" ? Number(e) : undefined;
}

function merge(lay: Layout, now: number): Merge {
  const holds: Hold[] = [];
  const reviews: string[] = [];
  // Paths whose own hold explains why they have no output (the completeness check below).
  const heldPaths = new Set<string>();
  const hold = (reason: string, p?: string): void => {
    holds.push({ reason });
    if (p !== undefined) heldPaths.add(p);
  };
  const oldTree = walk(lay.oldRoot, "old root", hold);
  const newTree = walk(lay.newRoot, "new root", hold);
  const oldFiles = oldTree.files;
  const newFiles = newTree.files;
  const cache = new Map<string, Buffer>();
  const read = (abs: string | undefined): Buffer | undefined => {
    if (abs === undefined) return undefined;
    let b = cache.get(abs);
    if (b === undefined) { b = fs.readFileSync(abs); cache.set(abs, b); }
    return b;
  };

  for (const [label, mine, other] of [["old", oldTree, newTree], ["new", newTree, oldTree]] as const) {
    for (const d of mine.dirs) {
      if (other.files.has(d)) hold(`${d}: a directory in the ${label} root and a file in the other`);
      else if (d.endsWith(".json") || classOf(d) !== "other") hold(`${label} root has a directory at ${d}, where a file is expected`);
    }
  }

  for (const [label, files] of [["old root", oldFiles], ["new root", newFiles]] as const) {
    for (const [rel, abs] of files) g4(label, rel, fs.statSync(abs).size, hold);
  }

  const oldEpochsBuf = read(oldFiles.get(EPOCHS));
  const ep = planEpochs(oldEpochsBuf, read(newFiles.get(EPOCHS)), hold);
  const e1 = ep?.splitNums[0];
  const e2 = ep?.splitNums[1];

  // G3 and the split-epoch facts the operator must check by hand
  const hbRealm = record(lines(read(oldFiles.get(HEARTBEAT)) ?? Buffer.alloc(0))[0]?.text ?? null)?.realmId;
  let oldRealm = typeof hbRealm === "string" ? hbRealm : undefined;
  for (const rel of [...oldFiles.keys()].filter((r) => EVENT_FILE.test(r)).sort().reverse()) {
    if (oldRealm !== undefined) break;
    for (const l of lines(read(oldFiles.get(rel)) ?? Buffer.alloc(0)).reverse()) {
      const realm = record(l.text)?.realmId;
      if (typeof realm === "string") { oldRealm = realm; break; }
    }
  }
  const newRealms = new Set<string>();
  const settledOrders: Json[] = [];
  const identityMerged: Json[] = [];
  const laterMerges: Json[] = [];
  for (const [rel, abs] of newFiles) {
    if (!APPEND.test(rel) && rel !== HEARTBEAT) continue;
    for (const l of lines(read(abs) ?? Buffer.alloc(0))) {
      const r = record(l.text);
      if (r === null) continue;
      if (typeof r.realmId === "string") newRealms.add(r.realmId);
      if (!EVENT_FILE.test(rel)) continue;
      if ((r.type === "exchange.deposited" || r.type === "exchange.failed") && typeof r.orderId === "string") {
        settledOrders.push({ orderId: r.orderId, type: r.type, epoch: r.epoch ?? null, inboxFileInOldRoot: oldFiles.has(`inbox/${r.orderId}.json`) });
      } else if (r.type === "identity.merged") {
        identityMerged.push({ epoch: r.epoch ?? null, mergeId: r.mergeId ?? null, txId: r.txId ?? null, alias: r.alias ?? null, into: r.into ?? null });
        const e = epochOf(r);
        // Merges in segment A saw the whole old file; later ones may rest on bindings the merge drops.
        if (e2 !== undefined && !(e !== undefined && e < e2)) laterMerges.push(r);
      }
    }
  }
  if (oldRealm === undefined) hold("G3: the old root's realm is unknown (no heartbeat or event with realmId)");
  else if (newRealms.size === 0) hold("G3: the new root has no record naming its realm");
  else if ([...newRealms].some((r) => r !== oldRealm)) hold("G3: the new root has records of another realm");

  if (e1 !== undefined) {
    for (const [rel, abs] of oldFiles) {
      const cls = classOf(rel);
      if (cls === "per-epoch") {
        if (Number(path.posix.basename(rel, ".json")) >= e1) hold(`G2: old root has ${rel}, a file of a split epoch`);
      } else if (cls !== EPOCHS && cls !== STATE_SUBDIR && cls !== "merge-plan" && cls !== "companion/host") {
        // companion/host files are written by the old companion, which kept running after the split
        // (durable.json is checked on its own below); G2 is about the old MOD writing again.
        if (lines(read(abs) as Buffer).some((l) => (epochOf(record(l.text)) ?? -Infinity) >= e1)) {
          hold(`G2: old root ${rel} has a line from the first split epoch or later`);
        }
      }
    }
  }

  const oldEpochs = (oldEpochsBuf === undefined ? [] : parseEpochs(oldEpochsBuf)) ?? [];
  const knownEpochs = new Set([...oldEpochs, ...(ep?.split ?? [])].map((r) => r.epoch));
  const state = lay.state === undefined ? undefined : checkState(lay.state, oldFiles, newFiles, oldRealm, oldEpochs, hold);
  const checkOutput = (rel: string, buf: Buffer): string | undefined => {
    const problem = integrity(rel, buf);
    if (problem !== undefined) return problem;
    if (rel === DURABLE) return durableProblem(buf, oldRealm, knownEpochs);
    const order = INBOX_ORDER.exec(rel)?.[1];
    return order === undefined ? undefined : inboxProblem(order, buf, state?.index);
  };

  const outputs = new Map<string, Buffer>();
  const files: FileEntry[] = [];
  const excluded: string[] = [];
  let bindings: BindingsPlan | undefined;
  const rels = [...new Set([...oldFiles.keys(), ...newFiles.keys()])].sort();
  for (const rel of rels) {
    const oldAbs = oldFiles.get(rel);
    const newAbs = newFiles.get(rel);
    const o = read(oldAbs);
    const n = read(newAbs);
    const cls = classOf(rel);
    let out: Buffer | undefined;
    let rule: string;
    if (cls === STATE_SUBDIR || cls === "merge-plan") {
      rule = "not carried";
      excluded.push(rel);
    } else if (cls === "companion/host" && n !== undefined) {
      rule = "HOLD";
      hold(`${rel}: companion/host file in the new root (unknown writer)`, rel);
    } else if (o === undefined || n === undefined) {
      out = o ?? n;
      rule = o !== undefined ? "copy (old only)" : "copy (new only)";
    } else if (o.equals(n)) {
      out = o;
      rule = "identical";
    } else if (cls === "append") {
      rule = "old + new";
      const oldLines = new Set(lines(o).map((l) => o.toString("latin1", l.start, l.end)));
      if (!endsLF(o) || !endsLF(n)) hold(`${rel}: a file does not end with LF`, rel);
      else if (lines(n).some((l) => oldLines.has(n.toString("latin1", l.start, l.end)))) {
        hold(`${rel}: the new root's file repeats an old-root line (overlapping copy)`, rel);
      } else out = Buffer.concat([o, n]);
    } else if (cls === "per-epoch") {
      rule = "HOLD";
      hold(`${rel}: both roots have this epoch file with different bytes`, rel);
    } else if (cls === EPOCHS) {
      out = ep?.out;
      rule = ep?.rule ?? "HOLD";
    } else if (cls === BINDINGS) {
      rule = "HOLD";
      if (ep === undefined) hold(`${rel}: the split epochs are unknown, so the segments cannot be told apart`, rel);
      else if (o.length === 0) hold(`${rel}: the old root bindings is empty while the new root's is not`, rel);
      else {
        bindings = planBindings(o, n, ep.splitNums, hold);
        out = bindings.out;
        rule = bindings.rule;
        if (bindings.stats.oldUnusableLines !== 0 && bindings.stats.oldUnusableLines !== undefined) reviews.push(`${rel}: unusable old-root lines kept (both MOD versions skip them)`);
      }
    } else if (cls === ENTITLEMENTS || cls === MEMOS) {
      rule = "old + new";
      if (!endsLF(o) || !endsLF(n)) hold(`${rel}: a file does not end with LF`, rel);
      else if (cls === ENTITLEMENTS && lines(n).some((l) => l.text !== "" && record(l.text)?.realm !== oldRealm)) hold(`${rel}: new-root line of another realm`, rel);
      else out = Buffer.concat([o, n]);
    } else if (cls === HEARTBEAT) {
      const ot = record(lines(o)[0]?.text ?? null)?.ts;
      const nt = record(lines(n)[0]?.text ?? null)?.ts;
      rule = "new";
      if (typeof ot !== "number" || typeof nt !== "number") hold(`${rel}: unreadable ts`, rel);
      else if (nt < ot) hold(`${rel}: the new root's heartbeat is older than the old root's`, rel);
      else out = n;
    } else if (NEW_WINS.has(rel)) {
      rule = "new";
      if (fs.statSync(oldAbs as string).mtimeMs > fs.statSync(newAbs as string).mtimeMs) hold(`${rel}: the old root's copy was modified after the new root's (manual edit never took effect)`, rel);
      else out = n;
    } else {
      rule = "HOLD";
      hold(`${rel}: unknown file present in both roots`, rel);
    }
    if (out !== undefined) {
      const problem = checkOutput(rel, out);
      if (problem !== undefined) {
        hold(`${rel}: ${problem}`, rel);
        out = undefined;
        rule = `HOLD (${rule})`;
      }
    }
    if (out !== undefined) outputs.set(rel, out);
    files.push({
      path: rel, class: cls, rule,
      ...(o === undefined ? {} : { oldBytes: o.length, oldLines: lineCount(o) }),
      ...(n === undefined ? {} : { newBytes: n.length, newLines: lineCount(n) }),
      ...(out === undefined ? {} : { outBytes: out.length, outLines: lineCount(out) }),
    });
  }

  // Completeness: every carried path of either root ends up in the tree or in a hold.
  for (const rel of rels) {
    if (excluded.includes(rel) || outputs.has(rel) || heldPaths.has(rel)) continue;
    hold(`${rel}: no output`, rel);
  }

  // The checkpoint's cursor must still point at the same old bytes in the merged tree.
  const cursor = state?.cursor;
  if (cursor !== undefined) {
    const merged = outputs.get(cursor.file);
    const old = read(oldFiles.get(cursor.file));
    if (merged === undefined || old === undefined || merged.length < cursor.offset || !merged.subarray(0, cursor.offset).equals(old.subarray(0, cursor.offset))) {
      hold(`state: the merged ${cursor.file} does not start with the checkpointed ${cursor.offset} bytes of the old root's file`);
    }
    for (const [rel, buf] of outputs) {
      if (EVENT_FILE.test(rel) && rel < cursor.file && !(read(oldFiles.get(rel))?.equals(buf) ?? false)) {
        hold(`state: the merged ${rel}, a day file before the checkpoint file, is not the old root's file unchanged`);
      }
    }
  }

  if (laterMerges.length > 0) {
    const st = replayBindings(outputs.get(BINDINGS));
    for (const r of laterMerges) {
      const alias = typeof r.alias === "string" ? st.names.get(r.alias) : undefined;
      const into = typeof r.into === "string" ? st.names.get(r.into) : undefined;
      // ECMerge.lua mergeOne: both names bound exactly to the same SteamID text, which the event
      // carries in private.steamId; a present but unusable steamId is not "absent".
      const priv = r.private;
      const sid = priv === undefined ? undefined : isObj(priv) ? priv.steamId : null;
      const sidOk = sid === undefined || (typeof sid === "string" && SID_EXACT.test(sid));
      const agrees = sidOk && alias !== undefined && into !== undefined
        && alias.exact && into.exact && !alias.reserved && !into.reserved
        && alias.text === into.text && (sid === undefined || sid === alias.text);
      if (!agrees) {
        hold(`identity.merged txId ${String(r.txId ?? "?")} (${String(r.alias)} -> ${String(r.into)}, epoch ${String(r.epoch)}) does not match the merged bindings; check the world save before using this tree`);
      }
    }
  }

  const hbBuf = outputs.get(HEARTBEAT) ?? read(newFiles.get(HEARTBEAT)) ?? read(oldFiles.get(HEARTBEAT));
  const hbTs = hbBuf === undefined ? undefined : record(lines(hbBuf)[0]?.text ?? null)?.ts;
  const report: Json = {
    tool: "merge-roots",
    generatedAt: new Date(now).toISOString(),
    result: holds.length > 0 ? "HOLD" : "MERGED",
    oldRoot: lay.oldRoot,
    newRoot: lay.newRoot,
    holds,
    reviews,
    realmId: oldRealm ?? null,
    firstSplitEpoch: ep?.split.find((r) => Number(r.epoch) === e1)?.epoch ?? null,
    splitEpochs: ep?.split ?? [],
    heartbeat: typeof hbTs === "number" ? { ts: hbTs, ageMs: now - hbTs } : null,
    files,
    excluded,
    bindings: bindings === undefined ? null : { stats: bindings.stats, contradictions: bindings.contradictions },
    settledOrders,
    identityMerged,
    state: state?.info ?? null,
    ...(holds.length > 0 ? { onHold: HOLD_HINT } : {}),
  };
  return { holds, outputs, report, oldFiles, newFiles };
}

// ---------- CLI ----------

function resolveLayout(argv: string[], env: NodeJS.ProcessEnv): Layout {
  const { values: v } = parseArgs({
    args: argv,
    options: { old: { type: "string" }, new: { type: "string" }, out: { type: "string" }, state: { type: "string" } },
    strict: true,
    allowPositionals: false,
  });
  if (v.out === undefined) throw new Error("--out <dir> is required");
  const up = (p: string, segs: readonly string[]): string => path.resolve(p, ...segs.map(() => ".."));
  const envZomboid = path.resolve(env.ZOMBOID_DIR?.trim() || path.join(os.homedir(), "Zomboid"));
  const zomboidDir = v.old !== undefined ? up(v.old, LEGACY_SEGMENTS) : v.new !== undefined ? up(v.new, RC4_SEGMENTS) : envZomboid;
  const oldRoot = path.join(zomboidDir, ...LEGACY_SEGMENTS);
  const newRoot = path.join(zomboidDir, ...RC4_SEGMENTS);
  if (v.old !== undefined && !samePath(path.resolve(v.old), oldRoot)) throw new Error(`--old must be <zomboid>/${LEGACY_SEGMENTS.join("/")}`);
  if (v.new !== undefined && !samePath(path.resolve(v.new), newRoot)) throw new Error(`--new must be ${newRoot} (the same zomboid directory as the old root)`);
  if (!isDir(oldRoot) || !isDir(newRoot)) throw new Error(`both roots must exist (${oldRoot}, ${newRoot}); with one root follow the README cold move`);
  if (!fs.existsSync(path.join(zomboidDir, SWITCH_MARKER))) throw new Error(`${SWITCH_MARKER} is missing in ${zomboidDir}: stop the server and create it first`);
  assertNoSymlinkSegments(zomboidDir, LEGACY_SEGMENTS, "old root");
  assertNoSymlinkSegments(zomboidDir, RC4_SEGMENTS, "new root");
  if (pathsOverlap(realDestination(oldRoot), realDestination(newRoot))) throw new Error("the old and new roots resolve to the same or nested directories");
  if (v.state !== undefined) {
    // Every segment from the file-system root: a junction anywhere would redirect the state read.
    const abs = path.resolve(v.state);
    const fsRoot = path.parse(abs).root;
    assertNoSymlinkSegments(fsRoot, path.relative(fsRoot, abs).split(path.sep).filter((s) => s !== ""), "--state");
    if (!isDir(abs)) throw new Error(`--state ${v.state} is not a directory`);
  }
  const defaultState = path.join(oldRoot, STATE_SUBDIR);
  const state = v.state !== undefined ? path.resolve(v.state) : isDir(defaultState) ? defaultState : undefined;
  if (state !== undefined) assertNoSymlinkSegments(path.dirname(state), [path.basename(state)], "--state");
  const out = path.resolve(v.out);
  if (existsAny(out)) throw new Error(`--out ${out} already exists`);
  // run() builds in a sibling `<out>.partial-<uuid>`; both must stay out of every tree read here.
  const guarded = [path.join(zomboidDir, LEGACY_SEGMENTS[0]), path.join(zomboidDir, RC4_SEGMENTS[0]), oldRoot, newRoot, state];
  for (const target of [out, `${out}.partial-`]) {
    const targetReal = realDestination(target);
    for (const g of guarded) {
      if (g !== undefined && (containsPath(g, target) || containsPath(realDestination(g), targetReal))) throw new Error(`--out must be outside ${g}`);
    }
  }
  return { zomboidDir, oldRoot, newRoot, out, ...(state === undefined ? {} : { state }) };
}

function writeFile(target: string, buf: Buffer | string): void {
  fs.mkdirSync(path.dirname(target), { recursive: true });
  fs.writeFileSync(target, buf, { flag: "wx" });
}

/** Returns the exit code. */
export function run(argv: string[], opts: RunOptions = {}): number {
  const stdout = opts.stdout ?? ((s: string) => process.stdout.write(`${s}\n`));
  const stderr = opts.stderr ?? ((s: string) => process.stderr.write(`${s}\n`));
  let lay: Layout;
  try {
    lay = resolveLayout(argv, opts.env ?? process.env);
  } catch (err) {
    stderr(`merge-roots: ${err instanceof Error ? err.message : String(err)}`);
    return 1;
  }
  let m: Merge;
  try {
    m = merge(lay, opts.now ?? Date.now());
  } catch (err) {
    stderr(`merge-roots: ${errorMessage(err)}`);
    return 1;
  }
  // Built beside --out and renamed at the end, so --out only ever appears complete.
  const tmp = `${lay.out}.partial-${crypto.randomUUID()}`;
  try {
    fs.mkdirSync(tmp);
    if (m.holds.length === 0) {
      const manifest: string[] = [];
      const add = (label: string, files: Map<string, string>): void => {
        for (const rel of [...files.keys()].sort()) manifest.push(`${sha256(fs.readFileSync(files.get(rel) as string))}  ${label}/${rel}`);
      };
      add("old", m.oldFiles);
      add("new", m.newFiles);
      for (const rel of [...m.outputs.keys()].sort()) {
        const buf = m.outputs.get(rel) as Buffer;
        writeFile(path.join(tmp, ECONOMY_SUBDIR, ...rel.split("/")), buf);
        manifest.push(`${sha256(buf)}  out/${ECONOMY_SUBDIR}/${rel}`);
      }
      writeFile(path.join(tmp, MANIFEST_FILE), `${manifest.join("\n")}\n`);
    }
    writeFile(path.join(tmp, REPORT_FILE), `${JSON.stringify(m.report, null, 2)}\n`);
    fs.renameSync(tmp, lay.out);
  } catch (err) {
    fs.rmSync(tmp, { recursive: true, force: true });
    stderr(`merge-roots: writing the output failed, nothing kept: ${errorMessage(err)}`);
    return 1;
  }
  const report = path.join(lay.out, REPORT_FILE);
  if (m.holds.length > 0) {
    stdout(`merge-roots: HOLD (${m.holds.length}); nothing merged. Private report: ${report}`);
    for (const h of m.holds) stdout(`  HOLD ${h.reason}`);
    stdout(`  ${HOLD_HINT}`);
    return 2;
  }
  const b = m.report.bindings as { stats: Json } | null;
  stdout(`merge-roots: MERGED ${m.outputs.size} files into ${path.join(lay.out, ECONOMY_SUBDIR)}`);
  if (b !== null) stdout(`  bindings: kept ${String(b.stats.kept)}, same as old ${String(b.stats.droppedSameAsOld)}, contradictions ${String(b.stats.contradictions)} (names in the report)`);
  stdout(`  reviews ${(m.report.reviews as string[]).length}; private report (contains SteamIDs): ${report}`);
  return 0;
}

if (import.meta.main) process.exitCode = run(process.argv.slice(2));
