import { memo, useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Dialog as BaseDialog } from "@base-ui/react/dialog";
import {
  ChevronLeft,
  ChevronRight,
  Download,
  FileSymlink,
  FileWarning,
  RotateCw,
  X,
} from "lucide-react";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { downloadMediaFile } from "@/lib/download-media";
import { usePanZoom } from "@/lib/drag/use-pan-zoom";
import { useI18n } from "@/lib/i18n";
import { isLoopbackMediaUrl } from "@/lib/media-utils";
import { useDelayedLoading } from "@/lib/use-delayed-loading";
import { cn } from "@/lib/utils";

export interface ImageLightboxItem {
  url: string;
  /** Optional instant preview URL displayed at 0ms while full-resolution `url` loads in background. */
  previewUrl?: string | null;
  label: string;
  path?: string | null;
  hostId?: string;
  cwd?: string;
}

export interface ImageLightboxProps {
  open: boolean;
  items: readonly ImageLightboxItem[];
  initialIndex?: number;
  /** Optional external loading state (e.g. Web/legacy base64 fetch in flight before `items` is ready). */
  loading?: boolean;
  /** Optional external error message when loading failed before an image item URL could be produced. */
  error?: string | null;
  /** Optional filename/label shown during external loading or error states when `items` is empty. */
  fallbackLabel?: string;
  /** Optional file metadata for "Open in Side Panel" when `items` is empty. */
  fallbackItem?: Omit<ImageLightboxItem, "url"> | null;
  onClose: () => void;
  onOpenInSidePanel?: (item: ImageLightboxItem) => void;
  onRetry?: () => void;
  /**
   * Called when the full image URL fails to load. Return `true` if the parent resolved a
   * fallback target and updated `items` so the lightbox stays in loading state instead of
   * flashing an error.
   */
  onImageError?: (item: ImageLightboxItem) => Promise<boolean> | boolean | void;
}

const MIN_ZOOM = 1;
const MAX_ZOOM = 4;
const TOGGLE_ZOOM = 1.85;

function withCacheBustParam(url: string, nonce: number): string {
  if (nonce <= 0 || !isLoopbackMediaUrl(url)) return url;
  const sep = url.includes("?") ? "&" : "?";
  return `${url}${sep}_r=${nonce}`;
}

/**
 * Frameless Claude-style image preview lightbox:
 * - Full-viewport dark scrim with the image floating directly at center (zero card/dialog chrome).
 * - Click anywhere on the scrim or press `Esc` to close.
 * - Click / double-click or wheel/pinch to zoom, drag to pan when zoomed, `0` to reset.
 * - Optional gallery navigation (`←` / `→`) when multiple images are passed.
 */
export const ImageLightbox = memo(function ImageLightbox({
  open,
  items,
  initialIndex = 0,
  loading = false,
  error = null,
  fallbackLabel,
  fallbackItem = null,
  onClose,
  onOpenInSidePanel,
  onRetry,
  onImageError,
}: ImageLightboxProps) {
  const { t } = useI18n();
  const [activeIndex, setActiveIndex] = useState(initialIndex);
  const [stageEl, setStageEl] = useState<HTMLDivElement | null>(null);
  const imgRef = useRef<HTMLImageElement | null>(null);
  const loadedFullUrlsRef = useRef<Set<string>>(new Set());
  const errorProbeSeqRef = useRef(0);
  const [, setFullUpgradeTick] = useState(0);
  const [retryNonce, setRetryNonce] = useState(0);
  const [loadState, setLoadState] = useState<{
    src: string;
    status: "loading" | "loaded" | "error";
    detail: string | null;
  }>({ src: "", status: "loading", detail: null });

  const count = items.length;
  const safeIndex = count > 0 ? Math.min(Math.max(activeIndex, 0), count - 1) : 0;
  const current = count > 0 ? items[safeIndex] : null;
  const hasGallery = count > 1;
  const isOpen = open && (current !== null || loading || Boolean(error));

  const needsProgressiveUpgrade = Boolean(
    isOpen &&
      current &&
      current.previewUrl &&
      current.previewUrl !== current.url &&
      !loadedFullUrlsRef.current.has(current.url),
  );

  useEffect(() => {
    if (!needsProgressiveUpgrade || !current) return;
    const fullUrl = current.url;
    let cancelled = false;
    const preloader = new Image();
    preloader.decoding = "async";
    preloader.onload = () => {
      if (cancelled) return;
      loadedFullUrlsRef.current.add(fullUrl);
      setFullUpgradeTick((n) => n + 1);
    };
    preloader.src = fullUrl;
    return () => {
      cancelled = true;
    };
  }, [needsProgressiveUpgrade, current]);

  const baseImageSrc = current
    ? needsProgressiveUpgrade && current.previewUrl
      ? current.previewUrl
      : current.url
    : "";
  const activeImageSrc = useMemo(
    () => (baseImageSrc ? withCacheBustParam(baseImageSrc, retryNonce) : ""),
    [baseImageSrc, retryNonce],
  );

  const isImgLoaded = Boolean(
    activeImageSrc && loadState.src === activeImageSrc && loadState.status === "loaded",
  );
  const isImgError = Boolean(
    activeImageSrc && loadState.src === activeImageSrc && loadState.status === "error",
  );
  const imgErrorDetail = loadState.src === activeImageSrc ? loadState.detail : null;
  const hasVisibleError = Boolean(error) || isImgError;
  const displayErrorDetail = error || imgErrorDetail;
  const isWaitingForImage = Boolean(
    isOpen && !hasVisibleError && (loading || (current !== null && !isImgLoaded)),
  );
  const showLoadingSpinner = useDelayedLoading(isWaitingForImage);

  useEffect(() => {
    if (!isOpen || !activeImageSrc) return;
    const el = imgRef.current;
    if (el && el.complete && el.naturalWidth > 0) {
      setLoadState((prev) =>
        prev.src === activeImageSrc && prev.status === "loaded"
          ? prev
          : { src: activeImageSrc, status: "loaded", detail: null },
      );
    }
  }, [isOpen, activeImageSrc]);

  useEffect(() => {
    if (!isOpen) {
      errorProbeSeqRef.current += 1;
      setRetryNonce(0);
    }
  }, [isOpen]);

  const {
    zoom,
    isDragging,
    setZoom,
    zoomIn,
    zoomOut,
    resetTransform,
    consumeMovedClick,
    transformStyle,
    pointerHandlers,
  } = usePanZoom({
    open: isOpen && !hasVisibleError && current !== null,
    minZoom: MIN_ZOOM,
    maxZoom: MAX_ZOOM,
    allowPanAtBaseZoom: false,
    zoomStep: 1.25,
    wheelMode: "zoomed-or-mod",
    contentRef: imgRef,
    viewportEl: stageEl,
  });

  useEffect(() => {
    if (!open) return;
    const clamped =
      items.length > 0 ? Math.min(Math.max(initialIndex, 0), items.length - 1) : 0;
    setActiveIndex(clamped);
    resetTransform();
  }, [open, initialIndex, items.length, resetTransform]);

  const stepGallery = useCallback(
    (delta: -1 | 1) => {
      if (count <= 1) return;
      errorProbeSeqRef.current += 1;
      setActiveIndex((prev) => (prev + delta + count) % count);
      resetTransform();
    },
    [count, resetTransform],
  );

  useEffect(() => {
    if (!isOpen) return;
    const onKeyDown = (ev: KeyboardEvent) => {
      if (ev.metaKey || ev.ctrlKey || ev.altKey) return;
      if (ev.key === "ArrowLeft" && count > 1) {
        ev.preventDefault();
        stepGallery(-1);
      } else if (ev.key === "ArrowRight" && count > 1) {
        ev.preventDefault();
        stepGallery(1);
      } else if (ev.key === "+" || ev.key === "=") {
        ev.preventDefault();
        zoomIn();
      } else if (ev.key === "-") {
        ev.preventDefault();
        zoomOut();
      } else if (ev.key === "0") {
        ev.preventDefault();
        resetTransform();
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [isOpen, count, stepGallery, zoomIn, zoomOut, resetTransform]);

  const handleImageClick = (ev: React.MouseEvent<HTMLImageElement>) => {
    ev.stopPropagation();
    if (consumeMovedClick()) return;
    if (zoom > 1.01) {
      resetTransform();
    } else {
      setZoom(TOGGLE_ZOOM);
    }
  };

  const handleRetry = useCallback(() => {
    errorProbeSeqRef.current += 1;
    setRetryNonce((n) => n + 1);
    onRetry?.();
  }, [onRetry]);

  const handleImageError = useCallback(() => {
    if (!current) return;
    if (needsProgressiveUpgrade) {
      loadedFullUrlsRef.current.add(current.url);
      setFullUpgradeTick((n) => n + 1);
      return;
    }
    const failedSrc = activeImageSrc;
    const failedItem = current;
    const reqId = ++errorProbeSeqRef.current;
    void (async () => {
      try {
        if (onImageError) {
          const recovered = await onImageError(failedItem);
          if (recovered || reqId !== errorProbeSeqRef.current) return;
        }
      } catch {
        if (reqId !== errorProbeSeqRef.current) return;
      }

      let detail: string | null = null;
      if (isLoopbackMediaUrl(failedItem.url)) {
        const ctrl = new AbortController();
        const timer = setTimeout(() => ctrl.abort(), 4000);
        try {
          const res = await fetch(failedItem.url, {
            method: "GET",
            headers: { Range: "bytes=0-0" },
            signal: ctrl.signal,
          });
          if (!res.ok) {
            const body = (await res.text()).trim();
            if (body) detail = body.slice(0, 280);
          }
        } catch {
          // Network or abort error; fall back to localized generic message
        } finally {
          clearTimeout(timer);
        }
      }
      if (reqId !== errorProbeSeqRef.current) return;
      setLoadState({ src: failedSrc, status: "error", detail });
    })();
  }, [current, needsProgressiveUpgrade, activeImageSrc, onImageError]);

  const effectiveMeta = current ?? fallbackItem;
  const displayLabel = effectiveMeta?.label || fallbackLabel || "";
  const sidePanelTarget: ImageLightboxItem | null =
    current && current.path && current.hostId
      ? current
      : fallbackItem && fallbackItem.path && fallbackItem.hostId
        ? { url: "", ...fallbackItem }
        : null;
  const canOpenInSidePanel = Boolean(sidePanelTarget && onOpenInSidePanel);

  return (
    <BaseDialog.Root
      open={isOpen}
      onOpenChange={(next) => {
        if (!next) onClose();
      }}
    >
      <BaseDialog.Portal>
        <BaseDialog.Backdrop className="orbit-dialog-overlay fixed inset-0 z-50 bg-black/82 backdrop-blur-[6px]" />
        <BaseDialog.Popup
          data-slot="dialog-content"
          aria-label={displayLabel || t("common.close")}
          className="orbit-dialog-content fixed inset-0 z-50 flex items-center justify-center bg-transparent p-0 outline-none select-none"
        >
          <BaseDialog.Title className="sr-only">{displayLabel}</BaseDialog.Title>
          <BaseDialog.Description className="sr-only">
            {effectiveMeta?.path || displayLabel}
          </BaseDialog.Description>

          {/* Full-viewport click-to-dismiss scrim holding only the floating image */}
          <div
            ref={setStageEl}
            onClick={onClose}
            className="relative flex size-full items-center justify-center overflow-hidden p-8 sm:p-12"
          >
            {/* Floating minimal top-right actions (Claude-style translucent circles) */}
            <div
              onClick={(e) => e.stopPropagation()}
              className="fixed top-4 right-4 z-10 flex items-center gap-1.5"
            >
              {current && !hasVisibleError && (
                <button
                  type="button"
                  title={t("media.download")}
                  aria-label={t("media.download")}
                  onClick={() =>
                    void downloadMediaFile({
                      hostId: current.hostId ?? null,
                      cwd: current.cwd ?? null,
                      path: current.path ?? null,
                      url: current.url,
                      filename: current.label,
                    })
                  }
                  className="orbit-press inline-flex size-8 cursor-pointer items-center justify-center rounded-full border border-white/12 bg-black/45 text-white/80 backdrop-blur-md transition-colors hover:bg-black/70 hover:text-white focus-visible:ring-2 focus-visible:ring-white/40 focus-visible:outline-none"
                >
                  <Download className="size-[14px] stroke-[1.8]" />
                </button>
              )}
              {canOpenInSidePanel && sidePanelTarget && (
                <button
                  type="button"
                  title={t("stage.openInPanel")}
                  aria-label={t("stage.openInPanel")}
                  onClick={() => onOpenInSidePanel?.(sidePanelTarget)}
                  className="orbit-press inline-flex size-8 cursor-pointer items-center justify-center rounded-full border border-white/12 bg-black/45 text-white/80 backdrop-blur-md transition-colors hover:bg-black/70 hover:text-white focus-visible:ring-2 focus-visible:ring-white/40 focus-visible:outline-none"
                >
                  <FileSymlink className="size-[14px] stroke-[1.8]" />
                </button>
              )}
              <button
                type="button"
                title={t("common.close")}
                aria-label={t("common.close")}
                onClick={onClose}
                className="orbit-press inline-flex size-8 cursor-pointer items-center justify-center rounded-full border border-white/12 bg-black/45 text-white/80 backdrop-blur-md transition-colors hover:bg-black/70 hover:text-white focus-visible:ring-2 focus-visible:ring-white/40 focus-visible:outline-none"
              >
                <X className="size-[15px] stroke-[1.9]" />
              </button>
            </div>

            {/* Quiet gallery arrows only when previewing a multi-image set */}
            {hasGallery && (
              <>
                <button
                  type="button"
                  aria-label="Previous image"
                  onClick={(e) => {
                    e.stopPropagation();
                    stepGallery(-1);
                  }}
                  className="orbit-press fixed top-1/2 left-4 z-10 inline-flex size-9 -translate-y-1/2 cursor-pointer items-center justify-center rounded-full border border-white/12 bg-black/45 text-white/80 backdrop-blur-md transition-colors hover:bg-black/70 hover:text-white focus-visible:ring-2 focus-visible:ring-white/40 focus-visible:outline-none"
                >
                  <ChevronLeft className="size-4.5 stroke-[1.9]" />
                </button>
                <button
                  type="button"
                  aria-label="Next image"
                  onClick={(e) => {
                    e.stopPropagation();
                    stepGallery(1);
                  }}
                  className="orbit-press fixed top-1/2 right-4 z-10 inline-flex size-9 -translate-y-1/2 cursor-pointer items-center justify-center rounded-full border border-white/12 bg-black/45 text-white/80 backdrop-blur-md transition-colors hover:bg-black/70 hover:text-white focus-visible:ring-2 focus-visible:ring-white/40 focus-visible:outline-none"
                >
                  <ChevronRight className="size-4.5 stroke-[1.9]" />
                </button>
              </>
            )}

            {/* Subtle centered spinner while remote/local image is loading */}
            {showLoadingSpinner && (
              <div
                onClick={(e) => e.stopPropagation()}
                className="pointer-events-none fixed inset-0 flex items-center justify-center"
              >
                <div className="flex items-center gap-2 rounded-full border border-white/12 bg-black/55 px-3.5 py-2 text-[12px] text-white/80 backdrop-blur-md">
                  <OrbitSpinner size={14} className="text-white/80" />
                  {displayLabel && <span className="max-w-[240px] truncate">{displayLabel}</span>}
                </div>
              </div>
            )}

            {/* Restrained monochrome error card when image fails to load */}
            {hasVisibleError ? (
              <div
                onClick={(e) => e.stopPropagation()}
                className="flex max-w-[440px] flex-col items-center gap-2 rounded-xl border border-white/12 bg-black/68 px-6 py-5 text-center backdrop-blur-md select-text"
              >
                <FileWarning className="size-5 text-white/60" />
                <div className="text-[13px] font-medium text-white/90">
                  {t("media.unableToLoadImage")}
                </div>
                {displayLabel && (
                  <div className="max-w-full truncate text-[12px] text-white/60">
                    {displayLabel}
                  </div>
                )}
                {displayErrorDetail && (
                  <div className="max-w-full break-words font-mono text-[11.5px] leading-relaxed text-white/55">
                    {displayErrorDetail}
                  </div>
                )}
                <div className="mt-1.5 flex items-center gap-2">
                  <button
                    type="button"
                    onClick={handleRetry}
                    className="orbit-press inline-flex cursor-pointer items-center gap-1.5 rounded-lg border border-white/15 bg-white/10 px-3 py-1.5 text-[12px] text-white/90 transition-colors hover:bg-white/18 focus-visible:ring-2 focus-visible:ring-white/40 focus-visible:outline-none"
                  >
                    <RotateCw className="size-[13px]" />
                    <span>{t("common.retry")}</span>
                  </button>
                  {canOpenInSidePanel && sidePanelTarget && (
                    <button
                      type="button"
                      onClick={() => onOpenInSidePanel?.(sidePanelTarget)}
                      className="orbit-press inline-flex cursor-pointer items-center gap-1.5 rounded-lg border border-white/12 bg-transparent px-3 py-1.5 text-[12px] text-white/80 transition-colors hover:bg-white/10 hover:text-white focus-visible:ring-2 focus-visible:ring-white/40 focus-visible:outline-none"
                    >
                      <FileSymlink className="size-[13px]" />
                      <span>{t("stage.openInPanel")}</span>
                    </button>
                  )}
                </div>
              </div>
            ) : (
              /* Pure floating image — no card, no frame, no title bar */
              current && (
                <img
                  key={activeImageSrc}
                  ref={imgRef}
                  src={activeImageSrc}
                  alt={current.label}
                  draggable={false}
                  onClick={handleImageClick}
                  onLoad={() =>
                    setLoadState({ src: activeImageSrc, status: "loaded", detail: null })
                  }
                  onError={handleImageError}
                  {...pointerHandlers}
                  style={transformStyle}
                  className={cn(
                    "max-h-[88vh] max-w-[90vw] rounded-lg object-contain shadow-[0_24px_80px_rgba(0,0,0,0.55)] transition-opacity duration-150 will-change-transform",
                    isImgLoaded ? "opacity-100" : "opacity-0",
                    zoom > 1.01
                      ? cn("touch-none", isDragging ? "cursor-grabbing" : "cursor-grab")
                      : "cursor-zoom-in",
                  )}
                />
              )
            )}

            {/* Minimal index indicator only for multi-image gallery */}
            {hasGallery && (
              <div
                onClick={(e) => e.stopPropagation()}
                className="tabular-nums fixed bottom-5 left-1/2 z-10 -translate-x-1/2 rounded-full border border-white/10 bg-black/50 px-2.5 py-0.5 font-mono text-[11px] text-white/80 backdrop-blur-md"
              >
                {safeIndex + 1} / {count}
              </div>
            )}
          </div>
        </BaseDialog.Popup>
      </BaseDialog.Portal>
    </BaseDialog.Root>
  );
});
