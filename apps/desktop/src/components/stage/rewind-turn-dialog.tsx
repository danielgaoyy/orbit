import { Suspense, lazy, memo, useCallback, useEffect, useMemo, useState } from "react";
import { AlertTriangle, ChevronLeft, ChevronRight } from "lucide-react";
import { resolveSemanticFileIcon } from "@/lib/semantic-file-icon";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { DiffStat } from "@/components/ui/diff-stat";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog-tabs";
import { useI18n } from "@/lib/i18n";
import { isImeKeyEvent } from "@/lib/ime";
import {
  orbitIpc,
  type DiffFileView,
  type RewindPreviewView,
} from "@/lib/orbit-ipc";
import { cn } from "@/lib/utils";
import type { RewindRequestTarget } from "./stage-helpers";

const LazyDiffFilesViewer = lazy(() =>
  import("@/components/diff-viewer").then((m) => ({ default: m.DiffFilesViewer })),
);

interface RewindSelectableFile {
  path: string;
  displayPath: string;
  basename: string;
  status: string;
  additions: number;
  deletions: number;
  hasExternalConflict: boolean;
  diffFile: DiffFileView | null;
}

export const RewindTurnDialog = memo(function RewindTurnDialog({
  hostId,
  agentId,
  target,
  isAgentRunning,
  submitting,
  canStepPrevTurn = false,
  canStepNextTurn = false,
  onStepTurn,
  onOpenChange,
  onConfirm,
}: {
  hostId?: string | null;
  agentId?: string | null;
  target: RewindRequestTarget | null;
  isAgentRunning: boolean;
  submitting: boolean;
  canStepPrevTurn?: boolean;
  canStepNextTurn?: boolean;
  onStepTurn?: (delta: -1 | 1) => void;
  onOpenChange: (open: boolean) => void;
  onConfirm: (restoreFiles: boolean, restorePaths?: string[] | null) => void;
}) {
  const { t } = useI18n();
  const [restoreFiles, setRestoreFiles] = useState(true);
  const [preview, setPreview] = useState<RewindPreviewView | null>(null);
  const [previewLoading, setPreviewLoading] = useState(false);
  const [selectedPaths, setSelectedPaths] = useState<Set<string>>(() => new Set());
  const [inspectedPath, setInspectedPath] = useState<string | null>(null);

  // Fetch file-level reverse diff preview & external conflict report from daemon on open
  useEffect(() => {
    if (!target) {
      setPreview(null);
      setPreviewLoading(false);
      setSelectedPaths(new Set());
      setInspectedPath(null);
      return;
    }
    const fallbackPaths = target.editedFiles.map((f) => f.displayPath);
    const willFetchPreview = Boolean(hostId && agentId);
    setRestoreFiles(willFetchPreview ? false : fallbackPaths.length > 0);
    setSelectedPaths(new Set(fallbackPaths));
    setInspectedPath(null);

    if (!hostId || !agentId) return;
    let cancelled = false;
    setPreviewLoading(true);
    setPreview(null);

    void orbitIpc
      .previewRewindAgent(hostId, agentId, target.seq)
      .then((res) => {
        if (cancelled) return;
        setPreview(res);
        const hasSharedPeers = (res.safety_warnings?.shared_cwd_peer_handles?.length ?? 0) > 0;
        const hasAnyFiles = res.files.length > 0 || fallbackPaths.length > 0;
        // Default `restoreFiles = false` when Mission Workspace peers share `cwd` so concurrent
        // peer work is never clobbered unless the human explicitly checks restore!
        setRestoreFiles(!hasSharedPeers && hasAnyFiles);
        if (res.files.length > 0) {
          setSelectedPaths(new Set(res.files.map((f) => f.path)));
        }
      })
      .catch(() => {
        // Older daemon or unsupported checkpoint — keep local editedFiles fallback cleanly
        if (!cancelled) {
          setRestoreFiles(fallbackPaths.length > 0);
        }
      })
      .finally(() => {
        if (!cancelled) setPreviewLoading(false);
      });

    return () => {
      cancelled = true;
    };
  }, [hostId, agentId, target]);

  const files = useMemo<RewindSelectableFile[]>(() => {
    if (preview && preview.files.length > 0) {
      return preview.files.map((f) => {
        const norm = f.path.replace(/\\/g, "/");
        const basename = norm.split("/").pop() || norm;
        return {
          path: f.path,
          displayPath: f.path,
          basename,
          status: f.action,
          additions: f.additions,
          deletions: f.deletions,
          hasExternalConflict: f.has_external_conflict,
          diffFile: f.diff_file ?? null,
        };
      });
    }
    return (target?.editedFiles ?? []).map((f) => ({
      path: f.displayPath,
      displayPath: f.displayPath,
      basename: f.basename,
      status: "restore",
      additions: f.additions,
      deletions: f.deletions,
      hasExternalConflict: false,
      diffFile: null,
    }));
  }, [preview, target]);

  const hasFiles = files.length > 0;
  const externalConflicts = preview?.external_conflicts ?? [];
  const safetyWarnings = preview?.safety_warnings ?? null;
  const sharedPeerHandles = safetyWarnings?.shared_cwd_peer_handles ?? [];
  const shellCommandCount = safetyWarnings?.shell_command_count ?? 0;
  const activeChildSubagentCount = safetyWarnings?.active_child_subagent_count ?? 0;
  const selectedCount = useMemo(
    () => files.reduce((acc, f) => acc + (selectedPaths.has(f.path) ? 1 : 0), 0),
    [files, selectedPaths],
  );
  const inspectedFile = useMemo(
    () => (inspectedPath ? files.find((f) => f.path === inspectedPath) ?? null : null),
    [files, inspectedPath],
  );

  const handleToggleMasterRestore = useCallback(
    (checked: boolean) => {
      setRestoreFiles(checked);
      if (checked && selectedPaths.size === 0 && files.length > 0) {
        setSelectedPaths(new Set(files.map((f) => f.path)));
      }
    },
    [files, selectedPaths.size],
  );

  const handleToggleFilePath = useCallback((path: string, checked: boolean) => {
    setSelectedPaths((prev) => {
      const next = new Set(prev);
      if (checked) next.add(path);
      else next.delete(path);
      setRestoreFiles(next.size > 0);
      return next;
    });
  }, []);

  const triggerConfirm = useCallback(() => {
    if (!hasFiles || !restoreFiles || selectedCount === 0) {
      onConfirm(false, null);
      return;
    }
    const restorePaths =
      selectedCount < files.length
        ? files.filter((f) => selectedPaths.has(f.path)).map((f) => f.path)
        : null;
    onConfirm(true, restorePaths);
  }, [files, hasFiles, onConfirm, restoreFiles, selectedCount, selectedPaths]);

  useEffect(() => {
    if (!target || submitting || previewLoading) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (isImeKeyEvent(e)) return;
      if (e.key !== "Enter" || e.metaKey || e.ctrlKey || e.altKey || e.shiftKey) return;
      if (document.activeElement?.closest('button, input, [role="checkbox"]')) return;
      e.preventDefault();
      triggerConfirm();
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [target, submitting, previewLoading, triggerConfirm]);

  const basenameCounts = useMemo(() => {
    const counts = new Map<string, number>();
    for (const f of files) {
      counts.set(f.basename, (counts.get(f.basename) ?? 0) + 1);
    }
    return counts;
  }, [files]);

  return (
    <Dialog open={target !== null} onOpenChange={(open) => !submitting && onOpenChange(open)}>
      <DialogContent
        className={cn(
          "gap-3.5 p-5 transition-[max-width] duration-150",
          inspectedFile?.diffFile ? "max-w-[740px]" : "max-w-[500px]",
        )}
      >
        <DialogHeader className="gap-1.5 pr-6">
          <div className="flex items-center justify-between gap-2">
            <DialogTitle className="text-[15px] font-semibold">{t("stage.confirmUndo")}</DialogTitle>
            {onStepTurn && (canStepPrevTurn || canStepNextTurn) && (
              <div className="flex items-center gap-1">
                <Button
                  type="button"
                  variant="outline"
                  size="xs"
                  disabled={submitting || !canStepPrevTurn}
                  onClick={() => onStepTurn(-1)}
                  className="h-6 px-2 text-[11px]"
                >
                  <ChevronLeft className="mr-0.5 size-3" />
                  Earlier
                </Button>
                <Button
                  type="button"
                  variant="outline"
                  size="xs"
                  disabled={submitting || !canStepNextTurn}
                  onClick={() => onStepTurn(1)}
                  className="h-6 px-2 text-[11px]"
                >
                  Later
                  <ChevronRight className="ml-0.5 size-3" />
                </Button>
              </div>
            )}
          </div>
          <DialogDescription className="text-[13px] leading-snug">
            {target && target.affectedTurnsCount > 1
              ? t("stage.undoTurns", { count: target.affectedTurnsCount })
              : t("stage.undoTurn")}
            {hasFiles && <> {t("stage.undoFiles")}</>}
          </DialogDescription>
          {target?.promptText && (
            <div className="bg-surface-recessed border-border-subtle text-ink-secondary mt-1 truncate rounded-md border px-2.5 py-1 font-mono text-[11.5px]">
              “{target.promptText}”
            </div>
          )}
        </DialogHeader>

        {sharedPeerHandles.length > 0 && (
          <div className="border-signal-warning-border bg-signal-warning-bg text-signal-warning flex items-start gap-2 rounded-lg border px-3 py-2 text-[12px] leading-[1.45]">
            <AlertTriangle className="mt-0.5 size-3.5 shrink-0" />
            <span>
              Active Mission Workspace peer(s) ({sharedPeerHandles.join(", ")}) share this directory.
              File restoration is unchecked by default to avoid overwriting peer edits.
            </span>
          </div>
        )}

        {shellCommandCount > 0 && (
          <div className="border-border-subtle bg-surface-recessed text-ink-secondary flex items-start gap-2 rounded-lg border px-3 py-2 text-[12px] leading-[1.45]">
            <AlertTriangle className="text-signal-warning mt-0.5 size-3.5 shrink-0" />
            <span>
              {shellCommandCount} shell command(s) executed in the rewound turn(s); external shell
              side effects (packages, git pushes, untracked outputs) are not reverted automatically.
            </span>
          </div>
        )}

        {activeChildSubagentCount > 0 && (
          <div className="border-border-subtle bg-surface-recessed text-ink-secondary flex items-start gap-2 rounded-lg border px-3 py-2 text-[12px] leading-[1.45]">
            <AlertTriangle className="text-signal-info mt-0.5 size-3.5 shrink-0" />
            <span>
              {activeChildSubagentCount} active child subagent(s) spawned in the rewound turn(s)
              will be stopped.
            </span>
          </div>
        )}

        {previewLoading && !hasFiles && (
          <div className="text-ink-tertiary flex items-center gap-2 py-2 text-[12px]">
            <OrbitSpinner size={13} />
            <span>{t("stage.rewindPreviewLoading")}</span>
          </div>
        )}

        {externalConflicts.length > 0 && restoreFiles && (
          <div className="flex items-start gap-2 rounded-lg border border-signal-warning-border bg-signal-warning-bg px-3 py-2 text-[12px] leading-[1.45] text-signal-warning">
            <AlertTriangle className="mt-0.5 size-3.5 shrink-0" />
            <span>
              {t("stage.rewindConflictWarning", { count: externalConflicts.length })}
            </span>
          </div>
        )}

        {hasFiles && (
          <div className="flex min-w-0 flex-col gap-2.5">
            <div className="flex items-center justify-between gap-2">
              <label className="inline-flex cursor-pointer items-center gap-2.5 select-none">
                <Checkbox
                  checked={restoreFiles && selectedCount > 0}
                  onCheckedChange={handleToggleMasterRestore}
                  disabled={submitting}
                  aria-label={t("stage.revertFiles")}
                />
                <span className="text-foreground text-[13px] font-medium">
                  {t("stage.revertFiles")}
                </span>
              </label>
              <div className="flex items-center gap-2 text-[11px] text-ink-tertiary tabular-nums">
                {previewLoading && <OrbitSpinner size={11} />}
                <span>
                  {t("stage.rewindSelectedCount", {
                    selected: restoreFiles ? selectedCount : 0,
                    total: files.length,
                  })}
                </span>
              </div>
            </div>

            <div className="relative -mx-5 min-w-0">
              <div
                className={cn(
                  "orbit-native-scroll max-h-[216px] flex flex-col gap-1 overflow-y-auto overscroll-contain px-5 transition-opacity duration-150",
                  !restoreFiles && "opacity-45",
                )}
              >
                {files.map((file) => {
                  const FileIcon = resolveSemanticFileIcon(file.displayPath);
                  const showRelPath = (basenameCounts.get(file.basename) ?? 0) > 1;
                  const checked = restoreFiles && selectedPaths.has(file.path);
                  const isInspected = inspectedPath === file.path;
                  return (
                    <div
                      key={file.path}
                      className={cn(
                        "flex min-w-0 items-center gap-2 rounded-[6px] px-1.5 py-1 text-[13px] transition-colors",
                        isInspected ? "bg-accent/80" : "hover:bg-accent/45",
                      )}
                    >
                      <Checkbox
                        checked={checked}
                        disabled={submitting}
                        aria-label={file.displayPath}
                        onCheckedChange={(val) => handleToggleFilePath(file.path, val)}
                      />
                      <button
                        type="button"
                        disabled={!file.diffFile}
                        title={
                          file.diffFile
                            ? t("stage.rewindInspectDiffHint", { path: file.displayPath })
                            : file.displayPath
                        }
                        onClick={() =>
                          setInspectedPath((cur) => (cur === file.path ? null : file.path))
                        }
                        className={cn(
                          "flex min-w-0 flex-1 items-center gap-2 text-left",
                          file.diffFile ? "cursor-pointer" : "cursor-default",
                        )}
                      >
                        <FileIcon className="text-muted-foreground/85 size-3.5 shrink-0 stroke-[1.75]" />
                        <span
                          className={cn(
                            "text-foreground/90 min-w-0 flex-1 truncate",
                            !checked && "line-through opacity-60",
                          )}
                        >
                          {showRelPath ? file.displayPath : file.basename}
                        </span>
                        {file.hasExternalConflict && (
                          <span
                            title={t("stage.rewindFileConflictBadge")}
                            className="bg-signal-warning-bg text-signal-warning border-signal-warning-border inline-flex shrink-0 items-center gap-0.5 rounded-[5px] border px-1.5 py-0.25 text-[10.5px] font-medium"
                          >
                            <AlertTriangle className="size-2.5" />
                            <span>{t("stage.rewindConflictShort")}</span>
                          </span>
                        )}
                        {(file.additions > 0 || file.deletions > 0) && (
                          <DiffStat additions={file.additions} deletions={file.deletions} />
                        )}
                        {file.diffFile && (
                          <ChevronRight
                            className={cn(
                              "size-3 shrink-0 text-ink-muted transition-transform",
                              isInspected && "rotate-90 text-ink-primary",
                            )}
                          />
                        )}
                      </button>
                    </div>
                  );
                })}
              </div>
              {files.length > 7 && (
                <div
                  className="pointer-events-none absolute inset-x-0 bottom-0 h-7"
                  style={{
                    background:
                      "linear-gradient(to top, var(--surface-elevated) 0%, transparent 100%)",
                  }}
                />
              )}
            </div>

            {inspectedFile?.diffFile && (
              <div className="orbit-native-scroll border-border-subtle bg-surface-base max-h-[260px] overflow-auto rounded-lg border p-2">
                <Suspense fallback={null}>
                  <LazyDiffFilesViewer
                    files={[inspectedFile.diffFile]}
                    layout="unified"
                    virtualized={false}
                  />
                </Suspense>
              </div>
            )}
          </div>
        )}

        {isAgentRunning && (
          <div className="flex items-start gap-2 rounded-lg border border-signal-warning-border bg-signal-warning-bg px-3 py-2 text-[13px] leading-[1.45] text-signal-warning">
            <span className="flex h-[1lh] shrink-0 items-center">
              <AlertTriangle className="size-3.5 shrink-0" />
            </span>
            <span className="min-w-0 break-words">{t("stage.stopActiveTurn")}</span>
          </div>
        )}

        <div className="flex items-center justify-end gap-2 pt-1">
          <Button
            type="button"
            variant="ghost"
            size="sm"
            disabled={submitting}
            onClick={() => onOpenChange(false)}
          >
            {t("common.cancel")}
          </Button>
          <Button
            type="button"
            size="sm"
            disabled={submitting || previewLoading}
            onClick={triggerConfirm}
            className="gap-1.5"
          >
            {(submitting || previewLoading) && <OrbitSpinner size={13} />}
            <span>{t("common.confirm")}</span>
            {!submitting && !previewLoading && <span className="text-[11px] opacity-75">↵</span>}
          </Button>
        </div>
      </DialogContent>
    </Dialog>
  );
});
