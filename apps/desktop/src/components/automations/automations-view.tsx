import { memo, useCallback, useEffect, useMemo, useRef, useState, type CSSProperties } from "react";
import {
  Activity,
  ArrowUpRight,
  CheckCircle2,
  ChevronRight,
  Clock,
  FileText,
  Folder,
  GitBranch,
  GitCompareArrows,
  HeartPulse,
  ListTodo,
  Pause,
  Pencil,
  Play,
  Plus,
  ShieldCheck,
  Square,
  Target,
  Timer,
  Trash2,
  X,
  Zap,
  type LucideIcon,
} from "lucide-react";
import {
  formatProviderLabel,
  formatTimerConditionLabel,
  formatTimerCountdown,
  type ConditionalTimerRecord,
  type GoalRunRecord,
  type MonitorWatchRecord,
  type ProviderKind,
  type ScheduleRunRecord,
  type ScheduleSpec,
  type SessionMode,
  type TimerCondition,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { isBareHomeDir, isLocalHostCard, normalizeProjectPath } from "@/lib/projects";
import { computeGoalElapsedSecs, countGoalCriteria, formatGoalDuration } from "@/lib/goal-format";
import { useAutoRevalidate } from "@/lib/auto-revalidate";
import { useLiveSecondClock } from "@/lib/live-clock";
import { Button } from "@/components/ui/button";
import { Field, FieldGroup, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { SimpleTooltip } from "@/components/ui/overlays";
import { useWorkspaceMotion } from "@/components/layout/workspace-motion";
import { ScrollArea } from "@/components/ui/scroll-area";
import { Textarea } from "@/components/ui/textarea";
import {
  SettingSelect,
  SettingSelectField,
  SettingTextField,
  SettingTextareaField,
  ToggleSwitch,
  type SettingSelectOption,
} from "@/components/settings/settings-primitives";
import {
  AUTOMATION_CARD_CLASS,
  AUTOMATION_ROW_CLASS,
  AutomationFormDialog,
  AutomationSection,
  InlineDeleteConfirm,
  OpenAgentButton,
  PERMISSION_OPTIONS,
  RowIconAction,
  buildProjectOptions,
  buildProviderOptions,
  shortWorkspaceName,
  toDefaultSimpleMode,
  type ProjectChoice,
  type SimpleSessionMode,
} from "@/components/automations/automation-primitives";
import { WorkflowsPanel } from "@/components/automations/workflows-panel";
import { EventTriggersSection } from "@/components/automations/event-triggers-section";
import { type SlashDirective, orbitActions, useOrbitSelector } from "@/state/orbit-store";
import { cn } from "@/lib/utils";

const LiveTimerCountdown = memo(function LiveTimerCountdown({ fireAtMs }: { fireAtMs: number }) {
  const nowMs = useLiveSecondClock(true);
  return (
    <span className="text-foreground/90 tabular-nums shrink-0 rounded-md bg-amber-500/12 px-1.5 py-0.5 font-mono text-[11px] font-medium">
      {formatTimerCountdown(fireAtMs, nowMs)}
    </span>
  );
});

interface AutomationTemplate {
  id: string;
  title: string;
  description: string;
  defaultCron: string;
  icon: LucideIcon;
  slash?: SlashDirective | null;
  prompt: string;
}

const TEMPLATES: AutomationTemplate[] = [
  {
    id: "diff-audit",
    title: "Working Tree Diff Audit",
    description: "Inspect uncommitted changes for regressions, edge cases, and architecture drift.",
    defaultCron: "0 * * * *",
    icon: GitCompareArrows,
    slash: "review",
    prompt: "Audit the current working tree changes for correctness bugs, edge cases, and adherence to project conventions.",
  },
  {
    id: "repo-brief",
    title: "Daily Repository Brief",
    description: "Summarize recent commits, active branches, and open work items across the workspace.",
    defaultCron: "0 9 * * 1-5",
    icon: FileText,
    prompt: "Inspect recent git commits, branch status, and uncommitted changes in this repository, then give me a concise engineering status brief and suggested next steps.",
  },
  {
    id: "quality-gate",
    title: "Build, Lint & Test Check",
    description: "Run static checks and unit tests on the host and diagnose any failing targets.",
    defaultCron: "0 9 * * *",
    icon: ShieldCheck,
    prompt: "Run the project's standard lint, typecheck, and test commands, and report any warnings or failures with concrete fixes.",
  },
  {
    id: "tech-debt-plan",
    title: "Refactor & Cleanup Plan",
    description: "Survey hotspots in the module and propose a concise, low-risk refactoring plan.",
    defaultCron: "0 9 * * 1-5",
    icon: ListTodo,
    slash: "plan",
    prompt: "Survey the codebase for high-complexity modules or duplicated logic and draft a concise, incremental refactoring plan.",
  },
];

const CUSTOM_CRON_VALUE = "__custom__";

const SCHEDULE_PRESET_OPTIONS: SettingSelectOption<string>[] = [
  { value: "0 9 * * *", label: "Daily · 09:00" },
  { value: "0 9 * * 1-5", label: "Weekdays · 09:00" },
  { value: "0 * * * *", label: "Hourly" },
  { value: "*/30 * * * *", label: "Every 30 min" },
  { value: "0 9 * * 1", label: "Weekly · Mon 09:00" },
  { value: CUSTOM_CRON_VALUE, label: "Custom cron…" },
];

const SCHEDULE_PRESET_VALUES = new Set(
  SCHEDULE_PRESET_OPTIONS.map((o) => o.value).filter((v) => v !== CUSTOM_CRON_VALUE),
);

const TIMER_CONDITION_OPTIONS: SettingSelectOption<TimerCondition["kind"]>[] = [
  { value: "any_message", label: "Any incoming message" },
  { value: "all_subagents_settled", label: "All subagents settled" },
  { value: "all_peers_settled", label: "All workspace peers settled" },
  { value: "sender", label: "Message from specific sender" },
  { value: "file_changed", label: "Workspace file changed" },
  { value: "never", label: "Never (fixed timer)" },
];

const TIMER_PRESETS = [
  { label: "1m", secs: "60" },
  { label: "5m", secs: "300" },
  { label: "15m", secs: "900" },
  { label: "30m", secs: "1800" },
  { label: "1h", secs: "3600" },
] as const;

const MODE_LABELS: Record<SimpleSessionMode, string> = {
  auto: "Auto",
  accept_edits: "Accept Edits",
  full_access: "Full Access",
  plan: "Read-only",
  default: "Ask",
};

const DOW_NAMES: Record<string, string> = {
  "0": "Sun",
  "1": "Mon",
  "2": "Tue",
  "3": "Wed",
  "4": "Thu",
  "5": "Fri",
  "6": "Sat",
  "7": "Sun",
};

type FilterTab = "all" | "active" | "paused";

function normalizePresetShorthand(expr: string): string {
  const clean = expr.trim().toLowerCase();
  if (clean === "hourly" || clean === "@hourly" || clean === "1h") return "0 * * * *";
  if (clean === "30m") return "*/30 * * * *";
  if (clean === "daily" || clean === "@daily") return "0 9 * * *";
  if (clean === "weekdays" || clean === "@weekdays") return "0 9 * * 1-5";
  if (clean === "weekly" || clean === "@weekly") return "0 9 * * 1";
  const timeMatch = /^(daily|weekdays)\s+(\d{1,2}):(\d{2})$/.exec(clean);
  if (timeMatch) {
    const h = Number(timeMatch[2]);
    const m = Number(timeMatch[3]);
    if (h >= 0 && h <= 23 && m >= 0 && m <= 59) {
      return `${m} ${h} * * ${timeMatch[1] === "weekdays" ? "1-5" : "*"}`;
    }
  }
  return expr.trim();
}

function matchSchedulePreset(expr: string): string {
  const normalized = normalizePresetShorthand(expr);
  return SCHEDULE_PRESET_VALUES.has(normalized) ? normalized : CUSTOM_CRON_VALUE;
}

function deriveAutomationName(rawPrompt: string): string {
  const firstLine =
    rawPrompt.split(/\r?\n/).map((l) => l.replace(/^[\s#>*\-•]+/, "").trim()).find(Boolean) ?? "";
  const cleaned = firstLine.replace(/[。.:：;；!?！？]+$/, "").trim();
  if (!cleaned) return "Scheduled Automation";
  if (cleaned.length <= 48) return cleaned;
  const slice = cleaned.slice(0, 48);
  const lastSpace = slice.lastIndexOf(" ");
  return `${(lastSpace >= 20 ? slice.slice(0, lastSpace) : slice).trimEnd()}…`;
}

function formatModeLabel(mode: SessionMode): string {
  return typeof mode === "string" ? MODE_LABELS[mode] : mode.custom;
}

function formatHumanCadence(expr: string): string {
  const clean = expr.trim().toLowerCase();
  if (!clean) return "Custom";
  const mins = /^(\d+)m$/.exec(clean);
  if (mins) return `Every ${mins[1]}m`;
  const hrs = /^(\d+)h$/.exec(clean);
  if (hrs) return hrs[1] === "1" ? "Hourly" : `Every ${hrs[1]}h`;
  const daily = /^daily\s+(\d{1,2}:\d{2})$/.exec(clean);
  if (daily) return `Daily ${daily[1]}`;
  const weekdays = /^weekdays\s+(\d{1,2}:\d{2})$/.exec(clean);
  if (weekdays) return `Weekdays ${weekdays[1]}`;

  const parts = clean.split(/\s+/);
  if (parts.length === 5) {
    const [m, h, dom, mon, dow] = parts;
    const everyMin = /^\*\/(\d+)$/.exec(m);
    if (everyMin && h === "*" && dom === "*" && mon === "*" && dow === "*") return `Every ${everyMin[1]}m`;
    if (m === "0" && h === "*" && dom === "*" && mon === "*" && dow === "*") return "Hourly";
    const everyHr = /^\*\/(\d+)$/.exec(h);
    if (m === "0" && everyHr && dom === "*" && mon === "*" && dow === "*") return `Every ${everyHr[1]}h`;
    if (/^\d{1,2}$/.test(m) && /^\d{1,2}$/.test(h) && dom === "*" && mon === "*") {
      const hm = `${h.padStart(2, "0")}:${m.padStart(2, "0")}`;
      if (dow === "*") return `Daily ${hm}`;
      if (dow === "1-5" || dow === "mon-fri") return `Weekdays ${hm}`;
      if (DOW_NAMES[dow]) return `Weekly ${DOW_NAMES[dow]} ${hm}`;
    }
  }
  return expr.trim();
}

function formatShortTime(iso: string | null): string {
  if (!iso) return "—";
  try {
    const d = new Date(iso);
    if (Number.isNaN(d.getTime())) return iso;
    const now = new Date();
    const hm = d.toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit", hour12: false });
    const sameYmd = (a: Date, b: Date) =>
      a.getFullYear() === b.getFullYear() && a.getMonth() === b.getMonth() && a.getDate() === b.getDate();
    if (sameYmd(d, now)) return hm;
    const tomorrow = new Date(now);
    tomorrow.setDate(now.getDate() + 1);
    if (sameYmd(d, tomorrow)) return `Tomorrow ${hm}`;
    return d.toLocaleString(undefined, { month: "short", day: "numeric", hour: "2-digit", minute: "2-digit", hour12: false });
  } catch {
    return iso;
  }
}

function formatRunDuration(startedAt: string, finishedAt: string | null): string | null {
  if (!finishedAt) return null;
  const start = Date.parse(startedAt);
  const end = Date.parse(finishedAt);
  if (!Number.isFinite(start) || !Number.isFinite(end) || end < start) return null;
  const secs = Math.round((end - start) / 1000);
  if (secs < 1) return "<1s";
  if (secs < 60) return `${secs}s`;
  const mins = Math.floor(secs / 60);
  const rem = secs % 60;
  return rem > 0 ? `${mins}m ${rem}s` : `${mins}m`;
}

function runsSignature(runs: ScheduleRunRecord[]): string {
  return runs.map((r) => `${r.run_id}:${r.status}:${r.finished_at ?? ""}`).join("|");
}

interface ScheduleFormDraft {
  name: string;
  schedulePreset: string;
  customCronExpr: string;
  prompt: string;
  targetProjectPath: string;
  provider: ProviderKind;
  profileId: string;
  mode: SimpleSessionMode;
  worktree: boolean;
  worktreeRepoPath: string;
  archiveOnFinish: boolean;
  advancedOpen: boolean;
}

interface TimerFormDraft {
  agentId: string;
  durationSec: string;
  conditionKind: TimerCondition["kind"];
  conditionArg: string;
  prompt: string;
}

export function AutomationsView() {
  const fleet = useOrbitSelector((s) => s.fleet);
  const selectedHostId = useOrbitSelector((s) => s.selectedHostId);
  const selectedAgentId = useOrbitSelector((s) => s.selectedAgentId);
  const selectedCwd = useOrbitSelector((s) => s.selectedWorkspaceCwd);
  const hostDetail = useOrbitSelector((s) => (s.selectedHostId ? (s.hostDetails[s.selectedHostId] ?? null) : null));
  const goalRuns: GoalRunRecord[] = useMemo(() => hostDetail?.goal_runs ?? [], [hostDetail?.goal_runs]);
  const monitorWatches: MonitorWatchRecord[] = useMemo(() => hostDetail?.monitor_watches ?? [], [hostDetail?.monitor_watches]);
  const workflowRuns = useMemo(() => hostDetail?.workflow_runs ?? [], [hostDetail?.workflow_runs]);
  const conditionalTimers = useMemo(() => hostDetail?.conditional_timers ?? [], [hostDetail?.conditional_timers]);
  const eventTriggerCount = useOrbitSelector((s) =>
    s.selectedHostId ? (s.eventTriggersByHost[s.selectedHostId]?.triggers.length ?? 0) : 0,
  );
  const gitReposCache = useOrbitSelector((s) => s.gitReposCache);
  const sidebarView = useOrbitSelector((s) => s.sidebarView);
  const draftProvider = useOrbitSelector((s) => s.draftProvider);
  const draftMode = useOrbitSelector((s) => s.draftMode);
  const defaultSimpleMode = toDefaultSimpleMode(draftMode);

  const [sectionTab, setSectionTab] = useState<"schedules" | "triggers" | "live_runs" | "workflows">("schedules");
  const [filterTab, setFilterTab] = useState<FilterTab>("all");
  const [dialogOpen, setDialogOpen] = useState(false);
  const [editingSchedule, setEditingSchedule] = useState<ScheduleSpec | null>(null);
  const [submitting, setSubmitting] = useState(false);

  const [schedForm, setSchedForm] = useState<ScheduleFormDraft>({
    name: "",
    schedulePreset: "0 9 * * *",
    customCronExpr: "0 9 * * *",
    prompt: "",
    targetProjectPath: "",
    provider: draftProvider,
    profileId: "__none__",
    mode: defaultSimpleMode,
    worktree: true,
    worktreeRepoPath: "",
    archiveOnFinish: true,
    advancedOpen: false,
  });
  const patchSched = (patch: Partial<ScheduleFormDraft>) => setSchedForm((p) => ({ ...p, ...patch }));

  const [expandedId, setExpandedId] = useState<string | null>(null);
  const [runsBySchedule, setRunsBySchedule] = useState<Record<string, ScheduleRunRecord[]>>({});
  const [loadingRunsId, setLoadingRunsId] = useState<string | null>(null);
  const [confirmDeleteId, setConfirmDeleteId] = useState<string | null>(null);
  const runsPollTokenRef = useRef(0);
  const deleteConfirmTimerRef = useRef<number | null>(null);

  const [timerDialogOpen, setTimerDialogOpen] = useState(false);
  const [timerForm, setTimerForm] = useState<TimerFormDraft>({
    agentId: "",
    durationSec: "300",
    conditionKind: "any_message",
    conditionArg: "",
    prompt: "",
  });
  const patchTimer = (patch: Partial<TimerFormDraft>) => setTimerForm((p) => ({ ...p, ...patch }));
  const [timerSubmitting, setTimerSubmitting] = useState(false);
  const [timerBusyId, setTimerBusyId] = useState<string | null>(null);

  useEffect(() => {
    setTimerDialogOpen(false);
    patchTimer({ agentId: "", prompt: "", conditionArg: "" });
    if (!selectedHostId) return;
    void orbitActions.refreshGoalsAndMonitors(selectedHostId);
    void orbitActions.refreshConditionalTimers(selectedHostId, null, true).catch(() => {});
  }, [selectedHostId]);

  const activeWorkflowCount = useMemo(
    () => workflowRuns.filter((r) => r.status === "pending" || r.status === "running").length,
    [workflowRuns],
  );
  const activeGoalCount = useMemo(
    () => goalRuns.filter((g) => g.status === "running" || g.status === "verifying" || g.status === "paused").length,
    [goalRuns],
  );
  const activeMonitorCount = useMemo(
    () => monitorWatches.filter((m) => m.status === "active" || m.status === "triggered").length,
    [monitorWatches],
  );
  const armedTimerCount = useMemo(
    () => conditionalTimers.filter((t) => t.state === "armed").length,
    [conditionalTimers],
  );
  const activeAgentChoices = useMemo(
    () => (hostDetail?.agents ?? []).filter((a) => !a.archived_at_rfc3339 && !a.background && !a.parent_agent_id),
    [hostDetail?.agents],
  );

  const openTimerDialog = useCallback(() => {
    const defaultAgent =
      (selectedAgentId && activeAgentChoices.some((a) => a.agent_id === selectedAgentId)
        ? selectedAgentId
        : activeAgentChoices[0]?.agent_id) ?? "";
    setTimerForm({ agentId: defaultAgent, durationSec: "300", conditionKind: "any_message", conditionArg: "", prompt: "" });
    setTimerDialogOpen(true);
  }, [selectedAgentId, activeAgentChoices]);

  const submitConditionalTimer = useCallback(async () => {
    if (!selectedHostId || timerSubmitting) return;
    const secs = Math.floor(Number(timerForm.durationSec));
    if (!Number.isFinite(secs) || secs < 1 || secs > 86400) return orbitActions.showToast("Duration must be between 1 and 86400 seconds");
    if (!timerForm.agentId) return orbitActions.showToast("Select a target agent first");
    const cleanPrompt = timerForm.prompt.trim();
    if (!cleanPrompt) return orbitActions.showToast("Enter a wakeup prompt");

    let condition: TimerCondition;
    if (timerForm.conditionKind === "sender") {
      const sid = timerForm.conditionArg.trim();
      if (!sid) return orbitActions.showToast("Enter a sender agent ID");
      condition = { kind: "sender", sender_id: sid };
    } else if (timerForm.conditionKind === "file_changed") {
      const path = timerForm.conditionArg.trim();
      if (!path) return orbitActions.showToast("Enter a workspace-relative file path");
      condition = { kind: "file_changed", path };
    } else {
      condition = { kind: timerForm.conditionKind };
    }

    setTimerSubmitting(true);
    try {
      await orbitActions.createConditionalTimer({
        hostId: selectedHostId,
        agentId: timerForm.agentId,
        durationSeconds: secs,
        prompt: cleanPrompt,
        condition,
      });
      orbitActions.showToast("One-shot timer armed");
      setTimerDialogOpen(false);
    } catch (err) {
      orbitActions.showToast(`Failed to arm timer: ${String(err)}`);
    } finally {
      setTimerSubmitting(false);
    }
  }, [selectedHostId, timerSubmitting, timerForm]);

  const allSchedules = useMemo(() => hostDetail?.schedules ?? [], [hostDetail?.schedules]);
  const cronSchedules = useMemo(() => allSchedules.filter((s) => s.kind === "schedule"), [allSchedules]);
  const heartbeats = useMemo(() => allSchedules.filter((s) => s.kind === "heartbeat"), [allSchedules]);
  const profiles = hostDetail?.profiles ?? [];

  const providerSelectOptions = useMemo(
    () => buildProviderOptions(hostDetail?.host.available_providers ?? [], schedForm.provider),
    [hostDetail?.host.available_providers, schedForm.provider],
  );
  const activeCount = useMemo(() => cronSchedules.filter((s) => s.status === "active").length, [cronSchedules]);
  const pausedCount = useMemo(() => cronSchedules.filter((s) => s.status === "paused").length, [cronSchedules]);
  const visibleSchedules = useMemo(() => {
    if (filterTab === "active") return cronSchedules.filter((s) => s.status === "active");
    if (filterTab === "paused") return cronSchedules.filter((s) => s.status === "paused");
    return cronSchedules;
  }, [cronSchedules, filterTab]);

  const hostProjects = useMemo<ProjectChoice[]>(() => {
    const out: ProjectChoice[] = [];
    const seen = new Set<string>();
    const push = (rawPath: string, label: string, branch: string | null) => {
      const clean = normalizeProjectPath(rawPath);
      if (!clean || isBareHomeDir(clean) || clean.replace(/\\/g, "/").includes("/worktrees/") || seen.has(clean)) return;
      seen.add(clean);
      out.push({ path: clean, name: label || shortWorkspaceName(clean), branch });
    };
    for (const p of sidebarView?.projects ?? []) {
      if ((selectedHostId && p.host_id !== selectedHostId) || p.is_home_workspace) continue;
      push(p.primary_cwd, p.name, p.git_branch ?? null);
    }
    for (const lp of sidebarView?.launchpad_projects ?? []) {
      if (selectedHostId && lp.host_id !== selectedHostId) continue;
      push(lp.path, lp.name, lp.branch ?? null);
    }
    if (selectedCwd && selectedHostId) {
      const cleanSel = normalizeProjectPath(selectedCwd);
      const belongsToHost =
        out.some((p) => p.path === cleanSel) ||
        (hostDetail?.workspaces ?? []).some((w) => normalizeProjectPath(w.cwd) === cleanSel) ||
        (hostDetail?.discovered_projects ?? []).some((d) => normalizeProjectPath(d.path) === cleanSel);
      if (belongsToHost) push(cleanSel, shortWorkspaceName(cleanSel), null);
    }
    return out;
  }, [sidebarView, selectedHostId, selectedCwd, hostDetail]);

  const hostScopedSelectedCwd = useMemo(() => {
    if (!selectedCwd || !selectedHostId) return "";
    const cleanSel = normalizeProjectPath(selectedCwd);
    return hostProjects.some((p) => p.path === cleanSel) ? cleanSel : "";
  }, [selectedCwd, selectedHostId, hostProjects]);

  const effectiveProjectPath = useMemo(() => {
    const chosen = normalizeProjectPath(schedForm.targetProjectPath);
    if (chosen && chosen !== "~") return chosen;
    const cleanSel = normalizeProjectPath(selectedCwd || "");
    if (cleanSel && cleanSel !== "~") return cleanSel;
    return hostProjects[0]?.path ?? "~";
  }, [schedForm.targetProjectPath, selectedCwd, hostProjects]);

  const cachedInspection =
    (selectedHostId ? gitReposCache[`${selectedHostId}::${effectiveProjectPath}`] : undefined) ??
    hostDetail?.git_repos_by_cwd?.[effectiveProjectPath] ??
    null;

  useEffect(() => {
    if (!dialogOpen || editingSchedule || !selectedHostId || effectiveProjectPath === "~" || cachedInspection) return;
    void orbitActions.inspectGitRepos(selectedHostId, effectiveProjectPath);
  }, [dialogOpen, editingSchedule, selectedHostId, effectiveProjectPath, cachedInspection]);

  const { isDirectGitRepo, nestedGitRepos } = useMemo(() => {
    const sp = sidebarView?.projects.find(
      (p) => p.host_id === selectedHostId && normalizeProjectPath(p.primary_cwd) === effectiveProjectPath,
    );
    const dp = hostDetail?.discovered_projects.find((p) => normalizeProjectPath(p.path) === effectiveProjectPath);
    return {
      isDirectGitRepo: cachedInspection?.is_git_repo ?? sp?.is_git_repo ?? dp?.is_git_repo ?? false,
      nestedGitRepos: cachedInspection?.nested_git_repos ?? sp?.nested_git_repos ?? dp?.nested_git_repos ?? [],
    };
  }, [cachedInspection, sidebarView, selectedHostId, effectiveProjectPath, hostDetail]);

  const canUseWorktree = isDirectGitRepo || nestedGitRepos.length > 0;
  const effectiveWorktree = canUseWorktree && schedForm.worktree;

  useEffect(() => {
    return () => {
      if (deleteConfirmTimerRef.current !== null) window.clearTimeout(deleteConfirmTimerRef.current);
    };
  }, []);

  const loadRunsForSchedule = useCallback(
    async (scheduleId: string, prevRuns?: ScheduleRunRecord[], opts?: { silent?: boolean }) => {
      if (!selectedHostId) return;
      const token = ++runsPollTokenRef.current;
      const prevSig = prevRuns ? runsSignature(prevRuns) : "";
      const silent = Boolean(opts?.silent);
      if (!silent) setLoadingRunsId(scheduleId);
      try {
        await orbitIpc.fetchScheduleRuns(selectedHostId, scheduleId, 20);
        let latest: ScheduleRunRecord[] = prevRuns ?? [];
        for (const delay of [90, 220, 480, 900]) {
          await new Promise((r) => window.setTimeout(r, delay));
          if (runsPollTokenRef.current !== token) return;
          const fetched = await orbitIpc.getScheduleRuns(selectedHostId, scheduleId);
          latest = fetched;
          setRunsBySchedule((prev) => {
            const existing = prev[scheduleId];
            if (existing && runsSignature(existing) === runsSignature(fetched)) return prev;
            return { ...prev, [scheduleId]: fetched };
          });
          if (fetched.length > 0 && (runsSignature(fetched) !== prevSig || prevSig === "")) break;
        }
        if (runsPollTokenRef.current === token) {
          setRunsBySchedule((prev) => {
            const existing = prev[scheduleId];
            if (existing && runsSignature(existing) === runsSignature(latest)) return prev;
            return { ...prev, [scheduleId]: latest };
          });
        }
      } finally {
        if (runsPollTokenRef.current === token && !silent) {
          setLoadingRunsId((cur) => (cur === scheduleId ? null : cur));
        }
      }
    },
    [selectedHostId],
  );

  const expandedScheduleMeta = useMemo(() => {
    if (!expandedId) return null;
    const sched = cronSchedules.find((s) => s.schedule_id === expandedId);
    return sched ? `${sched.run_count}:${sched.last_run_at ?? ""}` : null;
  }, [cronSchedules, expandedId]);

  const hasRunningExpandedScheduleRun = Boolean(
    expandedId && runsBySchedule[expandedId]?.some((r) => r.status === "running"),
  );

  useEffect(() => {
    if (!expandedId || !expandedScheduleMeta) return;
    void loadRunsForSchedule(expandedId, runsBySchedule[expandedId]);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [expandedId, expandedScheduleMeta]);

  useAutoRevalidate({
    scopeKey: `${selectedHostId ?? ""}::${expandedId ?? ""}`,
    enabled: Boolean(selectedHostId && expandedId),
    focusCooldownMs: 10_000,
    pollIntervalMs: hasRunningExpandedScheduleRun ? 4_000 : 0,
    onRevalidate: () => {
      if (!expandedId) return;
      return loadRunsForSchedule(expandedId, runsBySchedule[expandedId], { silent: true });
    },
  });

  const openCreateDialog = useCallback(
    (tpl?: AutomationTemplate) => {
      const initialCron = tpl ? tpl.defaultCron : "0 9 * * *";
      setEditingSchedule(null);
      setSchedForm({
        name: tpl ? tpl.title : "",
        schedulePreset: matchSchedulePreset(initialCron),
        customCronExpr: normalizePresetShorthand(initialCron),
        prompt: tpl ? tpl.prompt : "",
        targetProjectPath:
          normalizeProjectPath(selectedCwd || "") !== "~"
            ? normalizeProjectPath(selectedCwd)
            : (hostProjects[0]?.path ?? "~"),
        provider: draftProvider,
        profileId: "__none__",
        mode: defaultSimpleMode,
        worktree: true,
        worktreeRepoPath: "",
        archiveOnFinish: true,
        advancedOpen: false,
      });
      setDialogOpen(true);
    },
    [selectedCwd, hostProjects, draftProvider, defaultSimpleMode],
  );

  const openEditDialog = useCallback((sched: ScheduleSpec) => {
    const t = sched.target.type === "new_agent" ? sched.target : null;
    setEditingSchedule(sched);
    setSchedForm((prev) => ({
      ...prev,
      name: sched.name,
      schedulePreset: matchSchedulePreset(sched.cron_expr),
      customCronExpr: sched.cron_expr,
      prompt: sched.prompt,
      targetProjectPath: t ? normalizeProjectPath(t.cwd) : prev.targetProjectPath,
      provider: t ? t.provider : prev.provider,
      profileId: t ? (t.profile_id || "__none__") : prev.profileId,
      mode: t ? (typeof t.mode === "string" ? (t.mode as SimpleSessionMode) : "accept_edits") : prev.mode,
      worktree: t ? t.worktree : prev.worktree,
      archiveOnFinish: t ? t.archive_on_finish : prev.archiveOnFinish,
      advancedOpen: false,
    }));
    setDialogOpen(true);
  }, []);

  const effectiveCronExpr =
    schedForm.schedulePreset === CUSTOM_CRON_VALUE ? schedForm.customCronExpr.trim() : schedForm.schedulePreset;

  const handleSubmitDialog = async () => {
    if (!selectedHostId || submitting) return;
    if (!effectiveCronExpr || !schedForm.prompt.trim()) return orbitActions.showToast("Fill in schedule and prompt");
    const normalizedCronExpr = normalizePresetShorthand(effectiveCronExpr);
    const resolvedName = schedForm.name.trim() || deriveAutomationName(schedForm.prompt);
    setSubmitting(true);
    try {
      if (editingSchedule) {
        await orbitIpc.updateSchedule({
          hostId: selectedHostId,
          scheduleId: editingSchedule.schedule_id,
          name: resolvedName,
          cronExpr: normalizedCronExpr,
          prompt: schedForm.prompt.trim(),
          archiveOnFinish: schedForm.archiveOnFinish,
        });
        orbitActions.showToast("Automation updated");
      } else {
        const targetCwd =
          effectiveWorktree && !isDirectGitRepo && nestedGitRepos.length > 0
            ? schedForm.worktreeRepoPath || nestedGitRepos[0].path
            : effectiveProjectPath || "~";
        await orbitIpc.createSchedule({
          hostId: selectedHostId,
          name: resolvedName,
          cronExpr: normalizedCronExpr,
          prompt: schedForm.prompt.trim(),
          target: {
            type: "new_agent",
            cwd: targetCwd,
            provider: schedForm.provider,
            profile_id: schedForm.profileId === "__none__" ? null : schedForm.profileId,
            mode: schedForm.mode,
            worktree: effectiveWorktree,
            archive_on_finish: schedForm.archiveOnFinish,
          },
        });
        orbitActions.showToast("Automation created");
      }
      setDialogOpen(false);
    } catch (err) {
      orbitActions.showToast(`Failed to save automation: ${String(err)}`);
    } finally {
      setSubmitting(false);
    }
  };

  const requestDeleteConfirm = useCallback((scheduleId: string) => {
    if (deleteConfirmTimerRef.current !== null) window.clearTimeout(deleteConfirmTimerRef.current);
    setConfirmDeleteId(scheduleId);
    deleteConfirmTimerRef.current = window.setTimeout(() => {
      setConfirmDeleteId((cur) => (cur === scheduleId ? null : cur));
      deleteConfirmTimerRef.current = null;
    }, 4000);
  }, []);

  const confirmDelete = useCallback(
    async (sched: ScheduleSpec) => {
      if (!selectedHostId) return;
      if (deleteConfirmTimerRef.current !== null) {
        window.clearTimeout(deleteConfirmTimerRef.current);
        deleteConfirmTimerRef.current = null;
      }
      setConfirmDeleteId(null);
      if (expandedId === sched.schedule_id) setExpandedId(null);
      await orbitIpc.deleteSchedule(selectedHostId, sched.schedule_id);
      orbitActions.showToast(`Deleted "${sched.name}"`);
    },
    [selectedHostId, expandedId],
  );

  const projectSelectOptions = useMemo(() => buildProjectOptions(hostProjects), [hostProjects]);
  const profileSelectOptions = useMemo<SettingSelectOption<string>[]>(
    () => [
      { value: "__none__", label: "Default" },
      ...profiles.map((p) => ({ value: p.profile_id, label: p.name, description: formatProviderLabel(p.provider) })),
    ],
    [profiles],
  );
  const nestedRepoSelectOptions = useMemo<SettingSelectOption<string>[]>(
    () => nestedGitRepos.map((r) => ({ value: r.path, label: r.relative_path || r.name, description: r.git_branch ?? undefined })),
    [nestedGitRepos],
  );

  const activeHostCard = fleet.hosts.find((h) => h.host_id === selectedHostId) ?? null;
  const activeHostLabel = hostDetail?.host.display_name ?? activeHostCard?.display_name ?? "Host";
  const activeHostOnline = Boolean(activeHostCard?.connection_state.startsWith("online"));
  const showHostContext = fleet.hosts.length > 1 || (activeHostCard !== null && !isLocalHostCard(activeHostCard));

  const advancedSummary = useMemo(() => {
    if (editingSchedule) return schedForm.archiveOnFinish ? "Auto-archive on" : "Auto-archive off";
    const parts: string[] = [formatProviderLabel(schedForm.provider)];
    const selectedProfile = schedForm.profileId !== "__none__" ? profiles.find((p) => p.profile_id === schedForm.profileId) : null;
    if (selectedProfile) parts.push(selectedProfile.name);
    parts.push(formatModeLabel(schedForm.mode), effectiveWorktree ? "Worktree" : "Local");
    if (!schedForm.archiveOnFinish) parts.push("Keep in sidebar");
    return parts.join(" · ");
  }, [editingSchedule, schedForm, profiles, effectiveWorktree]);

  const { stageShiftPx, stageTransition, stageMaxContentWidthPx, isAnimating } = useWorkspaceMotion();
  const stagePushStyle = useMemo<CSSProperties>(
    () => ({
      transform: stageShiftPx !== 0 ? `translate3d(${stageShiftPx}px, 0, 0)` : undefined,
      transition: stageTransition,
      willChange: isAnimating ? "transform" : undefined,
    }),
    [stageShiftPx, stageTransition, isAnimating],
  );

  return (
    <ScrollArea
      className="orbit-stage-enter min-h-0 flex-1"
      viewportClassName="px-6 py-6"
      style={stageMaxContentWidthPx ? ({ "--orbit-stage-max-w": `${stageMaxContentWidthPx}px` } as CSSProperties) : undefined}
    >
      <div style={stagePushStyle} className="mx-auto flex w-full max-w-[var(--orbit-stage-max-w,768px)] flex-col gap-6">
        {/* Top-level 4-Tab Navigation: Schedules · Triggers · Live Runs · Workflows */}
        <div className="flex flex-wrap items-center justify-between gap-3">
          <div className="bg-muted/70 inline-flex items-center gap-0.5 rounded-[9px] p-0.5">
            {(
              [
                { id: "schedules", label: "Schedules", count: cronSchedules.length, pulsing: false },
                { id: "triggers", label: "Triggers", count: eventTriggerCount, pulsing: false },
                {
                  id: "live_runs",
                  label: "Live Runs",
                  count: activeGoalCount + activeMonitorCount + armedTimerCount,
                  pulsing: activeGoalCount + activeMonitorCount + armedTimerCount > 0,
                },
                {
                  id: "workflows",
                  label: "Workflows",
                  count: activeWorkflowCount > 0 ? activeWorkflowCount : workflowRuns.length,
                  pulsing: activeWorkflowCount > 0,
                },
              ] as const
            ).map((tab) => (
              <button
                key={tab.id}
                type="button"
                onClick={() => setSectionTab(tab.id)}
                className={cn(
                  "inline-flex h-[26px] cursor-pointer items-center gap-1.5 rounded-[7px] px-2.5 text-[12px] font-medium transition-colors",
                  sectionTab === tab.id ? "bg-background text-foreground shadow-2xs" : "text-muted-foreground hover:text-foreground",
                )}
              >
                {tab.pulsing && <span className="size-1.5 animate-pulse rounded-full bg-emerald-500" />}
                <span>{tab.label}</span>
                {tab.count > 0 && (
                  <span className="text-muted-foreground/75 tabular-nums text-[11px] font-normal">{tab.count}</span>
                )}
              </button>
            ))}
          </div>

          <div className="flex items-center gap-2.5">
            {showHostContext && (
              <span className="text-muted-foreground inline-flex items-center gap-1.5 text-[12px]">
                <span className={cn("size-1.5 shrink-0 rounded-full", activeHostOnline ? "bg-emerald-500" : "bg-zinc-400")} />
                <span className="max-w-36 truncate">{activeHostLabel}</span>
              </span>
            )}
            {sectionTab === "schedules" && cronSchedules.length > 0 && (
              <button
                type="button"
                disabled={!selectedHostId}
                onClick={() => openCreateDialog()}
                className="bg-foreground text-background hover:opacity-90 inline-flex h-[28px] cursor-pointer items-center gap-1.5 rounded-[8px] px-2.5 text-[12px] font-medium transition-opacity disabled:cursor-not-allowed disabled:opacity-40"
              >
                <Plus className="size-3.5 stroke-[2]" />
                <span>New</span>
              </button>
            )}
          </div>
        </div>

        {sectionTab === "workflows" ? (
          <WorkflowsPanel
            hostId={selectedHostId}
            defaultProvider={draftProvider}
            defaultCwd={hostScopedSelectedCwd || hostProjects[0]?.path || ""}
            projectChoices={hostProjects}
            runs={workflowRuns}
          />
        ) : sectionTab === "triggers" ? (
          <EventTriggersSection
            hostId={selectedHostId}
            availableProviders={hostDetail?.host.available_providers ?? []}
            activeAgents={activeAgentChoices}
            hostProjects={hostProjects}
            defaultCwd={effectiveProjectPath}
            defaultProvider={draftProvider}
          />
        ) : sectionTab === "schedules" ? (
          <>
            {cronSchedules.length > 0 && (
              <div className="flex items-center gap-1">
                {(
                  [
                    { id: "all", label: "All", count: cronSchedules.length },
                    { id: "active", label: "Active", count: activeCount },
                    { id: "paused", label: "Paused", count: pausedCount },
                  ] as const
                ).map((tab) => (
                  <button
                    key={tab.id}
                    type="button"
                    onClick={() => setFilterTab(tab.id)}
                    className={cn(
                      "inline-flex h-[24px] cursor-pointer items-center gap-1 rounded-[6px] px-2 text-[12px] transition-colors",
                      filterTab === tab.id
                        ? "bg-black/[0.06] text-foreground font-medium dark:bg-white/[0.08]"
                        : "text-muted-foreground hover:text-foreground hover:bg-black/[0.03] dark:hover:bg-white/[0.04]",
                    )}
                  >
                    <span>{tab.label}</span>
                    <span className="text-muted-foreground/70 tabular-nums text-[11px]">{tab.count}</span>
                  </button>
                ))}
              </div>
            )}

            {cronSchedules.length === 0 ? (
              <div className="flex flex-col gap-8 pt-6">
                <div className="flex flex-col items-center justify-center px-4 py-4 text-center">
                  <div className="bg-muted/70 text-muted-foreground mb-3.5 inline-flex size-9 items-center justify-center rounded-xl">
                    <Clock className="size-[17px] stroke-[1.75]" />
                  </div>
                  <h2 className="text-foreground text-[16px] font-medium tracking-[-0.015em]">No automations yet</h2>
                  <p className="text-muted-foreground mt-1.5 max-w-md text-[13px] leading-relaxed">
                    Run background audits, test suites, or repository briefs on a schedule
                    {showHostContext ? <> on <span className="text-foreground/85">{activeHostLabel}</span></> : null}.
                  </p>
                  <button
                    type="button"
                    disabled={!selectedHostId}
                    onClick={() => openCreateDialog()}
                    className="bg-foreground text-background hover:opacity-90 mt-5 inline-flex h-[32px] cursor-pointer items-center gap-1.5 rounded-[9px] px-3.5 text-[12.5px] font-medium transition-opacity disabled:cursor-not-allowed disabled:opacity-40"
                  >
                    <Plus className="size-3.5 stroke-[2]" />
                    <span>New automation</span>
                  </button>
                </div>

                <div className="flex flex-col gap-2.5">
                  <div className="text-muted-foreground/75 px-0.5 text-[11.5px] font-medium">Start from a template</div>
                  <div className="grid grid-cols-1 gap-2.5 sm:grid-cols-2">
                    {TEMPLATES.map((tpl) => {
                      const Icon = tpl.icon;
                      return (
                        <div
                          key={tpl.id}
                          role="button"
                          tabIndex={0}
                          onClick={() => openCreateDialog(tpl)}
                          onKeyDown={(e) => {
                            if (e.key === "Enter" || e.key === " ") {
                              e.preventDefault();
                              openCreateDialog(tpl);
                            }
                          }}
                          className="border-border/75 bg-elevated/35 hover:bg-elevated/80 group flex cursor-pointer flex-col justify-between gap-2.5 rounded-xl border px-3.5 py-3 text-left transition-colors outline-none focus-visible:ring-1 focus-visible:ring-foreground/20"
                        >
                          <div className="flex items-center justify-between gap-2">
                            <div className="flex min-w-0 items-center gap-2">
                              <Icon className="text-muted-foreground size-3.5 shrink-0 stroke-[1.75]" />
                              <span className="text-foreground truncate text-[13px] font-medium">{tpl.title}</span>
                            </div>
                            <div className="relative flex shrink-0 items-center">
                              <span className="text-muted-foreground/70 font-mono text-[11px] transition-opacity duration-150 group-hover:opacity-0">
                                {formatHumanCadence(tpl.defaultCron)}
                              </span>
                              <button
                                type="button"
                                onClick={(e) => {
                                  e.stopPropagation();
                                  orbitActions.startNewThreadDraft(selectedHostId ?? undefined, selectedCwd || undefined, tpl.prompt, tpl.slash ?? null);
                                }}
                                className="text-muted-foreground hover:text-foreground absolute right-0 inline-flex cursor-pointer items-center gap-0.5 rounded px-1.5 py-0.5 text-[11.5px] whitespace-nowrap opacity-0 transition-opacity duration-150 group-hover:opacity-100 hover:bg-black/[0.05] dark:hover:bg-white/[0.06]"
                              >
                                <span>Run once</span>
                                <ArrowUpRight className="size-3" />
                              </button>
                            </div>
                          </div>
                          <p className="text-muted-foreground/85 line-clamp-2 text-[12px] leading-relaxed">{tpl.description}</p>
                        </div>
                      );
                    })}
                  </div>
                </div>
              </div>
            ) : visibleSchedules.length === 0 ? (
              <div className="border-border/75 text-muted-foreground rounded-xl border border-dashed px-4 py-8 text-center text-[12.5px]">
                No {filterTab} automations.
              </div>
            ) : (
              <div className={AUTOMATION_CARD_CLASS}>
                {visibleSchedules.map((sched) => (
                  <ScheduleListRow
                    key={sched.schedule_id}
                    sched={sched}
                    selectedHostId={selectedHostId}
                    isExpanded={expandedId === sched.schedule_id}
                    isLoadingRuns={loadingRunsId === sched.schedule_id}
                    runs={runsBySchedule[sched.schedule_id]}
                    isConfirmingDelete={confirmDeleteId === sched.schedule_id}
                    onToggleExpand={() => setExpandedId((cur) => (cur === sched.schedule_id ? null : sched.schedule_id))}
                    onRunNow={() => {
                      if (!selectedHostId) return;
                      void orbitIpc.runScheduleOnce(selectedHostId, sched.schedule_id);
                      orbitActions.showToast(`Triggered "${sched.name}"`);
                      if (expandedId === sched.schedule_id) void loadRunsForSchedule(sched.schedule_id, runsBySchedule[sched.schedule_id]);
                    }}
                    onTogglePause={() => {
                      if (!selectedHostId) return;
                      void (sched.status === "paused"
                        ? orbitIpc.resumeSchedule(selectedHostId, sched.schedule_id)
                        : orbitIpc.pauseSchedule(selectedHostId, sched.schedule_id));
                    }}
                    onEdit={() => openEditDialog(sched)}
                    onRequestDelete={() => requestDeleteConfirm(sched.schedule_id)}
                    onConfirmDelete={() => void confirmDelete(sched)}
                    onCancelDelete={() => setConfirmDeleteId(null)}
                  />
                ))}
              </div>
            )}

            {heartbeats.length > 0 && (
              <AutomationSection title="Agent Heartbeats" count={heartbeats.length}>
                <div className={AUTOMATION_CARD_CLASS}>
                  {heartbeats.map((hb) => {
                    const targetAgentId = hb.target.type === "existing_agent" ? hb.target.agent_id : null;
                    const targetAgent = targetAgentId ? hostDetail?.agents.find((a) => a.agent_id === targetAgentId) : null;
                    const isConfirming = confirmDeleteId === hb.schedule_id;
                    return (
                      <div key={hb.schedule_id} className={AUTOMATION_ROW_CLASS}>
                        <div className="flex min-w-0 items-center gap-2.5">
                          <HeartPulse className="size-3.5 shrink-0 text-rose-500/80" />
                          <div className="min-w-0">
                            <div className="flex items-center gap-2">
                              <span className="text-foreground truncate text-[13px] font-medium">{hb.name}</span>
                              <span title={hb.cron_expr} className="text-muted-foreground/80 shrink-0 font-mono text-[11px]">
                                {formatHumanCadence(hb.cron_expr)}
                              </span>
                            </div>
                            <div className="text-muted-foreground/80 tabular-nums flex items-center gap-2 truncate text-[11.5px]">
                              <span className="truncate">{targetAgent?.title ?? targetAgentId ?? "—"}</span>
                              <span>·</span>
                              <span>Next {formatShortTime(hb.next_run_at)}</span>
                              <span>·</span>
                              <span>{hb.run_count} runs</span>
                            </div>
                          </div>
                        </div>
                        {selectedHostId && (
                          <div className="flex shrink-0 items-center gap-1">
                            {targetAgentId && !isConfirming && <OpenAgentButton hostId={selectedHostId} agentId={targetAgentId} />}
                            {isConfirming ? (
                              <InlineDeleteConfirm onConfirm={() => void confirmDelete(hb)} onCancel={() => setConfirmDeleteId(null)} />
                            ) : (
                              <RowIconAction label="Delete" danger onClick={() => requestDeleteConfirm(hb.schedule_id)}>
                                <Trash2 className="size-3.5 stroke-[1.75]" />
                              </RowIconAction>
                            )}
                          </div>
                        )}
                      </div>
                    );
                  })}
                </div>
              </AutomationSection>
            )}
          </>
        ) : (
          <div className="flex flex-col gap-5">
            <AutomationSection
              title="Timers"
              count={armedTimerCount > 0 ? `${armedTimerCount} armed` : undefined}
              empty={conditionalTimers.length === 0}
              emptyMessage="No active or recent one-shot conditional timers."
              actions={
                <button
                  type="button"
                  disabled={!selectedHostId || activeAgentChoices.length === 0}
                  onClick={openTimerDialog}
                  className="border-border/80 bg-elevated/50 hover:bg-accent text-foreground/85 inline-flex h-[26px] cursor-pointer items-center gap-1 rounded-[7px] border px-2 text-[11.5px] font-medium transition-colors disabled:cursor-not-allowed disabled:opacity-40"
                >
                  <Plus className="size-3 stroke-[2]" />
                  <span>One-Shot Timer</span>
                </button>
              }
            >
              <div className={AUTOMATION_CARD_CLASS}>
                {conditionalTimers.slice(0, 20).map((timer: ConditionalTimerRecord) => {
                  const isArmed = timer.state === "armed";
                  const targetAgent = hostDetail?.agents.find((a) => a.agent_id === timer.agent_id);
                  const stateLabel =
                    timer.state === "fired"
                      ? "Fired"
                      : timer.state === "canceled_early"
                        ? "Canceled early"
                        : timer.state === "canceled_manual"
                          ? "Canceled"
                          : "Armed";
                  const busy = timerBusyId === timer.timer_id;
                  return (
                    <div key={timer.timer_id} className={AUTOMATION_ROW_CLASS}>
                      <div className="flex min-w-0 items-start gap-2.5">
                        <Timer className={cn("mt-0.5 size-3.5 shrink-0", isArmed ? "text-amber-500/85" : "text-muted-foreground/55")} />
                        <div className="flex min-w-0 flex-col gap-0.5">
                          <div className="flex flex-wrap items-center gap-1.5">
                            <span className="text-foreground max-w-[320px] truncate text-[12.5px] font-medium">{timer.prompt}</span>
                            {isArmed ? (
                              <LiveTimerCountdown fireAtMs={timer.fire_at_ms} />
                            ) : (
                              <span className="text-muted-foreground bg-muted/70 shrink-0 rounded-md px-1.5 py-0.5 text-[10.5px] font-medium">
                                {stateLabel}
                              </span>
                            )}
                            <span className="text-muted-foreground/80 border-border/70 shrink-0 rounded-md border px-1.5 py-0.5 text-[10.5px]">
                              {formatTimerConditionLabel(timer.condition)}
                            </span>
                          </div>
                          <div className="text-muted-foreground/80 flex flex-wrap items-center gap-1.5 text-[11.5px]">
                            <span className="max-w-[200px] truncate">{targetAgent?.title ?? timer.agent_id}</span>
                            {timer.resolved_reason && (
                              <>
                                <span>·</span>
                                <span className="truncate">{timer.resolved_reason}</span>
                              </>
                            )}
                          </div>
                        </div>
                      </div>

                      {selectedHostId && (
                        <div className="flex shrink-0 items-center gap-1">
                          <OpenAgentButton hostId={selectedHostId} agentId={timer.agent_id} />
                          {isArmed && (
                            <>
                              <RowIconAction
                                label="Run now"
                                ariaLabel="Run timer now"
                                disabled={busy}
                                onClick={() => {
                                  setTimerBusyId(timer.timer_id);
                                  void orbitActions
                                    .fireConditionalTimerNow(selectedHostId, timer.timer_id)
                                    .then(
                                      () => orbitActions.showToast("Timer triggered"),
                                      (err) => orbitActions.showToast(`Failed to trigger timer: ${String(err)}`),
                                    )
                                    .finally(() => setTimerBusyId(null));
                                }}
                              >
                                <Play className="size-3 fill-current" />
                              </RowIconAction>
                              <RowIconAction
                                label="Cancel timer"
                                disabled={busy}
                                danger
                                onClick={() => {
                                  setTimerBusyId(timer.timer_id);
                                  void orbitActions
                                    .cancelConditionalTimer(selectedHostId, timer.timer_id)
                                    .then(
                                      () => orbitActions.showToast("Timer canceled"),
                                      (err) => orbitActions.showToast(`Failed to cancel timer: ${String(err)}`),
                                    )
                                    .finally(() => setTimerBusyId(null));
                                }}
                              >
                                <X className="size-3.5 stroke-[1.8]" />
                              </RowIconAction>
                            </>
                          )}
                        </div>
                      )}
                    </div>
                  );
                })}
              </div>
            </AutomationSection>

            {goalRuns.length === 0 && monitorWatches.length === 0 && conditionalTimers.length === 0 && (
              <div className="flex flex-col items-center justify-center px-4 py-8 text-center">
                <p className="text-muted-foreground max-w-md text-[12.5px] leading-relaxed">
                  Autonomous <span className="text-foreground/85 font-mono">/goal</span> loops, streaming background monitors, and conditional timers appear here while active.
                </p>
              </div>
            )}

            {goalRuns.length > 0 && (
              <AutomationSection title="Autonomous Goals" count={goalRuns.length}>
                <div className={AUTOMATION_CARD_CLASS}>
                  {goalRuns.map((goal) => {
                    const targetAgent = hostDetail?.agents.find((a) => a.agent_id === goal.agent_id);
                    const isActive = goal.status === "running" || goal.status === "verifying" || goal.status === "paused";
                    const isPaused = goal.status === "paused";
                    const isVerifying = goal.status === "verifying";
                    const { passed, total } = countGoalCriteria(goal);
                    const elapsed = formatGoalDuration(computeGoalElapsedSecs(goal, Date.now()));
                    const dotClass =
                      goal.status === "running"
                        ? "bg-emerald-500 animate-pulse"
                        : goal.status === "verifying"
                          ? "bg-sky-500 animate-pulse"
                          : isPaused
                            ? "bg-amber-500"
                            : goal.status === "succeeded"
                              ? "bg-emerald-500"
                              : goal.status === "failed"
                                ? "bg-rose-500"
                                : "bg-muted-foreground/45";
                    return (
                      <div key={goal.goal_id} className={AUTOMATION_ROW_CLASS}>
                        <div className="flex min-w-0 items-start gap-2.5">
                          <Target className="text-muted-foreground mt-0.5 size-3.5 shrink-0 stroke-[1.75]" />
                          <div className="min-w-0">
                            <div className="flex items-center gap-2">
                              <span title={goal.status} className={cn("size-1.5 shrink-0 rounded-full", dotClass)} />
                              <span className="text-foreground truncate text-[13px] font-medium">{goal.objective}</span>
                              {total > 0 && (
                                <span className="text-muted-foreground/80 tabular-nums shrink-0 font-mono text-[11px]">
                                  {passed}/{total}
                                </span>
                              )}
                              <span className="text-muted-foreground/80 tabular-nums shrink-0 font-mono text-[11px]">{elapsed}</span>
                            </div>
                            <div className="text-muted-foreground/75 flex items-center gap-2 truncate text-[11.5px]">
                              <span className="capitalize">{goal.status}</span>
                              {targetAgent && (
                                <>
                                  <span>·</span>
                                  <span className="truncate">{targetAgent.title}</span>
                                </>
                              )}
                              {goal.verify_command && (
                                <>
                                  <span>·</span>
                                  <span className="truncate font-mono text-[11px]">{goal.verify_command}</span>
                                </>
                              )}
                            </div>
                            {isPaused && goal.pause_reason && (
                              <div className="text-signal-warning mt-0.5 truncate text-[11.5px]">{goal.pause_reason}</div>
                            )}
                          </div>
                        </div>

                        {selectedHostId && (
                          <div className="flex shrink-0 items-center gap-0.5">
                            <OpenAgentButton hostId={selectedHostId} agentId={goal.agent_id} />
                            {isActive && (
                              <RowIconAction label="Edit goal" onClick={() => orbitActions.openGoalEditDialog(selectedHostId, goal)}>
                                <Pencil className="size-3.5 stroke-[1.75]" />
                              </RowIconAction>
                            )}
                            {isActive && !isVerifying && goal.verify_command && (
                              <RowIconAction
                                label="Verify now"
                                ariaLabel="Verify goal"
                                onClick={() => void orbitActions.controlGoalRun(selectedHostId, goal.goal_id, "verify_now")}
                              >
                                <CheckCircle2 className="size-3.5 stroke-[1.75]" />
                              </RowIconAction>
                            )}
                            {isActive && !isVerifying && (
                              <RowIconAction
                                label={isPaused ? "Resume" : "Pause"}
                                ariaLabel={isPaused ? "Resume goal" : "Pause goal"}
                                onClick={() => void orbitActions.controlGoalRun(selectedHostId, goal.goal_id, isPaused ? "resume" : "pause")}
                              >
                                {isPaused ? <Play className="size-3.5 stroke-[1.75]" /> : <Pause className="size-3.5 stroke-[1.75]" />}
                              </RowIconAction>
                            )}
                            {isActive && (
                              <RowIconAction
                                label="Stop"
                                ariaLabel="Stop goal"
                                danger
                                onClick={() => void orbitActions.controlGoalRun(selectedHostId, goal.goal_id, "cancel")}
                              >
                                <Square className="size-3.5 stroke-[1.75]" />
                              </RowIconAction>
                            )}
                          </div>
                        )}
                      </div>
                    );
                  })}
                </div>
              </AutomationSection>
            )}

            {monitorWatches.length > 0 && (
              <AutomationSection title="Streaming Monitors" count={monitorWatches.length}>
                <div className={AUTOMATION_CARD_CLASS}>
                  {monitorWatches.map((mon) => {
                    const isRunning = mon.status === "active" || mon.status === "triggered";
                    const dotClass =
                      mon.status === "active"
                        ? "bg-emerald-500 animate-pulse"
                        : mon.status === "triggered"
                          ? "bg-amber-500 animate-pulse"
                          : mon.status === "error"
                            ? "bg-rose-500"
                            : "bg-muted-foreground/45";
                    const kindDetail =
                      mon.kind.kind === "command_stream"
                        ? `cmd: ${mon.kind.command}`
                        : mon.kind.kind === "log_file_tail"
                          ? `tail: ${mon.kind.path}`
                          : `http: ${mon.kind.url}`;
                    return (
                      <div key={mon.monitor_id} className={AUTOMATION_ROW_CLASS}>
                        <div className="flex min-w-0 items-start gap-2.5">
                          <Activity className="text-muted-foreground mt-0.5 size-3.5 shrink-0 stroke-[1.75]" />
                          <div className="min-w-0">
                            <div className="flex items-center gap-2">
                              <span title={mon.status} className={cn("size-1.5 shrink-0 rounded-full", dotClass)} />
                              <span className="text-foreground truncate text-[13px] font-medium">{mon.name}</span>
                              <span className="text-muted-foreground/75 tabular-nums shrink-0 font-mono text-[11px]">
                                {mon.match_count} {mon.match_count === 1 ? "match" : "matches"}
                              </span>
                            </div>
                            <div className="text-muted-foreground/75 flex items-center gap-2 truncate text-[11.5px]">
                              <span className="truncate font-mono text-[11px]">{kindDetail}</span>
                              {mon.last_event_preview && (
                                <>
                                  <span>·</span>
                                  <span className="truncate">{mon.last_event_preview}</span>
                                </>
                              )}
                            </div>
                          </div>
                        </div>
                        {selectedHostId && (
                          <div className="flex shrink-0 items-center gap-0.5">
                            <OpenAgentButton hostId={selectedHostId} agentId={mon.agent_id} />
                            {isRunning && (
                              <RowIconAction label="Stop monitor" danger onClick={() => void orbitActions.stopMonitorWatch(selectedHostId, mon.monitor_id)}>
                                <Square className="size-3.5 stroke-[1.75]" />
                              </RowIconAction>
                            )}
                          </div>
                        )}
                      </div>
                    );
                  })}
                </div>
              </AutomationSection>
            )}
          </div>
        )}
      </div>

      {/* One-Shot Conditional Timer Dialog */}
      <AutomationFormDialog
        open={timerDialogOpen}
        onOpenChange={setTimerDialogOpen}
        title="New one-shot timer"
        description="Wake an agent after a delay unless an early-cancel condition triggers first."
        maxWidthClass="max-w-[440px]"
        saving={timerSubmitting}
        submitLabel={timerSubmitting ? "Arming…" : "Arm timer"}
        onSubmit={() => void submitConditionalTimer()}
      >
        <FieldGroup>
          <SettingSelectField
            label="Agent"
            value={timerForm.agentId}
            onChange={(agentId) => patchTimer({ agentId })}
            options={activeAgentChoices.map((a) => ({
              value: a.agent_id,
              label: a.title || a.agent_id,
              description: shortWorkspaceName(a.cwd),
            }))}
            placeholder="Select agent"
          />

          <Field>
            <FieldLabel htmlFor="timer-delay-secs">Delay (seconds)</FieldLabel>
            <div className="flex items-center gap-1.5">
              {TIMER_PRESETS.map((preset) => (
                <Button
                  key={preset.secs}
                  type="button"
                  variant={timerForm.durationSec === preset.secs ? "secondary" : "outline"}
                  size="xs"
                  onClick={() => patchTimer({ durationSec: preset.secs })}
                  className="h-[28px] px-2 text-[11.5px]"
                >
                  {preset.label}
                </Button>
              ))}
              <Input
                id="timer-delay-secs"
                type="number"
                min={1}
                max={86400}
                value={timerForm.durationSec}
                onChange={(e) => patchTimer({ durationSec: e.target.value })}
                className="ml-auto h-[28px] w-[84px] px-2 font-mono text-[12px]"
              />
            </div>
          </Field>

          <SettingSelectField
            label="Early-cancel condition"
            value={timerForm.conditionKind}
            onChange={(conditionKind) => patchTimer({ conditionKind, conditionArg: "" })}
            options={TIMER_CONDITION_OPTIONS}
          />

          {(timerForm.conditionKind === "sender" || timerForm.conditionKind === "file_changed") && (
            <SettingTextField
              id="timer-condition-arg"
              label={timerForm.conditionKind === "sender" ? "Sender Agent ID" : "Relative Workspace Path"}
              value={timerForm.conditionArg}
              onChange={(conditionArg) => patchTimer({ conditionArg })}
              placeholder={timerForm.conditionKind === "sender" ? "e.g. ag_12345678" : "e.g. dist/build.log"}
              mono
              inputClassName="h-[34px] px-3"
            />
          )}

          <SettingTextareaField
            id="timer-wakeup-prompt"
            label="Wakeup prompt"
            rows={3}
            value={timerForm.prompt}
            onChange={(prompt) => patchTimer({ prompt })}
            placeholder="What should the agent check if this timer elapses?"
          />
        </FieldGroup>
      </AutomationFormDialog>

      {/* Unified Create / Edit Automation Dialog */}
      <AutomationFormDialog
        open={dialogOpen}
        onOpenChange={setDialogOpen}
        title={editingSchedule ? "Edit automation" : "New automation"}
        description={
          editingSchedule
            ? "Update automation schedule and instructions."
            : showHostContext
              ? `Runs in the background on ${activeHostLabel}.`
              : "Create a scheduled background automation."
        }
        descriptionSrOnly={!showHostContext}
        scrollable
        saving={submitting}
        submitDisabled={!effectiveCronExpr || !schedForm.prompt.trim()}
        submitLabel={editingSchedule ? "Save" : "Create"}
        showSpinner
        onSubmit={() => void handleSubmitDialog()}
      >
        <FieldGroup>
          <SettingTextField
            id="schedule-name"
            label="Name"
            value={schedForm.name}
            onChange={(name) => patchSched({ name })}
            placeholder="Optional — auto-named from prompt"
            inputClassName="h-[34px] px-3 text-[13px]"
          />

          <Field>
            <FieldLabel htmlFor="schedule-prompt">Prompt</FieldLabel>
            <Textarea
              id="schedule-prompt"
              autoFocus
              rows={4}
              value={schedForm.prompt}
              onChange={(e) => patchSched({ prompt: e.target.value })}
              onKeyDown={(e) => {
                if ((e.metaKey || e.ctrlKey) && e.key === "Enter") {
                  e.preventDefault();
                  void handleSubmitDialog();
                }
              }}
              placeholder="Describe what the agent should check or run each time…"
              className="resize-none py-2.5 text-[13px] leading-relaxed"
            />
          </Field>

          <div className={cn("grid grid-cols-1 gap-3", !editingSchedule && projectSelectOptions.length > 0 && "sm:grid-cols-2")}>
            {!editingSchedule && projectSelectOptions.length > 0 && (
              <SettingSelectField
                label="Project"
                value={effectiveProjectPath}
                options={projectSelectOptions}
                onChange={(targetProjectPath) => patchSched({ targetProjectPath, worktreeRepoPath: "" })}
                triggerClassName="w-full h-[34px] min-w-0"
                menuClassName="w-[260px]"
              />
            )}
            <SettingSelectField
              label="Schedule"
              value={schedForm.schedulePreset}
              options={SCHEDULE_PRESET_OPTIONS}
              onChange={(val) =>
                patchSched({
                  schedulePreset: val,
                  customCronExpr: val !== CUSTOM_CRON_VALUE ? val : schedForm.customCronExpr,
                })
              }
              triggerClassName="w-full h-[34px] min-w-0"
              menuClassName="w-52"
            />
          </div>

          {schedForm.schedulePreset === CUSTOM_CRON_VALUE && (
            <Field>
              <div className="flex items-center justify-between">
                <FieldLabel htmlFor="schedule-custom-cron">Cron expression</FieldLabel>
                <span className="text-muted-foreground/70 text-[11.5px] font-normal">
                  {formatHumanCadence(schedForm.customCronExpr)}
                </span>
              </div>
              <Input
                id="schedule-custom-cron"
                value={schedForm.customCronExpr}
                onChange={(e) => patchSched({ customCronExpr: e.target.value })}
                placeholder="*/30 * * * * or daily 09:30"
                className="h-[34px] px-3 font-mono text-[12px]"
              />
            </Field>
          )}

          <div className="pt-0.5">
            <button
              type="button"
              onClick={() => patchSched({ advancedOpen: !schedForm.advancedOpen })}
              className="text-muted-foreground hover:text-foreground flex w-full cursor-pointer items-center justify-between gap-3 rounded-lg py-1.5 text-left transition-colors"
            >
              <span className="inline-flex shrink-0 items-center gap-1.5 text-[12px] font-medium">
                <ChevronRight className={cn("size-3.5 transition-transform duration-150", schedForm.advancedOpen && "rotate-90")} />
                <span>Advanced</span>
              </span>
              {!schedForm.advancedOpen && (
                <span className="text-muted-foreground/65 min-w-0 truncate text-[11.5px]">{advancedSummary}</span>
              )}
            </button>

            {schedForm.advancedOpen && (
              <div className="border-border/70 bg-canvas/45 mt-1.5 flex flex-col gap-3 rounded-xl border p-3">
                {!editingSchedule && (
                  <div className={cn("grid grid-cols-1 gap-2.5", profiles.length > 0 ? "sm:grid-cols-3" : "sm:grid-cols-2")}>
                    <SettingSelectField
                      label="Provider"
                      value={schedForm.provider}
                      options={providerSelectOptions}
                      onChange={(provider) => patchSched({ provider })}
                      triggerClassName="w-full h-[30px] min-w-0"
                      menuClassName="w-44"
                    />
                    {profiles.length > 0 && (
                      <SettingSelectField
                        label="Profile"
                        value={schedForm.profileId}
                        options={profileSelectOptions}
                        onChange={(profileId) => patchSched({ profileId })}
                        triggerClassName="w-full h-[30px] min-w-0"
                        menuClassName="w-48"
                      />
                    )}
                    <SettingSelectField
                      label="Permissions"
                      value={schedForm.mode}
                      options={PERMISSION_OPTIONS}
                      onChange={(mode) => patchSched({ mode })}
                      triggerClassName="w-full h-[30px] min-w-0"
                      menuClassName="w-52"
                    />
                  </div>
                )}

                <div className={cn("divide-border/60 divide-y", !editingSchedule && "border-border/60 border-t pt-1")}>
                  {!editingSchedule && (
                    <div className="flex items-center justify-between gap-3 py-2">
                      <div className={cn("min-w-0", !canUseWorktree && "opacity-55")}>
                        <div className="text-foreground text-[12px] font-medium">Isolated Git worktree</div>
                        <div className="text-muted-foreground text-[11px]">
                          {canUseWorktree ? "Run each trigger in a clean worktree branch" : "Selected folder is not a Git repository"}
                        </div>
                      </div>
                      <ToggleSwitch
                        checked={effectiveWorktree}
                        disabled={!canUseWorktree}
                        ariaLabel="Isolated Git worktree"
                        onChange={(worktree) => patchSched({ worktree })}
                      />
                    </div>
                  )}

                  {!editingSchedule && effectiveWorktree && !isDirectGitRepo && nestedRepoSelectOptions.length > 0 && (
                    <div className="flex items-center justify-between gap-3 py-2">
                      <span className="text-muted-foreground text-[12px]">Worktree repo</span>
                      <SettingSelect
                        value={schedForm.worktreeRepoPath || nestedRepoSelectOptions[0].value}
                        options={nestedRepoSelectOptions}
                        onChange={(worktreeRepoPath) => patchSched({ worktreeRepoPath })}
                        triggerClassName="h-[28px] min-w-[150px]"
                        menuClassName="w-56"
                      />
                    </div>
                  )}

                  <div className="flex items-center justify-between gap-3 pt-2">
                    <div className="min-w-0">
                      <div className="text-foreground text-[12px] font-medium">Auto-archive finished runs</div>
                      <div className="text-muted-foreground text-[11px]">
                        Keep the main sidebar clean after each background run
                      </div>
                    </div>
                    <ToggleSwitch
                      checked={schedForm.archiveOnFinish}
                      onChange={(archiveOnFinish) => patchSched({ archiveOnFinish })}
                    />
                  </div>
                </div>
              </div>
            )}
          </div>
        </FieldGroup>
      </AutomationFormDialog>
    </ScrollArea>
  );
}

const ScheduleListRow = memo(function ScheduleListRow({
  sched,
  selectedHostId,
  isExpanded,
  isLoadingRuns,
  runs,
  isConfirmingDelete,
  onToggleExpand,
  onRunNow,
  onTogglePause,
  onEdit,
  onRequestDelete,
  onConfirmDelete,
  onCancelDelete,
}: {
  sched: ScheduleSpec;
  selectedHostId: string | null;
  isExpanded: boolean;
  isLoadingRuns: boolean;
  runs: ScheduleRunRecord[] | undefined;
  isConfirmingDelete: boolean;
  onToggleExpand: () => void;
  onRunNow: () => void;
  onTogglePause: () => void;
  onEdit: () => void;
  onRequestDelete: () => void;
  onConfirmDelete: () => void;
  onCancelDelete: () => void;
}) {
  const isPaused = sched.status === "paused";
  const isCompleted = sched.status === "completed";
  const targetCfg = sched.target.type === "new_agent" ? sched.target : null;
  const projectLabel = targetCfg ? shortWorkspaceName(targetCfg.cwd) : null;
  const statusDotClass =
    sched.status === "active" ? "bg-emerald-500" : isPaused ? "bg-amber-500/85" : "bg-muted-foreground/45";

  return (
    <div>
      <div
        role="button"
        tabIndex={0}
        onClick={onToggleExpand}
        onKeyDown={(e) => {
          if (e.key === "Enter" || e.key === " ") {
            e.preventDefault();
            onToggleExpand();
          }
        }}
        className="group flex cursor-pointer items-center justify-between gap-4 px-4 py-3 transition-colors outline-none hover:bg-black/[0.02] focus-visible:bg-black/[0.03] dark:hover:bg-white/[0.025] dark:focus-visible:bg-white/[0.04]"
      >
        <div className="flex min-w-0 flex-1 items-start gap-2.5">
          <ChevronRight
            className={cn(
              "text-muted-foreground/55 mt-[3px] size-3.5 shrink-0 transition-transform duration-150",
              isExpanded && "rotate-90 text-foreground/75",
            )}
          />
          <div className="flex min-w-0 flex-1 flex-col gap-1">
            <div className="flex flex-wrap items-center gap-x-2 gap-y-1">
              <span title={sched.status} className={cn("size-1.5 shrink-0 rounded-full", statusDotClass)} />
              <span className={cn("truncate text-[13.5px] font-medium", isPaused || isCompleted ? "text-foreground/65" : "text-foreground")}>
                {sched.name}
              </span>
              <span title={sched.cron_expr} className="text-muted-foreground/85 shrink-0 font-mono text-[11px]">
                {formatHumanCadence(sched.cron_expr)}
              </span>
              {projectLabel && (
                <span title={targetCfg?.cwd} className="text-muted-foreground/75 inline-flex max-w-36 items-center gap-1 truncate text-[11.5px]">
                  <Folder className="size-3 shrink-0 opacity-75" />
                  <span className="truncate">{projectLabel}</span>
                </span>
              )}
              {targetCfg?.worktree && (
                <SimpleTooltip label="Isolated Git worktree">
                  <span className="text-muted-foreground/65 inline-flex items-center">
                    <GitBranch className="size-3 shrink-0" />
                  </span>
                </SimpleTooltip>
              )}
            </div>
            <p className="text-muted-foreground/80 truncate text-[12px] leading-snug">{sched.prompt}</p>
          </div>
        </div>

        <div className="flex shrink-0 items-center gap-3" onClick={(e) => e.stopPropagation()}>
          {!isConfirmingDelete && (
            <div className="text-muted-foreground/75 tabular-nums hidden text-right text-[11.5px] sm:block">
              <div>{isPaused ? "Paused" : isCompleted ? "Completed" : `Next ${formatShortTime(sched.next_run_at)}`}</div>
              <div className="text-muted-foreground/55 text-[11px]">
                {sched.run_count === 0 ? "Never run" : `${sched.run_count} ${sched.run_count === 1 ? "run" : "runs"}`}
              </div>
            </div>
          )}

          {selectedHostId && (
            <div
              className={cn(
                "flex items-center gap-0.5 transition-opacity duration-150",
                !isExpanded && !isConfirmingDelete && "opacity-70 group-hover:opacity-100 focus-within:opacity-100",
              )}
            >
              {isConfirmingDelete ? (
                <InlineDeleteConfirm onConfirm={onConfirmDelete} onCancel={onCancelDelete} />
              ) : (
                <>
                  <RowIconAction label="Run now" onClick={onRunNow}>
                    <Zap className="size-3.5 stroke-[1.75]" />
                  </RowIconAction>
                  {!isCompleted && (
                    <RowIconAction label={isPaused ? "Resume" : "Pause"} onClick={onTogglePause}>
                      {isPaused ? <Play className="size-3.5 stroke-[1.75]" /> : <Pause className="size-3.5 stroke-[1.75]" />}
                    </RowIconAction>
                  )}
                  <RowIconAction label="Edit" ariaLabel="Edit automation" onClick={onEdit}>
                    <Pencil className="size-3.5 stroke-[1.75]" />
                  </RowIconAction>
                  <RowIconAction label="Delete" ariaLabel="Delete automation" danger onClick={onRequestDelete}>
                    <Trash2 className="size-3.5 stroke-[1.75]" />
                  </RowIconAction>
                </>
              )}
            </div>
          )}
        </div>
      </div>

      {isExpanded && (
        <div className="border-border/60 bg-canvas/50 flex flex-col gap-3 border-t px-4 py-3 pl-10">
          <p className="text-foreground/85 text-[12.5px] leading-relaxed whitespace-pre-wrap">{sched.prompt}</p>
          {targetCfg && (
            <div className="text-muted-foreground/80 flex flex-wrap items-center gap-x-3 gap-y-1 text-[11.5px]">
              <span title={targetCfg.cwd} className="font-mono">{shortWorkspaceName(targetCfg.cwd)}</span>
              <span>·</span>
              <span>{formatProviderLabel(targetCfg.provider)}</span>
              <span>·</span>
              <span>{formatModeLabel(targetCfg.mode)}</span>
              <span>·</span>
              <span>{targetCfg.worktree ? "Worktree" : "Local"}</span>
              {targetCfg.archive_on_finish && (
                <>
                  <span>·</span>
                  <span>Auto-archive</span>
                </>
              )}
              <span>·</span>
              <span className="font-mono">{sched.cron_expr}</span>
            </div>
          )}

          <div className="border-border/60 flex flex-col gap-1.5 border-t pt-2.5">
            <div className="flex items-center justify-between gap-2">
              <span className="text-muted-foreground/75 text-[11px] font-medium tracking-[0.02em] uppercase">Recent runs</span>
            </div>

            {isLoadingRuns && (!runs || runs.length === 0) ? (
              <div className="text-muted-foreground flex items-center gap-2 py-1 text-[12px]">
                <OrbitSpinner size={12} />
                <span>Loading run history…</span>
              </div>
            ) : !runs || runs.length === 0 ? (
              <div className="text-muted-foreground/75 py-1 text-[12px]">No executions recorded yet.</div>
            ) : (
              <div className="flex flex-col gap-1">
                {runs.map((r) => {
                  const duration = formatRunDuration(r.started_at, r.finished_at);
                  const dotColor =
                    r.status === "succeeded"
                      ? "bg-emerald-500"
                      : r.status === "failed"
                        ? "bg-rose-500"
                        : r.status === "running"
                          ? "bg-sky-500 animate-pulse"
                          : "bg-muted-foreground/45";
                  const note = (r.error || r.summary || "").trim();
                  return (
                    <div key={r.run_id} className="flex items-center justify-between gap-3 py-0.5 text-[12px]">
                      <div className="flex min-w-0 flex-1 items-center gap-2">
                        <span className={cn("size-1.5 shrink-0 rounded-full", dotColor)} />
                        <span className="text-foreground/85 shrink-0 capitalize">{r.status}</span>
                        <span className="text-muted-foreground/75 tabular-nums shrink-0 text-[11.5px]">{formatShortTime(r.started_at)}</span>
                        {duration && <span className="text-muted-foreground/60 tabular-nums shrink-0 text-[11px]">{duration}</span>}
                        {note && (
                          <span title={note} className={cn("min-w-0 truncate text-[11.5px]", r.error ? "text-rose-500/90" : "text-muted-foreground/75")}>
                            — {note}
                          </span>
                        )}
                      </div>
                      {r.agent_id && selectedHostId && <OpenAgentButton hostId={selectedHostId} agentId={r.agent_id} compact />}
                    </div>
                  );
                })}
              </div>
            )}
          </div>
        </div>
      )}
    </div>
  );
});
