import { util } from '@kit.ArkTS';
import { fileIo } from '@kit.CoreFileKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { orbitLogWarn } from '../../model/OrbitLogger';

export const DIAGRAM_SVG_CACHE_MAX_ENTRIES: number = 48;
export const DIAGRAM_SVG_CACHE_MEMORY_TRIM_TARGET: number = 8;
export const DIAGRAM_SVG_CACHE_MAX_FILE_BYTES: number = 2 * 1024 * 1024;
export const DIAGRAM_SVG_CACHE_MAX_TOTAL_BYTES: number = 16 * 1024 * 1024;

const SHA1_SEP_ZERO_BYTE: Uint8Array = new Uint8Array([0]);
const SHA1_HEX_DIGITS: string = '0123456789abcdef';

let sharedUtf8Encoder: util.TextEncoder | null = null;

function utf8BytesOf(input: string): Uint8Array {
  if (input.length === 0) {
    return new Uint8Array(0);
  }
  if (sharedUtf8Encoder === null) {
    sharedUtf8Encoder = new util.TextEncoder();
  }
  return sharedUtf8Encoder.encodeInto(input);
}

function rotl32(x: number, n: number): number {
  return ((x << n) | (x >>> (32 - n))) >>> 0;
}

function readPaddedSha1Byte(
  primary: Uint8Array,
  suffix: Uint8Array | undefined,
  totalLen: number,
  paddedLen: number,
  highBits: number,
  lowBits: number,
  idx: number
): number {
  const primaryLen = primary.byteLength;
  if (idx < primaryLen) {
    return primary[idx];
  }
  if (suffix !== undefined) {
    if (idx === primaryLen) {
      return 0;
    }
    const sIdx = idx - primaryLen - 1;
    if (sIdx < suffix.byteLength) {
      return suffix[sIdx];
    }
  }
  if (idx === totalLen) {
    return 0x80;
  }
  const tailStart = paddedLen - 8;
  if (idx >= tailStart) {
    const shift = (7 - (idx - tailStart)) * 8;
    if (shift >= 32) {
      return (highBits >>> (shift - 32)) & 0xFF;
    }
    return (lowBits >>> shift) & 0xFF;
  }
  return 0;
}

function computeSha1HexFromBytes(primary: Uint8Array, suffix?: Uint8Array): string {
  const primaryLen = primary.byteLength;
  const totalLen = suffix !== undefined ? primaryLen + 1 + suffix.byteLength : primaryLen;
  const bitLen = totalLen * 8;
  const paddedLen = Math.ceil((totalLen + 9) / 64) * 64;
  const highBits = Math.floor(bitLen / 4294967296);
  const lowBits = bitLen >>> 0;

  let h0: number = 0x67452301;
  let h1: number = 0xEFCDAB89;
  let h2: number = 0x98BADCFE;
  let h3: number = 0x10325476;
  let h4: number = 0xC3D2E1F0;
  const w = new Uint32Array(80);

  for (let offset = 0; offset < paddedLen; offset += 64) {
    if (offset + 64 <= primaryLen) {
      for (let i = 0; i < 16; i++) {
        const idx = offset + i * 4;
        w[i] = (
          ((primary[idx] << 24) |
            (primary[idx + 1] << 16) |
            (primary[idx + 2] << 8) |
            primary[idx + 3]) >>> 0
        );
      }
    } else {
      for (let i = 0; i < 16; i++) {
        const idx = offset + i * 4;
        const b0 = readPaddedSha1Byte(primary, suffix, totalLen, paddedLen, highBits, lowBits, idx);
        const b1 = readPaddedSha1Byte(primary, suffix, totalLen, paddedLen, highBits, lowBits, idx + 1);
        const b2 = readPaddedSha1Byte(primary, suffix, totalLen, paddedLen, highBits, lowBits, idx + 2);
        const b3 = readPaddedSha1Byte(primary, suffix, totalLen, paddedLen, highBits, lowBits, idx + 3);
        w[i] = (((b0 << 24) | (b1 << 16) | (b2 << 8) | b3) >>> 0);
      }
    }
    for (let i = 16; i < 80; i++) {
      w[i] = rotl32(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
    }

    let a = h0;
    let b = h1;
    let c = h2;
    let d = h3;
    let e = h4;

    for (let i = 0; i < 80; i++) {
      let f = 0;
      let k = 0;
      if (i < 20) {
        f = ((b & c) | ((~b) & d)) >>> 0;
        k = 0x5A827999;
      } else if (i < 40) {
        f = (b ^ c ^ d) >>> 0;
        k = 0x6ED9EBA1;
      } else if (i < 60) {
        f = ((b & c) | (b & d) | (c & d)) >>> 0;
        k = 0x8F1BBCDC;
      } else {
        f = (b ^ c ^ d) >>> 0;
        k = 0xCA62C1D6;
      }
      const temp = (rotl32(a, 5) + f + e + k + w[i]) >>> 0;
      e = d;
      d = c;
      c = rotl32(b, 30);
      b = a;
      a = temp;
    }

    h0 = (h0 + a) >>> 0;
    h1 = (h1 + b) >>> 0;
    h2 = (h2 + c) >>> 0;
    h3 = (h3 + d) >>> 0;
    h4 = (h4 + e) >>> 0;
  }

  return (
    h0.toString(16).padStart(8, '0') +
    h1.toString(16).padStart(8, '0') +
    h2.toString(16).padStart(8, '0') +
    h3.toString(16).padStart(8, '0') +
    h4.toString(16).padStart(8, '0')
  );
}

function bytesToHexLower(bytes: Uint8Array): string {
  let out: string = '';
  for (let i = 0; i < bytes.byteLength; i++) {
    const b: number = bytes[i];
    out += SHA1_HEX_DIGITS.charAt((b >>> 4) & 0x0f);
    out += SHA1_HEX_DIGITS.charAt(b & 0x0f);
  }
  return out;
}

/**
 * Offloads SHA-1 hashing of `primary` (optionally joined with `0x00` + `suffix`) to native
 * `@kit.CryptoArchitectureKit` when available, falling back to `computeSha1HexFromBytes`.
 */
async function computeSha1HexFromBytesAsync(
  primary: Uint8Array,
  suffix?: Uint8Array
): Promise<string> {
  try {
    if (canIUse('SystemCapability.Security.CryptoFramework.MessageDigest')) {
      // @SuppressWarnings syscap
      const md: cryptoFramework.Md = cryptoFramework.createMd('SHA1');
      if (primary.byteLength > 0) {
        // @SuppressWarnings syscap
        await md.update({ data: primary });
      }
      if (suffix !== undefined) {
        // @SuppressWarnings syscap
        await md.update({ data: SHA1_SEP_ZERO_BYTE });
        if (suffix.byteLength > 0) {
          // @SuppressWarnings syscap
          await md.update({ data: suffix });
        }
      }
      // @SuppressWarnings syscap
      const digestBlob: cryptoFramework.DataBlob = await md.digest();
      if (digestBlob.data.byteLength === 20) {
        return bytesToHexLower(digestBlob.data);
      }
    }
  } catch (_err) {
    // Fall back to deterministic pure-ArkTS SHA-1 in restricted/test environments
  }
  return computeSha1HexFromBytes(primary, suffix);
}

/**
 * Pure-ArkTS SHA-1 hex digest used to key on-disk diagram SVG files
 * (`sha1(svg + theme)`). Deterministic and testable in both runtime & Hypium.
 */
export function computeSha1Hex(input: string): string {
  return computeSha1HexFromBytes(utf8BytesOf(input));
}

export function diagramSvgCacheKey(svg: string, theme: string): string {
  return computeSha1HexFromBytes(utf8BytesOf(svg), utf8BytesOf(theme));
}

export async function diagramSvgCacheKeyAsync(svg: string, theme: string): Promise<string> {
  return await computeSha1HexFromBytesAsync(utf8BytesOf(svg), utf8BytesOf(theme));
}

export interface DiagramCacheEntry {
  key: string;
  filePath: string;
}

/**
 * Pure 48-entry LRU eviction table (zero I/O, unit-testable in Hypium).
 */
export class DiagramCacheLru {
  private readonly maxEntries: number;
  private readonly map: Map<string, string> = new Map<string, string>();
  private readonly order: string[] = [];

  constructor(maxEntries: number = DIAGRAM_SVG_CACHE_MAX_ENTRIES) {
    this.maxEntries = Math.max(1, maxEntries);
  }

  public size(): number {
    return this.order.length;
  }

  public keysOldestFirst(): string[] {
    const out: string[] = [];
    for (let i = 0; i < this.order.length; i++) {
      out.push(this.order[i]);
    }
    return out;
  }

  public peek(key: string): string | null {
    const hit = this.map.get(key);
    return hit !== undefined ? hit : null;
  }

  public isMostRecent(key: string): boolean {
    return this.order.length > 0 && this.order[this.order.length - 1] === key;
  }

  public get(key: string): string | null {
    const hit = this.map.get(key);
    if (hit === undefined) {
      return null;
    }
    this.promoteKey(key);
    return hit;
  }

  public evictOldest(): DiagramCacheEntry | null {
    const oldestKey = this.order.shift();
    if (oldestKey === undefined) {
      return null;
    }
    const oldPath = this.map.get(oldestKey);
    this.map.delete(oldestKey);
    if (oldPath === undefined) {
      return null;
    }
    return { key: oldestKey, filePath: oldPath };
  }

  public put(key: string, filePath: string): DiagramCacheEntry[] {
    this.map.set(key, filePath);
    this.promoteKey(key);
    const evicted: DiagramCacheEntry[] = [];
    while (this.order.length > this.maxEntries) {
      const oldestKey = this.order.shift();
      if (oldestKey === undefined) {
        break;
      }
      const oldPath = this.map.get(oldestKey);
      this.map.delete(oldestKey);
      if (oldPath !== undefined) {
        evicted.push({ key: oldestKey, filePath: oldPath });
      }
    }
    return evicted;
  }

  public remove(key: string): string | null {
    const existing = this.map.get(key);
    if (existing === undefined) {
      return null;
    }
    this.map.delete(key);
    const idx = this.order.indexOf(key);
    if (idx >= 0) {
      this.order.splice(idx, 1);
    }
    return existing;
  }

  public trimTo(targetCount: number): DiagramCacheEntry[] {
    const safeTarget = Math.max(0, targetCount);
    const evicted: DiagramCacheEntry[] = [];
    while (this.order.length > safeTarget) {
      const oldestKey = this.order.shift();
      if (oldestKey === undefined) {
        break;
      }
      const oldPath = this.map.get(oldestKey);
      this.map.delete(oldestKey);
      if (oldPath !== undefined) {
        evicted.push({ key: oldestKey, filePath: oldPath });
      }
    }
    return evicted;
  }

  private promoteKey(key: string): void {
    const idx = this.order.indexOf(key);
    if (idx >= 0) {
      this.order.splice(idx, 1);
    }
    this.order.push(key);
  }
}

export interface DiskCacheReconcileResult {
  keptKeysOldestFirst: string[];
  evictFilenames: string[];
}

/**
 * Pure disk reconciliation algorithm for `<cacheDir>/diagrams/`:
 * - Untracked `.svg` files left over from prior sessions are treated as oldest candidates;
 * - Known indexed keys still present on disk retain their recency order;
 * - Orphan `.tmp*` files are scheduled for deletion UNLESS listed in `inFlightTmpNames`
 *   (protecting concurrent in-process async writes from being unlinked during memory pressure);
 * - Enforces `keptKeysOldestFirst.length <= maxEntries` across the entire directory.
 */
export function reconcileDiskSvgFiles(
  indexedKeysOldestFirst: string[],
  diskFilenames: string[],
  maxEntries: number,
  inFlightTmpNames?: Set<string>
): DiskCacheReconcileResult {
  const safeMax = Math.max(0, maxEntries);
  const presentSvgKeys: Set<string> = new Set<string>();
  const evictFilenames: string[] = [];
  for (let i = 0; i < diskFilenames.length; i++) {
    const name = diskFilenames[i];
    if (name === 'index.json') {
      continue;
    }
    if (name.endsWith('.svg') && name.length > 4) {
      presentSvgKeys.add(name.substring(0, name.length - 4));
    } else if (name.indexOf('.tmp') >= 0) {
      if (inFlightTmpNames === undefined || !inFlightTmpNames.has(name)) {
        evictFilenames.push(name);
      }
    }
  }

  const ordered: string[] = [];
  const seen: Set<string> = new Set<string>();

  // Untracked on-disk SVGs go first (oldest) so tracked hot entries survive eviction.
  const untracked: string[] = [];
  const indexedSet: Set<string> = new Set<string>();
  for (let i = 0; i < indexedKeysOldestFirst.length; i++) {
    indexedSet.add(indexedKeysOldestFirst[i]);
  }
  presentSvgKeys.forEach((key: string): void => {
    if (!indexedSet.has(key)) {
      untracked.push(key);
    }
  });
  untracked.sort();
  for (let i = 0; i < untracked.length; i++) {
    ordered.push(untracked[i]);
    seen.add(untracked[i]);
  }
  for (let i = 0; i < indexedKeysOldestFirst.length; i++) {
    const key = indexedKeysOldestFirst[i];
    if (presentSvgKeys.has(key) && !seen.has(key)) {
      ordered.push(key);
      seen.add(key);
    }
  }

  while (ordered.length > safeMax) {
    const oldest = ordered.shift();
    if (oldest !== undefined) {
      evictFilenames.push(`${oldest}.svg`);
    }
  }

  return {
    keptKeysOldestFirst: ordered,
    evictFilenames: evictFilenames
  };
}

const DIAGRAM_INDEX_FLUSH_DEBOUNCE_MS: number = 250;
const DIAGRAM_INDEX_MAX_AUTO_RETRIES: number = 3;
const DIAGRAM_INDEX_RETRY_BASE_MS: number = 500;
const DIAGRAM_INDEX_RETRY_MAX_MS: number = 10_000;
const DIAGRAM_WRITE_CHUNK_BYTES: number = 64 * 1024;

async function writeAllBytesAsync(fd: number, bytes: Uint8Array): Promise<void> {
  const totalBytes = bytes.byteLength;
  let writtenTotal = 0;
  const canPassWholeBuffer =
    bytes.buffer instanceof ArrayBuffer &&
    bytes.byteOffset === 0 &&
    bytes.byteLength === bytes.buffer.byteLength &&
    totalBytes <= DIAGRAM_WRITE_CHUNK_BYTES;
  while (writtenTotal < totalBytes) {
    const remaining = totalBytes - writtenTotal;
    const chunkLen = Math.min(remaining, DIAGRAM_WRITE_CHUNK_BYTES);
    const chunk: ArrayBuffer = (canPassWholeBuffer && writtenTotal === 0)
      ? (bytes.buffer as ArrayBuffer)
      : (bytes.buffer.slice(
          bytes.byteOffset + writtenTotal,
          bytes.byteOffset + writtenTotal + chunkLen
        ) as ArrayBuffer);
    let written = 0;
    try {
      written = await fileIo.write(fd, chunk);
    } catch (err) {
      throw err as Error;
    }
    if (
      typeof written !== 'number' ||
      !Number.isFinite(written) ||
      written <= 0 ||
      written > chunkLen
    ) {
      throw new Error(`Short write: wrote ${writtenTotal}/${totalBytes} bytes`);
    }
    writtenTotal += written;
  }
}

/**
 * Persistent on-disk SVG cache backing `DiagramBlockView` (`<cacheDir>/diagrams/<sha1>.svg`
 * + `<cacheDir>/diagrams/index.json`).
 * Enforces `<= 48` files (and `<= 8` under memory pressure) plus byte budgets across cold restarts,
 * coalesces concurrent writes per content hash, uses atomic tmp+rename full-byte writes tracked in
 * `inFlightTmpNames`, and coalesces async `index.json` persistence with failure retry preservation
 * and sync-throw-safe in-flight flush guards.
 */
export class OrbitDiagramSvgCache {
  private static instance: OrbitDiagramSvgCache | null = null;
  private readonly lru: DiagramCacheLru = new DiagramCacheLru(DIAGRAM_SVG_CACHE_MAX_ENTRIES);
  private readonly inFlightTmpNames: Set<string> = new Set<string>();
  private readonly inFlightWrites: Map<string, Promise<string | null>> =
    new Map<string, Promise<string | null>>();
  private readonly entrySizes: Map<string, number> = new Map<string, number>();
  private totalCachedBytes: number = 0;
  private diagramsDir: string = '';
  private dirReady: boolean = false;
  private trimEpoch: number = 0;
  private writeCounter: number = 0;
  private indexDirty: boolean = false;
  private indexWriteEpoch: number = 0;
  private indexFlushTimerId: number = -1;
  private inFlightIndexFlush: Promise<void> | null = null;
  private indexRetryFailures: number = 0;
  private initGeneration: number = 0;
  private inFlightInit: Promise<void> | null = null;
  private inFlightReconcile: Promise<void> | null = null;
  private pendingReconcileLimit: number | null = null;

  public static getInstance(): OrbitDiagramSvgCache {
    if (OrbitDiagramSvgCache.instance === null) {
      OrbitDiagramSvgCache.instance = new OrbitDiagramSvgCache();
    }
    return OrbitDiagramSvgCache.instance;
  }

  public init(cacheDir: string): void {
    const trimmed = cacheDir.trim();
    if (trimmed.length === 0) {
      return;
    }
    const normalized = trimmed.endsWith('/') ? trimmed.substring(0, trimmed.length - 1) : trimmed;
    const targetDir = `${normalized}/diagrams`;
    this.diagramsDir = targetDir;
    this.dirReady = false;
    this.initGeneration += 1;
    const generation = this.initGeneration;
    this.pendingReconcileLimit = null;

    let finished = false;
    let initTask: Promise<void> | null = null;
    initTask = (async (): Promise<void> => {
      try {
        await this.ensureDirExistsAsync(targetDir);
        if (generation !== this.initGeneration || this.diagramsDir !== targetDir) {
          return;
        }
        await this.scheduleReconcileAsync(DIAGRAM_SVG_CACHE_MAX_ENTRIES, targetDir, generation);
      } catch (err) {
        orbitLogWarn('OrbitDiagramSvgCache', 'Async init reconcile failed', err as Object);
      } finally {
        finished = true;
        if (initTask !== null && this.inFlightInit === initTask) {
          this.inFlightInit = null;
        }
      }
    })();
    if (!finished) {
      this.inFlightInit = initTask;
    }
  }

  public async waitForInitAsync(): Promise<void> {
    if (this.inFlightInit !== null) {
      await this.inFlightInit;
    }
  }

  public isTrackedCachedPath(path: string): boolean {
    if (path.length === 0) {
      return false;
    }
    const slash = path.lastIndexOf('/');
    const fileName = slash >= 0 ? path.substring(slash + 1) : path;
    if (!fileName.endsWith('.svg')) {
      return false;
    }
    const hash = fileName.substring(0, fileName.length - 4);
    if (hash.length === 0) {
      return false;
    }
    return this.lru.peek(hash) === path;
  }

  public hasCachedFile(path: string): boolean {
    if (path.length === 0) {
      return false;
    }
    return this.fileExists(path);
  }

  public async hasCachedFileAsync(path: string): Promise<boolean> {
    if (path.length === 0) {
      return false;
    }
    return await this.fileExistsAsync(path);
  }

  public async getOrWriteSvgFileAsync(svg: string, theme: string): Promise<string | null> {
    if (svg.trim().length === 0 || this.diagramsDir.length === 0) {
      return null;
    }
    if (this.inFlightInit !== null) {
      await this.inFlightInit;
    }
    if (this.diagramsDir.length === 0) {
      return null;
    }
    const svgBytes = utf8BytesOf(svg);
    if (svgBytes.byteLength > DIAGRAM_SVG_CACHE_MAX_FILE_BYTES) {
      orbitLogWarn(
        'OrbitDiagramSvgCache',
        `Bypassed caching oversized SVG (${svgBytes.byteLength} bytes > ${DIAGRAM_SVG_CACHE_MAX_FILE_BYTES})`
      );
      return null;
    }
    const hash = await computeSha1HexFromBytesAsync(svgBytes, utf8BytesOf(theme));
    const peekedPath = this.lru.peek(hash);
    if (peekedPath !== null) {
      if (await this.fileExistsAsync(peekedPath)) {
        if (!this.lru.isMostRecent(hash)) {
          this.lru.get(hash);
          this.schedulePersistIndexAsync();
        }
        return peekedPath;
      }
      this.lru.remove(hash);
      this.forgetEntrySize(hash);
    }

    const existingWrite = this.inFlightWrites.get(hash);
    if (existingWrite !== undefined) {
      return await existingWrite;
    }

    const startTrimEpoch = this.trimEpoch;
    const targetPath = `${this.diagramsDir}/${hash}.svg`;
    this.writeCounter += 1;
    const tmpName = `${hash}.svg.tmp.${this.writeCounter}`;
    const tmpPath = `${this.diagramsDir}/${tmpName}`;
    this.inFlightTmpNames.add(tmpName);

    let finished = false;
    let writeTask: Promise<string | null> | null = null;
    writeTask = (async (): Promise<string | null> => {
      try {
        await this.ensureDirExistsAsync(this.diagramsDir);
        const fd = await fileIo.open(
          tmpPath,
          fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY
        );
        try {
          await writeAllBytesAsync(fd.fd, svgBytes);
        } finally {
          await fileIo.close(fd.fd);
        }
        await fileIo.rename(tmpPath, targetPath);
        const evicted = this.lru.put(hash, targetPath);
        this.recordEntrySize(hash, svgBytes.byteLength);
        this.forgetEvictedSizes(evicted);
        while (this.totalCachedBytes > DIAGRAM_SVG_CACHE_MAX_TOTAL_BYTES && this.lru.size() > 1) {
          const extra = this.lru.evictOldest();
          if (extra === null) {
            break;
          }
          this.forgetEntrySize(extra.key);
          evicted.push(extra);
        }
        if (this.trimEpoch !== startTrimEpoch) {
          const trimmed = this.lru.trimTo(DIAGRAM_SVG_CACHE_MEMORY_TRIM_TARGET);
          this.forgetEvictedSizes(trimmed);
          for (let i = 0; i < trimmed.length; i++) {
            evicted.push(trimmed[i]);
          }
        }
        if (evicted.length > 0) {
          void this.unlinkEntriesAsync(evicted);
        }
        this.schedulePersistIndexAsync();
        return targetPath;
      } catch (err) {
        await this.tryUnlinkAsync(tmpPath);
        orbitLogWarn('OrbitDiagramSvgCache', 'Failed to async-write SVG cache file', err as Object);
        return null;
      } finally {
        finished = true;
        this.inFlightTmpNames.delete(tmpName);
        if (writeTask !== null && this.inFlightWrites.get(hash) === writeTask) {
          this.inFlightWrites.delete(hash);
        }
      }
    })();

    if (!finished) {
      this.inFlightWrites.set(hash, writeTask);
    }
    return await writeTask;
  }

  public invalidateEntry(svg: string, theme: string): void {
    const hash = diagramSvgCacheKey(svg, theme);
    const removedPath = this.lru.remove(hash);
    this.forgetEntrySize(hash);
    if (removedPath !== null) {
      void this.tryUnlinkAsync(removedPath);
      this.schedulePersistIndexAsync();
    } else if (this.diagramsDir.length > 0) {
      void this.tryUnlinkAsync(`${this.diagramsDir}/${hash}.svg`);
    }
  }

  public trimOnMemoryPressure(): void {
    this.trimEpoch += 1;
    if (this.diagramsDir.length > 0) {
      void this.scheduleReconcileAsync(
        DIAGRAM_SVG_CACHE_MEMORY_TRIM_TARGET,
        this.diagramsDir,
        this.initGeneration
      );
      return;
    }
    const evicted = this.lru.trimTo(DIAGRAM_SVG_CACHE_MEMORY_TRIM_TARGET);
    this.forgetEvictedSizes(evicted);
    void this.unlinkEntriesAsync(evicted);
  }

  public dispose(): void {
    if (this.indexFlushTimerId !== -1) {
      clearTimeout(this.indexFlushTimerId);
      this.indexFlushTimerId = -1;
    }
  }

  public async flushIndexNowAsync(): Promise<void> {
    if (this.indexFlushTimerId !== -1) {
      clearTimeout(this.indexFlushTimerId);
      this.indexFlushTimerId = -1;
    }
    if (this.inFlightIndexFlush !== null) {
      await this.inFlightIndexFlush;
    }
    if (this.indexDirty && this.diagramsDir.length > 0) {
      await this.persistIndexAsync();
    }
  }

  private schedulePersistIndexAsync(delayOverrideMs?: number): void {
    if (this.diagramsDir.length === 0) {
      return;
    }
    if (delayOverrideMs === undefined) {
      this.indexWriteEpoch += 1;
      this.indexDirty = true;
      this.indexRetryFailures = 0;
    }
    if (this.indexFlushTimerId !== -1 || this.inFlightIndexFlush !== null) {
      return;
    }
    const delayMs = delayOverrideMs !== undefined ? delayOverrideMs : DIAGRAM_INDEX_FLUSH_DEBOUNCE_MS;
    this.indexFlushTimerId = setTimeout(() => {
      this.indexFlushTimerId = -1;
      void this.persistIndexAsync();
    }, delayMs);
  }

  private async persistIndexAsync(): Promise<void> {
    if (this.diagramsDir.length === 0 || !this.indexDirty) {
      return;
    }
    if (this.inFlightIndexFlush !== null) {
      await this.inFlightIndexFlush;
      return;
    }
    const attemptEpoch = this.indexWriteEpoch;
    const idxPath = this.indexFilePath();
    this.writeCounter += 1;
    const tmpName = `index.json.tmp.${this.writeCounter}`;
    const tmpPath = `${this.diagramsDir}/${tmpName}`;
    this.inFlightTmpNames.add(tmpName);

    let finished = false;
    let task: Promise<void> | null = null;
    task = (async (): Promise<void> => {
      let succeeded = false;
      try {
        await this.ensureDirExistsAsync(this.diagramsDir);
        const payloadBytes = utf8BytesOf(JSON.stringify(this.lru.keysOldestFirst()));
        const fd = await fileIo.open(
          tmpPath,
          fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY
        );
        try {
          await writeAllBytesAsync(fd.fd, payloadBytes);
        } finally {
          await fileIo.close(fd.fd);
        }
        await fileIo.rename(tmpPath, idxPath);
        succeeded = true;
        this.indexRetryFailures = 0;
        if (this.indexWriteEpoch === attemptEpoch) {
          this.indexDirty = false;
        }
      } catch (err) {
        await this.tryUnlinkAsync(tmpPath);
        orbitLogWarn('OrbitDiagramSvgCache', 'Failed to persist diagram cache index', err as Object);
        // Keep `indexDirty = true` on transient write failure so a subsequent explicit
        // `flushIndexNowAsync()` or bounded backoff retry persists the index (Nit 2 / R3-09).
        this.indexDirty = true;
        this.indexRetryFailures += 1;
      } finally {
        finished = true;
        this.inFlightTmpNames.delete(tmpName);
        if (task !== null && this.inFlightIndexFlush === task) {
          this.inFlightIndexFlush = null;
        }
        if (this.indexDirty) {
          if (succeeded) {
            this.schedulePersistIndexAsync(DIAGRAM_INDEX_FLUSH_DEBOUNCE_MS);
          } else if (this.indexRetryFailures <= DIAGRAM_INDEX_MAX_AUTO_RETRIES) {
            const backoff = Math.min(
              DIAGRAM_INDEX_RETRY_MAX_MS,
              DIAGRAM_INDEX_RETRY_BASE_MS * Math.pow(2, this.indexRetryFailures - 1)
            );
            this.schedulePersistIndexAsync(backoff);
          }
        }
      }
    })();

    if (!finished) {
      this.inFlightIndexFlush = task;
    }
    await task;
  }

  private indexFilePath(): string {
    return `${this.diagramsDir}/index.json`;
  }

  private async readIndexKeysAsync(targetDir: string): Promise<string[]> {
    if (targetDir.length === 0) {
      return [];
    }
    const idxPath = `${targetDir}/index.json`;
    if (!(await this.fileExistsAsync(idxPath))) {
      return [];
    }
    try {
      const raw = await fileIo.readText(idxPath);
      const parsed = JSON.parse(raw) as string[];
      if (Array.isArray(parsed)) {
        const out: string[] = [];
        for (let i = 0; i < parsed.length; i++) {
          if (typeof parsed[i] === 'string' && parsed[i].length > 0) {
            out.push(parsed[i]);
          }
        }
        return out;
      }
    } catch (_err) {
      // Corrupt or unreadable index — directory scan will self-heal
    }
    return [];
  }

  private async scheduleReconcileAsync(
    maxEntries: number,
    targetDir: string,
    generation: number
  ): Promise<void> {
    if (targetDir.length === 0 || generation !== this.initGeneration || this.diagramsDir !== targetDir) {
      return;
    }
    if (this.inFlightReconcile !== null) {
      this.pendingReconcileLimit = this.pendingReconcileLimit === null
        ? maxEntries
        : Math.min(this.pendingReconcileLimit, maxEntries);
      await this.inFlightReconcile;
      return;
    }

    let finished = false;
    let task: Promise<void> | null = null;
    task = (async (): Promise<void> => {
      let nextLimit: number | null = maxEntries;
      try {
        while (nextLimit !== null) {
          const runLimit = nextLimit;
          nextLimit = null;
          if (generation !== this.initGeneration || this.diagramsDir !== targetDir) {
            return;
          }
          await this.reconcileDirectoryWithLimitAsync(runLimit, targetDir, generation);
          if (this.pendingReconcileLimit !== null) {
            nextLimit = this.pendingReconcileLimit;
            this.pendingReconcileLimit = null;
          }
        }
      } finally {
        finished = true;
        if (task !== null && this.inFlightReconcile === task) {
          this.inFlightReconcile = null;
        }
      }
    })();

    if (!finished) {
      this.inFlightReconcile = task;
    }
    await task;
  }

  private async reconcileDirectoryWithLimitAsync(
    maxEntries: number,
    targetDir: string,
    generation: number
  ): Promise<void> {
    if (targetDir.length === 0) {
      return;
    }
    let diskNames: string[] = [];
    try {
      diskNames = await fileIo.listFile(targetDir);
    } catch (_err) {
      return;
    }
    if (generation !== this.initGeneration || this.diagramsDir !== targetDir) {
      return;
    }
    const currentKeys = this.lru.size() > 0
      ? this.lru.keysOldestFirst()
      : await this.readIndexKeysAsync(targetDir);
    if (generation !== this.initGeneration || this.diagramsDir !== targetDir) {
      return;
    }
    const plan = reconcileDiskSvgFiles(currentKeys, diskNames, maxEntries, this.inFlightTmpNames);
    for (let i = 0; i < plan.evictFilenames.length; i++) {
      const name = plan.evictFilenames[i];
      if (name.endsWith('.svg') && name.length > 4) {
        const key = name.substring(0, name.length - 4);
        if (this.inFlightWrites.has(key)) {
          continue;
        }
        this.lru.remove(key);
        this.forgetEntrySize(key);
      } else if (this.inFlightTmpNames.has(name)) {
        continue;
      }
      await this.tryUnlinkAsync(`${targetDir}/${name}`);
    }
    if (generation !== this.initGeneration || this.diagramsDir !== targetDir) {
      return;
    }
    const keptSizes: Map<string, number> = new Map<string, number>();
    const keptSet: Set<string> = new Set<string>();
    for (let i = 0; i < plan.keptKeysOldestFirst.length; i++) {
      const key = plan.keptKeysOldestFirst[i];
      keptSet.add(key);
      const path = `${targetDir}/${key}.svg`;
      keptSizes.set(key, await this.readFileSizeAsync(path));
    }
    if (generation !== this.initGeneration || this.diagramsDir !== targetDir) {
      return;
    }

    // Preserve any SVG writes that finished concurrently while awaiting listFile/readText/stat.
    const concurrentKeys: string[] = [];
    const concurrentSizes: Map<string, number> = new Map<string, number>();
    const liveKeys = this.lru.keysOldestFirst();
    for (let i = 0; i < liveKeys.length; i++) {
      const key = liveKeys[i];
      if (!keptSet.has(key)) {
        concurrentKeys.push(key);
        const liveSize = this.entrySizes.get(key);
        concurrentSizes.set(key, liveSize !== undefined ? liveSize : 0);
      }
    }

    this.lru.trimTo(0);
    this.entrySizes.clear();
    this.totalCachedBytes = 0;
    for (let i = 0; i < plan.keptKeysOldestFirst.length; i++) {
      const key = plan.keptKeysOldestFirst[i];
      const path = `${targetDir}/${key}.svg`;
      this.lru.put(key, path);
      const sz = keptSizes.get(key);
      this.recordEntrySize(key, sz !== undefined ? sz : 0);
    }
    const extraEvicted: DiagramCacheEntry[] = [];
    for (let i = 0; i < concurrentKeys.length; i++) {
      const key = concurrentKeys[i];
      const path = `${targetDir}/${key}.svg`;
      const overflow = this.lru.put(key, path);
      for (let j = 0; j < overflow.length; j++) {
        this.forgetEntrySize(overflow[j].key);
        extraEvicted.push(overflow[j]);
      }
      const sz = concurrentSizes.get(key);
      this.recordEntrySize(key, sz !== undefined ? sz : 0);
    }
    const trimmed = this.lru.trimTo(maxEntries);
    for (let i = 0; i < trimmed.length; i++) {
      this.forgetEntrySize(trimmed[i].key);
      extraEvicted.push(trimmed[i]);
    }
    while (this.totalCachedBytes > DIAGRAM_SVG_CACHE_MAX_TOTAL_BYTES && this.lru.size() > 0) {
      const extra = this.lru.evictOldest();
      if (extra === null) {
        break;
      }
      this.forgetEntrySize(extra.key);
      extraEvicted.push(extra);
    }
    if (extraEvicted.length > 0) {
      void this.unlinkEntriesAsync(extraEvicted);
    }
    this.schedulePersistIndexAsync();
  }

  private recordEntrySize(key: string, sizeBytes: number): void {
    const safeBytes = sizeBytes > 0 ? sizeBytes : 0;
    const prev = this.entrySizes.get(key);
    if (prev !== undefined) {
      this.totalCachedBytes = Math.max(0, this.totalCachedBytes - prev);
    }
    this.entrySizes.set(key, safeBytes);
    this.totalCachedBytes += safeBytes;
  }

  private forgetEntrySize(key: string): void {
    const prev = this.entrySizes.get(key);
    if (prev !== undefined) {
      this.entrySizes.delete(key);
      this.totalCachedBytes = Math.max(0, this.totalCachedBytes - prev);
    }
  }

  private forgetEvictedSizes(entries: DiagramCacheEntry[]): void {
    for (let i = 0; i < entries.length; i++) {
      this.forgetEntrySize(entries[i].key);
    }
  }

  private async readFileSizeAsync(path: string): Promise<number> {
    try {
      const st = await fileIo.stat(path);
      return st.size > 0 ? st.size : 0;
    } catch (_err) {
      return 0;
    }
  }

  private async ensureDirExistsAsync(dirPath: string): Promise<void> {
    if (this.dirReady) {
      return;
    }
    try {
      const exists = await fileIo.access(dirPath);
      if (!exists) {
        await fileIo.mkdir(dirPath);
      }
      this.dirReady = true;
    } catch (_err) {
      try {
        await fileIo.mkdir(dirPath);
        this.dirReady = true;
      } catch (_mkdirErr) {
        try {
          if (await fileIo.access(dirPath)) {
            this.dirReady = true;
          }
        } catch (_recheckErr) {
          // Ignore if directory cannot be accessed yet
        }
      }
    }
  }

  private fileExists(path: string): boolean {
    try {
      return fileIo.accessSync(path);
    } catch (_err) {
      return false;
    }
  }

  private async fileExistsAsync(path: string): Promise<boolean> {
    try {
      return await fileIo.access(path);
    } catch (_err) {
      return false;
    }
  }

  private async unlinkEntriesAsync(entries: DiagramCacheEntry[]): Promise<void> {
    for (let i = 0; i < entries.length; i++) {
      await this.tryUnlinkAsync(entries[i].filePath);
    }
  }

  private async tryUnlinkAsync(path: string): Promise<void> {
    try {
      if (await fileIo.access(path)) {
        await fileIo.unlink(path);
      }
    } catch (_err) {
      // Ignore cleanup race
    }
  }
}
