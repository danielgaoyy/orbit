import type { AgentCardView } from "./orbit-ipc.ts";

/**
 * Returns true when an agent's foreground turn has finished and it is only keeping track of
 * asynchronous background tasks (e.g. a dev server or long-running build).
 * Includes a legacy fallback for older remote daemons that don't yet emit `has_background_tasks`.
 */
export function isAgentBackgroundWaiting(
  agent: Pick<AgentCardView, "has_background_tasks" | "status_label"> | null | undefined,
): boolean {
  if (!agent) return false;
  if (typeof agent.has_background_tasks === "boolean") {
    return agent.has_background_tasks;
  }
  const lbl = agent.status_label.trim();
  return (
    /^waiting\b/i.test(lbl) ||
    /^running\s*\(.*background task/i.test(lbl) ||
    /^background task$/i.test(lbl)
  );
}

/**
 * Returns true ONLY when a foreground turn or active autonomous wakeup is actively executing.
 * Background-only waiting states never block sending new user prompts or draining prompt queues.
 */
export function isAgentForegroundRunning(
  agent:
    | Pick<AgentCardView, "is_running" | "has_background_tasks" | "status_label">
    | null
    | undefined,
): boolean {
  if (!agent) return false;
  return Boolean(agent.is_running) && !isAgentBackgroundWaiting(agent);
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
    | Pick<
        AgentCardView,
        "is_running" | "has_background_tasks" | "status_label" | "is_awaiting_permission"
      >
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
    | Pick<
        AgentCardView,
        "is_running" | "has_background_tasks" | "status_label" | "is_awaiting_permission"
      >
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
  return isAgentBackgroundWaiting(agent);
}
