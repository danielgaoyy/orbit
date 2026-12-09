import {
  getLoadedLocaleDictionaries,
  getLoadedLocaleRevision,
  type MessageKey,
} from "../../lib/i18n/index.ts";
import {
  LEGACY_SETTING_ANCHORS,
  SETTINGS_CORE_SECTIONS,
  SETTINGS_NAV_GROUPS,
  parseHostSettingsSection,
  resolveActiveSettingsLocation,
  resolveSettingsSectionTarget,
  type HostSettingsTab,
  type ResolvedSettingsLocation,
  type SettingsCoreSectionId,
  type SettingsLegacyAlias,
  type SettingsNavGroupId,
  type SettingsPage,
  type SettingsSection,
  type SettingsSectionTarget,
  type SettingsSubTabId,
} from "./settings-routes.ts";
import { SETTING_ENTRIES } from "./settings-search-catalog.ts";

export {
  LEGACY_SETTING_ANCHORS,
  SETTINGS_CORE_SECTIONS,
  SETTINGS_NAV_GROUPS,
  parseHostSettingsSection,
  resolveActiveSettingsLocation,
  resolveSettingsSectionTarget,
  type HostSettingsTab,
  type ResolvedSettingsLocation,
  type SettingsCoreSectionId,
  type SettingsLegacyAlias,
  type SettingsNavGroupId,
  type SettingsPage,
  type SettingsSection,
  type SettingsSectionTarget,
  type SettingsSubTabId,
};

interface SearchEntry {
  coreSection: SettingsCoreSectionId;
  labelKey: MessageKey;
  target: SettingsPage;
  settingId?: MessageKey;
  keywords?: string;
}

export interface SettingsSearchResult extends SearchEntry {
  id: string;
  parentLabelKey: MessageKey | null;
  score: number;
}

const hostRequiredTargets = new Set<SettingsPage>([
  "agents", "acp", "permissions", "safety", "guardian", "connection", "usage", "voice", "rules", "memory",
  "channels", "im_channels", "mcp", "hooks", "lsp", "skills", "plugins", "data_diagnostics",
]);
export const SETTINGS_SEARCH_CATALOG: readonly SearchEntry[] = [
  ...SETTINGS_CORE_SECTIONS.map(({ id, labelKey }) => ({ coreSection: id, target: id, labelKey })),
  ...SETTING_ENTRIES.map(([target, labelKey, keywords]) => ({
    coreSection: resolveActiveSettingsLocation(target).coreSection,
    target,
    labelKey,
    settingId: labelKey,
    keywords,
  })),
];

const sectionLabels = new Map<SettingsCoreSectionId, MessageKey>(SETTINGS_CORE_SECTIONS.map(({ id, labelKey }) => [id, labelKey]));

function matchScore(phrase: string, currentLabel: string, labels: string[], keywords: string) {
  if (!phrase) return 0;
  if (currentLabel === phrase) return 100;
  if (labels.includes(phrase)) return 95;
  if (labels.some((label) => label.startsWith(phrase))) return 80;
  if (labels.some((label) => label.includes(phrase))) return 70;
  if (keywords.includes(phrase)) return 60;
  return 30;
}

function normalize(text: string): string {
  return text.normalize("NFKC").toLowerCase().replace(/[_–-]+/gu, " ").trim();
}

interface IndexedSearchEntry {
  entry: SearchEntry;
  fields: string[];
  labels: string[];
  keywords: string;
  parentLabelKey: MessageKey | null;
}

let cachedIndexRevision = -1;
let cachedIndex: IndexedSearchEntry[] = [];

function getSearchIndex(): IndexedSearchEntry[] {
  const rev = getLoadedLocaleRevision();
  if (cachedIndexRevision === rev && cachedIndex.length > 0) {
    return cachedIndex;
  }
  const dicts = getLoadedLocaleDictionaries();
  cachedIndex = SETTINGS_SEARCH_CATALOG.map((entry) => {
    const labels = dicts.map((dict) => normalize(dict[entry.labelKey] ?? entry.labelKey));
    const keywords = normalize(entry.keywords ?? "");
    const parentLabelKey = entry.settingId ? sectionLabels.get(entry.coreSection) ?? null : null;
    const fields = [...labels, keywords, normalize(entry.target)];
    if (parentLabelKey) {
      fields.push(...dicts.map((dict) => normalize(dict[parentLabelKey] ?? parentLabelKey)));
    }
    return { entry, fields, labels, keywords, parentLabelKey };
  });
  cachedIndexRevision = rev;
  return cachedIndex;
}

export function searchSettingsEntries(
  rawQuery: string,
  options: { t: (key: MessageKey) => string; hasHost?: boolean; isDesktop?: boolean },
): SettingsSearchResult[] {
  const terms = normalize(rawQuery).split(/\s+/u).filter(Boolean);
  if (!terms.length) return [];
  const results: SettingsSearchResult[] = [];
  const phrase = terms.join(" ");
  for (const { entry, fields, labels, keywords, parentLabelKey } of getSearchIndex()) {
    if (
      options.isDesktop === false &&
      (entry.settingId === "settings.appVersion" ||
        entry.settingId === "settings.externalEditor" ||
        entry.settingId === "settings.windowZoom")
    ) continue;
    if (
      options.hasHost === false &&
      (hostRequiredTargets.has(entry.target) || entry.settingId?.startsWith("securityOps.migration"))
    ) continue;

    if (!terms.every((term) => fields.some((field) => field.includes(term)))) continue;
    const score = matchScore(phrase, normalize(options.t(entry.labelKey) ?? entry.labelKey), labels, keywords);
    results.push({ ...entry, id: entry.settingId ?? entry.coreSection, parentLabelKey, score });
  }
  return results.sort((a, b) => b.score - a.score);
}
