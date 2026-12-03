import { WorkspaceFileViewDto } from '../../model/OrbitTypes';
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

export type OrbitPromptImageReader = (
  hostId: string,
  cwd: string,
  path: string
) => Promise<WorkspaceFileViewDto | null>;

const MAX_CACHE_ENTRIES: number = 64;
const MAX_RECENT_SENT_TURNS: number = 24;

const imageCache: Map<string, OrbitPromptImageEntry> = new Map<string, OrbitPromptImageEntry>();
const inflightLoads: Map<string, Promise<OrbitPromptImageEntry>> =
  new Map<string, Promise<OrbitPromptImageEntry>>();
const recentSentTurns: OrbitRecentSentTurnImagesRecord[] = [];

function buildCacheKey(hostId: string, path: string): string {
  return `${hostId.trim()}::${path.trim()}`;
}

function setCachedEntry(key: string, entry: OrbitPromptImageEntry): void {
  if (imageCache.has(key)) {
    imageCache.delete(key);
  }
  imageCache.set(key, entry);

  while (imageCache.size > MAX_CACHE_ENTRIES) {
    const iter = imageCache.keys().next();
    if (iter.done || iter.value === undefined) {
      break;
    }
    imageCache.delete(iter.value);
  }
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
  isLocalSeed: boolean = true
): void {
  const cleanHost = hostId.trim();
  const cleanPath = path.trim();
  const cleanUri = uri.trim();
  if (cleanHost.length === 0 || cleanPath.length === 0 || cleanUri.length === 0) {
    return;
  }
  const key = buildCacheKey(cleanHost, cleanPath);
  setCachedEntry(key, {
    status: 'ready',
    uri: cleanUri,
    resolvedPath: cleanPath,
    isLocalSeed: isLocalSeed
  });
}

export function invalidatePromptImageCacheEntry(hostId: string, path: string): void {
  const cleanHost = hostId.trim();
  const cleanPath = path.trim();
  if (cleanHost.length === 0 || cleanPath.length === 0) {
    return;
  }
  const key = buildCacheKey(cleanHost, cleanPath);
  imageCache.delete(key);
}

export function recordRecentSentTurnImages(
  hostId: string,
  agentId: string | null,
  displayText: string,
  images: OrbitSentImagePreviewMeta[]
): void {
  const cleanHost = hostId.trim();
  if (cleanHost.length === 0 || images.length === 0) {
    return;
  }
  const normalizedImages: OrbitSentImagePreviewMeta[] = [];
  for (let i = 0; i < images.length; i++) {
    const img = images[i];
    const cleanPath = img.path !== null && img.path.trim().length > 0 ? img.path.trim() : null;
    const cleanUri = img.localUri !== null && img.localUri.trim().length > 0 ? img.localUri.trim() : null;
    normalizedImages.push({
      label: img.label.trim(),
      path: cleanPath,
      localUri: cleanUri
    });
    if (cleanPath !== null && cleanUri !== null) {
      seedPromptImagePreview(cleanHost, cleanPath, cleanUri, true);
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
  const cleanHost = hostId.trim();
  const cleanText = displayText.trim();
  const cleanLabel = label.trim();
  const cleanAgent = agentId !== null && agentId.trim().length > 0 ? agentId.trim() : null;
  if (cleanHost.length === 0 || cleanLabel.length === 0) {
    return null;
  }

  const findInRecord = (rec: OrbitRecentSentTurnImagesRecord): OrbitSentImagePreviewMeta | null => {
    if (imageIndex >= 0 && imageIndex < rec.images.length) {
      const atIndex = rec.images[imageIndex];
      if (atIndex.label === cleanLabel || cleanLabel.length === 0) {
        return atIndex;
      }
      return atIndex;
    }
    for (let i = 0; i < rec.images.length; i++) {
      if (rec.images[i].label === cleanLabel) {
        return rec.images[i];
      }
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

export function getCachedPromptImage(hostId: string, path: string): OrbitPromptImageEntry | null {
  const cleanHost = hostId.trim();
  const cleanPath = path.trim();
  if (cleanHost.length === 0 || cleanPath.length === 0) {
    return null;
  }
  const key = buildCacheKey(cleanHost, cleanPath);
  const existing = imageCache.get(key);
  if (existing === undefined) {
    return null;
  }
  // Refresh LRU recency
  imageCache.delete(key);
  imageCache.set(key, existing);
  return existing;
}

export async function loadPromptImage(
  hostId: string,
  cwd: string,
  path: string,
  reader?: OrbitPromptImageReader
): Promise<OrbitPromptImageEntry> {
  const cleanHost = hostId.trim();
  const cleanPath = path.trim();
  const cleanCwd = cwd.trim().length > 0 ? cwd.trim() : '~';
  if (cleanHost.length === 0 || cleanPath.length === 0) {
    return { status: 'error', uri: '', resolvedPath: cleanPath, isLocalSeed: false };
  }

  const cached = getCachedPromptImage(cleanHost, cleanPath);
  if (cached !== null) {
    return cached;
  }

  const key = buildCacheKey(cleanHost, cleanPath);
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
        const entry: OrbitPromptImageEntry = {
          status: 'ready',
          uri: dataUri,
          resolvedPath: file.resolved_path.trim().length > 0 ? file.resolved_path.trim() : cleanPath,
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
      setCachedEntry(key, errEntry);
      return errEntry;
    } catch (_err) {
      const errEntry: OrbitPromptImageEntry = {
        status: 'error',
        uri: '',
        resolvedPath: cleanPath,
        isLocalSeed: false
      };
      setCachedEntry(key, errEntry);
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
  inflightLoads.clear();
  recentSentTurns.length = 0;
}
