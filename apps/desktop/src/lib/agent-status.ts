import type {
  AgentActivityState,
  AgentCardView,
  AgentWaitingSummary,
  ForegroundTurnPhase,
} from "./ipc/types.ts";

type AgentStatusLike = Partial<
  Pick<
    AgentCardView,
    | "status"
    | "session_tier"
    | "activity_state"
    | "foreground_phase"
    | "status_label"
    | "is_running"
    | "is_foreground_running"
    | "is_background_waiting"
    | "is_timer_waiting"
    | "is_async_work_running"
    | "is_session_in_flight"
    | "has_background_tasks"
    | "has_armed_timers"
    | "has_running_subagents"
    | "has_pending_async_work"
    | "waiting_on"
    | "is_awaiting_permission"
    | "archived_at_rfc3339"
  >
>;

function isLegacyTimerWaitingLabel(lbl: string): boolean {
  return /^waiting\b.*\btimers?\b/i.test(lbl);
}

function isLegacyAnyWaitingLabel(lbl: string): boolean {
  return (
    /^waiting\b/i.test(lbl) ||
    /^running\s*\(.*background task/i.test(lbl) ||
    /^background task$/i.test(lbl)
  );
}

function resolveWaitingActivityFromSummary(w: AgentWaitingSummary | null | undefined): AgentActivityState | null {
  if (!w) return null;
  if (w.subagents > 0) return "waiting_for_subagent";
  if (w.background_tasks > 0) return "waiting_for_background_task";
  if (w.goals > 0) return "waiting_for_goal";
  if (w.timers > 0) return "waiting_for_timer";
  return null;
}

/**
 * Resolves the canonical single-source-of-truth `AgentActivityState` for any `AgentCardView`,
 * preferring the Rust-projected `activity_state` and cleanly falling back for legacy remote daemons
 * or partial test fixtures.
 */
export function getAgentActivityState(agent: AgentStatusLike | null | undefined): AgentActivityState {
  if (!agent) return "idle";
  if (agent.archived_at_rfc3339) return "closed";
  if (agent.activity_state) {
    return agent.activity_state;
  }
  const st = agent.status;
  if (st) {
    switch (st.state) {
      case "closed":
        return "closed";
      case "error":
        return "error";
      case "awaiting_permission":
        return "awaiting_permission";
      case "initializing":
        return "initializing";
      case "running":
        return agent.foreground_phase === "thinking" ? "thinking" : "working";
      case "autonomous_wakeup": {
        const src = typeof st.source === "string" ? st.source.trim() : "";
        if (src.startsWith("waiting:")) {
          const fromSummary = resolveWaitingActivityFromSummary(agent.waiting_on);
          if (fromSummary) return fromSummary;
          if (
            agent.has_background_tasks === false &&
            !agent.has_armed_timers &&
            !agent.has_running_subagents &&
            !agent.has_pending_async_work
          ) {
            return "idle";
          }
          if (/\btimers?\b/i.test(src) && !/background/i.test(src)) return "waiting_for_timer";
          return "waiting_for_background_task";
        }
        return agent.foreground_phase === "thinking" ? "thinking" : "working";
      }
      case "waiting": {
        const fromStatus = resolveWaitingActivityFromSummary(st.waiting_on);
        const fromCard = resolveWaitingActivityFromSummary(agent.waiting_on);
        return fromCard ?? fromStatus ?? "waiting_for_background_task";
      }
      case "idle":
        break;
    }
  }
  if (agent.is_awaiting_permission) return "awaiting_permission";
  if (agent.is_foreground_running === true) {
    return agent.foreground_phase === "thinking" ? "thinking" : "working";
  }
  const lbl = (agent.status_label ?? "").trim();
  if (
    agent.is_running === true &&
    agent.is_foreground_running !== false &&
    agent.has_background_tasks !== true &&
    agent.is_background_waiting !== true &&
    !isLegacyAnyWaitingLabel(lbl)
  ) {
    return agent.foreground_phase === "thinking" ? "thinking" : "working";
  }
  const fromSummary = resolveWaitingActivityFromSummary(agent.waiting_on);
  if (fromSummary) return fromSummary;
  if (agent.has_running_subagents) return "waiting_for_subagent";
  if (agent.has_background_tasks) return "waiting_for_background_task";
  if (agent.has_armed_timers) return "waiting_for_timer";
  if (isLegacyAnyWaitingLabel(lbl)) {
    return isLegacyTimerWaitingLabel(lbl) ? "waiting_for_timer" : "waiting_for_background_task";
  }
  return "idle";
}

export function isAgentActivityWaiting(state: AgentActivityState | null | undefined): boolean {
  return (
    state === "waiting_for_subagent" ||
    state === "waiting_for_background_task" ||
    state === "waiting_for_timer" ||
    state === "waiting_for_goal"
  );
}

export function isAgentThinking(agent: AgentStatusLike | null | undefined): boolean {
  if (!agent) return false;
  return getAgentActivityState(agent) === "thinking";
}

export function getAgentForegroundPhase(
  agent: AgentStatusLike | null | undefined,
): ForegroundTurnPhase | null {
  if (!agent) return null;
  if (!isAgentForegroundRunning(agent)) return null;
  if (agent.foreground_phase) return agent.foreground_phase;
  return agent.activity_state === "thinking" ? "thinking" : null;
}

/**
 * Returns true when an agent's foreground turn has finished and it is actively waiting on
 * non-timer asynchronous background tasks (e.g. a running build or test command).
 * Timer-only waits (`waiting_for_timer`) and subagent-only waits (`waiting_for_subagent`)
 * return `false` here.
 */
export function isAgentBackgroundWaiting(agent: AgentStatusLike | null | undefined): boolean {
  if (!agent) return false;
  const act = getAgentActivityState(agent);
  if (act === "initializing" || act === "thinking" || act === "working") return false;
  if (act === "waiting_for_background_task") return true;
  if (agent.waiting_on) {
    return agent.waiting_on.background_tasks > 0;
  }
  if (typeof agent.has_background_tasks === "boolean") {
    return agent.has_background_tasks;
  }
  const lbl = (agent.status_label ?? "").trim();
  return isLegacyAnyWaitingLabel(lbl) && !isLegacyTimerWaitingLabel(lbl);
}

/**
 * Returns true ONLY when a foreground turn or active autonomous wakeup is actively executing.
 * Passive waiting states (timers, background tasks, subagents, goals) NEVER block sending new
 * prompts or draining prompt queues.
 */
export function isAgentForegroundRunning(agent: AgentStatusLike | null | undefined): boolean {
  if (!agent) return false;
  const act = getAgentActivityState(agent);
  return act === "initializing" || act === "thinking" || act === "working";
}

export type PromptDispatchMode =
  | "send_idle"
  | "steer"
  | "enqueue_server"
  | "enqueue_local";

/**
 * Returns true when an agent's current turn is actively executing in the foreground or blocked
 * on an unanswered approval/question card. Pure passive waiting states (`waiting_for_*`) are
 * NOT turn-busy and accept prompts directly.
 */
export function isAgentTurnBusy(agent: AgentStatusLike | null | undefined): boolean {
  return isAgentForegroundRunning(agent) || getAgentActivityState(agent) === "awaiting_permission";
}

/**
 * Unified send/queue/steer dispatch contract shared across OmniComposer, Voice commands,
 * inline code edits, `/compact`, Personal Agent Control View, and live watch panes.
 *
 * Option A permission-gate contract: while `agent.is_awaiting_permission` is true, prompt
 * submission MUST ALWAYS enqueue safely (never steer or interrupt), regardless of `wantsSteer`.
 */
export function resolvePromptDispatchMode(
  agent: AgentStatusLike | null | undefined,
  supportsServerQueue: boolean,
  wantsSteer: boolean,
): PromptDispatchMode {
  const foregroundRunning = isAgentForegroundRunning(agent);
  const awaitingPermission =
    Boolean(agent?.is_awaiting_permission) ||
    getAgentActivityState(agent) === "awaiting_permission";
  if (!foregroundRunning && !awaitingPermission) {
    return "send_idle";
  }
  if (wantsSteer && !awaitingPermission) {
    return "steer";
  }
  return supportsServerQueue ? "enqueue_server" : "enqueue_local";
}

/**
 * Returns true when an agent currently has armed background timers/schedules/conditional waits
 * while not running in the foreground (so UI can show a restrained AlarmClock glyph without a spinner).
 */
export function isAgentTimerWaiting(agent: AgentStatusLike | null | undefined): boolean {
  if (!agent) return false;
  if (agent.archived_at_rfc3339) return false;
  if (typeof agent.is_timer_waiting === "boolean") {
    return agent.is_timer_waiting;
  }
  if (isAgentForegroundRunning(agent)) return false;
  const act = getAgentActivityState(agent);
  if (act === "waiting_for_timer") return true;
  if (agent.waiting_on) {
    return agent.waiting_on.timers > 0;
  }
  if (typeof agent.has_armed_timers === "boolean") {
    return agent.has_armed_timers;
  }
  return isLegacyTimerWaitingLabel((agent.status_label ?? "").trim());
}

export function isAgentWaitingForSubagents(agent: AgentStatusLike | null | undefined): boolean {
  if (!agent) return false;
  if (isAgentForegroundRunning(agent)) return false;
  const act = getAgentActivityState(agent);
  if (act === "waiting_for_subagent") return true;
  return Boolean(agent.has_running_subagents) || (agent.waiting_on?.subagents ?? 0) > 0;
}

/**
 * Returns true when an agent has active non-timer asynchronous work in flight (running subagents,
 * blocking background command tasks, cross-host finish subscriptions, active Goal verification,
 * or the daemon's post-subagent handoff grace window) and should display an active spinner.
 */
export function isAgentAsyncWorkRunning(
  agent: AgentStatusLike | null | undefined,
  extraHasRunningSubagents = false,
): boolean {
  if (!agent) return false;
  if (agent.archived_at_rfc3339) return false;
  if (extraHasRunningSubagents) {
    return true;
  }
  if (typeof agent.is_async_work_running === "boolean") {
    return agent.is_async_work_running;
  }
  const act = getAgentActivityState(agent);
  if (
    act === "waiting_for_subagent" ||
    act === "waiting_for_background_task" ||
    act === "waiting_for_goal"
  ) {
    return true;
  }
  if (act === "waiting_for_timer") {
    return false;
  }
  const w = agent.waiting_on;
  if (w) {
    if (w.subagents > 0 || w.background_tasks > 0 || w.goals > 0) {
      return true;
    }
    if (w.timers > 0) {
      return false;
    }
  }
  const timerWaiting = isAgentTimerWaiting(agent);
  const bgWaiting = isAgentBackgroundWaiting(agent);
  const runningSubagents = Boolean(agent.has_running_subagents);
  if (runningSubagents || bgWaiting) {
    return true;
  }
  return Boolean(agent.has_pending_async_work) && !timerWaiting;
}

/**
 * Returns true while a session is logically still in flight and has NOT settled yet — covering
 * foreground turns, running subagents, background command tasks, armed timers, active goals,
 * cross-host finish subscriptions, and the handoff coalescing grace window.
 */
export function isAgentSessionInFlight(
  agent: AgentStatusLike | null | undefined,
  extraHasRunningSubagents = false,
): boolean {
  if (!agent) return false;
  if (agent.archived_at_rfc3339) return false;
  if (extraHasRunningSubagents) {
    return true;
  }
  if (typeof agent.is_session_in_flight === "boolean") {
    return agent.is_session_in_flight;
  }
  const act = getAgentActivityState(agent);
  return (
    act === "initializing" ||
    act === "thinking" ||
    act === "working" ||
    isAgentActivityWaiting(act) ||
    extraHasRunningSubagents ||
    Boolean(agent.has_running_subagents) ||
    isAgentBackgroundWaiting(agent) ||
    isAgentTimerWaiting(agent) ||
    Boolean(agent.has_pending_async_work)
  );
}
