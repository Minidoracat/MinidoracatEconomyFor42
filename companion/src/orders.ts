// External deposit orders (persistence spec 5.2, 5.4, 5.5; third-party contract in
// docs/deposit-orders-api.md): the companion is the only writer of
// {economyDir}/inbox/<orderId>.json. A caller (Watchcord, or any other holder of the shared key)
// POSTs an order pinned to the rate it showed the player, optionally naming its source; the
// companion re-checks the account binding and the pinned rate against the latest
// exchange.config projection, writes the file atomically without overwriting existing files, and
// answers 202. ECExchange.lua reads the file and reports exchange.deposited / exchange.failed on
// the event stream and records md.exchange.tombstones[orderId] in Global ModData.
//
// Durability & sweep safety:
// - While an inbox file still exists, event stream durability or a later epoch's loadedSeq is
//   NEVER sufficient (an earlier legacy failure sharing the prior seq could have crashed before
//   saving its tombstone). Durability requires a settled, same-realm global_mod_data.bin carrying
//   a structurally valid, in-bounds ECExchange tombstone (supporting cross-epoch history/archive
//   and bounded history pruning), or a previously persisted terminal index entry without conflict.
// - GET /ledger and GET /orders/<id> share the exact same order-outcome durability check via
//   Orders.isOrderEventDurable().
// - Persisted terminal outcomes in orders.json are never reversed by older or insufficient events
//   (e.g., an unsaved prior-epoch failure lingering in event projections after a later epoch
//   deposited and pruned its tombstone); genuinely newer/conflicting durable evidence holds the
//   order (durable=false, held=true) and logs an error.
// - Before unlinking any inbox file (new settlement or lingering retry), sweep() verifies the
//   file's content and payloadHash against the index (or tombstone + self-consistent payloadHash
//   when recovering a missing index); unverifiable files are never deleted.
// - Corrupt/unreadable orders.json, open historical reserved-name entries, or reserved-name inbox
//   files fail closed on loadIndex() without overwriting orders.json; new reserved-name orders
//   remain rejected while already-settled historical reserved-name entries stay visible.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { assertSafeChildPath } from "./config.ts";
import type { BinSnapshot, BinTombstone } from "./durable.ts";
import { errorCode, errorMessage, type LedgerEntry, type LedgerEvent, type Logger } from "./events.ts";
import type { AccountSource } from "./server.ts";

export interface ExchangeBlock {
  pointsPerCoin: number;
  perOrderMin: number;
  perOrderMax: number;
  perAccountDaily: number;
  serverDaily: number;
  rateVersion: number;
}

export interface ExchangeCurrency {
  id: string;
  enabled: boolean;
  nameOverride?: string;
  marketUnit?: boolean;
  balanceMax?: number;
  exchange: ExchangeBlock | null;
}

export interface OrderRequest {
  orderId: string;
  steamId64: string;
  username: string;
  currency: string;
  points: number;
  amount: number;
  rateSnapshot: number;
  rateVersion: number;
  reason?: string;
  /** Source id (`SOURCE_ID`); absent = "discord". Present but not a valid id is refused. */
  source?: string;
  /** Display name of the source; absent keeps the name the server already has. */
  sourceName?: string;
}

export type OrderStatus = "pending" | "deposited" | "failed" | "unknown";

export interface OrderView {
  orderId: string;
  status: OrderStatus;
  durable: boolean;
  inbox: boolean;
  event?: Record<string, unknown>;
  submittedAt?: number;
  /** Set when conflicting newer/durable evidence disagreed with a settled terminal outcome. */
  held?: boolean;
  conflict?: string;
}

export type OrderOutcomeEvent = LedgerEvent | LedgerEntry;

interface IndexEntry {
  hash: string;
  at: number;
  /** Terminal outcome once confirmed durable (persisted BEFORE inbox deletion). */
  outcome?: "deposited" | "failed";
  /** Unix ms when the terminal outcome was recorded (retention starts here; legacy entries use `at`). */
  settledAt?: number;
  /** Settled evidence identity from the verified tombstone (optional for legacy orders.json). */
  epoch?: string;
  seq?: number;
  txId?: string;
  reason?: string;
  /** Persisted hold reason when conflicting durable/newer evidence was observed. */
  conflict?: string;
}

export interface VerifiedInboxContent {
  req: OrderRequest;
  hash: string;
  hasRecordedHash: boolean;
}

interface VerifiedInboxFile extends VerifiedInboxContent {
  at: number;
}

interface EventSource {
  events: LedgerEvent[];
  isDurable(ev: LedgerEvent): boolean;
  realmId?: string | null;
  latestExchangeConfig?(): { currencies: unknown[]; sources: boolean } | null;
  orderOutcome?(orderId: string): LedgerEvent | null;
}

export interface OrdersOptions {
  inboxDir: string;
  stateDir: string;
  store: EventSource;
  accounts: Pick<AccountSource, "forSteam">;
  economyDir?: string;
  storageGuard?: () => void;
  log?: Logger;
  now?: () => number;
}

export interface Reply {
  status: number;
  body: Record<string, unknown>;
}

const ORDER_ID = /^[A-Za-z0-9_-]{1,64}$/;
// Mirrors zombie.scripting.FileName.RESERVED_NAMES (42.23 RC4 FileName.java:14-39, ModStorage.java:207-210).
const RESERVED_NAME = /^(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$/i;
const DIGITS_ONLY = /^\d+$/;
const STEAM_ID = /^\d{1,20}$/;
const SHA256_HEX = /^[0-9a-f]{64}$/;
export const INDEX_KEEP_MS = 30 * 24 * 3600 * 1000;
const REASON_MAX = 200;
// Matches ECServer.lua bounded history (20 starts) and archive (S.EPOCH_ARCHIVE_MAX = 1000).
const SERVER_HISTORY_LIMIT = 20;
const SERVER_ARCHIVE_LIMIT = 1000;
// Mirrors ECExchange.lua: the id goes into a ledger account name (EXTERNAL_<id>_<currency>), so
// lowercase letters and digits only, no underscore. The name is data shown in game; its length is
// counted in UTF-16 units on both sides (JS length, Kahlua #).
const SOURCE_ID = /^[a-z][a-z0-9]{0,15}$/;
const SOURCE_DEFAULT = "discord";
const SOURCE_NAME_MAX = 32;
const SOURCE_NAME_BAD = /[\u0000-\u001f\u007f-\u009f\u2028\u2029]/;
// Half of a surrogate pair is written to the inbox as a \uD83D escape that the Lua JSON reader
// refuses: the file would stay unread and the order would never settle.
const LONE_SURROGATE = /[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/g;
const UTF8_FATAL = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });

export function isOrderIdSyntax(orderId: string): boolean {
  return ORDER_ID.test(orderId);
}

export function isReservedOrderId(orderId: string): boolean {
  return RESERVED_NAME.test(orderId);
}

export function isValidOrderId(orderId: string): boolean {
  return ORDER_ID.test(orderId) && !RESERVED_NAME.test(orderId);
}

function wellFormed(s: string): boolean {
  LONE_SURROGATE.lastIndex = 0;
  return !LONE_SURROGATE.test(s);
}

function isInt(v: unknown, lo: number, hi: number): v is number {
  return typeof v === "number" && Number.isInteger(v) && v >= lo && v <= hi;
}

function isNonEmptyStr(v: unknown): v is string {
  return typeof v === "string" && v !== "";
}

function isPlainObject(v: unknown): v is Record<string, unknown> {
  return typeof v === "object" && v !== null && !Array.isArray(v);
}

/** Field of an unknown object, or undefined when the value is not an object. */
function field(v: unknown, key: string): unknown {
  return typeof v === "object" && v !== null && key in v ? (v as { [k: string]: unknown })[key] : undefined;
}

function parseExchange(v: unknown): ExchangeBlock | null {
  const pointsPerCoin = field(v, "pointsPerCoin");
  const perOrderMin = field(v, "perOrderMin");
  const perOrderMax = field(v, "perOrderMax");
  const perAccountDaily = field(v, "perAccountDaily");
  const serverDaily = field(v, "serverDaily");
  const rateVersion = field(v, "rateVersion");
  const max = Number.MAX_SAFE_INTEGER;
  if (!isInt(pointsPerCoin, 1, max) || !isInt(perOrderMin, 1, max) || !isInt(perOrderMax, 1, max)
    || !isInt(perAccountDaily, 1, max) || !isInt(serverDaily, 1, max) || !isInt(rateVersion, 1, max)) return null;
  return { pointsPerCoin, perOrderMin, perOrderMax, perAccountDaily, serverDaily, rateVersion };
}

/**
 * Strictly parses orders.json (orderId -> entry). Any malformed root or entry throws so a damaged
 * index is never silently treated as empty or overwritten.
 */
export function parseIndex(raw: unknown): Map<string, IndexEntry> {
  if (!isPlainObject(raw)) {
    throw new Error("orders index root must be a JSON object");
  }
  const out = new Map<string, IndexEntry>();
  for (const [id, v] of Object.entries(raw)) {
    if (!ORDER_ID.test(id)) {
      throw new Error(`orders index contains invalid orderId key: ${id}`);
    }
    if (!isPlainObject(v)) {
      throw new Error(`orders index entry for ${id} must be an object`);
    }
    const hash = v.hash;
    const at = v.at;
    const outcome = v.outcome;
    const settledAt = v.settledAt;
    const epoch = v.epoch;
    const seq = v.seq;
    const txId = v.txId;
    const reason = v.reason;
    const conflict = v.conflict;
    if (typeof hash !== "string" || (hash !== "" && !SHA256_HEX.test(hash))) {
      throw new Error(`orders index entry for ${id} has invalid hash`);
    }
    if (!isInt(at, 0, Number.MAX_SAFE_INTEGER)) {
      throw new Error(`orders index entry for ${id} has invalid timestamp`);
    }
    if (outcome !== undefined && outcome !== "deposited" && outcome !== "failed") {
      throw new Error(`orders index entry for ${id} has invalid outcome`);
    }
    if (settledAt !== undefined && !isInt(settledAt, 0, Number.MAX_SAFE_INTEGER)) {
      throw new Error(`orders index entry for ${id} has invalid settledAt`);
    }
    if (epoch !== undefined && !isNonEmptyStr(epoch)) {
      throw new Error(`orders index entry for ${id} has invalid epoch`);
    }
    if (seq !== undefined && !isInt(seq, 0, Number.MAX_SAFE_INTEGER)) {
      throw new Error(`orders index entry for ${id} has invalid seq`);
    }
    if (txId !== undefined && !isNonEmptyStr(txId)) {
      throw new Error(`orders index entry for ${id} has invalid txId`);
    }
    if (reason !== undefined && !isNonEmptyStr(reason)) {
      throw new Error(`orders index entry for ${id} has invalid reason`);
    }
    if (conflict !== undefined && !isNonEmptyStr(conflict)) {
      throw new Error(`orders index entry for ${id} has invalid conflict`);
    }
    const entry: IndexEntry = { hash, at };
    if (outcome !== undefined) entry.outcome = outcome;
    if (settledAt !== undefined) entry.settledAt = settledAt;
    if (epoch !== undefined) entry.epoch = epoch;
    if (seq !== undefined) entry.seq = seq;
    if (txId !== undefined) entry.txId = txId;
    if (reason !== undefined) entry.reason = reason;
    if (conflict !== undefined) entry.conflict = conflict;
    out.set(id, entry);
  }
  return out;
}

/** Body of POST /orders -> the typed request, with every field coerced to its expected type. */
export function parseOrderRequest(raw: unknown): OrderRequest | null {
  if (!isPlainObject(raw)) return null;
  const orderId = field(raw, "orderId");
  if (typeof orderId !== "string") return null;
  const str = (k: string): string => { const v = field(raw, k); return typeof v === "string" ? v : ""; };
  const num = (k: string): number => { const v = field(raw, k); return typeof v === "number" ? v : NaN; };
  const req: OrderRequest = {
    orderId, steamId64: str("steamId64"), username: str("username"), currency: str("currency"),
    points: num("points"), amount: num("amount"), rateSnapshot: num("rateSnapshot"), rateVersion: num("rateVersion"),
  };
  const reason = str("reason");
  // the cut may land inside a surrogate pair; the reason is only logged, so a broken half is replaced
  if (reason !== "") req.reason = reason.slice(0, REASON_MAX).replace(LONE_SURROGATE, "\uFFFD");
  // present but not a string (null, a number) becomes "" so it is refused, never read as absent:
  // an absent source books the order on the Discord account
  const source = field(raw, "source");
  if (source !== undefined) req.source = typeof source === "string" ? source : "";
  const sourceName = field(raw, "sourceName");
  if (sourceName !== undefined) req.sourceName = typeof sourceName === "string" ? sourceName : "";
  return req;
}

export function payloadHash(o: OrderRequest): string {
  const parts: (string | number)[] = [o.orderId, o.steamId64, o.username, o.currency, o.points, o.amount, o.rateSnapshot, o.rateVersion];
  // an order without the source fields hashes exactly as before they existed (resends stay equal)
  if (o.source !== undefined || o.sourceName !== undefined) parts.push(o.source ?? "", o.sourceName ?? "");
  return crypto.createHash("sha256").update(parts.join("\n")).digest("hex");
}

/**
 * The request's own shape that the idempotency hash cannot see: the source fields (normalised
 * before hashing) and the login name (hashed as UTF-8, where a lone surrogate and U+FFFD look
 * alike). Checked before the index so a malformed resend never matches the order it resembles.
 */
function requestShapeError(req: OrderRequest): Reply | null {
  const orderId = req.orderId;
  if (req.source !== undefined && !SOURCE_ID.test(req.source)) return { status: 400, body: { error: "invalid_source", orderId } };
  const name = req.sourceName;
  if (name !== undefined && (name === "" || name.length > SOURCE_NAME_MAX || SOURCE_NAME_BAD.test(name) || name.trim() !== name || !wellFormed(name))) {
    return { status: 400, body: { error: "invalid_source", orderId } };
  }
  // two external systems numbering their orders independently must not collide on one inbox file
  const source = req.source ?? SOURCE_DEFAULT;
  if (source !== SOURCE_DEFAULT && !orderId.startsWith(`${source}-`)) {
    return { status: 400, body: { error: "invalid_orderId", orderId, expectedPrefix: `${source}-` } };
  }
  if (req.username === "" || req.username.length > 64 || /[\u0000-\u001f]/.test(req.username) || !wellFormed(req.username)) {
    return { status: 400, body: { error: "invalid_username" } };
  }
  return null;
}

/**
 * The content checks of an inbox file named `orderId` (parsed JSON): a valid OrderRequest and a
 * matching payloadHash when one is recorded. null where the companion refuses the file.
 */
export function verifyInboxContent(orderId: string, raw: unknown): VerifiedInboxContent | null {
  if (!isValidOrderId(orderId) || !isPlainObject(raw)) return null;
  const parsed = parseOrderRequest(raw);
  if (parsed === null || parsed.orderId !== orderId || requestShapeError(parsed) !== null) return null;
  if (!STEAM_ID.test(parsed.steamId64)) return null;
  if (!isInt(parsed.points, 1, Number.MAX_SAFE_INTEGER) || !isInt(parsed.amount, 1, Number.MAX_SAFE_INTEGER)) return null;
  if (!isInt(parsed.rateSnapshot, 1, Number.MAX_SAFE_INTEGER) || !isInt(parsed.rateVersion, 1, Number.MAX_SAFE_INTEGER)) return null;
  const computedHash = payloadHash(parsed);
  let hasRecordedHash = false;
  if (raw.payloadHash !== undefined) {
    if (typeof raw.payloadHash !== "string" || !SHA256_HEX.test(raw.payloadHash)) return null;
    if (raw.payloadHash !== computedHash) return null;
    hasRecordedHash = true;
  }
  return { req: parsed, hash: computedHash, hasRecordedHash };
}

function isValidTombstoneShape(tomb: BinTombstone): boolean {
  if (tomb.status !== "deposited" && tomb.status !== "failed") return false;
  if (!isNonEmptyStr(tomb.epoch)) return false;
  if (!isInt(tomb.seq, 0, Number.MAX_SAFE_INTEGER)) return false;
  if (!isInt(tomb.ts, 0, Number.MAX_SAFE_INTEGER)) return false;
  if (tomb.status === "deposited") {
    if (tomb.seq < 1) return false;
    if (!isNonEmptyStr(tomb.txId) || !isNonEmptyStr(tomb.username) || !isNonEmptyStr(tomb.currency)) return false;
    if (!isInt(tomb.amount, 1, Number.MAX_SAFE_INTEGER)) return false;
    if (tomb.account !== undefined && !isNonEmptyStr(tomb.account)) return false;
    if (tomb.source !== undefined && !isNonEmptyStr(tomb.source)) return false;
    return true;
  }
  return isNonEmptyStr(tomb.reason);
}

/**
 * Verifies that a tombstone's (epoch, seq) is consistent with and bounded by the settled
 * global_mod_data.bin snapshot (same epoch, history, archive, or safely pruned legacy history).
 */
function isTombstoneInBounds(snap: BinSnapshot, tomb: BinTombstone): boolean {
  if (!isValidTombstoneShape(tomb)) return false;
  if (tomb.seq > snap.watermark.seq) return false;
  if (snap.historyConflicts.has(tomb.epoch)) return false;

  if (tomb.epoch === snap.watermark.epoch) {
    return true;
  }

  // Prior epoch: cannot exceed this epoch's loadedSeq (the save state loaded at startup).
  if (snap.loadedSeq !== null && tomb.seq > snap.loadedSeq) return false;

  // 1) Bounded recent history (last 20 starts).
  const histMatch = snap.history.find((h) => h.epoch === tomb.epoch);
  if (histMatch !== undefined) {
    return tomb.seq <= histMatch.loadedSeq;
  }

  // 2) Pruned epoch archive (md.meta.archive, up to 1000 starts).
  const archivedSeq = snap.archive.get(tomb.epoch);
  if (archivedSeq !== undefined) {
    return tomb.seq <= archivedSeq;
  }

  // 3) Neither in history nor archive: only valid if history/archive actually overflowed and pruned
  //    older epochs (legacy server without archive and >=20 history entries, or archive >=1000).
  const prunedBeyondTables = snap.history.length >= SERVER_HISTORY_LIMIT
    && (!snap.hasArchive || snap.archive.size >= SERVER_ARCHIVE_LIMIT);
  if (!prunedBeyondTables) return false;

  // A pruned older epoch cannot carry a seq above the minimum loadedSeq remembered in newer tables.
  let minSeqBound = snap.loadedSeq ?? snap.watermark.seq;
  for (const h of snap.history) {
    if (h.loadedSeq < minSeqBound) minSeqBound = h.loadedSeq;
  }
  for (const seq of snap.archive.values()) {
    if (seq < minSeqBound) minSeqBound = seq;
  }
  if (tomb.seq > minSeqBound) return false;

  // If epochs are numeric timestamps (as ECServer.lua writes), a pruned epoch must predate the
  // oldest remembered epoch in the relevant table.
  if (DIGITS_ONLY.test(tomb.epoch)) {
    const referenceEpochs = snap.archive.size > 0
      ? [...snap.archive.keys()]
      : snap.history.map((h) => h.epoch);
    if (referenceEpochs.length > 0 && referenceEpochs.every((e) => DIGITS_ONLY.test(e))) {
      let minEpoch = BigInt(referenceEpochs[0]!);
      for (const e of referenceEpochs) {
        const v = BigInt(e);
        if (v < minEpoch) minEpoch = v;
      }
      if (BigInt(tomb.epoch) >= minEpoch) return false;
    }
  }
  return true;
}

function compareEpochs(a: string, b: string, snap: BinSnapshot | null): -1 | 0 | 1 | null {
  if (a === b) return 0;
  if (DIGITS_ONLY.test(a) && DIGITS_ONLY.test(b)) {
    const ba = BigInt(a);
    const bb = BigInt(b);
    return ba < bb ? -1 : ba > bb ? 1 : 0;
  }
  if (snap === null) return null;
  const rank = (epoch: string): number | null => {
    if (epoch === snap.watermark.epoch) return 2;
    if (snap.history.some((h) => h.epoch === epoch)) return 1;
    if (snap.archive.has(epoch)) return 0;
    return null;
  };
  const ra = rank(a);
  const rb = rank(b);
  if (ra !== null && rb !== null) {
    if (ra !== rb) return ra < rb ? -1 : 1;
    if (ra === 1) {
      const ia = snap.history.findIndex((h) => h.epoch === a);
      const ib = snap.history.findIndex((h) => h.epoch === b);
      if (ia !== ib) return ia < ib ? -1 : 1;
    }
  }
  return null;
}

function eventStatus(ev: unknown): "deposited" | "failed" | null {
  const t = field(ev, "type");
  if (t === "exchange.deposited") return "deposited";
  if (t === "exchange.failed") return "failed";
  return null;
}

function eventRolledBack(ev: OrderOutcomeEvent): boolean {
  return field(ev, "rolledBack") === true;
}

function sameOutcomeEvent(a: OrderOutcomeEvent, b: OrderOutcomeEvent): boolean {
  const sa = eventStatus(a);
  if (sa === null || sa !== eventStatus(b)) return false;
  if (field(a, "epoch") !== field(b, "epoch") || field(a, "seq") !== field(b, "seq")) return false;
  if (sa === "deposited") {
    return field(a, "txId") === field(b, "txId");
  }
  return field(a, "reason") === field(b, "reason");
}

function stripEventInternal(ev: LedgerEvent): Record<string, unknown> {
  const { _idx: _skip, ...rest } = ev;
  return rest;
}

/**
 * Checks whether an outcome event matches a verified bin tombstone on status, epoch, seq, and
 * transaction/reason identity so stale event details from another attempt are never attached.
 */
function eventMatchesTombstone(ev: OrderOutcomeEvent, tomb: BinTombstone): boolean {
  if (eventRolledBack(ev)) return false;
  if (eventStatus(ev) !== tomb.status) return false;
  if (field(ev, "epoch") !== tomb.epoch || field(ev, "seq") !== tomb.seq) return false;
  if (tomb.status === "deposited") {
    if (field(ev, "txId") !== tomb.txId) return false;
    const username = field(ev, "username");
    const currency = field(ev, "currency");
    const amount = field(ev, "amount");
    const account = field(ev, "account");
    const source = field(ev, "source");
    if (username !== undefined && username !== tomb.username) return false;
    if (currency !== undefined && currency !== tomb.currency) return false;
    if (amount !== undefined && amount !== tomb.amount) return false;
    if (tomb.account !== undefined && account !== undefined && account !== tomb.account) return false;
    if (tomb.source !== undefined && source !== undefined && source !== tomb.source) return false;
    return true;
  }
  if (field(ev, "reason") !== tomb.reason) return false;
  return true;
}

function tombstoneMatchesIndex(tomb: BinTombstone, idx: IndexEntry): boolean {
  if (idx.outcome === undefined || tomb.status !== idx.outcome) return false;
  if (idx.epoch !== undefined && tomb.epoch !== idx.epoch) return false;
  if (idx.seq !== undefined && tomb.seq !== idx.seq) return false;
  if (idx.outcome === "deposited" && idx.txId !== undefined && tomb.txId !== idx.txId) return false;
  if (idx.outcome === "failed" && idx.reason !== undefined && tomb.reason !== idx.reason) return false;
  return true;
}

function tombstoneEvent(orderId: string, tomb: BinTombstone): Record<string, unknown> {
  const ev: Record<string, unknown> = {
    type: tomb.status === "deposited" ? "exchange.deposited" : "exchange.failed",
    orderId,
    epoch: tomb.epoch,
    seq: tomb.seq,
    ts: tomb.ts,
  };
  if (tomb.txId !== undefined) ev.txId = tomb.txId;
  if (tomb.reason !== undefined) ev.reason = tomb.reason;
  if (tomb.username !== undefined) ev.username = tomb.username;
  if (tomb.account !== undefined) ev.account = tomb.account;
  if (tomb.currency !== undefined) ev.currency = tomb.currency;
  if (tomb.amount !== undefined) ev.amount = tomb.amount;
  if (tomb.source !== undefined) ev.source = tomb.source;
  return ev;
}

export class Orders {
  readonly inboxDir: string;
  readonly indexPath: string;
  readonly store: EventSource;
  readonly accounts: Pick<AccountSource, "forSteam">;
  readonly economyDir?: string;
  readonly storageGuard?: () => void;
  readonly log: Logger;
  readonly now: () => number;
  private index = new Map<string, IndexEntry>();
  private indexDirty = false;
  private indexError: string | null = null;
  private binSnap: BinSnapshot | null = null;
  private loggedWarnings = new Set<string>();

  constructor({ inboxDir, stateDir, store, accounts, economyDir, storageGuard, log = console, now = Date.now }: OrdersOptions) {
    this.inboxDir = inboxDir;
    this.indexPath = path.join(stateDir, "orders.json");
    this.store = store;
    this.accounts = accounts;
    this.economyDir = economyDir;
    this.storageGuard = storageGuard;
    this.log = log;
    this.now = now;
  }

  private logErrorOnce(key: string, msg: string): void {
    if (this.loggedWarnings.has(key)) return;
    this.loggedWarnings.add(key);
    this.log.error(msg);
  }

  private logWarnOnce(key: string, msg: string): void {
    if (this.loggedWarnings.has(key)) return;
    this.loggedWarnings.add(key);
    this.log.warn(msg);
  }

  /** Supplies the latest settled global_mod_data.bin snapshot (tombstones + history + watermark). */
  setBinSnapshot(snap: BinSnapshot | null): void {
    if (snap === null) {
      this.binSnap = null;
      return;
    }
    const storeRealm = this.store.realmId ?? null;
    if (storeRealm !== null && snap.watermark.realmId !== storeRealm) {
      this.log.warn(`orders ignoring bin snapshot from foreign realm ${snap.watermark.realmId} (expected ${storeRealm})`);
      return;
    }
    this.binSnap = snap;
  }

  // ---------- persisted index ----------

  private scanInboxJsonNames(): string[] {
    if (this.economyDir !== undefined) assertSafeChildPath(this.economyDir, this.inboxDir, "inbox directory");
    let names: string[];
    try {
      names = fs.readdirSync(this.inboxDir);
    } catch (err) {
      if (errorCode(err) === "ENOENT") return [];
      throw err;
    }
    return names.filter((n) => n.endsWith(".json")).sort();
  }

  /**
   * Loads orders.json strictly. Missing file (ENOENT) starts empty; any corruption, read error,
   * unsettled historical reserved-name order, or reserved-name file in inbox keeps the index
   * locked in fail-closed error state and throws so startup aborts without overwriting orders.json.
   */
  loadIndex(): void {
    this.storageGuard?.();
    let loaded = new Map<string, IndexEntry>();
    let bytes: Buffer | null = null;
    try {
      bytes = fs.readFileSync(this.indexPath);
    } catch (err) {
      if (errorCode(err) !== "ENOENT") {
        const msg = `orders index unreadable (${this.indexPath}): ${errorMessage(err)}`;
        this.indexError = msg;
        this.log.error(msg);
        throw new Error(msg, { cause: err });
      }
    }
    if (bytes !== null) {
      try {
        const parsed: unknown = JSON.parse(UTF8_FATAL.decode(bytes));
        loaded = parseIndex(parsed);
      } catch (err) {
        const msg = `orders index corrupt (${this.indexPath}); refusing to start empty: ${errorMessage(err)}`;
        this.indexError = msg;
        this.log.error(msg);
        throw new Error(msg, { cause: err });
      }
    }

    // Never silently hide legacy reserved-name orders: settled historical records remain readable,
    // while any unsettled/conflicted reserved-name index entry or reserved-name inbox file on disk
    // aborts startup with an actionable error.
    const openReserved: string[] = [];
    for (const [id, entry] of loaded) {
      if (isReservedOrderId(id) && (entry.outcome === undefined || entry.conflict !== undefined)) {
        openReserved.push(id);
      }
    }
    let inboxJsonNames: string[];
    try {
      inboxJsonNames = this.scanInboxJsonNames();
    } catch (err) {
      const msg = `inbox directory unreadable (${this.inboxDir}): ${errorMessage(err)}`;
      this.indexError = msg;
      this.log.error(msg);
      throw new Error(msg, { cause: err });
    }
    const reservedFiles = inboxJsonNames.filter((n) => isReservedOrderId(n.slice(0, -5)));
    if (openReserved.length > 0 || reservedFiles.length > 0) {
      const parts: string[] = [];
      if (openReserved.length > 0) parts.push(`unsettled index id(s)=[${openReserved.sort().join(", ")}]`);
      if (reservedFiles.length > 0) parts.push(`inbox file(s)=[${reservedFiles.join(", ")}]`);
      const msg = `refusing to start with reserved-name legacy order(s): ${parts.join("; ")}`;
      this.index = loaded;
      this.indexDirty = false;
      this.indexError = msg;
      this.log.error(msg);
      throw new Error(msg);
    }

    this.index = loaded;
    this.indexDirty = false;
    this.indexError = null;
    this.reconcileInboxIndex(inboxJsonNames);
  }

  /**
   * Self-heals orders whose inbox file landed before an index crash: reads verified payloadHash
   * from disk and persists them back into orders.json without modifying any inbox file.
   */
  private reconcileInboxIndex(names: string[]): void {
    let recovered = 0;
    for (const name of names) {
      const orderId = name.slice(0, -5);
      if (!isValidOrderId(orderId) || this.index.has(orderId)) continue;
      const identity = this.readInboxIdentity(orderId);
      if (identity === null) continue;
      this.index.set(orderId, { hash: identity.hash, at: identity.at });
      this.indexDirty = true;
      recovered++;
    }
    if (recovered > 0) {
      try {
        this.saveIndex();
        this.log.info(`recovered ${recovered} pending order(s) from inbox into orders index`);
      } catch (err) {
        this.log.warn(`failed to persist recovered inbox index entries (will retry): ${errorMessage(err)}`);
      }
    }
  }

  saveIndex(): void {
    if (this.indexError !== null) {
      throw new Error(`refusing to save orders index while corrupt: ${this.indexError}`);
    }
    if (!this.indexDirty) return;
    this.storageGuard?.();
    if (this.storageGuard !== undefined) {
      assertSafeChildPath(path.dirname(this.indexPath), this.indexPath, "orders.json");
    }

    const cutoff = this.now() - INDEX_KEEP_MS;
    const pruned = new Map<string, IndexEntry>();
    for (const [id, e] of this.index) {
      // Unsettled orders, conflicted holds, or orders still present in inbox NEVER expire.
      const basis = e.settledAt ?? e.at;
      if (e.outcome !== undefined && e.conflict === undefined && basis < cutoff && !this.inboxExists(id)) continue;
      pruned.set(id, e);
    }

    fs.mkdirSync(path.dirname(this.indexPath), { recursive: true });
    const tmp = `${this.indexPath}.${crypto.randomUUID()}.tmp`;
    try {
      fs.writeFileSync(tmp, JSON.stringify(Object.fromEntries(pruned)), { flag: "wx" });
      fs.renameSync(tmp, this.indexPath);
    } finally {
      try { fs.unlinkSync(tmp); } catch { /* already renamed or never written */ }
    }
    this.index = pruned;
    this.indexDirty = false;
  }

  // ---------- projections ----------

  /** The newest non-rolled-back exchange.config the server emitted; null before the first. */
  private latestConfig(): { currencies: unknown[]; sources: boolean } | null {
    if (typeof this.store.latestExchangeConfig === "function") {
      return this.store.latestExchangeConfig();
    }
    const events = this.store.events;
    for (let i = events.length - 1; i >= 0; i--) {
      const ev = events[i];
      if (ev === undefined || ev.type !== "exchange.config" || ev.rolledBack) continue;
      const list = ev.currencies;
      if (!Array.isArray(list)) continue;
      return { currencies: list, sources: ev.sources === true };
    }
    return null;
  }

  currencies(config = this.latestConfig()): ExchangeCurrency[] | null {
    if (config === null) return null;
    const out: ExchangeCurrency[] = [];
    for (const c of config.currencies) {
      const id = field(c, "id");
      if (typeof id !== "string") continue;
      const cur: ExchangeCurrency = { id, enabled: field(c, "enabled") !== false, exchange: parseExchange(field(c, "exchange")) };
      const nameOverride = field(c, "nameOverride");
      const marketUnit = field(c, "marketUnit");
      const balanceMax = field(c, "balanceMax");
      if (typeof nameOverride === "string") cur.nameOverride = nameOverride;
      if (typeof marketUnit === "boolean") cur.marketUnit = marketUnit;
      if (typeof balanceMax === "number") cur.balanceMax = balanceMax;
      out.push(cur);
    }
    return out;
  }

  /** Whether the server books an order's own source; an older one books every order as Discord's. */
  sourcesSupported(config = this.latestConfig()): boolean {
    return config?.sources === true;
  }

  /** Latest non-rolled-back outcome event for an order, if any. */
  private outcome(orderId: string): LedgerEvent | null {
    if (typeof this.store.orderOutcome === "function") {
      return this.store.orderOutcome(orderId);
    }
    const events = this.store.events;
    for (let i = events.length - 1; i >= 0; i--) {
      const ev = events[i];
      if (ev === undefined || ev.rolledBack || ev.orderId !== orderId) continue;
      if (ev.type === "exchange.deposited" || ev.type === "exchange.failed") return ev;
    }
    return null;
  }

  private usableBinSnap(): BinSnapshot | null {
    if (this.binSnap === null) return null;
    if (!isNonEmptyStr(this.binSnap.watermark.realmId)) return null;
    const storeRealm = this.store.realmId ?? null;
    if (storeRealm !== null && this.binSnap.watermark.realmId !== storeRealm) return null;
    return this.binSnap;
  }

  private validBinTombstone(orderId: string, snap = this.usableBinSnap()): BinTombstone | null {
    if (snap === null || snap.tombstones === null) return null;
    const tomb = snap.tombstones.get(orderId);
    if (tomb === undefined) return null;
    if (!isTombstoneInBounds(snap, tomb)) return null;
    return tomb;
  }

  private storeEventDurable(ev: OrderOutcomeEvent): boolean {
    const type = field(ev, "type");
    if (typeof type !== "string") return false;
    const asLedger: LedgerEvent = { ...ev, type, rolledBack: eventRolledBack(ev), _idx: -1 };
    return this.store.isDurable(asLedger);
  }

  private isEventRealmMismatch(ev: OrderOutcomeEvent, snap: BinSnapshot | null): boolean {
    const realmId = field(ev, "realmId");
    if (realmId === undefined) return false;
    if (!isNonEmptyStr(realmId)) return true;
    const expectedRealm = snap?.watermark.realmId ?? this.store.realmId ?? null;
    return expectedRealm !== null && realmId !== expectedRealm;
  }

  private eventMatchesIndex(ev: OrderOutcomeEvent, idx: IndexEntry): boolean {
    if (eventRolledBack(ev) || idx.outcome === undefined) return false;
    if (eventStatus(ev) !== idx.outcome) return false;
    if (idx.epoch !== undefined) {
      if (field(ev, "epoch") !== idx.epoch) return false;
      if (idx.seq !== undefined && field(ev, "seq") !== idx.seq) return false;
      if (idx.outcome === "deposited" && idx.txId !== undefined && field(ev, "txId") !== idx.txId) return false;
      if (idx.outcome === "failed" && idx.reason !== undefined && field(ev, "reason") !== idx.reason) return false;
      return true;
    }
    // Legacy orders.json entry (no epoch/seq recorded): require store durability before attaching.
    return this.storeEventDurable(ev);
  }

  private classifyEventAgainstIndex(
    ev: OrderOutcomeEvent,
    idx: IndexEntry,
    snap: BinSnapshot | null,
    inbox: boolean,
  ): "matches" | "older" | "insufficient" | "conflict" {
    if (this.isEventRealmMismatch(ev, snap)) return "insufficient";
    if (this.eventMatchesIndex(ev, idx)) return "matches";
    if (eventRolledBack(ev)) return "older";
    const evStatus = eventStatus(ev);
    const evEpoch = field(ev, "epoch");
    const evSeq = field(ev, "seq");
    if (evStatus === null || !isNonEmptyStr(evEpoch) || !isInt(evSeq, 0, Number.MAX_SAFE_INTEGER)) {
      return "insufficient";
    }

    if (idx.epoch !== undefined && idx.seq !== undefined) {
      const cmp = compareEpochs(evEpoch, idx.epoch, snap);
      if (cmp === 0) {
        if (evSeq < idx.seq) return "older";
        if (evSeq > idx.seq || this.storeEventDurable(ev)) return "conflict";
        return "insufficient";
      }
      if (cmp === -1) {
        if (evSeq <= idx.seq) return "older";
        return this.storeEventDurable(ev) ? "conflict" : "insufficient";
      }
      if (cmp === 1) {
        // A strictly newer epoch emitted a different/duplicate outcome for an already-settled order.
        return "conflict";
      }
      // Epoch order unknown: only treat as conflict if the settled current bin watermark covers it.
      if (snap !== null && evEpoch === snap.watermark.epoch && evSeq <= snap.watermark.seq && !inbox) {
        return "conflict";
      }
      return "insufficient";
    }

    // Legacy orders.json entry without epoch/seq metadata:
    if (evStatus === idx.outcome) return "insufficient";
    if (snap !== null && !inbox && evEpoch === snap.watermark.epoch && evSeq <= snap.watermark.seq && this.storeEventDurable(ev)) {
      return "conflict";
    }
    return "insufficient";
  }

  private isNewerContradictingEventForTombstone(
    ev: OrderOutcomeEvent,
    tomb: BinTombstone,
    snap: BinSnapshot,
  ): boolean {
    if (eventRolledBack(ev) || this.isEventRealmMismatch(ev, snap)) return false;
    if (eventMatchesTombstone(ev, tomb)) return false;
    const evEpoch = field(ev, "epoch");
    const evSeq = field(ev, "seq");
    if (!isNonEmptyStr(evEpoch) || !isInt(evSeq, 0, Number.MAX_SAFE_INTEGER)) return false;
    const cmp = compareEpochs(evEpoch, tomb.epoch, snap);
    if (cmp === 1) return true;
    if (cmp === 0 && evSeq > tomb.seq) return true;
    return false;
  }

  private inboxPath(orderId: string): string {
    return path.join(this.inboxDir, `${orderId}.json`);
  }

  private inboxExists(orderId: string): boolean {
    if (!isOrderIdSyntax(orderId)) return false;
    if (isReservedOrderId(orderId)) {
      // Never probe reserved Windows device names with lstatSync; inspect directory entries instead.
      try {
        const expected = `${orderId}.json`;
        const names = this.scanInboxJsonNames();
        if (process.platform === "win32") {
          const lower = expected.toLowerCase();
          return names.some((n) => n.toLowerCase() === lower);
        }
        return names.includes(expected);
      } catch {
        return true;
      }
    }
    try {
      fs.lstatSync(this.inboxPath(orderId));
      return true;
    } catch (err) {
      const code = errorCode(err);
      if (code === "ENOENT" || code === "ENOTDIR") return false;
      return true;
    }
  }

  /**
   * Parses and validates an inbox JSON file on disk (regular file, UTF-8, valid OrderRequest fields,
   * and matching payloadHash if recorded inside the file).
   */
  private readVerifiedInboxFile(orderId: string): VerifiedInboxFile | null {
    if (!isValidOrderId(orderId)) return null;
    const target = this.inboxPath(orderId);
    try {
      if (this.economyDir !== undefined) assertSafeChildPath(this.economyDir, target, "inbox order");
      const st = fs.lstatSync(target);
      if (!st.isFile()) return null;
      const raw: unknown = JSON.parse(UTF8_FATAL.decode(fs.readFileSync(target)));
      const content = verifyInboxContent(orderId, raw);
      if (content === null || !isPlainObject(raw)) return null;
      const at = isInt(raw.createdAt, 0, Number.MAX_SAFE_INTEGER) ? raw.createdAt : this.now();
      return { ...content, at };
    } catch {
      return null;
    }
  }

  /**
   * Reads a verified {hash, at} from an existing inbox file when the index missed it (e.g. crash
   * between inbox creation and saveIndex). Requires a self-consistent recorded payloadHash.
   */
  private readInboxIdentity(orderId: string): { hash: string; at: number } | null {
    const verified = this.readVerifiedInboxFile(orderId);
    if (verified === null || !verified.hasRecordedHash) return null;
    return { hash: verified.hash, at: verified.at };
  }

  private resolveOrder(orderId: string, inbox: boolean, verified?: VerifiedInboxFile | null): OrderView {
    const idx = this.index.get(orderId);
    const snap = this.usableBinSnap();
    const tomb = this.validBinTombstone(orderId, snap);
    const rawEv = this.outcome(orderId);
    const ev = rawEv !== null && !this.isEventRealmMismatch(rawEv, snap) ? rawEv : null;
    const view: OrderView = { orderId, status: "unknown", durable: false, inbox };
    if (idx !== undefined) view.submittedAt = idx.at;

    // A recovered index hash proves which request was submitted, not whom the game credited.
    let conflict = idx?.conflict;
    if (conflict === undefined && inbox && (tomb !== null || idx?.outcome !== undefined)) {
      const file = verified === undefined ? this.readVerifiedInboxFile(orderId) : verified;
      if (file !== null && file.hasRecordedHash) {
        const req = file.req;
        if (idx?.hash && idx.hash !== file.hash) conflict = "conflicting_inbox_hash";
        else if (tomb?.status === "deposited" &&
          (req.username !== tomb.username || req.currency !== tomb.currency || req.amount !== tomb.amount ||
            (tomb.source !== undefined && (req.source ?? SOURCE_DEFAULT) !== tomb.source))) {
          conflict = "conflicting_inbox_deposit";
        }
      }
    }
    if (conflict !== undefined) {
      view.status = idx?.outcome ?? "pending";
      view.held = true;
      view.conflict = conflict;
      this.logErrorOnce(`conflict:${orderId}:${conflict}`, `order ${orderId} held due to conflicting evidence: ${conflict}`);
      return view;
    }

    // Persisted terminal outcomes take precedence over older or insufficient evidence.
    if (idx?.outcome !== undefined) {

      if (tomb !== null) {
        if (!tombstoneMatchesIndex(tomb, idx)) {
          const conflict = `conflicting_tombstone: indexed=${idx.outcome}(${idx.epoch ?? "?"}:${idx.seq ?? "?"}) bin=${tomb.status}(${tomb.epoch}:${tomb.seq})`;
          view.status = idx.outcome;
          view.durable = false;
          view.held = true;
          view.conflict = conflict;
          this.logErrorOnce(`conflict:${orderId}:${conflict}`, `order ${orderId} held due to conflicting tombstone: ${conflict}`);
          return view;
        }
        if (ev !== null && snap !== null && this.isNewerContradictingEventForTombstone(ev, tomb, snap)) {
          const conflict = `conflicting_event: settled=${tomb.status}(${tomb.epoch}:${tomb.seq}) event=${ev.type}(${ev.epoch ?? "?"}:${ev.seq ?? "?"})`;
          view.status = idx.outcome;
          view.durable = false;
          view.held = true;
          view.conflict = conflict;
          this.logErrorOnce(`conflict:${orderId}:${conflict}`, `order ${orderId} held due to conflicting newer event: ${conflict}`);
          return view;
        }
        view.status = tomb.status;
        view.durable = true;
        view.event = ev !== null && eventMatchesTombstone(ev, tomb) ? stripEventInternal(ev) : tombstoneEvent(orderId, tomb);
        return view;
      }

      if (ev !== null) {
        const cls = this.classifyEventAgainstIndex(ev, idx, snap, inbox);
        if (cls === "conflict") {
          const conflict = `conflicting_event: indexed=${idx.outcome}(${idx.epoch ?? "?"}:${idx.seq ?? "?"}) event=${ev.type}(${ev.epoch ?? "?"}:${ev.seq ?? "?"})`;
          view.status = idx.outcome;
          view.durable = false;
          view.held = true;
          view.conflict = conflict;
          this.logErrorOnce(`conflict:${orderId}:${conflict}`, `order ${orderId} held due to conflicting newer event: ${conflict}`);
          return view;
        }
        view.status = idx.outcome;
        view.durable = true;
        if (cls === "matches") {
          view.event = stripEventInternal(ev);
        }
        return view;
      }

      view.status = idx.outcome;
      view.durable = true;
      return view;
    }

    // 2) No persisted terminal outcome yet: a verified, in-bounds tombstone in a settled same-realm
    //    .bin directly proves durability (including cold recovery without event history).
    if (tomb !== null) {
      if (ev !== null && snap !== null && this.isNewerContradictingEventForTombstone(ev, tomb, snap)) {
        const conflict = `conflicting_event: bin=${tomb.status}(${tomb.epoch}:${tomb.seq}) event=${ev.type}(${ev.epoch ?? "?"}:${ev.seq ?? "?"})`;
        view.status = tomb.status;
        view.durable = false;
        view.held = true;
        view.conflict = conflict;
        this.logErrorOnce(`conflict:${orderId}:${conflict}`, `order ${orderId} held due to conflicting newer event: ${conflict}`);
        return view;
      }
      view.status = tomb.status;
      view.durable = true;
      view.event = ev !== null && eventMatchesTombstone(ev, tomb) ? stripEventInternal(ev) : tombstoneEvent(orderId, tomb);
      return view;
    }

    // 3) Event projection without a verified tombstone: while an inbox file still exists, NEVER
    //    trust the event stream or a later epoch's loadedSeq alone.
    if (ev !== null) {
      const evStatus = eventStatus(ev);
      if (evStatus !== null) {
        view.status = evStatus;
        view.durable = inbox ? false : this.storeEventDurable(ev);
        view.event = stripEventInternal(ev);
        return view;
      }
    }

    if (inbox || idx !== undefined) {
      view.status = "pending";
    }
    return view;
  }

  /**
   * Authoritative durability check shared by GET /ledger and GET /orders/<id> for
   * exchange.deposited / exchange.failed events.
   */
  isOrderEventDurable(ev: OrderOutcomeEvent): boolean {
    const evStatus = eventStatus(ev);
    if (evStatus === null) return this.storeEventDurable(ev);
    if (this.indexError !== null) return false;
    if (eventRolledBack(ev)) return false;
    const orderId = field(ev, "orderId");
    const evEpoch = field(ev, "epoch");
    const evSeq = field(ev, "seq");
    if (!isNonEmptyStr(orderId) || !isOrderIdSyntax(orderId)) return false;
    if (!isNonEmptyStr(evEpoch) || !isInt(evSeq, 0, Number.MAX_SAFE_INTEGER)) return false;

    const snap = this.usableBinSnap();
    if (this.isEventRealmMismatch(ev, snap)) return false;

    const inbox = this.inboxExists(orderId);
    const view = this.resolveOrder(orderId, inbox);
    if (view.held === true) return false;

    const tomb = this.validBinTombstone(orderId, snap);
    const idx = this.index.get(orderId);

    if (tomb !== null) {
      return eventMatchesTombstone(ev, tomb);
    }

    if (idx?.outcome !== undefined) {
      return this.eventMatchesIndex(ev, idx);
    }

    if (inbox) {
      // Inbox file still exists without a verified tombstone or persisted terminal index.
      return false;
    }

    if (!this.storeEventDurable(ev)) return false;
    const latest = this.outcome(orderId);
    if (latest !== null && !this.isEventRealmMismatch(latest, snap) && this.storeEventDurable(latest)) {
      return sameOutcomeEvent(ev, latest);
    }
    return true;
  }

  status(orderId: string): OrderView {
    if (!isOrderIdSyntax(orderId)) {
      return { orderId, status: "unknown", durable: false, inbox: false };
    }
    return this.resolveOrder(orderId, this.inboxExists(orderId));
  }

  // ---------- create ----------

  private writeInboxExclusive(orderId: string, content: string): void {
    this.storageGuard?.();
    const target = this.inboxPath(orderId);
    if (this.economyDir !== undefined) {
      assertSafeChildPath(this.economyDir, this.inboxDir, "inbox directory");
      assertSafeChildPath(this.economyDir, target, "inbox order");
    }
    fs.mkdirSync(this.inboxDir, { recursive: true });
    const tmp = path.join(this.inboxDir, `.${orderId}.${crypto.randomUUID()}.tmp`);
    if (this.economyDir !== undefined) assertSafeChildPath(this.economyDir, tmp, "inbox temp file");
    const fd = fs.openSync(tmp, "wx");
    try {
      try { fs.writeFileSync(fd, content); } finally { fs.closeSync(fd); }
      // Unlike rename, linking cannot overwrite a competing order between a check and publication.
      fs.linkSync(tmp, target);
    } finally {
      try { fs.unlinkSync(tmp); } catch (err) {
        this.log.warn(`order ${orderId} temp cleanup failed: ${errorMessage(err)}`);
      }
    }
  }

  create(raw: unknown): Reply {
    if (this.indexError !== null) {
      return { status: 503, body: { error: "index_unavailable" } };
    }
    const req = parseOrderRequest(raw);
    if (req === null) return { status: 400, body: { error: "invalid_body" } };
    const orderId = req.orderId;
    if (!isOrderIdSyntax(orderId)) return { status: 400, body: { error: "invalid_orderId" } };
    if (isReservedOrderId(orderId)) {
      // Never accept new reserved-name orders and never touch disk for them; if an already-settled
      // historical record exists in the index/history, answer consistently instead of hiding it.
      const existing = this.index.get(orderId);
      const existingView = this.status(orderId);
      if (existing === undefined && existingView.status === "unknown") {
        return { status: 400, body: { error: "invalid_orderId" } };
      }
      if (requestShapeError(req) !== null) {
        return { status: 409, body: { error: "order_conflict", orderId } };
      }
      const hash = payloadHash(req);
      if (existing !== undefined && existing.hash !== "" && existing.hash === hash) {
        return { status: existingView.status === "pending" ? 202 : 200, body: { ...existingView, duplicate: true } };
      }
      return { status: 409, body: { error: "order_conflict", orderId } };
    }
    const shapeError = requestShapeError(req);
    if (shapeError !== null) {
      // a known order resent in another shape is the conflict, never a plain refusal: a caller
      // could read a 400 as "never accepted" and refund an order that is already in the inbox.
      if (this.status(orderId).status !== "unknown") return { status: 409, body: { error: "order_conflict", orderId } };
      return shapeError;
    }
    const source = req.source ?? SOURCE_DEFAULT;
    const name = req.sourceName;
    const hash = payloadHash(req);

    // a resend: same payload -> the same answer; another payload under the same id -> conflict
    let known = this.index.get(orderId);
    if (known === undefined && this.inboxExists(orderId)) {
      // Self-heal an order whose inbox file landed before an index save crash: if the file carries
      // a verified payloadHash, compare against it instead of rewriting or wrongly rejecting.
      const recovered = this.readInboxIdentity(orderId);
      if (recovered !== null) {
        known = { hash: recovered.hash, at: recovered.at };
        this.index.set(orderId, known);
        this.indexDirty = true;
      }
    }
    if (known !== undefined) {
      if (known.hash !== hash) return { status: 409, body: { error: "order_conflict", orderId } };
      if (this.indexDirty) {
        try {
          this.saveIndex();
        } catch (err) {
          this.log.error(`orders index save retry failed for ${orderId}: ${errorMessage(err)}`);
          return { status: 503, body: { error: "index_unavailable", orderId } };
        }
      }
      const view = this.status(orderId);
      return { status: view.status === "pending" ? 202 : 200, body: { ...view, duplicate: true } };
    }
    // the index lost this order while an unverified inbox file, an outcome event, or a settled .bin
    // tombstone still exists: its payload cannot be compared, so it is never written over and never
    // answered as new
    if (this.status(orderId).status !== "unknown") return { status: 409, body: { error: "order_conflict", orderId } };

    if (!STEAM_ID.test(req.steamId64)) return { status: 400, body: { error: "invalid_steamId64" } };
    if (!isInt(req.points, 1, Number.MAX_SAFE_INTEGER) || !isInt(req.amount, 1, Number.MAX_SAFE_INTEGER)) return { status: 400, body: { error: "invalid_amount" } };
    if (!isInt(req.rateSnapshot, 1, Number.MAX_SAFE_INTEGER) || !isInt(req.rateVersion, 1, Number.MAX_SAFE_INTEGER)) return { status: 400, body: { error: "invalid_rate" } };

    const bound = this.accounts.forSteam(req.steamId64).some((a) => a.username === req.username);
    if (!bound) return { status: 403, body: { error: "account_not_bound", orderId } };

    // one scan of the event projection answers both: the rates and whether sources are understood
    const config = this.latestConfig();
    const currencies = this.currencies(config);
    if (currencies === null) return { status: 503, body: { error: "config_unavailable" } };
    // a server older than sources would book a named source on Discord's account, and would drop a
    // display name without a word
    if ((source !== SOURCE_DEFAULT || name !== undefined) && !this.sourcesSupported(config)) {
      return { status: 409, body: { error: "source_unsupported", orderId } };
    }
    const cur = currencies.find((c) => c.id === req.currency);
    if (cur === undefined || cur.exchange === null) return { status: 400, body: { error: "unknown_currency", orderId } };
    if (!cur.enabled) return { status: 409, body: { error: "currency_disabled", orderId } };
    const ex = cur.exchange;
    if (req.rateVersion !== ex.rateVersion || req.rateSnapshot !== ex.pointsPerCoin) {
      return { status: 409, body: { error: "rate_changed", orderId, currencies } };
    }
    if (req.amount !== Math.floor(req.points / ex.pointsPerCoin)) return { status: 400, body: { error: "amount_mismatch", orderId } };
    if (req.amount < ex.perOrderMin || req.amount > ex.perOrderMax) {
      return { status: 400, body: { error: "order_range", orderId, min: ex.perOrderMin, max: ex.perOrderMax } };
    }

    // Write inbox atomically without overwriting any existing target.
    const record = { ...req, payloadHash: hash, createdAt: this.now() };
    try {
      this.writeInboxExclusive(orderId, JSON.stringify(record) + "\n");
    } catch (err) {
      if (errorCode(err) === "EEXIST") {
        return { status: 409, body: { error: "order_conflict", orderId } };
      }
      this.log.error(`inbox write failed for ${orderId}: ${errorMessage(err)}`);
      return { status: 503, body: { error: "inbox_unavailable", orderId } };
    }
    this.index.set(orderId, { hash, at: record.createdAt });
    this.indexDirty = true;
    try {
      this.saveIndex();
    } catch (err) {
      // The inbox file is already live and Lua may read it immediately: NEVER unlink it and NEVER
      // return 4xx. Keep indexDirty=true so sweep() or a resend persists it once storage recovers.
      this.log.error(`orders index save failed after inbox write for ${orderId}: ${errorMessage(err)}`);
      return { status: 503, body: { error: "index_unavailable", orderId } };
    }
    this.log.info(`order ${orderId} [${source}]: ${req.username} +${req.amount} ${req.currency} (${req.points} points @${req.rateSnapshot}) queued`);
    return { status: 202, body: { orderId, status: "pending", durable: false, inbox: true } };
  }

  // ---------- sweep ----------

  listInbox(): string[] {
    return this.scanInboxJsonNames()
      .map((n) => n.slice(0, -5))
      .filter((id) => ORDER_ID.test(id));
  }

  /**
   * Atomically persists durable terminal outcomes (and any detected conflict holds) into
   * orders.json BEFORE unlinking verified inbox files. Lingering or newly settled inbox files are
   * never deleted unless their content and payloadHash verify against the index / tombstone.
   * Returns how many inbox files were removed.
   */
  sweep(): number {
    this.storageGuard?.();
    if (this.indexError !== null) return 0;
    if (this.indexDirty) {
      // Flush pending index changes before deciding/unlinking anything; failure aborts the sweep.
      this.saveIndex();
    }

    const inboxIds = this.listInbox();
    const inboxSet = new Set(inboxIds);
    const ready: string[] = [];
    const updates = new Map<string, IndexEntry>();
    const settledAt = this.now();

    for (const orderId of inboxIds) {
      this.storageGuard?.();
      if (isReservedOrderId(orderId)) {
        this.logErrorOnce(
          `reserved-inbox:${orderId}`,
          `refusing to sweep reserved-name inbox file ${orderId}.json; manual intervention required`,
        );
        continue;
      }
      const existing = this.index.get(orderId);
      const tomb = this.validBinTombstone(orderId);
      if (existing?.outcome === undefined && tomb === null) continue;
      const verified = this.readVerifiedInboxFile(orderId);
      const view = this.resolveOrder(orderId, true, verified);

      if (view.held === true) {
        if (existing !== undefined && view.conflict !== undefined && existing.conflict !== view.conflict) {
          updates.set(orderId, { ...existing, conflict: view.conflict });
        }
        continue;
      }

      if (!view.durable) continue;
      if (!verified?.hasRecordedHash || (existing?.outcome !== undefined && !existing.hash)) {
        this.logWarnOnce(
          `unverified:${orderId}`,
          `refusing to delete inbox file ${orderId}.json: content/payloadHash could not be verified`,
        );
        continue;
      }
      if (existing?.outcome !== undefined) {
        // Prior sweep committed the terminal outcome but did not finish unlinking.
        ready.push(orderId);
        continue;
      }
      if (tomb === null) continue;
      const nextEntry: IndexEntry = {
        hash: verified.hash,
        at: existing?.at ?? verified.at,
        outcome: tomb.status,
        settledAt,
        epoch: tomb.epoch,
        seq: tomb.seq,
      };
      if (tomb.txId !== undefined) nextEntry.txId = tomb.txId;
      if (tomb.reason !== undefined) nextEntry.reason = tomb.reason;
      updates.set(orderId, nextEntry);
      ready.push(orderId);
    }

    // Also persist conflict holds discovered on already-settled orders whose inbox file is gone.
    for (const [orderId, existing] of this.index) {
      if (existing.outcome === undefined || existing.conflict !== undefined || inboxSet.has(orderId)) continue;
      const view = this.resolveOrder(orderId, false);
      if (view.held === true && view.conflict !== undefined) {
        updates.set(orderId, { ...existing, conflict: view.conflict });
      }
    }

    if (updates.size > 0) {
      this.storageGuard?.();
      const backup = new Map<string, IndexEntry | undefined>();
      for (const [id, entry] of updates) {
        backup.set(id, this.index.get(id));
        this.index.set(id, entry);
      }
      const prevDirty = this.indexDirty;
      this.indexDirty = true;
      try {
        this.saveIndex();
      } catch (err) {
        // Roll back in-memory mutations and delete NOTHING from inbox.
        for (const [id, prev] of backup) {
          if (prev === undefined) this.index.delete(id);
          else this.index.set(id, prev);
        }
        this.indexDirty = prevDirty;
        // Never swallow storageGuard failures (e.g., .switch or redirected root appearing mid-sweep).
        this.storageGuard?.();
        this.log.error(`sweep aborted before inbox deletion (orders index save failed): ${errorMessage(err)}`);
        return 0;
      }
    }

    let removed = 0;
    for (const orderId of ready) {
      this.storageGuard?.();
      const target = this.inboxPath(orderId);
      if (this.economyDir !== undefined) assertSafeChildPath(this.economyDir, target, "inbox order");
      try {
        fs.unlinkSync(target);
        removed++;
      } catch (err) {
        if (errorCode(err) !== "ENOENT") {
          this.log.warn(`inbox delete failed for ${orderId} (terminal outcome persisted, will retry): ${errorMessage(err)}`);
        }
      }
    }
    return removed;
  }

  stats(): Record<string, unknown> {
    const files = this.listInbox();
    let held = 0;
    for (const entry of this.index.values()) {
      if (entry.conflict !== undefined) held++;
    }
    const out: Record<string, unknown> = { inboxFiles: files.length, indexed: this.index.size };
    if (held > 0) out.held = held;
    if (this.indexError !== null) out.indexError = this.indexError;
    return out;
  }
}
