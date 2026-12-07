import type { AgentCardView } from "./orbit-ipc.ts";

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

/**
 * Returns true when an agent's foreground turn has finished and it is actively waiting on
 * non-timer asynchronous background tasks (e.g. a running build or test command).
 * Timer-only waits (`waiting:1 timer`) return `false` here and are reported by `isAgentTimerWaiting`.
 * Includes a legacy fallback for older remote daemons that don't yet emit `has_background_tasks`.
 */
export function isAgentBackgroundWaiting(
  agent:
    | (Pick<AgentCardView, "has_background_tasks" | "status_label"> &
        Partial<Pick<AgentCardView, "is_foreground_running">>)
    | null
    | undefined,
): boolean {
  if (!agent) return false;
  if (agent.is_foreground_running === true) return false;
  if (typeof agent.has_background_tasks === "boolean") {
    return agent.has_background_tasks;
  }
  const lbl = (agent.status_label ?? "").trim();
  return isLegacyAnyWaitingLabel(lbl) && !isLegacyTimerWaitingLabel(lbl);
}

/**
 * Returns true ONLY when a foreground turn or active autonomous wakeup is actively executing.
 * Background-only waiting states never block sending new user prompts or draining prompt queues.
 */
export function isAgentForegroundRunning(
  agent:
    | (Pick<AgentCardView, "is_running" | "has_background_tasks" | "status_label"> &
        Partial<Pick<AgentCardView, "is_foreground_running">>)
    | null
    | undefined,
): boolean {
  if (!agent) return false;
  if (typeof agent.is_foreground_running === "boolean") {
    return agent.is_foreground_running;
  }
  if (!agent.is_running) return false;
  if (isAgentBackgroundWaiting(agent)) return false;
  return !isLegacyAnyWaitingLabel((agent.status_label ?? "").trim());
}

export type PromptDispatchMode =
  | "send_idle"
  | "steer"
  | "enqueue_server"
  | "enqueue_local";

/**
 * Returns true when an agent's current turn is actively executing in the foreground or blocked
 * on an unanswered approval/question card. Pure background-waiting (`has_background_tasks: true`,
 * `is_running: false`) and idle parents with running subagents (`has_running_subagents: true`,
 * `is_running: false`) are NOT turn-busy and accept prompts directly.
 */
export function isAgentTurnBusy(
  agent:
    | (Pick<
        AgentCardView,
        "is_running" | "has_background_tasks" | "status_label" | "is_awaiting_permission"
      > &
        Partial<Pick<AgentCardView, "is_foreground_running">>)
    | null
    | undefined,
): boolean {
  return isAgentForegroundRunning(agent) || Boolean(agent?.is_awaiting_permission);
}

/**
 * Unified send/queue/steer dispatch contract shared across OmniComposer, Voice commands,
 * inline code edits, `/compact`, Personal Agent Control View, and live watch panes.
 *
 * Option A permission-gate contract: while `agent.is_awaiting_permission` is true, prompt
 * submission MUST ALWAYS enqueue safely (never steer or interrupt), regardless of `wantsSteer`.
 */
export function resolvePromptDispatchMode(
  agent:
    | (Pick<
        AgentCardView,
        "is_running" | "has_background_tasks" | "status_label" | "is_awaiting_permission"
      > &
        Partial<Pick<AgentCardView, "is_foreground_running">>)
    | null
    | undefined,
  supportsServerQueue: boolean,
  wantsSteer: boolean,
): PromptDispatchMode {
  const foregroundRunning = isAgentForegroundRunning(agent);
  const awaitingPermission = Boolean(agent?.is_awaiting_permission);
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
 * while otherwise idle (so UI can show a restrained AlarmClock glyph without a spinner).
 */
export function isAgentTimerWaiting(
  agent:
    | (Pick<AgentCardView, "has_armed_timers" | "has_background_tasks" | "status_label"> &
        Partial<Pick<AgentCardView, "is_running">>)
    | null
    | undefined,
): boolean {
  if (!agent) return false;
  if (
    isAgentForegroundRunning(
      agent as Pick<AgentCardView, "is_running" | "has_background_tasks" | "status_label">,
    )
  ) {
    return false;
  }
  if (typeof agent.has_armed_timers === "boolean") {
    return agent.has_armed_timers;
  }
  return isLegacyTimerWaitingLabel((agent.status_label ?? "").trim());
}

/**
 * Returns true when an agent has active non-timer asynchronous work in flight (running subagents,
 * blocking background command tasks, cross-host finish subscriptions, active Goal verification,
 * or the daemon's post-subagent handoff grace window) and should display an active spinner.
 */
export function isAgentAsyncWorkRunning(
  agent:
    | (Pick<AgentCardView, "has_background_tasks" | "status_label"> &
        Partial<
          Pick<
            AgentCardView,
            | "is_running"
            | "has_armed_timers"
            | "has_running_subagents"
            | "has_pending_async_work"
            | "waiting_on"
          >
        >)
    | null
    | undefined,
  extraHasRunningSubagents = false,
): boolean {
  if (!agent) return false;
  if (extraHasRunningSubagents) {
    return true;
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
  agent:
    | (Pick<AgentCardView, "is_running" | "has_background_tasks" | "status_label"> &
        Partial<
          Pick<
            AgentCardView,
            "has_armed_timers" | "has_running_subagents" | "has_pending_async_work"
          >
        >)
    | null
    | undefined,
  extraHasRunningSubagents = false,
): boolean {
  if (!agent) return false;
  return (
    isAgentForegroundRunning(agent) ||
    extraHasRunningSubagents ||
    Boolean(agent.has_running_subagents) ||
    isAgentBackgroundWaiting(agent) ||
    isAgentTimerWaiting(agent) ||
    Boolean(agent.has_pending_async_work)
  );
}
