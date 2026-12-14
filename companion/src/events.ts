// Tails {economyDir}/events-YYYYMMDD.json (NDJSON written by ECExport.lua) and keeps an
// in-memory projection with a persisted checkpoint.
//
// Identity: every line carries {epoch, seq}. seq is monotonic inside an epoch and restarts from
// loadedSeq after a rollback, so (epoch, seq) is NOT unique across event types (server.started,
// ledger.anomaly and tx.committed may share a seq). Cursors handed to Watchcord are therefore the
// companion's own arrival index, persisted in the checkpoint so they survive companion restarts.
//
// Projections, invalidation & checkpoints:
// - Public ledger events (`this.events`) are bounded by maxEvents and never replayed across a
//   normal restart (checkpoint preserves nextIndex and file/offset).
// - Exchange/epoch projections are rebuilt read-only in fixed chunks on startup up to the
//   checkpoint boundary without touching `this.events` or `this.nextIndex`.
// - Prefix SHA-256 verification detects both truncation and same-length replacement; unchanged
//   files with a settled (dev, ino, size, mtimeNs, ctimeNs) stat cache skip re-hashing the prefix
//   without weakening detection (racy-window writes still verify full SHA-256).
// - When a live file is replaced or truncated, buffered `this.events` from that invalidated source
//   are purged and `/ledger` flags `gap: true` while `nextIndex` stays strictly monotonic so
//   `/ledger` never returns mutually contradictory transactions from old and new file contents.
// - Corrupt/unreadable checkpoints fail closed (distinct from ENOENT fresh start): the original
//   file is preserved untouched and startup/operations are refused.
// - Legacy checkpoints (no `prefixSha256`) are strictly verified against `cpFile` (size, newline
//   boundary, valid UTF-8/JSON, realm, epoch, loadedSeq, event count <= nextIndex) while locking
//   checkpoint realm/cursor so contradicting files or older day files cannot become authoritative.
//   Boundary: prior to upgrading a legacy checkpoint to persist `prefixSha256`, an offline
//   same-length full replacement that preserves valid JSON/UTF-8, newline boundary, realm, epoch,
//   loadedSeq, and event count <= nextIndex is information-theoretically unprovable; any
//   contradiction or corruption fails closed without overwriting the checkpoint.
//
// Durability:
//   * Foreign realm, missing realm/epoch/seq, rolled-back, or conflicted epochs are never durable.
//   * Current epoch: durable iff settled .bin watermark matches realm+epoch and seq <= watermark.seq.
//   * Prior epoch: durable ONLY with explicit proven cutoff evidence (same-realm server.started pair
//     with contiguous startIndex `k -> k+1`, same-realm epoch.rolledback, settled .bin meta.history,
//     or a settled .bin still on that epoch) and seq <= cutoff. Adjacent stream order without
//     contiguous startIndex never proves cross-epoch durability.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import type { Watermark } from "./bin.ts";
import { assertSafeChildPath } from "./config.ts";

export interface Logger {
  info(message: string): void;
  warn(message: string): void;
  error(message: string): void;
}

/** One NDJSON line as ingested. Fields beyond the identity are whatever ECExport wrote. */
export interface LedgerEvent {
  type: string;
  epoch?: string;
  seq?: number;
  ts?: number;
  realmId?: string;
  loadedSeq?: number;
  startIndex?: number;
  txId?: string;
  /** Marked when a later epoch loaded a save that predates this event. */
  rolledBack: boolean;
  /** Arrival index: the cursor unit handed to Watchcord. */
  _idx: number;
  [field: string]: unknown;
}

export interface LedgerEntry extends Omit<LedgerEvent, "_idx"> {
  cursor: string;
  durable: boolean;
}

export interface LedgerPage {
  events: LedgerEntry[];
  next: string | null;
  exhausted: boolean;
  /** True when source invalidation purged buffered events at or after the requested cursor. */
  gap?: boolean;
}

export interface EventStoreOptions {
  economyDir: string;
  stateDir: string;
  maxEvents?: number;
  log?: Logger;
  storageGuard?: () => void;
  now?: () => number;
}

export interface DurableContext {
  history?: { epoch: string; loadedSeq: number }[];
}

interface Checkpoint {
  file: string;
  offset: number;
  nextIndex: number;
  currentEpoch: string | null;
  loadedSeq: number;
  realmId: string | null;
  /** True once realmId was confirmed by a settled .bin or inherited from a legacy checkpoint. */
  realmConfirmed?: boolean;
  /** SHA-256 of bytes [0, offset) of `file` when saved; absent on legacy checkpoints. */
  prefixSha256?: string | null;
}

interface StatKey {
  dev: bigint;
  ino: bigint;
  size: bigint;
  mtimeNs: bigint;
  ctimeNs: bigint;
}

interface FileStatCache extends StatKey {
  file: string;
  offset: number;
  verifiedAtMs: number;
}

interface StartupRecord {
  epoch: string;
  loadedSeq: number;
  startIndex: number | null;
  realmId: string;
}

interface ProjectionState {
  currentEpoch: string | null;
  loadedSeq: number;
  currentStartIndex: number | null;
  realmId: string | null;
  lockedRealmId: string | null;
  epochRealms: Map<string, string>;
  startupsByEpoch: Map<string, StartupRecord>;
  contestedStartups: Set<string>;
  startupsByIndex: Map<number, string>;
  conflictedStartIndices: Set<number>;
  rollbackCutoffs: Map<string, { cutoff: number; realmId: string }>;
  /** Conservative rollback-only ceiling from non-adjacent/legacy starts; NEVER grants durability. */
  unprovenRollbackBounds: Map<string, number>;
  streamConflictedEpochs: Set<string>;
  exchangeConfigs: LedgerEvent[];
  orderOutcomes: Map<string, LedgerEvent[]>;
}

interface ScannedLine {
  text: string | null;
  invalidUtf8: boolean;
}

interface ChunkScanResult {
  readTotal: number;
  consumed: number;
  unterminated: boolean;
  truncated: boolean;
  beforeStat: fs.BigIntStats;
  afterStat: fs.BigIntStats;
  hashState: crypto.Hash | null;
  lines: ScannedLine[];
}

interface RawEvent {
  type: string;
  [field: string]: unknown;
}

const EVENT_FILE = /^events-(\d{8})\.json$/;
const SHA256_HEX = /^[0-9a-f]{64}$/;
const READ_CHUNK = 64 * 1024;
/** Guards against same-tick / racy-stat overwrites where mtimeNs/ctimeNs may not advance. */
const RACY_STAT_WINDOW_MS = 2000;
const UTF8_FATAL = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });

/** `err.code` of a Node system error, when there is one. */
export function errorCode(err: unknown): string | undefined {
  if (typeof err === "object" && err !== null && "code" in err && typeof err.code === "string") return err.code;
  return undefined;
}

export function errorMessage(err: unknown): string {
  return err instanceof Error ? err.message : String(err);
}

function isRawEvent(v: unknown): v is RawEvent {
  return typeof v === "object" && v !== null && !Array.isArray(v) && "type" in v && typeof v.type === "string";
}

function isNonNegSafeInt(v: unknown): v is number {
  return typeof v === "number" && Number.isSafeInteger(v) && v >= 0;
}

function isPosSafeInt(v: unknown): v is number {
  return typeof v === "number" && Number.isSafeInteger(v) && v >= 1;
}

function isNonEmptyString(v: unknown): v is string {
  return typeof v === "string" && v !== "";
}

export function isCheckpoint(v: unknown): v is Checkpoint {
  if (typeof v !== "object" || v === null || Array.isArray(v)) return false;
  const file: unknown = Reflect.get(v, "file");
  const offset: unknown = Reflect.get(v, "offset");
  const nextIndex: unknown = Reflect.get(v, "nextIndex");
  const currentEpoch: unknown = Reflect.get(v, "currentEpoch");
  const loadedSeq: unknown = Reflect.get(v, "loadedSeq");
  const realmId: unknown = Reflect.get(v, "realmId");
  const realmConfirmed: unknown = Reflect.get(v, "realmConfirmed");
  const prefixSha256: unknown = Reflect.get(v, "prefixSha256");
  if (typeof file !== "string" || (file !== "" && !EVENT_FILE.test(file))) return false;
  if (!isNonNegSafeInt(offset) || !isNonNegSafeInt(nextIndex)) return false;
  if (file === "" && offset > 0) return false;
  if (currentEpoch !== undefined && currentEpoch !== null && !isNonEmptyString(currentEpoch)) return false;
  if (loadedSeq !== undefined && !isNonNegSafeInt(loadedSeq)) return false;
  if (realmId !== undefined && realmId !== null && !isNonEmptyString(realmId)) return false;
  if (realmConfirmed !== undefined && typeof realmConfirmed !== "boolean") return false;
  if (realmConfirmed === true && (realmId === undefined || realmId === null)) return false;
  if (prefixSha256 !== undefined && prefixSha256 !== null
    && (typeof prefixSha256 !== "string" || !SHA256_HEX.test(prefixSha256))) return false;
  if ((file === "" || offset === 0) && prefixSha256 !== undefined && prefixSha256 !== null) return false;
  return true;
}

function createProjectionState(lockedRealmId: string | null = null): ProjectionState {
  return {
    currentEpoch: null,
    loadedSeq: 0,
    currentStartIndex: null,
    realmId: lockedRealmId,
    lockedRealmId,
    epochRealms: new Map(),
    startupsByEpoch: new Map(),
    contestedStartups: new Set(),
    startupsByIndex: new Map(),
    conflictedStartIndices: new Set(),
    rollbackCutoffs: new Map(),
    unprovenRollbackBounds: new Map(),
    streamConflictedEpochs: new Set(),
    exchangeConfigs: [],
    orderOutcomes: new Map(),
  };
}

function endsWithNewline(fd: number, offset: number): boolean {
  if (offset <= 0) return true;
  const b = Buffer.allocUnsafe(1);
  return fs.readSync(fd, b, 0, 1, offset - 1) === 1 && b[0] === 0x0a;
}

function sameStatKey(a: StatKey, b: StatKey): boolean {
  return a.dev === b.dev && a.ino === b.ino && a.size === b.size && a.mtimeNs === b.mtimeNs && a.ctimeNs === b.ctimeNs;
}

function makeStatCache(file: string, offset: number, st: StatKey, verifiedAtMs: number): FileStatCache {
  return { file, offset, dev: st.dev, ino: st.ino, size: st.size, mtimeNs: st.mtimeNs, ctimeNs: st.ctimeNs, verifiedAtMs };
}

function isStatCacheSettled(cache: FileStatCache, nowMs: number): boolean {
  const mtimeMs = Number(cache.mtimeNs / 1_000_000n);
  const ctimeMs = Number(cache.ctimeNs / 1_000_000n);
  return cache.verifiedAtMs - mtimeMs >= RACY_STAT_WINDOW_MS
    && cache.verifiedAtMs - ctimeMs >= RACY_STAT_WINDOW_MS
    && nowMs - mtimeMs >= RACY_STAT_WINDOW_MS
    && nowMs - ctimeMs >= RACY_STAT_WINDOW_MS;
}

/** Hashes bytes [0, length) of `fd` in fixed chunks. Returns null on mid-read truncation. */
function hashPrefixChunked(
  fd: number,
  length: number,
): { hashState: crypto.Hash; digest: string; afterStat: fs.BigIntStats } | null {
  const beforeStat = fs.fstatSync(fd, { bigint: true });
  const target = BigInt(length);
  if (beforeStat.size < target) return null;
  const hash = crypto.createHash("sha256");
  const chunkBuf = Buffer.allocUnsafe(Math.min(Math.max(length, 1), READ_CHUNK));
  let pos = 0;
  while (pos < length) {
    const n = fs.readSync(fd, chunkBuf, 0, Math.min(chunkBuf.length, length - pos), pos);
    if (n <= 0) break;
    hash.update(chunkBuf.subarray(0, n));
    pos += n;
  }
  const afterStat = fs.fstatSync(fd, { bigint: true });
  if (pos !== length || afterStat.size < target) return null;
  return { hashState: hash, digest: hash.copy().digest("hex"), afterStat };
}

/**
 * Streams NDJSON lines from `fd` starting at `startOffset` in fixed `READ_CHUNK` buffers.
 * Strictly inspects only the valid bytes `[0, n)` returned by each `readSync` (never touching
 * uninitialized `Buffer.allocUnsafe` tail bytes). Detects short-read EOF and mid-read truncation.
 */
function scanFdChunked(
  fd: number,
  startOffset: number,
  limitBytes: number | null,
  initialHash: crypto.Hash | null,
  hashAllBytes: boolean,
): ChunkScanResult {
  const beforeStat = fs.fstatSync(fd, { bigint: true });
  const hashState = initialHash !== null ? initialHash.copy() : null;
  const lines: ScannedLine[] = [];
  const bufSize = limitBytes !== null ? Math.min(Math.max(limitBytes, 1), READ_CHUNK) : READ_CHUNK;
  const chunkBuf = Buffer.allocUnsafe(bufSize);

  let readTotal = 0;
  let consumed = 0;
  let carry: Buffer | null = null;

  for (;;) {
    let want = chunkBuf.length;
    if (limitBytes !== null) {
      const rem = limitBytes - readTotal;
      if (rem <= 0) break;
      want = Math.min(want, rem);
    }
    const n = fs.readSync(fd, chunkBuf, 0, want, startOffset + readTotal);
    if (n <= 0) break;
    readTotal += n;

    const valid = chunkBuf.subarray(0, n);
    if (hashState !== null && hashAllBytes) hashState.update(valid);

    let pos = 0;
    while (pos < valid.length) {
      const nl = valid.indexOf(0x0a, pos);
      if (nl < 0) {
        const piece = valid.subarray(pos);
        carry = carry === null ? Buffer.from(piece) : Buffer.concat([carry, piece]);
        break;
      }
      const pieceWithNl = valid.subarray(pos, nl + 1);
      const rawWithNl = carry === null ? pieceWithNl : Buffer.concat([carry, pieceWithNl]);
      carry = null;
      pos = nl + 1;
      consumed += rawWithNl.length;

      if (hashState !== null && !hashAllBytes) hashState.update(rawWithNl);

      let contentEnd = rawWithNl.length - 1;
      if (contentEnd > 0 && rawWithNl[contentEnd - 1] === 0x0d) contentEnd--;
      if (contentEnd === 0) continue;

      try {
        const text = UTF8_FATAL.decode(rawWithNl.subarray(0, contentEnd));
        if (text.trim() !== "") lines.push({ text, invalidUtf8: false });
      } catch {
        lines.push({ text: null, invalidUtf8: true });
      }
    }
  }

  const afterStat = fs.fstatSync(fd, { bigint: true });
  const endPos = BigInt(startOffset) + BigInt(readTotal);
  const truncated = limitBytes !== null
    ? (readTotal !== limitBytes || afterStat.size < BigInt(startOffset) + BigInt(limitBytes))
    : (endPos < beforeStat.size || afterStat.size < beforeStat.size || afterStat.size < endPos);

  return { readTotal, consumed, unterminated: carry !== null && carry.length > 0, truncated, beforeStat, afterStat, hashState, lines };
}

function forEachEventList(proj: ProjectionState, extra: LedgerEvent[] | undefined, fn: (list: LedgerEvent[]) => void): void {
  if (extra !== undefined) fn(extra);
  fn(proj.exchangeConfigs);
  for (const list of proj.orderOutcomes.values()) fn(list);
}

export class EventStore {
  readonly economyDir: string;
  readonly stateDir: string;
  readonly maxEvents: number;
  readonly log: Logger;
  readonly checkpointPath: string;
  readonly storageGuard?: () => void;
  readonly now: () => number;
  /** Arrival order; each carries _idx. */
  events: LedgerEvent[] = [];
  /** Events evicted from memory (oldest) or purged due to source invalidation. */
  dropped = 0;
  /** Events purged from memory because their source file was replaced or truncated. */
  invalidatedEvents = 0;
  nextIndex = 0;
  /** Current file name. */
  file: string | null = null;
  /** Bytes consumed in the current file. */
  offset = 0;
  prefixSha256: string | null = null;
  /** Watermark parsed from a settled .bin. */
  durable: Watermark | null = null;
  lastEventTs: number | null = null;
  parseErrors = 0;
  fileReplacements = 0;
  checkpointError: string | null = null;

  private proj: ProjectionState = createProjectionState();
  private binHistoryCutoffs = new Map<string, number>();
  private binConflictedEpochs = new Set<string>();
  private checkpointNeedsSave = false;
  private eventSources = new WeakMap<LedgerEvent, string>();
  private lastGapIndex = -1;
  private statCache: FileStatCache | null = null;

  constructor({ economyDir, stateDir, maxEvents = 200000, log = console, storageGuard, now = Date.now }: EventStoreOptions) {
    this.economyDir = economyDir;
    this.stateDir = stateDir;
    this.maxEvents = maxEvents;
    this.log = log;
    this.storageGuard = storageGuard;
    this.now = now;
    this.checkpointPath = path.join(stateDir, "checkpoint.json");
  }

  get currentEpoch(): string | null { return this.proj.currentEpoch; }
  set currentEpoch(v: string | null) { this.proj.currentEpoch = v; }
  get loadedSeq(): number { return this.proj.loadedSeq; }
  set loadedSeq(v: number) { this.proj.loadedSeq = v; }
  get realmId(): string | null { return this.proj.realmId; }
  set realmId(v: string | null) { this.proj.realmId = v; }
  /**
   * Authoritative realm locked by either a settled .bin watermark or a confirmed checkpoint.
   * Null on a fresh start (no checkpoint and no settled .bin yet) so an unconfirmed foreign first
   * event line cannot preempt the authoritative settled .bin.
   */
  get authoritativeRealmId(): string | null {
    if (this.durable !== null && isNonEmptyString(this.durable.realmId)) return this.durable.realmId;
    return this.proj.lockedRealmId;
  }

  private assertCheckpointHealthy(operation: string): void {
    if (this.checkpointError !== null) {
      throw new Error(`refusing to ${operation} while checkpoint is invalid: ${this.checkpointError}`);
    }
  }

  private failCheckpoint(message: string, cause?: unknown): never {
    this.checkpointError = message;
    this.log.error(message);
    if (cause !== undefined) throw new Error(message, { cause });
    throw new Error(message);
  }

  private commitCheckpointState(
    proj: ProjectionState,
    file: string | null,
    offset: number,
    nextIndex: number,
    prefixSha256: string | null,
    statCache: FileStatCache | null,
  ): void {
    this.proj = proj;
    this.file = file;
    this.offset = offset;
    this.nextIndex = nextIndex;
    this.prefixSha256 = prefixSha256;
    this.statCache = statCache;
    this.checkpointError = null;
  }

  private assertReadableEventFile(fullPath: string): void {
    if (this.storageGuard !== undefined) assertSafeChildPath(this.economyDir, fullPath, "event file");
  }

  private authoritativeRealmOf(proj: ProjectionState): string | null {
    if (this.durable !== null && isNonEmptyString(this.durable.realmId)) return this.durable.realmId;
    return proj.lockedRealmId ?? proj.realmId;
  }

  private isForeignEventIn(proj: ProjectionState, ev: { [k: string]: unknown }): boolean {
    const authRealm = this.authoritativeRealmOf(proj);
    if (ev.realmId !== undefined) {
      if (!isNonEmptyString(ev.realmId)) return true;
      return authRealm !== null && ev.realmId !== authRealm;
    }
    if (isNonEmptyString(ev.epoch) && authRealm !== null) {
      const epochRealm = proj.epochRealms.get(ev.epoch);
      if (epochRealm !== undefined && epochRealm !== authRealm) return true;
    }
    return false;
  }

  private durableMatchesRealmIn(proj: ProjectionState): boolean {
    if (this.durable === null || !isNonEmptyString(this.durable.realmId)) return false;
    const expected = proj.lockedRealmId ?? proj.realmId;
    return expected === null || this.durable.realmId === expected;
  }

  private usableBinHistoryCutoffIn(proj: ProjectionState, epoch: string): number | undefined {
    if (!this.durableMatchesRealmIn(proj)) return undefined;
    return this.binHistoryCutoffs.get(epoch);
  }

  /**
   * Cross-epoch adjacency cutoff proven ONLY by contiguous same-realm `server.started.startIndex`
   * (`k -> k + 1`) with no conflicting startups or duplicate start indices (mirroring report-data.ts).
   */
  private provenAdjacentCutoffIn(proj: ProjectionState, epoch: string, authRealm: string): number | null {
    if (proj.contestedStartups.has(epoch)) return null;
    const cur = proj.startupsByEpoch.get(epoch);
    if (cur === undefined || cur.realmId !== authRealm || cur.startIndex === null) return null;
    if (proj.conflictedStartIndices.has(cur.startIndex)) return null;
    const nextIdx = cur.startIndex + 1;
    if (proj.conflictedStartIndices.has(nextIdx)) return null;
    const nextEpoch = proj.startupsByIndex.get(nextIdx);
    if (nextEpoch === undefined || nextEpoch === epoch || proj.contestedStartups.has(nextEpoch)) return null;
    const next = proj.startupsByEpoch.get(nextEpoch);
    if (next === undefined || next.realmId !== authRealm || next.startIndex !== nextIdx) return null;
    return next.loadedSeq;
  }

  private resolveProvenCutoffIn(
    proj: ProjectionState,
    epoch: string,
    authRealm: string,
  ): { cutoff: number | null; conflict: boolean } {
    if (proj.streamConflictedEpochs.has(epoch) || this.binConflictedEpochs.has(epoch)) {
      return { cutoff: null, conflict: true };
    }
    let cutoff: number | null = null;
    const add = (val: number | null): boolean => {
      if (val === null) return true;
      if (cutoff !== null && cutoff !== val) return false;
      cutoff = val;
      return true;
    };
    if (!add(this.provenAdjacentCutoffIn(proj, epoch, authRealm))) return { cutoff: null, conflict: true };
    const rb = proj.rollbackCutoffs.get(epoch);
    if (rb !== undefined && rb.realmId === authRealm && !add(rb.cutoff)) return { cutoff: null, conflict: true };
    const bin = this.usableBinHistoryCutoffIn(proj, epoch);
    if (bin !== undefined && !add(bin)) return { cutoff: null, conflict: true };
    return { cutoff, conflict: false };
  }

  private isSeqRolledBackIn(proj: ProjectionState, epoch: unknown, seq: unknown): boolean {
    if (!isNonEmptyString(epoch) || !isNonNegSafeInt(seq)) return false;
    const authRealm = this.authoritativeRealmOf(proj);
    if (authRealm !== null) {
      const adj = this.provenAdjacentCutoffIn(proj, epoch, authRealm);
      if (adj !== null && seq > adj) return true;
      const rb = proj.rollbackCutoffs.get(epoch);
      if (rb !== undefined && rb.realmId === authRealm && seq > rb.cutoff) return true;
    }
    const unproven = proj.unprovenRollbackBounds.get(epoch);
    if (unproven !== undefined && seq > unproven) return true;
    const binCutoff = this.usableBinHistoryCutoffIn(proj, epoch);
    return binCutoff !== undefined && seq > binCutoff;
  }

  private applyRollbacksSinglePass(proj: ProjectionState, extraEvents?: LedgerEvent[], resetBeforeEval = false): void {
    forEachEventList(proj, extraEvents, (list) => {
      for (const ev of list) {
        if (resetBeforeEval) ev.rolledBack = false;
        if (!ev.rolledBack && this.isSeqRolledBackIn(proj, ev.epoch, ev.seq)) ev.rolledBack = true;
      }
    });
  }

  private markRolledBackBatch(proj: ProjectionState, cutoffs: ReadonlyMap<string, number>, extraEvents?: LedgerEvent[]): void {
    if (cutoffs.size === 0) return;
    forEachEventList(proj, extraEvents, (list) => {
      for (const ev of list) {
        if (ev.rolledBack || !isNonEmptyString(ev.epoch) || !isNonNegSafeInt(ev.seq)) continue;
        const cutoff = cutoffs.get(ev.epoch);
        if (cutoff !== undefined && ev.seq > cutoff) ev.rolledBack = true;
      }
    });
  }

  private markRolledBackOne(proj: ProjectionState, epoch: string, cutoff: number, extraEvents?: LedgerEvent[]): void {
    forEachEventList(proj, extraEvents, (list) => {
      for (const ev of list) {
        if (!ev.rolledBack && ev.epoch === epoch && isNonNegSafeInt(ev.seq) && ev.seq > cutoff) ev.rolledBack = true;
      }
    });
  }

  private recordUnprovenRollbackBound(proj: ProjectionState, epoch: string, bound: number, liveEvents?: LedgerEvent[]): void {
    const prev = proj.unprovenRollbackBounds.get(epoch);
    const next = prev === undefined ? bound : Math.min(prev, bound);
    proj.unprovenRollbackBounds.set(epoch, next);
    if (liveEvents !== undefined) this.markRolledBackOne(proj, epoch, next, liveEvents);
  }

  private ingestParsedInto(
    proj: ProjectionState,
    parsed: RawEvent,
    isPublic: boolean,
    sourceFile: string,
    liveUpdateRollbacks: boolean,
  ): void {
    if (isPublic && typeof parsed.ts === "number") this.lastEventTs = parsed.ts;

    const foreign = this.isForeignEventIn(proj, parsed);
    if (!foreign && isNonEmptyString(parsed.realmId) && isNonEmptyString(parsed.epoch)) {
      const prevRealm = proj.epochRealms.get(parsed.epoch);
      if (prevRealm === undefined) proj.epochRealms.set(parsed.epoch, parsed.realmId);
      else if (prevRealm !== parsed.realmId) proj.streamConflictedEpochs.add(parsed.epoch);
    }

    if (parsed.type === "file.header") {
      if (!foreign && isNonEmptyString(parsed.realmId) && proj.realmId === null) {
        proj.realmId = parsed.realmId;
      }
      return;
    }

    const ev: LedgerEvent = { ...parsed, rolledBack: false, _idx: isPublic ? this.nextIndex++ : -1 };
    const liveEvents = liveUpdateRollbacks ? this.events : undefined;

    if (!foreign) {
      if (ev.type === "server.started") {
        this.onServerStartedIn(proj, ev, liveEvents);
      } else if (ev.type === "epoch.rolledback") {
        this.onEpochRolledBackIn(proj, ev, liveEvents);
      } else {
        if (this.isSeqRolledBackIn(proj, ev.epoch, ev.seq)) ev.rolledBack = true;
        if (ev.type === "exchange.config") {
          proj.exchangeConfigs.push(ev);
        } else if ((ev.type === "exchange.deposited" || ev.type === "exchange.failed") && isNonEmptyString(ev.orderId)) {
          const list = proj.orderOutcomes.get(ev.orderId);
          if (list === undefined) proj.orderOutcomes.set(ev.orderId, [ev]);
          else list.push(ev);
        }
      }
    }

    if (isPublic) {
      this.eventSources.set(ev, sourceFile);
      this.events.push(ev);
    }
  }

  private onServerStartedIn(proj: ProjectionState, ev: LedgerEvent, liveEvents?: LedgerEvent[]): void {
    const newEpoch = isNonEmptyString(ev.epoch) ? ev.epoch : null;
    const loadedSeq = isNonNegSafeInt(ev.loadedSeq) ? ev.loadedSeq : null;
    if (newEpoch === null || loadedSeq === null) return;

    const evRealm = isNonEmptyString(ev.realmId) ? ev.realmId : null;
    if (evRealm !== null && proj.realmId === null) proj.realmId = evRealm;

    const hasStartIndexField = "startIndex" in ev && ev.startIndex !== undefined;
    const validStartIndex = hasStartIndexField ? (isPosSafeInt(ev.startIndex) ? ev.startIndex : null) : null;

    if (hasStartIndexField && validStartIndex === null) {
      proj.contestedStartups.add(newEpoch);
    } else if (evRealm !== null) {
      const prevRec = proj.startupsByEpoch.get(newEpoch);
      if (prevRec === undefined) {
        proj.startupsByEpoch.set(newEpoch, { epoch: newEpoch, loadedSeq, startIndex: validStartIndex, realmId: evRealm });
      } else if (prevRec.loadedSeq !== loadedSeq || prevRec.startIndex !== validStartIndex || prevRec.realmId !== evRealm) {
        proj.contestedStartups.add(newEpoch);
      }
      if (validStartIndex !== null) {
        const owner = proj.startupsByIndex.get(validStartIndex);
        if (owner === undefined) {
          proj.startupsByIndex.set(validStartIndex, newEpoch);
        } else if (owner !== newEpoch) {
          proj.conflictedStartIndices.add(validStartIndex);
          proj.contestedStartups.add(owner);
          proj.contestedStartups.add(newEpoch);
        }
      }
    } else {
      const prevRec = proj.startupsByEpoch.get(newEpoch);
      if (prevRec !== undefined && (prevRec.loadedSeq !== loadedSeq || prevRec.startIndex !== validStartIndex)) {
        proj.contestedStartups.add(newEpoch);
      }
    }

    const authRealm = this.authoritativeRealmOf(proj);

    // Out-of-order older startIndex must not rewind currentEpoch or roll back a newer epoch.
    if (validStartIndex !== null && proj.currentStartIndex !== null && validStartIndex < proj.currentStartIndex) {
      if (authRealm !== null && liveEvents !== undefined) {
        const ownAdj = this.provenAdjacentCutoffIn(proj, newEpoch, authRealm);
        if (ownAdj !== null) this.markRolledBackOne(proj, newEpoch, ownAdj, liveEvents);
        const pred = proj.startupsByIndex.get(validStartIndex - 1);
        if (pred !== undefined) {
          const predAdj = this.provenAdjacentCutoffIn(proj, pred, authRealm);
          if (predAdj !== null) this.markRolledBackOne(proj, pred, predAdj, liveEvents);
        }
      }
      return;
    }

    if (proj.currentEpoch !== null && proj.currentEpoch !== newEpoch) {
      const prevEpoch = proj.currentEpoch;
      const adjCutoff = authRealm !== null ? this.provenAdjacentCutoffIn(proj, prevEpoch, authRealm) : null;
      if (adjCutoff !== null) {
        if (liveEvents !== undefined) this.markRolledBackOne(proj, prevEpoch, adjCutoff, liveEvents);
      } else {
        // Non-adjacent or legacy start: conservatively mark seq > loadedSeq rolled back, NEVER grant durability.
        this.recordUnprovenRollbackBound(proj, prevEpoch, loadedSeq, liveEvents);
      }
    }

    if (validStartIndex !== null && authRealm !== null && liveEvents !== undefined) {
      const predEpoch = proj.startupsByIndex.get(validStartIndex - 1);
      if (predEpoch !== undefined && predEpoch !== proj.currentEpoch) {
        const predCutoff = this.provenAdjacentCutoffIn(proj, predEpoch, authRealm);
        if (predCutoff !== null) this.markRolledBackOne(proj, predEpoch, predCutoff, liveEvents);
      }
    }

    proj.currentEpoch = newEpoch;
    proj.loadedSeq = loadedSeq;
    proj.currentStartIndex = validStartIndex;
  }

  private onEpochRolledBackIn(proj: ProjectionState, ev: LedgerEvent, liveEvents?: LedgerEvent[]): void {
    const crashed = isNonEmptyString(ev.crashedEpoch) ? ev.crashedEpoch : null;
    const fromSeq = isPosSafeInt(ev.fromSeq) ? ev.fromSeq : null;
    const evRealm = isNonEmptyString(ev.realmId) ? ev.realmId : null;
    if (crashed === null || fromSeq === null) return;

    const cutoff = fromSeq - 1;
    if (evRealm === null) {
      this.recordUnprovenRollbackBound(proj, crashed, cutoff, liveEvents);
      return;
    }
    if (proj.realmId === null) proj.realmId = evRealm;
    const existing = proj.rollbackCutoffs.get(crashed);
    if (existing !== undefined && (existing.cutoff !== cutoff || existing.realmId !== evRealm)) {
      proj.streamConflictedEpochs.add(crashed);
      return;
    }
    proj.rollbackCutoffs.set(crashed, { cutoff, realmId: evRealm });
    if (liveEvents !== undefined) this.markRolledBackOne(proj, crashed, cutoff, liveEvents);
  }

  private scanOlderFilesInto(
    proj: ProjectionState,
    files: string[],
    beforeFile: string,
    failOnTruncated: boolean,
  ): { sawAny: boolean; truncated: boolean } {
    let sawAny = false;
    for (const name of files) {
      if (name >= beforeFile) break;
      const full = path.join(this.economyDir, name);
      this.assertReadableEventFile(full);
      let fd: number;
      try {
        fd = fs.openSync(full, "r");
      } catch (err) {
        if (errorCode(err) === "ENOENT") continue;
        throw err;
      }
      try {
        const scan = scanFdChunked(fd, 0, null, null, false);
        if (scan.truncated) {
          if (failOnTruncated) throw new Error(`event file ${name} truncated while rebuilding projections`);
          return { sawAny, truncated: true };
        }
        for (const item of scan.lines) {
          if (item.invalidUtf8 || item.text === null) continue;
          let parsed: unknown;
          try { parsed = JSON.parse(item.text); } catch { continue; }
          if (!isRawEvent(parsed)) continue;
          this.ingestParsedInto(proj, parsed, false, name, false);
          sawAny = true;
        }
      } finally {
        fs.closeSync(fd);
      }
    }
    return { sawAny, truncated: false };
  }

  loadCheckpoint(): void {
    this.storageGuard?.();
    let rawBytes: Buffer;
    try {
      rawBytes = fs.readFileSync(this.checkpointPath);
    } catch (err) {
      if (errorCode(err) === "ENOENT") {
        this.checkpointError = null;
        return;
      }
      this.failCheckpoint(`checkpoint unreadable (${this.checkpointPath}): ${errorMessage(err)}`, err);
    }

    let raw: unknown;
    try {
      raw = JSON.parse(UTF8_FATAL.decode(rawBytes));
    } catch (err) {
      this.failCheckpoint(`checkpoint corrupt (${this.checkpointPath}); refusing to start from scratch: ${errorMessage(err)}`, err);
    }
    if (!isCheckpoint(raw)) {
      this.failCheckpoint(`checkpoint malformed (${this.checkpointPath}); refusing to start from scratch`);
    }

    const cpFile = raw.file === "" ? null : raw.file;
    const cpOffset = raw.offset;
    const cpNextIndex = raw.nextIndex;
    const cpEpoch = raw.currentEpoch ?? null;
    const cpLoadedSeq = raw.loadedSeq ?? 0;
    const cpRealm = raw.realmId ?? null;
    const cpRealmConfirmed = raw.realmConfirmed ?? (cpRealm !== null);
    const cpLockedRealm = cpRealmConfirmed ? cpRealm : null;
    const cpHash = raw.prefixSha256 ?? null;

    if (cpFile === null) {
      const candidate = createProjectionState(cpLockedRealm);
      candidate.realmId = cpRealm;
      candidate.currentEpoch = cpEpoch;
      candidate.loadedSeq = cpLoadedSeq;
      this.commitCheckpointState(candidate, null, 0, cpNextIndex, null, null);
      return;
    }

    const files = this.listFiles();
    if (!files.includes(cpFile) || cpOffset === 0) {
      this.loadOlderOnlyCheckpoint(files, cpFile, cpOffset, cpNextIndex, cpEpoch, cpLoadedSeq, cpRealm, cpLockedRealm, cpOffset === 0 ? null : cpHash);
      return;
    }

    const full = path.join(this.economyDir, cpFile);
    this.assertReadableEventFile(full);
    let fd: number;
    try {
      fd = fs.openSync(full, "r");
    } catch (err) {
      if (errorCode(err) === "ENOENT") {
        this.loadOlderOnlyCheckpoint(files, cpFile, cpOffset, cpNextIndex, cpEpoch, cpLoadedSeq, cpRealm, cpLockedRealm, cpHash);
        return;
      }
      this.failCheckpoint(`cannot open checkpointed event file ${cpFile}: ${errorMessage(err)}`, err);
    }

    try {
      if (cpHash !== null) {
        this.loadHashedCheckpointFromFd(fd, files, cpFile, cpOffset, cpNextIndex, cpEpoch, cpLoadedSeq, cpRealm, cpLockedRealm, cpHash);
      } else {
        this.loadLegacyCheckpointFromFd(fd, files, cpFile, cpOffset, cpNextIndex, cpEpoch, cpLoadedSeq, cpRealm, cpRealmConfirmed);
      }
    } finally {
      fs.closeSync(fd);
    }
  }

  /** Rebuilds projections strictly before `cpFile` (rotated away or at offset 0) without letting older files override checkpoint metadata. */
  private loadOlderOnlyCheckpoint(
    files: string[],
    cpFile: string,
    cpOffset: number,
    cpNextIndex: number,
    cpEpoch: string | null,
    cpLoadedSeq: number,
    cpRealm: string | null,
    cpLockedRealm: string | null,
    cpHash: string | null,
  ): void {
    const candidate = createProjectionState(cpRealm);
    try {
      this.scanOlderFilesInto(candidate, files, cpFile, true);
    } catch (err) {
      this.failCheckpoint(`failed rebuilding projections before ${cpFile}: ${errorMessage(err)}`, err);
    }
    if (cpEpoch !== null) {
      const seen = candidate.startupsByEpoch.get(cpEpoch);
      if (seen !== undefined && seen.loadedSeq !== cpLoadedSeq) {
        this.failCheckpoint(`checkpoint contradicts older history for epoch ${cpEpoch} (loadedSeq ${cpLoadedSeq} vs ${seen.loadedSeq}); preserving checkpoint`);
      }
      candidate.currentEpoch = cpEpoch;
      candidate.loadedSeq = cpLoadedSeq;
      if (seen !== undefined && seen.startIndex !== null) candidate.currentStartIndex = seen.startIndex;
    }
    if (cpRealm !== null) candidate.realmId = cpRealm;
    candidate.lockedRealmId = cpLockedRealm;
    this.applyRollbacksSinglePass(candidate);
    this.commitCheckpointState(candidate, cpFile, cpOffset, cpNextIndex, cpHash, null);
  }

  /** New checkpoint with `prefixSha256`: single-pass chunked verification + projection rebuild; resets offset on replacement. */
  private loadHashedCheckpointFromFd(
    fd: number,
    files: string[],
    cpFile: string,
    cpOffset: number,
    cpNextIndex: number,
    cpEpoch: string | null,
    cpLoadedSeq: number,
    cpRealm: string | null,
    cpLockedRealm: string | null,
    cpHash: string,
  ): void {
    const st = fs.fstatSync(fd, { bigint: true });
    let replaced = false;
    let scan: ChunkScanResult | null = null;
    let actualHash: string | null = null;

    if (st.size < BigInt(cpOffset)) {
      this.log.warn(`${cpFile} shrank from ${cpOffset} to ${st.size} before restart; resetting offset`);
      replaced = true;
    } else {
      scan = scanFdChunked(fd, 0, cpOffset, crypto.createHash("sha256"), true);
      if (scan.truncated || scan.hashState === null) {
        this.failCheckpoint(`${cpFile} truncated mid-read while verifying checkpoint prefix; preserving checkpoint`);
      }
      actualHash = scan.hashState.copy().digest("hex");
      if (actualHash !== cpHash) {
        this.log.warn(`${cpFile} content changed before offset ${cpOffset}; resetting offset`);
        replaced = true;
      }
    }

    if (replaced) {
      const candidate = createProjectionState(cpRealm);
      try {
        this.scanOlderFilesInto(candidate, files, cpFile, true);
      } catch (err) {
        this.failCheckpoint(`failed rebuilding projections before replaced ${cpFile}: ${errorMessage(err)}`, err);
      }
      if (candidate.realmId === null && cpRealm !== null) candidate.realmId = cpRealm;
      candidate.lockedRealmId = cpLockedRealm;
      this.applyRollbacksSinglePass(candidate);
      this.commitCheckpointState(candidate, cpFile, 0, cpNextIndex, null, null);
      this.fileReplacements++;
      if (cpNextIndex > 0) this.lastGapIndex = Math.max(this.lastGapIndex, cpNextIndex - 1);
      this.checkpointNeedsSave = true;
      return;
    }

    const cpParsed: RawEvent[] = [];
    const cpRealms = new Set<string>();
    for (const item of scan!.lines) {
      if (item.invalidUtf8 || item.text === null) continue;
      let parsed: unknown;
      try { parsed = JSON.parse(item.text); } catch { continue; }
      if (!isRawEvent(parsed)) continue;
      cpParsed.push(parsed);
      if (isNonEmptyString(parsed.realmId)) cpRealms.add(parsed.realmId);
    }
    const effectiveRealm = cpRealm ?? (cpRealms.size === 1 ? [...cpRealms][0] ?? null : null);
    const candidate = createProjectionState(effectiveRealm);
    let sawOlder = false;
    try {
      sawOlder = this.scanOlderFilesInto(candidate, files, cpFile, true).sawAny;
    } catch (err) {
      this.failCheckpoint(`failed rebuilding projections before ${cpFile}: ${errorMessage(err)}`, err);
    }
    for (const parsed of cpParsed) this.ingestParsedInto(candidate, parsed, false, cpFile, false);

    if (!sawOlder && cpParsed.length === 0) {
      candidate.currentEpoch = cpEpoch;
      candidate.loadedSeq = cpLoadedSeq;
      candidate.realmId = cpRealm;
    } else {
      if (candidate.realmId === null && effectiveRealm !== null) candidate.realmId = effectiveRealm;
      if (candidate.currentEpoch === null && cpEpoch !== null) {
        candidate.currentEpoch = cpEpoch;
        candidate.loadedSeq = cpLoadedSeq;
      }
    }
    candidate.lockedRealmId = cpLockedRealm;
    this.applyRollbacksSinglePass(candidate);
    this.commitCheckpointState(candidate, cpFile, cpOffset, cpNextIndex, actualHash, makeStatCache(cpFile, cpOffset, scan!.afterStat, this.now()));
  }

  /**
   * Legacy checkpoint without `prefixSha256`: verifies `cpFile[0..cpOffset)` strictly against
   * `(realmId, currentEpoch, loadedSeq, nextIndex, cpFile)` before upgrading to a hashed checkpoint.
   * Any truncation, broken newline boundary, corrupt UTF-8/JSON, or metadata contradiction fails
   * closed and preserves the original checkpoint file untouched.
   */
  private loadLegacyCheckpointFromFd(
    fd: number,
    files: string[],
    cpFile: string,
    cpOffset: number,
    cpNextIndex: number,
    cpEpoch: string | null,
    cpLoadedSeq: number,
    cpRealm: string | null,
    cpRealmConfirmed: boolean,
  ): { hashState: crypto.Hash; afterStat: fs.BigIntStats } {
    const st = fs.fstatSync(fd, { bigint: true });
    if (st.size < BigInt(cpOffset)) {
      this.failCheckpoint(`legacy checkpoint without hash contradicts ${cpFile} size (${st.size} < ${cpOffset}); refusing to overwrite checkpoint`);
    }
    if (!endsWithNewline(fd, cpOffset)) {
      this.failCheckpoint(`legacy checkpoint without hash no longer aligns to a line boundary at ${cpFile}:${cpOffset}; refusing to overwrite checkpoint`);
    }

    const scan = scanFdChunked(fd, 0, cpOffset, crypto.createHash("sha256"), true);
    if (scan.truncated || scan.hashState === null) {
      this.failCheckpoint(`legacy checkpoint prefix ${cpFile} truncated mid-read; preserving checkpoint`);
    }

    const cpParsed: RawEvent[] = [];
    let cpPublicCount = 0;
    const cpSeenRealms = new Set<string>();
    let cpInvalidRealmLines = 0;

    for (const item of scan.lines) {
      if (item.invalidUtf8 || item.text === null) {
        this.failCheckpoint(`legacy checkpoint prefix ${cpFile} contains invalid UTF-8; refusing to trust or overwrite checkpoint`);
      }
      let parsed: unknown;
      try { parsed = JSON.parse(item.text); } catch (err) {
        this.failCheckpoint(`legacy checkpoint prefix ${cpFile} contains unparseable JSON; refusing to trust or overwrite checkpoint`, err);
      }
      if (!isRawEvent(parsed)) {
        this.failCheckpoint(`legacy checkpoint prefix ${cpFile} contains non-event JSON; refusing to trust or overwrite checkpoint`);
      }
      cpParsed.push(parsed);
      if (parsed.type !== "file.header") cpPublicCount++;
      if (parsed.realmId !== undefined) {
        if (isNonEmptyString(parsed.realmId)) cpSeenRealms.add(parsed.realmId);
        else cpInvalidRealmLines++;
      }
    }

    if (cpParsed.length === 0) {
      this.failCheckpoint(`legacy checkpoint prefix ${cpFile}[0..${cpOffset}) contains no valid events; refusing to overwrite checkpoint`);
    }
    if (cpPublicCount > cpNextIndex) {
      this.failCheckpoint(`legacy checkpoint prefix ${cpFile} has ${cpPublicCount} events exceeding nextIndex=${cpNextIndex}; refusing to overwrite checkpoint`);
    }
    if (cpInvalidRealmLines > 0) {
      this.failCheckpoint(`legacy checkpoint prefix ${cpFile} contains invalid realmId; refusing to overwrite checkpoint`);
    }

    let effectiveRealm: string | null = cpRealm;
    if (cpRealm !== null) {
      for (const seen of cpSeenRealms) {
        if (seen !== cpRealm) {
          this.failCheckpoint(`legacy checkpoint realmId=${cpRealm} contradicts ${cpFile} realmId=${seen}; refusing to overwrite checkpoint`);
        }
      }
    } else {
      if (cpSeenRealms.size > 1) {
        this.failCheckpoint(`legacy checkpoint has no realmId while ${cpFile} mixes multiple realms (${[...cpSeenRealms].join(", ")}); refusing to overwrite checkpoint`);
      }
      effectiveRealm = cpSeenRealms.size === 1 ? ([...cpSeenRealms][0] ?? null) : null;
    }

    const candidate = createProjectionState(effectiveRealm);
    try {
      this.scanOlderFilesInto(candidate, files, cpFile, true);
    } catch (err) {
      this.failCheckpoint(`failed rebuilding projections before legacy ${cpFile}: ${errorMessage(err)}`, err);
    }

    let cpAuthCount = 0;
    let cpLastAuthEpoch: string | null = null;
    let cpSawCpEpoch = false;
    let cpSawStartup = false;

    for (const parsed of cpParsed) {
      const foreign = this.isForeignEventIn(candidate, parsed);
      this.ingestParsedInto(candidate, parsed, false, cpFile, false);
      if (foreign) continue;

      const attributable = effectiveRealm === null
        || parsed.realmId === effectiveRealm
        || (parsed.realmId === undefined && isNonEmptyString(parsed.epoch) && candidate.epochRealms.get(parsed.epoch) === effectiveRealm);
      if (attributable) cpAuthCount++;

      if (isNonEmptyString(parsed.epoch)) {
        cpLastAuthEpoch = parsed.epoch;
        if (cpEpoch !== null && parsed.epoch === cpEpoch) cpSawCpEpoch = true;
      }
      if (parsed.type === "file.header" && cpEpoch !== null && parsed.epoch === cpEpoch
        && parsed.startedSeq !== undefined && isNonNegSafeInt(parsed.startedSeq) && parsed.startedSeq !== cpLoadedSeq) {
        this.failCheckpoint(`legacy checkpoint loadedSeq=${cpLoadedSeq} contradicts ${cpFile} file.header startedSeq=${parsed.startedSeq} for epoch ${cpEpoch}`);
      }
      if (parsed.type === "server.started" && isNonEmptyString(parsed.epoch) && isNonNegSafeInt(parsed.loadedSeq)) {
        cpSawStartup = true;
      }
      if (cpEpoch !== null && parsed.epoch === cpEpoch && isNonNegSafeInt(parsed.seq) && parsed.seq < cpLoadedSeq) {
        this.failCheckpoint(`legacy checkpoint loadedSeq=${cpLoadedSeq} contradicts ${cpFile} event seq=${parsed.seq} in epoch ${cpEpoch}`);
      }
    }

    if (cpRealm !== null && cpAuthCount === 0) {
      this.failCheckpoint(`legacy checkpoint realmId=${cpRealm} has no matching events in ${cpFile}[0..${cpOffset}); refusing to overwrite checkpoint`);
    }

    if (cpEpoch === null) {
      if (cpSawStartup || candidate.currentEpoch !== null) {
        this.failCheckpoint(`legacy checkpoint currentEpoch=null contradicts observed startup epoch=${candidate.currentEpoch}; refusing to overwrite checkpoint`);
      }
    } else {
      if (candidate.contestedStartups.has(cpEpoch)) {
        this.failCheckpoint(`legacy checkpoint epoch=${cpEpoch} has conflicting server.started records; refusing to overwrite checkpoint`);
      }
      const cpEpochStartup = candidate.startupsByEpoch.get(cpEpoch);
      if (cpEpochStartup !== undefined && cpEpochStartup.loadedSeq !== cpLoadedSeq) {
        this.failCheckpoint(`legacy checkpoint loadedSeq=${cpLoadedSeq} contradicts server.started loadedSeq=${cpEpochStartup.loadedSeq} for epoch ${cpEpoch}`);
      }
      if (cpSawStartup && (candidate.currentEpoch !== cpEpoch || candidate.loadedSeq !== cpLoadedSeq)) {
        this.failCheckpoint(`legacy checkpoint (${cpEpoch}, loadedSeq=${cpLoadedSeq}) contradicts ${cpFile} server.started (${candidate.currentEpoch}, loadedSeq=${candidate.loadedSeq})`);
      }
      if (cpLastAuthEpoch !== null && cpLastAuthEpoch !== cpEpoch) {
        this.failCheckpoint(`legacy checkpoint currentEpoch=${cpEpoch} contradicts ${cpFile} trailing epoch=${cpLastAuthEpoch}; refusing to overwrite checkpoint`);
      }
      if (!cpSawCpEpoch && !candidate.startupsByEpoch.has(cpEpoch) && candidate.currentEpoch !== cpEpoch) {
        this.failCheckpoint(`legacy checkpoint currentEpoch=${cpEpoch} has no corroborating records in ${cpFile} or older history; refusing to overwrite checkpoint`);
      }
      if (candidate.currentEpoch !== null && candidate.currentEpoch !== cpEpoch) {
        if (cpLastAuthEpoch !== cpEpoch) {
          this.failCheckpoint(`legacy checkpoint currentEpoch=${cpEpoch} contradicts rebuilt epoch=${candidate.currentEpoch}; refusing to overwrite checkpoint`);
        }
        candidate.currentEpoch = cpEpoch;
        candidate.loadedSeq = cpLoadedSeq;
      } else if (candidate.currentEpoch === cpEpoch && candidate.loadedSeq !== cpLoadedSeq) {
        this.failCheckpoint(`legacy checkpoint loadedSeq=${cpLoadedSeq} contradicts rebuilt loadedSeq=${candidate.loadedSeq} for epoch ${cpEpoch}`);
      } else if (candidate.currentEpoch === null) {
        candidate.currentEpoch = cpEpoch;
        candidate.loadedSeq = cpLoadedSeq;
      }
    }

    if (candidate.realmId === null && effectiveRealm !== null) candidate.realmId = effectiveRealm;
    candidate.lockedRealmId = cpRealmConfirmed ? (cpRealm ?? effectiveRealm) : null;
    this.applyRollbacksSinglePass(candidate);

    const verifiedHash = scan.hashState.copy().digest("hex");
    this.commitCheckpointState(candidate, cpFile, cpOffset, cpNextIndex, verifiedHash, makeStatCache(cpFile, cpOffset, scan.afterStat, this.now()));
    this.checkpointNeedsSave = true;
    return { hashState: scan.hashState, afterStat: scan.afterStat };
  }

  saveCheckpoint(): void {
    this.assertCheckpointHealthy("save checkpoint");
    this.storageGuard?.();
    if (this.storageGuard !== undefined) assertSafeChildPath(this.stateDir, this.checkpointPath, "checkpoint.json");
    fs.mkdirSync(this.stateDir, { recursive: true });
    const tmp = `${this.checkpointPath}.${crypto.randomUUID()}.tmp`;
    const cp: Checkpoint = {
      file: this.file ?? "",
      offset: this.offset,
      nextIndex: this.nextIndex,
      currentEpoch: this.proj.currentEpoch,
      loadedSeq: this.proj.loadedSeq,
      realmId: this.proj.realmId,
      realmConfirmed: this.authoritativeRealmId !== null,
      prefixSha256: this.prefixSha256,
    };
    try {
      fs.writeFileSync(tmp, JSON.stringify(cp), { flag: "wx" });
      fs.renameSync(tmp, this.checkpointPath);
      this.checkpointNeedsSave = false;
    } finally {
      try { fs.unlinkSync(tmp); } catch { /* already renamed or never created */ }
    }
  }

  listFiles(): string[] {
    let names: string[];
    try {
      names = fs.readdirSync(this.economyDir);
    } catch (err) {
      if (errorCode(err) === "ENOENT") return [];
      throw err;
    }
    return names.filter((n) => EVENT_FILE.test(n)).sort();
  }

  /** Reads everything new. Returns the number of events ingested. */
  poll(): number {
    this.assertCheckpointHealthy("poll events");
    this.storageGuard?.();
    const files = this.listFiles();
    const oldest = files[0];
    if (oldest === undefined) {
      if (this.checkpointNeedsSave) this.saveCheckpoint();
      return 0;
    }
    const checkpointed = this.file;
    let idx = checkpointed === null ? -1 : files.indexOf(checkpointed);
    let dirty = this.checkpointNeedsSave;
    if (idx < 0) {
      const nextIdx = checkpointed === null ? 0 : files.findIndex((f) => f > checkpointed);
      if (checkpointed !== null && nextIdx < 0) {
        if (dirty) this.saveCheckpoint();
        return 0;
      }
      idx = nextIdx < 0 ? 0 : nextIdx;
      this.file = files[idx] ?? oldest;
      this.offset = 0;
      this.prefixSha256 = null;
      this.statCache = null;
      this.checkpointNeedsSave = true;
      dirty = true;
    }
    let ingested = 0;
    for (;;) {
      const next = files[idx + 1];
      const result = this.readCurrentFile(files, next !== undefined);
      ingested += result.count;
      if (result.changed) {
        this.checkpointNeedsSave = true;
        dirty = true;
      }
      if (next === undefined || !result.complete) break;
      idx++;
      this.file = next;
      this.offset = 0;
      this.prefixSha256 = null;
      this.statCache = null;
      this.checkpointNeedsSave = true;
      dirty = true;
    }
    if (ingested > 0 || dirty || this.checkpointNeedsSave) {
      this.checkpointNeedsSave = true;
      this.saveCheckpoint();
    }
    return ingested;
  }

  private purgeEventsFromOrAfter(sourceFile: string): void {
    let removed = 0;
    let maxRemovedIdx = -1;
    const kept: LedgerEvent[] = [];
    for (const ev of this.events) {
      const src = this.eventSources.get(ev);
      if (src === undefined || src >= sourceFile) {
        removed++;
        if (ev._idx > maxRemovedIdx) maxRemovedIdx = ev._idx;
      } else {
        kept.push(ev);
      }
    }
    if (removed > 0) {
      this.events = kept;
      this.dropped += removed;
      this.invalidatedEvents += removed;
      if (maxRemovedIdx > this.lastGapIndex) this.lastGapIndex = maxRemovedIdx;
    } else if (this.nextIndex > 0) {
      this.lastGapIndex = Math.max(this.lastGapIndex, this.nextIndex - 1);
    }
  }

  private readCurrentFile(
    files: string[],
    hasNextDayFile: boolean,
  ): { count: number; changed: boolean; complete: boolean } {
    if (this.file === null) return { count: 0, changed: false, complete: false };
    const currentFile = this.file;
    const full = path.join(this.economyDir, currentFile);
    this.assertReadableEventFile(full);
    let fd: number;
    try {
      fd = fs.openSync(full, "r");
    } catch (err) {
      if (errorCode(err) === "ENOENT") return { count: 0, changed: false, complete: false };
      throw err;
    }

    try {
      const beforeStat = fs.fstatSync(fd, { bigint: true });
      const offsetBig = BigInt(this.offset);
      const nowMs = this.now();

      // Fast path: unchanged file with settled stat cache skips re-hashing the whole prefix.
      if (this.offset > 0
        && this.prefixSha256 !== null
        && beforeStat.size === offsetBig
        && this.statCache !== null
        && this.statCache.file === currentFile
        && this.statCache.offset === this.offset
        && sameStatKey(this.statCache, beforeStat)
        && isStatCacheSettled(this.statCache, nowMs)) {
        return { count: 0, changed: false, complete: !hasNextDayFile || this.pathStillMatchesFd(full, beforeStat) };
      }

      let replaced = false;
      let baseHash: crypto.Hash | null = null;
      let verifiedPrefixStat: fs.BigIntStats = beforeStat;

      if (beforeStat.size < offsetBig) {
        this.log.warn(`${currentFile} shrank from ${this.offset} to ${beforeStat.size}; rebuilding projections and re-reading`);
        replaced = true;
      } else if (this.offset > 0) {
        if (this.prefixSha256 !== null) {
          const check = hashPrefixChunked(fd, this.offset);
          if (check === null) return { count: 0, changed: false, complete: false };
          verifiedPrefixStat = check.afterStat;
          if (check.digest !== this.prefixSha256) {
            this.log.warn(`${currentFile} replaced at offset ${this.offset} (size=${beforeStat.size}); rebuilding projections and re-reading`);
            replaced = true;
          } else {
            baseHash = check.hashState;
          }
        } else {
          // A rotated legacy file without hash reappeared under the same name: verify strictly before accepting.
          const legacy = this.loadLegacyCheckpointFromFd(
            fd, files, currentFile, this.offset, this.nextIndex,
            this.proj.currentEpoch, this.proj.loadedSeq, this.proj.lockedRealmId ?? this.proj.realmId,
            this.authoritativeRealmId !== null,
          );
          verifiedPrefixStat = legacy.afterStat;
          baseHash = legacy.hashState;
        }
      }

      if (!replaced && beforeStat.size === offsetBig && verifiedPrefixStat.size === offsetBig) {
        if (baseHash !== null && this.offset > 0) {
          this.prefixSha256 = baseHash.copy().digest("hex");
          this.statCache = makeStatCache(currentFile, this.offset, verifiedPrefixStat, nowMs);
        }
        return { count: 0, changed: false, complete: !hasNextDayFile || this.pathStillMatchesFd(full, verifiedPrefixStat) };
      }

      // Stage 1 (read-only): read new tail (or full file on replacement) without mutating live state.
      const readOffset = replaced ? 0 : this.offset;
      const startHash = replaced ? crypto.createHash("sha256") : (baseHash ?? crypto.createHash("sha256"));
      const scan = scanFdChunked(fd, readOffset, null, startHash, false);
      if (scan.truncated) return { count: 0, changed: false, complete: false };

      let replacementProj: ProjectionState | null = null;
      if (replaced) {
        const candidate = createProjectionState(this.authoritativeRealmOf(this.proj));
        if (this.scanOlderFilesInto(candidate, files, currentFile, false).truncated) {
          return { count: 0, changed: false, complete: false };
        }
        replacementProj = candidate;
      }

      // Stage 2 (atomic in-memory commit): all reads succeeded and passed truncation checks.
      let changed = false;
      if (replaced && replacementProj !== null) {
        this.fileReplacements++;
        this.purgeEventsFromOrAfter(currentFile);
        this.applyRollbacksSinglePass(replacementProj, this.events, true);
        this.proj = replacementProj;
        this.offset = 0;
        this.prefixSha256 = null;
        this.statCache = null;
        changed = true;
      }

      let count = 0;
      if (scan.consumed > 0) {
        for (const item of scan.lines) {
          if (item.invalidUtf8 || item.text === null) {
            this.parseErrors++;
            this.log.warn(`invalid UTF-8 line in ${currentFile}`);
            continue;
          }
          let parsed: unknown;
          try { parsed = JSON.parse(item.text); } catch {
            this.parseErrors++;
            this.log.warn(`unparseable line in ${currentFile}: ${item.text.slice(0, 120)}`);
            continue;
          }
          if (!isRawEvent(parsed)) {
            this.parseErrors++;
            continue;
          }
          this.ingestParsedInto(this.proj, parsed, true, currentFile, true);
          count++;
        }
        const excess = this.events.length - this.maxEvents;
        if (excess > 0) {
          this.events.splice(0, excess);
          this.dropped += excess;
        }
        this.offset = readOffset + scan.consumed;
        this.prefixSha256 = scan.hashState !== null ? scan.hashState.copy().digest("hex") : null;
        this.statCache = makeStatCache(currentFile, this.offset, scan.afterStat, nowMs);
        changed = true;
      } else if (!replaced && this.offset === 0 && scan.readTotal === 0) {
        this.statCache = null;
      }

      const endPos = BigInt(readOffset) + BigInt(scan.readTotal);
      let complete = !scan.unterminated && scan.afterStat.size === endPos && BigInt(this.offset) === scan.afterStat.size;
      if (complete && hasNextDayFile) complete = this.pathStillMatchesFd(full, scan.afterStat);
      return { count, changed, complete };
    } finally {
      fs.closeSync(fd);
    }
  }

  private pathStillMatchesFd(fullPath: string, fdStat: fs.BigIntStats): boolean {
    try {
      return sameStatKey(fs.statSync(fullPath, { bigint: true }), fdStat);
    } catch (err) {
      return errorCode(err) === "ENOENT";
    }
  }

  /**
   * Rebuilds projections locked to `authRealm` when the first settled .bin overrides a provisional
   * stream realm (e.g. a foreign first event line on a fresh start without a confirmed checkpoint).
   * Preserves `this.events` and `this.nextIndex`, recomputing `rolledBack` under the authoritative realm.
   */
  private reconcileProjectionsToAuthoritativeRealm(authRealm: string): void {
    const candidate = createProjectionState(authRealm);
    let rebuiltFromDisk = false;
    if (this.file !== null) {
      const files = this.listFiles();
      const older = this.scanOlderFilesInto(candidate, files, this.file, false);
      if (!older.truncated) {
        if (this.offset === 0) {
          rebuiltFromDisk = true;
        } else {
          const full = path.join(this.economyDir, this.file);
          try {
            this.assertReadableEventFile(full);
            const fd = fs.openSync(full, "r");
            try {
              const scan = scanFdChunked(fd, 0, this.offset, null, false);
              if (!scan.truncated) {
                for (const item of scan.lines) {
                  if (item.invalidUtf8 || item.text === null) continue;
                  let parsed: unknown;
                  try { parsed = JSON.parse(item.text); } catch { continue; }
                  if (isRawEvent(parsed)) this.ingestParsedInto(candidate, parsed, false, this.file, false);
                }
                rebuiltFromDisk = true;
              }
            } finally {
              fs.closeSync(fd);
            }
          } catch {
            // Fall back to in-memory replay below if the file rotated or is unreadable right now.
          }
        }
      }
    }
    const target = rebuiltFromDisk ? candidate : createProjectionState(authRealm);
    if (!rebuiltFromDisk) {
      for (const ev of this.events) {
        const { _idx: _skipIdx, rolledBack: _skipRb, ...raw } = ev;
        this.ingestParsedInto(target, raw, false, this.eventSources.get(ev) ?? (this.file ?? ""), false);
      }
    }
    this.applyRollbacksSinglePass(target, this.events, true);
    this.proj = target;
    this.checkpointNeedsSave = true;
  }

  setDurable(watermark: Watermark | null, extra?: DurableContext): void {
    if (watermark === null) {
      this.durable = null;
      this.binHistoryCutoffs.clear();
      this.binConflictedEpochs.clear();
      return;
    }
    if (!isNonEmptyString(watermark.realmId) || watermark.epoch === "" || !isNonNegSafeInt(watermark.seq)) {
      this.log.warn("ignoring incomplete durable watermark");
      return;
    }
    // Only an authoritative realm (confirmed checkpoint or prior settled .bin) may reject a settled
    // .bin. On a fresh start without a checkpoint, a provisional foreign first event line must NOT
    // preempt the authoritative settled .bin.
    const lockedRealm = this.authoritativeRealmId;
    if (lockedRealm !== null && watermark.realmId !== lockedRealm) {
      this.log.warn(`ignoring durable watermark for foreign realm ${watermark.realmId} (expected ${lockedRealm})`);
      return;
    }
    const realmChanged = this.proj.realmId !== watermark.realmId;
    const wasUnconfirmed = lockedRealm === null;
    this.durable = watermark;
    this.proj.lockedRealmId = watermark.realmId;
    this.proj.realmId = watermark.realmId;

    const prevHistory = this.binHistoryCutoffs;
    const nextHistory = new Map<string, number>();
    const nextConflicts = new Set<string>();
    const changedCutoffs = new Map<string, number>();

    if (extra?.history !== undefined) {
      for (const h of extra.history) {
        if (h.epoch === "" || !isNonNegSafeInt(h.loadedSeq) || nextConflicts.has(h.epoch)) continue;
        const prev = nextHistory.get(h.epoch);
        if (prev !== undefined && prev !== h.loadedSeq) {
          nextConflicts.add(h.epoch);
          nextHistory.delete(h.epoch);
          continue;
        }
        nextHistory.set(h.epoch, h.loadedSeq);
      }
    }
    for (const [epoch, loadedSeq] of nextHistory) {
      const old = prevHistory.get(epoch);
      if (old === undefined || loadedSeq < old) changedCutoffs.set(epoch, loadedSeq);
    }
    this.binHistoryCutoffs = nextHistory;
    this.binConflictedEpochs = nextConflicts;

    const needsReconcile = (realmChanged || (wasUnconfirmed && this.proj.streamConflictedEpochs.size > 0))
      && (this.file !== null || this.events.length > 0);
    if (needsReconcile) {
      this.reconcileProjectionsToAuthoritativeRealm(watermark.realmId);
    } else if (changedCutoffs.size > 0 && this.durableMatchesRealmIn(this.proj)) {
      this.markRolledBackBatch(this.proj, changedCutoffs, this.events);
    }
    if (wasUnconfirmed) {
      this.checkpointNeedsSave = true;
    }
  }

  /** Latest non-rolled-back exchange.config projection (survives restarts and ring eviction). */
  latestExchangeConfig(): { currencies: unknown[]; sources: boolean } | null {
    for (let i = this.proj.exchangeConfigs.length - 1; i >= 0; i--) {
      const ev = this.proj.exchangeConfigs[i];
      if (ev === undefined || ev.rolledBack) continue;
      if (Array.isArray(ev.currencies)) return { currencies: ev.currencies, sources: ev.sources === true };
    }
    return null;
  }

  /** Latest non-rolled-back exchange outcome event for an order (survives restarts and ring eviction). */
  orderOutcome(orderId: string): LedgerEvent | null {
    const list = this.proj.orderOutcomes.get(orderId);
    if (list === undefined) return null;
    for (let i = list.length - 1; i >= 0; i--) {
      const ev = list[i];
      if (ev !== undefined && !ev.rolledBack) return ev;
    }
    return null;
  }

  isDurable(ev: LedgerEvent): boolean {
    if (ev.rolledBack || !isNonEmptyString(ev.epoch) || !isNonNegSafeInt(ev.seq)) return false;
    if (this.isForeignEventIn(this.proj, ev)) return false;
    const authRealm = this.authoritativeRealmOf(this.proj);
    if (authRealm === null) return false;
    if (ev.realmId === undefined && this.proj.epochRealms.get(ev.epoch) !== authRealm) return false;

    const { cutoff, conflict } = this.resolveProvenCutoffIn(this.proj, ev.epoch, authRealm);
    if (conflict) return false;

    const binOnEpoch = this.durableMatchesRealmIn(this.proj) && this.durable !== null && this.durable.epoch === ev.epoch;
    if (binOnEpoch && cutoff !== null && this.durable !== null && this.durable.seq > cutoff) return false;

    if (ev.epoch === this.proj.currentEpoch) {
      if (cutoff !== null && ev.seq > cutoff) return false;
      return binOnEpoch && this.durable !== null && ev.seq <= this.durable.seq;
    }

    if (cutoff !== null) return ev.seq <= cutoff;
    if (binOnEpoch && this.durable !== null) return ev.seq <= this.durable.seq;
    return false;
  }

  cursorOf(ev: LedgerEvent): string {
    return `idx:${ev._idx}`;
  }

  /** Resolve an `after` cursor to an arrival index (exclusive). -1 = from the start, null = unknown. */
  resolveCursor(after: string): number | null {
    if (after === "") return -1;
    const m = /^idx:(\d+)$/.exec(after);
    if (m !== null) return Number(m[1]);
    const colon = after.lastIndexOf(":");
    if (colon > 0) {
      const epoch = after.slice(0, colon);
      const seq = Number(after.slice(colon + 1));
      for (let i = this.events.length - 1; i >= 0; i--) {
        const ev = this.events[i];
        if (ev !== undefined && ev.epoch === epoch && ev.seq === seq) return ev._idx;
      }
    }
    return null;
  }

  ledger(after: string, limit = 500): LedgerPage | null {
    this.assertCheckpointHealthy("read ledger");
    const from = this.resolveCursor(after);
    if (from === null) return null;
    const out: LedgerEntry[] = [];
    for (const ev of this.events) {
      if (ev._idx <= from) continue;
      const { _idx: _skip, ...rest } = ev;
      out.push({ ...rest, cursor: this.cursorOf(ev), durable: this.isDurable(ev) });
      if (out.length >= limit) break;
    }
    const last = out[out.length - 1];
    const next = last !== undefined ? last.cursor : (from >= 0 ? `idx:${from}` : null);
    const page: LedgerPage = { events: out, next, exhausted: out.length < limit };
    if (this.lastGapIndex >= 0 && from <= this.lastGapIndex) page.gap = true;
    return page;
  }

  stats(): Record<string, unknown> {
    return {
      events: this.events.length,
      dropped: this.dropped,
      invalidatedEvents: this.invalidatedEvents,
      fileReplacements: this.fileReplacements,
      nextIndex: this.nextIndex,
      file: this.file,
      offset: this.offset,
      parseErrors: this.parseErrors,
      currentEpoch: this.proj.currentEpoch,
      loadedSeq: this.proj.loadedSeq,
      realmId: this.proj.realmId,
      durable: this.durable,
      lastEventTs: this.lastEventTs,
      ...(this.checkpointError !== null ? { checkpointError: this.checkpointError } : {}),
    };
  }
}
