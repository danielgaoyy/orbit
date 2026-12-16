import type { AcpAgentSpec, ProviderAccountSlot } from "../../lib/ipc/types.ts";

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
}

export const HERMES_LOGINS: readonly HermesLoginMethod[] = [
  { id: "openai-codex", name: "ChatGPT · Codex", shortName: "Codex", key: false },
  { id: "nous", name: "Nous Portal", shortName: "Nous", key: false },
  { id: "openrouter", name: "OpenRouter", shortName: "OpenRouter", key: true },
  { id: "openai-api", name: "OpenAI", shortName: "OpenAI", key: true },
  { id: "anthropic", name: "Anthropic", shortName: "Anthropic", key: true },
  { id: "deepseek", name: "DeepSeek", shortName: "DeepSeek", key: true },
];

export function formatHermesSourceLabel(source: string, compact = false): string {
  if (!source) return "";
  const known = HERMES_LOGINS.find((item) => item.id === source);
  if (known) return compact ? known.shortName : known.name;
  if (source.startsWith("custom:")) {
    const slug = source.slice("custom:".length).trim();
    if (slug) return slug;
  }
  return source;
}

export function hermesSources(models: readonly { id: string }[]) {
  const sources = new Set(models.map((m) => hermesSource(m.id)));
  sources.delete("");
  return [...sources].map((value) => ({
    value,
    label: formatHermesSourceLabel(value, false),
    shortLabel: formatHermesSourceLabel(value, true),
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
export function formatHermesModelDisplay(spec: {
  id: string;
  label?: string | null;
}): HermesModelDisplay {
  const source = hermesSource(spec.id);
  const sourceLabel = formatHermesSourceLabel(source, false);
  const shortSource = formatHermesSourceLabel(source, true);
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
): HermesCredentialGroup[] {
  const byPool = new Map<string, ProviderAccountSlot[]>();
  for (const slot of slots) {
    if (!isHermesAccountSlot(slot)) continue;
    const parsed = parseHermesSlotId(slot.slot_id);
    if (!parsed) continue;
    const list = byPool.get(parsed.pool);
    if (list) list.push(slot);
    else byPool.set(parsed.pool, [slot]);
  }
  const order = new Map(HERMES_LOGINS.map((m, idx) => [m.id, idx]));
  const groups: HermesCredentialGroup[] = [];
  for (const [pool, creds] of byPool) {
    const sorted = [...creds].sort((a, b) => {
      if (a.is_default !== b.is_default) return a.is_default ? -1 : 1;
      const ta = Date.parse(a.created_at) || 0;
      const tb = Date.parse(b.created_at) || 0;
      if (ta !== tb) return ta - tb;
      return a.label.localeCompare(b.label);
    });
    groups.push({
      pool,
      label: formatHermesSourceLabel(pool, false),
      shortLabel: formatHermesSourceLabel(pool, true),
      loginMethod: HERMES_LOGINS.find((m) => m.id === pool) ?? null,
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
