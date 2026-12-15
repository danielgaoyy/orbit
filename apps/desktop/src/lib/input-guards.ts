import { isImeKeyEvent, type ImeKeyEventLike } from "./ime.ts";
import { isMacDesktop } from "./platform.ts";

export interface ShortcutInput extends ImeKeyEventLike {
  getModifierState?: (key: string) => boolean;
}

export function isTextInputEvent(event: ShortcutInput, mac = isMacDesktop()) {
  return isImeKeyEvent(event) || event.key === "Dead" || Boolean(event.getModifierState?.("AltGraph")) ||
    (!mac && event.ctrlKey && event.altKey && !event.metaKey && [...event.key].length === 1 &&
      !(/^[a-z0-9]$/i.test(event.key) &&
        event.code === (/\d/.test(event.key) ? "Digit" : "Key") + event.key.toUpperCase()));
}

export function ownsTextEditing(target: EventTarget | null) {
  const el = target as HTMLElement | null;
  return Boolean(el?.isContentEditable || el?.tagName === "INPUT" || el?.tagName === "TEXTAREA" ||
    el?.closest?.('input, textarea, [contenteditable="true"], [contenteditable=""], .cm-editor, .xterm'));
}

export function hasBlockingDialogOverlay() {
  return typeof document !== "undefined" &&
    !!document.querySelector('[role="dialog"], [role="alertdialog"], [data-slot="dialog-content"]');
}
