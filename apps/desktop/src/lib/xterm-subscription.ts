export interface XtermStreamState {
  status: "connecting" | "ready" | "error";
  error: string | null;
}

export interface XtermStreamControllerDeps {
  isTauri: boolean;
  hostId: string;
  terminalId: string;
  slot: number;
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
      clearActiveSubscriptions();
    },
  };
}
