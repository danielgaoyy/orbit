import { fileIo } from '@kit.CoreFileKit';
import { orbitLogWarn } from '../../model/OrbitLogger';

export const DIAGRAM_SVG_CACHE_MAX_ENTRIES: number = 48;
export const DIAGRAM_SVG_CACHE_MEMORY_TRIM_TARGET: number = 8;

function utf8BytesOf(input: string): Uint8Array {
  const out: number[] = [];
  for (let i = 0; i < input.length; i++) {
    let code = input.charCodeAt(i);
    if (code >= 0xD800 && code <= 0xDBFF && i + 1 < input.length) {
      const next = input.charCodeAt(i + 1);
      if (next >= 0xDC00 && next <= 0xDFFF) {
        code = ((code - 0xD800) << 10) + (next - 0xDC00) + 0x10000;
        i += 1;
      }
    }
    if (code < 0x80) {
      out.push(code);
    } else if (code < 0x800) {
      out.push(0xC0 | (code >> 6));
      out.push(0x80 | (code & 0x3F));
    } else if (code < 0x10000) {
      out.push(0xE0 | (code >> 12));
      out.push(0x80 | ((code >> 6) & 0x3F));
      out.push(0x80 | (code & 0x3F));
    } else {
      out.push(0xF0 | (code >> 18));
      out.push(0x80 | ((code >> 12) & 0x3F));
      out.push(0x80 | ((code >> 6) & 0x3F));
      out.push(0x80 | (code & 0x3F));
    }
  }
  const bytes = new Uint8Array(out.length);
  for (let i = 0; i < out.length; i++) {
    bytes[i] = out[i];
  }
  return bytes;
}

function rotl32(x: number, n: number): number {
  return ((x << n) | (x >>> (32 - n))) >>> 0;
}

/**
 * Pure-ArkTS SHA-1 hex digest used to key on-disk diagram SVG files
 * (`sha1(svg + theme)`). Deterministic and testable in both runtime & Hypium.
 */
export function computeSha1Hex(input: string): string {
  const data = utf8BytesOf(input);
  const bitLen = data.length * 8;
  const paddedLen = Math.ceil((data.length + 9) / 64) * 64;
  const buf = new Uint8Array(paddedLen);
  for (let i = 0; i < data.length; i++) {
    buf[i] = data[i];
  }
  buf[data.length] = 0x80;
  const highBits = Math.floor(bitLen / 4294967296);
  const lowBits = bitLen >>> 0;
  buf[paddedLen - 8] = (highBits >>> 24) & 0xFF;
  buf[paddedLen - 7] = (highBits >>> 16) & 0xFF;
  buf[paddedLen - 6] = (highBits >>> 8) & 0xFF;
  buf[paddedLen - 5] = highBits & 0xFF;
  buf[paddedLen - 4] = (lowBits >>> 24) & 0xFF;
  buf[paddedLen - 3] = (lowBits >>> 16) & 0xFF;
  buf[paddedLen - 2] = (lowBits >>> 8) & 0xFF;
  buf[paddedLen - 1] = lowBits & 0xFF;

  let h0: number = 0x67452301;
  let h1: number = 0xEFCDAB89;
  let h2: number = 0x98BADCFE;
  let h3: number = 0x10325476;
  let h4: number = 0xC3D2E1F0;
  const w = new Uint32Array(80);

  for (let offset = 0; offset < paddedLen; offset += 64) {
    for (let i = 0; i < 16; i++) {
      const idx = offset + i * 4;
      w[i] = (
        ((buf[idx] << 24) |
          (buf[idx + 1] << 16) |
          (buf[idx + 2] << 8) |
          buf[idx + 3]) >>> 0
      );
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

export function diagramSvgCacheKey(svg: string, theme: string): string {
  return computeSha1Hex(`${svg}\u0000${theme}`);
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

  public get(key: string): string | null {
    const hit = this.map.get(key);
    if (hit === undefined) {
      return null;
    }
    this.promoteKey(key);
    return hit;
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

async function writeAllUtf8BytesAsync(fd: number, text: string): Promise<void> {
  const bytes = utf8BytesOf(text);
  const totalBytes = bytes.byteLength;
  let writtenTotal = 0;
  while (writtenTotal < totalBytes) {
    const remaining = totalBytes - writtenTotal;
    const chunkLen = Math.min(remaining, DIAGRAM_WRITE_CHUNK_BYTES);
    const chunk = bytes.buffer.slice(
      bytes.byteOffset + writtenTotal,
      bytes.byteOffset + writtenTotal + chunkLen
    );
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

function writeAllUtf8BytesSync(fd: number, text: string): void {
  const bytes = utf8BytesOf(text);
  const totalBytes = bytes.byteLength;
  let writtenTotal = 0;
  while (writtenTotal < totalBytes) {
    const remaining = totalBytes - writtenTotal;
    const chunkLen = Math.min(remaining, DIAGRAM_WRITE_CHUNK_BYTES);
    const chunk = bytes.buffer.slice(
      bytes.byteOffset + writtenTotal,
      bytes.byteOffset + writtenTotal + chunkLen
    );
    let written = 0;
    try {
      written = fileIo.writeSync(fd, chunk);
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
 * Enforces `<= 48` files (and `<= 8` under memory pressure) across cold restarts, uses atomic
 * tmp+rename full-byte writes tracked in `inFlightTmpNames`, and coalesces async `index.json`
 * persistence with failure retry preservation and shared in-flight flush promises (R3-09 / Nit 2).
 */
export class OrbitDiagramSvgCache {
  private static instance: OrbitDiagramSvgCache | null = null;
  private readonly lru: DiagramCacheLru = new DiagramCacheLru(DIAGRAM_SVG_CACHE_MAX_ENTRIES);
  private readonly inFlightTmpNames: Set<string> = new Set<string>();
  private diagramsDir: string = '';
  private writeCounter: number = 0;
  private indexDirty: boolean = false;
  private indexWriteEpoch: number = 0;
  private indexFlushTimerId: number = -1;
  private inFlightIndexFlush: Promise<void> | null = null;
  private indexRetryFailures: number = 0;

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
    this.diagramsDir = `${normalized}/diagrams`;
    this.ensureDirExists(this.diagramsDir);
    this.reconcileDirectoryWithLimit(DIAGRAM_SVG_CACHE_MAX_ENTRIES);
  }

  public async getOrWriteSvgFileAsync(svg: string, theme: string): Promise<string | null> {
    if (svg.trim().length === 0 || this.diagramsDir.length === 0) {
      return null;
    }
    this.ensureDirExists(this.diagramsDir);
    const hash = diagramSvgCacheKey(svg, theme);
    const cachedPath = this.lru.get(hash);
    if (cachedPath !== null && this.fileExists(cachedPath)) {
      this.schedulePersistIndexAsync();
      return cachedPath;
    }
    const targetPath = `${this.diagramsDir}/${hash}.svg`;
    this.writeCounter += 1;
    const tmpName = `${hash}.svg.tmp.${this.writeCounter}`;
    const tmpPath = `${this.diagramsDir}/${tmpName}`;
    this.inFlightTmpNames.add(tmpName);
    try {
      const fd = await fileIo.open(
        tmpPath,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY
      );
      try {
        await writeAllUtf8BytesAsync(fd.fd, svg);
      } finally {
        await fileIo.close(fd.fd);
      }
      await fileIo.rename(tmpPath, targetPath);
      const evicted = this.lru.put(hash, targetPath);
      this.unlinkEntries(evicted);
      this.schedulePersistIndexAsync();
      return targetPath;
    } catch (err) {
      this.tryUnlink(tmpPath);
      orbitLogWarn('OrbitDiagramSvgCache', 'Failed to async-write SVG cache file', err as Object);
      return null;
    } finally {
      this.inFlightTmpNames.delete(tmpName);
    }
  }

  public getOrWriteSvgFile(svg: string, theme: string): string | null {
    if (svg.trim().length === 0 || this.diagramsDir.length === 0) {
      return null;
    }
    this.ensureDirExists(this.diagramsDir);
    const hash = diagramSvgCacheKey(svg, theme);
    const cachedPath = this.lru.get(hash);
    if (cachedPath !== null && this.fileExists(cachedPath)) {
      this.schedulePersistIndexAsync();
      return cachedPath;
    }
    const targetPath = `${this.diagramsDir}/${hash}.svg`;
    this.writeCounter += 1;
    const tmpName = `${hash}.svg.tmp.${this.writeCounter}`;
    const tmpPath = `${this.diagramsDir}/${tmpName}`;
    this.inFlightTmpNames.add(tmpName);
    try {
      const fd = fileIo.openSync(
        tmpPath,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY
      );
      try {
        writeAllUtf8BytesSync(fd.fd, svg);
      } finally {
        fileIo.closeSync(fd.fd);
      }
      fileIo.renameSync(tmpPath, targetPath);
      const evicted = this.lru.put(hash, targetPath);
      this.unlinkEntries(evicted);
      this.schedulePersistIndexAsync();
      return targetPath;
    } catch (err) {
      this.tryUnlink(tmpPath);
      orbitLogWarn('OrbitDiagramSvgCache', 'Failed to write SVG cache file', err as Object);
      return null;
    } finally {
      this.inFlightTmpNames.delete(tmpName);
    }
  }

  public invalidateEntry(svg: string, theme: string): void {
    const hash = diagramSvgCacheKey(svg, theme);
    const removedPath = this.lru.remove(hash);
    if (removedPath !== null) {
      this.tryUnlink(removedPath);
      this.schedulePersistIndexAsync();
    } else if (this.diagramsDir.length > 0) {
      this.tryUnlink(`${this.diagramsDir}/${hash}.svg`);
    }
  }

  public trimOnMemoryPressure(): void {
    if (this.diagramsDir.length > 0) {
      this.reconcileDirectoryWithLimit(DIAGRAM_SVG_CACHE_MEMORY_TRIM_TARGET);
      return;
    }
    const evicted = this.lru.trimTo(DIAGRAM_SVG_CACHE_MEMORY_TRIM_TARGET);
    this.unlinkEntries(evicted);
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

    const task: Promise<void> = (async (): Promise<void> => {
      let succeeded = false;
      try {
        const payload = JSON.stringify(this.lru.keysOldestFirst());
        const fd = await fileIo.open(
          tmpPath,
          fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY
        );
        try {
          await writeAllUtf8BytesAsync(fd.fd, payload);
        } finally {
          await fileIo.close(fd.fd);
        }
        await fileIo.rename(tmpPath, idxPath);
        succeeded = true;
        this.indexRetryFailures = 0;
        if (this.indexWriteEpoch === attemptEpoch) {
          this.indexDirty = false;
        }
      } catch (_err) {
        this.tryUnlink(tmpPath);
        // Keep `indexDirty = true` on transient write failure so a subsequent explicit
        // `flushIndexNowAsync()` or bounded backoff retry persists the index (Nit 2 / R3-09).
        this.indexDirty = true;
        this.indexRetryFailures += 1;
      } finally {
        this.inFlightTmpNames.delete(tmpName);
        this.inFlightIndexFlush = null;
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

    this.inFlightIndexFlush = task;
    await task;
  }

  private indexFilePath(): string {
    return `${this.diagramsDir}/index.json`;
  }

  private readIndexKeysSync(): string[] {
    if (this.diagramsDir.length === 0) {
      return [];
    }
    const idxPath = this.indexFilePath();
    if (!this.fileExists(idxPath)) {
      return [];
    }
    try {
      const raw = fileIo.readTextSync(idxPath);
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

  private reconcileDirectoryWithLimit(maxEntries: number): void {
    if (this.diagramsDir.length === 0) {
      return;
    }
    let diskNames: string[] = [];
    try {
      diskNames = fileIo.listFileSync(this.diagramsDir);
    } catch (_err) {
      return;
    }
    const currentKeys = this.lru.size() > 0 ? this.lru.keysOldestFirst() : this.readIndexKeysSync();
    const plan = reconcileDiskSvgFiles(currentKeys, diskNames, maxEntries, this.inFlightTmpNames);
    for (let i = 0; i < plan.evictFilenames.length; i++) {
      this.tryUnlink(`${this.diagramsDir}/${plan.evictFilenames[i]}`);
    }
    this.lru.trimTo(0);
    for (let i = 0; i < plan.keptKeysOldestFirst.length; i++) {
      const key = plan.keptKeysOldestFirst[i];
      this.lru.put(key, `${this.diagramsDir}/${key}.svg`);
    }
    this.schedulePersistIndexAsync();
  }

  private ensureDirExists(dirPath: string): void {
    try {
      if (!fileIo.accessSync(dirPath)) {
        fileIo.mkdirSync(dirPath);
      }
    } catch (_err) {
      try {
        fileIo.mkdirSync(dirPath);
      } catch (_mkdirErr) {
        // Ignore if already created concurrently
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

  private unlinkEntries(entries: DiagramCacheEntry[]): void {
    for (let i = 0; i < entries.length; i++) {
      this.tryUnlink(entries[i].filePath);
    }
  }

  private tryUnlink(path: string): void {
    try {
      if (fileIo.accessSync(path)) {
        fileIo.unlinkSync(path);
      }
    } catch (_err) {
      // Ignore cleanup race
    }
  }
}
