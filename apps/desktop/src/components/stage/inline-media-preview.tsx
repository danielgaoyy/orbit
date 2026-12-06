import { memo, useEffect, useState } from "react";
import { createPortal } from "react-dom";
import { Film, Image as ImageIcon, Loader2, Maximize2, Play, X } from "lucide-react";
import { orbitIpc } from "@/lib/orbit-ipc";

export interface InlineMediaRef {
  path: string;
  filename: string;
  kind: "video" | "image";
}

const VIDEO_EXT_RE = /\.(mp4|mov|webm|m4v)$/i;
const IMAGE_EXT_RE = /\.(png|jpe?g|webp|gif)$/i;

// Matches:
// 1. file:///abs/path.ext
// 2. /abs/path/to/file.ext or ~/path/to/file.ext (inside backticks, parens, quotes, or whitespace)
const MEDIA_PATH_RE =
  /(?:file:\/\/)?((?:\/|~\/)[^\s`'"<>()[\]{}*|]+?\.(?:mp4|mov|webm|m4v|png|jpe?g|webp|gif))(?=$|[\s`'"<>()[\]{},;:!?\u3000-\u303F\uFF00-\uFFEF])/gi;

export function extractMediaFilePathsFromMessage(text: string): InlineMediaRef[] {
  if (!text) return [];
  const seen = new Set<string>();
  const out: InlineMediaRef[] = [];
  MEDIA_PATH_RE.lastIndex = 0;
  let match: RegExpExecArray | null;
  while ((match = MEDIA_PATH_RE.exec(text)) !== null) {
    let raw = match[1] ?? "";
    // Ignore HTTP/API-style URL paths like /api/studio/media/xxx (no extension anyway) or double-slash URLs
    if (!raw || raw.startsWith("//")) continue;
    // Strip trailing punctuation if any
    raw = raw.replace(/[.,;:]+$/, "");
    // Require at least 2 path segments so bare "/foo.png" doesn't falsely trigger on URL fragments
    const segments = raw.replace(/^~\//, "/").split("/").filter(Boolean);
    if (segments.length < 2) continue;
    if (seen.has(raw)) continue;
    seen.add(raw);
    const filename = segments[segments.length - 1] ?? raw;
    const kind: "video" | "image" = VIDEO_EXT_RE.test(raw)
      ? "video"
      : IMAGE_EXT_RE.test(raw)
        ? "image"
        : "image";
    out.push({ path: raw, filename, kind });
    if (out.length >= 8) break;
  }
  return out;
}

interface CachedMediaEntry {
  status: "loaded" | "error";
  blobUrl?: string;
  mimeType?: string;
  sizeBytes?: number;
}

const mediaCache = new Map<string, CachedMediaEntry>();
const mediaInFlight = new Map<string, Promise<CachedMediaEntry>>();

function base64ToBlobUrl(b64: string, mimeType: string): string {
  const bin = window.atob(b64);
  const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i += 1) {
    bytes[i] = bin.charCodeAt(i);
  }
  const blob = new Blob([bytes], { type: mimeType });
  return URL.createObjectURL(blob);
}

function loadMediaOnce(
  hostId: string,
  cwd: string,
  path: string,
  kind: "video" | "image",
): Promise<CachedMediaEntry> {
  const cacheKey = `${hostId}::${path}`;
  const cached = mediaCache.get(cacheKey);
  if (cached) return Promise.resolve(cached);
  const existing = mediaInFlight.get(cacheKey);
  if (existing) return existing;

  const task = orbitIpc
    .readWorkspaceFile(hostId, cwd, path)
    .then((res) => {
      if (
        !res ||
        res.truncated ||
        !res.content ||
        (res.content_kind !== "video" && res.content_kind !== "image")
      ) {
        const entry: CachedMediaEntry = { status: "error" };
        mediaCache.set(cacheKey, entry);
        return entry;
      }
      const mime =
        res.mime_type || (kind === "video" ? "video/mp4" : "image/png");
      const blobUrl = base64ToBlobUrl(res.content, mime);
      const entry: CachedMediaEntry = {
        status: "loaded",
        blobUrl,
        mimeType: mime,
        sizeBytes: res.size_bytes,
      };
      // Keep cache bounded
      if (mediaCache.size > 60) {
        const firstKey = mediaCache.keys().next().value;
        if (firstKey) {
          const old = mediaCache.get(firstKey);
          if (old?.blobUrl) URL.revokeObjectURL(old.blobUrl);
          mediaCache.delete(firstKey);
        }
      }
      mediaCache.set(cacheKey, entry);
      return entry;
    })
    .catch(() => {
      const entry: CachedMediaEntry = { status: "error" };
      mediaCache.set(cacheKey, entry);
      return entry;
    })
    .finally(() => {
      mediaInFlight.delete(cacheKey);
    });

  mediaInFlight.set(cacheKey, task);
  return task;
}

const InlineMediaCard = memo(function InlineMediaCard({
  hostId,
  cwd,
  media,
  onOpenFullscreen,
}: {
  hostId: string;
  cwd: string;
  media: InlineMediaRef;
  onOpenFullscreen: (item: { media: InlineMediaRef; blobUrl: string }) => void;
}) {
  const [entry, setEntry] = useState<CachedMediaEntry | null>(
    () => mediaCache.get(`${hostId}::${media.path}`) ?? null,
  );
  const [playingInline, setPlayingInline] = useState(false);

  useEffect(() => {
    let cancelled = false;
    void loadMediaOnce(hostId, cwd, media.path, media.kind).then((res) => {
      if (!cancelled) setEntry(res);
    });
    return () => {
      cancelled = true;
    };
  }, [hostId, cwd, media.path, media.kind]);

  if (entry?.status === "error") {
    return null;
  }

  if (!entry) {
    return (
      <div className="border-border bg-sidebar/60 text-muted-foreground inline-flex items-center gap-2 rounded-xl border px-3 py-2 text-[11.5px]">
        <Loader2 className="h-3.5 w-3.5 animate-spin" />
        <span className="max-w-[240px] truncate font-mono">{media.filename}</span>
      </div>
    );
  }

  const blobUrl = entry.blobUrl!;

  if (media.kind === "video") {
    return (
      <div className="border-border bg-sidebar/50 w-full max-w-[420px] overflow-hidden rounded-xl border shadow-xs">
        <div className="relative bg-black">
          <video
            src={blobUrl}
            controls={playingInline}
            autoPlay={playingInline}
            playsInline
            preload="metadata"
            onClick={() => {
              if (!playingInline) setPlayingInline(true);
            }}
            className="block max-h-[280px] w-full cursor-pointer object-contain"
          />
          {!playingInline && (
            <button
              type="button"
              aria-label={`Play ${media.filename}`}
              onClick={() => setPlayingInline(true)}
              className="absolute inset-0 flex cursor-pointer items-center justify-center bg-black/25 transition-colors hover:bg-black/35"
            >
              <span className="flex h-11 w-11 items-center justify-center rounded-full bg-black/70 text-white shadow-md backdrop-blur-xs">
                <Play className="h-5 w-5 translate-x-[1px] fill-current" />
              </span>
            </button>
          )}
          <button
            type="button"
            title="Fullscreen"
            onClick={() => onOpenFullscreen({ media, blobUrl })}
            className="absolute top-2 right-2 inline-flex h-7 w-7 cursor-pointer items-center justify-center rounded-lg bg-black/60 text-white backdrop-blur-xs transition-colors hover:bg-black/80"
          >
            <Maximize2 className="h-3.5 w-3.5" />
          </button>
        </div>
        <div className="border-border flex items-center justify-between gap-2 border-t px-2.5 py-1.5 text-[11px]">
          <div className="text-muted-foreground flex min-w-0 items-center gap-1.5">
            <Film className="h-3.5 w-3.5 shrink-0" />
            <span className="truncate font-mono" title={media.path}>
              {media.filename}
            </span>
          </div>
          {entry.sizeBytes != null && (
            <span className="text-muted-foreground/75 shrink-0 font-mono text-[10.5px] tabular-nums">
              {(entry.sizeBytes / (1024 * 1024) >= 1
                ? `${(entry.sizeBytes / (1024 * 1024)).toFixed(1)} MB`
                : `${Math.max(1, Math.round(entry.sizeBytes / 1024))} KB`)}
            </span>
          )}
        </div>
      </div>
    );
  }

  return (
    <div className="border-border bg-sidebar/50 w-fit max-w-[360px] overflow-hidden rounded-xl border shadow-xs">
      <div className="group relative bg-black/5">
        <img
          src={blobUrl}
          alt={media.filename}
          onClick={() => onOpenFullscreen({ media, blobUrl })}
          className="block max-h-[260px] max-w-full cursor-zoom-in object-contain"
        />
        <button
          type="button"
          title="Fullscreen"
          onClick={() => onOpenFullscreen({ media, blobUrl })}
          className="absolute top-2 right-2 inline-flex h-7 w-7 cursor-pointer items-center justify-center rounded-lg bg-black/55 text-white opacity-0 backdrop-blur-xs transition-opacity group-hover:opacity-100 hover:bg-black/75"
        >
          <Maximize2 className="h-3.5 w-3.5" />
        </button>
      </div>
      <div className="border-border flex items-center justify-between gap-2 border-t px-2.5 py-1.5 text-[11px]">
        <div className="text-muted-foreground flex min-w-0 items-center gap-1.5">
          <ImageIcon className="h-3.5 w-3.5 shrink-0" />
          <span className="truncate font-mono" title={media.path}>
            {media.filename}
          </span>
        </div>
        {entry.sizeBytes != null && (
          <span className="text-muted-foreground/75 shrink-0 font-mono text-[10.5px] tabular-nums">
            {entry.sizeBytes / (1024 * 1024) >= 1
              ? `${(entry.sizeBytes / (1024 * 1024)).toFixed(1)} MB`
              : `${Math.max(1, Math.round(entry.sizeBytes / 1024))} KB`}
          </span>
        )}
      </div>
    </div>
  );
});

export const InlineMediaStrip = memo(function InlineMediaStrip({
  hostId,
  cwd,
  items,
}: {
  hostId: string;
  cwd: string;
  items: readonly InlineMediaRef[];
}) {
  const [fullscreenItem, setFullscreenItem] = useState<{
    media: InlineMediaRef;
    blobUrl: string;
  } | null>(null);

  useEffect(() => {
    if (!fullscreenItem) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") setFullscreenItem(null);
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [fullscreenItem]);

  if (items.length === 0) return null;

  return (
    <>
      <div className="flex flex-wrap items-start gap-2.5 pt-1">
        {items.map((media) => (
          <InlineMediaCard
            key={media.path}
            hostId={hostId}
            cwd={cwd}
            media={media}
            onOpenFullscreen={setFullscreenItem}
          />
        ))}
      </div>

      {fullscreenItem &&
        createPortal(
          <div
            role="dialog"
            aria-modal="true"
            onClick={() => setFullscreenItem(null)}
            className="fixed inset-0 z-[9999] flex flex-col items-center justify-center bg-black/88 p-8 backdrop-blur-xs"
          >
            <button
              type="button"
              aria-label="Close fullscreen preview"
              title="Close (Esc)"
              onClick={(e) => {
                e.stopPropagation();
                setFullscreenItem(null);
              }}
              className="fixed top-5 right-5 z-[10000] inline-flex h-10 w-10 cursor-pointer items-center justify-center rounded-full border border-white/20 bg-black/75 text-white shadow-lg backdrop-blur-xs transition-colors hover:bg-white/25"
            >
              <X className="h-5 w-5" />
            </button>

            <div
              onClick={(e) => e.stopPropagation()}
              className="relative flex max-h-[86vh] max-w-[90vw] flex-col items-center gap-3"
            >
              {fullscreenItem.media.kind === "video" ? (
                <video
                  src={fullscreenItem.blobUrl}
                  controls
                  autoPlay
                  playsInline
                  className="max-h-[80vh] max-w-[88vw] rounded-xl bg-black shadow-2xl"
                />
              ) : (
                <img
                  src={fullscreenItem.blobUrl}
                  alt={fullscreenItem.media.filename}
                  className="max-h-[80vh] max-w-[88vw] rounded-xl object-contain shadow-2xl"
                />
              )}
              <div className="max-w-[85vw] truncate font-mono text-[11.5px] text-white/75">
                {fullscreenItem.media.path}
              </div>
            </div>
          </div>,
          document.body,
        )}
    </>
  );
});

export const MediaLightboxModal = memo(function MediaLightboxModal({
  hostId,
  cwd,
  path,
  kind,
  onClose,
}: {
  hostId: string;
  cwd: string;
  path: string;
  kind: "video" | "image";
  onClose: () => void;
}) {
  const [entry, setEntry] = useState<CachedMediaEntry | null>(
    () => mediaCache.get(`${hostId}::${path}`) ?? null,
  );

  useEffect(() => {
    let cancelled = false;
    void loadMediaOnce(hostId, cwd, path, kind).then((res) => {
      if (!cancelled) setEntry(res);
    });
    return () => {
      cancelled = true;
    };
  }, [hostId, cwd, path, kind]);

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") onClose();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [onClose]);

  const filename = path.split("/").pop() || path;

  return createPortal(
    <div
      role="dialog"
      aria-modal="true"
      onClick={onClose}
      className="fixed inset-0 z-[9999] flex flex-col items-center justify-center bg-black/88 p-8 backdrop-blur-xs"
    >
      <button
        type="button"
        aria-label="Close fullscreen preview"
        title="Close (Esc)"
        onClick={(e) => {
          e.stopPropagation();
          onClose();
        }}
        className="fixed top-5 right-5 z-[10000] inline-flex h-10 w-10 cursor-pointer items-center justify-center rounded-full border border-white/20 bg-black/75 text-white shadow-lg backdrop-blur-xs transition-colors hover:bg-white/25"
      >
        <X className="h-5 w-5" />
      </button>

      <div
        onClick={(e) => e.stopPropagation()}
        className="relative flex max-h-[86vh] max-w-[90vw] flex-col items-center gap-3"
      >
        {!entry ? (
          <div className="flex items-center gap-2 rounded-xl bg-black/60 px-5 py-3 text-[13px] text-white/85">
            <Loader2 className="h-4 w-4 animate-spin" />
            <span>Loading {filename}…</span>
          </div>
        ) : entry.status === "error" || !entry.blobUrl ? (
          <div className="rounded-xl bg-black/60 px-5 py-3 text-[13px] text-rose-300">
            Failed to load media preview: {filename}
          </div>
        ) : kind === "video" ? (
          <video
            src={entry.blobUrl}
            controls
            autoPlay
            playsInline
            className="max-h-[80vh] max-w-[88vw] rounded-xl bg-black shadow-2xl"
          />
        ) : (
          <img
            src={entry.blobUrl}
            alt={filename}
            className="max-h-[80vh] max-w-[88vw] rounded-xl object-contain shadow-2xl"
          />
        )}
        <div className="max-w-[85vw] truncate font-mono text-[11.5px] text-white/75">{path}</div>
      </div>
    </div>,
    document.body,
  );
});
