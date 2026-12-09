import type { MessageKey } from "../../lib/i18n/index.ts";

export const SETTINGS_NAV_GROUPS = [
  { id: "preferences", labelKey: "settings.nav4Preferences" },
  { id: "fleet_sync", labelKey: "settings.nav4FleetSync" },
  { id: "agents_safety", labelKey: "settings.nav4AgentsSafety" },
  { id: "context_extensions", labelKey: "settings.nav4ContextExtensions" },
] as const satisfies readonly { id: string; labelKey: MessageKey }[];
export type SettingsNavGroupId = (typeof SETTINGS_NAV_GROUPS)[number]["id"];

export const SETTINGS_CORE_SECTIONS = [
  { group: "preferences", id: "general", labelKey: "settings.navGeneral" },
  { group: "preferences", id: "appearance", labelKey: "settings.navAppearance" },
  { group: "preferences", id: "workspace", labelKey: "settings.groupGitWorktrees" },
  { group: "preferences", id: "shortcuts", labelKey: "settings.subTabShortcuts" },
  { group: "preferences", id: "notifications", labelKey: "settings.subTabNotifications" },
  { group: "preferences", id: "voice", labelKey: "settings.subTabVoice" },
  { group: "fleet_sync", id: "hosts", labelKey: "settings.nav4Hosts" },
  { group: "fleet_sync", id: "cloud_sync", labelKey: "settings.subTabCloudSync" },
  { group: "agents_safety", id: "agents", labelKey: "settings.navAgents" },
  { group: "agents_safety", id: "permissions", labelKey: "settings.nav4Safety" },
  { group: "agents_safety", id: "usage", labelKey: "settings.navUsage" },
  { group: "context_extensions", id: "context", labelKey: "settings.nav4Instructions" },
  { group: "context_extensions", id: "mcp", labelKey: "settings.nav4Mcp" },
  { group: "context_extensions", id: "hooks", labelKey: "settings.subTabHooks" },
  { group: "context_extensions", id: "extensions", labelKey: "settings.nav4Skills" },
  { group: "context_extensions", id: "channels", labelKey: "settings.subTabImChannels" },
] as const satisfies readonly { group: SettingsNavGroupId; id: string; labelKey: MessageKey }[];
export type SettingsCoreSectionId = (typeof SETTINGS_CORE_SECTIONS)[number]["id"];

// Stable leaf names are also used by command-palette actions and persisted host links.
const HOST_ROUTES = {
  agents: "agents",
  acp: "agents",
  router: "agents",
  permissions: "permissions",
  safety: "permissions",
  guardian: "permissions",
  channels: "channels",
  im_channels: "channels",
  skills: "extensions",
  plugins: "extensions",
  voice: "voice",
  mcp: "mcp",
  hooks: "hooks",
  lsp: "workspace",
  rules: "context",
  memory: "context",
  instructions: "context",
  usage: "usage",
  connection: "hosts",
  data_diagnostics: "hosts",
  archived: "hosts",
} as const satisfies Record<string, SettingsCoreSectionId>;
export type HostSettingsTab = keyof typeof HOST_ROUTES;
export type SettingsSubTabId = HostSettingsTab | "add_host";

export const LEGACY_SETTING_ANCHORS: Partial<Record<SettingsSubTabId, MessageKey>> = {
  acp: "settings.subTabAcpRegistry",
  router: "settings.personalAgentChooseHost",
  guardian: "guardian.groupPolicy",
  hooks: "hooks.title",
  lsp: "settings.subTabLsp",
  plugins: "plugins.title",
  archived: "dataOps.archive",
  data_diagnostics: "securityOps.diagTitle",
};
export type SettingsPage = SettingsCoreSectionId | SettingsSubTabId;
export type SettingsSection = SettingsPage | `host:${string}:${HostSettingsTab}`;

// A page can contain multiple independent resources. Keep their route even when no host
// is connected so an empty state can still offer the appropriate next action.
const ALIASES = {
  providers: "agents",
  models_agents: "agents",
  git_worktrees: "workspace",
  personal_router: "router",
  safety: "permissions",
  context: "instructions",
  instructions_rules: "instructions",
  instructions_memory: "instructions",
  extensions: "skills",
  capabilities: "skills",
  skills_plugins: "skills",
  mcp_tools: "mcp",
  notifications_sync: "notifications",
  sync_data: "cloud_sync",
} as const satisfies Record<string, SettingsPage>;
export type SettingsLegacyAlias = keyof typeof ALIASES;
export type SettingsSectionTarget = SettingsSection | SettingsLegacyAlias;

function isHostTab(value: string): value is HostSettingsTab {
  return Object.hasOwn(HOST_ROUTES, value);
}

export function parseHostSettingsSection(section: string): { hostId: string; tab: HostSettingsTab } | null {
  if (!section.startsWith("host:")) return null;
  const separator = section.lastIndexOf(":");
  // Only the final colon delimits the tab: host IDs may include ports and IPv6 literals.
  if (separator <= 5) return null;
  const tab = section.slice(separator + 1);
  return isHostTab(tab) ? { hostId: section.slice(5, separator), tab } : null;
}

export function resolveSettingsSectionTarget(
  target: string | undefined,
  defaultHostId: string | null,
  fallbackSection: SettingsSection = "general",
): SettingsSection {
  if (!target) return fallbackSection;
  const explicit = parseHostSettingsSection(target);
  if (explicit) {
    return `host:${explicit.hostId}:${explicit.tab}`;
  }
  const page = Object.hasOwn(ALIASES, target) ? ALIASES[target as SettingsLegacyAlias] : target;
  if (isHostTab(page)) return defaultHostId ? `host:${defaultHostId}:${page}` : page;
  if (page === "add_host") return page;
  return SETTINGS_CORE_SECTIONS.find(({ id }) => id === page)?.id ?? fallbackSection;
}

export interface ResolvedSettingsLocation {
  coreSection: SettingsCoreSectionId;
  subTab: SettingsSubTabId | null;
  hostId: string | null;
  section: SettingsSection;
}

export function resolveActiveSettingsLocation(section: SettingsSection): ResolvedSettingsLocation {
  const host = parseHostSettingsSection(section);
  const page = host?.tab ?? section;
  if (page === "add_host") return { section, coreSection: "hosts", subTab: page, hostId: null };
  if (isHostTab(page)) {
    return { section, coreSection: HOST_ROUTES[page], subTab: page, hostId: host?.hostId ?? null };
  }
  const coreSection = SETTINGS_CORE_SECTIONS.find(({ id }) => id === page)?.id ?? "general";
  const subTab = Object.hasOwn(ALIASES, coreSection) ? ALIASES[coreSection as SettingsLegacyAlias] : null;
  return { section, coreSection, subTab: subTab && isHostTab(subTab) ? subTab : null, hostId: null };
}
