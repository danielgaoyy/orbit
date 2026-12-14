import { orbitIpc } from "./ipc/client";
import { isTauriRuntime } from "./ipc/helpers";
import { basenameOfPath, downloadBlobUrl, normalizeMediaPathInput } from "./media-utils";
import { orbitActions } from "../state/orbit-store";
import { t } from "./i18n";

export interface DownloadMediaOptions {
  hostId?: string | null;
  cwd?: string | null;
  path?: string | null;
  url?: string | null;
  filename?: string | null;
}

/**
 * Download a local, remote (over Direct WS or Noise E2EE Relay), `data:`, or external `http(s)://`
 * media/workspace file directly to the user's current local machine.
 *
 * - On Orbit Desktop (Tauri): opens the native OS Save dialog and streams bytes directly to disk
 *   via `OrbitAppCore::download_media_to_local_path_async` (zero cross-origin WebView `<a download>`
 *   failures, supports up to 2 GiB remote videos).
 * - On Orbit Web / browser fallback: triggers browser download via `?download=1` attachment header
 *   or Blob URL.
 */
export async function downloadMediaFile(opts: DownloadMediaOptions): Promise<string | null> {
  const sourcePath = normalizeMediaPathInput(opts.path ?? "") || (opts.url ?? "").trim();
  const displayName =
    (opts.filename?.trim() ? basenameOfPath(opts.filename) : "") ||
    basenameOfPath(sourcePath) ||
    "download";

  if (!sourcePath) {
    orbitActions.showToast(t("media.downloadFailed", { error: "empty file path" }));
    return null;
  }

  if (isTauriRuntime() && !sourcePath.startsWith("blob:")) {
    try {
      const savedPath = await orbitIpc.saveMediaFile({
        hostId: opts.hostId ?? null,
        cwd: opts.cwd ?? null,
        path: sourcePath,
        suggestedFilename: displayName,
      });
      if (savedPath) {
        orbitActions.showToast(
          t("media.savedTo", { name: basenameOfPath(savedPath) || displayName }),
        );
      }
      return savedPath;
    } catch (err) {
      const message = err instanceof Error ? err.message : String(err);
      orbitActions.showToast(t("media.downloadFailed", { error: message }));
      return null;
    }
  }

  const fallbackUrl = (opts.url ?? "").trim() || sourcePath;
  downloadBlobUrl(fallbackUrl, displayName);
  return displayName;
}
