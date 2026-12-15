export interface XtermStreamState {
  status: "connecting" | "ready" | "error";
  error: string | null;
}

export interface XtermStreamControllerDeps {
  isTauri: boolean;
  hostId: string;
  terminalId: string;
  slot: number;
  detached?: boolean;
  subscribeBinary: (
    hostId: string,
    terminalId: string,
    onChunk: (bytes: Uint8Array) => void,
    slot: number,
  ) => Promise<string | null>;
  unsubscribeBinary: (subscriptionId: string) => Promise<void> | void;
  subscribeLegacySlot: (
    hostId: string,
    slot: number,
    onChunk: (bytes: Uint8Array) => void,
  ) => () => void;
  onChunk: (bytes: Uint8Array) => void;
  onStateChange: (state: XtermStreamState) => void;
  onReady?: () => void;
}

export interface XtermStreamController {
  start(): void;
  retry(): void;
  isReady(): boolean;
  getState(): XtermStreamState;
  dispose(): void;
}

export type TerminalStreamReadiness =
  | { ok: true }
  | { ok: false; error: string };

interface RegisteredStreamEntry {
  detached: boolean;
  getState: () => XtermStreamState;
}

const activeStreamsByKey = new Map<string, Set<RegisteredStreamEntry>>();

function addStreamEntry(key: string, entry: RegisteredStreamEntry): void {
  let set = activeStreamsByKey.get(key);
  if (!set) {
    set = new Set();
    activeStreamsByKey.set(key, set);
  }
  set.add(entry);
}

function removeStreamEntry(key: string, entry: RegisteredStreamEntry): void {
  const set = activeStreamsByKey.get(key);
  if (!set) return;
  set.delete(entry);
  if (set.size === 0) {
    activeStreamsByKey.delete(key);
  }
}

/**
 * Shared readiness check for programmatic terminal writes (e.g. Markdown "Run in Terminal").
 * When a mounted terminal pane for `(hostId, terminalId/slot)` has an active stream controller
 * that is not `"ready"` (e.g. failed native binary subscription or still connecting), refuses
 * writes so commands cannot silently execute behind an errored terminal overlay.
 */
export function checkTerminalStreamReady(
  hostId: string,
  terminalId?: string | null,
  slot?: number | null,
): TerminalStreamReadiness {
  const matches = new Set<RegisteredStreamEntry>();
  const trimmedTid = terminalId?.trim() ?? "";
  if (trimmedTid) {
    const byId = activeStreamsByKey.get(`${hostId}::${trimmedTid}`);
    if (byId) {
      for (const entry of byId) matches.add(entry);
    }
  }
  if (slot && slot > 0) {
    const bySlot = activeStreamsByKey.get(`${hostId}::slot:${slot}`);
    if (bySlot) {
      for (const entry of bySlot) matches.add(entry);
    }
  }
  if (matches.size === 0) {
    return { ok: true };
  }
  const all = [...matches];
  const embedded = all.filter((entry) => !entry.detached);
  const relevant = embedded.length > 0 ? embedded : all;
  if (relevant.some((entry) => entry.getState().status === "ready")) {
    return { ok: true };
  }
  const error =
    relevant.map((entry) => entry.getState().error).find((msg): msg is string => Boolean(msg)) ??
    "Native terminal stream unavailable";
  return { ok: false, error };
}

/**
 * Manages a terminal pane's output stream and input/paste readiness gate.
 *
 * In Tauri desktop runtimes, `subscribe_core_events` intentionally disables raw terminal
 * bytes (`include_terminal_raw_bytes = false`), so falling back to `subscribeTerminalSlot`
 * silently strands the pane without output while leaving input/paste active. Native
 * runtimes therefore fail closed into an explicit error + retry state and block input/paste
 * until `subscribeTerminalBinary` succeeds.
 */
export function createXtermStreamController(
  deps: XtermStreamControllerDeps,
): XtermStreamController {
  let disposed = false;
  let generation = 0;
  let binarySubscriptionId: string | null = null;
  let unsubscribeLegacy: (() => void) | null = null;
  let state: XtermStreamState = {
    status: deps.isTauri ? "connecting" : "ready",
    error: null,
  };

  const registryEntry: RegisteredStreamEntry = {
    detached: Boolean(deps.detached),
    getState: () => state,
  };
  const registryKeys: string[] = [];
  const trimmedTid = deps.terminalId.trim();
  if (trimmedTid) registryKeys.push(`${deps.hostId}::${trimmedTid}`);
  if (deps.slot > 0) registryKeys.push(`${deps.hostId}::slot:${deps.slot}`);
  for (const key of registryKeys) addStreamEntry(key, registryEntry);

  const setState = (next: XtermStreamState) => {
    state = next;
    deps.onStateChange(next);
  };

  const clearActiveSubscriptions = () => {
    if (unsubscribeLegacy) {
      const fn = unsubscribeLegacy;
      unsubscribeLegacy = null;
      fn();
    }
    if (binarySubscriptionId) {
      const subId = binarySubscriptionId;
      binarySubscriptionId = null;
      void deps.unsubscribeBinary(subId);
    }
  };

  const connect = () => {
    if (disposed) return;
    const gen = ++generation;
    clearActiveSubscriptions();

    if (!deps.isTauri) {
      unsubscribeLegacy = deps.subscribeLegacySlot(deps.hostId, deps.slot, (chunk) => {
        if (!disposed && gen === generation) {
          deps.onChunk(chunk);
        }
      });
      setState({ status: "ready", error: null });
      deps.onReady?.();
      return;
    }

    let failed = false;
    setState({ status: "connecting", error: null });
    void deps
      .subscribeBinary(
        deps.hostId,
        deps.terminalId,
        (chunk) => {
          // Allow initial backlog replay delivered before the invoke promise settles,
          // while dropping chunks after failure, retry, or disposal.
          if (!disposed && !failed && gen === generation) {
            deps.onChunk(chunk);
          }
        },
        deps.slot,
      )
      .then((subId) => {
        if (disposed || gen !== generation) {
          if (subId) {
            void deps.unsubscribeBinary(subId);
          }
          return;
        }
        if (!subId || !subId.trim()) {
          failed = true;
          setState({ status: "error", error: "Native terminal stream unavailable" });
          return;
        }
        binarySubscriptionId = subId;
        setState({ status: "ready", error: null });
        deps.onReady?.();
      })
      .catch((error) => {
        if (disposed || gen !== generation) return;
        failed = true;
        setState({ status: "error", error: String(error) });
      });
  };

  return {
    start: connect,
    retry: connect,
    isReady: () => !disposed && state.status === "ready",
    getState: () => state,
    dispose: () => {
      if (disposed) return;
      disposed = true;
      generation += 1;
      state = { status: "connecting", error: null };
      for (const key of registryKeys) removeStreamEntry(key, registryEntry);
      clearActiveSubscriptions();
    },
  };
}
