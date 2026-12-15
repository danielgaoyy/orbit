import { listen } from "@tauri-apps/api/event";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { t } from "@/lib/i18n";
import { isTextInputEvent, ownsTextEditing } from "./input-guards";
import { hydrateDesktopPlatform, isMacDesktop, isTauriRuntime, orbitIpc } from "./orbit-ipc";
import { initialThemeReady, orbitActions } from "@/state/orbit-store";

export function startDesktopShell() {
  if (!isTauriRuntime()) return;
  void orbitIpc.getDesktopShellPrefs().then(prefs => hydrateDesktopPlatform(prefs.platform)).catch(() => {});
  if (getCurrentWindow().label === "main") {
    void listen<{ path: string; options: Parameters<typeof orbitActions.openFileInSidePanel>[1] }>(
      "terminal-open-file", ({ payload }) => orbitActions.openFileInSidePanel(payload.path, payload.options),
    ).catch(() => {});
    void initialThemeReady.then(() => orbitIpc.revealMainWindow()).catch(() => {});
    void orbitIpc.getLastUpdateStatus().then(status => {
      if (status && /^(failed|cancelled|canceled|error)$/i.test(status.state)) {
        orbitActions.showToast(t("shell.update", { version: status.target_version, message: status.message ?? "" }));
      }
    }).catch(() => {});
  }

  (window as unknown as { __orbitDesktopGuardsActive?: boolean }).__orbitDesktopGuardsActive = true;
  window.addEventListener("keydown", event => {
    if (isMacDesktop() || isTextInputEvent(event)) return;
    const key = event.key.toLowerCase();
    const target = event.target;
    const inXterm = target instanceof Element && Boolean(target.closest(".xterm"));
    if (key === "f11") {
      event.preventDefault();
      if (!event.repeat) void orbitIpc.toggleWindowFullscreen().catch(error => orbitActions.showToast(String(error)));
      return;
    }
    if (key === "f5" || key === "f7" ||
      (event.altKey && !event.ctrlKey && ["arrowleft", "arrowright"].includes(key)) ||
      (event.ctrlKey && !event.altKey && !event.metaKey && (
        key === "u" ||
        (key === "r" && !inXterm) ||
        (key === "p" && !inXterm && Boolean(document.querySelector('[role="dialog"], [role="alertdialog"], [data-slot="dialog-content"]')))
      ))) {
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
