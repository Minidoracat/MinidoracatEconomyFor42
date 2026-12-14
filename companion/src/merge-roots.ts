// Offline merge of a split storage root: a server that ran the 42.22.2 MOD on engine 42.23 has the
// old tree <zomboid>/Lua/MinidoracatEconomy and the new tree <zomboid>/mod_storage/.../MinidoracatEconomy,
// with appends since the engine update in the new tree. This tool reads both (never writes, moves or
// deletes them) and builds one tree in a fresh --out directory; anything it cannot decide is a HOLD.
//
//   node --env-file-if-exists=.env src/merge-roots.ts --out <dir> [--old <dir>] [--new <dir>]
//        [--state <old companion state dir>] [--manual <dir>]
//
// Exit 1: precondition failed, nothing written. Exit 2: HOLD, only the report is written.
// Exit 0: <out>/MinidoracatEconomy, <out>/merge-report.json, <out>/sha256-manifest.txt.
// Every output file is a byte slice or concatenation of source bytes; nothing is re-serialized.
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { parseArgs } from "node:util";
import { containsPath, ECONOMY_SUBDIR, LEGACY_SEGMENTS, RC4_SEGMENTS, realDestination, samePath, SWITCH_MARKER } from "./config.ts";
import { isReservedOrderId } from "./orders.ts";

type Json = Record<string, unknown>;

interface Hold {
  /** Set for a hold a --manual file at this path resolves; global preconditions have none. */
  path?: string;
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
  manual?: string;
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

interface IdState {
  names: Map<string, Binding>;
  canon: Map<string, string>;
  primaries: Map<string, string>;
  imported: boolean;
}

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
const OLD_ONLY = /^(?:durable\.json|identity\/whitelist\.json|inbox\/.+|icons\/.+)$/;
const NEW_WINS = new Set(["catalog.json", "whitelist.json"]);
const RESERVED_DIRS = new Set(["receipts", "market", "recovery", "inbox"]);
const BINDINGS = "identity/bindings.json";
const EPOCHS = "epochs.json";
const ENTITLEMENTS = "entitlements-journal.json";
const MEMOS = "wanted-memos.json";
const HEARTBEAT = "heartbeat.json";
const LF_CLASSES = new Set(["append", EPOCHS, BINDINGS, ENTITLEMENTS, MEMOS]);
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
function walk(root: string, label: string, hold: (reason: string) => void): Map<string, string> {
  const files = new Map<string, string>();
  const visit = (dir: string, rel: string): void => {
    for (const d of fs.readdirSync(dir, { withFileTypes: true })) {
      const r = rel === "" ? d.name : `${rel}/${d.name}`;
      const abs = path.join(dir, d.name);
      if (d.isSymbolicLink()) hold(`${label} tree has a symbolic link at ${r}`);
      else if (d.isDirectory()) visit(abs, r);
      else if (d.isFile()) files.set(r, abs);
      else hold(`${label} tree has a special file at ${r}`);
    }
  };
  visit(root, "");
  return files;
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
  if (oldRecs === null || newRecs === null) {
    hold(`epochs.json: ${oldRecs === null ? "old" : "new"} root has a malformed or empty line`, EPOCHS);
    return undefined;
  }
  const oldSet = new Set(oldRecs.map((r) => r.epoch));
  let k = 0;
  while (k < newRecs.length && oldSet.has(newRecs[k]?.epoch ?? "")) k++;
  const split = newRecs.slice(k);
  if (split.length === 0 || split.some((r) => oldSet.has(r.epoch))) {
    hold("epochs.json: no split epoch, or old-root epochs interleaved with split epochs in the new root", EPOCHS);
    return undefined;
  }
  const splitNums = split.map((r) => Number(r.epoch)).sort((a, b) => a - b);
  if (splitNums.some((e) => !Number.isFinite(e))) {
    hold("epochs.json: a split epoch is not numeric", EPOCHS);
    return undefined;
  }
  const e1 = splitNums[0] ?? Infinity;
  if (oldRecs.some((r) => !(Number(r.epoch) < e1))) {
    hold("G1: an old-root epoch is not older than the first split epoch (42.22.2 ran again after 42.23)");
  }
  const oldMax = oldRecs.reduce((m, r) => Math.max(m, r.n ?? 0), 0);
  if (split.some((r, i) => r.n !== oldMax + 1 + i)) {
    hold(`epochs.json: split-epoch start numbers are not consecutive from ${oldMax + 1}`, EPOCHS);
  }
  if (oldBuf === undefined) return { split, splitNums, out: newBuf, rule: "new only" };
  if (!endsLF(oldBuf) || !endsLF(newBuf)) {
    hold("epochs.json: a file does not end with LF", EPOCHS);
    return { split, splitNums, rule: "HOLD" };
  }
  if (k === 0) return { split, splitNums, out: Buffer.concat([oldBuf, newBuf]), rule: "old + new (not trimmed)" };
  if (k === EPOCHS_TRIM_KEEP && oldRecs.length >= 2 * EPOCHS_TRIM_KEEP
    && newRecs.slice(0, k).every((r, i) => { const o = oldRecs[oldRecs.length - k + i]; return o !== undefined && sameEpoch(r, o); })) {
    return { split, splitNums, out: newBuf, rule: "new (trimmed: first 30 lines are the old tail)" };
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

function idApply(st: IdState, r: IdRec): void {
  if (r.k === "import") st.imported = true;
  else if (r.k === "primary") st.primaries.set(r.sid, r.name);
  else if (r.k === "canon") { if (!st.canon.has(r.sid) || r.replace) st.canon.set(r.sid, r.name); }
  else if (r.k === "bind") st.names.set(r.name, { reserved: false, text: r.sid, sid: r.sidNum, exact: r.exact });
  else if (r.k === "reserve") st.names.set(r.name, { reserved: true, text: "", sid: 0, exact: false });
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
  const st: IdState = { names: new Map(), canon: new Map(), primaries: new Map(), imported: false };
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
        const cur = (r.k === "canon" ? st.canon : st.primaries).get(r.sid);
        if (cur === undefined) keep = true;
        else if (cur === r.name) same++;
        else clash = `${r.k} already decided as ${cur}`;
      }
    } else if (r.k === "bind") {
      const b = st.names.get(r.name);
      if (b === undefined) {
        if (r.src === "LOGIN" && (st.imported || damaged)) clash = "first sight after an import (strict mode)";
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

function badLines(buf: Buffer): number {
  return lines(buf).filter((l) => l.text !== "" && record(l.text) === null).length;
}

/** Format problem of a file the operator placed under --manual, or undefined. */
function manualProblem(rel: string, buf: Buffer): string | undefined {
  const cls = classOf(rel);
  if (LF_CLASSES.has(cls) && !endsLF(buf)) return "does not end with LF";
  const ls = lines(buf);
  if (cls === EPOCHS && parseEpochs(buf) === null) return "malformed or empty line";
  if (cls === BINDINGS && (ls.length > BINDINGS_MAX_LINES || ls.some((l) => idRec(record(l.text)) === null))) return "malformed line or too many lines";
  if (cls === ENTITLEMENTS && (ls.length > JOURNAL_MAX_LINES || ls.some((l) => l.text !== "" && !entitlementOk(record(l.text))))) return "malformed line or too many lines";
  if (cls === MEMOS && ls.some((l) => !memoOk(record(l.text)))) return "malformed line";
  if (cls === HEARTBEAT && typeof record(ls[0]?.text ?? null)?.ts !== "number") return "no ts";
  return undefined;
}

// ---------- companion state (plan 2.2: the checkpoint must stay valid against the old root bytes) ----------

function checkState(dir: string, oldFiles: Map<string, string>, hold: (reason: string) => void): Json {
  const cpPath = path.join(dir, "checkpoint.json");
  const present = fs.readdirSync(dir).sort();
  if (!fs.existsSync(cpPath)) return { dir, files: present, checkpoint: "absent" };
  const cp = record(fs.readFileSync(cpPath, "utf8"));
  const file = cp?.file;
  const offset = cp?.offset;
  if (cp === null || typeof file !== "string" || !isInt(offset, 0) || (file !== "" && !EVENT_FILE.test(file))) {
    hold("state: checkpoint.json is malformed");
    return { dir, files: present, checkpoint: "malformed" };
  }
  const info = { dir, files: present, checkpoint: { file, offset } };
  if (file === "") return info;
  const abs = oldFiles.get(file);
  if (abs === undefined) {
    hold(`state: checkpoint names ${file}, which is not in the old root`);
    return info;
  }
  const buf = fs.readFileSync(abs);
  if (offset > buf.length) hold(`state: checkpoint offset ${offset} is past the end of ${file} (${buf.length} bytes)`);
  else if (offset > 0 && buf[offset - 1] !== 0x0a) hold(`state: checkpoint offset ${offset} is not at a line boundary of ${file}`);
  else {
    const prefix = buf.subarray(0, offset);
    const bad = lines(prefix).findIndex((l) => l.text === null || (l.text.trim() !== "" && typeof record(l.text)?.type !== "string"));
    if (bad >= 0) hold(`state: line ${bad + 1} of the checkpointed prefix of ${file} is not an event`);
    else if (typeof cp.prefixSha256 === "string" && offset > 0 && cp.prefixSha256 !== sha256(prefix)) hold(`state: checkpoint prefixSha256 does not match ${file}`);
  }
  return info;
}

// ---------- the merge ----------

interface Merge {
  holds: Hold[];
  outputs: Map<string, Buffer>;
  report: Json;
  oldFiles: Map<string, string>;
  newFiles: Map<string, string>;
  manualFiles: Map<string, string>;
}

function merge(lay: Layout, now: number): Merge {
  const holds: Hold[] = [];
  const reviews: string[] = [];
  const hold = (reason: string, p?: string): void => { holds.push(p === undefined ? { reason } : { path: p, reason }); };
  const oldFiles = walk(lay.oldRoot, "old root", hold);
  const newFiles = walk(lay.newRoot, "new root", hold);
  const cache = new Map<string, Buffer>();
  const read = (abs: string | undefined): Buffer | undefined => {
    if (abs === undefined) return undefined;
    let b = cache.get(abs);
    if (b === undefined) { b = fs.readFileSync(abs); cache.set(abs, b); }
    return b;
  };

  // G4
  for (const [label, files] of [["old", oldFiles], ["new", newFiles]] as const) {
    for (const [rel, abs] of files) {
      if (rel.endsWith(".pending.json") && fs.statSync(abs).size > 0) hold(`G4: ${label} root has a non-empty ${rel}`);
      const segs = rel.split("/");
      if (RESERVED_DIRS.has(segs[0] ?? "") && segs.slice(1).some((s) => isReservedOrderId(s.split(".", 1)[0] ?? ""))) {
        hold(`G4: ${label} root has a reserved name in ${rel}`);
      }
    }
  }

  const ep = planEpochs(read(oldFiles.get(EPOCHS)), read(newFiles.get(EPOCHS)), hold);
  const e1 = ep?.splitNums[0];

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
        identityMerged.push({ epoch: r.epoch ?? null, mergeId: r.mergeId ?? null, alias: r.alias ?? null, into: r.into ?? null });
      }
    }
  }
  if (oldRealm === undefined) hold("G3: the old root's realm is unknown (no heartbeat or event with realmId)");
  else if ([...newRealms].some((r) => r !== oldRealm)) hold("G3: the new root has records of another realm");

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
    } else {
      if (e1 !== undefined && lines(o).some((l) => { const ep2 = record(l.text)?.epoch; return (typeof ep2 === "string" || typeof ep2 === "number") && Number(ep2) >= e1; })) {
        hold(`G2: old root ${rel} has a line from the first split epoch or later`);
      }
      if (o.equals(n)) {
        out = o;
        rule = "identical";
      } else if (cls === "append") {
        if (!endsLF(o) || !endsLF(n)) {
          rule = "HOLD";
          hold(`${rel}: a file does not end with LF`, rel);
        } else {
          out = Buffer.concat([o, n]);
          rule = "old + new";
          const bo = badLines(o), bn = badLines(n);
          if (bo + bn > 0) reviews.push(`${rel}: ${bo} old-root and ${bn} new-root unparseable lines kept`);
        }
      } else if (cls === "per-epoch") {
        rule = "HOLD";
        hold(`${rel}: both roots have this epoch file with different bytes`, rel);
      } else if (cls === EPOCHS) {
        out = ep?.out;
        rule = ep?.rule ?? "HOLD";
      } else if (cls === BINDINGS) {
        if (ep === undefined) rule = "HOLD (no split epochs)";
        else {
          bindings = planBindings(o, n, ep.splitNums, hold);
          out = bindings.out;
          rule = bindings.rule;
          if (bindings.stats.oldUnusableLines !== 0 && bindings.stats.oldUnusableLines !== undefined) reviews.push(`${rel}: unusable old-root lines kept (both MOD versions skip them)`);
        }
      } else if (cls === ENTITLEMENTS || cls === MEMOS) {
        const all = [...lines(o).map((l) => ({ l, isNew: false })), ...lines(n).map((l) => ({ l, isNew: true }))];
        const ok = cls === ENTITLEMENTS
          ? all.every(({ l }) => l.text === "" || entitlementOk(record(l.text)))
          : all.every(({ l }) => memoOk(record(l.text)));
        rule = "old + new";
        if (!endsLF(o) || !endsLF(n)) hold(`${rel}: a file does not end with LF`, rel);
        else if (!ok) hold(`${rel}: a line the server would refuse`, rel);
        else if (cls === ENTITLEMENTS && all.length > JOURNAL_MAX_LINES) hold(`${rel}: more than ${JOURNAL_MAX_LINES} lines`, rel);
        else if (cls === ENTITLEMENTS && all.some(({ l, isNew }) => isNew && l.text !== "" && record(l.text)?.realm !== oldRealm)) hold(`${rel}: new-root line of another realm`, rel);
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
    }
    if (out !== undefined) outputs.set(rel, out);
    files.push({
      path: rel, class: cls, rule,
      ...(o === undefined ? {} : { oldBytes: o.length, oldLines: lineCount(o) }),
      ...(n === undefined ? {} : { newBytes: n.length, newLines: lineCount(n) }),
      ...(out === undefined ? {} : { outBytes: out.length, outLines: lineCount(out) }),
    });
  }

  const manualFiles = lay.manual === undefined ? new Map<string, string>() : walk(lay.manual, "manual", hold);
  const manual: Json[] = [];
  for (const [rel, abs] of manualFiles) {
    const buf = fs.readFileSync(abs);
    for (let i = holds.length - 1; i >= 0; i--) if (holds[i]?.path === rel) holds.splice(i, 1);
    outputs.set(rel, buf);
    const problem = manualProblem(rel, buf);
    if (problem !== undefined) hold(`manual ${rel}: ${problem}`);
    manual.push({ path: rel, bytes: buf.length, sha256: sha256(buf), problem: problem ?? null });
    const entry = files.find((f) => f.path === rel);
    if (entry !== undefined) Object.assign(entry, { rule: "manual", outBytes: buf.length, outLines: lineCount(buf) });
    else files.push({ path: rel, class: classOf(rel), rule: "manual", outBytes: buf.length, outLines: lineCount(buf) });
  }

  const state = lay.state === undefined ? null : checkState(lay.state, oldFiles, hold);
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
    manual,
    state,
  };
  return { holds, outputs, report, oldFiles, newFiles, manualFiles };
}

// ---------- CLI ----------

function resolveLayout(argv: string[], env: NodeJS.ProcessEnv): Layout {
  const { values: v } = parseArgs({
    args: argv,
    options: { old: { type: "string" }, new: { type: "string" }, out: { type: "string" }, state: { type: "string" }, manual: { type: "string" } },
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
  const out = path.resolve(v.out);
  if (existsAny(out)) throw new Error(`--out ${out} already exists`);
  const outReal = realDestination(out);
  for (const g of [path.join(zomboidDir, LEGACY_SEGMENTS[0]), path.join(zomboidDir, RC4_SEGMENTS[0]), oldRoot, newRoot]) {
    if (containsPath(g, out) || containsPath(realDestination(g), outReal)) throw new Error(`--out must be outside ${g}`);
  }
  if (v.manual !== undefined && !isDir(v.manual)) throw new Error(`--manual ${v.manual} is not a directory`);
  if (v.state !== undefined && !isDir(v.state)) throw new Error(`--state ${v.state} is not a directory`);
  const defaultState = path.join(oldRoot, STATE_SUBDIR);
  const state = v.state !== undefined ? path.resolve(v.state) : isDir(defaultState) ? defaultState : undefined;
  return {
    zomboidDir, oldRoot, newRoot, out,
    ...(state === undefined ? {} : { state }),
    ...(v.manual === undefined ? {} : { manual: path.resolve(v.manual) }),
  };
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
  const m = merge(lay, opts.now ?? Date.now());
  // Built beside --out and renamed at the end, so --out only ever appears complete.
  const tmp = `${lay.out}.partial-${crypto.randomUUID()}`;
  fs.mkdirSync(tmp, { recursive: true });
  if (m.holds.length === 0) {
    const manifest: string[] = [];
    const add = (label: string, files: Map<string, string>): void => {
      for (const rel of [...files.keys()].sort()) manifest.push(`${sha256(fs.readFileSync(files.get(rel) as string))}  ${label}/${rel}`);
    };
    add("old", m.oldFiles);
    add("new", m.newFiles);
    add("manual", m.manualFiles);
    for (const rel of [...m.outputs.keys()].sort()) {
      const buf = m.outputs.get(rel) as Buffer;
      writeFile(path.join(tmp, ECONOMY_SUBDIR, ...rel.split("/")), buf);
      manifest.push(`${sha256(buf)}  out/${ECONOMY_SUBDIR}/${rel}`);
    }
    writeFile(path.join(tmp, MANIFEST_FILE), `${manifest.join("\n")}\n`);
  }
  writeFile(path.join(tmp, REPORT_FILE), `${JSON.stringify(m.report, null, 2)}\n`);
  fs.renameSync(tmp, lay.out);
  const report = path.join(lay.out, REPORT_FILE);
  if (m.holds.length > 0) {
    stdout(`merge-roots: HOLD (${m.holds.length}); nothing merged. Private report: ${report}`);
    for (const h of m.holds) stdout(`  HOLD ${h.reason}`);
    return 2;
  }
  const b = m.report.bindings as { stats: Json } | null;
  stdout(`merge-roots: MERGED ${m.outputs.size} files into ${path.join(lay.out, ECONOMY_SUBDIR)}`);
  if (b !== null) stdout(`  bindings: kept ${String(b.stats.kept)}, same as old ${String(b.stats.droppedSameAsOld)}, contradictions ${String(b.stats.contradictions)} (names in the report)`);
  stdout(`  reviews ${(m.report.reviews as string[]).length}; private report (contains SteamIDs): ${report}`);
  return 0;
}

if (import.meta.main) process.exitCode = run(process.argv.slice(2));
