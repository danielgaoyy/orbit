import { orbitIpc } from "./ipc/client";
import { isTauriRuntime } from "./ipc/helpers";
import {
  appendDownloadQueryParam,
  base64ToBlob,
  basenameOfPath,
  downloadBlobUrl,
  isLoopbackMediaUrl,
  normalizeMediaPathInput,
} from "./media-utils";
import { orbitActions } from "../state/orbit-store";
import { t } from "./i18n";

export interface DownloadMediaOptions {
  hostId?: string | null;
  cwd?: string | null;
  path?: string | null;
  url?: string | null;
  filename?: string | null;
  initialDir?: string | null;
}

export interface SaveTextFileOptions {
  filename: string;
  content: string;
  mimeType?: string;
  initialDir?: string | null;
  dialogTitle?: string | null;
  /** When true (default), emit standard saved / error toasts automatically. */
  showToast?: boolean;
  /** Custom toast text on successful save (overrides `media.savedTo`). */
  successToast?: string | null;
  /** When true, rethrow save errors after handling instead of returning `null`. */
  throwOnError?: boolean;
}

export interface SaveBinaryFileOptions {
  filename: string;
  bytes: Uint8Array;
  mimeType?: string;
  initialDir?: string | null;
  dialogTitle?: string | null;
  showToast?: boolean;
  successToast?: string | null;
  throwOnError?: boolean;
}

export interface DownloadRuntimeDeps {
  isTauri: () => boolean;
  saveMediaFile: typeof orbitIpc.saveMediaFile;
  saveLocalFile: typeof orbitIpc.saveLocalFile;
  readWorkspaceFile: typeof orbitIpc.readWorkspaceFile;
  fetchBlobBytes: (blobUrl: string) => Promise<Uint8Array>;
  triggerBrowserUrlDownload: (url: string, filename: string) => void;
  triggerBrowserBlobDownload: (blob: Blob, filename: string) => void;
  showToast: (message: string) => void;
}

const DIRECT_BROWSER_URL_RE = /^(?:https?:\/\/|data:|blob:)/i;
const BINARY_CONTENT_KINDS = new Set(["image", "pdf", "audio", "video", "binary"]);

function isDirectBrowserDownloadUrl(value: string): boolean {
  return DIRECT_BROWSER_URL_RE.test(value.trim());
}

/** Encode arbitrary bytes into standard base64 in fixed chunks (safe for large blobs). */
export function uint8ArrayToBase64(bytes: Uint8Array): string {
  const CHUNK_SIZE = 0x8000;
  let binary = "";
  for (let i = 0; i < bytes.length; i += CHUNK_SIZE) {
    const slice = bytes.subarray(i, Math.min(i + CHUNK_SIZE, bytes.length));
    binary += String.fromCharCode(...slice);
  }
  return btoa(binary);
}

function defaultTriggerBrowserBlobDownload(blob: Blob, filename: string): void {
  if (typeof document === "undefined") return;
  const objectUrl = URL.createObjectURL(blob);
  downloadBlobUrl(objectUrl, filename);
  window.setTimeout(() => URL.revokeObjectURL(objectUrl), 1000);
}

async function defaultFetchBlobBytes(blobUrl: string): Promise<Uint8Array> {
  const res = await fetch(blobUrl);
  if (!res.ok) {
    throw new Error(`HTTP ${res.status}`);
  }
  return new Uint8Array(await res.arrayBuffer());
}

function defaultDeps(): DownloadRuntimeDeps {
  return {
    isTauri: isTauriRuntime,
    saveMediaFile: orbitIpc.saveMediaFile,
    saveLocalFile: orbitIpc.saveLocalFile,
    readWorkspaceFile: orbitIpc.readWorkspaceFile,
    fetchBlobBytes: defaultFetchBlobBytes,
    triggerBrowserUrlDownload: downloadBlobUrl,
    triggerBrowserBlobDownload: defaultTriggerBrowserBlobDownload,
    showToast: (msg) => orbitActions.showToast(msg),
  };
}

function errorText(err: unknown): string {
  return err instanceof Error ? err.message : String(err);
}

/**
 * Save in-memory UTF-8 text content (SVG diagrams, artifacts, transcripts, audit logs,
 * diagnostics, etc.) to the user's current local machine.
 *
 * - On Orbit Desktop (Tauri): opens the native OS "Save As" dialog (defaulting to local
 *   `~/Downloads`) and writes atomically via `save_local_file`. Returns `null` on cancel.
 * - On Orbit Web / browser: triggers a standard browser Blob download.
 */
export async function saveTextFile(
  opts: SaveTextFileOptions,
  deps: DownloadRuntimeDeps = defaultDeps(),
): Promise<string | null> {
  const displayName = basenameOfPath(opts.filename || "") || "download.txt";
  const shouldToast = opts.showToast !== false;

  if (deps.isTauri()) {
    try {
      const savedPath = await deps.saveLocalFile({
        suggestedFilename: displayName,
        content: opts.content,
        initialDir: opts.initialDir ?? null,
        dialogTitle: opts.dialogTitle ?? null,
      });
      if (savedPath && shouldToast) {
        deps.showToast(
          opts.successToast ??
            t("media.savedTo", { name: basenameOfPath(savedPath) || displayName }),
        );
      }
      return savedPath;
    } catch (err) {
      if (shouldToast) {
        deps.showToast(t("media.downloadFailed", { error: errorText(err) }));
      }
      if (opts.throwOnError) throw err;
      return null;
    }
  }

  const blob = new Blob([opts.content], {
    type: opts.mimeType || "text/plain;charset=utf-8",
  });
  deps.triggerBrowserBlobDownload(blob, displayName);
  if (shouldToast && opts.successToast) {
    deps.showToast(opts.successToast);
  }
  return displayName;
}

/**
 * Save in-memory binary bytes to the user's current local machine.
 *
 * - On Orbit Desktop (Tauri): opens the native OS "Save As" dialog and writes atomically via
 *   `save_local_file` (`contentBase64`). Returns `null` on cancel.
 * - On Orbit Web / browser: triggers a standard browser Blob download.
 */
export async function saveBinaryFile(
  opts: SaveBinaryFileOptions,
  deps: DownloadRuntimeDeps = defaultDeps(),
): Promise<string | null> {
  const displayName = basenameOfPath(opts.filename || "") || "download";
  const shouldToast = opts.showToast !== false;

  if (deps.isTauri()) {
    try {
      const savedPath = await deps.saveLocalFile({
        suggestedFilename: displayName,
        contentBase64: uint8ArrayToBase64(opts.bytes),
        initialDir: opts.initialDir ?? null,
        dialogTitle: opts.dialogTitle ?? null,
      });
      if (savedPath && shouldToast) {
        deps.showToast(
          opts.successToast ??
            t("media.savedTo", { name: basenameOfPath(savedPath) || displayName }),
        );
      }
      return savedPath;
    } catch (err) {
      if (shouldToast) {
        deps.showToast(t("media.downloadFailed", { error: errorText(err) }));
      }
      if (opts.throwOnError) throw err;
      return null;
    }
  }

  const copied = new Uint8Array(opts.bytes.byteLength);
  copied.set(opts.bytes);
  const blob = new Blob([copied.buffer], {
    type: opts.mimeType || "application/octet-stream",
  });
  deps.triggerBrowserBlobDownload(blob, displayName);
  if (shouldToast && opts.successToast) {
    deps.showToast(opts.successToast);
  }
  return displayName;
}

/**
 * Download a local, remote (over Direct WS or Noise E2EE Relay), `data:`, `blob:`, or external
 * `http(s)://` media/workspace file directly to the user's current local machine.
 *
 * - On Orbit Desktop (Tauri): always opens the native OS "Save As" dialog (anchored sheet on
 *   macOS, defaulting to local `~/Downloads`) and writes bytes atomically to disk—either via
 *   streaming `save_media_file` (up to 2 GiB) or via `save_local_file` for in-memory `blob:` URLs.
 * - On Orbit Web / browser: triggers browser download via direct URL (`?download=1` / `data:` /
 *   `blob:`), or fetches workspace text/binary files through `readWorkspaceFile` into a Blob.
 */
export async function downloadMediaFile(
  opts: DownloadMediaOptions,
  deps: DownloadRuntimeDeps = defaultDeps(),
): Promise<string | null> {
  const normalizedPath = normalizeMediaPathInput(opts.path ?? "");
  const trimmedUrl = (opts.url ?? "").trim();
  const sourcePath = normalizedPath || trimmedUrl;
  const displayName =
    (opts.filename?.trim() ? basenameOfPath(opts.filename) : "") ||
    basenameOfPath(sourcePath) ||
    "download";

  if (!sourcePath) {
    deps.showToast(t("media.downloadFailed", { error: "empty file path" }));
    return null;
  }

  if (deps.isTauri()) {
    if (sourcePath.toLowerCase().startsWith("blob:")) {
      try {
        const bytes = await deps.fetchBlobBytes(sourcePath);
        return await saveBinaryFile(
          {
            filename: displayName,
            bytes,
            initialDir: opts.initialDir ?? null,
          },
          deps,
        );
      } catch (err) {
        deps.showToast(t("media.downloadFailed", { error: errorText(err) }));
        return null;
      }
    }

    const effectivePath =
      !normalizedPath && isLoopbackMediaUrl(sourcePath)
        ? appendDownloadQueryParam(sourcePath)
        : sourcePath;

    try {
      const savedPath = await deps.saveMediaFile({
        hostId: opts.hostId ?? null,
        cwd: opts.cwd ?? null,
        path: effectivePath,
        suggestedFilename: displayName,
        initialDir: opts.initialDir ?? null,
      });
      if (savedPath) {
        deps.showToast(
          t("media.savedTo", { name: basenameOfPath(savedPath) || displayName }),
        );
      }
      return savedPath;
    } catch (err) {
      deps.showToast(t("media.downloadFailed", { error: errorText(err) }));
      return null;
    }
  }

  if (trimmedUrl && isDirectBrowserDownloadUrl(trimmedUrl)) {
    deps.triggerBrowserUrlDownload(trimmedUrl, displayName);
    return displayName;
  }

  if (opts.hostId && normalizedPath) {
    try {
      const file = await deps.readWorkspaceFile(
        opts.hostId,
        opts.cwd || "~",
        normalizedPath,
      );
      if (file.truncated && !file.content) {
        deps.showToast(
          t("media.downloadFailed", {
            error: "file exceeds browser inline transfer limit",
          }),
        );
        return null;
      }
      const mimeType = file.mime_type || "application/octet-stream";
      if (BINARY_CONTENT_KINDS.has(file.content_kind)) {
        const raw = file.content.trim();
        const commaIdx = raw.startsWith("data:") ? raw.indexOf(",") : -1;
        const b64 = commaIdx >= 0 ? raw.slice(commaIdx + 1) : raw;
        const blob = base64ToBlob(b64, mimeType);
        deps.triggerBrowserBlobDownload(blob, displayName);
      } else {
        const blob = new Blob([file.content], {
          type: file.mime_type || "text/plain;charset=utf-8",
        });
        deps.triggerBrowserBlobDownload(blob, displayName);
      }
      return displayName;
    } catch (err) {
      deps.showToast(t("media.downloadFailed", { error: errorText(err) }));
      return null;
    }
  }

  if (isDirectBrowserDownloadUrl(sourcePath)) {
    deps.triggerBrowserUrlDownload(sourcePath, displayName);
    return displayName;
  }

  deps.showToast(t("media.downloadFailed", { error: "file source unavailable in browser" }));
  return null;
}
