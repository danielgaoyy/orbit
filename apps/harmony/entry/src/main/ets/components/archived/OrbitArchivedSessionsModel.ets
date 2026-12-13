import {
  ProviderModelCatalogDto,
  basenameOfPath,
  formatCompactRelativeTime,
  formatProviderLabel,
  parseRfc3339Ms
} from '../../model/OrbitTypes';
import { ArchivedSessionEntryDto } from '../../model/OrbitHarmonyStore';
import { ORBIT_COLOR, OrbitTokens } from '../../theme/OrbitTokens';
import {
  mapAgentCardToListStatus,
  resolveAgentEffortDisplay,
  resolveCompactAgentModelLabel
} from '../common/OrbitAgentListItem';

export type OrbitArchivedTimeBucket = 'today' | 'this_week' | 'earlier';

export interface OrbitArchivedSessionRowVm {
  key: string;
  entry: ArchivedSessionEntryDto;
  hostId: string;
  hostLabel: string;
  projectLabel: string;
  agentId: string;
  title: string;
  status: string;
  provider: string;
  modelLabel: string;
  effortLabel: string;
  agentLabel: string;
  secondaryMeta: string;
  titleTrailingText: string;
  archivedAtMs: number;
  bucket: OrbitArchivedTimeBucket;
}

export type OrbitArchivedFlatRowKind = 'header' | 'item';

export interface OrbitArchivedFlatRow {
  key: string;
  kind: OrbitArchivedFlatRowKind;
  bucket: OrbitArchivedTimeBucket;
  bucketCount: number;
  isFirstSection: boolean;
  item: OrbitArchivedSessionRowVm | null;
  isFirstInGroup: boolean;
  isLastInGroup: boolean;
}

export interface OrbitArchivedProjection {
  totalCount: number;
  filteredCount: number;
  projectOptions: string[];
  filteredItems: OrbitArchivedSessionRowVm[];
  todayItems: OrbitArchivedSessionRowVm[];
  weekItems: OrbitArchivedSessionRowVm[];
  earlierItems: OrbitArchivedSessionRowVm[];
  flatRows: OrbitArchivedFlatRow[];
}

const EMPTY_CATALOGS: ProviderModelCatalogDto[] = [];
const BUCKET_ORDER: OrbitArchivedTimeBucket[] = ['today', 'this_week', 'earlier'];

/**
 * Classifies an archived timestamp into Today / This Week (last 7 calendar days) / Earlier,
 * matching Desktop `archived-section.tsx` bucket boundaries.
 */
export function classifyArchivedTimeBucket(
  timestampMs: number,
  nowMs: number = Date.now()
): OrbitArchivedTimeBucket {
  if (!Number.isFinite(timestampMs) || timestampMs <= 0) {
    return 'earlier';
  }
  const todayDate = new Date(nowMs);
  todayDate.setHours(0, 0, 0, 0);
  const todayStartMs = todayDate.getTime();
  if (timestampMs >= todayStartMs) {
    return 'today';
  }
  const weekDate = new Date(todayStartMs);
  weekDate.setDate(weekDate.getDate() - 6);
  const weekStartMs = weekDate.getTime();
  if (timestampMs >= weekStartMs) {
    return 'this_week';
  }
  return 'earlier';
}

export function resolveArchivedBucketTitle(bucket: OrbitArchivedTimeBucket): Resource {
  if (bucket === 'today') {
    return $r('app.string.archived_bucket_today');
  }
  if (bucket === 'this_week') {
    return $r('app.string.archived_bucket_this_week');
  }
  return $r('app.string.archived_bucket_earlier');
}

export function resolveArchivedCardRadius(
  isFirstInGroup: boolean,
  isLastInGroup: boolean
): BorderRadiuses {
  const topR = isFirstInGroup ? OrbitTokens.RADIUS_LG : 0;
  const botR = isLastInGroup ? OrbitTokens.RADIUS_LG : 0;
  return {
    topLeft: topR,
    topRight: topR,
    bottomLeft: botR,
    bottomRight: botR
  };
}

export function resolveArchivedCardBorder(
  isFirstInGroup: boolean,
  isLastInGroup: boolean
): BorderOptions {
  return {
    width: {
      top: isFirstInGroup ? OrbitTokens.HAIRLINE : 0,
      bottom: isLastInGroup ? OrbitTokens.HAIRLINE : 0,
      left: OrbitTokens.HAIRLINE,
      right: OrbitTokens.HAIRLINE
    },
    color: ORBIT_COLOR.hairline
  };
}

/**
 * Pure projection pipeline for the full-screen Archived Sessions page:
 * 1. Filters by optional host scope (`''` = all hosts), optional project folder (`''` = all projects),
 *    and search query (title / cwd / project / host / provider).
 * 2. Computes sorted unique project options within the active host scope.
 * 3. Buckets filtered rows into `today` / `this_week` / `earlier` and emits flat `Repeat` rows
 *    with grouped rounded-card flags (`isFirstInGroup`, `isLastInGroup`).
 */
export function projectArchivedSessions(
  entries: ArchivedSessionEntryDto[],
  query: string,
  hostFilterId: string,
  projectFilter: string,
  multiHost: boolean,
  compactHostLabels: Map<string, string>,
  catalogsByHostId: Map<string, ProviderModelCatalogDto[]>,
  nowMs: number = Date.now()
): OrbitArchivedProjection {
  const cleanHostFilter = hostFilterId.trim();
  const cleanProjectFilter = projectFilter.trim();
  const needle = query.trim().toLowerCase();

  const projectSet: Set<string> = new Set<string>();
  const scopedEntries: ArchivedSessionEntryDto[] = [];
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i];
    if (cleanHostFilter.length > 0 && entry.hostId !== cleanHostFilter) {
      continue;
    }
    scopedEntries.push(entry);
    const folder = basenameOfPath(entry.agent.cwd).trim();
    if (folder.length > 0) {
      projectSet.add(folder);
    }
  }

  const projectOptions: string[] = [];
  projectSet.forEach((name: string): void => {
    projectOptions.push(name);
  });
  projectOptions.sort((a: string, b: string): number => a.localeCompare(b));

  const effectiveProjectFilter =
    cleanProjectFilter.length > 0 && projectSet.has(cleanProjectFilter)
      ? cleanProjectFilter
      : '';

  const seenKeys: Map<string, number> = new Map<string, number>();
  const filteredItems: OrbitArchivedSessionRowVm[] = [];
  const todayItems: OrbitArchivedSessionRowVm[] = [];
  const weekItems: OrbitArchivedSessionRowVm[] = [];
  const earlierItems: OrbitArchivedSessionRowVm[] = [];

  for (let i = 0; i < scopedEntries.length; i += 1) {
    const entry = scopedEntries[i];
    const ag = entry.agent;
    const providerLabel = formatProviderLabel(ag.provider);
    const folder = basenameOfPath(ag.cwd).trim();
    if (effectiveProjectFilter.length > 0 && folder !== effectiveProjectFilter) {
      continue;
    }
    const hostCompact = compactHostLabels.get(entry.hostId) ?? entry.hostName;
    if (
      needle.length > 0 &&
      !ag.title.toLowerCase().includes(needle) &&
      !ag.cwd.toLowerCase().includes(needle) &&
      !folder.toLowerCase().includes(needle) &&
      !entry.hostName.toLowerCase().includes(needle) &&
      !hostCompact.toLowerCase().includes(needle) &&
      !providerLabel.toLowerCase().includes(needle)
    ) {
      continue;
    }

    const catalogs = catalogsByHostId.get(entry.hostId) ?? EMPTY_CATALOGS;
    const secondaryMeta = multiHost && cleanHostFilter.length === 0 && hostCompact.trim().length > 0
      ? (folder.length > 0 ? `${hostCompact} · ${folder}` : hostCompact)
      : folder;
    const trimmedTitle = ag.title.trim();
    const tsRaw = (
      ag.archived_at_rfc3339 !== undefined &&
      ag.archived_at_rfc3339 !== null &&
      ag.archived_at_rfc3339.length > 0
    )
      ? ag.archived_at_rfc3339
      : ag.updated_at_rfc3339;
    const archivedAtMs = parseRfc3339Ms(tsRaw);
    const bucket = classifyArchivedTimeBucket(archivedAtMs, nowMs);

    const baseKey = `arch_${entry.hostId}_${ag.agent_id}`;
    const dupCount = seenKeys.get(baseKey) ?? 0;
    seenKeys.set(baseKey, dupCount + 1);
    const vm: OrbitArchivedSessionRowVm = {
      key: dupCount === 0 ? baseKey : `${baseKey}#${dupCount}`,
      entry: entry,
      hostId: entry.hostId,
      hostLabel: hostCompact,
      projectLabel: folder,
      agentId: ag.agent_id,
      title: trimmedTitle.length > 0 ? ag.title : providerLabel,
      status: mapAgentCardToListStatus(ag),
      provider: ag.provider,
      modelLabel: resolveCompactAgentModelLabel(ag, catalogs),
      effortLabel: resolveAgentEffortDisplay(ag),
      agentLabel: providerLabel,
      secondaryMeta: secondaryMeta,
      titleTrailingText: formatCompactRelativeTime(tsRaw),
      archivedAtMs: archivedAtMs,
      bucket: bucket
    };
    filteredItems.push(vm);
    if (bucket === 'today') {
      todayItems.push(vm);
    } else if (bucket === 'this_week') {
      weekItems.push(vm);
    } else {
      earlierItems.push(vm);
    }
  }

  const flatRows: OrbitArchivedFlatRow[] = [];
  const bucketLists: OrbitArchivedSessionRowVm[][] = [todayItems, weekItems, earlierItems];
  let sectionIndex = 0;
  for (let b = 0; b < BUCKET_ORDER.length; b += 1) {
    const items = bucketLists[b];
    if (items.length === 0) {
      continue;
    }
    const bucket = BUCKET_ORDER[b];
    flatRows.push({
      key: `hdr_${bucket}`,
      kind: 'header',
      bucket: bucket,
      bucketCount: items.length,
      isFirstSection: sectionIndex === 0,
      item: null,
      isFirstInGroup: false,
      isLastInGroup: false
    });
    for (let i = 0; i < items.length; i += 1) {
      flatRows.push({
        key: items[i].key,
        kind: 'item',
        bucket: bucket,
        bucketCount: items.length,
        isFirstSection: false,
        item: items[i],
        isFirstInGroup: i === 0,
        isLastInGroup: i === items.length - 1
      });
    }
    sectionIndex += 1;
  }

  return {
    totalCount: entries.length,
    filteredCount: filteredItems.length,
    projectOptions: projectOptions,
    filteredItems: filteredItems,
    todayItems: todayItems,
    weekItems: weekItems,
    earlierItems: earlierItems,
    flatRows: flatRows
  };
}
