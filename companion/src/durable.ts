// Settled global_mod_data.bin poller: derives the durable watermark, epoch history/archive
// cutoffs, and validated md.exchange.tombstones without touching bin.ts.
//
// Invariants:
// - The game writes global_mod_data.tmp, copies it over global_mod_data.bin, then deletes .tmp
//   (GlobalModData.java:258-266). A snapshot is NEVER reported durable until:
//     1) global_mod_data.tmp is absent,
//     2) two consecutive polls observe the exact same (dev, ino, size, mtimeNs, ctimeNs, sha256)
//        with matching before/after fstat on each read,
//     3) the parsed economy table carries a complete {realmId, epoch, seq} (and valid loadedSeq if
//        present) that matches the active realm (when known) and does not move backwards within
//        the same realm+epoch.
// - Once settled and outside the coarse-timestamp racy window, unchanged files skip full-file
//   reads and hashing via bigint stat comparison (dev, ino, size, mtimeNs, ctimeNs) without
//   breaking same-length replacement detection, two-poll stability checks, or pending retries.
// - Publishing {economyDir}/durable.json is gated by storageGuard + symlink checks.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { economyWatermark, parseGlobalModData, type LuaTable, type LuaValue, type ParsedModData, type Watermark } from "./bin.ts";
import { assertSafeChildPath } from "./config.ts";
import { errorCode, errorMessage, type Logger } from "./events.ts";
import type { DurableRecord, PendingPublish, WatermarkState } from "./server.ts";

export interface BinHistoryEntry {
  epoch: string;
  loadedSeq: number;
}

export interface BinTombstone {
  status: "deposited" | "failed";
  epoch: string;
  seq: number;
  ts: number;
  txId?: string;
  reason?: string;
  username?: string;
  account?: string;
  currency?: string;
  amount?: number;
  source?: string;
}

export interface BinSnapshot {
  watermark: Watermark & { realmId: string };
  /** Loaded rollback floor of the current epoch (md.meta.loadedSeq), or null if absent. */
  loadedSeq: number | null;
  history: BinHistoryEntry[];
  /** Epochs whose entries in md.meta.history disagreed on loadedSeq. */
  historyConflicts: Set<string>;
  /** Pruned epoch cutoffs (md.meta.archive: epoch -> loadedSeq). */
  archive: Map<string, number>;
  /** True when md.meta.archive existed as a Lua table in the snapshot. */
  hasArchive: boolean;
  /** null when the bin has no md.exchange.tombstones table; Map of valid tombstones when present. */
  tombstones: Map<string, BinTombstone> | null;
}

export interface ExtractedBin {
  watermark: Watermark | null;
  snapshot: BinSnapshot | null;
  incomplete: boolean;
}

export interface ModDataPollerOptions {
  modDataBin: string;
  modDataTag: string;
  economyDir: string;
  durableFile?: string;
  storageGuard?: () => void;
  /** Confirmed checkpoint or settled world only, never an unconfirmed event stream. */
  expectedRealmId?: () => string | null;
  onSettled?: (snapshot: BinSnapshot) => void;
  log?: Logger;
  now?: () => number;
  /** Minimum age (ms) after file mtime/ctime and last parse before trusting stat-only fast path. */
  statTrustAgeMs?: number;
}

interface StatFingerprint {
  dev: bigint;
  ino: bigint;
  size: bigint;
  mtimeNs: bigint;
  ctimeNs: bigint;
  mtimeMs: number;
  ctimeMs: number;
  sizeNum: number;
}

interface ObservedFile {
  stat: StatFingerprint;
  digest: string;
}

interface ParsedFile extends ObservedFile {
  /** Wall time (ms) when bytes+digest were last verified to match `stat`. */
  verifiedAt: number;
}

const DEFAULT_STAT_TRUST_AGE_MS = 2000;

function toStatFingerprint(st: fs.BigIntStats): StatFingerprint {
  return {
    dev: st.dev,
    ino: st.ino,
    size: st.size,
    mtimeNs: st.mtimeNs,
    ctimeNs: st.ctimeNs,
    mtimeMs: Number(st.mtimeMs),
    ctimeMs: Number(st.ctimeMs),
    sizeNum: Number(st.size),
  };
}

function sameStat(a: StatFingerprint, b: StatFingerprint): boolean {
  return a.dev === b.dev
    && a.ino === b.ino
    && a.size === b.size
    && a.mtimeNs === b.mtimeNs
    && a.ctimeNs === b.ctimeNs;
}

function luaInt(v: LuaValue | undefined): number | null {
  return typeof v === "number" && Number.isSafeInteger(v) ? v : null;
}

function luaNonEmptyStr(v: LuaValue | undefined): string | null {
  return typeof v === "string" && v !== "" ? v : null;
}

function isLuaTable(v: LuaValue | undefined): v is LuaTable {
  return typeof v === "object" && v !== null;
}

function extractHistory(table: LuaTable): { history: BinHistoryEntry[]; conflicts: Set<string> } {
  const out: BinHistoryEntry[] = [];
  const seen = new Map<string, number>();
  const conflicts = new Set<string>();
  if (!isLuaTable(table.meta)) return { history: out, conflicts };
  const history = table.meta.history;
  if (!isLuaTable(history)) return { history: out, conflicts };
  const keys = Object.keys(history).sort((a, b) => {
    const na = Number(a);
    const nb = Number(b);
    if (Number.isFinite(na) && Number.isFinite(nb) && String(na) === a && String(nb) === b) {
      return na - nb;
    }
    return a < b ? -1 : a > b ? 1 : 0;
  });
  for (const key of keys) {
    const entry = history[key];
    if (!isLuaTable(entry)) continue;
    const epoch = luaNonEmptyStr(entry.epoch);
    const loadedSeq = luaInt(entry.loadedSeq);
    if (epoch === null || loadedSeq === null || loadedSeq < 0) continue;
    const prev = seen.get(epoch);
    if (prev !== undefined && prev !== loadedSeq) {
      conflicts.add(epoch);
    } else {
      seen.set(epoch, loadedSeq);
    }
    out.push({ epoch, loadedSeq });
  }
  return { history: out, conflicts };
}

function extractArchive(table: LuaTable): { archive: Map<string, number>; hasArchive: boolean } {
  const out = new Map<string, number>();
  if (!isLuaTable(table.meta)) return { archive: out, hasArchive: false };
  const raw = table.meta.archive;
  if (!isLuaTable(raw)) return { archive: out, hasArchive: false };
  for (const [epoch, val] of Object.entries(raw)) {
    if (epoch === "") continue;
    const loadedSeq = luaInt(val);
    if (loadedSeq === null || loadedSeq < 0) continue;
    out.set(epoch, loadedSeq);
  }
  return { archive: out, hasArchive: true };
}

/**
 * Extracts only tombstones matching ECExchange.lua's real record layout:
 * - Always: status ("deposited" | "failed"), non-empty epoch, non-negative int seq, non-negative int ts.
 * - deposited: seq >= 1, non-empty txId, username, currency, int amount >= 1 (optional non-empty account, source).
 * - failed: non-empty reason (optional non-empty username, currency, source; invalid optional fields on
 *   malformed orders are ignored because ECExchange.lua copies raw order fields into failed records).
 */
function extractTombstones(table: LuaTable): Map<string, BinTombstone> | null {
  if (!isLuaTable(table.exchange)) return null;
  const raw = table.exchange.tombstones;
  if (!isLuaTable(raw)) return null;
  const out = new Map<string, BinTombstone>();
  for (const [orderId, entry] of Object.entries(raw)) {
    if (orderId === "" || !isLuaTable(entry)) continue;
    const status = entry.status;
    if (status !== "deposited" && status !== "failed") continue;
    const epoch = luaNonEmptyStr(entry.epoch);
    const seq = luaInt(entry.seq);
    const ts = luaInt(entry.ts);
    if (epoch === null || seq === null || seq < 0 || ts === null || ts < 0) continue;

    if (status === "deposited") {
      if (seq < 1) continue;
      const txId = luaNonEmptyStr(entry.txId);
      const username = luaNonEmptyStr(entry.username);
      const currency = luaNonEmptyStr(entry.currency);
      const amount = luaInt(entry.amount);
      if (txId === null || username === null || currency === null || amount === null || amount < 1) continue;
      const tomb: BinTombstone = { status, epoch, seq, ts, txId, username, currency, amount };
      if (entry.account !== undefined) {
        const account = luaNonEmptyStr(entry.account);
        if (account === null) continue;
        tomb.account = account;
      }
      if (entry.source !== undefined) {
        const source = luaNonEmptyStr(entry.source);
        if (source === null) continue;
        tomb.source = source;
      }
      out.set(orderId, tomb);
      continue;
    }

    // status === "failed"
    const reason = luaNonEmptyStr(entry.reason);
    if (reason === null) continue;
    const tomb: BinTombstone = { status, epoch, seq, ts, reason };
    const username = luaNonEmptyStr(entry.username);
    if (username !== null) tomb.username = username;
    const currency = luaNonEmptyStr(entry.currency);
    if (currency !== null) tomb.currency = currency;
    const source = luaNonEmptyStr(entry.source);
    if (source !== null) tomb.source = source;
    out.set(orderId, tomb);
  }
  return out;
}

export function extractBinSnapshot(parsed: ParsedModData, tag: string): ExtractedBin {
  const table = parsed.tables.get(tag);
  if (table === undefined) return { watermark: null, snapshot: null, incomplete: false };
  const watermark = economyWatermark(parsed, tag);
  if (watermark === null) return { watermark: null, snapshot: null, incomplete: true };
  if (watermark.realmId === null || watermark.realmId === "" || watermark.epoch === ""
    || !Number.isSafeInteger(watermark.seq) || watermark.seq < 0) {
    return { watermark, snapshot: null, incomplete: true };
  }
  let loadedSeq: number | null = null;
  if (isLuaTable(table.meta) && table.meta.loadedSeq !== undefined) {
    const parsedLoaded = luaInt(table.meta.loadedSeq);
    if (parsedLoaded === null || parsedLoaded < 0 || parsedLoaded > watermark.seq) {
      return { watermark, snapshot: null, incomplete: true };
    }
    loadedSeq = parsedLoaded;
  }
  const completeMark = { realmId: watermark.realmId, epoch: watermark.epoch, seq: watermark.seq };
  const { history, conflicts } = extractHistory(table);
  const { archive, hasArchive } = extractArchive(table);
  return {
    watermark: completeMark,
    snapshot: {
      watermark: completeMark,
      loadedSeq,
      history,
      historyConflicts: conflicts,
      archive,
      hasArchive,
      tombstones: extractTombstones(table),
    },
    incomplete: false,
  };
}

function readStableBytes(file: string): { bytes: Buffer; stat: StatFingerprint; digest: string } {
  const fd = fs.openSync(file, "r");
  try {
    const before = toStatFingerprint(fs.fstatSync(fd, { bigint: true }));
    if (before.size > BigInt(Number.MAX_SAFE_INTEGER)) {
      throw new Error("snapshot_too_large");
    }
    const bytes = Buffer.allocUnsafe(before.sizeNum);
    let read = 0;
    while (read < bytes.length) {
      const n = fs.readSync(fd, bytes, read, bytes.length - read, read);
      if (n === 0) break;
      read += n;
    }
    const after = toStatFingerprint(fs.fstatSync(fd, { bigint: true }));
    if (read !== bytes.length || !sameStat(before, after)) {
      throw new Error("snapshot_changed");
    }
    const digest = crypto.createHash("sha256").update(bytes).digest("hex");
    return { bytes, stat: before, digest };
  } finally {
    fs.closeSync(fd);
  }
}

function tmpSavePresent(modDataBin: string): boolean {
  const tmpPath = path.join(path.dirname(modDataBin), "global_mod_data.tmp");
  try {
    fs.lstatSync(tmpPath);
    return true;
  } catch (err) {
    const code = errorCode(err);
    if (code === "ENOENT" || code === "ENOTDIR") return false;
    // If we cannot verify .tmp absence, fail closed and treat the snapshot as unsettled.
    return true;
  }
}

export class ModDataPoller {
  readonly modDataBin: string;
  readonly modDataTag: string;
  readonly economyDir: string;
  readonly durableFile: string;
  readonly storageGuard?: () => void;
  readonly expectedRealmId?: () => string | null;
  readonly onSettled?: (snapshot: BinSnapshot) => void;
  readonly log: Logger;
  readonly now: () => number;
  readonly statTrustAgeMs: number;

  readonly state: Required<WatermarkState> = {
    durable: null,
    mtime: null,
    parsedAt: null,
    error: null,
    sizeBytes: null,
    published: null,
    pending: null,
    publishError: null,
  };

  private observed: ObservedFile | null = null;
  private lastParsed: ParsedFile | null = null;
  private pendingStat: StatFingerprint | null = null;
  private pendingDigest: string | null = null;
  private latestSnapshot: BinSnapshot | null = null;

  constructor(options: ModDataPollerOptions) {
    this.modDataBin = options.modDataBin;
    this.modDataTag = options.modDataTag;
    this.economyDir = options.economyDir;
    this.durableFile = options.durableFile ?? path.join(options.economyDir, "durable.json");
    this.storageGuard = options.storageGuard;
    this.expectedRealmId = options.expectedRealmId;
    this.onSettled = options.onSettled;
    this.log = options.log ?? console;
    this.now = options.now ?? Date.now;
    this.statTrustAgeMs = options.statTrustAgeMs ?? DEFAULT_STAT_TRUST_AGE_MS;
  }

  snapshot(): BinSnapshot | null {
    return this.latestSnapshot;
  }

  private clearPending(): void {
    this.state.pending = null;
    this.pendingStat = null;
    this.pendingDigest = null;
  }

  /**
   * True only when `lastParsed` was verified AFTER the file's mtime/ctime had already aged out of
   * the coarse filesystem timestamp quantum (git racy-clean invariant): no write occurring after
   * `verifiedAt` can share the same (mtimeNs, ctimeNs) on a monotonic clock.
   */
  private isVerifiedSafe(parsed: ParsedFile): boolean {
    const fileTs = Math.max(parsed.stat.mtimeMs, parsed.stat.ctimeMs);
    return parsed.verifiedAt - fileTs >= this.statTrustAgeMs;
  }

  private checkStorageGuard(context: string): void {
    try {
      this.storageGuard?.();
    } catch (err) {
      this.observed = null;
      this.clearPending();
      const failure = errorMessage(err);
      if (failure !== this.state.error) {
        this.log.warn(`${context} blocked by storage guard: ${failure}`);
      }
      this.state.error = failure;
      this.state.publishError = failure;
      throw err;
    }
  }

  private publishPending(stat: StatFingerprint, digest: string | null): void {
    const next = this.state.pending;
    if (next === null) return;
    if (this.pendingStat === null
      || !sameStat(this.pendingStat, stat)
      || (digest !== null && this.pendingDigest !== digest)) {
      this.clearPending();
      return;
    }
    const prev = this.state.published;
    if (prev !== null && prev.realmId === next.realmId && prev.epoch === next.epoch && next.seq <= prev.seq) {
      this.clearPending();
      this.state.publishError = null;
      return;
    }
    this.checkStorageGuard("durable.json publish");

    const record: DurableRecord = { realmId: next.realmId, epoch: next.epoch, seq: next.seq, ts: this.now() };
    const tmp = `${this.durableFile}.${crypto.randomUUID()}.tmp`;
    let tmpWritten = false;
    try {
      assertSafeChildPath(this.economyDir, this.durableFile, "durable.json");
      assertSafeChildPath(this.economyDir, tmp, "durable.json temp file");
      fs.mkdirSync(path.dirname(this.durableFile), { recursive: true });
      assertSafeChildPath(this.economyDir, this.durableFile, "durable.json");
      assertSafeChildPath(this.economyDir, tmp, "durable.json temp file");
      fs.writeFileSync(tmp, JSON.stringify(record) + "\n", { flag: "wx" });
      tmpWritten = true;
      fs.renameSync(tmp, this.durableFile);
      tmpWritten = false;
    } catch (err) {
      const failure = errorMessage(err);
      if (failure !== this.state.publishError) {
        this.log.warn(`durable.json write failed (previous file kept, retrying every poll): ${failure}`);
      }
      this.state.publishError = failure;
      return;
    } finally {
      if (tmpWritten) {
        try { fs.unlinkSync(tmp); } catch { /* ignore cleanup errors */ }
      }
    }
    this.clearPending();
    this.state.published = record;
    this.state.publishError = null;
    this.log.info(`published durable.json realm=${record.realmId} epoch=${record.epoch} seq=${record.seq}`);
  }

  /**
   * Polls global_mod_data.bin once. Guards storage state before touching disk, and never
   * publishes or advances durable state on the first observation of a snapshot; requires two
   * identical observations with global_mod_data.tmp absent.
   */
  poll(): boolean {
    this.checkStorageGuard("moddata poll");

    if (tmpSavePresent(this.modDataBin)) {
      // Save is currently in progress: do not advance, do not publish pending from an unsettled file.
      this.observed = null;
      this.clearPending();
      return false;
    }

    let currentStat: StatFingerprint;
    try {
      currentStat = toStatFingerprint(fs.statSync(this.modDataBin, { bigint: true }));
    } catch (err) {
      this.observed = null;
      this.clearPending();
      this.state.error = errorCode(err) === "ENOENT" ? "snapshot_missing" : errorMessage(err);
      return false;
    }

    // Fast path for unchanged settled files whose bytes were already verified outside the
    // coarse-timestamp racy window: avoids reading and hashing global_mod_data.bin every 2 seconds
    // while still retrying pending durable.json publication and catching replacements via stat.
    if (this.lastParsed !== null
      && this.state.error === null
      && sameStat(this.lastParsed.stat, currentStat)
      && this.isVerifiedSafe(this.lastParsed)) {
      this.publishPending(currentStat, null);
      return false;
    }

    let sample: { bytes: Buffer; stat: StatFingerprint; digest: string };
    try {
      sample = readStableBytes(this.modDataBin);
    } catch (err) {
      this.observed = null;
      this.state.error = errorCode(err) === "ENOENT" ? "snapshot_missing" : errorMessage(err);
      return false;
    }
    const { bytes, stat, digest } = sample;
    // Retry publishing a previously settled watermark if its .bin is still identical.
    this.publishPending(stat, digest);

    if (this.lastParsed !== null
      && sameStat(this.lastParsed.stat, stat)
      && this.lastParsed.digest === digest
      && this.state.error === null) {
      // Bytes confirmed unchanged at a later wall time; promote verifiedAt so subsequent polls can
      // take the stat-only fast path once outside the racy window.
      this.lastParsed.verifiedAt = this.now();
      return false;
    }

    if (this.observed === null
      || !sameStat(this.observed.stat, stat)
      || this.observed.digest !== digest) {
      // First observation of this snapshot: stage only and wait for the next poll to confirm it settled.
      this.observed = { stat, digest };
      return false;
    }

    // Confirmed stable across two consecutive polls without .tmp present.
    let extracted: ExtractedBin;
    try {
      extracted = extractBinSnapshot(parseGlobalModData(bytes), this.modDataTag);
    } catch (err) {
      this.state.error = errorMessage(err);
      this.log.warn(`global_mod_data.bin parse failed (keeping previous watermark): ${this.state.error}`);
      return false;
    }

    const parsedAt = this.now();
    this.lastParsed = { stat, digest, verifiedAt: parsedAt };
    this.state.mtime = stat.mtimeMs;
    this.state.parsedAt = parsedAt;
    this.state.sizeBytes = stat.sizeNum;

    if (extracted.watermark === null && !extracted.incomplete) {
      this.state.error = null;
      this.log.warn(`table ${this.modDataTag} not present in global_mod_data.bin yet`);
      return false;
    }
    if (extracted.incomplete || extracted.snapshot === null) {
      this.state.error = null;
      this.state.publishError = "incomplete_watermark";
      const wm = extracted.watermark;
      this.log.warn(`durable.json not published: realmId/epoch/seq incomplete (realm=${wm?.realmId ?? "-"} epoch=${wm?.epoch ?? "-"} seq=${wm?.seq ?? "-"})`);
      return false;
    }

    const snap = extracted.snapshot;
    const mark = snap.watermark;
    const prev = this.state.durable;
    const expectedRealm = prev?.realmId ?? this.expectedRealmId?.() ?? null;
    if (expectedRealm !== null && expectedRealm !== mark.realmId) {
      const mismatch = `realm_mismatch: bin=${mark.realmId} expected=${expectedRealm}`;
      if (this.state.error !== mismatch) {
        this.log.warn(`ignoring global_mod_data.bin from foreign realm ${mark.realmId} (expected ${expectedRealm})`);
      }
      this.state.error = mismatch;
      this.state.publishError = "realm_mismatch";
      return false;
    }

    if (prev !== null && prev.realmId === mark.realmId && prev.epoch === mark.epoch && mark.seq < prev.seq) {
      this.state.error = null;
      this.log.warn(`watermark went backwards within epoch ${mark.epoch}: ${mark.seq} < ${prev.seq}; keeping the higher value`);
      return false;
    }

    this.state.error = null;
    this.state.durable = mark;
    this.latestSnapshot = snap;
    this.onSettled?.(snap);
    this.log.info(`durable watermark realm=${mark.realmId} epoch=${mark.epoch} seq=${mark.seq} (${stat.sizeNum} bytes)`);

    const nextPending: PendingPublish = {
      realmId: mark.realmId,
      epoch: mark.epoch,
      seq: mark.seq,
      mtime: stat.mtimeMs,
      size: stat.sizeNum,
    };
    this.state.pending = nextPending;
    this.pendingStat = stat;
    this.pendingDigest = digest;
    this.publishPending(stat, digest);
    return true;
  }
}
