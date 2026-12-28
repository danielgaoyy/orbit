import { memo, useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState, useSyncExternalStore } from "react";
import {
  AlertCircle,
  Check,
  CheckCircle2,
  ChevronDown,
  Circle,
  Pause,
  PauseCircle,
  Pencil,
  Play,
  Repeat,
  ShieldCheck,
  Square,
  Target,
  Terminal,
  Timer,
  X,
} from "lucide-react";
import { Button } from "@/components/ui/button";
import { Collapsible, CollapsibleContent, CollapsibleTrigger } from "@/components/ui/collapsible";
import { IconButton } from "@/components/ui/icon-button";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { ScrollArea } from "@/components/ui/scroll-area";
import {
  computeGoalElapsedSecs,
  countGoalCriteria,
  formatGoalDuration,
  isGoalActiveOrPaused,
} from "@/lib/goal-format";
import { useI18n } from "@/lib/i18n";
import { useLiveSecondClock } from "@/lib/live-clock";
import {
  type ConditionalTimerRecord,
  type GoalControlAction,
  type GoalRunRecord,
  type ScheduleSpec,
  type SessionMode,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { cn } from "@/lib/utils";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";
import { selectDockGoalForAgent } from "@/state/selectors/session-selectors";
import {
  GOAL_SUCCEEDED_AUTO_DISMISS_MS,
  createGoalShelfCache,
  reconcileGoalShelf,
  sharedDismissedGoals,
  type GoalShelfPreference,
} from "./composer-goal-shelf-model";

const sessionPreferences = createGoalShelfCache();
const dismissedGoals = sharedDismissedGoals;
const COLLAPSE_HOVER_RESYNC_MS = 220;
const EMPTY_SCHEDULES: ScheduleSpec[] = [];
const EMPTY_TIMERS: ConditionalTimerRecord[] = [];
const EMPTY_WORKSPACE_FILES: readonly string[] = [];

function formatLoopCadence(cronExpr: string): string {
  const trimmed = cronExpr.trim();
  if (trimmed.startsWith("@every ")) {
    const raw = trimmed.slice("@every ".length).trim();
    const secsMatch = /^(\d+)s$/i.exec(raw);
    if (secsMatch) {
      const secs = Number(secsMatch[1]);
      if (secs % 86400 === 0) return `${secs / 86400}d`;
      if (secs % 3600 === 0) return `${secs / 3600}h`;
      if (secs % 60 === 0) return `${secs / 60}m`;
      return `${secs}s`;
    }
    return raw;
  }
  return trimmed;
}

const GoalElapsedLabel = memo(function GoalElapsedLabel({ goal }: { goal: GoalRunRecord }) {
  const isLive = goal.status === "running" || goal.status === "verifying";
  const nowMs = useLiveSecondClock(isLive);
  const secs = computeGoalElapsedSecs(goal, isLive ? nowMs : Date.now());
  return (
    <span className="text-ink-tertiary shrink-0 font-mono text-[11px] tabular-nums">
      {formatGoalDuration(secs)}
    </span>
  );
});

const TimerCountdownLabel = memo(function TimerCountdownLabel({
  fireAtMs,
}: {
  fireAtMs: number;
}) {
  const nowMs = useLiveSecondClock(true);
  const remainSecs = Math.max(0, Math.ceil((fireAtMs - nowMs) / 1000));
  return (
    <span className="text-ink-tertiary shrink-0 font-mono text-[11px] tabular-nums">
      {formatGoalDuration(remainSecs)}
    </span>
  );
});

function GoalStatusIcon({ status }: { status: GoalRunRecord["status"] }) {
  if (status === "running") {
    return (
      <OrbitSpinner size={13} className="text-signal-success size-[13px] motion-reduce:animate-none" />
    );
  }
  if (status === "verifying") {
    return (
      <OrbitSpinner size={13} className="text-signal-info size-[13px] motion-reduce:animate-none" />
    );
  }
  if (status === "paused") {
    return <PauseCircle className="text-signal-warning size-[14px] stroke-[1.8]" />;
  }
  if (status === "succeeded") {
    return <CheckCircle2 className="text-signal-success size-[14px] stroke-[1.8]" />;
  }
  return <Target className="text-ink-tertiary size-[14px] stroke-[1.75]" />;
}

interface ComposerGoalShelfProps {
  hostId: string;
  agentId: string;
  latestTurnAnchorSeq?: number | null;
  hasPendingDecisions: boolean;
}

/**
 * Unified single-row 36px `ComposerStatusShelf` (exported as both `ComposerGoalShelf` and
 * `ComposerStatusShelf` for full backwards compatibility). Consolidates active `/goal` runs,
 * `/loop` session Heartbeat schedules, and armed `/monitor` ConditionalTimers into one
 * non-stacking accordion shelf docked above `OmniComposer`.
 */
export const ComposerGoalShelf = memo(function ComposerGoalShelf({
  hostId,
  agentId,
  latestTurnAnchorSeq = null,
  hasPendingDecisions,
}: ComposerGoalShelfProps) {
  const scope = JSON.stringify([hostId, agentId]);
  return (
    <SessionStatusShelf
      key={scope}
      scope={scope}
      hostId={hostId}
      agentId={agentId}
      latestTurnAnchorSeq={latestTurnAnchorSeq}
      hasPendingDecisions={hasPendingDecisions}
    />
  );
});

export const ComposerStatusShelf = ComposerGoalShelf;

function SessionStatusShelf({
  scope,
  hostId,
  agentId,
  latestTurnAnchorSeq,
  hasPendingDecisions,
}: {
  scope: string;
  hostId: string;
  agentId: string;
  latestTurnAnchorSeq: number | null;
  hasPendingDecisions: boolean;
}) {
  const goal = useOrbitSelector((s) => selectDockGoalForAgent(s.hostDetails[hostId], agentId));
  const agentMode = useOrbitSelector(
    (s): SessionMode | null =>
      s.hostDetails[hostId]?.agents.find((a) => a.agent_id === agentId)?.mode ?? null,
  );
  const allSchedules = useOrbitSelector((s) => s.hostDetails[hostId]?.schedules ?? EMPTY_SCHEDULES);
  const allTimers = useOrbitSelector(
    (s) => s.hostDetails[hostId]?.conditional_timers ?? EMPTY_TIMERS,
  );

  const sessionLoops = useMemo(
    () =>
      allSchedules.filter(
        (sc) =>
          sc.kind === "heartbeat" &&
          sc.target.type === "existing_agent" &&
          sc.target.agent_id === agentId &&
          (sc.status === "active" || sc.status === "paused"),
      ),
    [allSchedules, agentId],
  );

  const sessionTimers = useMemo(
    () =>
      allTimers
        .filter((tm) => tm.agent_id === agentId && tm.state === "armed")
        .sort((a, b) => a.fire_at_ms - b.fire_at_ms),
    [allTimers, agentId],
  );

  const dismissedVersion = useSyncExternalStore(
    dismissedGoals.subscribe,
    dismissedGoals.getVersion,
    dismissedGoals.getVersion,
  );
  const [saved, setSaved] = useState<GoalShelfPreference | null>(() => sessionPreferences.get(scope));
  const [auxOpen, setAuxOpen] = useState(false);

  const isDismissed = useCallback(
    (goalId: string) => dismissedVersion >= 0 && dismissedGoals.has(goalId),
    [dismissedVersion],
  );
  const preference = reconcileGoalShelf(saved, goal, latestTurnAnchorSeq, isDismissed, Date.now());
  if (preference !== saved) setSaved(preference);

  useLayoutEffect(() => {
    sessionPreferences.save(scope, preference);
  }, [scope, preference]);

  const handleDismissSucceeded = useCallback((goalId: string) => {
    dismissedGoals.add(goalId);
    void orbitIpc.updateUiPreferences({ dismissed_goal_ids_add: [goalId] });
    setSaved((prev) =>
      prev && prev.goalId === goalId
        ? { ...prev, open: false, dismissed: true, settledLive: false }
        : prev,
    );
  }, []);

  const visibleGoal = goal && preference && !preference.dismissed ? goal : null;
  if (!visibleGoal && sessionLoops.length === 0 && sessionTimers.length === 0) {
    return null;
  }

  const rawOpen = visibleGoal && preference ? preference.open : auxOpen;
  const open = Boolean(rawOpen && !hasPendingDecisions);

  return (
    <VisibleStatusShelf
      key={visibleGoal?.goal_id ?? `aux-${sessionLoops[0]?.schedule_id ?? sessionTimers[0]?.timer_id ?? scope}`}
      hostId={hostId}
      agentId={agentId}
      agentMode={agentMode}
      goal={visibleGoal}
      preference={visibleGoal ? preference : null}
      loops={sessionLoops}
      timers={sessionTimers}
      open={open}
      hasPendingDecisions={hasPendingDecisions}
      onOpenChange={(nextOpen) => {
        if (hasPendingDecisions) return;
        if (visibleGoal && preference) {
          setSaved({
            ...preference,
            open: nextOpen,
            settledLive: nextOpen ? false : visibleGoal.status === "succeeded",
          });
        } else {
          setAuxOpen(nextOpen);
        }
      }}
      onDismissSucceeded={handleDismissSucceeded}
    />
  );
}

function VisibleStatusShelf({
  hostId,
  agentId,
  agentMode,
  goal,
  preference,
  loops,
  timers,
  open,
  hasPendingDecisions,
  onOpenChange,
  onDismissSucceeded,
}: {
  hostId: string;
  agentId: string;
  agentMode: SessionMode | null;
  goal: GoalRunRecord | null;
  preference: GoalShelfPreference | null;
  loops: ScheduleSpec[];
  timers: ConditionalTimerRecord[];
  open: boolean;
  hasPendingDecisions: boolean;
  onOpenChange: (nextOpen: boolean) => void;
  onDismissSucceeded: (goalId: string) => void;
}) {
  const { t } = useI18n();
  const [hovered, setHovered] = useState(false);
  const [busyAction, setBusyAction] = useState<string | null>(null);
  const containerRef = useRef<HTMLDivElement>(null);
  const triggerRef = useRef<HTMLButtonElement>(null);
  const viewportRef = useRef<HTMLDivElement>(null);

  const isRunning = goal?.status === "running";
  const isVerifying = goal?.status === "verifying";
  const isPaused = goal?.status === "paused";
  const isSucceeded = goal?.status === "succeeded";
  const isGoalControllable = goal ? isGoalActiveOrPaused(goal.status) : false;
  const agentCwd = useOrbitSelector(
    (s): string =>
      s.hostDetails[hostId]?.agents.find((a) => a.agent_id === agentId)?.cwd ?? "",
  );
  const workspaceFiles = useOrbitSelector((s) =>
    agentCwd ? (s.workspaceFilesCache[`${hostId}::${agentCwd}`] ?? EMPTY_WORKSPACE_FILES) : EMPTY_WORKSPACE_FILES,
  );
  const hasGoal = Boolean(goal);
  const hasVerifyCommand = Boolean(goal?.verify_command);
  const [suggestedVerifyCmd, setSuggestedVerifyCmd] = useState<string | null>(null);
  useEffect(() => {
    if (!open || !hasGoal || hasVerifyCommand || !isGoalControllable || !agentCwd) {
      setSuggestedVerifyCmd(null);
      return;
    }
    let cancelled = false;
    const loadSuggestion = async () => {
      if (workspaceFiles.length === 0) {
        await orbitActions.ensureWorkspaceFiles(hostId, agentCwd);
      }
      const suggested = await orbitIpc.suggestWorkspaceVerifyCommand(hostId, agentCwd).catch(() => null);
      if (!cancelled) {
        setSuggestedVerifyCmd(suggested);
      }
    };
    void loadSuggestion();
    return () => {
      cancelled = true;
    };
  }, [agentCwd, hasGoal, hasVerifyCommand, hostId, isGoalControllable, open, workspaceFiles]);
  const primaryLoop = loops[0] ?? null;
  const primaryTimer = timers[0] ?? null;
  const showAutoModePill =
    (Boolean(goal && isGoalControllable) || Boolean(primaryLoop && primaryLoop.status === "active")) &&
    agentMode === "default";

  useLayoutEffect(() => {
    if (!open && viewportRef.current?.contains(document.activeElement)) {
      triggerRef.current?.focus({ preventScroll: true });
    }
  }, [open]);

  useEffect(() => {
    if (open) return;
    const syncHover = () => {
      setHovered(Boolean(containerRef.current?.matches(":hover")));
    };
    const raf = window.requestAnimationFrame(syncHover);
    const settleTimer = window.setTimeout(syncHover, COLLAPSE_HOVER_RESYNC_MS);
    return () => {
      window.cancelAnimationFrame(raf);
      window.clearTimeout(settleTimer);
    };
  }, [open]);

  const shouldScheduleAutoDismiss = Boolean(
    goal &&
      preference?.settledLive &&
      isSucceeded &&
      loops.length === 0 &&
      timers.length === 0 &&
      !open &&
      !hovered &&
      !hasPendingDecisions,
  );
  useEffect(() => {
    if (!shouldScheduleAutoDismiss || !goal) return;
    const timer = window.setTimeout(() => {
      onDismissSucceeded(goal.goal_id);
    }, GOAL_SUCCEEDED_AUTO_DISMISS_MS);
    return () => window.clearTimeout(timer);
  }, [shouldScheduleAutoDismiss, goal, onDismissSucceeded]);

  const runAction = async (key: string, fn: () => Promise<unknown>) => {
    if (busyAction !== null) return;
    setBusyAction(key);
    try {
      await fn();
    } finally {
      setBusyAction(null);
    }
  };

  const handleGoalControl = (action: GoalControlAction) => {
    if (!goal) return;
    void runAction(`goal:${action}`, () => orbitActions.controlGoalRun(hostId, goal.goal_id, action));
  };

  const handleSwitchToAuto = () => {
    void runAction("mode:auto", async () => {
      await orbitIpc.setSessionMode(hostId, agentId, "auto");
      await orbitIpc.refreshHost(hostId).catch(() => {});
    });
  };

  const { passed, total } = goal ? countGoalCriteria(goal) : { passed: 0, total: 0 };
  const goalStatusLabel = isVerifying
    ? t("goal.dockVerifying")
    : isPaused
      ? t("goal.dockPaused")
      : isSucceeded
        ? t("goal.dockSucceeded")
        : t("goal.dockRunning");

  return (
    <div className="w-full px-[24px] pb-2">
      <Collapsible
        ref={containerRef}
        data-slot={goal ? "composer-goal-shelf" : "composer-status-shelf"}
        open={open}
        onOpenChange={onOpenChange}
        onMouseEnter={() => setHovered(true)}
        onMouseLeave={() => setHovered(false)}
        className={cn(
          "composer-queue-surface orbit-stage-enter mx-auto w-full max-w-[var(--orbit-stage-max-w,740px)] overflow-hidden rounded-2xl transition-[opacity,border-color] duration-180 ease-[var(--ease-out-quart)]",
          (isPaused || (!goal && primaryLoop?.status === "paused")) &&
            "border-signal-warning-border/75",
          hasPendingDecisions && "opacity-75",
        )}
      >
        <div
          className={cn(
            "flex items-center transition-colors",
            !hasPendingDecisions && "hover:bg-accent/45",
          )}
        >
          <CollapsibleTrigger
            ref={triggerRef}
            aria-disabled={hasPendingDecisions || undefined}
            onClick={(e) => {
              if (e.detail > 0) e.currentTarget.blur();
            }}
            className="group/goal flex min-h-[36px] min-w-0 flex-1 cursor-pointer items-center gap-2 pr-2 pl-[14px] text-left text-[13px] outline-none focus-visible:ring-2 focus-visible:ring-ring/50 focus-visible:ring-inset aria-disabled:cursor-default"
          >
            {goal ? (
              <>
                <span aria-hidden="true" className="flex size-4 shrink-0 items-center justify-center">
                  <GoalStatusIcon status={goal.status} />
                </span>
                <span
                  className={cn(
                    "shrink-0 font-medium",
                    isPaused
                      ? "text-signal-warning"
                      : isSucceeded
                        ? "text-signal-success"
                        : "text-ink-primary",
                  )}
                >
                  {goalStatusLabel}
                </span>
                {!open && (
                  <>
                    <span aria-hidden="true" className="text-ink-faint shrink-0">·</span>
                    <span
                      className={cn(
                        "min-w-0 flex-1 truncate",
                        isRunning || isVerifying ? "text-ink-secondary" : "text-ink-tertiary",
                      )}
                    >
                      {goal.objective}
                    </span>
                  </>
                )}
                {open && <span className="min-w-0 flex-1" />}
                {loops.length > 0 && (
                  <span className="bg-surface-recessed text-ink-muted inline-flex shrink-0 items-center gap-1 rounded-full px-2 py-0.5 text-[11px]">
                    <Repeat className="size-3" />
                    <span>{formatLoopCadence(loops[0].cron_expr)}</span>
                  </span>
                )}
                {timers.length > 0 && (
                  <span className="bg-surface-recessed text-ink-muted inline-flex shrink-0 items-center gap-1 rounded-full px-2 py-0.5 text-[11px]">
                    <Timer className="size-3" />
                    <TimerCountdownLabel fireAtMs={timers[0].fire_at_ms} />
                  </span>
                )}
                {total > 0 && (
                  <span
                    title={t("goal.criteriaProgress", { done: passed, total })}
                    className="text-ink-tertiary shrink-0 font-mono text-[11px] tabular-nums"
                  >
                    {passed}/{total}
                  </span>
                )}
                <GoalElapsedLabel goal={goal} />
              </>
            ) : primaryLoop ? (
              <>
                <span aria-hidden="true" className="flex size-4 shrink-0 items-center justify-center">
                  <Repeat
                    className={cn(
                      "size-[13.5px] stroke-[1.8]",
                      primaryLoop.status === "paused" ? "text-signal-warning" : "text-signal-info",
                    )}
                  />
                </span>
                <span
                  className={cn(
                    "shrink-0 font-medium",
                    primaryLoop.status === "paused" ? "text-signal-warning" : "text-ink-primary",
                  )}
                >
                  {primaryLoop.status === "paused"
                    ? t("composer.shelfLoopPaused")
                    : t("composer.shelfLoopRunning")}
                </span>
                <span className="bg-surface-recessed text-ink-secondary shrink-0 rounded px-1.5 py-0.5 font-mono text-[11px]">
                  {formatLoopCadence(primaryLoop.cron_expr)}
                </span>
                {!open && (
                  <span className="text-ink-secondary min-w-0 flex-1 truncate">
                    {primaryLoop.prompt}
                  </span>
                )}
                {open && <span className="min-w-0 flex-1" />}
                {timers.length > 0 && (
                  <span className="bg-surface-recessed text-ink-muted inline-flex shrink-0 items-center gap-1 rounded-full px-2 py-0.5 text-[11px]">
                    <Timer className="size-3" />
                    <TimerCountdownLabel fireAtMs={timers[0].fire_at_ms} />
                  </span>
                )}
              </>
            ) : primaryTimer ? (
              <>
                <span aria-hidden="true" className="flex size-4 shrink-0 items-center justify-center">
                  <Timer className="text-signal-info size-[14px] stroke-[1.8]" />
                </span>
                <span className="text-ink-primary shrink-0 font-medium">
                  {t("composer.shelfMonitorArmed")}
                </span>
                {!open && (
                  <>
                    <span aria-hidden="true" className="text-ink-faint shrink-0">·</span>
                    <span className="text-ink-secondary min-w-0 flex-1 truncate">
                      {primaryTimer.prompt}
                    </span>
                  </>
                )}
                {open && <span className="min-w-0 flex-1" />}
                <TimerCountdownLabel fireAtMs={primaryTimer.fire_at_ms} />
              </>
            ) : null}
            <ChevronDown
              aria-hidden="true"
              className="text-ink-muted size-3.5 shrink-0 duration-180 ease-[var(--ease-panel)] group-aria-expanded/goal:rotate-180 motion-safe:transition-transform"
            />
          </CollapsibleTrigger>

          <div className="mr-1.5 flex shrink-0 items-center gap-0.5">
            {showAutoModePill && (
              <button
                type="button"
                title={t("composer.shelfSwitchToAutoHint")}
                disabled={busyAction !== null}
                onClick={handleSwitchToAuto}
                className="bg-signal-info-bg text-signal-info hover:bg-signal-info/20 mr-1 inline-flex cursor-pointer items-center gap-1 rounded-full px-2 py-0.5 text-[11px] font-medium transition-colors disabled:opacity-50"
              >
                <ShieldCheck className="size-3" />
                <span>{t("composer.shelfSwitchToAuto")}</span>
              </button>
            )}

            {goal ? (
              <>
                {isGoalControllable && !isVerifying && goal.verify_command && (
                  <IconButton
                    size="xs"
                    tooltip={t("overview.verifyNow")}
                    tooltipSide="top"
                    disabled={busyAction !== null}
                    onClick={() => handleGoalControl("verify_now")}
                  >
                    <CheckCircle2 className="size-3" />
                  </IconButton>
                )}
                {isGoalControllable && !isVerifying && (
                  <IconButton
                    size="xs"
                    tooltip={isPaused ? t("overview.resumeGoal") : t("overview.pauseGoal")}
                    tooltipSide="top"
                    disabled={busyAction !== null}
                    onClick={() => handleGoalControl(isPaused ? "resume" : "pause")}
                  >
                    {isPaused ? <Play className="size-3" /> : <Pause className="size-3" />}
                  </IconButton>
                )}
                {isGoalControllable && (
                  <IconButton
                    size="xs"
                    tooltip={t("goal.editAction")}
                    tooltipSide="top"
                    disabled={busyAction !== null}
                    onClick={() => orbitActions.openGoalEditDialog(hostId, goal)}
                  >
                    <Pencil className="size-3" />
                  </IconButton>
                )}
                {isGoalControllable && (
                  <IconButton
                    size="xs"
                    tone="danger"
                    tooltip={t("overview.stopGoal")}
                    tooltipSide="top"
                    disabled={busyAction !== null}
                    onClick={() => handleGoalControl("cancel")}
                  >
                    <Square className="size-[9px] fill-current" />
                  </IconButton>
                )}
                {isSucceeded && (
                  <IconButton
                    size="xs"
                    tooltip={t("plan.dismiss")}
                    tooltipSide="top"
                    onClick={() => onDismissSucceeded(goal.goal_id)}
                  >
                    <X className="size-3" />
                  </IconButton>
                )}
              </>
            ) : primaryLoop ? (
              <>
                <IconButton
                  size="xs"
                  tooltip={
                    primaryLoop.status === "paused"
                      ? t("composer.toastLoopResumed")
                      : t("composer.toastLoopPaused")
                  }
                  tooltipSide="top"
                  disabled={busyAction !== null}
                  onClick={() =>
                    void runAction(`loop:toggle:${primaryLoop.schedule_id}`, async () => {
                      if (primaryLoop.status === "paused") {
                        await orbitIpc.resumeSchedule(hostId, primaryLoop.schedule_id);
                      } else {
                        await orbitIpc.pauseSchedule(hostId, primaryLoop.schedule_id);
                      }
                      await orbitIpc.refreshHost(hostId).catch(() => {});
                    })
                  }
                >
                  {primaryLoop.status === "paused" ? (
                    <Play className="size-3" />
                  ) : (
                    <Pause className="size-3" />
                  )}
                </IconButton>
                <IconButton
                  size="xs"
                  tone="danger"
                  tooltip={t("composer.toastLoopStopped")}
                  tooltipSide="top"
                  disabled={busyAction !== null}
                  onClick={() =>
                    void runAction(`loop:del:${primaryLoop.schedule_id}`, async () => {
                      await orbitIpc.deleteSchedule(hostId, primaryLoop.schedule_id);
                      await orbitIpc.refreshHost(hostId).catch(() => {});
                    })
                  }
                >
                  <Square className="size-[9px] fill-current" />
                </IconButton>
              </>
            ) : primaryTimer ? (
              <IconButton
                size="xs"
                tone="danger"
                tooltip={t("composer.toastMonitorStopped")}
                tooltipSide="top"
                disabled={busyAction !== null}
                onClick={() =>
                  void runAction(`timer:cancel:${primaryTimer.timer_id}`, async () => {
                    await orbitIpc.cancelConditionalTimer(hostId, primaryTimer.timer_id);
                    await orbitIpc.refreshHost(hostId).catch(() => {});
                  })
                }
              >
                <X className="size-3" />
              </IconButton>
            ) : null}
          </div>
        </div>

        <CollapsibleContent className="motion-reduce:transition-none">
          <div className="border-border-subtle/80 border-t">
            <ScrollArea
              viewportRef={viewportRef}
              viewportClassName="max-h-[240px] overscroll-contain"
            >
              <div className="space-y-2.5 px-[14px] py-2.5 text-[13px] leading-[1.45]">
                {goal && (
                  <div className="space-y-2.5">
                    <p className="text-ink-primary break-words whitespace-pre-wrap select-text">
                      {goal.objective}
                    </p>

                    {isPaused && (goal.pause_reason || !goal.paused_by_user) && (
                      <div className="border-signal-warning-border bg-signal-warning-bg/55 flex items-start justify-between gap-2.5 rounded-[10px] border px-2.5 py-2 text-[12px]">
                        <div className="flex min-w-0 items-start gap-2">
                          <AlertCircle className="text-signal-warning mt-0.5 size-3.5 shrink-0" />
                          <div className="min-w-0 space-y-0.5">
                            {goal.pause_reason && (
                              <div className="text-ink-primary break-words">{goal.pause_reason}</div>
                            )}
                            {!goal.paused_by_user && (
                              <div className="text-ink-tertiary">{t("goal.autoResumeHint")}</div>
                            )}
                          </div>
                        </div>
                        <Button
                          type="button"
                          size="xs"
                          variant="outline"
                          disabled={busyAction !== null}
                          onClick={() => handleGoalControl("resume")}
                          className="shrink-0"
                        >
                          <Play className="mr-1 size-3" />
                          {t("goal.resumeShort")}
                        </Button>
                      </div>
                    )}

                    {total > 0 && (
                      <ul className="space-y-1">
                        {goal.criteria.map((c) => (
                          <li
                            key={c.id}
                            className="flex items-start gap-2 text-[12.5px] leading-[1.4]"
                          >
                            <span className="mt-[2px] flex size-[14px] shrink-0 items-center justify-center">
                              {c.passed ? (
                                <span className="bg-signal-success/14 text-signal-success flex size-[14px] items-center justify-center rounded-full">
                                  <Check className="size-[9px] stroke-[2.6]" />
                                </span>
                              ) : (
                                <Circle className="text-ink-faint size-[12px] stroke-[1.7]" />
                              )}
                            </span>
                            <span
                              className={cn(
                                "min-w-0 flex-1 break-words",
                                c.passed
                                  ? "text-ink-tertiary decoration-ink-faint/70 line-through"
                                  : "text-ink-secondary",
                              )}
                            >
                              {c.label}
                            </span>
                          </li>
                        ))}
                      </ul>
                    )}

                    {!goal.verify_command && suggestedVerifyCmd && (
                      <div className="bg-surface-recessed border-border-subtle/80 flex items-center justify-between gap-2 rounded-[9px] border px-2.5 py-1.5 text-[11.5px]">
                        <div className="flex min-w-0 items-center gap-1.5">
                          <Terminal className="text-ink-muted size-3 shrink-0" />
                          <span className="text-ink-tertiary shrink-0">Suggested verify:</span>
                          <code className="text-ink-primary truncate font-mono">
                            $ {suggestedVerifyCmd}
                          </code>
                        </div>
                        <button
                          type="button"
                          disabled={busyAction !== null}
                          onClick={() =>
                            void runAction("goal:apply-verify", async () => {
                              await orbitActions.updateGoalRun({
                                hostId,
                                goalId: goal.goal_id,
                                verifyCommand: suggestedVerifyCmd,
                              });
                            })
                          }
                          className="bg-surface-raised border-border-subtle text-ink-primary hover:bg-accent shrink-0 cursor-pointer rounded-md border px-2 py-0.5 text-[11px] font-medium transition-colors disabled:opacity-50"
                        >
                          Use command
                        </button>
                      </div>
                    )}

                    {goal.verify_command && (
                      <div className="space-y-1">
                        <div className="flex items-center gap-2 text-[11.5px]">
                          <Terminal className="text-ink-muted size-3 shrink-0" />
                          <code className="text-ink-secondary min-w-0 flex-1 truncate font-mono">
                            $ {goal.verify_command}
                          </code>
                          {goal.last_verify_exit_code != null && (
                            <span
                              className={cn(
                                "shrink-0 rounded px-1.5 py-0.5 font-mono text-[10.5px] tabular-nums",
                                goal.last_verify_exit_code === 0
                                  ? "bg-signal-success/12 text-signal-success"
                                  : "bg-signal-danger-bg text-signal-danger",
                              )}
                            >
                              exit {goal.last_verify_exit_code}
                            </span>
                          )}
                        </div>
                        {goal.last_verify_exit_code != null &&
                          goal.last_verify_exit_code !== 0 &&
                          goal.last_verify_output && (
                            <pre className="orbit-native-scroll bg-surface-sunken/70 border-border-subtle/70 text-ink-tertiary max-h-[84px] overflow-auto rounded-[8px] border px-2 py-1.5 font-mono text-[11px] leading-[1.4] break-all whitespace-pre-wrap">
                              {goal.last_verify_output.trim().slice(-600)}
                            </pre>
                          )}
                      </div>
                    )}
                  </div>
                )}

                {loops.length > 0 && (
                  <div
                    className={cn(
                      "space-y-1.5",
                      goal && "border-border-subtle/70 border-t pt-2",
                    )}
                  >
                    {loops.map((loop) => (
                      <div
                        key={loop.schedule_id}
                        className="flex items-center justify-between gap-2 text-[12px]"
                      >
                        <div className="flex min-w-0 flex-1 items-center gap-2">
                          <Repeat className="text-ink-muted size-3.5 shrink-0" />
                          <span className="bg-surface-recessed text-ink-secondary shrink-0 rounded px-1.5 py-0.5 font-mono text-[11px]">
                            {formatLoopCadence(loop.cron_expr)}
                          </span>
                          <span className="text-ink-primary min-w-0 flex-1 truncate">
                            {loop.prompt}
                          </span>
                          {isGoalControllable && (
                            <span className="bg-signal-warning-bg text-signal-warning shrink-0 rounded px-1.5 py-0.5 text-[10.5px]">
                              {t("composer.shelfLoopSuspendedByGoal")}
                            </span>
                          )}
                          <span className="text-ink-tertiary shrink-0 font-mono text-[11px] tabular-nums">
                            {loop.max_runs != null
                              ? `${loop.run_count}/${loop.max_runs}`
                              : `#${loop.run_count}`}
                          </span>
                        </div>
                        <div className="flex shrink-0 items-center gap-0.5">
                          <IconButton
                            size="xs"
                            tooltip={
                              loop.status === "paused"
                                ? t("composer.toastLoopResumed")
                                : t("composer.toastLoopPaused")
                            }
                            tooltipSide="top"
                            disabled={busyAction !== null}
                            onClick={() =>
                              void runAction(`loop:toggle:${loop.schedule_id}`, async () => {
                                if (loop.status === "paused") {
                                  await orbitIpc.resumeSchedule(hostId, loop.schedule_id);
                                } else {
                                  await orbitIpc.pauseSchedule(hostId, loop.schedule_id);
                                }
                                await orbitIpc.refreshHost(hostId).catch(() => {});
                              })
                            }
                          >
                            {loop.status === "paused" ? (
                              <Play className="size-3" />
                            ) : (
                              <Pause className="size-3" />
                            )}
                          </IconButton>
                          <IconButton
                            size="xs"
                            tone="danger"
                            tooltip={t("composer.toastLoopStopped")}
                            tooltipSide="top"
                            disabled={busyAction !== null}
                            onClick={() =>
                              void runAction(`loop:del:${loop.schedule_id}`, async () => {
                                await orbitIpc.deleteSchedule(hostId, loop.schedule_id);
                                await orbitIpc.refreshHost(hostId).catch(() => {});
                              })
                            }
                          >
                            <Square className="size-[9px] fill-current" />
                          </IconButton>
                        </div>
                      </div>
                    ))}
                  </div>
                )}

                {timers.length > 0 && (
                  <div
                    className={cn(
                      "space-y-1.5",
                      (goal || loops.length > 0) && "border-border-subtle/70 border-t pt-2",
                    )}
                  >
                    {timers.map((tm) => (
                      <div
                        key={tm.timer_id}
                        className="flex items-center justify-between gap-2 text-[12px]"
                      >
                        <div className="flex min-w-0 flex-1 items-center gap-2">
                          <Timer className="text-signal-info size-3.5 shrink-0" />
                          <span className="text-ink-primary min-w-0 flex-1 truncate">
                            {tm.prompt}
                          </span>
                          <TimerCountdownLabel fireAtMs={tm.fire_at_ms} />
                        </div>
                        <IconButton
                          size="xs"
                          tone="danger"
                          tooltip={t("composer.toastMonitorStopped")}
                          tooltipSide="top"
                          disabled={busyAction !== null}
                          onClick={() =>
                            void runAction(`timer:cancel:${tm.timer_id}`, async () => {
                              await orbitIpc.cancelConditionalTimer(hostId, tm.timer_id);
                              await orbitIpc.refreshHost(hostId).catch(() => {});
                            })
                          }
                        >
                          <X className="size-3" />
                        </IconButton>
                      </div>
                    ))}
                  </div>
                )}
              </div>
            </ScrollArea>
          </div>
        </CollapsibleContent>
      </Collapsible>
    </div>
  );
}
