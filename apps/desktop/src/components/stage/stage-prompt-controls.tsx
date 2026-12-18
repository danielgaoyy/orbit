import {
  Suspense,
  lazy,
  memo,
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type ReactElement,
} from "react";
import { createPortal } from "react-dom";
import {
  AlertTriangle,
  ArrowUpRight,
  Bot,
  Check,
  ChevronRight,
  Copy,
  Crosshair,
  Download,
  FileCode2,
  FileDiff,
  FileImage,
  FileText,
  Film,
  Folder,
  GitBranch,
  GitCompareArrows,
  GitFork,
  GitPullRequest,
  Globe,
  Maximize2,
  MessageSquareText,
  Music,
  Play,
  Quote,
  Sparkles,
  SquareTerminal,
  Undo2,
  type LucideIcon,
} from "lucide-react";
import { InlineDirectiveToken } from "@/components/composer/composer-directive-token";
import {
  MarkdownBlocksView,
  MarkdownLinkProvider,
  useClipboardCopy,
} from "@/components/markdown-blocks";
import type { ImageLightboxItem } from "@/components/viewers/image-lightbox";
import { resolveSemanticFileIcon } from "@/lib/semantic-file-icon";
import { resolveSlashCommandIcon } from "@/lib/slash-command-icon";
import { downloadMediaFile } from "@/lib/download-media";
import { orbitIpc } from "@/lib/orbit-ipc";

const LazyImageLightbox = lazy(() =>
  import("@/components/viewers/image-lightbox").then((m) => ({ default: m.ImageLightbox })),
);
import { DiffStat } from "@/components/ui/diff-stat";
import { MiddleTruncatedPath } from "@/components/ui/middle-truncated-path";
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuGroup,
  DropdownMenuItem,
  DropdownMenuTrigger,
} from "@/components/ui/overlays";
import { extractDirectAgentMessagePresentation } from "@/lib/agent-message-clean";
import { openOrbitLink, prefetchOrbitLink } from "@/lib/file-links";
import { cancelHoverPrefetch, makePrefetchTriggerProps } from "@/lib/file-prefetch";
import { type MessageKey, useI18n } from "@/lib/i18n";
import {
  buildMediaVariantUrl,
  detectRichMediaKind,
  isLoopbackMediaUrl,
} from "@/lib/media-utils";
import { isLocalHostCard } from "@/lib/projects";
import {
  type AgentCardView,
  type PromptBadge,
  type TimelineItemView,
  type TurnFileDiffSummaryView,
} from "@/lib/orbit-ipc";
import {
  getCachedPromptImage,
  loadPromptImage,
  lookupRecentSentTurnImage,
  type PromptImageEntry,
} from "@/lib/prompt-image-cache";
import { stripWorkspacePrefix } from "@/lib/timeline-coalesce";
import { normalizeDirectiveLabel } from "@/lib/slash-commands";
import { cn, prefersReducedMotion } from "@/lib/utils";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";
import { personalAgentMatchRank } from "@/state/selectors/personal-agent-selectors";
import {
  type PromptImagePreviewTarget,
  type PromptSourceMeta,
  USER_PROMPT_PREVIEW_MAX_PX,
  type ViewportAnchorHoldFn,
  extractUserPromptPresentation,
  formatFullTimestampTooltip,
  formatRelativeTimeLabel,
  mayUserPromptOverflow,
  observeSharedBubbleResize,
  useSharedRelativeNow,
} from "./stage-helpers";

export type { PromptSourceMeta };

const PROMPT_BADGE_ICONS: Partial<Record<PromptBadge["kind"], LucideIcon>> = {
  skill: Sparkles,
  command: SquareTerminal,
  folder: Folder,
  pr: GitPullRequest,
  web: Globe,
  terminal: SquareTerminal,
  image: FileImage,
  pdf: FileText,
  video: Film,
  audio: Music,
  quote: Quote,
  element: Crosshair,
};

const STAGE_ICON_BTN_CLASS =
  "text-muted-foreground hover:text-foreground hover:bg-accent/65 orbit-press relative inline-flex size-[22px] cursor-pointer items-center justify-center rounded-md";

const DELIVERY_LABEL_KEYS: Record<string, MessageKey> = {
  queued: "stage.deliveryQueued",
  dropped: "stage.deliveryDropped",
  failed: "stage.deliveryFailed",
};

function resolvePromptBadgeIcon(badge: PromptBadge): LucideIcon {
  if (badge.kind === "slash") return resolveSlashCommandIcon(normalizeDirectiveLabel(badge.label));
  if (badge.kind === "file") return resolveSemanticFileIcon(badge.label);
  if (badge.kind === "git_diff") return /staged/i.test(badge.label) ? GitCompareArrows : FileDiff;
  if (badge.kind === "paste") {
    const cleanName = badge.label.split("·")[0]?.trim() ?? "";
    return cleanName.includes(".") ? resolveSemanticFileIcon(cleanName) : FileText;
  }
  return PROMPT_BADGE_ICONS[badge.kind] ?? FileText;
}

const PromptImageThumbnail = memo(function PromptImageThumbnail({
  badge,
  allImageBadges,
  cleanText,
  imageIndex,
  hostId,
  agentId,
  cwd,
  onPreviewImage,
}: {
  badge: PromptBadge;
  allImageBadges: readonly PromptBadge[];
  cleanText: string;
  imageIndex: number;
  hostId: string;
  agentId: string;
  cwd: string;
  onPreviewImage: (img: PromptImagePreviewTarget) => void;
}) {
  const { t } = useI18n();
  const isLocalHost = useOrbitSelector((s) => {
    const host = hostId ? s.hostDetails[hostId]?.host : null;
    return host ? isLocalHostCard(host) : false;
  });
  const [thumbPreviewFallback, setThumbPreviewFallback] = useState(false);
  const recent = useMemo(
    () =>
      !badge.path
        ? lookupRecentSentTurnImage(hostId, agentId || null, cleanText, imageIndex, badge.label)
        : null,
    [badge.path, badge.label, cleanText, imageIndex, hostId, agentId],
  );
  const effectivePath = badge.path?.trim() || recent?.path?.trim() || null;

  const resolveInitialState = (): {
    status: "loading" | "ready" | "fallback";
    url: string | null;
    resolvedPath: string | null;
  } => {
    if (effectivePath && hostId) {
      const cached = getCachedPromptImage(hostId, effectivePath);
      if (cached?.status === "ready") {
        return { status: "ready", url: cached.url, resolvedPath: cached.resolvedPath };
      }
      if (cached?.status === "error") {
        return recent?.previewUrl
          ? { status: "ready", url: recent.previewUrl, resolvedPath: effectivePath }
          : { status: "fallback", url: null, resolvedPath: effectivePath };
      }
      return recent?.previewUrl
        ? { status: "ready", url: recent.previewUrl, resolvedPath: effectivePath }
        : { status: "loading", url: null, resolvedPath: effectivePath };
    }
    if (recent?.previewUrl) {
      return { status: "ready", url: recent.previewUrl, resolvedPath: effectivePath };
    }
    return { status: "fallback", url: null, resolvedPath: null };
  };

  const [thumbState, setThumbState] = useState(resolveInitialState);

  useEffect(() => {
    const initial = resolveInitialState();
    setThumbState(initial);
    if (initial.status !== "loading" || !effectivePath || !hostId) {
      return;
    }
    let cancelled = false;
    void loadPromptImage(hostId, cwd || "~", effectivePath).then((entry: PromptImageEntry) => {
      if (cancelled) return;
      if (entry.status === "ready") {
        setThumbState({ status: "ready", url: entry.url, resolvedPath: entry.resolvedPath });
      } else {
        setThumbState({ status: "fallback", url: null, resolvedPath: effectivePath });
      }
    });
    return () => {
      cancelled = true;
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [hostId, agentId, cwd, badge.path, badge.label, effectivePath]);

  if (thumbState.status === "loading") {
    return (
      <div
        title={badge.label}
        className="border-border-subtle bg-surface-recessed size-[56px] shrink-0 animate-pulse rounded-[12px] border"
      />
    );
  }

  if (thumbState.status === "ready" && thumbState.url) {
    const imgUrl = thumbState.url;
    const imgPath = thumbState.resolvedPath ?? effectivePath;
    const useRemoteThumb = Boolean(!isLocalHost && isLoopbackMediaUrl(imgUrl));
    const chipThumbUrl =
      useRemoteThumb && !thumbPreviewFallback
        ? (buildMediaVariantUrl(imgUrl, { kind: "image-preview", maxEdge: 320, quality: 78 }) ??
          imgUrl)
        : imgUrl;
    const lightboxPreviewUrl = useRemoteThumb
      ? buildMediaVariantUrl(imgUrl, { kind: "image-preview", maxEdge: 1280, quality: 82 })
      : null;
    return (
      <button
        type="button"
        title={t("stage.preview", { name: badge.label })}
        onClick={() => {
          const gallery: ImageLightboxItem[] = [];
          let galleryIndex = 0;
          for (let i = 0; i < allImageBadges.length; i += 1) {
            const b = allImageBadges[i];
            if (i === imageIndex) {
              galleryIndex = gallery.length;
              gallery.push({
                url: imgUrl,
                previewUrl: lightboxPreviewUrl,
                label: badge.label,
                path: imgPath,
                hostId,
                cwd,
              });
              continue;
            }
            const siblingRecent = !b.path
              ? lookupRecentSentTurnImage(hostId, agentId || null, cleanText, i, b.label)
              : null;
            const siblingPath = b.path?.trim() || siblingRecent?.path?.trim() || null;
            const cachedSibling =
              siblingPath && hostId ? getCachedPromptImage(hostId, siblingPath) : null;
            const siblingUrl =
              cachedSibling?.status === "ready"
                ? cachedSibling.url
                : siblingRecent?.previewUrl ?? null;
            if (siblingUrl) {
              gallery.push({
                url: siblingUrl,
                previewUrl:
                  !isLocalHost && isLoopbackMediaUrl(siblingUrl)
                    ? buildMediaVariantUrl(siblingUrl, {
                        kind: "image-preview",
                        maxEdge: 1280,
                        quality: 82,
                      })
                    : null,
                label: b.label,
                path: cachedSibling?.status === "ready" ? cachedSibling.resolvedPath : siblingPath,
                hostId,
                cwd,
              });
            }
          }
          onPreviewImage({
            url: imgUrl,
            previewUrl: lightboxPreviewUrl,
            label: badge.label,
            path: imgPath,
            hostId,
            cwd,
            gallery: gallery.length > 1 ? gallery : undefined,
            galleryIndex,
          });
        }}
        className="group/img border-border-subtle bg-surface-recessed relative size-[56px] shrink-0 cursor-pointer overflow-hidden rounded-[12px] border shadow-sm transition-[border-color,box-shadow] duration-150 hover:border-border-strong"
      >
        <img
          src={chipThumbUrl}
          alt={badge.label}
          decoding="async"
          draggable={false}
          onError={() => {
            if (useRemoteThumb && !thumbPreviewFallback) {
              setThumbPreviewFallback(true);
            } else {
              setThumbState({ status: "fallback", url: null, resolvedPath: imgPath });
            }
          }}
          className="size-full object-cover transition-transform duration-200 ease-[var(--ease-out-expo)] group-hover/img:scale-[1.03]"
        />
      </button>
    );
  }

  return (
    <span
      title={badge.label}
      className="text-ink-secondary inline-flex items-center gap-1.5 rounded-xl border border-border-subtle bg-surface-recessed px-2.5 py-1 text-[13px] leading-[18px]"
    >
      <FileImage className="text-muted-foreground size-3.5 shrink-0 stroke-[1.75]" />
      <span className="max-w-[180px] truncate font-medium">{badge.label}</span>
    </span>
  );
});

const PromptVideoPreview = memo(function PromptVideoPreview({
  badge,
  hostId,
  cwd,
}: {
  badge: PromptBadge;
  hostId: string;
  cwd: string;
}) {
  const { t } = useI18n();
  const isLocalHost = useOrbitSelector((s) => {
    const host = hostId ? s.hostDetails[hostId]?.host : null;
    return host ? isLocalHostCard(host) : false;
  });
  const fileTarget = badge.path?.trim() || badge.label;
  const [resolvedUrl, setResolvedUrl] = useState<string | null>(null);
  const [failed, setFailed] = useState(false);
  const [playingInline, setPlayingInline] = useState(false);
  const [posterFailed, setPosterFailed] = useState(false);
  const [streamFallback, setStreamFallback] = useState(false);

  useEffect(() => {
    setPlayingInline(false);
    setPosterFailed(false);
    setStreamFallback(false);
    if (!hostId || !fileTarget) {
      setResolvedUrl(null);
      return;
    }
    let cancelled = false;
    setFailed(false);
    void orbitIpc
      .resolveMediaUrl(hostId, cwd, fileTarget)
      .then((res) => {
        if (!cancelled) {
          setResolvedUrl(res?.url ?? null);
          if (!res?.url) setFailed(true);
        }
      })
      .catch(() => {
        if (!cancelled) setFailed(true);
      });
    return () => {
      cancelled = true;
    };
  }, [hostId, cwd, fileTarget]);

  const openViewer = useCallback(
    (e: React.MouseEvent) => {
      e.stopPropagation();
      orbitActions.openMediaPreview({
        kind: "video",
        filename: badge.label,
        path: fileTarget,
        hostId,
        cwd,
        localUrl: resolvedUrl,
      });
    },
    [badge.label, fileTarget, hostId, cwd, resolvedUrl],
  );

  const handleDownload = useCallback(
    (e: React.MouseEvent) => {
      e.stopPropagation();
      void downloadMediaFile({
        hostId,
        cwd,
        path: fileTarget,
        url: resolvedUrl,
        filename: badge.label,
      });
    },
    [hostId, cwd, fileTarget, resolvedUrl, badge.label],
  );

  if (resolvedUrl && !failed) {
    const canUseRemotePreview = Boolean(!isLocalHost && isLoopbackMediaUrl(resolvedUrl));
    const posterUrl =
      canUseRemotePreview && !posterFailed
        ? buildMediaVariantUrl(resolvedUrl, { kind: "video-poster", maxEdge: 640 })
        : null;
    const streamUrl =
      canUseRemotePreview && !streamFallback
        ? (buildMediaVariantUrl(resolvedUrl, { kind: "video-stream-preview" }) ?? resolvedUrl)
        : resolvedUrl;
    const showPosterCard = canUseRemotePreview && !playingInline;
    return (
      <div className="group/pvid bg-surface-recessed relative w-fit max-w-[360px] overflow-hidden rounded-xl ring-1 ring-black/10 ring-inset dark:ring-white/10">
        {showPosterCard ? (
          <button
            type="button"
            onClick={() => setPlayingInline(true)}
            aria-label={`${t("media.playVideo")}: ${badge.label}`}
            className="group/play relative flex min-h-[124px] min-w-[200px] max-w-full cursor-pointer items-center justify-center bg-neutral-950/92"
          >
            {posterUrl ? (
              <img
                src={posterUrl}
                alt={badge.label}
                loading="lazy"
                decoding="async"
                onError={() => setPosterFailed(true)}
                className="block max-h-[220px] max-w-full object-contain"
              />
            ) : (
              <div className="flex h-[136px] w-[240px] max-w-full flex-col items-center justify-end px-3 pb-2.5">
                <span className="max-w-full truncate font-mono text-[11px] text-white/70">
                  {badge.label}
                </span>
              </div>
            )}
            <span
              aria-hidden="true"
              className="pointer-events-none absolute inset-0 flex items-center justify-center bg-black/15 transition-colors duration-150 group-hover/play:bg-black/25"
            >
              <span className="flex size-10 items-center justify-center rounded-full bg-black/60 text-white shadow-md ring-1 ring-white/20 backdrop-blur-md transition-transform duration-150 ease-[var(--ease-out-expo)] group-hover/play:scale-105 motion-reduce:transition-none">
                <Play className="ml-0.5 size-4 fill-current" />
              </span>
            </span>
          </button>
        ) : (
          <video
            src={streamUrl}
            autoPlay={playingInline}
            controls
            playsInline
            preload={playingInline ? "auto" : "metadata"}
            onError={() => {
              if (canUseRemotePreview && !streamFallback) {
                setStreamFallback(true);
              } else {
                setFailed(true);
              }
            }}
            className="block max-h-[220px] max-w-full bg-black object-contain"
          />
        )}
        <div className="absolute top-1.5 right-1.5 flex items-center gap-1 opacity-90 transition-opacity group-hover/pvid:opacity-100">
          <button
            type="button"
            onClick={handleDownload}
            title={t("media.download")}
            aria-label={t("media.download")}
            className="orbit-press flex size-6 cursor-pointer items-center justify-center rounded-full bg-black/55 text-white/90 backdrop-blur-xs transition-colors hover:bg-black/75"
          >
            <Download className="size-3" />
          </button>
          <button
            type="button"
            onClick={openViewer}
            title={t("media.openFullscreen")}
            aria-label={t("media.openFullscreen")}
            className="orbit-press flex size-6 cursor-pointer items-center justify-center rounded-full bg-black/55 text-white/90 backdrop-blur-xs transition-colors hover:bg-black/75"
          >
            <Maximize2 className="size-3" />
          </button>
        </div>
      </div>
    );
  }

  return (
    <button
      type="button"
      title={t("stage.preview", { name: badge.label })}
      onClick={openViewer}
      className="text-ink-secondary hover:text-foreground inline-flex cursor-pointer items-center gap-1.5 rounded-xl border border-border-subtle bg-surface-recessed px-2.5 py-1 text-[13px] leading-[18px] transition-colors hover:border-border-strong hover:bg-accent"
    >
      <Film className="text-muted-foreground size-3.5 shrink-0 stroke-[1.75]" />
      <span className="max-w-[180px] truncate font-mono font-medium">{badge.label}</span>
    </button>
  );
});

export const PromptImageLightbox = memo(function PromptImageLightbox({
  target,
  onClose,
}: {
  target: PromptImagePreviewTarget | null;
  onClose: () => void;
}) {
  const items = useMemo<readonly ImageLightboxItem[]>(() => {
    if (!target) return [];
    if (target.gallery && target.gallery.length > 0) {
      return target.gallery;
    }
    return [
      {
        url: target.url,
        previewUrl: target.previewUrl ?? null,
        label: target.label,
        path: target.path,
        hostId: target.hostId,
        cwd: target.cwd,
      },
    ];
  }, [target]);

  const handleOpenInSidePanel = useCallback(
    (item: ImageLightboxItem) => {
      const p = item.path;
      const h = item.hostId;
      const c = item.cwd;
      onClose();
      if (p && h) {
        orbitActions.openFileInSidePanel(p, { hostId: h, cwd: c });
      }
    },
    [onClose],
  );

  if (target === null) return null;

  return (
    <Suspense fallback={null}>
      <LazyImageLightbox
        open={true}
        items={items}
        initialIndex={target.galleryIndex ?? 0}
        onClose={onClose}
        onOpenInSidePanel={handleOpenInSidePanel}
      />
    </Suspense>
  );
});

/**
 * Zero-rest-overhead hover pill tooltip:
 * Avoids mounting hundreds of persistent tooltip context/portal providers per conversation turn.
 * Reads trigger geometry only after hover/focus delay elapses and mounts a single lightweight portal.
 */
export const HoverPillTooltip = memo(function HoverPillTooltip({
  label,
  delay = 220,
  tabularNums = false,
  renderTrigger,
}: {
  label: string;
  delay?: number;
  tabularNums?: boolean;
  renderTrigger: (handlers: {
    onMouseEnter: (e: React.MouseEvent<HTMLElement>) => void;
    onMouseLeave: () => void;
    onFocus: (e: React.FocusEvent<HTMLElement>) => void;
    onBlur: () => void;
  }) => ReactElement;
}) {
  const [anchorPos, setAnchorPos] = useState<{ x: number; y: number } | null>(null);
  const [entering, setEntering] = useState(false);
  const [shiftX, setShiftX] = useState(0);
  const timerRef = useRef<number | null>(null);
  const tooltipRef = useRef<HTMLDivElement | null>(null);

  const clearTimer = useCallback(() => {
    if (timerRef.current !== null) {
      window.clearTimeout(timerRef.current);
      timerRef.current = null;
    }
  }, []);

  useEffect(() => clearTimer, [clearTimer]);

  useLayoutEffect(() => {
    if (!anchorPos || !tooltipRef.current) {
      setShiftX(0);
      return;
    }
    const half = tooltipRef.current.getBoundingClientRect().width / 2;
    const pad = 8;
    const vw = window.innerWidth;
    let nextShift = 0;
    if (anchorPos.x + half > vw - pad) {
      nextShift = vw - pad - (anchorPos.x + half);
    } else if (anchorPos.x - half < pad) {
      nextShift = pad - (anchorPos.x - half);
    }
    setShiftX(nextShift);
  }, [anchorPos, label]);

  useEffect(() => {
    if (!anchorPos || !entering) return;
    let raf2 = 0;
    const raf1 = window.requestAnimationFrame(() => {
      raf2 = window.requestAnimationFrame(() => {
        setEntering(false);
      });
    });
    return () => {
      window.cancelAnimationFrame(raf1);
      if (raf2) window.cancelAnimationFrame(raf2);
    };
  }, [anchorPos, entering]);

  const scheduleShow = useCallback(
    (el: HTMLElement | null) => {
      clearTimer();
      if (!el || !label) return;
      timerRef.current = window.setTimeout(() => {
        timerRef.current = null;
        if (!el.isConnected) return;
        const rect = el.getBoundingClientRect();
        setShiftX(0);
        setEntering(!prefersReducedMotion());
        setAnchorPos({ x: rect.left + rect.width / 2, y: rect.top - 6 });
      }, delay);
    },
    [clearTimer, delay, label],
  );

  const hide = useCallback(() => {
    clearTimer();
    setAnchorPos(null);
    setEntering(false);
    setShiftX(0);
  }, [clearTimer]);

  useEffect(() => {
    if (!anchorPos) return;
    const options = { capture: true, passive: true };
    window.addEventListener("scroll", hide, options);
    window.addEventListener("wheel", hide, options);
    window.addEventListener("resize", hide, options);
    return () => {
      window.removeEventListener("scroll", hide, options);
      window.removeEventListener("wheel", hide, options);
      window.removeEventListener("resize", hide, options);
    };
  }, [anchorPos, hide]);

  return (
    <>
      {renderTrigger({
        onMouseEnter: (e) => scheduleShow(e.currentTarget),
        onMouseLeave: hide,
        onFocus: (e) => scheduleShow(e.currentTarget),
        onBlur: hide,
      })}
      {anchorPos &&
        label &&
        createPortal(
          <div
            ref={tooltipRef}
            role="tooltip"
            style={{
              left: `${anchorPos.x + shiftX}px`,
              top: `${anchorPos.y}px`,
            }}
            className="pointer-events-none fixed z-50 -translate-x-1/2 -translate-y-full whitespace-nowrap"
          >
            <div
              data-side="top"
              data-starting-style={entering ? "" : undefined}
              style={{ transformOrigin: "bottom center" }}
              className={cn(
                "orbit-tooltip-content bg-surface-overlay text-ink-primary rounded-full border border-border-subtle px-2.5 py-0.5 text-[11px] leading-normal font-normal whitespace-nowrap shadow-md select-none",
                tabularNums && "tabular-nums px-3 py-1",
              )}
            >
              {label}
            </div>
          </div>,
          document.body,
        )}
    </>
  );
});

/** Shared pill-styled Copy icon button (`13px` icon in `22×22px` hit target, balanced with `15px` prose). */
export const CopyActionButton = memo(function CopyActionButton({
  copied,
  label,
  onClick,
  className,
}: {
  copied: boolean;
  label: string;
  onClick: () => void;
  className?: string;
}) {
  const { t } = useI18n();
  const actionLabel = copied ? t("common.copied") : label;
  return (
    <HoverPillTooltip
      label={actionLabel}
      delay={240}
      renderTrigger={(handlers) => (
        <button
          type="button"
          aria-label={actionLabel}
          onClick={onClick}
          {...handlers}
          className={cn(STAGE_ICON_BTN_CLASS, className)}
        >
          <Copy
            className={cn(
              "size-[13px] stroke-[1.8] transition-[transform,opacity] duration-150 ease-[var(--ease-out-expo)]",
              copied ? "scale-50 -rotate-12 opacity-0" : "scale-100 rotate-0 opacity-100",
            )}
          />
          <Check
            className={cn(
              "absolute size-[13px] stroke-[2] text-signal-success transition-[transform,opacity] duration-150 ease-[var(--ease-out-expo)]",
              copied ? "scale-100 rotate-0 opacity-100" : "scale-50 rotate-12 opacity-0",
            )}
          />
        </button>
      )}
    />
  );
});

export function StageCopyButton({ text, className }: { text: string; className?: string }) {
  const { t } = useI18n();
  const { copied, copy } = useClipboardCopy(text);
  return (
    <CopyActionButton label={t("common.copy")} copied={copied} onClick={copy} className={className} />
  );
}

/** Semantic Undo / Rewind icon button matching `CopyActionButton` (`13px` icon in `22×22px` hit target). */
export const UndoActionButton = memo(function UndoActionButton({
  label,
  onClick,
  className,
}: {
  label: string;
  onClick: () => void;
  className?: string;
}) {
  return (
    <HoverPillTooltip
      label={label}
      delay={240}
      renderTrigger={(handlers) => (
        <button
          type="button"
          aria-label={label}
          onClick={onClick}
          {...handlers}
          className={cn(STAGE_ICON_BTN_CLASS, className)}
        >
          <Undo2 className="size-[13px] stroke-[1.8]" />
        </button>
      )}
    />
  );
});

/**
 * Restrained Fork icon button matching `CopyActionButton` / `UndoActionButton` (`13px` icon in `22×22px` hit target).
 * Directly forks in place for non-git directories; opens a tiny 2-option popover when worktree branching is available.
 */
export const ForkActionButton = memo(function ForkActionButton({
  canUseWorktree,
  onFork,
  align = "start",
  className,
}: {
  canUseWorktree: boolean;
  onFork: (worktree: boolean) => void;
  align?: "start" | "end";
  className?: string;
}) {
  const { t } = useI18n();
  const [menuOpen, setMenuOpen] = useState(false);

  if (!canUseWorktree) {
    return (
      <HoverPillTooltip
        label={t("stage.forkFromHere")}
        delay={240}
        renderTrigger={(handlers) => (
          <button
            type="button"
            aria-label={t("stage.forkFromHere")}
            onClick={() => onFork(false)}
            {...handlers}
            className={cn(STAGE_ICON_BTN_CLASS, className)}
          >
            <GitFork className="size-[13px] stroke-[1.8]" />
          </button>
        )}
      />
    );
  }

  return (
    <DropdownMenu open={menuOpen} onOpenChange={setMenuOpen}>
      <HoverPillTooltip
        label={menuOpen ? "" : t("stage.forkMenu")}
        delay={240}
        renderTrigger={(handlers) => (
          <DropdownMenuTrigger asChild>
            <button
              type="button"
              aria-label={t("stage.forkFromHere")}
              data-fork-menu-open={menuOpen ? "true" : undefined}
              {...handlers}
              className={cn(
                STAGE_ICON_BTN_CLASS,
                menuOpen && "bg-accent/65 text-foreground",
                className,
              )}
            >
              <GitFork className="size-[13px] stroke-[1.8]" />
            </button>
          </DropdownMenuTrigger>
        )}
      />
      <DropdownMenuContent align={align} sideOffset={6} className="min-w-[168px]">
        <DropdownMenuGroup>
          <DropdownMenuItem onSelect={() => onFork(false)}>
            <span className="flex items-center gap-2 whitespace-nowrap">
              <GitFork className="text-ink-muted size-[13px] stroke-[1.8]" />
              <span>{t("sidebar.forkHere")}</span>
            </span>
          </DropdownMenuItem>
          <DropdownMenuItem onSelect={() => onFork(true)}>
            <span className="flex items-center gap-2 whitespace-nowrap">
              <GitBranch className="text-ink-muted size-[13px] stroke-[1.8]" />
              <span>{t("sidebar.forkInNewWorktree")}</span>
            </span>
          </DropdownMenuItem>
        </DropdownMenuGroup>
      </DropdownMenuContent>
    </DropdownMenu>
  );
});

/** Auto-refreshing relative timestamp (`just now` -> `2m ago`) with full-date floating pill tooltip on hover. */
export const RelativeTimestampPill = memo(function RelativeTimestampPill({
  timestampMs,
}: {
  timestampMs: number;
}) {
  const { locale } = useI18n();
  const nowMs = useSharedRelativeNow(timestampMs);
  const relativeText = formatRelativeTimeLabel(timestampMs, nowMs, locale);
  const fullText = formatFullTimestampTooltip(timestampMs, locale);

  return (
    <HoverPillTooltip
      label={fullText}
      delay={140}
      tabularNums
      renderTrigger={(handlers) => (
        <span
          {...handlers}
          className="text-muted-foreground hover:text-ink-secondary tabular-nums inline-flex cursor-default items-center rounded px-1 py-0.5 text-[11px] leading-none transition-colors select-none"
        >
          {relativeText}
        </span>
      )}
    />
  );
});

/**
 * Orbit Native User Prompt Bubble:
 * - Crisp cool-neutral Orbit surface aligned flush right.
 * - Renders image attachments as right-aligned rounded thumbnails cleanly above the text bubble.
 * - Renders semantic context & slash workflow tokens (`/plan`, `/review`, `@file`, `Diff`)
 *   without exposing hidden wire scaffolding.
 * - Long messages preview smoothly with a bottom fade gradient; click anywhere on the bubble to
 *   expand, and click outside while expanded to collapse back.
 * - Quiet bottom-right hover toolbar (`timestamp` + `Copy` + `Undo to this point`) with zero layout shift.
 */
const NOOP_HOLD_VIEWPORT: ViewportAnchorHoldFn = (_anchor, apply) => apply();
const NOOP_PREVIEW_IMAGE = (_img: PromptImagePreviewTarget) => {};

export const UserPromptBubble = memo(function UserPromptBubble({
  item,
  hostId,
  agentId,
  cwd,
  holdViewport = NOOP_HOLD_VIEWPORT,
  animateEntrance = false,
  source,
  fallbackSourceLabel,
  deliveryStatus,
  wrapperSlot,
  onSelectSource,
  onRequestRewind,
  onPreviewImage = NOOP_PREVIEW_IMAGE,
}: {
  item: Extract<TimelineItemView, { item_type: "user_prompt" | "agent_message" }>;
  hostId: string;
  agentId: string;
  cwd?: string;
  holdViewport?: ViewportAnchorHoldFn;
  animateEntrance?: boolean;
  source?: PromptSourceMeta | null;
  fallbackSourceLabel?: string;
  deliveryStatus?: string | null;
  wrapperSlot?: string;
  onSelectSource?: (targetHostId: string, targetAgentId: string) => void;
  onRequestRewind?: (seq: number, promptText: string, badges: readonly PromptBadge[]) => void;
  onPreviewImage?: (img: PromptImagePreviewTarget) => void;
}) {
  const [expanded, setExpanded] = useState(false);
  const [overflowing, setOverflowing] = useState(false);
  const { t, locale } = useI18n();
  const sourceRef = useRef<HTMLDivElement | null>(null);
  const imagesRef = useRef<HTMLDivElement | null>(null);
  const actionsRef = useRef<HTMLDivElement | null>(null);
  const bubbleRef = useRef<HTMLDivElement | null>(null);
  const bodyRef = useRef<HTMLDivElement | null>(null);

  const presentation = useMemo(() => {
    if (item.item_type === "user_prompt") {
      const p = extractUserPromptPresentation(item, locale);
      return {
        cleanText: p.cleanText,
        badges: p.badges,
        sanitizedLegacy: p.sanitizedLegacy,
        isSystemNoise: Boolean(p.isSystemNoise),
        effectiveSource: source ?? p.inferredSource ?? null,
      };
    }
    if (item.visibility !== undefined && item.clean_text != null) {
      const displaySourceAgentId = item.display_source_agent_id ?? item.source_agent_id ?? null;
      const displaySourceHostId = item.display_source_host_id ?? item.source_host_id ?? null;
      const displaySourceTitle = item.display_source_title ?? item.source_title ?? null;
      const mergedSource: PromptSourceMeta | null =
        source ??
        (displaySourceAgentId || displaySourceTitle || displaySourceHostId
          ? {
              agentId: displaySourceAgentId,
              hostId: displaySourceHostId,
              title: displaySourceTitle,
            }
          : null);
      return {
        cleanText: item.clean_text,
        badges: [] as PromptBadge[],
        sanitizedLegacy: false,
        isSystemNoise: item.visibility === "hidden" || item.clean_text.length === 0,
        effectiveSource: mergedSource,
      };
    }
    const parsed = extractDirectAgentMessagePresentation(item.text, item);
    const mergedSource: PromptSourceMeta | null =
      source ??
      (parsed.sourceAgentId || parsed.sourceTitle || parsed.sourceHostId
        ? {
            agentId: parsed.sourceAgentId,
            hostId: parsed.sourceHostId,
            title: parsed.sourceTitle,
          }
        : null);
    return {
      cleanText: parsed.cleanText,
      badges: [] as PromptBadge[],
      sanitizedLegacy: false,
      isSystemNoise: parsed.isSystemNoise,
      effectiveSource: mergedSource,
    };
  }, [item, locale, source]);

  const { cleanText, badges, sanitizedLegacy, isSystemNoise, effectiveSource } = presentation;

  const sourceAgentId = effectiveSource?.agentId ?? null;
  const preferredSourceHostId = effectiveSource?.hostId ?? hostId;
  const resolvedSourceAgent = useOrbitSelector((s) => {
    if (!sourceAgentId) return null;
    const hostDetails = s.hostDetails ?? {};
    const preferred = hostDetails[preferredSourceHostId]?.agents?.find(
      (a) => a.agent_id === sourceAgentId,
    );
    if (preferred) return preferred;
    for (const detail of Object.values(hostDetails)) {
      const found = detail?.agents?.find((a) => a.agent_id === sourceAgentId);
      if (found) return found;
    }
    return null;
  });
  const resolvedSourceHostId = useOrbitSelector((s) => {
    if (!sourceAgentId) return null;
    const hostDetails = s.hostDetails ?? {};
    if (hostDetails[preferredSourceHostId]?.agents?.some((a) => a.agent_id === sourceAgentId)) {
      return preferredSourceHostId;
    }
    for (const [hid, detail] of Object.entries(hostDetails)) {
      if (detail?.agents?.some((a) => a.agent_id === sourceAgentId)) return hid;
    }
    return preferredSourceHostId;
  });
  const isSourceLocallyArchived = useOrbitSelector((s) =>
    sourceAgentId && resolvedSourceHostId
      ? Boolean(s.archivedThreads?.[`${resolvedSourceHostId}::${sourceAgentId}`])
      : false,
  );

  const isPersonalSource = Boolean(
    effectiveSource &&
      (effectiveSource.isPersonalAgent ||
        (resolvedSourceAgent && personalAgentMatchRank(resolvedSourceAgent) !== null) ||
        effectiveSource.handle?.trim().toLowerCase() === "router" ||
        (effectiveSource.title &&
          /^(?:personal\s+(?:router|agent)|@?router|个人代理|パーソナルエージェント)$/i.test(
            effectiveSource.title.trim(),
          ))),
  );
  const sourceDisplayName = useMemo(() => {
    if (!effectiveSource) return "";
    if (isPersonalSource) return t("sidebar.personalRouter");
    const liveHandle = resolvedSourceAgent?.handle?.trim();
    if (liveHandle) return `@${liveHandle.replace(/^@+/, "")}`;
    const metaHandle = effectiveSource.handle?.trim();
    if (metaHandle) return `@${metaHandle.replace(/^@+/, "")}`;
    const metaTitle = effectiveSource.title?.trim();
    if (metaTitle) return metaTitle;
    const liveTitle = resolvedSourceAgent?.title?.trim();
    if (liveTitle) return liveTitle;
    if (sourceAgentId) {
      return sourceAgentId.length > 14 ? `${sourceAgentId.slice(0, 12)}…` : sourceAgentId;
    }
    return "";
  }, [effectiveSource, isPersonalSource, resolvedSourceAgent, sourceAgentId, t]);

  const sourceLabel = sourceDisplayName
    ? t("stage.fromSource", { source: sourceDisplayName })
    : (fallbackSourceLabel ?? "");
  const rawDeliveryStatus =
    deliveryStatus !== undefined
      ? deliveryStatus
      : item.item_type === "agent_message"
        ? item.delivery_status
        : null;
  const visibleDelivery =
    rawDeliveryStatus && rawDeliveryStatus in DELIVERY_LABEL_KEYS ? rawDeliveryStatus : null;
  const isDeliveryFailure = visibleDelivery === "dropped" || visibleDelivery === "failed";
  const deliveryLabel = visibleDelivery ? t(DELIVERY_LABEL_KEYS[visibleDelivery]) : null;
  const canJumpToSource = Boolean(
    sourceAgentId &&
      resolvedSourceHostId &&
      sourceAgentId !== agentId &&
      !resolvedSourceAgent?.archived_at_rfc3339 &&
      !isSourceLocallyArchived,
  );
  const handleJumpToSource = useCallback(() => {
    if (!sourceAgentId || !resolvedSourceHostId) return;
    if (onSelectSource) {
      onSelectSource(resolvedSourceHostId, sourceAgentId);
    } else {
      orbitActions.selectAgent(resolvedSourceHostId, sourceAgentId);
    }
  }, [onSelectSource, resolvedSourceHostId, sourceAgentId]);

  const canRenderPrecomputedBlocks = useMemo(() => {
    if (sanitizedLegacy || !item.blocks || item.blocks.length === 0) return false;
    if (item.item_type === "agent_message" && cleanText !== item.text.trim()) return false;
    const firstBlock = item.blocks[0];
    if (firstBlock?.kind === "paragraph") {
      const firstSpanText = firstBlock.spans[0]?.text?.trimStart() ?? "";
      if (/^<(?:orbit-|WORKSPACE_RULES|WORKFLOW_INSTRUCTION|ATTACHED_CONTEXT)/i.test(firstSpanText)) {
        return false;
      }
    }
    return true;
  }, [sanitizedLegacy, item.blocks, item.item_type, item.text, cleanText]);

  const conversationFontSize = useOrbitSelector((s) => s.conversationFontSize);
  const previewMaxPx = useMemo(
    () => Math.round(USER_PROMPT_PREVIEW_MAX_PX * (conversationFontSize / 15)),
    [conversationFontSize],
  );

  useLayoutEffect(() => {
    const el = bodyRef.current;
    if (!el) return;
    if (!mayUserPromptOverflow(cleanText, badges.length)) {
      setOverflowing((prev) => (prev ? false : prev));
      return;
    }
    const measure = () => {
      const nextOverflow = el.scrollHeight > previewMaxPx + 10;
      setOverflowing((prev) => (prev === nextOverflow ? prev : nextOverflow));
    };
    measure();
    return observeSharedBubbleResize(el, measure);
  }, [cleanText, badges.length, previewMaxPx]);

  useEffect(() => {
    if (!expanded) return;
    const handleClickOutside = (event: MouseEvent) => {
      if (!(event.target instanceof Element)) return;
      if (
        bubbleRef.current?.contains(event.target) ||
        sourceRef.current?.contains(event.target) ||
        imagesRef.current?.contains(event.target) ||
        actionsRef.current?.contains(event.target)
      ) {
        return;
      }
      if (event.target.closest('[data-slot="dialog-content"], .orbit-dialog-overlay')) {
        return;
      }
      const sel = window.getSelection();
      if (
        sel &&
        !sel.isCollapsed &&
        sel.toString().trim().length > 0 &&
        bubbleRef.current &&
        sel.anchorNode &&
        bubbleRef.current.contains(sel.anchorNode)
      ) {
        return;
      }
      holdViewport(bubbleRef.current, () => setExpanded(false), "top", { intent: "collapse" });
    };
    document.addEventListener("click", handleClickOutside);
    return () => {
      document.removeEventListener("click", handleClickOutside);
    };
  }, [expanded, holdViewport]);

  const copyPayload = cleanText || badges.map((b) => b.label).join(" ");

  const handleRewindClick = useCallback(() => {
    onRequestRewind?.(item.seq, cleanText, badges);
  }, [onRequestRewind, item.seq, cleanText, badges]);

  const handleBubbleClick = (event: React.MouseEvent<HTMLDivElement>) => {
    if (!overflowing || expanded) return;
    const target = event.target as HTMLElement | null;
    if (target?.closest("a, button")) return;
    const sel = window.getSelection();
    if (sel && !sel.isCollapsed && sel.toString().trim().length > 0) return;
    holdViewport(bubbleRef.current, () => setExpanded(true), "top", { intent: "expand" });
  };

  const imageBadges = useMemo(
    () => badges.filter((b) => b.kind === "image"),
    [badges],
  );
  const slashBadge = useMemo(
    () => badges.find((b) => b.kind === "slash") ?? null,
    [badges],
  );
  const videoBadges = useMemo(
    () =>
      badges.filter(
        (b) =>
          b.kind === "video" ||
          (b.kind === "file" && detectRichMediaKind(b.path || b.label) === "video"),
      ),
    [badges],
  );
  const attachmentBadges = useMemo(
    () =>
      badges.filter(
        (b) =>
          b.kind !== "slash" &&
          b.kind !== "image" &&
          b.kind !== "video" &&
          !(b.kind === "file" && detectRichMediaKind(b.path || b.label) === "video"),
      ),
    [badges],
  );
  const slashDirectiveLabel = slashBadge ? normalizeDirectiveLabel(slashBadge.label) : "";
  const hasBubbleContent =
    attachmentBadges.length > 0 || slashDirectiveLabel.length > 0 || cleanText.length > 0;
  const promptTimestampMs =
    typeof item.timestamp_ms === "number" &&
    Number.isFinite(item.timestamp_ms) &&
    item.timestamp_ms > 0
      ? item.timestamp_ms
      : null;

  if (
    (isSystemNoise && imageBadges.length === 0 && videoBadges.length === 0 && !hasBubbleContent) ||
    (!hasBubbleContent && imageBadges.length === 0 && videoBadges.length === 0)
  ) {
    return null;
  }

  const SourceIcon = isDeliveryFailure
    ? AlertTriangle
    : isPersonalSource
      ? Bot
      : MessageSquareText;

  return (
    <div
      data-slot={wrapperSlot}
      className={cn(
        "group/user flex flex-col items-end",
        animateEntrance && "orbit-bubble-enter",
      )}
    >
      {(sourceLabel || deliveryLabel) && (
        <div
          ref={sourceRef}
          className="mb-1 flex max-w-[80%] items-center justify-end gap-1.5 pr-2 select-none"
        >
          {sourceLabel &&
            (canJumpToSource ? (
              <button
                type="button"
                data-slot="prompt-source"
                title={t("stage.openSourceSession", { source: sourceDisplayName })}
                onClick={handleJumpToSource}
                className="group/src text-ink-tertiary hover:text-ink-primary inline-flex min-w-0 max-w-full cursor-pointer items-center gap-1 rounded-[6px] px-1 py-0.5 text-[11px] leading-tight transition-colors"
              >
                <SourceIcon
                  className={cn(
                    "size-3 shrink-0 stroke-[1.75]",
                    isDeliveryFailure ? "text-signal-danger" : "opacity-75",
                  )}
                />
                <span className="truncate font-medium">{sourceLabel}</span>
                <ArrowUpRight className="size-2.5 shrink-0 opacity-60 transition-transform duration-150 group-hover/src:translate-x-[0.5px] group-hover/src:-translate-y-[0.5px] group-hover/src:opacity-100" />
              </button>
            ) : (
              <span
                data-slot="prompt-source"
                className="text-ink-muted inline-flex min-w-0 max-w-full items-center gap-1 px-1 py-0.5 text-[11px] leading-tight"
              >
                <SourceIcon
                  className={cn(
                    "size-3 shrink-0 stroke-[1.75]",
                    isDeliveryFailure ? "text-signal-danger" : "opacity-70",
                  )}
                />
                <span className="truncate font-medium">{sourceLabel}</span>
              </span>
            ))}
          {deliveryLabel && (
            <span
              data-slot="directive-delivery-status"
              className={cn(
                "shrink-0 text-[11px] leading-tight font-medium",
                isDeliveryFailure ? "text-signal-danger" : "text-signal-warning",
              )}
            >
              {deliveryLabel}
            </span>
          )}
        </div>
      )}
      {imageBadges.length > 0 && (
        <div
          ref={imagesRef}
          className={cn(
            "flex max-w-[80%] flex-wrap justify-end gap-1.5 select-none",
            hasBubbleContent && "mb-1.5",
          )}
        >
          {imageBadges.map((badge, idx) => (
            <PromptImageThumbnail
              key={`uimg-${badge.path ?? badge.label}-${idx}`}
              badge={badge}
              allImageBadges={imageBadges}
              cleanText={cleanText}
              imageIndex={idx}
              hostId={hostId}
              agentId={agentId}
              cwd={cwd || "~"}
              onPreviewImage={onPreviewImage}
            />
          ))}
        </div>
      )}

      {videoBadges.length > 0 && (
        <div
          className={cn(
            "flex max-w-[80%] flex-wrap justify-end gap-1.5 select-none",
            hasBubbleContent && "mb-1.5",
          )}
        >
          {videoBadges.map((badge, idx) => (
            <PromptVideoPreview
              key={`uvid-${badge.path ?? badge.label}-${idx}`}
              badge={badge}
              hostId={hostId}
              cwd={cwd || "~"}
            />
          ))}
        </div>
      )}

      {hasBubbleContent && (
        <div
          ref={bubbleRef}
          data-orbit-disclosure-root=""
          onClick={handleBubbleClick}
          className={cn(
            "prompt-bubble-surface text-foreground relative min-w-0 max-w-[80%] overflow-hidden rounded-[20px] px-4 py-2.5",
            overflowing && !expanded && "cursor-pointer",
          )}
        >
          <div
            ref={bodyRef}
            style={
              !expanded && overflowing
                ? { maxHeight: `${previewMaxPx}px`, overflow: "hidden" }
                : undefined
            }
            className="relative space-y-1.5"
          >
            {attachmentBadges.length > 0 && (
              <div className="flex flex-wrap items-center gap-1.5 select-none">
                {attachmentBadges.map((badge, idx) => {
                  const BadgeIcon = resolvePromptBadgeIcon(badge);
                  const mediaKind =
                    badge.kind === "pdf" || badge.kind === "audio" || badge.kind === "video"
                      ? badge.kind
                      : badge.kind === "file"
                        ? detectRichMediaKind(badge.path || badge.label)
                        : null;
                  const isMono =
                    badge.kind === "file" ||
                    badge.kind === "quote" ||
                    badge.kind === "skill" ||
                    badge.kind === "command" ||
                    badge.kind === "folder" ||
                    badge.kind === "pr" ||
                    badge.kind === "web" ||
                    mediaKind !== null;
                  const fileTarget = badge.path?.trim() || badge.label;
                  const hasTarget = fileTarget.trim().length > 0;
                  const isClickableMediaBadge = mediaKind !== null && hasTarget;
                  const isClickableFileBadge = (badge.kind === "file" || badge.kind === "quote") && hasTarget;
                  const baseCls =
                    "text-ink-secondary inline-flex items-center gap-1.5 rounded-lg border border-border-subtle bg-surface-recessed px-2 py-0.5 text-[13px] leading-[18px]";
                  const clickableCls = cn(
                    baseCls,
                    "hover:text-foreground cursor-pointer transition-colors hover:border-border-strong hover:bg-accent",
                  );
                  const badgeBody = (underline: boolean) => (
                    <>
                      <BadgeIcon className="text-muted-foreground size-3.5 shrink-0 stroke-[1.75]" />
                      <span className={cn("leading-normal font-medium", (isMono || underline) && "font-mono", underline && "hover:underline")}>
                        {badge.label}
                      </span>
                    </>
                  );
                  if (isClickableMediaBadge && mediaKind) {
                    return (
                      <button
                        key={`${badge.kind}-${badge.label}-${idx}`}
                        type="button"
                        title={t("stage.preview", { name: badge.label })}
                        onClick={(e) => {
                          e.stopPropagation();
                          orbitActions.openMediaPreview({
                            kind: mediaKind,
                            filename: badge.label,
                            path: fileTarget,
                            hostId,
                            cwd: cwd || "~",
                          });
                        }}
                        className={clickableCls}
                      >
                        {badgeBody(true)}
                      </button>
                    );
                  }
                  if (isClickableFileBadge) {
                    return (
                      <button
                        key={`${badge.kind}-${badge.label}-${idx}`}
                        type="button"
                        title={t("stage.openTargetInPanel", { target: badge.label })}
                        {...makePrefetchTriggerProps((intent) => prefetchOrbitLink(fileTarget, { hostId, cwd, intent }))}
                        onClick={(e) => {
                          e.stopPropagation();
                          cancelHoverPrefetch();
                          openOrbitLink(fileTarget, { hostId, cwd });
                        }}
                        className={clickableCls}
                      >
                        {badgeBody(true)}
                      </button>
                    );
                  }
                  return (
                    <span key={`${badge.kind}-${badge.label}-${idx}`} className={baseCls}>
                      {badgeBody(false)}
                    </span>
                  );
                })}
              </div>
            )}

            {slashDirectiveLabel ? (
              <p className="selectable-text text-foreground font-(family-name:--orbit-font-content) text-(length:--orbit-read-body) leading-(--orbit-read-leading) whitespace-pre-wrap">
                <InlineDirectiveToken
                  directive={slashDirectiveLabel}
                  size="bubble"
                  showTitle
                  className={cleanText.length > 0 ? "mr-[8px]" : undefined}
                />
                {cleanText}
              </p>
            ) : (
              cleanText.length > 0 &&
              (!canRenderPrecomputedBlocks ? (
                <p className="selectable-text text-foreground font-(family-name:--orbit-font-content) text-(length:--orbit-read-body) leading-(--orbit-read-leading) whitespace-pre-wrap">
                  {cleanText}
                </p>
              ) : (
                <MarkdownLinkProvider
                  hostId={resolvedSourceHostId ?? hostId}
                  cwd={
                    resolvedSourceAgent?.cwd ||
                    ((resolvedSourceHostId ?? hostId) === hostId ? cwd : "~")
                  }
                >
                  <MarkdownBlocksView blocks={item.blocks} bubble />
                </MarkdownLinkProvider>
              ))
            )}
          </div>

          {overflowing && (
            <div
              aria-hidden="true"
              className={cn(
                "pointer-events-none absolute inset-x-0 bottom-0 h-14 rounded-b-[19px] transition-opacity duration-150 motion-reduce:transition-none",
                expanded ? "opacity-0" : "opacity-100",
              )}
              style={{
                background:
                  "linear-gradient(to top, var(--surface-raised) 14%, color-mix(in oklab, var(--surface-raised) 82%, transparent) 52%, transparent 100%)",
              }}
            />
          )}
        </div>
      )}

      <div ref={actionsRef} className="mt-1 flex h-[20px] shrink-0 items-center justify-end gap-1 pr-2 whitespace-nowrap opacity-0 transition-opacity duration-150 group-focus-within/user:opacity-100 group-hover/user:opacity-100 [@media(hover:none)]:opacity-100 motion-reduce:transition-none">
        {promptTimestampMs !== null && (
          <RelativeTimestampPill timestampMs={promptTimestampMs} />
        )}
        <StageCopyButton text={copyPayload} />
        {onRequestRewind && item.item_type === "user_prompt" && item.seq > 0 && (
          <UndoActionButton label={t("stage.undoToHere")} onClick={handleRewindClick} />
        )}
      </div>
    </div>
  );
});

/** Turn-end summary linking the changed files to Diff Review. */
export const TurnChangesBar = memo(function TurnChangesBar({
  diffs,
  cwd,
}: {
  diffs: TurnFileDiffSummaryView[];
  cwd: string;
}) {
  const { t } = useI18n();
  if (diffs.length === 0) return null;
  const totalAdd = diffs.reduce((acc, d) => acc + d.additions, 0);
  const totalDel = diffs.reduce((acc, d) => acc + d.deletions, 0);
  const primaryPath = diffs[0]?.path ?? null;

  const singleRelPath = diffs.length === 1 && primaryPath ? stripWorkspacePrefix(primaryPath, cwd) : null;
  const singleEditedParts = singleRelPath
    ? t("stage.editedPath", { path: "\0" }).split("\0")
    : null;
  const multiLabel = t(diffs.length === 1 ? "stage.fileChanged" : "stage.filesChanged", {
    count: diffs.length,
  });

  return (
    <div>
      <button
        type="button"
        title={singleRelPath ?? undefined}
        onClick={() => orbitActions.openInspectorForFile(primaryPath, "session_turns")}
        className="border-border-subtle bg-surface-raised/85 hover:bg-accent/70 hover:border-border-default inline-flex h-[32px] max-w-full cursor-pointer items-center gap-2 rounded-lg border px-2.5 text-[13px] leading-[18px] transition-colors"
      >
        <FileCode2 className="text-ink-tertiary size-3.5 shrink-0 stroke-[1.75]" />
        {singleRelPath && singleEditedParts ? (
          <span className="text-ink-primary inline-flex min-w-0 items-baseline font-medium">
            {singleEditedParts[0] && (
              <span className="shrink-0 whitespace-pre">{singleEditedParts[0]}</span>
            )}
            <MiddleTruncatedPath path={singleRelPath} className="min-w-0" />
            {singleEditedParts[1] && (
              <span className="shrink-0 whitespace-pre">{singleEditedParts[1]}</span>
            )}
          </span>
        ) : (
          <span className="text-ink-primary truncate font-medium">{multiLabel}</span>
        )}
        <DiffStat additions={totalAdd} deletions={totalDel} />
        <span className="text-ink-tertiary inline-flex shrink-0 items-center gap-0.5 text-[11px]">
          {t("overview.review")}
          <ChevronRight className="size-3" />
        </span>
      </button>
    </div>
  );
});

/** Super subtle, restrained 1-line provenance chip at the top of a forked thread. */
export const ForkedFromBanner = memo(function ForkedFromBanner({
  hostId,
  agent,
}: {
  hostId: string;
  agent: AgentCardView | null;
}) {
  const { t } = useI18n();
  const sourceId = agent?.forked_from_agent_id ?? null;
  const parentAgent = useOrbitSelector((s) =>
    sourceId
      ? (s.hostDetails[hostId]?.agents.find((a) => a.agent_id === sourceId) ?? null)
      : null,
  );
  const customTitle = useOrbitSelector((s) =>
    sourceId ? s.threadCustomTitles[`${hostId}::${sourceId}`] : undefined,
  );
  const isLocallyArchived = useOrbitSelector((s) =>
    sourceId ? Boolean(s.archivedThreads[`${hostId}::${sourceId}`]) : false,
  );

  if (!sourceId) return null;

  const parentTitle =
    customTitle?.trim() ||
    parentAgent?.title?.trim() ||
    (sourceId.length > 14 ? `${sourceId.slice(0, 12)}…` : sourceId);
  const [forkPrefix, forkSuffix] = t("stage.forkedFrom").split("{title}");
  const canJump = Boolean(
    parentAgent && !parentAgent.archived_at_rfc3339 && !isLocallyArchived,
  );

  return (
    <div className="mx-auto flex w-full max-w-[var(--orbit-stage-max-w,740px)] items-center px-[10px] pt-2 pb-0.5">
      {canJump ? (
        <button
          type="button"
          onClick={() => orbitActions.selectAgent(hostId, sourceId)}
          className="text-ink-tertiary hover:text-ink-primary inline-flex max-w-full cursor-pointer items-center gap-1.5 rounded-[6px] py-0.5 text-[11px] leading-tight transition-colors"
        >
          <GitFork className="size-3 shrink-0 stroke-[1.75] opacity-70" />
          <span className="truncate">
            {forkPrefix}<span className="text-ink-primary font-medium">{parentTitle}</span>{forkSuffix}
          </span>
        </button>
      ) : (
        <span className="text-ink-muted inline-flex max-w-full items-center gap-1.5 py-0.5 text-[11px] leading-tight">
          <GitFork className="size-3 shrink-0 stroke-[1.75] opacity-60" />
          <span className="truncate">{t("stage.forkedFrom", { title: parentTitle })}</span>
        </span>
      )}
    </div>
  );
});

/**
 * Completed Turn Footer (`[Copy · Fork · Collapse · 2m ago]`):
 * Hidden while a turn is active since live elapsed duration lives inline in `TurnActivityDisclosure`.
 */
export const TurnFooter = memo(function TurnFooter({
  completedAtMs,
  replyText,
  forkUpToSeq,
  showFork,
  isLastTurn,
  hasChangesBar = false,
  canForkWorktree = false,
  onRequestFork,
}: {
  completedAtMs: number | null;
  replyText: string | null;
  forkUpToSeq: number | null;
  showFork: boolean;
  isLastTurn?: boolean;
  hasChangesBar?: boolean;
  canForkWorktree?: boolean;
  onRequestFork?: (upToSeq: number | null, worktree: boolean) => void;
}) {
  const handleFork = useCallback(
    (worktree: boolean) => {
      onRequestFork?.(isLastTurn ? null : forkUpToSeq, worktree);
    },
    [onRequestFork, isLastTurn, forkUpToSeq],
  );

  return (
    <div className={cn(
      "flex items-center gap-1",
      isLastTurn
        ? cn(hasChangesBar ? "mt-[10px]" : "mt-[8px]", "h-[22px]")
        : cn(
            hasChangesBar ? "mt-[10px]" : "mt-[6px]",
            'h-[20px] opacity-0 transition-opacity duration-150 group-hover/turn:opacity-100 group-focus-within/turn:opacity-100 has-[[data-fork-menu-open="true"]]:opacity-100 [@media(hover:none)]:opacity-100 motion-reduce:transition-none [&_button]:h-[20px]',
          ),
      // The non-virtualized subagent panel renders turn sections as direct siblings.
      isLastTurn === undefined && "group-last/turn:opacity-100",
    )}>
      {replyText && (
        <StageCopyButton text={replyText} className="-ml-1" />
      )}

      {showFork && onRequestFork && (
        <ForkActionButton
          canUseWorktree={canForkWorktree}
          align="start"
          onFork={handleFork}
          className={replyText ? undefined : "-ml-1"}
        />
      )}

      {completedAtMs !== null && (
        <RelativeTimestampPill timestampMs={completedAtMs} />
      )}
    </div>
  );
});
