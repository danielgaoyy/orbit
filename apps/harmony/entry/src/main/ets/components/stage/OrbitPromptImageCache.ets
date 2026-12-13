import { util } from '@kit.ArkTS';
import { fileIo } from '@kit.CoreFileKit';
import { WorkspaceFileViewDto, nonBlankPath } from '../../model/OrbitTypes';
import { orbitRuntime } from '../../model/OrbitRuntime';

export type OrbitPromptImageFailureStatus = 'too_large' | 'not_image' | 'transient_error' | 'not_found';
export type OrbitPromptImageDetailStatus = 'ready' | OrbitPromptImageFailureStatus;

export interface OrbitPromptImageEntry {
  /** High-level status kept compatible with `'ready' | 'error'` callers and existing ohosTest suites. */
  status: 'ready' | 'error';
  /** Granular status separating ready, oversized (`> 8 MiB` truncated), transient network errors, and missing files. */
  detailStatus: OrbitPromptImageDetailStatus;
  uri: string;
  resolvedPath: string;
  isLocalSeed: boolean;
}

export interface OrbitSentImagePreviewMeta {
  label: string;
  path: string | null;
  localUri: string | null;
}

interface OrbitRecentSentTurnImagesRecord {
  hostId: string;
  agentId: string | null;
  displayText: string;
  normalizedText: string;
  recordedAtMs: number;
  images: OrbitSentImagePreviewMeta[];
}

interface OrbitCachedPromptImageRecord {
  entry: OrbitPromptImageEntry;
  estimatedBytes: number;
  expiresAtMs: number;
}

interface OrbitDiskImageRecord {
  filePath: string;
  keyHash: string;
  sizeBytes: number;
  resolvedPath: string;
}

interface OrbitDiskScanItem {
  filePath: string;
  keyHash: string;
  sizeBytes: number;
  mtime: number;
}

export type OrbitPromptImageReader = (
  hostId: string,
  cwd: string,
  path: string
) => Promise<WorkspaceFileViewDto | null>;

const MAX_CACHE_ENTRIES: number = 64;
/**
 * In-memory UTF-16 byte cap (used mainly for `data:` URI fallback when disk cache is uninitialized).
 * Sized at `24 MiB` so up to an `8 MiB` binary image (`~10.67M` base64 chars ≈ `21.33 MiB` UTF-16)
 * remains cacheable instead of silently dropping out of the LRU.
 */
export const PROMPT_IMAGE_CACHE_MAX_BYTES: number = 24 * 1024 * 1024;
export const PROMPT_IMAGE_DISK_CACHE_MAX_BYTES: number = 48 * 1024 * 1024;
export const PROMPT_IMAGE_DISK_CACHE_MAX_FILES: number = 64;
export const RECENT_SENT_TURN_TTL_MS: number = 120 * 1000;
const DEFAULT_TRIM_MAX_BYTES: number = 2 * 1024 * 1024;
const ERROR_CACHE_TTL_MS: number = 30 * 1000;
const TRANSIENT_ERROR_CACHE_TTL_MS: number = 10 * 1000;
const ENTRY_OVERHEAD_BYTES: number = 128;
const MAX_RECENT_SENT_TURNS: number = 24;
const DISK_WRITE_CHUNK_BYTES: number = 256 * 1024;
const FILE_URI_PREFIX: string = 'file://';

const imageCache: Map<string, OrbitCachedPromptImageRecord> =
  new Map<string, OrbitCachedPromptImageRecord>();
let totalCachedBytes: number = 0;
const inflightLoads: Map<string, Promise<OrbitPromptImageEntry>> =
  new Map<string, Promise<OrbitPromptImageEntry>>();
const keyInvalidationEpochs: Map<string, number> = new Map<string, number>();
const recentSentTurns: OrbitRecentSentTurnImagesRecord[] = [];

let diskCacheDir: string = '';
let diskWriteCounter: number = 0;
let totalDiskBytes: number = 0;
let inFlightDiskInit: Promise<void> | null = null;
const diskLru: Map<string, OrbitDiskImageRecord> = new Map<string, OrbitDiskImageRecord>();
const diskLruByKeyHash: Map<string, string> = new Map<string, string>();
const inFlightDiskTmpNames: Set<string> = new Set<string>();
let sharedUtf8Encoder: util.TextEncoder | null = null;
let sharedBase64Helper: util.Base64Helper | null = null;

function isAsciiLetter(code: number): boolean {
  return (code >= 65 && code <= 90) || (code >= 97 && code <= 122);
}

function isAbsolutePromptImagePath(rawPath: string): boolean {
  if (rawPath.startsWith('/')) {
    return true;
  }
  if (rawPath.startsWith('~') && (rawPath.length === 1 || rawPath.charAt(1) === '/')) {
    return true;
  }
  if (rawPath.startsWith('\\\\')) {
    return true;
  }
  if (
    rawPath.length >= 3 &&
    isAsciiLetter(rawPath.charCodeAt(0)) &&
    rawPath.charAt(1) === ':' &&
    (rawPath.charAt(2) === '/' || rawPath.charAt(2) === '\\')
  ) {
    return true;
  }
  return false;
}

function normalizePromptPathForScope(rawPath: string): string {
  const clean: string = nonBlankPath(rawPath);
  if (clean.length === 0 || isAbsolutePromptImagePath(clean)) {
    return clean;
  }
  let rel: string = clean.replace(/\\/g, '/').replace(/\/{2,}/g, '/');
  while (rel.startsWith('./')) {
    rel = rel.substring(2);
  }
  return rel.trim();
}

function normalizeScopeCwd(cwd?: string): string {
  const cleanCwd: string = nonBlankPath(cwd);
  if (cleanCwd.length === 0) {
    return '~';
  }
  let normalized: string = cleanCwd;
  while (normalized.length > 1 && normalized.endsWith('/')) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  return normalized.length > 0 ? normalized : '~';
}

function normalizeLocalFilePath(localUriOrPath: string): string {
  const clean: string = localUriOrPath.trim();
  if (clean.length === 0) {
    return '';
  }
  return clean.startsWith(FILE_URI_PREFIX) ? clean.substring(FILE_URI_PREFIX.length) : clean;
}

function normalizePromptWhitespace(text: string): string {
  return text.trim().replace(/\s+/g, ' ');
}

function buildCacheKey(hostId: string, path: string, cwd?: string): string {
  const cleanHost: string = hostId.trim();
  const cleanPath: string = normalizePromptPathForScope(path);
  if (isAbsolutePromptImagePath(cleanPath)) {
    return `abs:${JSON.stringify([cleanHost, cleanPath])}`;
  }
  const scopeCwd: string = normalizeScopeCwd(cwd);
  return `rel:${JSON.stringify([cleanHost, scopeCwd, cleanPath])}`;
}

function getKeyEpoch(key: string): number {
  return keyInvalidationEpochs.get(key) ?? 0;
}

function bumpKeyEpoch(key: string): number {
  const next: number = getKeyEpoch(key) + 1;
  keyInvalidationEpochs.set(key, next);
  if (keyInvalidationEpochs.size > MAX_CACHE_ENTRIES * 4) {
    const oldest = keyInvalidationEpochs.keys().next();
    if (!oldest.done && oldest.value !== undefined && oldest.value !== key) {
      keyInvalidationEpochs.delete(oldest.value);
    }
  }
  return next;
}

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

function toHex8(word: number): string {
  return (word >>> 0).toString(16).padStart(8, '0');
}

function computeSha1Hex(input: string): string {
  const bytes: Uint8Array = utf8BytesOf(input);
  const byteLen: number = bytes.byteLength;
  const bitLen: number = byteLen * 8;
  const paddedLen: number = Math.ceil((byteLen + 9) / 64) * 64;
  const highBits: number = Math.floor(bitLen / 4294967296);
  const lowBits: number = bitLen >>> 0;
  const padded: Uint8Array = new Uint8Array(paddedLen);
  padded.set(bytes, 0);
  padded[byteLen] = 0x80;
  const tail: number = paddedLen - 8;
  padded[tail] = (highBits >>> 24) & 0xFF;
  padded[tail + 1] = (highBits >>> 16) & 0xFF;
  padded[tail + 2] = (highBits >>> 8) & 0xFF;
  padded[tail + 3] = highBits & 0xFF;
  padded[tail + 4] = (lowBits >>> 24) & 0xFF;
  padded[tail + 5] = (lowBits >>> 16) & 0xFF;
  padded[tail + 6] = (lowBits >>> 8) & 0xFF;
  padded[tail + 7] = lowBits & 0xFF;

  let h0: number = 0x67452301;
  let h1: number = 0xEFCDAB89;
  let h2: number = 0x98BADCFE;
  let h3: number = 0x10325476;
  let h4: number = 0xC3D2E1F0;
  const w: Uint32Array = new Uint32Array(80);

  for (let offset = 0; offset < paddedLen; offset += 64) {
    for (let i = 0; i < 16; i++) {
      const idx: number = offset + i * 4;
      w[i] = (
        ((padded[idx] << 24) |
          (padded[idx + 1] << 16) |
          (padded[idx + 2] << 8) |
          padded[idx + 3]) >>> 0
      );
    }
    for (let i = 16; i < 80; i++) {
      w[i] = rotl32(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
    }
    let a: number = h0;
    let b: number = h1;
    let c: number = h2;
    let d: number = h3;
    let e: number = h4;
    for (let i = 0; i < 80; i++) {
      let f: number = 0;
      let k: number = 0;
      if (i < 20) {
        f = (b & c) | ((~b) & d);
        k = 0x5A827999;
      } else if (i < 40) {
        f = b ^ c ^ d;
        k = 0x6ED9EBA1;
      } else if (i < 60) {
        f = (b & c) | (b & d) | (c & d);
        k = 0x8F1BBCDC;
      } else {
        f = b ^ c ^ d;
        k = 0xCA62C1D6;
      }
      const temp: number = (rotl32(a, 5) + f + e + k + w[i]) >>> 0;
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

  return `${toHex8(h0)}${toHex8(h1)}${toHex8(h2)}${toHex8(h3)}${toHex8(h4)}`;
}

function computeContentFingerprintHex(bytes: Uint8Array): string {
  const len: number = bytes.byteLength;
  const stride: number = Math.max(1, Math.floor(len / 4096));
  let h1: number = 0x811C9DC5;
  let h2: number = (len ^ 0x9E3779B9) >>> 0;
  for (let i = 0; i < len; i += stride) {
    const v: number = bytes[i];
    h1 = Math.imul(h1 ^ v, 0x01000193) >>> 0;
    h2 = Math.imul(h2 ^ ((v + i) & 0xFF), 0x85EBCA6B) >>> 0;
  }
  const tailStart: number = Math.max(0, len - 32);
  for (let i = tailStart; i < len; i++) {
    h1 = Math.imul(h1 ^ bytes[i], 0x01000193) >>> 0;
  }
  return `${toHex8(h1)}${toHex8(h2)}`;
}

function resolveWorkspaceImageMime(file: WorkspaceFileViewDto): string {
  if (file.mime_type !== null && file.mime_type.trim().length > 0) {
    return file.mime_type.trim();
  }
  return 'image/png';
}

function mimeTypeToExtension(rawMime: string): string {
  const semiIdx: number = rawMime.indexOf(';');
  const mime: string = (semiIdx >= 0 ? rawMime.substring(0, semiIdx) : rawMime).trim().toLowerCase();
  if (mime === 'image/png') {
    return 'png';
  }
  if (mime === 'image/jpeg' || mime === 'image/jpg') {
    return 'jpg';
  }
  if (mime === 'image/webp') {
    return 'webp';
  }
  if (mime === 'image/gif') {
    return 'gif';
  }
  if (mime === 'image/bmp') {
    return 'bmp';
  }
  if (mime === 'image/svg+xml') {
    return 'svg';
  }
  if (mime === 'image/heic') {
    return 'heic';
  }
  if (mime === 'image/heif') {
    return 'heif';
  }
  if (mime === 'image/avif') {
    return 'avif';
  }
  if (mime === 'image/x-icon' || mime === 'image/vnd.microsoft.icon') {
    return 'ico';
  }
  if (mime === 'image/tiff') {
    return 'tiff';
  }
  return 'png';
}

function extractKeyHashFromDiskName(fileName: string): string {
  const underscoreIdx: number = fileName.indexOf('_');
  if (underscoreIdx > 0) {
    return fileName.substring(0, underscoreIdx);
  }
  const dotIdx: number = fileName.indexOf('.');
  return dotIdx > 0 ? fileName.substring(0, dotIdx) : fileName;
}

async function tryUnlinkAsync(path: string): Promise<void> {
  try {
    if (await fileIo.access(path)) {
      await fileIo.unlink(path);
    }
  } catch (_err) {
    // Best-effort cache file cleanup.
  }
}

async function fileExistsAsync(path: string): Promise<boolean> {
  try {
    return await fileIo.access(path);
  } catch (_err) {
    return false;
  }
}

async function ensureDirExistsAsync(dirPath: string): Promise<void> {
  try {
    const exists: boolean = await fileIo.access(dirPath);
    if (!exists) {
      await fileIo.mkdir(dirPath);
    }
  } catch (_err) {
    try {
      await fileIo.mkdir(dirPath);
    } catch (_mkErr) {
      const existsAfter: boolean = await fileExistsAsync(dirPath);
      if (!existsAfter) {
        throw _mkErr as Error;
      }
    }
  }
}

async function writeAllBytesAsync(fd: number, bytes: Uint8Array): Promise<void> {
  const totalBytes: number = bytes.byteLength;
  let writtenTotal: number = 0;
  const canPassWholeBuffer: boolean =
    bytes.buffer instanceof ArrayBuffer &&
    bytes.byteOffset === 0 &&
    bytes.byteLength === bytes.buffer.byteLength &&
    totalBytes <= DISK_WRITE_CHUNK_BYTES;
  while (writtenTotal < totalBytes) {
    const remaining: number = totalBytes - writtenTotal;
    const chunkLen: number = Math.min(remaining, DISK_WRITE_CHUNK_BYTES);
    const chunk: ArrayBuffer = (canPassWholeBuffer && writtenTotal === 0)
      ? (bytes.buffer as ArrayBuffer)
      : (bytes.buffer.slice(
          bytes.byteOffset + writtenTotal,
          bytes.byteOffset + writtenTotal + chunkLen
        ) as ArrayBuffer);
    let written: number = 0;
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

async function decodeBase64ImageBytesAsync(rawBase64: string): Promise<Uint8Array | null> {
  const trimmed: string = rawBase64.trim();
  if (trimmed.length === 0) {
    return null;
  }
  const clean: string = (trimmed.indexOf('\n') >= 0 || trimmed.indexOf('\r') >= 0)
    ? trimmed.replace(/[\r\n\s]+/g, '')
    : trimmed;
  if (clean.length === 0) {
    return null;
  }
  try {
    if (sharedBase64Helper === null) {
      sharedBase64Helper = new util.Base64Helper();
    }
    const bytes: Uint8Array = await sharedBase64Helper.decode(clean);
    return bytes.byteLength > 0 ? bytes : null;
  } catch (_err) {
    return null;
  }
}

function removeInMemoryEntriesReferencingDiskPath(diskPath: string): void {
  const targetUri: string = `${FILE_URI_PREFIX}${diskPath}`;
  const staleKeys: string[] = [];
  imageCache.forEach((rec: OrbitCachedPromptImageRecord, key: string): void => {
    if (rec.entry.uri === targetUri || normalizeLocalFilePath(rec.entry.uri) === diskPath) {
      staleKeys.push(key);
    }
  });
  for (let i = 0; i < staleKeys.length; i++) {
    deleteCachedKey(staleKeys[i]);
  }
}

function removeDiskRecord(filePath: string): OrbitDiskImageRecord | undefined {
  const existing: OrbitDiskImageRecord | undefined = diskLru.get(filePath);
  if (existing !== undefined) {
    diskLru.delete(filePath);
    totalDiskBytes = Math.max(0, totalDiskBytes - existing.sizeBytes);
    if (diskLruByKeyHash.get(existing.keyHash) === filePath) {
      diskLruByKeyHash.delete(existing.keyHash);
    }
  }
  return existing;
}

function removeDiskEntryForCacheKey(cacheKey: string): void {
  if (diskCacheDir.length === 0 && diskLruByKeyHash.size === 0) {
    return;
  }
  const keyHash: string = computeSha1Hex(cacheKey);
  const filePath: string | undefined = diskLruByKeyHash.get(keyHash);
  if (filePath !== undefined) {
    removeDiskRecord(filePath);
    void tryUnlinkAsync(filePath);
  }
}

function collectDiskEvictions(): string[] {
  const evictedPaths: string[] = [];
  while (
    (diskLru.size > PROMPT_IMAGE_DISK_CACHE_MAX_FILES ||
      totalDiskBytes > PROMPT_IMAGE_DISK_CACHE_MAX_BYTES) &&
    diskLru.size > 1
  ) {
    const iter = diskLru.keys().next();
    if (iter.done || iter.value === undefined) {
      break;
    }
    const oldestPath: string = iter.value;
    removeDiskRecord(oldestPath);
    removeInMemoryEntriesReferencingDiskPath(oldestPath);
    evictedPaths.push(oldestPath);
  }
  return evictedPaths;
}

function touchDiskRecord(filePath: string): OrbitDiskImageRecord | undefined {
  const rec: OrbitDiskImageRecord | undefined = diskLru.get(filePath);
  if (rec === undefined) {
    return undefined;
  }
  diskLru.delete(filePath);
  diskLru.set(filePath, rec);
  return rec;
}

/**
 * Initializes the bounded on-disk prompt image LRU (`<cacheDir>/prompt-images/`,
 * `48 MiB` / `64` files). Safe to call repeatedly; no-ops gracefully if filesystem access fails.
 */
export function initPromptImageDiskCache(cacheDir: string): void {
  let cleanBase: string = cacheDir.trim();
  while (cleanBase.length > 1 && cleanBase.endsWith('/')) {
    cleanBase = cleanBase.substring(0, cleanBase.length - 1);
  }
  if (cleanBase.length === 0) {
    return;
  }
  const targetDir: string = `${cleanBase}/prompt-images`;
  if (diskCacheDir === targetDir) {
    return;
  }
  diskCacheDir = targetDir;
  diskLru.clear();
  diskLruByKeyHash.clear();
  totalDiskBytes = 0;

  let finished = false;
  let initTask: Promise<void> | null = null;
  initTask = (async (): Promise<void> => {
    try {
      await ensureDirExistsAsync(targetDir);
      if (diskCacheDir !== targetDir) {
        return;
      }
      let names: string[] = [];
      try {
        names = await fileIo.listFile(targetDir);
      } catch (_err) {
        return;
      }
      if (diskCacheDir !== targetDir) {
        return;
      }

      const scanned: OrbitDiskScanItem[] = [];
      const tmpPathsToUnlink: string[] = [];
      const statCandidates: string[] = [];
      for (let i = 0; i < names.length; i++) {
        const name: string = names[i];
        const fullPath: string = `${targetDir}/${name}`;
        if (name.indexOf('.tmp.') >= 0 || name.endsWith('.tmp')) {
          if (!inFlightDiskTmpNames.has(name)) {
            tmpPathsToUnlink.push(fullPath);
          }
          continue;
        }
        statCandidates.push(name);
      }

      for (let i = 0; i < tmpPathsToUnlink.length; i++) {
        void tryUnlinkAsync(tmpPathsToUnlink[i]);
      }

      const STAT_BATCH_SIZE: number = 8;
      for (let start = 0; start < statCandidates.length; start += STAT_BATCH_SIZE) {
        if (diskCacheDir !== targetDir) {
          return;
        }
        const batchEnd = Math.min(statCandidates.length, start + STAT_BATCH_SIZE);
        const batchPromises: Promise<OrbitDiskScanItem | null>[] = [];
        for (let i = start; i < batchEnd; i++) {
          const name: string = statCandidates[i];
          const fullPath: string = `${targetDir}/${name}`;
          batchPromises.push(
            fileIo.stat(fullPath).then((st: fileIo.Stat): OrbitDiskScanItem => {
              const sizeBytes: number = Number.isFinite(st.size) && st.size >= 0 ? st.size : 0;
              const mtime: number = Number.isFinite(st.mtime) ? st.mtime : 0;
              return {
                filePath: fullPath,
                keyHash: extractKeyHashFromDiskName(name),
                sizeBytes: sizeBytes,
                mtime: mtime
              };
            }).catch((): OrbitDiskScanItem | null => null)
          );
        }
        const results = await Promise.all(batchPromises);
        for (let i = 0; i < results.length; i++) {
          const item = results[i];
          if (item !== null) {
            scanned.push(item);
          }
        }
      }

      if (diskCacheDir !== targetDir) {
        return;
      }

      scanned.sort((a: OrbitDiskScanItem, b: OrbitDiskScanItem): number => a.mtime - b.mtime);

      for (let i = 0; i < scanned.length; i++) {
        const item: OrbitDiskScanItem = scanned[i];
        const prevPath: string | undefined = diskLruByKeyHash.get(item.keyHash);
        if (prevPath !== undefined && prevPath !== item.filePath) {
          removeDiskRecord(prevPath);
          void tryUnlinkAsync(prevPath);
        }
        if (!diskLru.has(item.filePath)) {
          diskLru.set(item.filePath, {
            filePath: item.filePath,
            keyHash: item.keyHash,
            sizeBytes: item.sizeBytes,
            resolvedPath: ''
          });
          diskLruByKeyHash.set(item.keyHash, item.filePath);
          totalDiskBytes += item.sizeBytes;
        }
      }

      const evicted: string[] = collectDiskEvictions();
      for (let i = 0; i < evicted.length; i++) {
        void tryUnlinkAsync(evicted[i]);
      }
    } catch (_initErr) {
      // Best-effort async startup disk scan; fallback data URI remains operational.
    } finally {
      finished = true;
      if (initTask !== null && inFlightDiskInit === initTask) {
        inFlightDiskInit = null;
      }
    }
  })();
  if (!finished) {
    inFlightDiskInit = initTask;
  }
}

async function writePromptImageToDiskAsync(
  cacheKey: string,
  base64Content: string,
  mimeType: string,
  resolvedPath: string
): Promise<string | null> {
  if (inFlightDiskInit !== null) {
    await inFlightDiskInit;
  }
  const activeDir: string = diskCacheDir;
  if (activeDir.length === 0) {
    return null;
  }
  const bytes: Uint8Array | null = await decodeBase64ImageBytesAsync(base64Content);
  if (bytes === null || bytes.byteLength > PROMPT_IMAGE_DISK_CACHE_MAX_BYTES) {
    return null;
  }
  const keyHash: string = computeSha1Hex(cacheKey);
  const sig: string = computeContentFingerprintHex(bytes);
  const ext: string = mimeTypeToExtension(mimeType);
  const fileName: string = `${keyHash}_${sig}.${ext}`;
  const targetPath: string = `${activeDir}/${fileName}`;

  diskWriteCounter += 1;
  const tmpName: string = `${fileName}.tmp.${diskWriteCounter}`;
  const tmpPath: string = `${activeDir}/${tmpName}`;
  inFlightDiskTmpNames.add(tmpName);

  try {
    await ensureDirExistsAsync(activeDir);
    const fd: fileIo.File = await fileIo.open(
      tmpPath,
      fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY
    );
    try {
      await writeAllBytesAsync(fd.fd, bytes);
    } finally {
      await fileIo.close(fd.fd);
    }
    if (diskCacheDir !== activeDir) {
      await tryUnlinkAsync(tmpPath);
      return null;
    }
    await fileIo.rename(tmpPath, targetPath);

    const prevForKey: string | undefined = diskLruByKeyHash.get(keyHash);
    if (prevForKey !== undefined && prevForKey !== targetPath) {
      removeDiskRecord(prevForKey);
      removeInMemoryEntriesReferencingDiskPath(prevForKey);
      void tryUnlinkAsync(prevForKey);
    }
    removeDiskRecord(targetPath);
    diskLru.set(targetPath, {
      filePath: targetPath,
      keyHash: keyHash,
      sizeBytes: bytes.byteLength,
      resolvedPath: resolvedPath
    });
    diskLruByKeyHash.set(keyHash, targetPath);
    totalDiskBytes += bytes.byteLength;

    const evicted: string[] = collectDiskEvictions();
    for (let i = 0; i < evicted.length; i++) {
      void tryUnlinkAsync(evicted[i]);
    }
    return `${FILE_URI_PREFIX}${targetPath}`;
  } catch (_err) {
    await tryUnlinkAsync(tmpPath);
    return null;
  } finally {
    inFlightDiskTmpNames.delete(tmpName);
  }
}

async function lookupDiskCachedPromptImageAsync(
  cacheKey: string,
  fallbackPath: string,
  precomputedKeyHash?: string
): Promise<OrbitPromptImageEntry | null> {
  if (inFlightDiskInit !== null) {
    await inFlightDiskInit;
  }
  if (diskCacheDir.length === 0) {
    return null;
  }
  const keyHash: string = precomputedKeyHash !== undefined ? precomputedKeyHash : computeSha1Hex(cacheKey);
  const filePath: string | undefined = diskLruByKeyHash.get(keyHash);
  if (filePath === undefined) {
    return null;
  }
  const exists: boolean = await fileExistsAsync(filePath);
  if (!exists) {
    removeDiskRecord(filePath);
    return null;
  }
  const rec: OrbitDiskImageRecord | undefined = touchDiskRecord(filePath);
  const resolved: string = (rec !== undefined && rec.resolvedPath.length > 0)
    ? rec.resolvedPath
    : fallbackPath;
  return {
    status: 'ready',
    detailStatus: 'ready',
    uri: `${FILE_URI_PREFIX}${filePath}`,
    resolvedPath: resolved,
    isLocalSeed: false
  };
}

function estimateEntryBytes(entry: OrbitPromptImageEntry): number {
  return (entry.uri.length + entry.resolvedPath.length) * 2 + ENTRY_OVERHEAD_BYTES;
}

function deleteCachedKey(key: string): void {
  const prev: OrbitCachedPromptImageRecord | undefined = imageCache.get(key);
  if (prev !== undefined) {
    imageCache.delete(key);
    totalCachedBytes = Math.max(0, totalCachedBytes - prev.estimatedBytes);
  }
}

function pruneExpiredEntries(nowMs: number): void {
  const expired: string[] = [];
  imageCache.forEach((rec: OrbitCachedPromptImageRecord, key: string): void => {
    if (rec.expiresAtMs > 0 && nowMs >= rec.expiresAtMs) {
      expired.push(key);
    }
  });
  for (let i = 0; i < expired.length; i++) {
    deleteCachedKey(expired[i]);
  }
}

function pruneExpiredRecentSentTurns(nowMs: number): void {
  let writeIdx: number = 0;
  for (let i = 0; i < recentSentTurns.length; i++) {
    const rec: OrbitRecentSentTurnImagesRecord = recentSentTurns[i];
    if (nowMs - rec.recordedAtMs <= RECENT_SENT_TURN_TTL_MS) {
      if (writeIdx !== i) {
        recentSentTurns[writeIdx] = rec;
      }
      writeIdx += 1;
    }
  }
  if (writeIdx < recentSentTurns.length) {
    recentSentTurns.length = writeIdx;
  }
}

function evictOldestUntil(maxBytes: number, maxEntries: number): void {
  while (imageCache.size > maxEntries || totalCachedBytes > maxBytes) {
    const iter = imageCache.keys().next();
    if (iter.done || iter.value === undefined) {
      break;
    }
    deleteCachedKey(iter.value);
  }
}

function setCachedEntry(
  key: string,
  entry: OrbitPromptImageEntry,
  expiresAtMs: number = 0
): void {
  const bytes: number = estimateEntryBytes(entry);
  deleteCachedKey(key);
  if (entry.status === 'ready' && bytes > PROMPT_IMAGE_CACHE_MAX_BYTES) {
    // Return oversized fallback data URIs directly without evicting the entire LRU cache.
    return;
  }
  const record: OrbitCachedPromptImageRecord = {
    entry: entry,
    estimatedBytes: bytes,
    expiresAtMs: expiresAtMs
  };
  imageCache.set(key, record);
  totalCachedBytes += bytes;

  if (imageCache.size > MAX_CACHE_ENTRIES || totalCachedBytes > PROMPT_IMAGE_CACHE_MAX_BYTES) {
    pruneExpiredEntries(Date.now());
    evictOldestUntil(PROMPT_IMAGE_CACHE_MAX_BYTES, MAX_CACHE_ENTRIES);
  }
}

/**
 * Returns `true` when `localPath` (raw filesystem path or `file://` URI) is still referenced by
 * any active prompt image cache entry, recent-sent turn preview within TTL, or disk LRU file.
 * Used by staged-attachment temp preview cleanup to avoid unlinking live seeded thumbnails.
 */
export function isPromptImageTempPathReferenced(localPath: string): boolean {
  const target: string = normalizeLocalFilePath(localPath);
  if (target.length === 0) {
    return false;
  }
  if (diskLru.has(target)) {
    return true;
  }
  const nowMs: number = Date.now();
  let foundInCache: boolean = false;
  imageCache.forEach((rec: OrbitCachedPromptImageRecord): void => {
    if (foundInCache) {
      return;
    }
    if (rec.expiresAtMs > 0 && nowMs >= rec.expiresAtMs) {
      return;
    }
    if (rec.entry.status === 'ready' && normalizeLocalFilePath(rec.entry.uri) === target) {
      foundInCache = true;
    }
  });
  if (foundInCache) {
    return true;
  }
  pruneExpiredRecentSentTurns(nowMs);
  for (let i = 0; i < recentSentTurns.length; i++) {
    const imgs: OrbitSentImagePreviewMeta[] = recentSentTurns[i].images;
    for (let j = 0; j < imgs.length; j++) {
      const localUri: string | null = imgs[j].localUri;
      if (localUri !== null && normalizeLocalFilePath(localUri) === target) {
        return true;
      }
    }
  }
  return false;
}

/**
 * Evicts expired error entries and oldest LRU prompt images until total estimated in-memory
 * UTF-16 bytes fit within `maxBytes` (default `2 MiB`) and entry count fits within `maxEntries`.
 * Passing `0` (e.g. on `MEMORY_LEVEL_CRITICAL`) flushes all in-memory cache entries cleanly.
 */
export function trimPromptImageCache(
  maxBytes: number = DEFAULT_TRIM_MAX_BYTES,
  maxEntries: number = MAX_CACHE_ENTRIES
): void {
  const safeBytes: number = Number.isFinite(maxBytes) ? Math.max(0, Math.floor(maxBytes)) : 0;
  const safeEntries: number = Number.isFinite(maxEntries) ? Math.max(0, Math.floor(maxEntries)) : 0;
  const nowMs: number = Date.now();
  pruneExpiredRecentSentTurns(nowMs);
  if (safeBytes === 0 || safeEntries === 0) {
    imageCache.clear();
    totalCachedBytes = 0;
    return;
  }
  pruneExpiredEntries(nowMs);
  evictOldestUntil(safeBytes, safeEntries);
}

export function resolveWorkspaceImageDataUri(file: WorkspaceFileViewDto | null): string {
  if (file === null || file.content_kind !== 'image' || file.truncated || file.content.length === 0) {
    return '';
  }
  const mime: string = resolveWorkspaceImageMime(file);
  return `data:${mime};base64,${file.content}`;
}

export function seedPromptImagePreview(
  hostId: string,
  path: string,
  uri: string,
  isLocalSeed: boolean = true,
  cwd?: string
): void {
  const cleanHost: string = hostId.trim();
  const cleanPath: string = normalizePromptPathForScope(path);
  const cleanUri: string = nonBlankPath(uri);
  if (cleanHost.length === 0 || cleanPath.length === 0 || cleanUri.length === 0) {
    return;
  }
  const key: string = buildCacheKey(cleanHost, cleanPath, cwd);
  setCachedEntry(key, {
    status: 'ready',
    detailStatus: 'ready',
    uri: cleanUri,
    resolvedPath: cleanPath,
    isLocalSeed: isLocalSeed
  });
}

export function invalidatePromptImageCacheEntry(
  hostId: string,
  path: string,
  cwd?: string
): void {
  const cleanHost: string = hostId.trim();
  const cleanPath: string = normalizePromptPathForScope(path);
  if (cleanHost.length === 0 || cleanPath.length === 0) {
    return;
  }
  const key: string = buildCacheKey(cleanHost, cleanPath, cwd);
  bumpKeyEpoch(key);
  inflightLoads.delete(key);
  deleteCachedKey(key);
  removeDiskEntryForCacheKey(key);
}

/**
 * Replaces a corrupt/undecodable cached image payload with an error record (and unlinks any
 * backing disk cache entry) so scrolling back avoids `ready -> onError -> fallback` flicker
 * until the TTL expires or the user explicitly taps retry.
 */
export function markPromptImageCacheError(
  hostId: string,
  path: string,
  cwd?: string,
  ttlMs: number = ERROR_CACHE_TTL_MS,
  detailStatus: OrbitPromptImageFailureStatus = 'not_found'
): void {
  const cleanHost: string = hostId.trim();
  const cleanPath: string = normalizePromptPathForScope(path);
  if (cleanHost.length === 0 || cleanPath.length === 0) {
    return;
  }
  const key: string = buildCacheKey(cleanHost, cleanPath, cwd);
  bumpKeyEpoch(key);
  inflightLoads.delete(key);
  removeDiskEntryForCacheKey(key);
  const safeTtl: number = Number.isFinite(ttlMs) ? Math.max(1000, Math.floor(ttlMs)) : ERROR_CACHE_TTL_MS;
  const expiresAtMs: number = detailStatus === 'too_large' ? 0 : Date.now() + safeTtl;
  setCachedEntry(
    key,
    {
      status: 'error',
      detailStatus: detailStatus,
      uri: '',
      resolvedPath: cleanPath,
      isLocalSeed: false
    },
    expiresAtMs
  );
}

export function recordRecentSentTurnImages(
  hostId: string,
  agentId: string | null,
  displayText: string,
  images: OrbitSentImagePreviewMeta[],
  cwd?: string
): void {
  const cleanHost: string = hostId.trim();
  if (cleanHost.length === 0 || images.length === 0) {
    return;
  }
  const nowMs: number = Date.now();
  pruneExpiredRecentSentTurns(nowMs);
  const normalizedImages: OrbitSentImagePreviewMeta[] = [];
  for (let i = 0; i < images.length; i++) {
    const img: OrbitSentImagePreviewMeta = images[i];
    const rawPath: string = img.path !== null ? normalizePromptPathForScope(img.path) : '';
    const rawUri: string = nonBlankPath(img.localUri);
    const cleanPath: string | null = rawPath.length > 0 ? rawPath : null;
    const cleanUri: string | null = rawUri.length > 0 ? rawUri : null;
    normalizedImages.push({
      label: img.label.trim(),
      path: cleanPath,
      localUri: cleanUri
    });
    if (cleanPath !== null && cleanUri !== null) {
      seedPromptImagePreview(cleanHost, cleanPath, cleanUri, true, cwd);
    }
  }
  const trimmedDisplayText: string = displayText.trim();
  recentSentTurns.unshift({
    hostId: cleanHost,
    agentId: agentId !== null && agentId.trim().length > 0 ? agentId.trim() : null,
    displayText: trimmedDisplayText,
    normalizedText: normalizePromptWhitespace(trimmedDisplayText),
    recordedAtMs: nowMs,
    images: normalizedImages
  });
  if (recentSentTurns.length > MAX_RECENT_SENT_TURNS) {
    recentSentTurns.length = MAX_RECENT_SENT_TURNS;
  }
}

export function lookupRecentSentTurnImage(
  hostId: string,
  agentId: string | null,
  displayText: string,
  imageIndex: number,
  label: string
): OrbitSentImagePreviewMeta | null {
  const cleanHost: string = hostId.trim();
  const cleanText: string = displayText.trim();
  const normalizedCleanText: string = normalizePromptWhitespace(cleanText);
  const cleanLabel: string = label.trim();
  const cleanAgent: string | null = agentId !== null && agentId.trim().length > 0 ? agentId.trim() : null;
  if (cleanHost.length === 0 || cleanLabel.length === 0) {
    return null;
  }

  pruneExpiredRecentSentTurns(Date.now());

  const findInRecord = (rec: OrbitRecentSentTurnImagesRecord): OrbitSentImagePreviewMeta | null => {
    const hasAtIndex: boolean = imageIndex >= 0 && imageIndex < rec.images.length;
    if (hasAtIndex && rec.images[imageIndex].label === cleanLabel) {
      return rec.images[imageIndex];
    }
    for (let i = 0; i < rec.images.length; i++) {
      if (rec.images[i].label === cleanLabel) {
        return rec.images[i];
      }
    }
    if (hasAtIndex) {
      return rec.images[imageIndex];
    }
    return null;
  };

  // Pass 1: exact (hostId, agentId, displayText) match — strictly isolates draft (`null`) from active agents.
  for (let i = 0; i < recentSentTurns.length; i++) {
    const rec: OrbitRecentSentTurnImagesRecord = recentSentTurns[i];
    if (rec.hostId !== cleanHost || rec.agentId !== cleanAgent || rec.displayText !== cleanText) {
      continue;
    }
    const hit: OrbitSentImagePreviewMeta | null = findInRecord(rec);
    if (hit !== null) {
      return hit;
    }
  }

  // Pass 2: whitespace-normalized fallback for the exact same (hostId, agentId) within TTL.
  // Never ignores `displayText` and never matches `rec.agentId === null` across an active agent.
  for (let i = 0; i < recentSentTurns.length; i++) {
    const rec: OrbitRecentSentTurnImagesRecord = recentSentTurns[i];
    if (
      rec.hostId !== cleanHost ||
      rec.agentId !== cleanAgent ||
      rec.normalizedText !== normalizedCleanText
    ) {
      continue;
    }
    if (imageIndex >= 0 && imageIndex < rec.images.length && rec.images[imageIndex].label === cleanLabel) {
      return rec.images[imageIndex];
    }
  }
  return null;
}

export function getCachedPromptImage(
  hostId: string,
  path: string,
  cwd?: string
): OrbitPromptImageEntry | null {
  const cleanHost: string = hostId.trim();
  const cleanPath: string = normalizePromptPathForScope(path);
  if (cleanHost.length === 0 || cleanPath.length === 0) {
    return null;
  }
  const key: string = buildCacheKey(cleanHost, cleanPath, cwd);
  const existing: OrbitCachedPromptImageRecord | undefined = imageCache.get(key);
  if (existing === undefined) {
    return null;
  }
  if (existing.expiresAtMs > 0 && Date.now() >= existing.expiresAtMs) {
    deleteCachedKey(key);
    return null;
  }
  // Refresh LRU recency without altering `totalCachedBytes`.
  imageCache.delete(key);
  imageCache.set(key, existing);
  return existing.entry;
}

export async function loadPromptImage(
  hostId: string,
  cwd: string,
  path: string,
  reader?: OrbitPromptImageReader
): Promise<OrbitPromptImageEntry> {
  const cleanHost: string = hostId.trim();
  const cleanPath: string = normalizePromptPathForScope(path);
  const cleanCwd: string = normalizeScopeCwd(cwd);
  if (cleanHost.length === 0 || cleanPath.length === 0) {
    return {
      status: 'error',
      detailStatus: 'not_found',
      uri: '',
      resolvedPath: cleanPath,
      isLocalSeed: false
    };
  }

  const cached: OrbitPromptImageEntry | null = getCachedPromptImage(cleanHost, cleanPath, cleanCwd);
  if (cached !== null) {
    return cached;
  }

  const key: string = buildCacheKey(cleanHost, cleanPath, cleanCwd);
  const existingFlight: Promise<OrbitPromptImageEntry> | undefined = inflightLoads.get(key);
  if (existingFlight !== undefined) {
    return existingFlight;
  }

  const readFile: OrbitPromptImageReader = reader !== undefined
    ? reader
    : (h: string, c: string, p: string): Promise<WorkspaceFileViewDto | null> =>
      orbitRuntime().readScopedWorkspaceFile(h, c, p, true);
  const startEpoch: number = getKeyEpoch(key);

  let loadPromise: Promise<OrbitPromptImageEntry> | undefined = undefined;
  const runLoad = async (): Promise<OrbitPromptImageEntry> => {
    try {
      if (inFlightDiskInit !== null) {
        await inFlightDiskInit;
      }
      if (diskCacheDir.length > 0) {
        const keyHash: string = computeSha1Hex(key);
        if (diskLruByKeyHash.has(keyHash)) {
          const diskHit: OrbitPromptImageEntry | null = await lookupDiskCachedPromptImageAsync(key, cleanPath, keyHash);
          if (diskHit !== null && getKeyEpoch(key) === startEpoch) {
            setCachedEntry(key, diskHit);
            return diskHit;
          }
        }
      }

      // Ultra-fast zero-Base64 loopback HTTP Range URL (backed by Rust disk cache -> zero double-fetch).
      if (reader === undefined) {
        const directMedia = orbitRuntime().resolveMediaUrl(cleanHost, cleanCwd, cleanPath);
        if (directMedia !== null && directMedia.url.length > 0) {
          const fastEntry: OrbitPromptImageEntry = {
            status: 'ready',
            detailStatus: 'ready',
            uri: directMedia.url,
            resolvedPath: cleanPath,
            isLocalSeed: false
          };
          if (getKeyEpoch(key) === startEpoch) {
            setCachedEntry(key, fastEntry);
          }
          return fastEntry;
        }
      }

      const file: WorkspaceFileViewDto | null = await readFile(cleanHost, cleanCwd, cleanPath);
      if (file !== null && file.truncated) {
        const resolvedTooLarge: string = nonBlankPath(file.resolved_path);
        const tooLargeEntry: OrbitPromptImageEntry = {
          status: 'error',
          detailStatus: 'too_large',
          uri: '',
          resolvedPath: resolvedTooLarge.length > 0 ? resolvedTooLarge : cleanPath,
          isLocalSeed: false
        };
        if (getKeyEpoch(key) === startEpoch) {
          // Non-retryable while file exceeds the daemon size cap.
          setCachedEntry(key, tooLargeEntry, 0);
        }
        return tooLargeEntry;
      }

      if (file !== null && file.content_kind === 'image' && file.content.length > 0) {
        const resolvedServerPath: string = nonBlankPath(file.resolved_path);
        const finalResolvedPath: string = resolvedServerPath.length > 0 ? resolvedServerPath : cleanPath;
        let diskUri: string | null = null;
        if (diskCacheDir.length > 0) {
          const mime: string = resolveWorkspaceImageMime(file);
          diskUri = await writePromptImageToDiskAsync(
            key,
            file.content,
            mime,
            finalResolvedPath
          );
        }
        const finalUri: string = diskUri !== null
          ? diskUri
          : resolveWorkspaceImageDataUri(file);
        if (finalUri.length > 0) {
          const entry: OrbitPromptImageEntry = {
            status: 'ready',
            detailStatus: 'ready',
            uri: finalUri,
            resolvedPath: finalResolvedPath,
            isLocalSeed: false
          };
          if (getKeyEpoch(key) === startEpoch) {
            setCachedEntry(key, entry);
          }
          return entry;
        }
      }

      if (file !== null && file.content_kind !== 'image') {
        const resolvedOther: string = nonBlankPath(file.resolved_path);
        const notImageEntry: OrbitPromptImageEntry = {
          status: 'error',
          detailStatus: 'not_image',
          uri: '',
          resolvedPath: resolvedOther.length > 0 ? resolvedOther : cleanPath,
          isLocalSeed: false
        };
        if (getKeyEpoch(key) === startEpoch) {
          setCachedEntry(key, notImageEntry, Date.now() + TRANSIENT_ERROR_CACHE_TTL_MS);
        }
        return notImageEntry;
      }

      const notFoundEntry: OrbitPromptImageEntry = {
        status: 'error',
        detailStatus: 'not_found',
        uri: '',
        resolvedPath: cleanPath,
        isLocalSeed: false
      };
      if (getKeyEpoch(key) === startEpoch) {
        setCachedEntry(key, notFoundEntry, Date.now() + ERROR_CACHE_TTL_MS);
      }
      return notFoundEntry;
    } catch (_err) {
      const transientEntry: OrbitPromptImageEntry = {
        status: 'error',
        detailStatus: 'transient_error',
        uri: '',
        resolvedPath: cleanPath,
        isLocalSeed: false
      };
      if (getKeyEpoch(key) === startEpoch) {
        setCachedEntry(key, transientEntry, Date.now() + TRANSIENT_ERROR_CACHE_TTL_MS);
      }
      return transientEntry;
    } finally {
      if (loadPromise !== undefined && inflightLoads.get(key) === loadPromise) {
        inflightLoads.delete(key);
      }
    }
  };
  loadPromise = runLoad();
  inflightLoads.set(key, loadPromise);
  return loadPromise;
}

export function clearPromptImageCacheForTests(): void {
  imageCache.clear();
  totalCachedBytes = 0;
  inflightLoads.clear();
  keyInvalidationEpochs.clear();
  recentSentTurns.length = 0;
  diskCacheDir = '';
  diskLru.clear();
  diskLruByKeyHash.clear();
  totalDiskBytes = 0;
  inFlightDiskTmpNames.clear();
}
