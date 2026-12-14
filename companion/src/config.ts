// Runtime configuration and shared storage contract (42.23 mod_storage root).
//
// Contract summary:
// - Exchange root:  {ZOMBOID_DIR}/mod_storage/minidoracateconomyfor42/MinidoracatEconomy
//                   (the default; an explicit ECONOMY_DIR must be that same absolute path).
// - Cutover safety: the 42.22.2 tree {ZOMBOID_DIR}/Lua/MinidoracatEconomy and
//                   {ZOMBOID_DIR}/MinidoracatEconomy.switch must be absent, no symlink may redirect
//                   out of the active root, and COMPANION_STATE_DIR must be set outside the
//                   game/storage roots.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

export interface StorageLayout {
  zomboidDir: string;
  economyDir: string;
  /** The 42.22.2 tree: its presence means an unfinished cutover, never a second source. */
  otherEconomyDir: string;
  switchFile: string;
  stateDir: string;
}

export interface CompanionConfig extends StorageLayout {
  /** Global ModData snapshot: durable watermark source (GlobalModData.java:290-299) */
  modDataBin: string;
  /** Player <-> Steam mapping (read with zero locks: copy-then-open) */
  playersDb: string;
  whitelistDb: string;
  /** SERVER_NAME: written into the identity export header so Lua can reject another server's file */
  serverName: string;
  bind: string;
  port: number;
  /** HMAC-SHA256 shared with Watchcord. Empty secret is only tolerated on loopback (local dev). */
  hmacSecret: string;
  pollMs: number;
  accountsRefreshMs: number;
  modDataTag: string;
  maxEventsInMemory: number;
}

export interface ReportConfig {
  timeZone: string;
  outputDir: string;
}

export const MOD_STORAGE_ID = "minidoracateconomyfor42";
export const ECONOMY_SUBDIR = "MinidoracatEconomy";
export const SWITCH_MARKER = "MinidoracatEconomy.switch";

export const LEGACY_SEGMENTS = ["Lua", ECONOMY_SUBDIR] as const;
export const RC4_SEGMENTS = ["mod_storage", MOD_STORAGE_ID, ECONOMY_SUBDIR] as const;

function errorCode(err: unknown): string | undefined {
  if (typeof err === "object" && err !== null && "code" in err && typeof err.code === "string") return err.code;
  return undefined;
}

function readEnv(envMap: NodeJS.ProcessEnv, name: string): string {
  const v = envMap[name];
  return v === undefined ? "" : v.trim();
}

function envOr(envMap: NodeJS.ProcessEnv, name: string, fallback: string): string {
  const v = readEnv(envMap, name);
  return v === "" ? fallback : v;
}

function envNumber(envMap: NodeJS.ProcessEnv, name: string, fallback: number): number {
  const n = Number(envOr(envMap, name, String(fallback)));
  if (!Number.isFinite(n)) throw new Error(`${name} must be a number`);
  return n;
}

function normalizeForCompare(p: string): string {
  const norm = path.normalize(p);
  return process.platform === "win32" ? norm.toLowerCase() : norm;
}

export function samePath(a: string, b: string): boolean {
  return normalizeForCompare(a) === normalizeForCompare(b);
}

/** True when `child` is equal to or inside `parent`. */
export function containsPath(parent: string, child: string): boolean {
  const rel = path.relative(normalizeForCompare(parent), normalizeForCompare(child));
  return rel === "" || (!rel.startsWith(`..${path.sep}`) && rel !== ".." && !path.isAbsolute(rel));
}

export function pathsOverlap(a: string, b: string): boolean {
  return containsPath(a, b) || containsPath(b, a);
}

/** Resolve symlinks along the longest existing ancestor, then append the non-existent suffix. */
export function realDestination(target: string): string {
  const resolved = path.resolve(target);
  try {
    return fs.realpathSync(resolved);
  } catch (err) {
    const code = errorCode(err);
    if (code !== "ENOENT" && code !== "ENOTDIR") throw err;
    const parent = path.dirname(resolved);
    if (parent === resolved) return resolved;
    return path.join(realDestination(parent), path.basename(resolved));
  }
}

function hasDotDotSegment(raw: string): boolean {
  return raw.split(/[\\/]+/).includes("..");
}

function matchExactRelativeSegments(base: string, target: string, expected: readonly string[]): boolean {
  if (!containsPath(base, target) || samePath(base, target)) return false;
  let cursor = path.resolve(target);
  const actual: string[] = [];
  for (let i = 0; i < expected.length; i++) {
    const seg = path.basename(cursor);
    const parent = path.dirname(cursor);
    if (parent === cursor) return false;
    actual.unshift(seg);
    cursor = parent;
  }
  if (!samePath(cursor, path.resolve(base))) return false;
  for (let i = 0; i < expected.length; i++) {
    if (actual[i] !== expected[i]) return false;
  }
  return true;
}

export function assertNoSymlinkSegments(base: string, segments: readonly string[], label: string): void {
  let cursor = base;
  for (const seg of segments) {
    cursor = path.join(cursor, seg);
    let st: fs.Stats;
    try {
      st = fs.lstatSync(cursor);
    } catch (err) {
      const code = errorCode(err);
      if (code === "ENOENT" || code === "ENOTDIR") return;
      throw new Error(`cannot inspect ${label} (${cursor}): ${err instanceof Error ? err.message : String(err)}`, { cause: err });
    }
    if (st.isSymbolicLink()) {
      throw new Error(`${label} contains a symbolic link at ${cursor}; refusing redirected storage path`);
    }
  }
}

function assertPathAbsent(target: string, label: string): void {
  // Check both lstat (catches dangling symlinks) and stat (catches paths made visible via parent symlinks).
  for (const fn of [fs.lstatSync, fs.statSync] as const) {
    try {
      fn(target);
    } catch (err) {
      const code = errorCode(err);
      if (code === "ENOENT" || code === "ENOTDIR") continue;
      throw new Error(`cannot verify absence of ${label} (${target}): ${err instanceof Error ? err.message : String(err)}`, { cause: err });
    }
    throw new Error(`${label} exists at ${target}; refusing to run while cutover or conflicting root is present`);
  }
}

function validateStateDirLocation(zomboidReal: string, stateReal: string): void {
  const legacyReal = path.join(zomboidReal, ...LEGACY_SEGMENTS);
  const modStorageRoot = path.join(zomboidReal, "mod_storage");
  const savesReal = path.join(zomboidReal, "Saves");
  const dbReal = path.join(zomboidReal, "db");

  if (containsPath(stateReal, zomboidReal)) {
    throw new Error(`COMPANION_STATE_DIR (${stateReal}) must not contain ZOMBOID_DIR (${zomboidReal})`);
  }
  if (pathsOverlap(stateReal, savesReal) || pathsOverlap(stateReal, dbReal)) {
    throw new Error(`COMPANION_STATE_DIR (${stateReal}) must be outside Saves and db directories`);
  }
  if (pathsOverlap(stateReal, modStorageRoot)) {
    throw new Error(`COMPANION_STATE_DIR (${stateReal}) must be outside ${modStorageRoot}`);
  }
  if (pathsOverlap(stateReal, legacyReal)) {
    throw new Error(`COMPANION_STATE_DIR (${stateReal}) must be outside legacy root ${legacyReal}`);
  }
}

export function resolveConfig(envMap: NodeJS.ProcessEnv = process.env, cwd = process.cwd()): CompanionConfig {
  const rawZomboid = readEnv(envMap, "ZOMBOID_DIR");
  const zomboidDir = path.resolve(cwd, rawZomboid === "" ? path.join(os.homedir(), "Zomboid") : rawZomboid);
  const serverName = envOr(envMap, "SERVER_NAME", "servertest");
  if (serverName === "" || serverName.includes("/") || serverName.includes("\\") || serverName === "." || serverName === ".." || serverName.includes("..")) {
    throw new Error(`invalid SERVER_NAME: ${serverName}`);
  }

  const legacyEconomyDir = path.join(zomboidDir, ...LEGACY_SEGMENTS);
  const rc4EconomyDir = path.join(zomboidDir, ...RC4_SEGMENTS);
  const rawEconomyDir = readEnv(envMap, "ECONOMY_DIR");

  if (rawEconomyDir !== "") {
    if (!path.isAbsolute(rawEconomyDir)) {
      throw new Error(`ECONOMY_DIR must be an absolute path: ${rawEconomyDir}`);
    }
    if (hasDotDotSegment(rawEconomyDir)) {
      throw new Error(`ECONOMY_DIR must not contain '..' segments: ${rawEconomyDir}`);
    }
    const resolvedEconomy = path.resolve(rawEconomyDir);
    if (!matchExactRelativeSegments(zomboidDir, resolvedEconomy, RC4_SEGMENTS)) {
      throw new Error(`ECONOMY_DIR (${resolvedEconomy}) must be ${rc4EconomyDir}`);
    }
  }

  const rawStateDir = readEnv(envMap, "COMPANION_STATE_DIR");
  if (rawStateDir === "") {
    throw new Error("COMPANION_STATE_DIR is required: a private directory outside the game and storage roots");
  }
  const stateDir = path.resolve(cwd, rawStateDir);

  // Validate lexical containment immediately so misconfigured envs fail even before touching disk.
  validateStateDirLocation(zomboidDir, stateDir);

  return {
    zomboidDir,
    economyDir: rc4EconomyDir,
    otherEconomyDir: legacyEconomyDir,
    switchFile: path.join(zomboidDir, SWITCH_MARKER),
    modDataBin: path.join(zomboidDir, "Saves", "Multiplayer", serverName, "global_mod_data.bin"),
    playersDb: path.join(zomboidDir, "Saves", "Multiplayer", serverName, "players.db"),
    whitelistDb: path.join(zomboidDir, "db", `${serverName}.db`),
    stateDir,
    serverName,
    bind: envOr(envMap, "BIND", "127.0.0.1"),
    port: envNumber(envMap, "PORT", 8477),
    hmacSecret: envMap.HMAC_SECRET ?? "",
    pollMs: envNumber(envMap, "POLL_MS", 2000),
    accountsRefreshMs: envNumber(envMap, "ACCOUNTS_REFRESH_MS", 60000),
    modDataTag: "MinidoracatEconomy",
    maxEventsInMemory: envNumber(envMap, "MAX_EVENTS_IN_MEMORY", 200000),
  };
}

export function resolveReportConfig(envMap: NodeJS.ProcessEnv = process.env, cwd = process.cwd()): ReportConfig {
  return {
    timeZone: envOr(envMap, "REPORT_TIME_ZONE", "Asia/Taipei"),
    outputDir: path.resolve(cwd, envOr(envMap, "REPORT_OUTPUT_DIR", "./reports")),
  };
}

/**
 * Verifies the live filesystem state against the shared cutover contract:
 * - switch marker absent
 * - opposite storage root absent (including symlinks)
 * - active economyDir has no symlink redirection along its segments from ZOMBOID_DIR
 * - real destination of COMPANION_STATE_DIR does not redirect into protected roots
 */
export function assertStorageReady(layout: StorageLayout, offlineCheck = false): void {
  if (!offlineCheck) assertPathAbsent(layout.switchFile, SWITCH_MARKER);
  assertPathAbsent(layout.otherEconomyDir, "legacy economy root");

  assertNoSymlinkSegments(layout.zomboidDir, RC4_SEGMENTS, "ECONOMY_DIR");

  const zomboidReal = realDestination(layout.zomboidDir);
  const expectedEconomyReal = path.join(zomboidReal, ...RC4_SEGMENTS);
  const actualEconomyReal = realDestination(layout.economyDir);
  if (!samePath(actualEconomyReal, expectedEconomyReal)) {
    throw new Error(`ECONOMY_DIR resolves to ${actualEconomyReal} instead of ${expectedEconomyReal}`);
  }

  const stateReal = realDestination(layout.stateDir);
  validateStateDirLocation(zomboidReal, stateReal);
}

/**
 * Ensures `targetPath` is strictly inside `rootDir` with no symbolic link on any intermediate
 * or leaf segment relative to `rootDir`. Used before reading/writing/unlinking exchange files.
 */
export function assertSafeChildPath(rootDir: string, targetPath: string, label = "storage file"): void {
  const rootResolved = path.resolve(rootDir);
  const targetResolved = path.resolve(targetPath);
  if (!containsPath(rootResolved, targetResolved) || samePath(rootResolved, targetResolved)) {
    throw new Error(`${label} (${targetResolved}) escapes root ${rootResolved}`);
  }
  const rel = path.relative(rootResolved, targetResolved);
  const segments = rel.split(/[\\/]+/).filter((s) => s !== "");
  assertNoSymlinkSegments(rootResolved, segments, label);
  const rootReal = realDestination(rootResolved);
  const targetReal = realDestination(targetResolved);
  if (!containsPath(rootReal, targetReal) || samePath(rootReal, targetReal)) {
    throw new Error(`${label} (${targetResolved}) resolves outside ${rootReal} (-> ${targetReal})`);
  }
}

export function createStorageGuard(layout: StorageLayout): () => void {
  return () => assertStorageReady(layout);
}
