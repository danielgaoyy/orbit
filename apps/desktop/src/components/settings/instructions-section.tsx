import {
  memo,
  type Ref,
  useCallback,
  useDeferredValue,
  useEffect,
  useImperativeHandle,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import { AlertTriangle, Check, Copy, ExternalLink, FileCode2, Link2, Loader2, Plus, RotateCcw, Save } from "lucide-react";
import { createPortal } from "react-dom";
import { useCopyFeedback } from "@/components/settings/settings-primitives";
import { useAutoRevalidate } from "@/lib/auto-revalidate";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { ShortcutKbd } from "@/components/ui/kbd";
import { ScrollArea } from "@/components/ui/scroll-area";
import { type MessageKey, useI18n } from "@/lib/i18n";
import { useImeCompositionGuard } from "@/lib/ime";
import { modSymbol } from "@/lib/keybindings";
import {
  type InstructionFileEntry,
  type InstructionFilesSnapshotView,
  type InstructionScope,
  isTauriRuntime,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { isLocalHostCard } from "@/lib/projects";
import { cn, estimateTokensApprox } from "@/lib/utils";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";

const SCOPE_LABELS: Record<InstructionScope, MessageKey> = {
  global_user: "context.scopeGlobal",
  repo_root: "context.scopeRepo",
  ancestor_dir: "context.scopeAncestor",
  workspace_dir: "context.scopeLocal",
  local_override: "context.scopeOverride",
};

const PROVIDER_LABELS: Record<string, string | MessageKey> = {
  universal: "context.providerUniversal",
  orbit: "Orbit",
  claude_code: "Claude Code",
  codex: "Codex",
  gemini_cli: "Gemini CLI",
  cursor_agent: "Cursor",
  copilot: "Copilot",
};

const formatProviderHint = (hint: string, tr: (key: MessageKey) => string): string | null => {
  const entry = PROVIDER_LABELS[hint];
  return !entry ? null : entry === "context.providerUniversal" ? tr(entry) : entry;
};

const formatTokensCompact = (
  tokens: number,
  tr: (key: MessageKey, params?: Record<string, string | number>) => string,
) => (tokens >= 1000 ? tr("context.tokensCompactK", { count: (tokens / 1000).toFixed(1) }) : tr("context.tokensCompact", { count: tokens }));

const STARTER_TEMPLATES: Record<string, string> = {
  "AGENTS.md": "# AGENTS.md\n\n## Architecture & Conventions\n- Keep changes focused, minimal, and consistent with existing patterns.\n- Add or update tests for behavioral changes.\n\n## Verification\n- Run lint, typecheck, and tests before finishing.\n",
  "CLAUDE.md": "# CLAUDE.md\n\n## Project Overview\n- Describe the stack, directory layout, and entrypoints.\n\n## Commands\n- Build: ``\n- Test: ``\n",
  "AGENTS.override.md": "# Local Overrides\n\n<!-- Machine- or user-specific rules (highest precedence). -->\n- Prefer concise diffs and verify locally.\n",
};
const starterTemplateForFilename = (filename: string) =>
  STARTER_TEMPLATES[filename] ??
  (filename === "AGENTS.local.md" || filename === "CLAUDE.local.md"
    ? STARTER_TEMPLATES["AGENTS.override.md"]
    : "# Instructions\n\n- Add workspace agent guidelines here.\n");

const isEtagConflictMessage = (msg: string) => /etag_conflict|changed on disk/i.test(msg);

const normalizeSnapshot = (raw: InstructionFilesSnapshotView): InstructionFilesSnapshotView => ({
  ...raw,
  files: (raw.files ?? []).map((f) => ({ ...f, imports: Array.isArray(f.imports) ? f.imports : [] })),
});

interface InstructionDraft {
  path: string;
  text: string;
  etag: string | null;
  original: string;
  exists: boolean;
}

const draftsByWorkspace = new Map<string, InstructionDraft>();
const utf8Encoder = new TextEncoder();

export interface InstructionsGuard {
  beforeChange: (action: () => void) => void;
}

export const InstructionsSection = memo(function InstructionsSection({
  hostId: activeHostId, cwd: activeCwd, headerActions, ref,
}: {
  hostId: string | null;
  cwd: string | null;
  headerActions: HTMLDivElement | null;
  ref: Ref<InstructionsGuard>;
}) {
  const { t } = useI18n();
  const isLocalHost = useOrbitSelector((s) => {
    const item = s.fleet.hosts.find((h) => h.host_id === activeHostId);
    return Boolean(item && isLocalHostCard(item));
  });
  const editors = useOrbitSelector((s) => s.externalEditors);
  const preferredEditor = useOrbitSelector((s) => s.preferredEditor);
  const activeView = useOrbitSelector((s) => s.activeView);
  const commandPaletteOpen = useOrbitSelector((s) => s.commandPaletteOpen);
  const editor = useMemo(() => {
    const installed = editors.filter((item) => item.installed && item.kind !== "terminal" && item.kind !== "file_manager");
    return installed.find((item) => item.kind === preferredEditor) ?? installed[0];
  }, [editors, preferredEditor]);
  const ime = useImeCompositionGuard();
  const mod = modSymbol();

  const [snapshot, setSnapshot] = useState<InstructionFilesSnapshotView | null>(null);
  const [listLoading, setListLoading] = useState(() => Boolean(activeHostId && activeCwd));
  const [listError, setListError] = useState<string | null>(null);
  const [selectedPath, setSelectedPath] = useState<string | null>(null);
  const [fileLoading, setFileLoading] = useState(false);
  const [fileReady, setFileReady] = useState(false);
  const [loadedContent, setLoadedContent] = useState("");
  const [draftContent, setDraftContent] = useState("");
  const [loadedLineEnding, setLoadedLineEnding] = useState<"lf" | "crlf">("lf");
  const [loadedEtag, setLoadedEtag] = useState<string | null>(null);
  const [loadedExists, setLoadedExists] = useState(false);
  const [saving, setSaving] = useState(false);
  const [saveError, setSaveError] = useState<string | null>(null);
  const [etagConflict, setEtagConflict] = useState(false);
  const { copiedKey, copy: copyMergedFeedback } = useCopyFeedback(1600);
  const copiedMerged = copiedKey !== null;
  const [justSaved, setJustSaved] = useState(false);
  const [discardDialogOpen, setDiscardDialogOpen] = useState(false);
  const pendingDiscardActionRef = useRef<(() => void) | null>(null);

  const listSeqRef = useRef(0);
  const readSeqRef = useRef(0);
  const savedTimerRef = useRef<number | null>(null);
  const focusTimerRef = useRef<number | null>(null);
  const textareaRef = useRef<HTMLTextAreaElement | null>(null);

  useEffect(() => () => {
    listSeqRef.current += 1;
    readSeqRef.current += 1;
    if (savedTimerRef.current !== null) window.clearTimeout(savedTimerRef.current);
    if (focusTimerRef.current !== null) window.clearTimeout(focusTimerRef.current);
  }, []);

  const resetFileState = useCallback(() => {
    setFileReady(false); setLoadedContent(""); setDraftContent("");
    setLoadedLineEnding("lf"); setLoadedEtag(null); setLoadedExists(false);
    setSaveError(null); setEtagConflict(false);
  }, []);

  const dirty = draftContent !== loadedContent || (!loadedExists && draftContent.length > 0);
  const workspaceKey = JSON.stringify([activeHostId, activeCwd]);
  const snapshotRef = useRef(snapshot);
  snapshotRef.current = snapshot;
  const selectedPathRef = useRef(selectedPath);
  selectedPathRef.current = selectedPath;
  const dirtyRef = useRef(dirty);
  dirtyRef.current = dirty;
  const loadedMetaRef = useRef({ exists: loadedExists, etag: loadedEtag, content: loadedContent });
  loadedMetaRef.current = { exists: loadedExists, etag: loadedEtag, content: loadedContent };

  useLayoutEffect(() => {
    if (!fileReady || !selectedPath) return;
    const cached = draftsByWorkspace.get(workspaceKey);
    if (!dirty) { if (cached?.path === selectedPath) draftsByWorkspace.delete(workspaceKey); return; }
    const base = etagConflict && cached?.path === selectedPath ? cached : null;
    draftsByWorkspace.set(workspaceKey, {
      path: selectedPath,
      text: draftContent,
      etag: base ? base.etag : loadedEtag,
      original: base ? base.original : loadedContent,
      exists: base ? base.exists : loadedExists,
    });
  }, [workspaceKey, selectedPath, fileReady, dirty, draftContent, loadedContent, loadedEtag, loadedExists, etagConflict]);

  const runWithDiscardGuard = useCallback((action: () => void) => {
    if (!dirty) return action();
    pendingDiscardActionRef.current = action;
    setDiscardDialogOpen(true);
  }, [dirty]);

  useImperativeHandle(ref, () => ({ beforeChange: runWithDiscardGuard }), [runWithDiscardGuard]);

  const selectedEntry = useMemo(
    () => (snapshot && selectedPath ? (snapshot.files ?? []).find((f) => f.path === selectedPath) ?? null : null),
    [snapshot, selectedPath],
  );

  const loadFile = useCallback(async (
    hostId: string, cwd: string, entry: InstructionFileEntry,
    opts?: { prefillTemplate?: boolean; restore?: InstructionDraft; silent?: boolean },
  ) => {
    const seq = ++readSeqRef.current;
    const silent = Boolean(opts?.silent);
    if (!silent) {
      setSelectedPath(entry.path);
      setSaving(false); setJustSaved(false); setFileLoading(true);
      resetFileState();
    }
    try {
      const res = await orbitIpc.readInstructionFile(hostId, cwd, entry.path);
      if (readSeqRef.current !== seq) return;
      const rawContent = res.content ?? "";
      const normalized = rawContent.replace(/\r\n/g, "\n");
      const nextEtag = res.etag ?? null;
      const nextExists = Boolean(res.exists);
      if (silent) {
        if (dirtyRef.current) return;
        const cur = loadedMetaRef.current;
        if (cur.exists === nextExists && cur.etag === nextEtag && cur.content === normalized) {
          return;
        }
      }
      setLoadedLineEnding(rawContent.includes("\r\n") ? "crlf" : "lf");
      setLoadedExists(nextExists);
      setLoadedEtag(nextEtag);
      setLoadedContent(normalized);
      setFileReady(true);
      if (opts?.restore) {
        const prev = opts.restore;
        setDraftContent(prev.text);
        setEtagConflict(prev.text !== normalized && (prev.etag !== nextEtag || prev.exists !== res.exists || prev.original !== normalized));
      } else {
        setDraftContent(!res.exists && opts?.prefillTemplate ? starterTemplateForFilename(entry.filename) : normalized);
      }
    } catch (err) {
      if (readSeqRef.current === seq && !silent) setSaveError(String(err));
    } finally {
      if (readSeqRef.current === seq && !silent) setFileLoading(false);
    }
  }, [resetFileState]);

  const loadHierarchy = useCallback(async (
    hostId: string,
    cwd: string,
    preferredPath?: string | null,
    opts?: { silent?: boolean },
  ) => {
    const seq = ++listSeqRef.current;
    const silent = Boolean(opts?.silent);
    if (!silent) {
      setListLoading(true);
      setListError(null);
    }
    try {
      const snap = normalizeSnapshot(await orbitIpc.listInstructionFiles(hostId, cwd));
      if (listSeqRef.current !== seq) return;
      setSnapshot(snap);
      setListError(null);
      const cached = draftsByWorkspace.get(workspaceKey);
      const nextPath = preferredPath ?? cached?.path;
      const nextSelection = (nextPath && snap.files.find((f) => f.path === nextPath)) || snap.files.find((f) => f.exists) || snap.files[0] || null;
      if (nextSelection) {
        const preserveSilent = silent && nextSelection.path === selectedPathRef.current;
        void loadFile(hostId, cwd, nextSelection, {
          restore: cached?.path === nextSelection.path ? cached : undefined,
          silent: preserveSilent,
        });
      } else {
        readSeqRef.current += 1;
        setSelectedPath(null); setFileLoading(false); resetFileState();
      }
    } catch (err) {
      if (listSeqRef.current !== seq) return;
      if (silent && snapshotRef.current) return;
      readSeqRef.current += 1;
      setSnapshot(null); setSelectedPath(null); setFileLoading(false); setListError(String(err));
    } finally {
      if (listSeqRef.current === seq && !silent) setListLoading(false);
    }
  }, [loadFile, resetFileState, workspaceKey]);

  useAutoRevalidate({
    scopeKey: workspaceKey,
    enabled: Boolean(activeHostId && activeCwd),
    focusCooldownMs: 10_000,
    shouldSkip: () => dirty || saving || discardDialogOpen,
    onRevalidate: () => {
      if (!activeHostId || !activeCwd) return;
      return loadHierarchy(activeHostId, activeCwd, selectedPathRef.current, { silent: true });
    },
  });

  useEffect(() => {
    if (!activeHostId || !activeCwd) {
      listSeqRef.current += 1; readSeqRef.current += 1;
      setListLoading(false); setFileLoading(false); setSnapshot(null); setSelectedPath(null);
      resetFileState();
      return;
    }
    void loadHierarchy(activeHostId, activeCwd);
  }, [activeHostId, activeCwd, loadHierarchy, resetFileState]);

  const handleSave = useCallback(async (overwriteAfterConflict = false) => {
    if (!activeHostId || !activeCwd || !selectedPath || saving || !fileReady || (etagConflict && !overwriteAfterConflict)) return;
    const saveReadSeq = readSeqRef.current;
    const saveListSeq = listSeqRef.current;
    const wireContent = loadedLineEnding === "crlf" ? draftContent.replace(/\r?\n/g, "\r\n") : draftContent;
    setSaving(true); setSaveError(null);
    try {
      let expectedEtag = loadedEtag;
      if (overwriteAfterConflict) {
        const latest = await orbitIpc.readInstructionFile(activeHostId, activeCwd, selectedPath);
        if (readSeqRef.current !== saveReadSeq) return;
        expectedEtag = latest.exists ? (latest.etag ?? null) : null;
      }
      const saved = await orbitIpc.saveInstructionFile({ hostId: activeHostId, cwd: activeCwd, path: selectedPath, content: wireContent, expectedEtag });
      if (readSeqRef.current !== saveReadSeq) return;
      setLoadedContent(draftContent); setLoadedEtag(saved.etag); setLoadedExists(true);
      setEtagConflict(false); setJustSaved(true);
      if (savedTimerRef.current !== null) window.clearTimeout(savedTimerRef.current);
      savedTimerRef.current = window.setTimeout(() => { savedTimerRef.current = null; setJustSaved(false); }, 1600);
      const rawSnap = await orbitIpc.listInstructionFiles(activeHostId, activeCwd);
      if (listSeqRef.current === saveListSeq) setSnapshot(normalizeSnapshot(rawSnap));
    } catch (err) {
      if (readSeqRef.current !== saveReadSeq) return;
      const msg = String(err);
      if (isEtagConflictMessage(msg)) { setEtagConflict(true); setSaveError(null); }
      else setSaveError(msg);
    } finally {
      if (readSeqRef.current === saveReadSeq) setSaving(false);
    }
  }, [activeHostId, activeCwd, selectedPath, saving, fileReady, etagConflict, loadedEtag, loadedLineEnding, draftContent]);

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (
        (e.metaKey || e.ctrlKey) && !e.shiftKey && !e.altKey && e.key.toLowerCase() === "s" &&
        !e.defaultPrevented && !e.isComposing && activeView === "settings" && !commandPaletteOpen &&
        !discardDialogOpen && selectedPath && fileReady && !etagConflict && !saving && (dirty || !loadedExists)
      ) {
        e.preventDefault();
        void handleSave(false);
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [activeView, commandPaletteOpen, discardDialogOpen, selectedPath, fileReady, etagConflict, saving, dirty, loadedExists, handleSave]);

  const missingCreateTargets = useMemo(() => {
    const missing = (snapshot?.files ?? []).filter(
      (f) => !f.exists && (f.filename === "AGENTS.md" || f.filename === "CLAUDE.md" || f.filename === "AGENTS.override.md"),
    );
    return [...missing.filter((f) => f.scope !== "global_user"), ...missing.filter((f) => f.scope === "global_user")];
  }, [snapshot]);

  const deferredDraftContent = useDeferredValue(draftContent);
  const liveDraftTokens = useMemo(() => estimateTokensApprox(deferredDraftContent), [deferredDraftContent]);
  const liveLineCount = useMemo(() => (deferredDraftContent ? deferredDraftContent.split("\n").length : 0), [deferredDraftContent]);
  const liveByteSize = useMemo(
    () => utf8Encoder.encode(loadedLineEnding === "crlf" ? deferredDraftContent.replace(/\r?\n/g, "\r\n") : deferredDraftContent).length,
    [deferredDraftContent, loadedLineEnding],
  );

  return (
    <div data-setting-id="settings.subTabInstructions" className="flex min-h-0 min-w-0 flex-1 flex-col gap-3">
      {headerActions && createPortal(
        <div className="flex flex-wrap items-center gap-2">
          {isTauriRuntime() && isLocalHost && editor && loadedExists && selectedEntry && (
            <Button
              variant="outline" size="sm" className="text-[13px] @max-[640px]:w-[30px] @max-[640px]:px-0"
              aria-label={t("palette.openInEditor", { editor: editor.label })}
              title={t("palette.openInEditor", { editor: editor.label })}
              onClick={() => void orbitIpc.openInEditor(editor.kind, selectedEntry.path, null).catch((err: unknown) => orbitActions.showToast(String(err)))}
            >
              <ExternalLink data-icon="inline-start" />
              <span className="@max-[640px]:hidden">{t("palette.openInEditor", { editor: editor.label })}</span>
            </Button>
          )}
          <Button
            data-setting-id="context.copyMerged" variant="outline" size="sm"
            className="text-[13px] @max-[640px]:w-[30px] @max-[640px]:px-0"
            aria-label={t("context.copyMerged")} title={t("context.copyMerged")}
            disabled={!snapshot?.merged_preview}
            onClick={async () => {
              if (snapshot?.merged_preview && !(await copyMergedFeedback(snapshot.merged_preview))) {
                orbitActions.showToast(t("common.copyFailed"));
              }
            }}
          >
            {copiedMerged ? <Check data-icon="inline-start" /> : <Copy data-icon="inline-start" />}
            <span className="@max-[640px]:hidden">{t(copiedMerged ? "common.copied" : "context.copyMerged")}</span>
          </Button>
        </div>,
        headerActions,
      )}

      {!activeHostId || !activeCwd ? (
        <div className="border-border-subtle bg-surface-recessed text-ink-muted flex flex-1 flex-col items-center justify-center gap-2 rounded-xl border border-dashed p-8 text-center">
          <FileCode2 className="size-6 opacity-45" />
          <p className="text-ink-secondary text-[13px] font-medium">{t("memory.noWorkspaceTitle")}</p>
          <p className="max-w-[320px] text-[13px]">{t("context.noProjectHint")}</p>
        </div>
      ) : listError ? (
        <div className="border-signal-danger-border bg-signal-danger-bg text-signal-danger flex items-center justify-between gap-3 rounded-xl border px-4 py-3 text-[13px]">
          <div className="flex min-w-0 flex-1 items-start gap-2">
            <AlertTriangle className="mt-1 size-4 shrink-0" />
            <div className="min-w-0 flex-1 break-words">{listError}</div>
          </div>
          <Button
            type="button"
            variant="outline"
            size="xs"
            onClick={() => void loadHierarchy(activeHostId, activeCwd, selectedPath)}
          >
            {t("common.retry")}
          </Button>
        </div>
      ) : (
        <div className="border-border-subtle bg-surface-base flex min-h-0 flex-1 overflow-hidden rounded-xl border">
          <div className="border-border-subtle bg-surface-recessed flex w-[clamp(155px,26%,260px)] shrink-0 flex-col border-r">
            <div className="border-border-subtle flex items-center justify-between border-b px-3 py-2">
              <span className="text-ink-muted text-[11px] font-medium tracking-wide uppercase">{t("context.precedence")}</span>
              <span className="text-ink-faint text-[11px]">{t("context.precedenceOrder")}</span>
            </div>

            <ScrollArea className="min-h-0 flex-1" viewportClassName="p-2">
              {listLoading && !snapshot ? (
                <div className="text-ink-muted flex items-center justify-center gap-2 py-8 text-[13px]">
                  <Loader2 className="size-3.5 animate-spin" />
                  <span>{t("common.loading")}</span>
                </div>
              ) : (
                <div className="flex flex-col gap-1">
                  {(snapshot?.files ?? []).map((entry) => {
                    const isSelected = entry.path === selectedPath;
                    return (
                      <button
                        key={entry.id}
                        type="button"
                        onClick={() => {
                          if (!activeHostId || !activeCwd || isSelected) return;
                          runWithDiscardGuard(() => void loadFile(activeHostId, activeCwd, entry, { prefillTemplate: !entry.exists }));
                        }}
                        className={cn(
                          "group flex w-full cursor-pointer flex-col gap-1 rounded-lg px-3 py-2 text-left transition-colors",
                          isSelected ? "bg-surface-raised text-ink-primary" : "text-ink-secondary hover:bg-surface-raised",
                          !entry.exists && !isSelected && "opacity-65 hover:opacity-95",
                        )}
                      >
                        <div className="flex items-center justify-between gap-2">
                          <div className="flex min-w-0 items-center gap-2">
                            <span className="text-ink-muted w-3.5 shrink-0 font-mono text-[11px] tabular-nums">{entry.precedence_order}</span>
                            <span className="truncate font-mono text-[13px] font-medium">{entry.filename}</span>
                            {isSelected && dirty && <span className="bg-signal-warning size-1.5 shrink-0 rounded-full" title={t("sidePanel.unsavedChanges")} />}
                          </div>
                          <span className="border-border-subtle bg-surface-recessed text-ink-muted shrink-0 rounded border px-2 py-px text-[11px] font-medium">
                            {t(SCOPE_LABELS[entry.scope])}
                          </span>
                        </div>
                        <div className="flex items-center justify-between gap-2 pl-5">
                          <span className="text-ink-muted truncate font-mono text-[11px]">{entry.relative_path}</span>
                          <span className="text-ink-muted shrink-0 font-mono text-[11px] tabular-nums">
                            {entry.exists ? formatTokensCompact(entry.approx_tokens, t) : t("context.newFile")}
                          </span>
                        </div>
                        {(entry.imports?.length ?? 0) > 0 && (
                          <div className="text-ink-muted flex items-center gap-1 pl-5 text-[11px]">
                            <Link2 className="size-2.5 shrink-0" />
                            <span>{t("context.importCount", { count: entry.imports.length })}</span>
                          </div>
                        )}
                      </button>
                    );
                  })}
                </div>
              )}
            </ScrollArea>

            {snapshot && (
              <div className="border-border-subtle text-ink-muted border-t px-3 py-2 text-[11px] tabular-nums">
                {t("context.activeFiles", { count: snapshot.files.filter((f) => f.exists).length })} · ~{formatTokensCompact(snapshot.total_tokens, t)}
              </div>
            )}
            {missingCreateTargets.length > 0 && (
              <div className="orbit-native-scroll border-border-subtle flex max-h-[30%] shrink-0 flex-col gap-1 overflow-y-auto border-t p-2">
                {missingCreateTargets.map((target) => (
                  <button
                    key={`create-${target.id}`}
                    type="button"
                    onClick={() => runWithDiscardGuard(() => {
                      void loadFile(activeHostId, activeCwd, target, { prefillTemplate: true }).then(() => {
                        if (focusTimerRef.current !== null) window.clearTimeout(focusTimerRef.current);
                        focusTimerRef.current = window.setTimeout(() => { focusTimerRef.current = null; textareaRef.current?.focus(); }, 30);
                      });
                    })}
                    className="text-ink-muted hover:bg-surface-recessed hover:text-ink-primary flex w-full cursor-pointer items-center gap-2 rounded-md px-2 py-1 text-left text-[11px] transition-colors"
                  >
                    <Plus className="size-3 shrink-0 opacity-75" />
                    <span className="truncate font-mono">
                      {t("context.createFile", { file: target.scope === "global_user" ? target.relative_path : target.filename })}
                    </span>
                  </button>
                ))}
              </div>
            )}
          </div>

          <div className="flex min-w-0 flex-1 flex-col">
            {selectedEntry ? (
              <>
                <div className="border-border-subtle flex items-center justify-between gap-2 border-b px-4 py-2">
                  <div className="flex min-w-0 items-center gap-2">
                    <span className="text-ink-primary truncate font-mono text-[13px] font-medium">{selectedEntry.relative_path}</span>
                    <span className="border-border-subtle bg-surface-recessed text-ink-muted shrink-0 rounded border px-2 py-px text-[11px] font-medium">
                      {t(SCOPE_LABELS[selectedEntry.scope])}
                    </span>
                    {selectedEntry.provider_hint && formatProviderHint(selectedEntry.provider_hint, t) && (
                      <span className="text-ink-muted hidden text-[11px] sm:inline">{formatProviderHint(selectedEntry.provider_hint, t)}</span>
                    )}
                    {dirty && (
                      <span className="text-signal-warning inline-flex items-center gap-1 text-[11px] font-medium">
                        <span className="bg-signal-warning size-1.5 rounded-full" />{t("sidePanel.editorStatusUnsaved")}
                      </span>
                    )}
                    {!dirty && justSaved && (
                      <span className="text-signal-success inline-flex items-center gap-1 text-[11px] font-medium">
                        <Check className="size-3" />{t("sidePanel.editorStatusSaved")}
                      </span>
                    )}
                  </div>
                  <div className="flex shrink-0 items-center gap-2">
                    {dirty && (
                      <button
                        type="button"
                        onClick={() => { setDraftContent(loadedContent); setEtagConflict(false); setSaveError(null); }}
                        className="text-ink-muted hover:bg-surface-recessed hover:text-ink-primary inline-flex h-[26px] cursor-pointer items-center gap-1 rounded-md px-2 text-[11px] transition-colors"
                      >
                        <RotateCcw className="size-3" /><span>{t("context.revert")}</span>
                      </button>
                    )}
                    <Button type="button" size="xs" disabled={saving || !fileReady || etagConflict || (!dirty && loadedExists)} onClick={() => void handleSave(false)} className="gap-2 text-[13px]">
                      {saving ? <Loader2 className="size-3 animate-spin" /> : <Save className="size-3" />}
                      <span>{loadedExists ? t("common.save") : t("approval.create")}</span>
                      <ShortcutKbd keys={`${mod}S`} size="xs" variant="inverted" />
                    </Button>
                  </div>
                </div>

                {(selectedEntry.imports?.length ?? 0) > 0 && (
                  <div className="border-border-subtle bg-surface-recessed flex flex-wrap items-center gap-2 border-b px-4 py-2">
                    <span className="text-ink-muted inline-flex items-center gap-1 text-[11px]"><Link2 className="size-3" />{t("context.imports")}</span>
                    {(selectedEntry.imports ?? []).map((imp) => (
                      <span key={imp} className="border-border-subtle bg-surface-base text-ink-secondary rounded border px-2 py-1 font-mono text-[11px]">@{imp}</span>
                    ))}
                  </div>
                )}

                {etagConflict && (
                  <div className="border-signal-warning-border bg-signal-warning-bg text-signal-warning flex flex-wrap items-center justify-between gap-2 border-b px-4 py-2 text-[13px]">
                    <div className="flex items-center gap-2"><AlertTriangle className="size-3.5 shrink-0" /><span>{t("sidePanel.editorConflictTitle")}</span></div>
                    <div className="flex items-center gap-2">
                      <button type="button" onClick={() => void loadFile(activeHostId, activeCwd, selectedEntry)} className="border-signal-warning-border bg-surface-base cursor-pointer rounded-md border px-2 py-1 text-[11px] font-medium transition-colors">
                        {t("sidePanel.editorConflictReload")}
                      </button>
                      <button type="button" disabled={saving} onClick={() => void handleSave(true)} className="border-signal-warning-border bg-signal-warning-bg text-signal-warning hover:bg-surface-raised cursor-pointer rounded-md border px-2 py-1 text-[13px] font-medium transition-colors disabled:opacity-50">
                        {t("sidePanel.editorConflictOverwrite")}
                      </button>
                    </div>
                  </div>
                )}

                {saveError && (
                  <div className="border-signal-danger-border bg-signal-danger-bg text-signal-danger flex items-center justify-between gap-2 border-b px-4 py-2 text-[13px]">
                    <span className="truncate">{saveError}</span>
                    <button type="button" onClick={() => setSaveError(null)} className="text-signal-danger shrink-0 cursor-pointer text-[11px] font-medium">
                      {t("sidePanel.editorDismissError")}
                    </button>
                  </div>
                )}

                <div className="relative min-h-0 flex-1">
                  {fileLoading ? (
                    <div className="text-ink-muted flex h-full items-center justify-center gap-2 text-[13px]">
                      <Loader2 className="size-4 animate-spin" /><span>{t("common.loading")}</span>
                    </div>
                  ) : (
                    <textarea
                      ref={textareaRef}
                      value={draftContent}
                      disabled={!fileReady}
                      spellCheck={false}
                      onChange={(e) => setDraftContent(e.target.value)}
                      {...ime.compositionProps}
                      onKeyDown={(e) => {
                        if (!ime.shouldIgnoreKeyDown(e) && e.key === "Tab") {
                          e.preventDefault();
                          const el = e.currentTarget;
                          const start = el.selectionStart;
                          setDraftContent(`${draftContent.slice(0, start)}  ${draftContent.slice(el.selectionEnd)}`);
                          window.requestAnimationFrame(() => { el.selectionStart = el.selectionEnd = start + 2; });
                        }
                      }}
                      aria-label={selectedEntry.filename}
                      placeholder={t("context.editorPlaceholder", { file: selectedEntry.filename })}
                      className="selectable-text text-ink-primary placeholder:text-ink-muted size-full resize-none bg-transparent p-4 font-mono text-[13px] leading-[1.6] outline-none"
                    />
                  )}
                </div>

                <div className="border-border-subtle bg-surface-recessed text-ink-muted flex items-center justify-between gap-2 border-t px-4 py-2 font-mono text-[11px] tabular-nums">
                  <span className="truncate opacity-75">{selectedEntry.path}</span>
                  <div className="flex shrink-0 items-center gap-2">
                    <span>{loadedLineEnding.toUpperCase()}</span>
                    <span className="opacity-40">·</span>
                    <span>{t("common.linesCount", { count: liveLineCount })}</span>
                    <span className="opacity-40">·</span>
                    <span>{(liveByteSize / 1024).toFixed(1)} KB</span>
                    <span className="opacity-40">·</span>
                    <span>~{formatTokensCompact(liveDraftTokens, t)}</span>
                  </div>
                </div>
              </>
            ) : (
              <div className="text-ink-muted flex flex-1 items-center justify-center text-[13px]">{t("context.pickLayer")}</div>
            )}
          </div>
        </div>
      )}

      <ConfirmDialog
        open={discardDialogOpen}
        onOpenChange={(open) => { setDiscardDialogOpen(open); if (!open) pendingDiscardActionRef.current = null; }}
        title={t("context.discardTitle")}
        description={selectedEntry ? t("context.discardDescription", { file: selectedEntry.filename }) : undefined}
        confirmLabel={t("review.discard")}
        tone="danger"
        onConfirm={() => {
          draftsByWorkspace.delete(workspaceKey);
          const action = pendingDiscardActionRef.current;
          pendingDiscardActionRef.current = null;
          action?.();
        }}
      />
    </div>
  );
});
