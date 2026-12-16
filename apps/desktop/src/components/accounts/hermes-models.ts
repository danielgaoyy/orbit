import type {
  AcpAgentSpec,
  ProviderAccountSlot,
  ProviderLoginMethodOption,
  ProviderMultiAccountCapability,
} from "../../lib/ipc/types.ts";

// ACP model ids are opaque on the wire. Group and format for display only, keeping the original
// id for session/set_model (including custom endpoints and colon-bearing model tags).
export function hermesSource(id: string): string {
  return /^(custom:[^:]+|[^:]+):.+/.exec(id)?.[1] ?? "";
}

export interface HermesLoginMethod {
  readonly id: string;
  readonly name: string;
  readonly shortName: string;
  readonly key: boolean;
  readonly acceptsCodeInput?: boolean;
  readonly requiresPlugin?: string | null;
  readonly isCustom?: boolean;
}

/**
 * Compatibility fallback used ONLY when talking to an older Orbit daemon that does not yet
 * broadcast dynamic `acp` `login_methods` in `AccountSlotsSnapshot.capabilities`.
 * Current daemons always discover the full provider list dynamically from Hermes itself.
 */
export const HERMES_LOGINS: readonly HermesLoginMethod[] = [
  { id: "openai-codex", name: "ChatGPT · Codex", shortName: "Codex", key: false },
  { id: "nous", name: "Nous Portal", shortName: "Nous", key: false },
  { id: "google-ai-ultra", name: "Google AI Ultra", shortName: "Gemini", key: false, acceptsCodeInput: true, requiresPlugin: "google" },
  { id: "openrouter", name: "OpenRouter", shortName: "OpenRouter", key: true, acceptsCodeInput: true },
  { id: "openai-api", name: "OpenAI", shortName: "OpenAI", key: true, acceptsCodeInput: true },
  { id: "anthropic", name: "Anthropic", shortName: "Anthropic", key: true, acceptsCodeInput: true },
  { id: "gemini", name: "Google Gemini", shortName: "Gemini", key: true, acceptsCodeInput: true, requiresPlugin: "google" },
  { id: "deepseek", name: "DeepSeek", shortName: "DeepSeek", key: true, acceptsCodeInput: true },
];

const COMPACT_SOURCE_OVERRIDES: Record<string, string> = {
  "openai-codex": "Codex",
  nous: "Nous",
  "google-ai-ultra": "Gemini",
  gemini: "Gemini",
  "openai-api": "OpenAI",
  "xai-oauth": "Grok",
  "minimax-oauth": "MiniMax",
  "kimi-coding": "Kimi",
  "kimi-coding-cn": "Kimi CN",
  zai: "Z.AI",
};

function deriveCompactLabel(id: string, fullLabel: string): string {
  const override = COMPACT_SOURCE_OVERRIDES[id];
  if (override) return override;
  if (id.startsWith("custom:")) {
    const slug = id.slice("custom:".length).trim();
    if (slug) return slug;
  }
  const cleaned = fullLabel
    .replace(/\s*\(OAuth\)$/i, "")
    .replace(/\s*\([^)]+\)$/i, "")
    .replace(/\s+(Subscription|API\s*key|API|plan|Portal|Research)$/i, "")
    .trim();
  if (cleaned && cleaned.length <= 18) return cleaned;
  return id;
}

export function toHermesLoginMethod(opt: ProviderLoginMethodOption): HermesLoginMethod {
  const name = opt.label.trim() || opt.id;
  return {
    id: opt.id,
    name,
    shortName: deriveCompactLabel(opt.id, name),
    key: opt.isolation_kind === "api_key",
    acceptsCodeInput: opt.accepts_code_input,
    requiresPlugin: opt.requires_plugin ?? null,
    isCustom: Boolean(opt.is_custom || opt.id.startsWith("custom:")),
  };
}

/**
 * Resolve Hermes login methods dynamically from the host's `account_capabilities` (`provider = "acp"`).
 * Falls back to `HERMES_LOGINS` only when connected to an older daemon without dynamic discovery.
 */
export function resolveHermesLoginMethods(
  capabilities?: readonly ProviderMultiAccountCapability[] | null,
): HermesLoginMethod[] {
  const acpCap = capabilities?.find((c) => c.provider === "acp");
  if (acpCap?.login_methods && acpCap.login_methods.length > 0) {
    return acpCap.login_methods.map(toHermesLoginMethod);
  }
  return [...HERMES_LOGINS];
}

export function formatHermesSourceLabel(
  source: string,
  compact = false,
  dynamicMethods?: readonly HermesLoginMethod[],
): string {
  if (!source) return "";
  if (compact && COMPACT_SOURCE_OVERRIDES[source]) {
    return COMPACT_SOURCE_OVERRIDES[source];
  }
  const match =
    dynamicMethods?.find(
      (item) =>
        item.id === source ||
        (source.startsWith("custom:") &&
          Boolean(item.isCustom) &&
          item.id === source.slice("custom:".length)),
    ) ?? HERMES_LOGINS.find((item) => item.id === source);
  if (match) return compact ? match.shortName : match.name;
  if (source.startsWith("custom:")) {
    const slug = source.slice("custom:".length).trim();
    if (slug) return slug;
  }
  return source;
}

export function hermesSources(
  models: readonly { id: string }[],
  dynamicMethods?: readonly HermesLoginMethod[],
) {
  const sources = new Set(models.map((m) => hermesSource(m.id)));
  sources.delete("");
  return [...sources].map((value) => ({
    value,
    label: formatHermesSourceLabel(value, false, dynamicMethods),
    shortLabel: formatHermesSourceLabel(value, true, dynamicMethods),
  }));
}

export interface HermesModelDisplay {
  /** Clean model name without the verbose `"ChatGPT or Codex Subscription · "` prefix. */
  name: string;
  /** Raw Hermes provider pool id (e.g. `"openai-codex"`, `"custom:lumina"`), or `""`. */
  source: string;
  /** Full readable provider label (e.g. `"ChatGPT · Codex"`, `"lumina"`). */
  sourceLabel: string;
  /** Compact pill/badge label (e.g. `"Codex"`, `"Nous"`, `"lumina"`). */
  shortSource: string;
}

/**
 * Formats a Hermes ACP model entry for clean, non-truncating UI display while leaving `spec.id`
 * untouched for wire RPCs. Handles Hermes's canonical `"{provider_name} · {model_id}"` labels,
 * custom endpoint models (`"custom:lumina:claude-opus-5-5"`), and fallback raw ids.
 */
export function formatHermesModelDisplay(
  spec: {
    id: string;
    label?: string | null;
  },
  dynamicMethods?: readonly HermesLoginMethod[],
): HermesModelDisplay {
  const source = hermesSource(spec.id);
  const sourceLabel = formatHermesSourceLabel(source, false, dynamicMethods);
  const shortSource = formatHermesSourceLabel(source, true, dynamicMethods);
  const rawLabel = (spec.label ?? "").trim();

  let name = "";
  if (rawLabel) {
    const sepIdx = rawLabel.indexOf(" · ");
    if (sepIdx > 0 && sepIdx + 3 < rawLabel.length) {
      name = rawLabel.slice(sepIdx + 3).trim();
    } else if (source && rawLabel.startsWith(`${source}:`)) {
      name = rawLabel.slice(source.length + 1).trim();
    } else {
      name = rawLabel;
    }
  }
  if (!name) {
    name =
      source && spec.id.startsWith(`${source}:`)
        ? spec.id.slice(source.length + 1).trim() || spec.id
        : spec.id;
  }

  return { name, source, sourceLabel, shortSource };
}

export function isStandardHermesSpec(spec?: AcpAgentSpec | null): boolean {
  return Boolean(
    spec &&
      spec.command === "hermes" &&
      spec.args.length === 1 &&
      spec.args[0] === "acp" &&
      Object.keys(spec.env ?? {}).length === 0,
  );
}

export function isHermesAccountSlot(
  slot: Pick<ProviderAccountSlot, "provider" | "slot_id">,
): boolean {
  return slot.provider === "acp" && slot.slot_id.startsWith("hermes:");
}

export function parseHermesSlotId(
  slotId: string,
): { pool: string; credId: string | null } | null {
  if (!slotId.startsWith("hermes:")) return null;
  const rest = slotId.slice("hermes:".length);
  if (!rest) return null;
  if (rest.startsWith("custom:")) {
    const afterCustom = rest.slice("custom:".length);
    const sep = afterCustom.indexOf(":");
    if (sep > 0 && sep + 1 < afterCustom.length) {
      return {
        pool: `custom:${afterCustom.slice(0, sep)}`,
        credId: afterCustom.slice(sep + 1),
      };
    }
    return { pool: rest, credId: null };
  }
  const sep = rest.indexOf(":");
  if (sep > 0 && sep + 1 < rest.length) {
    return { pool: rest.slice(0, sep), credId: rest.slice(sep + 1) };
  }
  return { pool: rest, credId: null };
}

export interface HermesCredentialGroup {
  pool: string;
  label: string;
  shortLabel: string;
  loginMethod: HermesLoginMethod | null;
  credentials: ProviderAccountSlot[];
}

export function groupHermesCredentialsByPool(
  slots: readonly ProviderAccountSlot[],
  dynamicMethods?: readonly HermesLoginMethod[],
): HermesCredentialGroup[] {
  const methods = dynamicMethods && dynamicMethods.length > 0 ? dynamicMethods : HERMES_LOGINS;
  const byPool = new Map<string, ProviderAccountSlot[]>();
  for (const slot of slots) {
    if (!isHermesAccountSlot(slot)) continue;
    const parsed = parseHermesSlotId(slot.slot_id);
    if (!parsed) continue;
    const list = byPool.get(parsed.pool);
    if (list) list.push(slot);
    else byPool.set(parsed.pool, [slot]);
  }
  const order = new Map<string, number>();
  methods.forEach((m, idx) => {
    if (!order.has(m.id)) order.set(m.id, idx);
  });
  const groups: HermesCredentialGroup[] = [];
  for (const [pool, creds] of byPool) {
    const sorted = [...creds].sort((a, b) => {
      if (a.is_default !== b.is_default) return a.is_default ? -1 : 1;
      const ta = Date.parse(a.created_at) || 0;
      const tb = Date.parse(b.created_at) || 0;
      if (ta !== tb) return ta - tb;
      return a.label.localeCompare(b.label);
    });
    const preferredKindIsKey = sorted[0]?.isolation_kind === "api_key";
    const loginMethod =
      methods.find((m) => m.id === pool && m.key === preferredKindIsKey) ??
      methods.find((m) => m.id === pool) ??
      null;
    groups.push({
      pool,
      label: formatHermesSourceLabel(pool, false, methods),
      shortLabel: formatHermesSourceLabel(pool, true, methods),
      loginMethod,
      credentials: sorted,
    });
  }
  groups.sort((a, b) => {
    const oa = order.get(a.pool) ?? 999;
    const ob = order.get(b.pool) ?? 999;
    if (oa !== ob) return oa - ob;
    return a.label.localeCompare(b.label);
  });
  return groups;
}
