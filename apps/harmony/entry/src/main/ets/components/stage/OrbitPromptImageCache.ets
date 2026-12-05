import { WorkspaceFileViewDto, nonBlankPath } from '../../model/OrbitTypes';
import { orbitRuntime } from '../../model/OrbitRuntime';

export interface OrbitPromptImageEntry {
  status: 'ready' | 'error';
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
  images: OrbitSentImagePreviewMeta[];
}

interface OrbitCachedPromptImageRecord {
  entry: OrbitPromptImageEntry;
  estimatedBytes: number;
  expiresAtMs: number;
}

export type OrbitPromptImageReader = (
  hostId: string,
  cwd: string,
  path: string
) => Promise<WorkspaceFileViewDto | null>;

const MAX_CACHE_ENTRIES: number = 64;
export const PROMPT_IMAGE_CACHE_MAX_BYTES: number = 16 * 1024 * 1024;
const DEFAULT_TRIM_MAX_BYTES: number = 2 * 1024 * 1024;
const ERROR_CACHE_TTL_MS: number = 30 * 1000;
const TRANSIENT_ERROR_CACHE_TTL_MS: number = 10 * 1000;
const ENTRY_OVERHEAD_BYTES: number = 128;
const MAX_RECENT_SENT_TURNS: number = 24;

const imageCache: Map<string, OrbitCachedPromptImageRecord> =
  new Map<string, OrbitCachedPromptImageRecord>();
let totalCachedBytes: number = 0;
const inflightLoads: Map<string, Promise<OrbitPromptImageEntry>> =
  new Map<string, Promise<OrbitPromptImageEntry>>();
const recentSentTurns: OrbitRecentSentTurnImagesRecord[] = [];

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

function buildCacheKey(hostId: string, path: string, cwd?: string): string {
  const cleanHost: string = hostId.trim();
  const cleanPath: string = nonBlankPath(path);
  if (isAbsolutePromptImagePath(cleanPath)) {
    return `abs:${JSON.stringify([cleanHost, cleanPath])}`;
  }
  const cleanCwd: string = nonBlankPath(cwd);
  const scopeCwd: string = cleanCwd.length > 0 ? cleanCwd : '~';
  return `rel:${JSON.stringify([cleanHost, scopeCwd, cleanPath])}`;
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
    // Return oversized images directly without evicting the entire LRU cache or breaching budget.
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
 * Evicts expired error entries and oldest LRU prompt images until total estimated in-memory
 * UTF-16 bytes fit within `maxBytes` (default `2 MiB`; pass `0` to clear completely).
 * Exported for memory-pressure (`onMemoryLevel`) wiring.
 */
export function trimPromptImageCache(maxBytes: number = DEFAULT_TRIM_MAX_BYTES): void {
  const safeBudget: number = Number.isFinite(maxBytes) ? Math.max(0, Math.floor(maxBytes)) : 0;
  if (safeBudget === 0) {
    imageCache.clear();
    totalCachedBytes = 0;
    return;
  }
  pruneExpiredEntries(Date.now());
  evictOldestUntil(safeBudget, MAX_CACHE_ENTRIES);
}

export function resolveWorkspaceImageDataUri(file: WorkspaceFileViewDto | null): string {
  if (file === null || file.content_kind !== 'image' || file.truncated || file.content.length === 0) {
    return '';
  }
  const mime = (file.mime_type !== null && file.mime_type.trim().length > 0)
    ? file.mime_type.trim()
    : 'image/png';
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
  const cleanPath: string = nonBlankPath(path);
  const cleanUri: string = nonBlankPath(uri);
  if (cleanHost.length === 0 || cleanPath.length === 0 || cleanUri.length === 0) {
    return;
  }
  const key: string = buildCacheKey(cleanHost, cleanPath, cwd);
  setCachedEntry(key, {
    status: 'ready',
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
  const cleanPath: string = nonBlankPath(path);
  if (cleanHost.length === 0 || cleanPath.length === 0) {
    return;
  }
  const key: string = buildCacheKey(cleanHost, cleanPath, cwd);
  deleteCachedKey(key);
}

/**
 * Replaces a corrupt/undecodable cached image payload with a short-TTL error record so
 * decoded bytes are freed immediately and scrolling back avoids `ready -> onError -> fallback`
 * flicker until the TTL expires or the user explicitly taps retry.
 */
export function markPromptImageCacheError(
  hostId: string,
  path: string,
  cwd?: string,
  ttlMs: number = ERROR_CACHE_TTL_MS
): void {
  const cleanHost: string = hostId.trim();
  const cleanPath: string = nonBlankPath(path);
  if (cleanHost.length === 0 || cleanPath.length === 0) {
    return;
  }
  const key: string = buildCacheKey(cleanHost, cleanPath, cwd);
  const safeTtl: number = Number.isFinite(ttlMs) ? Math.max(1000, Math.floor(ttlMs)) : ERROR_CACHE_TTL_MS;
  setCachedEntry(
    key,
    {
      status: 'error',
      uri: '',
      resolvedPath: cleanPath,
      isLocalSeed: false
    },
    Date.now() + safeTtl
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
  const normalizedImages: OrbitSentImagePreviewMeta[] = [];
  for (let i = 0; i < images.length; i++) {
    const img = images[i];
    const rawPath: string = nonBlankPath(img.path);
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
  recentSentTurns.unshift({
    hostId: cleanHost,
    agentId: agentId !== null && agentId.trim().length > 0 ? agentId.trim() : null,
    displayText: displayText.trim(),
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
  const cleanLabel: string = label.trim();
  const cleanAgent: string | null = agentId !== null && agentId.trim().length > 0 ? agentId.trim() : null;
  if (cleanHost.length === 0 || cleanLabel.length === 0) {
    return null;
  }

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

  let draftMatch: OrbitSentImagePreviewMeta | null = null;
  for (let i = 0; i < recentSentTurns.length; i++) {
    const rec = recentSentTurns[i];
    if (rec.hostId !== cleanHost || rec.displayText !== cleanText) {
      continue;
    }
    const hit = findInRecord(rec);
    if (hit === null) {
      continue;
    }
    if (cleanAgent !== null && rec.agentId === cleanAgent) {
      return hit;
    }
    if (draftMatch === null && rec.agentId === null) {
      draftMatch = hit;
    }
  }
  if (draftMatch !== null) {
    return draftMatch;
  }

  // Fallback by agent + index/label in case server normalized whitespace in display_prompt
  for (let i = 0; i < recentSentTurns.length; i++) {
    const rec = recentSentTurns[i];
    if (rec.hostId !== cleanHost) {
      continue;
    }
    if (cleanAgent !== null && rec.agentId !== cleanAgent && rec.agentId !== null) {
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
  const cleanPath: string = nonBlankPath(path);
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
  const cleanPath: string = nonBlankPath(path);
  const rawCwd: string = nonBlankPath(cwd);
  const cleanCwd: string = rawCwd.length > 0 ? rawCwd : '~';
  if (cleanHost.length === 0 || cleanPath.length === 0) {
    return { status: 'error', uri: '', resolvedPath: cleanPath, isLocalSeed: false };
  }

  const cached = getCachedPromptImage(cleanHost, cleanPath, cleanCwd);
  if (cached !== null) {
    return cached;
  }

  const key: string = buildCacheKey(cleanHost, cleanPath, cleanCwd);
  const existingFlight = inflightLoads.get(key);
  if (existingFlight !== undefined) {
    return existingFlight;
  }

  const readFile: OrbitPromptImageReader = reader !== undefined
    ? reader
    : (h: string, c: string, p: string): Promise<WorkspaceFileViewDto | null> =>
      orbitRuntime().readScopedWorkspaceFile(h, c, p);

  const loadPromise: Promise<OrbitPromptImageEntry> = (async (): Promise<OrbitPromptImageEntry> => {
    try {
      const file = await readFile(cleanHost, cleanCwd, cleanPath);
      const dataUri = resolveWorkspaceImageDataUri(file);
      if (dataUri.length > 0 && file !== null) {
        const resolvedServerPath: string = nonBlankPath(file.resolved_path);
        const entry: OrbitPromptImageEntry = {
          status: 'ready',
          uri: dataUri,
          resolvedPath: resolvedServerPath.length > 0 ? resolvedServerPath : cleanPath,
          isLocalSeed: false
        };
        setCachedEntry(key, entry);
        return entry;
      }
      const errEntry: OrbitPromptImageEntry = {
        status: 'error',
        uri: '',
        resolvedPath: cleanPath,
        isLocalSeed: false
      };
      setCachedEntry(key, errEntry, Date.now() + ERROR_CACHE_TTL_MS);
      return errEntry;
    } catch (_err) {
      const errEntry: OrbitPromptImageEntry = {
        status: 'error',
        uri: '',
        resolvedPath: cleanPath,
        isLocalSeed: false
      };
      setCachedEntry(key, errEntry, Date.now() + TRANSIENT_ERROR_CACHE_TTL_MS);
      return errEntry;
    } finally {
      inflightLoads.delete(key);
    }
  })();

  inflightLoads.set(key, loadPromise);
  return loadPromise;
}

export function clearPromptImageCacheForTests(): void {
  imageCache.clear();
  totalCachedBytes = 0;
  inflightLoads.clear();
  recentSentTurns.length = 0;
}
