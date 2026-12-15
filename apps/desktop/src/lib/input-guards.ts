import { isImeKeyEvent, type ImeKeyEventLike } from "./ime.ts";
import { isMacDesktop } from "./platform.ts";

export interface ShortcutInput extends ImeKeyEventLike {
  getModifierState?: (key: string) => boolean;
}

export function isTextInputEvent(event: ShortcutInput, mac = isMacDesktop()) {
  return isImeKeyEvent(event) || Boolean(event.getModifierState?.("AltGraph")) ||
    (!mac && event.ctrlKey && event.altKey && !event.metaKey && [...event.key].length === 1);
}

export function ownsTextEditing(target: EventTarget | null) {
  const el = target as HTMLElement | null;
  return Boolean(el?.isContentEditable || el?.tagName === "INPUT" || el?.tagName === "TEXTAREA" ||
    el?.closest?.('input, textarea, [contenteditable="true"], [contenteditable=""], .cm-editor, .xterm'));
}

/** The native WebView2 bootstrap cancels printing even before Orbit has mounted. */
export function isNativeQuickOpen(event: KeyboardEvent) {
  return "__orbitWebView2Hardened" in window && event.ctrlKey && !event.altKey &&
    !event.metaKey && !event.shiftKey && event.key.toLowerCase() === "p" &&
    !document.querySelector('[role="dialog"], [role="alertdialog"], [data-slot="dialog-content"]');
}
