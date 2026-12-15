import { t } from "@/lib/i18n";
import { orbitActions } from "@/state/orbit-store";

export async function copyTextToClipboard(text: string, onCopied?: () => void) {
  try {
    await navigator.clipboard.writeText(text);
  } catch {
    orbitActions.showToast(t("shell.clipboard"));
    return false;
  }
  onCopied?.();
  return true;
}

export async function pasteClipboardText(paste: (text: string) => void) {
  try {
    paste(await navigator.clipboard.readText());
  } catch {
    orbitActions.showToast(t("shell.clipboard"));
  }
}
