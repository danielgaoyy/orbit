import { DEFAULT_LOCALE, translate, type OrbitLocale } from "./i18n/index.ts";
import type { TimelineItemView } from "@/lib/orbit-ipc";
import { stripWindowsVerbatimPrefix } from "./stage-cache.ts";

export function stripWorkspacePrefix(filePath: string, cwd?: string | null): string {
  if (!filePath) return filePath;
  const cleanPath = stripWindowsVerbatimPrefix(filePath);
  const cleanCwd = stripWindowsVerbatimPrefix(cwd ?? "").replace(/[/\\]+$/, "");
  if (cleanCwd && cleanCwd !== "~") {
    if (cleanPath.startsWith(`${cleanCwd}/`) || cleanPath.startsWith(`${cleanCwd}\\`)) {
      return cleanPath.slice(cleanCwd.length + 1);
    }
    const normPath = cleanPath.replace(/\\/g, "/");
    const normCwd = cleanCwd.replace(/\\/g, "/");
    if (normPath.startsWith(`${normCwd}/`)) {
      return normPath.slice(normCwd.length + 1);
    }
  }
  return cleanPath;
}

export function basenameOfPath(filePath: string): string {
  if (!filePath) return "";
  const trimmed = filePath.replace(/[/\\]+$/, "");
  const parts = trimmed.split(/[/\\]/);
  return parts[parts.length - 1] ?? trimmed;
}

export function formatDurationCompact(durationMs: number, locale: OrbitLocale = DEFAULT_LOCALE): string {
  const t = translate.bind(null, locale);
  const totalSeconds = Math.max(1, Math.round(durationMs / 1000));
  if (totalSeconds < 60) {
    return t("stage.elapsedSeconds", { seconds: totalSeconds });
  }
  const minutes = Math.floor(totalSeconds / 60);
  const seconds = totalSeconds % 60;
  if (minutes >= 60) {
    const hours = Math.floor(minutes / 60);
    const remMin = minutes % 60;
    return remMin > 0 ? t("stage.elapsedHoursMinutes", { hours, minutes: remMin }) : t("stage.elapsedHours", { hours });
  }
  return seconds > 0 ? t("stage.elapsedMinutesSeconds", { minutes, seconds }) : t("stage.elapsedMinutes", { minutes });
}

/**
 * Formats thinking duration into exact collapsed labels:
 * - `Thought for 6s` / `Thought for 1m 12s` / `Thought for 2m` when duration >= 1s
 * - `Thought process` (multiple blocks) or `Thought about it` (single block) when duration is unknown
 */
export function formatThoughtSummaryLabel(
  durationMs?: number | null,
  thoughtCount = 1,
  locale: OrbitLocale = DEFAULT_LOCALE,
): string {
  if (typeof durationMs === "number" && Number.isFinite(durationMs)) {
    const roundedSec = Math.round(durationMs / 1000);
    if (roundedSec >= 1) {
      return translate(locale, "stage.thoughtFor", { duration: formatDurationCompact(durationMs, locale) });
    }
  }
  return translate(locale, thoughtCount > 1 ? "stage.thoughtProcess" : "stage.thoughtAboutIt");
}

/**
 * Extracts a clean one-line headline from raw reasoning markdown (skipping code fences
 * and stripping markdown headings, bullets, blockquotes, links, and inline formatting).
 */
export function extractThinkingHeadline(rawText: string, preferLatest = false): string {
  if (!rawText) return "";
  const lines = rawText.split(/\r?\n/);
  const cleanedLines: string[] = [];
  let inFence = false;

  for (const rawLine of lines) {
    const trimmed = rawLine.trim();
    if (/^```/.test(trimmed)) {
      inFence = !inFence;
      continue;
    }
    if (inFence || !trimmed) continue;

    const plain = trimmed
      .replace(/^#{1,6}\s+/, "")
      .replace(/^(?:[-*+]|\d{1,3}\.)\s+/, "")
      .replace(/^>\s*/, "")
      .replace(/!?\[([^\]]*)\]\([^)]*\)/g, "$1")
      .replace(/[*_`~]+/g, "")
      .replace(/\s+/g, " ")
      .trim();

    if (plain.length > 0) {
      cleanedLines.push(plain);
      if (!preferLatest) break;
    }
  }

  const chosen = preferLatest
    ? (cleanedLines[cleanedLines.length - 1] ?? "")
    : (cleanedLines[0] ?? "");
  return chosen.length > 88 ? `${chosen.slice(0, 87)}…` : chosen;
}

function humanizeIdentifier(raw: string): string {
  const clean = raw
    .trim()
    .replace(/[._-]+/g, " ")
    .replace(/([a-z0-9])([A-Z])/g, "$1 $2")
    .replace(/\s+/g, " ")
    .trim();
  if (!clean) return raw;
  return clean.charAt(0).toUpperCase() + clean.slice(1).toLowerCase();
}

function formatServerTitle(rawServer: string): string {
  const cleaned = rawServer
    .replace(/^plugin_[^_]+_/i, "")
    .replace(/[._-]+/g, " ")
    .trim();
  if (!cleaned) return rawServer;
  return cleaned
    .split(" ")
    .filter(Boolean)
    .map((part) => {
      if (part.length <= 3 && /^(?:gh|pr|ci|db|ui|ai|os|ip)$/i.test(part)) {
        return part.toUpperCase();
      }
      return part.charAt(0).toUpperCase() + part.slice(1);
    })
    .join(" ");
}

export interface ParsedGenericToolName {
  serverName: string | null;
  actionLabel: string;
  displayLabel: string;
}

export function parseGenericToolName(rawName: string): ParsedGenericToolName {
  const trimmed = rawName.trim();
  if (!trimmed) {
    return { serverName: null, actionLabel: "tool", displayLabel: "Tool" };
  }

  // `mcp__<server>__<tool>` convention
  if (trimmed.startsWith("mcp__")) {
    const parts = trimmed.slice(5).split("__").filter(Boolean);
    if (parts.length >= 2) {
      const serverName = formatServerTitle(parts[0]);
      const actionRaw = parts.slice(1).join(" ");
      const actionLabel = humanizeIdentifier(actionRaw).toLowerCase();
      return {
        serverName,
        actionLabel,
        displayLabel: `${serverName}: ${actionLabel}`,
      };
    }
  }

  // `<server>:<tool>` convention
  const colonIdx = trimmed.indexOf(":");
  if (colonIdx > 0 && colonIdx < trimmed.length - 1) {
    const serverName = formatServerTitle(trimmed.slice(0, colonIdx));
    const actionLabel = humanizeIdentifier(trimmed.slice(colonIdx + 1)).toLowerCase();
    return {
      serverName,
      actionLabel,
      displayLabel: `${serverName}: ${actionLabel}`,
    };
  }

  const humanized = humanizeIdentifier(trimmed);
  return {
    serverName: null,
    actionLabel: humanized.toLowerCase(),
    displayLabel: humanized,
  };
}

export type SearchSubkind = "web" | "glob" | "grep";

export function classifySearchTool(
  query: string,
  summaryTitle: string,
): SearchSubkind {
  const titleLower = summaryTitle.trim().toLowerCase();
  if (/\b(?:web|internet|google|bing|url)\b/.test(titleLower) || /^https?:\/\//i.test(query)) {
    return "web";
  }
  if (
    /\b(?:glob|find files|file pattern|list files)\b/.test(titleLower) ||
    (/^\*\*?\//.test(query.trim()) && !/\s/.test(query.trim()))
  ) {
    return "glob";
  }
  return "grep";
}

export function isFileCreateToolCall(
  item: Extract<TimelineItemView, { item_type: "tool_call" }>,
): boolean {
  if (item.detail.kind !== "file_edit") return false;
  if (/^(?:create|created|write|wrote)\b/i.test(item.summary_title.trim())) {
    return true;
  }
  if (item.detail.unified_diff && /---\s+\/dev\/null/.test(item.detail.unified_diff)) {
    return true;
  }
  return false;
}

export interface ParsedTimerToolCall {
  action: "create" | "cancel" | "list";
  durationSeconds: number | null;
  cronExpression: string | null;
  condition: string | null;
  prompt: string | null;
  timerId: string | null;
}

function normalizeToolLeaf(toolName: string): string {
  return (
    toolName
      .trim()
      .toLowerCase()
      .replace(/^run\s+/, "")
      .split(/[:/.]|__/)
      .at(-1)
      ?.trim()
      .replace(/\s+/g, "_") ?? ""
  );
}

export function isTimerToolName(toolName: string): boolean {
  const leaf = normalizeToolLeaf(toolName);
  return (
    leaf === "schedule" ||
    leaf === "orbit_timer" ||
    leaf === "mcp_orbit_orbit_timer" ||
    leaf === "schedule_wakeup"
  );
}

export function parseTimerToolCall(
  toolName: string,
  rawArgs = "",
): ParsedTimerToolCall | null {
  if (!isTimerToolName(toolName)) return null;
  let args: Record<string, unknown> | null = null;
  if (rawArgs.trim()) {
    try {
      const parsed: unknown = JSON.parse(rawArgs);
      if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
        args = parsed as Record<string, unknown>;
      }
    } catch {
      args = null;
    }
  }
  const rawAction = args?.action ?? args?.Action;
  const normalizedAction =
    typeof rawAction === "string" ? rawAction.trim().toLowerCase() : "";
  const action: ParsedTimerToolCall["action"] =
    normalizedAction === "cancel" || normalizedAction === "delete"
      ? "cancel"
      : normalizedAction === "list"
        ? "list"
        : "create";

  const rawSeconds = args?.duration_seconds ?? args?.DurationSeconds;
  const durationSeconds =
    typeof rawSeconds === "number" && Number.isFinite(rawSeconds) && rawSeconds > 0
      ? rawSeconds
      : null;

  const rawCron = args?.cron_expression ?? args?.CronExpression;
  const cronExpression =
    typeof rawCron === "string" && rawCron.trim().length > 0 ? rawCron.trim() : null;

  const rawCondition = args?.timer_condition ?? args?.TimerCondition ?? args?.condition;
  const condition =
    typeof rawCondition === "string" &&
    rawCondition.trim().length > 0 &&
    rawCondition.trim().toLowerCase() !== "never"
      ? rawCondition.trim()
      : null;

  const rawPrompt = args?.prompt ?? args?.Prompt;
  const prompt =
    typeof rawPrompt === "string" && rawPrompt.trim().length > 0 ? rawPrompt.trim() : null;

  const rawTimerId = args?.timer_id ?? args?.TimerId;
  const timerId =
    typeof rawTimerId === "string" && rawTimerId.trim().length > 0 ? rawTimerId.trim() : null;

  return {
    action,
    durationSeconds,
    cronExpression,
    condition,
    prompt,
    timerId,
  };
}

export function formatTimerToolLabel(
  parsed: ParsedTimerToolCall,
  locale: OrbitLocale = DEFAULT_LOCALE,
): string {
  const t = translate.bind(null, locale);
  if (parsed.action === "cancel") return t("stage.timerCanceled");
  if (parsed.action === "list") return t("stage.timerList");
  if (parsed.cronExpression) {
    return t("stage.timerScheduled", { cron: parsed.cronExpression });
  }
  if (parsed.durationSeconds !== null) {
    return t("stage.timerDuration", {
      duration: formatDurationCompact(parsed.durationSeconds * 1000, locale),
    });
  }
  return t("stage.timerArmed");
}

export interface ToolStepDescriptor {
  kind:
    | "file_read"
    | "file_create"
    | "file_edit"
    | "search"
    | "shell"
    | "subagent"
    | "timer"
    | "generic";
  verb: string;
  target: string;
  secondaryMeta: string | null;
  openPath: string | null;
  additions: number;
  deletions: number;
  exitCode: number | null;
  isRunning: boolean;
  isFailed: boolean;
  isDenied: boolean;
  hasExpandableDetail: boolean;
}

export function parseWaitAgentsToolCall(
  toolName: string,
  argumentsJson?: string,
): { count: number } | null {
  const lower = toolName.trim().toLowerCase();
  const isWaitTool =
    lower === "wait_agents" ||
    lower === "wait_subagents" ||
    lower.endsWith("__wait_agents") ||
    lower.endsWith("__wait_subagents") ||
    lower.endsWith("_wait_agents") ||
    lower.endsWith("_wait_subagents") ||
    lower.endsWith("/wait_agents") ||
    lower.endsWith("/wait_subagents");
  const isOrbitAgent =
    lower === "orbit_agent" ||
    lower.endsWith("__orbit_agent") ||
    lower.endsWith("_orbit_agent") ||
    lower.endsWith("/orbit_agent");

  let parsedArgs: Record<string, unknown> | null = null;
  if (argumentsJson) {
    try {
      const val = JSON.parse(argumentsJson);
      if (val && typeof val === "object" && !Array.isArray(val)) {
        parsedArgs = val as Record<string, unknown>;
      }
    } catch {
      parsedArgs = null;
    }
  }

  if (!isWaitTool) {
    if (!isOrbitAgent) return null;
    const action = typeof parsedArgs?.action === "string" ? parsedArgs.action.trim().toLowerCase() : "";
    if (action !== "wait" && action !== "await") return null;
  }

  const rawIds = parsedArgs?.agent_ids;
  const arrayCount = Array.isArray(rawIds)
    ? rawIds.filter((v) => typeof v === "string" && v.trim().length > 0).length
    : 0;
  return { count: Math.max(1, arrayCount) };
}

export function describeToolStep(
  item: Extract<TimelineItemView, { item_type: "tool_call" }>,
  cwd?: string | null,
  locale: OrbitLocale = DEFAULT_LOCALE,
): ToolStepDescriptor {
  // Fast-path: consume Rust core's precomputed `step_descriptor` directly in English
  // for non-timer tools (timer tools use Desktop's structured cron/duration formatter).
  if (
    locale === "en" &&
    item.step_descriptor &&
    item.step_descriptor.icon_kind &&
    item.step_descriptor.icon_kind !== "timer"
  ) {
    const d = item.step_descriptor;
    return {
      kind: d.kind,
      verb: d.verb,
      target: d.target,
      secondaryMeta: d.secondary_meta ?? null,
      openPath: d.open_path ?? null,
      additions: d.additions,
      deletions: d.deletions,
      exitCode: d.exit_code ?? null,
      isRunning: d.is_running,
      isFailed: d.is_failed,
      isDenied: d.is_denied,
      hasExpandableDetail: d.has_expandable_detail,
    };
  }

  const t = translate.bind(null, locale);
  const isRunning = item.status === "running";
  const isFailed = item.status === "failed";
  const isDenied = item.status === "denied";

  const additions = item.diff_files.reduce((acc, f) => acc + f.additions, 0);
  const deletions = item.diff_files.reduce((acc, f) => acc + f.deletions, 0);
  const firstDiffLines = item.diff_files[0]?.lines ?? [];

  switch (item.detail.kind) {
    case "file_read": {
      const rel = stripWorkspacePrefix(item.detail.path, cwd) || t("stage.file");
      const range =
        item.detail.start_line && item.detail.end_line
          ? `L${item.detail.start_line}–${item.detail.end_line}`
          : item.detail.start_line
            ? t("stage.fromLine", { line: item.detail.start_line })
            : null;
      const verb = isDenied
        ? t("stage.readDeclined")
        : isFailed
          ? t("stage.readFailed")
          : isRunning
            ? t("stage.reading")
            : t("overview.fileActionRead");
      return {
        kind: "file_read",
        verb,
        target: rel,
        secondaryMeta: range,
        openPath: item.detail.path || null,
        additions,
        deletions,
        exitCode: null,
        isRunning,
        isFailed,
        isDenied,
        hasExpandableDetail: false,
      };
    }

    case "file_edit": {
      const isCreate = isFileCreateToolCall(item);
      const rel = stripWorkspacePrefix(item.detail.path, cwd) || t("stage.file");
      const verb = isDenied
        ? t("stage.editDeclined")
        : isFailed
          ? isCreate
            ? t("stage.createFailed")
            : t("stage.editFailed")
          : isRunning
            ? isCreate
              ? t("stage.creating")
              : t("stage.editing")
            : isCreate
              ? t("overview.fileActionCreated")
              : t("overview.fileActionEdited");
      return {
        kind: isCreate ? "file_create" : "file_edit",
        verb,
        target: rel,
        secondaryMeta: null,
        openPath: item.detail.path || null,
        additions,
        deletions,
        exitCode: null,
        isRunning,
        isFailed,
        isDenied,
        hasExpandableDetail: firstDiffLines.length > 0 || Boolean(item.detail.unified_diff),
      };
    }

    case "search": {
      const subkind = classifySearchTool(item.detail.query, item.summary_title);
      let verb: string;
      if (subkind === "web") {
        verb = isFailed
          ? t("stage.webSearchFailed")
          : isRunning
            ? t("stage.searchingWeb")
            : t("stage.searchedWeb");
      } else if (subkind === "glob") {
        verb = isFailed
          ? t("stage.findFilesFailed")
          : isRunning
            ? t("stage.findingFiles")
            : t("stage.foundFiles");
      } else {
        verb = isFailed
          ? t("stage.searchFailed")
          : isRunning
            ? t("stage.searching")
            : t("stage.searched");
      }
      const scopeRel = item.detail.scope
        ? stripWorkspacePrefix(item.detail.scope, cwd)
        : null;
      return {
        kind: "search",
        verb,
        target: item.detail.query,
        secondaryMeta: scopeRel ? t("stage.inScope", { scope: scopeRel }) : null,
        openPath: null,
        additions,
        deletions,
        exitCode: null,
        isRunning,
        isFailed,
        isDenied,
        hasExpandableDetail: false,
      };
    }

    case "shell": {
      const verb = isDenied
        ? t("stage.commandStopped")
        : isFailed
          ? t("stage.commandFailed")
          : isRunning
            ? t("sidebar.running")
            : t("stage.ran");
      return {
        kind: "shell",
        verb,
        target: item.detail.command || t("stage.command"),
        secondaryMeta: null,
        openPath: null,
        additions,
        deletions,
        exitCode: item.detail.exit_code,
        isRunning,
        isFailed,
        isDenied,
        hasExpandableDetail: Boolean(item.detail.command || item.detail.output_preview),
      };
    }

    case "subagent": {
      const verb = isDenied
        ? t("stage.subagentStopped")
        : isFailed
          ? t("stage.subagentFailed")
          : isRunning
            ? t("stage.subagentRunning")
            : t("stage.subagentRan");
      return {
        kind: "subagent",
        verb,
        target: item.detail.role || item.detail.prompt_preview,
        secondaryMeta: null,
        openPath: null,
        additions,
        deletions,
        exitCode: null,
        isRunning,
        isFailed,
        isDenied,
        hasExpandableDetail: Boolean(item.detail.prompt_preview),
      };
    }

    case "generic": {
      const parsedWait = parseWaitAgentsToolCall(
        item.detail.tool_name,
        item.detail.arguments_json,
      );
      if (parsedWait) {
        const verb = isDenied
          ? t("stage.waitSubagentDeclined")
          : isFailed
            ? t("stage.waitSubagentFailed")
            : isRunning
              ? parsedWait.count <= 1
                ? t("stage.waitingForSubagent")
                : t("stage.waitingForSubagents", { count: parsedWait.count })
              : parsedWait.count <= 1
                ? t("stage.waitedForSubagent")
                : t("stage.waitedForSubagents", { count: parsedWait.count });
        const cleanArgs = (item.detail.arguments_json ?? "").trim();
        const hasNonEmptyArgs =
          cleanArgs.length > 0 && cleanArgs !== "{}" && cleanArgs !== "null";
        return {
          kind: "generic",
          verb,
          target: "",
          secondaryMeta: null,
          openPath: null,
          additions,
          deletions,
          exitCode: null,
          isRunning,
          isFailed,
          isDenied,
          hasExpandableDetail: hasNonEmptyArgs,
        };
      }

      const parsedTimer = parseTimerToolCall(
        item.detail.tool_name,
        item.detail.arguments_json,
      );
      if (parsedTimer) {
        const baseLabel = formatTimerToolLabel(parsedTimer, locale);
        const verb = isDenied
          ? t("stage.toolDeclined", { tool: baseLabel })
          : isFailed
            ? t("stage.toolFailed", { tool: baseLabel })
            : baseLabel;
        const hasStructuredDetail = Boolean(
          parsedTimer.prompt ||
            parsedTimer.cronExpression ||
            parsedTimer.durationSeconds !== null ||
            parsedTimer.condition ||
            parsedTimer.timerId,
        );
        return {
          kind: "timer",
          verb,
          target: "",
          secondaryMeta: null,
          openPath: null,
          additions,
          deletions,
          exitCode: null,
          isRunning,
          isFailed,
          isDenied,
          hasExpandableDetail: parsedTimer.action !== "list" && hasStructuredDetail,
        };
      }

      const parsed = parseGenericToolName(item.detail.tool_name);
      const rawTitle = item.summary_title.trim();
      const target =
        rawTitle &&
        rawTitle.toLowerCase() !== item.detail.tool_name.trim().toLowerCase() &&
        rawTitle.toLowerCase() !== parsed.displayLabel.toLowerCase()
          ? rawTitle
          : "";
      const tool = item.detail.tool_name.trim() ? parsed.displayLabel : t("approval.tool");
      const verb = isDenied
        ? t("stage.toolDeclined", { tool })
        : isFailed
          ? t("stage.toolFailed", { tool })
          : tool;
      const cleanArgs = (item.detail.arguments_json ?? "").trim();
      const hasNonEmptyArgs =
        cleanArgs.length > 0 && cleanArgs !== "{}" && cleanArgs !== "null";
      return {
        kind: "generic",
        verb,
        target,
        secondaryMeta: null,
        openPath: null,
        additions,
        deletions,
        exitCode: null,
        isRunning,
        isFailed,
        isDenied,
        hasExpandableDetail: hasNonEmptyArgs,
      };
    }
  }
}

export type FocusedDecisionTarget =
  | {
      kind: "permission";
      queueKey: string;
      hostId: string;
      agentId: string;
      requestId: string;
      allowedDecisions: readonly string[];
      onResolve?: (decision: string) => void;
    }
  | {
      kind: "question";
      queueKey: string;
      hostId: string;
      agentId: string;
      requestId: string;
    }
  | null;

let activeFocusedDecisionTarget: FocusedDecisionTarget = null;
let activeDecisionQueueStepper: ((delta: -1 | 1) => void) | null = null;

/** Returns the decision card currently focused in `DecisionDock`. */
export function getFocusedDecisionTarget(): FocusedDecisionTarget {
  return activeFocusedDecisionTarget;
}

/** Updates the currently visible decision target for scoped keyboard approval shortcuts. */
export function setFocusedDecisionTarget(target: FocusedDecisionTarget): void {
  activeFocusedDecisionTarget = target;
}

/** Registers the active queue stepper callback when multiple decisions are queued. */
export function setDecisionQueueStepper(stepper: ((delta: -1 | 1) => void) | null): void {
  activeDecisionQueueStepper = stepper;
}

/** Steps the active decision queue via keyboard shortcut if multiple decisions are queued. */
export function stepFocusedDecisionQueue(delta: -1 | 1): boolean {
  if (!activeDecisionQueueStepper) return false;
  activeDecisionQueueStepper(delta);
  return true;
}

export function isDenyDecision(dec: string): boolean {
  return /deny|reject|decline|cancel/i.test(dec);
}

export function isAlwaysDecision(dec: string): boolean {
  return /always|session|forever/i.test(dec);
}
