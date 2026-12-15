import { isTextInputEvent } from "@/lib/input-guards";
import { Suspense, lazy, useEffect, useState } from "react";
import { CornerDownLeft } from "lucide-react";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { SimpleTooltip } from "@/components/ui/overlays";
import { useI18n } from "@/lib/i18n";
import { handleDesktopZoomKeyDown, noteExternalZoomEvent } from "@/lib/keybindings";
import { isMacDesktop, isTauriRuntime, orbitIpc } from "@/lib/orbit-ipc";
import { orbitActions } from "@/state/orbit-store";
import { cn, shortDir } from "@/lib/utils";

import {
  type DetachedTerminalParams,
  parseDetachedTerminalParams,
} from "@/lib/detached-terminal-params";

export { type DetachedTerminalParams, parseDetachedTerminalParams };

const LazyXtermPane = lazy(() => import("@/components/xterm-pane"));

/**
 * Minimal chrome-free floating terminal window opened via `open_detached_terminal_window`.
 * Deliberately bypasses `orbitActions.init()` so secondary windows never replace the main
 * window's `subscribe_core_events` subscriber, instead streaming directly over binary PTY IPC.
 */
export function DetachedTerminalWindow({
  hostId,
  terminalId,
  title,
  cwd,
}: DetachedTerminalParams) {
  const { t } = useI18n();
  const isMac = isMacDesktop();

  useEffect(() => {
    document.title = title;
  }, [title]);

  // Keep theme, locale, and terminal typography live-synced when preferences change in main window
  useEffect(() => {
    if (typeof window === "undefined") return;
    orbitActions.syncAppearanceFromStorage();
    const onStorage = () => {
      orbitActions.syncAppearanceFromStorage();
    };
    window.addEventListener("storage", onStorage);
    return () => window.removeEventListener("storage", onStorage);
  }, []);

  // Keep native window zoom CSS compensation synced with Rust (without showing the main-window HUD)
  useEffect(() => {
    let active = true;
    let unlisten: (() => void) | null = null;
    void orbitIpc
      .getUiZoom()
      .then((state) => {
        if (active) orbitActions.applyUiZoomState(state);
      })
      .catch(() => undefined);
    void orbitIpc
      .onUiZoomChanged((payload) => {
        if (!active) return;
        noteExternalZoomEvent(payload.source);
        orbitActions.applyUiZoomState(payload);
      })
      .then((fn) => {
        if (!active) {
          fn();
        } else {
          unlisten = fn;
        }
      })
      .catch(() => undefined);
    return () => {
      active = false;
      unlisten?.();
    };
  }, []);

  // Support Cmd/Ctrl +/-/0 zoom and Cmd/Ctrl+W to close floating window cleanly without killing the remote PTY shim
  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (isTextInputEvent(e)) return;
      if (e.defaultPrevented || e.isComposing) return;
      if (handleDesktopZoomKeyDown(e)) return;
      const mod = isMac ? e.metaKey : e.ctrlKey;
      if (mod && !e.altKey && e.key.toLowerCase() === "w") {
        e.preventDefault();
        if (isTauriRuntime()) {
          void getCurrentWindow().close();
        } else {
          window.close();
        }
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [isMac]);

  const [reattachError, setReattachError] = useState<string | null>(null);
  const handleReattach = async () => {
    setReattachError(await orbitActions.requestTerminalReattach(hostId, terminalId, title, cwd));
  };

  return (
    <div className="bg-surface-recessed text-ink-primary flex h-screen w-screen flex-col overflow-hidden select-none">
      {/* Restrained draggable window header */}
      <header
        data-tauri-drag-region
        className={cn(
          "border-border-subtle bg-surface-base flex h-(--orbit-detached-titlebar-h) shrink-0 items-center justify-between gap-2 border-b pr-2.5",
          isMac ? "pl-(--orbit-detached-pad)" : "pl-3",
        )}
      >
        <div
          data-tauri-drag-region
          className="flex min-w-0 flex-1 items-center gap-2 overflow-hidden"
        >
          <span className="h-1.5 w-1.5 shrink-0 rounded-full bg-emerald-500" />
          {isMac ? (
            <>
              <span
                data-tauri-drag-region
                title={title}
                className={cn(
                  "text-foreground min-w-0 truncate font-mono text-[12px] font-medium",
                  cwd && "max-w-[55%] shrink-0",
                )}
              >
                {title}
              </span>
              {cwd && (
                <span
                  data-tauri-drag-region
                  title={cwd}
                  className="text-muted-foreground min-w-0 truncate font-mono text-[11px]"
                >
                  · {shortDir(cwd)}
                </span>
              )}
            </>
          ) : (
            cwd && (
              <span
                data-tauri-drag-region
                title={cwd}
                className="text-muted-foreground min-w-0 truncate font-mono text-[11.5px]"
              >
                {shortDir(cwd)}
              </span>
            )
          )}
        </div>

        <SimpleTooltip label={t("terminal.reattachTooltip")}>
          <button
            type="button"
            onMouseDown={(e) => e.stopPropagation()}
            onClick={handleReattach}
            className="text-muted-foreground hover:bg-accent hover:text-foreground inline-flex h-[24px] shrink-0 cursor-pointer items-center gap-1 rounded-md px-2 text-[11.5px] font-medium transition-colors"
          >
            <CornerDownLeft className="h-[12px] w-[12px]" />
            <span>{t("terminal.reattach")}</span>
          </button>
        </SimpleTooltip>
      </header>
      {reattachError && (
        <div role="alert" className="text-signal-danger max-h-24 shrink-0 overflow-auto px-3 py-2 text-[13px] break-words">
          {reattachError}
        </div>
      )}

      <div className="relative min-h-0 flex-1">
        <Suspense
          fallback={
            <div className="text-muted-foreground flex h-full items-center justify-center text-[12.5px]">
              {t("sidePanel.initializingTerminal")}
            </div>
          }
        >
          <LazyXtermPane
            cwd={cwd}
            hostId={hostId}
            terminalId={terminalId}
            active
            visible
            detached
          />
        </Suspense>
      </div>
    </div>
  );
}
