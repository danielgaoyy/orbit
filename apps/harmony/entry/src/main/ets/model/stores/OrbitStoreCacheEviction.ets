/**
 * Shared host-scoped & memory-pressure cache eviction primitives for HarmonyOS stores.
 *
 * Ensures removed hosts never leave stale state across scoped Maps/Sets and critical
 * memory pressure trims background caches cleanly without affecting active streaming scopes.
 */

export interface OrbitEvictableSideQuestion {
  readonly scopeKey: string;
  readonly hostId: string;
  readonly streaming: boolean;
}

/**
 * Returns `true` when `key` belongs to `hostId`, supporting all canonical Orbit HarmonyOS key formats:
 * - Bare host ID: `"host-1"`
 * - Standard scope key: `"host-1::agent-1"` or `"draft::host-1"`
 * - JSON tuple key (`encodeSidePanelKeyTuple`): `'["pty_slot","host-1::agent-1","1"]'` or `'["host-1","..."]'`
 */
export function isScopeKeyForHost(key: string, hostId: string): boolean {
  const cleanHost = hostId.trim();
  if (cleanHost.length === 0 || key.length === 0) {
    return false;
  }
  if (
    key === cleanHost ||
    key === `draft::${cleanHost}` ||
    key.startsWith(`${cleanHost}::`) ||
    key.startsWith(`${cleanHost}|`)
  ) {
    return true;
  }
  if (key.startsWith('[') && key.endsWith(']')) {
    try {
      const parsed = JSON.parse(key) as Object;
      if (Array.isArray(parsed)) {
        const items = parsed as Object[];
        for (let i = 0; i < items.length; i++) {
          const item = items[i];
          if (typeof item === 'string') {
            if (
              item === cleanHost ||
              item === `draft::${cleanHost}` ||
              item.startsWith(`${cleanHost}::`) ||
              item.startsWith(`${cleanHost}|`)
            ) {
              return true;
            }
          }
        }
      }
    } catch (_err) {
      // Not a valid JSON tuple; ignore.
    }
  }
  return false;
}

/**
 * Deletes every entry from `map` whose key belongs to `hostId`. Returns the number of evicted keys.
 */
export function evictMapByHost<V>(map: Map<string, V>, hostId: string): number {
  const cleanHost = hostId.trim();
  if (cleanHost.length === 0 || map.size === 0) {
    return 0;
  }
  const toDelete: string[] = [];
  map.forEach((_val: V, key: string): void => {
    if (isScopeKeyForHost(key, cleanHost)) {
      toDelete.push(key);
    }
  });
  for (let i = 0; i < toDelete.length; i++) {
    map.delete(toDelete[i]);
  }
  return toDelete.length;
}

/**
 * Deletes every entry from `set` that belongs to `hostId`. Returns the number of evicted entries.
 */
export function evictSetByHost(set: Set<string>, hostId: string): number {
  const cleanHost = hostId.trim();
  if (cleanHost.length === 0 || set.size === 0) {
    return 0;
  }
  const toDelete: string[] = [];
  set.forEach((entry: string): void => {
    if (isScopeKeyForHost(entry, cleanHost)) {
      toDelete.push(entry);
    }
  });
  for (let i = 0; i < toDelete.length; i++) {
    set.delete(toDelete[i]);
  }
  return toDelete.length;
}

/**
 * Trims a string-keyed Map on memory pressure, retaining only `keepKey` (when non-empty).
 */
export function trimMapRetainingKey<V>(map: Map<string, V>, keepKey: string): number {
  if (map.size === 0) {
    return 0;
  }
  const toDelete: string[] = [];
  map.forEach((_val: V, key: string): void => {
    if (keepKey.length === 0 || key !== keepKey) {
      toDelete.push(key);
    }
  });
  for (let i = 0; i < toDelete.length; i++) {
    map.delete(toDelete[i]);
  }
  return toDelete.length;
}

/**
 * Evicts non-active, non-streaming `/btw` side-question threads on memory pressure.
 */
export function evictInactiveSideQuestions<T extends OrbitEvictableSideQuestion>(
  map: Map<string, T>,
  activeScopeKey: string
): number {
  if (map.size === 0) {
    return 0;
  }
  const toDelete: string[] = [];
  map.forEach((entry: T, key: string): void => {
    if (key !== activeScopeKey && !entry.streaming) {
      toDelete.push(key);
    }
  });
  for (let i = 0; i < toDelete.length; i++) {
    map.delete(toDelete[i]);
  }
  return toDelete.length;
}
