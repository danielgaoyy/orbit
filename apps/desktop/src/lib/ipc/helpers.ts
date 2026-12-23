import { t } from "@/lib/i18n";
import type {
  AgentCardView,
  DiagramKind,
  ProviderKind,
  ProviderMeta,
  StepDisplayMode,
  TimelineItemView,
  TimerCondition,
  UiZoomState,
} from "./types.ts";

export {
  type SessionTier,
  resolveAgentSessionTier,
  isSubagentCard,
  isRoutedConversationCard,
} from "../session-tier.ts";
export {
  type PromptDispatchMode,
  isAgentAsyncWorkRunning,
  isAgentBackgroundWaiting,
  isAgentForegroundRunning,
  isAgentSessionInFlight,
  isAgentTimerWaiting,
  isAgentTurnBusy,
  resolvePromptDispatchMode,
} from "../agent-status.ts";
export { type ParsedVoiceRpcError, parseVoiceRpcError } from "../voice-audio-pcm.ts";

/** First-class native coding agent CLIs (generic ACP agents are discovered via HostAcpSection / acp_agents). */
export const PROVIDER_LIST: readonly ProviderMeta[] = [
  { id: "claude_code", label: "Claude Code", shortLabel: "Claude", bin: "claude" },
  { id: "codex", label: "Codex", shortLabel: "Codex", bin: "codex" },
  { id: "antigravity", label: "Antigravity", shortLabel: "AGY", bin: "agy" },
  { id: "opencode", label: "OpenCode", shortLabel: "OpenCode", bin: "opencode" },
  { id: "gemini_cli", label: "Gemini CLI", shortLabel: "Gemini", bin: "gemini" },
  { id: "cursor_agent", label: "Cursor Agent", shortLabel: "Cursor", bin: "cursor-agent" },
  { id: "copilot", label: "GitHub Copilot", shortLabel: "Copilot", bin: "copilot" },
  { id: "goose", label: "Goose", shortLabel: "Goose", bin: "goose" },
  { id: "pi", label: "Pi", shortLabel: "Pi", bin: "pi" },
  { id: "kimi", label: "Kimi CLI", shortLabel: "Kimi", bin: "kimi" },
  { id: "cline", label: "Cline", shortLabel: "Cline", bin: "cline" },
  { id: "mistral_vibe", label: "Mistral Vibe", shortLabel: "Vibe", bin: "vibe-acp" },
  { id: "augment", label: "Augment", shortLabel: "Augment", bin: "auggie" },
  { id: "dsh", label: "DeepSeek Harness", shortLabel: "DSH", bin: "dsh" },
] as const;

export const ACP_PROVIDER_META: ProviderMeta = {
  id: "acp",
  label: "ACP Agent",
  shortLabel: "ACP",
  bin: "acp",
};

export const PROVIDER_META: Record<ProviderKind, ProviderMeta> = Object.fromEntries(
  [...PROVIDER_LIST, ACP_PROVIDER_META].map((p) => [p.id, p]),
) as Record<ProviderKind, ProviderMeta>;

export function formatProviderLabel(provider: ProviderKind | string): string {
  if (Object.hasOwn(PROVIDER_META, provider)) {
    return PROVIDER_META[provider as ProviderKind].label;
  }
  return provider.replace(/_/g, " ");
}

export function formatProviderShortLabel(provider: ProviderKind | string): string {
  if (Object.hasOwn(PROVIDER_META, provider)) {
    return PROVIDER_META[provider as ProviderKind].shortLabel;
  }
  return provider.replace(/_/g, " ");
}

export const DEFAULT_UI_ZOOM_STATE: UiZoomState = {
  zoom_percent: 100,
  min_percent: 80,
  max_percent: 150,
  step_percent: 10,
};

export function normalizeSemver(raw: string | null | undefined): string | null {
  if (!raw) return null;
  const trimmed = raw.trim().replace(/^v/i, "");
  return trimmed.length > 0 ? trimmed : null;
}

export function compareSemver(a: string | null | undefined, b: string | null | undefined): number {
  const parse = (raw: string | null | undefined): [number, number, number] => {
    const clean = (normalizeSemver(raw) ?? "0.0.0").split(/[+-]/)[0] ?? "0.0.0";
    const parts = clean.split(".").map((n) => Number.parseInt(n, 10) || 0);
    return [parts[0] ?? 0, parts[1] ?? 0, parts[2] ?? 0];
  };
  const pa = parse(a);
  const pb = parse(b);
  for (let i = 0; i < 3; i += 1) {
    if (pa[i] !== pb[i]) return pa[i] > pb[i] ? 1 : -1;
  }
  const prerelease = (raw: string | null | undefined) =>
    normalizeSemver(raw)?.split("+")[0].split("-").slice(1).join("-") || "";
  const left = prerelease(a);
  const right = prerelease(b);
  if (!left || !right) return Number(!left) - Number(!right);
  const la = left.split(".");
  const lb = right.split(".");
  for (let i = 0; i < Math.min(la.length, lb.length); i++) {
    if (la[i] === lb[i]) continue;
    const numericA = /^\d+$/.test(la[i]);
    const numericB = /^\d+$/.test(lb[i]);
    if (numericA !== numericB) return numericA ? -1 : 1;
    if (numericA && la[i].length !== lb[i].length) return la[i].length - lb[i].length;
    return la[i] < lb[i] ? -1 : 1;
  }
  return la.length - lb.length;
}

const GENERIC_HARNESS_HANDLES = new Set([
  "peer",
  "lead",
  "agy",
  "codex",
  "claude",
  "claude-code",
  "claude_code",
  "antigravity",
  "opencode",
  "open_code",
  "open-code",
  "gemini",
  "gemini_cli",
  "gemini-cli",
  "cursor",
  "cursor_agent",
  "cursor-agent",
  "copilot",
  "goose",
  "pi",
  "kimi",
  "kimi_cli",
  "kimi-cli",
  "cline",
  "vibe",
  "mistral_vibe",
  "mistral-vibe",
  "augment",
  "auggie",
  "agent",
  "assistant",
  "chat",
  "session",
  "task",
  "default",
  "worker",
]);

/** Returns true when a handle is just a bare harness/placeholder name (e.g. `agy`, `claude-2`, `peer`). */
export function isGenericHarnessHandle(handle: string | null | undefined): boolean {
  if (!handle) return true;
  const norm = handle.trim().replace(/^@+/, "").toLowerCase();
  if (!norm) return true;
  if (GENERIC_HARNESS_HANDLES.has(norm)) return true;
  const match = /^(.+)-\d+$/.exec(norm);
  return Boolean(match && GENERIC_HARNESS_HANDLES.has(match[1]));
}

const GENERIC_SESSION_TITLES = new Set([
  "new thread",
  "new session",
  "new conversation",
  "conversation",
  "新会话",
  "新对话",
  "新しい会話",
  "新しいセッション",
]);

/**
 * Derive a clean, human-meaningful tab/pane label for an agent.
 * Prefers custom title, then concise `agent.title` (aligned with TopBar `resolveEffectiveSessionTitle`),
 * falling back to non-generic `agent.handle` only when title is blank or a placeholder.
 */
export function semanticAgentTabLabel(
  agent: Pick<AgentCardView, "handle" | "title" | "provider">,
  customTitle?: string | null,
): string {
  const custom = customTitle?.trim().replace(/\s+/g, " ") ?? "";
  if (custom) {
    return custom;
  }
  const titleSource = (agent.title?.trim() || "").replace(/\s+/g, " ");
  if (
    titleSource &&
    !GENERIC_SESSION_TITLES.has(titleSource.toLowerCase()) &&
    !isGenericHarnessHandle(titleSource)
  ) {
    return titleSource;
  }
  const rawHandle = agent.handle?.trim().replace(/^@+/, "") ?? "";
  if (rawHandle && !isGenericHarnessHandle(rawHandle)) {
    return rawHandle;
  }
  if (titleSource && !isGenericHarnessHandle(titleSource)) {
    return titleSource;
  }
  return t("common.newSession");
}

export function formatTimerConditionLabel(condition: TimerCondition): string {
  switch (condition.kind) {
    case "never":
      return "fixed timer";
    case "any_message":
      return "until any message";
    case "sender":
      return `until ${condition.sender_id}`;
    case "all_subagents_settled":
      return "until subagents settle";
    case "all_peers_settled":
      return "until workspace peers settle";
    case "file_changed": {
      const leaf = condition.path.split(/[\\/]/).pop() || condition.path;
      return `until ${leaf} changes`;
    }
  }
}

export function formatTimerCountdown(fireAtMs: number, nowMs: number = Date.now()): string {
  const remainingSec = Math.max(0, Math.ceil((fireAtMs - nowMs) / 1000));
  const hrs = Math.floor(remainingSec / 3600);
  const mins = Math.floor((remainingSec % 3600) / 60);
  const secs = remainingSec % 60;
  const mm = String(mins).padStart(2, "0");
  const ss = String(secs).padStart(2, "0");
  if (hrs > 0) {
    return `${String(hrs).padStart(2, "0")}:${mm}:${ss}`;
  }
  return `${mm}:${ss}`;
}

export function detectDiagramKind(language: string, source: string): DiagramKind | null {
  const lang = language.trim().toLowerCase();
  if (lang === "mermaid" || lang === "mmd") return "mermaid";
  if (lang === "svg") return "svg";
  if (lang === "dot" || lang === "graphviz") return "graphviz";
  if (lang === "xml" || lang === "html") {
    const cleaned = source
      .replace(/^\uFEFF/, "")
      .replace(/^(?:\s*(?:<\?xml[\s\S]*?\?>|<!--[\s\S]*?-->|<!DOCTYPE[^>]*>))*\s*/i, "");
    if (/^<svg(?:\s|>)/i.test(cleaned)) {
      return "svg";
    }
  }
  return null;
}

export function normalizeStepDisplayMode(raw: unknown): StepDisplayMode | null {
  if (typeof raw !== "string") return null;
  switch (raw.trim().toLowerCase()) {
    case "always_collapsed":
    case "alwayscollapsed":
    case "collapsed":
      return "always_collapsed";
    case "expand_active":
    case "expandactive":
    case "active":
    case "auto":
      return "expand_active";
    case "always_expanded":
    case "alwaysexpanded":
    case "expanded":
      return "always_expanded";
    default:
      return null;
  }
}

export function stepDisplayModeCoalesces(mode: StepDisplayMode): boolean {
  return mode !== "always_expanded";
}

export const COMPOSER_DRAFT_NEW_SESSION_SCOPE = "__draft__";

export function isTauriRuntime(): boolean {
  return typeof window !== "undefined" && "__TAURI_INTERNALS__" in window;
}

export * from "../platform.ts";

export function timelineItemLogicalKey(item: TimelineItemView): string {
  switch (item.item_type) {
    case "user_prompt":
      return `msg:${item.message_id}`;
    case "assistant_thinking":
      return `think:${item.item_id}`;
    case "assistant_message":
      return `asst:${item.item_id}`;
    case "tool_call":
      return `tool:${item.call_id}`;
    case "permission_request":
      return `perm:${item.request_id}`;
    case "question_request":
      return `quest:${item.request_id}`;
    case "notice":
      return item.seq > 0
        ? `notice:${item.seq}`
        : `notice:0:${item.timestamp_ms ?? 0}:${item.message}`;
    case "agent_message":
      return `am:${item.message_id}`;
  }
}

export function normalizeBinaryChunk(payload: unknown): Uint8Array | null {
  if (payload instanceof Uint8Array) {
    return payload.byteLength > 0 ? payload : null;
  }
  if (payload instanceof ArrayBuffer) {
    return payload.byteLength > 0 ? new Uint8Array(payload) : null;
  }
  if (ArrayBuffer.isView(payload)) {
    return payload.byteLength > 0
      ? new Uint8Array(payload.buffer, payload.byteOffset, payload.byteLength)
      : null;
  }
  if (Array.isArray(payload) && payload.length > 0) {
    return Uint8Array.from(payload as number[]);
  }
  return null;
}
