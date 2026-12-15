import { eventToChord, isReservedPlatformShortcut } from "./shortcut-registry";
import { listen } from "@tauri-apps/api/event";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { t } from "@/lib/i18n";
import { isTextInputEvent, ownsTextEditing } from "./input-guards";
import { hydrateDesktopPlatform, isMacDesktop, isTauriRuntime, orbitIpc } from "./orbit-ipc";
import { initialThemeReady, orbitActions } from "@/state/orbit-store";

function preventBrowserPrint(event: KeyboardEvent) {
  if (isMacDesktop() || isTextInputEvent(event) || !event.ctrlKey || event.altKey ||
      event.metaKey || event.shiftKey || event.key.toLowerCase() !== "p" ||
      !isReservedPlatformShortcut(eventToChord(event, false) ?? "", false)) return;
  if (!(event.target instanceof Element && event.target.closest(".xterm"))) event.preventDefault();
}

// Detached windows need this at startup. Move it behind React's listener on mount.
export function installPrintGuard() {
  if (!isTauriRuntime()) return;
  window.removeEventListener("keydown", preventBrowserPrint);
  window.addEventListener("keydown", preventBrowserPrint);
}

export function startDesktopShell() {
  if (!isTauriRuntime()) return;
  void orbitIpc.getDesktopShellPrefs().then(prefs => hydrateDesktopPlatform(prefs.platform)).catch(() => {});
  if (getCurrentWindow().label === "main") {
    void listen<{ path: string; options: Parameters<typeof orbitActions.openFileInSidePanel>[1] }>(
      "terminal-open-file", ({ payload }) => {
        const host = payload.options?.hostId;
        if (!host || !orbitActions.getSnapshot().fleet.hosts.some(h => h.host_id === host)) return;
        if (orbitActions.getSnapshot().selectedHostId !== host) orbitActions.selectHost(host, { keepDraft: true });
        if (orbitActions.getSnapshot().selectedHostId === host) {
          orbitActions.openFileInSidePanel(payload.path, { ...payload.options, cwd: payload.options?.cwd || "~" });
        }
      },
    ).catch(() => {});
    void initialThemeReady.then(() => orbitIpc.revealMainWindow()).catch(() => {});
    void orbitIpc.getLastUpdateStatus().then(status => {
      if (status && /^(failed|cancelled|canceled|error)$/i.test(status.state)) {
        orbitActions.showToast(t("shell.update", { version: status.target_version, message: status.message ?? "" }));
      }
    }).catch(() => {});
  }

  installPrintGuard();
  (window as unknown as { __orbitDesktopGuardsActive?: boolean }).__orbitDesktopGuardsActive = true;
  window.addEventListener("keydown", event => {
    if (isMacDesktop() || isTextInputEvent(event)) return;
    const key = event.key.toLowerCase();
    const target = event.target;
    const inXterm = target instanceof Element && Boolean(target.closest(".xterm"));
    if (!isReservedPlatformShortcut(eventToChord(event, false) ?? "", false)) return;
    if (key === "f11" && !document.querySelector('[data-orbit-shortcut-recorder="true"]')) {
      event.preventDefault();
      if (!event.repeat) void orbitIpc.toggleWindowFullscreen().catch(error => orbitActions.showToast(String(error)));
      return;
    }
    // Print runs in bubble phase after Quick Open. Leave Ctrl+R to readline.
    if (key === "f5" || key === "f7" ||
        (!event.shiftKey && !event.metaKey && key !== "p" && key !== "f11" && !(key === "r" && inXterm))) {
      event.preventDefault();
    }
  }, true);
  // Take over from the native startup guard once text selection can be inspected.
  document.body.setAttribute("data-orbit-context-menu", "");
  window.addEventListener("contextmenu", event => {
    const target = event.target;
    if (isMacDesktop() || !(target instanceof Element) || ownsTextEditing(target) ||
        target.closest("pre,code,.select-text,.selectable-text,[data-selectable]") || window.getSelection()?.toString()) return;
    if (getComputedStyle(target).userSelect !== "text") event.preventDefault();
  }, true);
  let lastWheel = -Infinity;
  window.addEventListener("wheel", event => {
    // Pan/zoom viewports consume their own wheel events before they bubble here.
    if (!event.ctrlKey || !event.deltaY || event.defaultPrevented || isMacDesktop()) return;
    event.preventDefault();
    if (event.timeStamp - lastWheel < 80) return;
    lastWheel = event.timeStamp;
    void orbitIpc.stepUiZoom(event.deltaY < 0 ? 1 : -1, "shortcut")
      .then(zoom => orbitActions.applyUiZoomState(zoom)).catch(() => {});
  }, { passive: false });
}
