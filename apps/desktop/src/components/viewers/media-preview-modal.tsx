import { memo, useEffect, useMemo, useState } from "react";
import { FileWarning } from "lucide-react";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog-tabs";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { ImageLightbox, type ImageLightboxItem } from "@/components/viewers/image-lightbox";
import { MediaPlayer } from "@/components/viewers/media-player";
import { PdfViewer } from "@/components/viewers/pdf-viewer";
import { basenameOfPath } from "@/lib/media-utils";
import { orbitIpc } from "@/lib/orbit-ipc";
import { useDelayedLoading } from "@/lib/use-delayed-loading";
import { fileCacheKey, orbitActions, useOrbitSelector } from "@/state/orbit-store";

export const MediaPreviewModal = memo(function MediaPreviewModal() {
  const target = useOrbitSelector((s) => s.mediaPreviewTarget);

  const hostId = target?.hostId ?? "";
  const cwd = target?.cwd ?? "~";
  const path = target?.path ?? "";
  const hasDirectUrl = Boolean(target?.localUrl);
  const [resolvedRangeUrl, setResolvedRangeUrl] = useState<string | null>(null);
  const [resolvedMime, setResolvedMime] = useState<string | null>(null);
  const [rangeProbeDone, setRangeProbeDone] = useState(false);

  useEffect(() => {
    setResolvedRangeUrl(null);
    setResolvedMime(null);
    if (!target || hasDirectUrl || !hostId || !path) {
      setRangeProbeDone(true);
      return;
    }
    let cancelled = false;
    setRangeProbeDone(false);
    void orbitIpc
      .resolveMediaUrl(hostId, cwd, path)
      .then((res) => {
        if (cancelled) return;
        if (res?.url) {
          setResolvedRangeUrl(res.url);
          setResolvedMime(res.mime_type || null);
        }
        setRangeProbeDone(true);
      })
      .catch(() => {
        if (!cancelled) setRangeProbeDone(true);
      });
    return () => {
      cancelled = true;
    };
  }, [target, hasDirectUrl, hostId, cwd, path]);

  const directMediaUrl = target?.localUrl || resolvedRangeUrl;
  const needsLegacyBase64Load = Boolean(
    target && !directMediaUrl && rangeProbeDone && hostId && path,
  );
  const cKey = needsLegacyBase64Load ? fileCacheKey(hostId, cwd, path) : "";
  const cacheEntry = useOrbitSelector((s) => (cKey ? (s.fileViewCache[cKey] ?? null) : null));

  useEffect(() => {
    if (needsLegacyBase64Load && !cacheEntry) {
      void orbitActions.loadWorkspaceFile(hostId, cwd, path, false);
    }
  }, [needsLegacyBase64Load, hostId, cwd, path, cacheEntry]);

  const close = () => orbitActions.closeMediaPreview();

  const handleCite = (citation: string) => {
    orbitActions.insertCitationIntoComposer(citation);
    close();
  };

  const handleOpenInSidePanel =
    target && target.hostId && target.path
      ? () => {
          const p = target.path!;
          const h = target.hostId!;
          const c = target.cwd ?? "~";
          close();
          orbitActions.openFileInSidePanel(p, { hostId: h, cwd: c });
        }
      : undefined;

  const data = cacheEntry?.data ?? null;
  const displayName = target ? basenameOfPath(target.filename || target.path || "Attachment") : "";

  // Frameless pan/zoom lightbox for `kind === "image"` (conversation inline images, media links, side panel)
  const imageLightboxItems = useMemo<ImageLightboxItem[]>(() => {
    if (!target || target.kind !== "image") return [];
    if (target.gallery && target.gallery.length > 0) {
      return target.gallery;
    }
    const url =
      directMediaUrl ||
      (data?.content && data.mime_type ? `data:${data.mime_type};base64,${data.content}` : "");
    if (!url) return [];
    return [
      {
        url,
        previewUrl: target.previewUrl ?? null,
        label: displayName,
        path: target.path,
        hostId: target.hostId ?? undefined,
        cwd: target.cwd ?? undefined,
      },
    ];
  }, [target, directMediaUrl, data?.content, data?.mime_type, displayName]);

  const isInitialLoading = Boolean(
    target &&
      !directMediaUrl &&
      (!rangeProbeDone ||
        (needsLegacyBase64Load && (!cacheEntry || cacheEntry.status === "loading") && !data)),
  );
  const showLoadingIndicator = useDelayedLoading(isInitialLoading);

  if (target?.kind === "image") {
    return (
      <ImageLightbox
        open={imageLightboxItems.length > 0}
        items={imageLightboxItems}
        initialIndex={target.galleryInitialIndex ?? 0}
        onClose={close}
        onOpenInSidePanel={
          handleOpenInSidePanel
            ? (item) => {
                close();
                if (item.path) {
                  orbitActions.openFileInSidePanel(item.path, {
                    hostId: item.hostId ?? target.hostId ?? undefined,
                    cwd: item.cwd ?? target.cwd ?? undefined,
                  });
                }
              }
            : undefined
        }
      />
    );
  }

  const effectiveKind =
    data && (data.content_kind === "pdf" || data.content_kind === "audio" || data.content_kind === "video")
      ? data.content_kind
      : target?.kind ?? "pdf";

  const isAudioOnly = effectiveKind === "audio";
  const viewerKey = `${hostId}:${cwd}:${path}:${directMediaUrl ?? ""}`;

  return (
    <Dialog open={target !== null} onOpenChange={(open) => !open && close()}>
      <DialogContent
        className={
          isAudioOnly
            ? "w-[calc(100vw-2rem)] max-w-2xl gap-0 overflow-hidden p-0"
            : "flex h-[84vh] w-[calc(100vw-2.5rem)] max-w-5xl flex-col gap-0 overflow-hidden p-0"
        }
      >
        <DialogHeader className="sr-only">
          <DialogTitle>{displayName}</DialogTitle>
          <DialogDescription>{target?.path ?? displayName}</DialogDescription>
        </DialogHeader>

        {target && (
          <div className="flex min-h-0 flex-1 flex-col overflow-hidden pr-0">
            {isInitialLoading ? (
              showLoadingIndicator ? (
                <div className="orbit-stage-enter text-muted-foreground flex flex-1 items-center justify-center gap-2 py-20 text-[13px]">
                  <OrbitSpinner size={15} />
                  <span>Loading {displayName}…</span>
                </div>
              ) : (
                <div className="flex flex-1 py-20" />
              )
            ) : needsLegacyBase64Load && cacheEntry?.status === "error" && !data ? (
              <div className="text-muted-foreground flex flex-1 flex-col items-center justify-center gap-2 px-6 py-20 text-center">
                <FileWarning className="size-5 opacity-65" />
                <div className="text-foreground/85 text-[13px] font-medium">
                  Unable to load media attachment
                </div>
                <div className="max-w-md font-mono text-[11.5px] opacity-75">
                  {cacheEntry.error}
                </div>
                <button
                  type="button"
                  onClick={() => void orbitActions.loadWorkspaceFile(hostId, cwd, path, true)}
                  className="border-border hover:bg-accent text-foreground mt-1 cursor-pointer rounded-lg border px-3 py-1 text-[12px] transition-colors"
                >
                  Retry
                </button>
              </div>
            ) : effectiveKind === "pdf" ? (
              <PdfViewer
                key={viewerKey}
                filename={displayName}
                path={target.path}
                hostId={target.hostId}
                cwd={target.cwd}
                sourceUrl={directMediaUrl}
                base64Content={directMediaUrl ? null : (data?.content ?? null)}
                sizeBytes={data?.size_bytes ?? target.sizeBytes}
                truncated={directMediaUrl ? false : Boolean(data?.truncated)}
                pageCountHint={target.pdfPageCount ?? null}
                onCitePage={handleCite}
                onOpenInSidePanel={handleOpenInSidePanel}
                className="min-h-0 flex-1 [&>div:first-child]:pr-10"
              />
            ) : (
              <MediaPlayer
                key={viewerKey}
                kind={effectiveKind}
                filename={displayName}
                path={target.path}
                hostId={target.hostId}
                cwd={target.cwd}
                sourceUrl={directMediaUrl}
                base64Content={directMediaUrl ? null : (data?.content ?? null)}
                mimeType={resolvedMime ?? data?.mime_type ?? target.mimeType}
                sizeBytes={data?.size_bytes ?? target.sizeBytes}
                truncated={directMediaUrl ? false : Boolean(data?.truncated)}
                onCiteTimestamp={handleCite}
                onOpenInSidePanel={handleOpenInSidePanel}
                className="min-h-0 flex-1 [&>div:first-child]:pr-10"
              />
            )}
          </div>
        )}
      </DialogContent>
    </Dialog>
  );
});
