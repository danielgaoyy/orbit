import { memo, useCallback, useEffect, useMemo, useRef, useState } from "react";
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
import {
  normalizeWorkspacePathCandidate,
  resolveUniqueCrossHostFileTarget,
  resolveUniqueWorkspaceFileSuffix,
} from "@/lib/file-links";
import { isAbsoluteHostPath } from "@/lib/host-path";
import { useI18n } from "@/lib/i18n";
import {
  basenameOfPath,
  buildMediaVariantUrl,
  isLoopbackMediaUrl,
} from "@/lib/media-utils";
import { orbitIpc } from "@/lib/orbit-ipc";
import { isLocalHostCard } from "@/lib/projects";
import { useDelayedLoading } from "@/lib/use-delayed-loading";
import {
  collectDesktopHostRootEntries,
  fileCacheKey,
  getOrbitState,
  orbitActions,
  useOrbitSelector,
} from "@/state/orbit-store";

interface ResolvedMediaTargetOverride {
  hostId: string;
  cwd: string;
  path: string;
}

export const MediaPreviewModal = memo(function MediaPreviewModal() {
  const { t } = useI18n();
  const target = useOrbitSelector((s) => s.mediaPreviewTarget);
  const targetRef = useRef(target);
  targetRef.current = target;

  const [resolvedOverride, setResolvedOverride] =
    useState<ResolvedMediaTargetOverride | null>(null);
  const fallbackTriedRef = useRef<Set<string>>(new Set());
  const fallbackInFlightRef = useRef(false);

  useEffect(() => {
    setResolvedOverride(null);
    fallbackTriedRef.current = new Set();
    fallbackInFlightRef.current = false;
  }, [target]);

  const hostId = resolvedOverride?.hostId ?? target?.hostId ?? "";
  const cwd = resolvedOverride?.cwd ?? target?.cwd ?? "~";
  const path = resolvedOverride?.path ?? target?.path ?? "";
  const hasDirectUrl = Boolean(target?.localUrl && !resolvedOverride);

  const isLocalHost = useOrbitSelector((s) => {
    const host = hostId ? s.hostDetails[hostId]?.host : null;
    return host ? isLocalHostCard(host) : false;
  });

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

  const directMediaUrl = hasDirectUrl ? (target?.localUrl ?? null) : resolvedRangeUrl;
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

  const tryResolveFallbackTarget = useCallback(async (): Promise<boolean> => {
    const activeTarget = targetRef.current;
    if (
      !activeTarget ||
      hasDirectUrl ||
      !hostId ||
      !path ||
      fallbackInFlightRef.current
    ) {
      return false;
    }
    fallbackInFlightRef.current = true;
    try {
      const candidates: ResolvedMediaTargetOverride[] = [];
      const seen = new Set<string>([`${hostId}::${cwd}::${path}`]);
      const pushCandidate = (cand: ResolvedMediaTargetOverride) => {
        const key = `${cand.hostId}::${cand.cwd}::${cand.path}`;
        if (seen.has(key) || fallbackTriedRef.current.has(key)) return;
        seen.add(key);
        candidates.push(cand);
      };

      const normalizedFallback = activeTarget.fallbackPath
        ? normalizeWorkspacePathCandidate(activeTarget.fallbackPath, cwd)
        : null;
      if (normalizedFallback && normalizedFallback !== path) {
        pushCandidate({ hostId, cwd, path: normalizedFallback });
      }

      const isRelPrimary = !isAbsoluteHostPath(path) && !path.startsWith("~/");
      const isRelFallback = Boolean(
        normalizedFallback &&
          !isAbsoluteHostPath(normalizedFallback) &&
          !normalizedFallback.startsWith("~/"),
      );
      if (cwd && cwd !== "~" && (isRelPrimary || isRelFallback)) {
        await orbitActions.ensureWorkspaceFiles(hostId, cwd);
        if (targetRef.current !== activeTarget) return false;
        const files = getOrbitState().workspaceFilesCache[`${hostId}::${cwd}`];
        if (normalizedFallback && isRelFallback) {
          const match = resolveUniqueWorkspaceFileSuffix(normalizedFallback, files);
          if (match) pushCandidate({ hostId, cwd, path: match });
        }
        if (isRelPrimary) {
          const match = resolveUniqueWorkspaceFileSuffix(path, files);
          if (match) pushCandidate({ hostId, cwd, path: match });
        }
      }

      if (isAbsoluteHostPath(path)) {
        const crossHost = resolveUniqueCrossHostFileTarget(
          path,
          collectDesktopHostRootEntries(getOrbitState()),
          hostId,
        );
        if (crossHost) {
          pushCandidate({
            hostId: crossHost.hostId,
            cwd: crossHost.cwd,
            path: crossHost.path,
          });
        }
      }

      for (const cand of candidates) {
        if (targetRef.current !== activeTarget) return false;
        const key = `${cand.hostId}::${cand.cwd}::${cand.path}`;
        fallbackTriedRef.current.add(key);

        let probed: Awaited<ReturnType<typeof orbitIpc.resolveMediaUrl>> = null;
        try {
          probed = await orbitIpc.resolveMediaUrl(cand.hostId, cand.cwd, cand.path);
        } catch {
          probed = null;
        }
        if (targetRef.current !== activeTarget) return false;

        if (probed?.url && isLoopbackMediaUrl(probed.url)) {
          const ctrl = new AbortController();
          const timer = setTimeout(() => ctrl.abort(), 5000);
          try {
            const res = await fetch(probed.url, {
              method: "HEAD",
              signal: ctrl.signal,
            });
            if (res.ok && targetRef.current === activeTarget) {
              setResolvedOverride(cand);
              return true;
            }
          } catch {
            // Try next fallback candidate
          } finally {
            clearTimeout(timer);
          }
        } else if (!probed?.url) {
          await orbitActions.loadWorkspaceFile(cand.hostId, cand.cwd, cand.path, false);
          if (targetRef.current !== activeTarget) return false;
          const entry =
            getOrbitState().fileViewCache[fileCacheKey(cand.hostId, cand.cwd, cand.path)];
          if (entry?.status === "ready") {
            setResolvedOverride(cand);
            return true;
          }
        }
      }
      return false;
    } finally {
      fallbackInFlightRef.current = false;
    }
  }, [hasDirectUrl, hostId, cwd, path]);

  useEffect(() => {
    if (needsLegacyBase64Load && cacheEntry?.status === "error" && !cacheEntry.data) {
      void tryResolveFallbackTarget();
    }
  }, [needsLegacyBase64Load, cacheEntry?.status, cacheEntry?.data, tryResolveFallbackTarget]);

  const close = () => orbitActions.closeMediaPreview();

  const handleCite = (citation: string) => {
    orbitActions.insertCitationIntoComposer(citation);
    close();
  };

  const handleOpenInSidePanel =
    target && hostId && path
      ? () => {
          const p = path;
          const h = hostId;
          const c = cwd || "~";
          close();
          orbitActions.openFileInSidePanel(p, { hostId: h, cwd: c });
        }
      : undefined;

  const data = cacheEntry?.data ?? null;
  const displayName = target
    ? basenameOfPath((resolvedOverride ? resolvedOverride.path : target.filename) || path || "Attachment")
    : "";

  const effectiveImagePreviewUrl = useMemo(() => {
    if (!target || target.kind !== "image") return null;
    if (target.previewUrl && !resolvedOverride) return target.previewUrl;
    if (!isLocalHost && directMediaUrl && isLoopbackMediaUrl(directMediaUrl)) {
      return buildMediaVariantUrl(directMediaUrl, {
        kind: "image-preview",
        maxEdge: 1280,
        quality: 82,
      });
    }
    return null;
  }, [target, resolvedOverride, isLocalHost, directMediaUrl]);

  // Frameless pan/zoom lightbox for `kind === "image"` (conversation inline images, media links, side panel)
  const imageLightboxItems = useMemo<ImageLightboxItem[]>(() => {
    if (!target || target.kind !== "image") return [];
    if (target.gallery && target.gallery.length > 0 && !resolvedOverride) {
      return target.gallery;
    }
    const url =
      directMediaUrl ||
      (data?.content && data.mime_type ? `data:${data.mime_type};base64,${data.content}` : "");
    if (!url) return [];
    return [
      {
        url,
        previewUrl: effectiveImagePreviewUrl,
        label: displayName,
        path,
        hostId: hostId || undefined,
        cwd: cwd || undefined,
      },
    ];
  }, [
    target,
    resolvedOverride,
    directMediaUrl,
    effectiveImagePreviewUrl,
    data?.content,
    data?.mime_type,
    displayName,
    path,
    hostId,
    cwd,
  ]);

  const isInitialLoading = Boolean(
    target &&
      !directMediaUrl &&
      (!rangeProbeDone ||
        (needsLegacyBase64Load && (!cacheEntry || cacheEntry.status === "loading") && !data)),
  );
  const showLoadingIndicator = useDelayedLoading(isInitialLoading);

  if (target?.kind === "image") {
    const legacyImageError =
      needsLegacyBase64Load && cacheEntry?.status === "error" && !data
        ? cacheEntry.error || t("media.unableToLoadImage")
        : null;
    return (
      <ImageLightbox
        open={true}
        items={imageLightboxItems}
        initialIndex={target.galleryInitialIndex ?? 0}
        loading={isInitialLoading}
        error={legacyImageError}
        fallbackLabel={displayName}
        fallbackItem={
          path && hostId
            ? {
                label: displayName,
                path,
                hostId,
                cwd,
              }
            : null
        }
        onClose={close}
        onRetry={() => {
          if (needsLegacyBase64Load && hostId && path) {
            void orbitActions.loadWorkspaceFile(hostId, cwd, path, true);
          }
        }}
        onImageError={tryResolveFallbackTarget}
        onOpenInSidePanel={
          handleOpenInSidePanel
            ? (item) => {
                close();
                if (item.path) {
                  orbitActions.openFileInSidePanel(item.path, {
                    hostId: item.hostId ?? (hostId || undefined),
                    cwd: item.cwd ?? (cwd || undefined),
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
          <DialogDescription>{path || displayName}</DialogDescription>
        </DialogHeader>

        {target && (
          <div className="flex min-h-0 flex-1 flex-col overflow-hidden pr-0">
            {isInitialLoading ? (
              showLoadingIndicator ? (
                <div className="orbit-stage-enter text-muted-foreground flex flex-1 items-center justify-center gap-2 py-20 text-[13px]">
                  <OrbitSpinner size={15} />
                  <span>{t("media.loadingAttachment", { name: displayName })}</span>
                </div>
              ) : (
                <div className="flex flex-1 py-20" />
              )
            ) : needsLegacyBase64Load && cacheEntry?.status === "error" && !data ? (
              <div className="text-muted-foreground flex flex-1 flex-col items-center justify-center gap-2 px-6 py-20 text-center">
                <FileWarning className="size-5 opacity-65" />
                <div className="text-foreground/85 text-[13px] font-medium">
                  {t("media.unableToLoadAttachment")}
                </div>
                <div className="max-w-md font-mono text-[11.5px] opacity-75">
                  {cacheEntry.error}
                </div>
                <button
                  type="button"
                  onClick={() => void orbitActions.loadWorkspaceFile(hostId, cwd, path, true)}
                  className="border-border hover:bg-accent text-foreground mt-1 cursor-pointer rounded-lg border px-3 py-1 text-[12px] transition-colors"
                >
                  {t("common.retry")}
                </button>
              </div>
            ) : effectiveKind === "pdf" ? (
              <PdfViewer
                key={viewerKey}
                filename={displayName}
                path={path || target.path}
                hostId={hostId || target.hostId}
                cwd={cwd || target.cwd}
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
                path={path || target.path}
                hostId={hostId || target.hostId}
                cwd={cwd || target.cwd}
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
