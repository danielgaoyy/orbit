import { memo, useCallback, useEffect, useMemo, useRef, useState } from "react";
import {
  AlertTriangle,
  Archive,
  AtSign,
  Check,
  Columns2,
  FileText,
  FolderPlus,
  GitBranch,
  Layers,
  Loader2,
  Pencil,
  Plus,
  RotateCcw,
  Search,
  Settings2,
  Users,
  X,
} from "lucide-react";
import {
  type ProviderKind,
  type SessionMode,
  formatProviderShortLabel,
  isGenericHarnessHandle,
  isMacDesktop,
} from "@/lib/orbit-ipc";
import { fuzzyMatch, splitHighlightSegments } from "@/lib/fuzzy-match";
import { useI18n } from "@/lib/i18n";
import { useImeCompositionGuard } from "@/lib/ime";
import { normalizeProjectPath } from "@/lib/projects";
import {
  type WorkspaceDirectoryMember,
  type WorkspaceDirectoryModel,
  buildSessionTooltip,
  resolveSessionSecondaryLine,
} from "@/lib/workspace-navigation";
import { sortWorkspaceGroupsByRecentHumanPrompt } from "@/components/sidebar/sidebar-model";
import { SidebarRelativeTime } from "@/components/sidebar/sidebar-primitives";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { ContextBanner } from "@/components/ui/context-banner";
import { IconButton } from "@/components/ui/icon-button";
import { InlineRenameInput } from "@/components/ui/inline-rename-input";
import { Input } from "@/components/ui/input";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { SimpleTooltip } from "@/components/ui/overlays";
import { ScrollArea } from "@/components/ui/scroll-area";
import { Select, type SelectOption } from "@/components/ui/select";
import { Textarea } from "@/components/ui/textarea";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";
import { DirectorySignalGlyph } from "@/components/layout/directory-signal-glyph";
import { cn } from "@/lib/utils";

export { DirectorySignalGlyph };

type PresetSessionMode = "auto" | "accept_edits" | "plan" | "full_access" | "default";

function inheritCollaboratorMode(
  parentMode: SessionMode | undefined,
  accountDefaultMode: SessionMode | undefined,
): SessionMode {
  if (parentMode && parentMode !== "plan") return parentMode;
  if (accountDefaultMode && accountDefaultMode !== "plan") return accountDefaultMode;
  return "accept_edits";
}

function pickAlternateProvider(current: ProviderKind, available: ProviderKind[]): ProviderKind {
  const direct = available.filter((p) => p !== "acp");
  const alt = direct.find((p) => p !== current);
  if (alt) return alt;
  if (current !== "acp") return current;
  return direct[0] ?? "claude_code";
}

function HighlightedTitle({
  text,
  indices,
}: {
  text: string;
  indices?: readonly number[];
}) {
  if (!indices || indices.length === 0) return <>{text}</>;
  return (
    <>
      {splitHighlightSegments(text, indices).map((seg, i) =>
        seg.matched ? (
          <mark
            key={i}
            className="text-ink-primary bg-ink-primary/10 rounded-[2px] font-semibold"
          >
            {seg.text}
          </mark>
        ) : (
          <span key={i}>{seg.text}</span>
        ),
      )}
    </>
  );
}

interface WorkspaceSessionDirectoryContentProps {
  model: WorkspaceDirectoryModel;
  /** Compact variant used by sidebar hover/click preview popovers */
  compact?: boolean;
  /** Whether the popover is currently open (triggers frozen-order snapshot & focus reset) */
  open: boolean;
  onClose: () => void;
}

export const WorkspaceSessionDirectoryContent = memo(function WorkspaceSessionDirectoryContent({
  model,
  compact = false,
  open,
  onClose,
}: WorkspaceSessionDirectoryContentProps) {
  const { t } = useI18n();
  const ime = useImeCompositionGuard();
  const isMac = isMacDesktop();

  const hostDetail = useOrbitSelector((s) => s.hostDetails[model.hostId] ?? null);
  const hostCard = useOrbitSelector(
    (s) => s.fleet.hosts.find((h) => h.host_id === model.hostId) ?? null,
  );
  const singleHostMode = useOrbitSelector((s) => s.fleet.hosts.length <= 1);
  const gitReposCache = useOrbitSelector((s) => s.gitReposCache);
  const draftMode = useOrbitSelector((s) => s.draftMode);
  const selectedHostId = useOrbitSelector((s) => s.selectedHostId);
  const selectedAgentId = useOrbitSelector((s) => s.selectedAgentId);
  const isDraftNewSession = useOrbitSelector((s) => s.isDraftNewSession);
  const workspacePanel = useOrbitSelector((s) => s.workspacePanel);

  // Freeze member ordering while the directory is open so streaming/updates never shift rows under cursor
  const [frozenIds, setFrozenIds] = useState<string[]>(() =>
    model.members.map((m) => m.agent.agent_id),
  );
  const wasOpenRef = useRef(false);
  useEffect(() => {
    if (open && !wasOpenRef.current) {
      setFrozenIds(model.members.map((m) => m.agent.agent_id));
      setQuery("");
      setActivePanel("list");
      setEditingTitleId(null);
      setEditingHandleId(null);
      setFocusedIdx(model.activeIndex >= 0 ? model.activeIndex : 0);
    }
    wasOpenRef.current = open;
  }, [open, model.members, model.activeIndex]);

  const orderedMembers = useMemo(() => {
    if (!open || frozenIds.length === 0) return model.members;
    const byId = new Map(model.members.map((m) => [m.agent.agent_id, m]));
    const ordered: WorkspaceDirectoryMember[] = [];
    const seen = new Set<string>();
    for (const id of frozenIds) {
      const m = byId.get(id);
      if (m) {
        ordered.push(m);
        seen.add(id);
      }
    }
    for (const m of model.members) {
      if (!seen.has(m.agent.agent_id)) ordered.push(m);
    }
    return ordered;
  }, [open, frozenIds, model.members]);

  const [query, setQuery] = useState("");
  const [activePanel, setActivePanel] = useState<"list" | "spawn" | "manage">("list");
  const [focusedIdx, setFocusedIdx] = useState(0);
  const [editingTitleId, setEditingTitleId] = useState<string | null>(null);
  const [titleDraft, setTitleDraft] = useState("");
  const [editingHandleId, setEditingHandleId] = useState<string | null>(null);
  const [handleDraft, setHandleDraft] = useState("");

  // Workspace manage & spawn state
  const [wsRenameDraft, setWsRenameDraft] = useState(model.workspace?.title ?? "");
  const [newWsTitle, setNewWsTitle] = useState("");
  const [customPrompt, setCustomPrompt] = useState("");
  const [customHandle, setCustomHandle] = useState("");
  const [customProvider, setCustomProvider] = useState<ProviderKind | null>(null);
  const [customMode, setCustomMode] = useState<SessionMode>(() =>
    inheritCollaboratorMode(undefined, draftMode),
  );
  const [customWorktree, setCustomWorktree] = useState(false);
  const [spawning, setSpawning] = useState(false);

  const filterInputRef = useRef<HTMLInputElement | null>(null);
  const renameInputRef = useRef<HTMLInputElement | null>(null);
  const handleInputRef = useRef<HTMLInputElement | null>(null);
  const rowRefs = useRef<Map<string, HTMLElement>>(new Map());

  const activeMember = useMemo(
    () =>
      orderedMembers.find(
        (m) =>
          workspacePanel === "conversation" &&
          !isDraftNewSession &&
          selectedHostId === m.hostId &&
          selectedAgentId === m.agent.agent_id,
      ) ?? orderedMembers[0] ?? null,
    [orderedMembers, workspacePanel, isDraftNewSession, selectedHostId, selectedAgentId],
  );

  useEffect(() => {
    if (activePanel === "manage" && model.workspace) {
      setWsRenameDraft(model.workspace.title);
    }
  }, [activePanel, model.workspace]);

  useEffect(() => {
    if (activePanel === "spawn") {
      setCustomMode(inheritCollaboratorMode(activeMember?.agent.mode, draftMode));
    }
  }, [activePanel, activeMember?.agent.mode, draftMode]);

  useEffect(() => {
    if (!editingTitleId) return;
    const raf = window.requestAnimationFrame(() => {
      renameInputRef.current?.focus();
      renameInputRef.current?.select();
    });
    return () => window.cancelAnimationFrame(raf);
  }, [editingTitleId]);

  useEffect(() => {
    if (!editingHandleId) return;
    const raf = window.requestAnimationFrame(() => {
      handleInputRef.current?.focus();
      handleInputRef.current?.select();
    });
    return () => window.cancelAnimationFrame(raf);
  }, [editingHandleId]);

  const showFilter = orderedMembers.length >= 4 || query.trim().length > 0;

  useEffect(() => {
    if (!open || activePanel !== "list") return;
    if (!showFilter) return;
    const raf = window.requestAnimationFrame(() => {
      filterInputRef.current?.focus({ preventScroll: true });
    });
    return () => window.cancelAnimationFrame(raf);
  }, [open, activePanel, showFilter]);

  const filteredEntries = useMemo(() => {
    const trimmed = query.trim();
    if (!trimmed) {
      return orderedMembers.map((member) => ({ member, indices: undefined as number[] | undefined }));
    }
    const low = trimmed.toLowerCase();
    const out: Array<{ member: WorkspaceDirectoryMember; indices?: number[] }> = [];
    for (const member of orderedMembers) {
      const mTitle = fuzzyMatch(trimmed, member.effectiveTitle);
      if (mTitle) {
        out.push({ member, indices: mTitle.indices });
        continue;
      }
      const haystack = [
        member.agent.task_summary ?? "",
        member.agent.handle ?? "",
        member.agent.worktree_branch ?? "",
        member.agent.status_label ?? "",
        formatProviderShortLabel(member.agent.provider),
      ]
        .join(" ")
        .toLowerCase();
      if (haystack.includes(low)) {
        out.push({ member });
      }
    }
    return out;
  }, [orderedMembers, query]);

  useEffect(() => {
    if (filteredEntries.length === 0) {
      setFocusedIdx(-1);
      return;
    }
    setFocusedIdx((prev) => {
      if (prev >= 0 && prev < filteredEntries.length) return prev;
      const activeIdx = filteredEntries.findIndex(
        ({ member }) =>
          selectedHostId === member.hostId && selectedAgentId === member.agent.agent_id,
      );
      return activeIdx >= 0 ? activeIdx : 0;
    });
  }, [filteredEntries, selectedHostId, selectedAgentId]);

  const rootCwd =
    model.workspace?.project_root ||
    model.workspace?.source_cwd ||
    model.workspace?.cwd ||
    activeMember?.agent.cwd ||
    "";
  const normRootCwd = normalizeProjectPath(rootCwd);

  const siblingWorkspaces = useMemo(() => {
    if (!hostDetail || !rootCwd) return [];
    const filtered = hostDetail.workspaces.filter((w) => {
      if (!w.is_curated || w.archived_at || w.background) return false;
      const wRoot = normalizeProjectPath(w.project_root || w.source_cwd || w.cwd);
      const wCwd = normalizeProjectPath(w.cwd);
      return (
        wRoot === normRootCwd ||
        wCwd === normRootCwd ||
        wRoot.startsWith(`${normRootCwd}/`) ||
        normRootCwd.startsWith(`${wRoot}/`)
      );
    });
    return sortWorkspaceGroupsByRecentHumanPrompt(filtered, hostDetail.agents);
  }, [hostDetail, rootCwd, normRootCwd]);

  const otherWorkspaces = useMemo(
    () => siblingWorkspaces.filter((w) => w.workspace_id !== model.workspaceId),
    [siblingWorkspaces, model.workspaceId],
  );

  const availableProviders =
    hostDetail && hostDetail.host.available_providers.length > 0
      ? hostDetail.host.available_providers
      : ([activeMember?.agent.provider ?? "claude_code"] as ProviderKind[]);

  const effectiveCustomProvider =
    customProvider && availableProviders.includes(customProvider)
      ? customProvider
      : pickAlternateProvider(activeMember?.agent.provider ?? "claude_code", availableProviders);

  const gitInsp =
    gitReposCache[`${model.hostId}::${rootCwd}`] ??
    hostDetail?.git_repos_by_cwd?.[rootCwd] ??
    null;
  const canWorktree =
    Boolean(model.workspace?.git_branch) ||
    Boolean(gitInsp?.is_git_repo) ||
    (gitInsp?.nested_git_repos?.length ?? 0) > 0;
  const worktreeCwd =
    gitInsp && !gitInsp.is_git_repo && (gitInsp.nested_git_repos?.length ?? 0) > 0
      ? gitInsp.nested_git_repos[0].path
      : rootCwd;

  const peerModeOptions = useMemo<readonly SelectOption<PresetSessionMode>[]>(
    () => [
      { value: "auto", label: t("composer.modeAuto") },
      { value: "accept_edits", label: t("composer.modeAcceptEdits") },
      { value: "plan", label: t("peerStrip.modePlan") },
      { value: "full_access", label: t("composer.modeFullAccess") },
      { value: "default", label: t("composer.modeAlwaysAsk") },
    ],
    [t],
  );

  const remoteHostName =
    !singleHostMode && hostCard && !hostCard.is_local ? hostCard.display_name : null;

  const commitTitleRename = useCallback(
    (member: WorkspaceDirectoryMember) => {
      const clean = titleDraft.trim();
      setEditingTitleId(null);
      if (clean && clean !== member.effectiveTitle) {
        orbitActions.renameThread(member.hostId, member.agent.agent_id, clean);
      }
    },
    [titleDraft],
  );

  const commitHandleRename = useCallback(
    (member: WorkspaceDirectoryMember) => {
      const clean = handleDraft.trim().replace(/^@+/, "");
      setEditingHandleId(null);
      if (!clean) return;
      void orbitActions.updateAgentIdentity({
        hostId: member.hostId,
        agentId: member.agent.agent_id,
        handle: clean,
        lockHandle: true,
      });
    },
    [handleDraft],
  );

  const handleRenameWorkspace = async () => {
    if (!model.workspace) return;
    const clean = wsRenameDraft.trim();
    if (!clean || clean === model.workspace.title) return;
    await orbitActions.renameWorkspace(model.hostId, model.workspace.workspace_id, clean);
    setActivePanel("list");
  };

  const handleCreateAndMoveGroup = async () => {
    const clean = newWsTitle.trim();
    if (!clean || !activeMember) return;
    await orbitActions.moveAgentToWorkspace(model.hostId, activeMember.agent.agent_id, null, {
      newWorkspaceTitle: clean,
    });
    setNewWsTitle("");
    onClose();
  };

  const launchPresetPeer = async (preset: "reviewer" | "worktree_worker") => {
    if (spawning || !activeMember) return;
    setSpawning(true);
    try {
      const peerRef =
        activeMember.agent.handle?.trim().replace(/^@+/, "") ||
        activeMember.effectiveTitle;
      if (preset === "reviewer") {
        await orbitActions.spawnWorkspacePeer(
          {
            host_id: model.hostId,
            workspace_id: model.workspaceId,
            cwd: activeMember.agent.cwd,
            provider: pickAlternateProvider(activeMember.agent.provider, availableProviders),
            mode: "plan",
            handle: "reviewer",
            initial_prompt: `Review the work in this group (coordinate with @${peerRef} via workspace_board_read / read_peer_context). Inspect code changes for correctness, edge cases, and test coverage, and write a concise review verdict to BOARD.md.`,
          },
          { openInSplit: true },
        );
      } else {
        await orbitActions.spawnWorkspacePeer(
          {
            host_id: model.hostId,
            workspace_id: model.workspaceId,
            cwd: worktreeCwd,
            extra_dirs: worktreeCwd !== rootCwd ? [rootCwd] : [],
            provider: effectiveCustomProvider,
            mode: inheritCollaboratorMode(activeMember.agent.mode, draftMode),
            worktree_branch: "auto",
            handle: "worker",
            initial_prompt: `Join this group in an isolated worktree. Start by reading the shared notes (workspace_board_read) and peer context (@${peerRef}) so you understand the goal and avoid duplicating work, then report readiness.`,
          },
          { openInSplit: true },
        );
      }
      onClose();
    } catch (err) {
      orbitActions.showToast(t("peerStrip.failedAddCollaborator", { error: String(err) }));
    } finally {
      setSpawning(false);
    }
  };

  const launchCustomPeer = async () => {
    const trimmed = customPrompt.trim();
    if (!trimmed || spawning || !activeMember) return;
    setSpawning(true);
    try {
      const useWt = customWorktree && canWorktree;
      await orbitActions.spawnWorkspacePeer(
        {
          host_id: model.hostId,
          workspace_id: model.workspaceId,
          cwd: useWt ? worktreeCwd : activeMember.agent.cwd,
          extra_dirs: useWt && worktreeCwd !== rootCwd ? [rootCwd] : [],
          provider: effectiveCustomProvider,
          mode: customMode,
          worktree_branch: useWt ? "auto" : null,
          handle: customHandle.trim() || null,
          initial_prompt: trimmed,
        },
        { openInSplit: true },
      );
      setCustomPrompt("");
      setCustomHandle("");
      onClose();
    } catch (err) {
      orbitActions.showToast(t("peerStrip.failedAddCollaborator", { error: String(err) }));
    } finally {
      setSpawning(false);
    }
  };

  const handleListKeyDown = (e: React.KeyboardEvent) => {
    if (ime.shouldIgnoreKeyDown(e)) return;
    if (editingTitleId || editingHandleId) return;
    if (activePanel !== "list") {
      if (e.key === "Escape") {
        e.preventDefault();
        e.stopPropagation();
        setActivePanel("list");
      }
      return;
    }
    if (e.key === "ArrowDown") {
      if (filteredEntries.length === 0) return;
      e.preventDefault();
      const next = (focusedIdx + 1) % filteredEntries.length;
      setFocusedIdx(next);
      const id = filteredEntries[next]?.member.agent.agent_id;
      if (id) rowRefs.current.get(id)?.scrollIntoView({ block: "nearest" });
      return;
    }
    if (e.key === "ArrowUp") {
      if (filteredEntries.length === 0) return;
      e.preventDefault();
      const next = focusedIdx <= 0 ? filteredEntries.length - 1 : focusedIdx - 1;
      setFocusedIdx(next);
      const id = filteredEntries[next]?.member.agent.agent_id;
      if (id) rowRefs.current.get(id)?.scrollIntoView({ block: "nearest" });
      return;
    }
    if (e.key === "Enter" && focusedIdx >= 0 && filteredEntries[focusedIdx]) {
      e.preventDefault();
      const target = filteredEntries[focusedIdx].member;
      if (e.metaKey || e.ctrlKey) {
        orbitActions.openPeerSplitTab(target.hostId, target.agent.agent_id, target.effectiveTitle);
      } else {
        orbitActions.selectAgent(target.hostId, target.agent.agent_id);
      }
      onClose();
      return;
    }
    if (e.key === "F2" && focusedIdx >= 0 && filteredEntries[focusedIdx]) {
      e.preventDefault();
      const target = filteredEntries[focusedIdx].member;
      setTitleDraft(target.effectiveTitle);
      setEditingTitleId(target.agent.agent_id);
      return;
    }
  };

  const workspaceTitle = model.workspace?.title || t("peerStrip.group");
  const notesTooltip =
    model.boardRevision > 0
      ? t("peerStrip.notesTooltipRev", { rev: model.boardRevision })
      : t("peerStrip.notes");

  return (
    <div
      data-slot="workspace-session-directory"
      onKeyDown={handleListKeyDown}
      className="flex max-h-[min(540px,70vh)] w-full flex-col overflow-hidden select-none"
    >
      {/* Header: Workspace Title + Total Count + Quick Actions (Notes, Add, Manage) */}
      <div className="border-border-subtle flex h-[38px] shrink-0 items-center justify-between gap-2 border-b px-3">
        <div className="flex min-w-0 flex-1 items-center gap-1.5">
          <Layers className="text-ink-muted size-[13.5px] shrink-0 stroke-[1.75]" />
          <span
            title={model.workspace?.mission_goal ? `${workspaceTitle}\n${model.workspace.mission_goal}` : workspaceTitle}
            className="text-ink-primary min-w-0 truncate text-[13px] font-medium"
          >
            {workspaceTitle}
          </span>
          <span className="text-ink-faint shrink-0 font-mono text-[11px] tabular-nums">
            {query.trim()
              ? t("nav.matchCount", { matched: filteredEntries.length, total: model.totalCount })
              : model.totalCount}
          </span>
        </div>

        <div className="flex shrink-0 items-center gap-0.5">
          <SimpleTooltip label={notesTooltip}>
            <IconButton
              size="xs"
              aria-label={notesTooltip}
              onClick={() => {
                onClose();
                orbitActions.openWorkspaceBoardTab(
                  model.hostId,
                  model.workspaceId,
                  workspaceTitle,
                );
              }}
            >
              <FileText className="size-[13.5px] stroke-[1.75]" />
            </IconButton>
          </SimpleTooltip>

          <SimpleTooltip label={t("peerStrip.addCollaborator")}>
            <IconButton
              size="xs"
              active={activePanel === "spawn"}
              aria-label={t("peerStrip.addCollaborator")}
              onClick={() => setActivePanel((p) => (p === "spawn" ? "list" : "spawn"))}
            >
              <Plus className="size-[14px] stroke-[1.85]" />
            </IconButton>
          </SimpleTooltip>

          {model.workspace && (
            <SimpleTooltip label={t("nav.manageWorkspace")}>
              <IconButton
                size="xs"
                active={activePanel === "manage"}
                aria-label={t("nav.manageWorkspace")}
                onClick={() => setActivePanel((p) => (p === "manage" ? "list" : "manage"))}
              >
                <Settings2 className="size-[13.5px] stroke-[1.75]" />
              </IconButton>
            </SimpleTooltip>
          )}
        </div>
      </div>

      {/* Conflict Alert Banner (only when workspace reports unresolved file conflicts) */}
      {model.hasConflict && model.latestConflictSummary && activePanel === "list" && (
        <ContextBanner
          variant="strip"
          tone="warning"
          icon={<AlertTriangle className="size-[13px] shrink-0" />}
          actions={
            <div className="flex shrink-0 items-center gap-0.5">
              <Button
                type="button"
                variant="ghost"
                size="xs"
                onClick={() => {
                  onClose();
                  orbitActions.openWorkspaceBoardTab(model.hostId, model.workspaceId, workspaceTitle);
                }}
              >
                {t("peerStrip.notes")}
              </Button>
              <SimpleTooltip
                label={
                  model.activeConflictCount > 1
                    ? t("board.resolveAllConflicts")
                    : t("board.resolveConflictAction")
                }
              >
                <IconButton
                  size="xs"
                  aria-label={
                    model.activeConflictCount > 1
                      ? t("board.resolveAllConflicts")
                      : t("board.resolveConflictAction")
                  }
                  onClick={() => {
                    void orbitActions.resolveWorkspaceConflict(model.hostId, model.workspaceId, {
                      filePath: model.activeConflictCount === 1 ? model.latestConflictFilePath : null,
                    });
                  }}
                >
                  <Check className="size-[13px] stroke-[2]" />
                </IconButton>
              </SimpleTooltip>
            </div>
          }
        >
          <span className="truncate">{model.latestConflictSummary}</span>
        </ContextBanner>
      )}

      {/* Mode 1: Add Collaborator / New Session Panel */}
      {activePanel === "spawn" && (
        <div className="flex flex-col gap-2.5 p-2.5">
          <div className="flex items-center justify-between px-1">
            <span className="text-ink-primary flex items-center gap-1.5 text-[13px] font-medium">
              <Users className="text-ink-muted size-[13.5px]" />
              <span>{t("peerStrip.addCollaborator")}</span>
            </span>
            <button
              type="button"
              onClick={() => setActivePanel("list")}
              className="text-ink-tertiary hover:text-ink-primary cursor-pointer text-[11px]"
            >
              {t("common.cancel")}
            </button>
          </div>

          <div className="flex flex-col gap-0.5">
            <button
              type="button"
              onClick={() => {
                onClose();
                orbitActions.startNewThreadDraft(
                  model.hostId,
                  model.workspace?.cwd || rootCwd || undefined,
                  undefined,
                  undefined,
                  model.workspaceId,
                );
              }}
              className="hover:bg-accent flex cursor-pointer items-center justify-between gap-2 rounded-lg px-2 py-1.5 text-left transition-colors"
            >
              <div className="min-w-0">
                <div className="text-ink-primary text-[13px] font-medium">
                  {t("sidebar.groupNewConversation")}
                </div>
                <div className="text-ink-tertiary text-[11px]">{workspaceTitle}</div>
              </div>
              <Plus className="text-ink-muted size-[13px] shrink-0" />
            </button>

            {activeMember && (
              <button
                type="button"
                disabled={spawning}
                onClick={() => void launchPresetPeer("reviewer")}
                className="hover:bg-accent flex cursor-pointer items-center justify-between gap-2 rounded-lg px-2 py-1.5 text-left transition-colors disabled:opacity-50"
              >
                <div className="min-w-0">
                  <div className="text-ink-primary text-[13px] font-medium">
                    {t("peerStrip.codeReviewerTitle")}
                  </div>
                  <div className="text-ink-tertiary text-[11px]">
                    {t("peerStrip.reviewerNotesDesc", {
                      provider: formatProviderShortLabel(
                        pickAlternateProvider(activeMember.agent.provider, availableProviders),
                      ),
                    })}
                  </div>
                </div>
                <Plus className="text-ink-muted size-[13px] shrink-0" />
              </button>
            )}

            {activeMember && canWorktree && (
              <button
                type="button"
                disabled={spawning}
                onClick={() => void launchPresetPeer("worktree_worker")}
                className="hover:bg-accent flex cursor-pointer items-center justify-between gap-2 rounded-lg px-2 py-1.5 text-left transition-colors disabled:opacity-50"
              >
                <div className="min-w-0">
                  <div className="text-ink-primary flex items-center gap-1.5 text-[13px] font-medium">
                    <GitBranch className="size-[12px] opacity-75" />
                    <span>{t("peerStrip.parallelWorkerTitle")}</span>
                  </div>
                  <div className="text-ink-tertiary text-[11px]">
                    {t("peerStrip.parallelWorkerGroupDesc")}
                  </div>
                </div>
                <Plus className="text-ink-muted size-[13px] shrink-0" />
              </button>
            )}
          </div>

          {activeMember && (
            <div className="border-border-subtle flex flex-col gap-2 border-t pt-2.5">
              <div className="text-ink-tertiary px-0.5 text-[11px] font-medium">
                {t("peerStrip.customTask")}
              </div>
              <div className="grid grid-cols-2 gap-1.5">
                <Input
                  value={customHandle}
                  onChange={(e) => setCustomHandle(e.target.value)}
                  placeholder={t("peerStrip.labelPlaceholder")}
                  className="h-[28px] rounded-[6px] px-2 text-[13px]"
                />
                <Select<ProviderKind>
                  size="compact"
                  align="end"
                  ariaLabel={t("peerStrip.peerProviderAria")}
                  value={effectiveCustomProvider}
                  options={availableProviders.map((p) => ({
                    value: p,
                    label: formatProviderShortLabel(p),
                  }))}
                  triggerClassName="h-[28px] w-full bg-surface-recessed text-[13px]"
                  menuClassName="min-w-[144px]"
                  onChange={(provider) => setCustomProvider(provider)}
                />
              </div>
              <Textarea
                rows={2}
                value={customPrompt}
                onChange={(e) => setCustomPrompt(e.target.value)}
                placeholder={t("peerStrip.customPromptPlaceholder")}
                className="min-h-[54px] resize-none rounded-[6px] p-2 text-[13px]"
              />
              <div className="flex items-center justify-between gap-2">
                <div className="flex items-center gap-2">
                  <Select<PresetSessionMode>
                    size="compact"
                    align="start"
                    ariaLabel={t("peerStrip.peerPermissionModeAria")}
                    value={typeof customMode === "string" ? customMode : "accept_edits"}
                    options={peerModeOptions}
                    triggerClassName="h-[25px] bg-surface-recessed text-[11px]"
                    menuClassName="min-w-[152px]"
                    onChange={(mode) => setCustomMode(mode)}
                  />
                  {canWorktree && (
                    <label className="text-ink-tertiary inline-flex cursor-pointer items-center gap-1.5 text-[11px] select-none">
                      <Checkbox
                        size="sm"
                        checked={customWorktree}
                        onCheckedChange={setCustomWorktree}
                      />
                      <span>{t("peerStrip.worktree")}</span>
                    </label>
                  )}
                </div>
                <Button
                  type="button"
                  size="xs"
                  disabled={!customPrompt.trim() || spawning}
                  onClick={() => void launchCustomPeer()}
                  className="h-[26px] gap-1 px-2.5 text-[13px]"
                >
                  {spawning ? (
                    <Loader2 className="size-[12px] animate-spin" />
                  ) : (
                    <Plus className="size-[12px]" />
                  )}
                  <span>{t("common.start")}</span>
                </Button>
              </div>
            </div>
          )}
        </div>
      )}

      {/* Mode 2: Workspace Management (Rename, Move Thread, Create Group, Ungroup) */}
      {activePanel === "manage" && model.workspace && (
        <div className="flex flex-col gap-2.5 p-2.5">
          <div className="flex items-center justify-between px-0.5">
            <span className="text-ink-tertiary text-[11px] font-medium">
              {t("peerStrip.currentGroup")}
            </span>
            <button
              type="button"
              onClick={() => setActivePanel("list")}
              className="text-ink-tertiary hover:text-ink-primary cursor-pointer text-[11px]"
            >
              {t("common.cancel")}
            </button>
          </div>
          <div className="flex items-center gap-1.5">
            <Input
              value={wsRenameDraft}
              onChange={(e) => setWsRenameDraft(e.target.value)}
              {...ime.compositionProps}
              onKeyDown={(e) => {
                if (ime.shouldIgnoreKeyDown(e)) return;
                if (e.key === "Enter") {
                  e.preventDefault();
                  void handleRenameWorkspace();
                }
              }}
              placeholder={t("peerStrip.groupNameInputPlaceholder")}
              className="h-[26px] flex-1 rounded-[6px] px-2 text-[13px]"
            />
            <Button
              type="button"
              size="xs"
              disabled={!wsRenameDraft.trim() || wsRenameDraft.trim() === model.workspace.title}
              onClick={() => void handleRenameWorkspace()}
              className="h-[26px] shrink-0 px-2 text-[13px]"
            >
              {t("peerStrip.save")}
            </Button>
          </div>

          {activeMember && otherWorkspaces.length > 0 && (
            <div className="border-border-subtle flex flex-col gap-1 border-t pt-2">
              <div className="text-ink-tertiary px-0.5 text-[11px] font-medium">
                {t("peerStrip.moveThreadTo")}
              </div>
              <div className="flex max-h-32 flex-col gap-0.5 orbit-native-scroll overflow-y-auto">
                {otherWorkspaces.map((ws) => (
                  <button
                    key={ws.workspace_id}
                    type="button"
                    onClick={() => {
                      void orbitActions.moveAgentToWorkspace(
                        model.hostId,
                        activeMember.agent.agent_id,
                        ws.workspace_id,
                      );
                      onClose();
                    }}
                    className="text-ink-secondary hover:bg-accent hover:text-ink-primary flex w-full cursor-pointer items-center justify-between gap-2 rounded-md px-2 py-1 text-left text-[13px] transition-colors"
                  >
                    <span className="flex min-w-0 items-center gap-1.5">
                      <Layers className="text-ink-muted size-[12px] shrink-0" />
                      <span className="truncate">{ws.title}</span>
                    </span>
                  </button>
                ))}
              </div>
            </div>
          )}

          {activeMember && (
            <div className="border-border-subtle flex flex-col gap-1.5 border-t pt-2">
              <div className="text-ink-tertiary flex items-center gap-1 text-[11px] font-medium">
                <FolderPlus className="size-[11.5px]" />
                <span>{t("peerStrip.newGroup")}</span>
              </div>
              <div className="flex items-center gap-1.5">
                <Input
                  value={newWsTitle}
                  onChange={(e) => setNewWsTitle(e.target.value)}
                  {...ime.compositionProps}
                  onKeyDown={(e) => {
                    if (ime.shouldIgnoreKeyDown(e)) return;
                    if (e.key === "Enter") {
                      e.preventDefault();
                      void handleCreateAndMoveGroup();
                    }
                  }}
                  placeholder={t("peerStrip.groupNamePlaceholder")}
                  className="h-[26px] flex-1 rounded-[6px] px-2 text-[13px]"
                />
                <Button
                  type="button"
                  size="xs"
                  disabled={!newWsTitle.trim()}
                  onClick={() => void handleCreateAndMoveGroup()}
                  className="h-[26px] shrink-0 px-2 text-[13px]"
                >
                  {t("peerStrip.create")}
                </Button>
              </div>
            </div>
          )}

          {model.isCurated && activeMember && (
            <div className="border-border-subtle border-t pt-1.5">
              <button
                type="button"
                onClick={() => {
                  void orbitActions.moveAgentToWorkspace(
                    model.hostId,
                    activeMember.agent.agent_id,
                    null,
                    { makeUnclassified: true },
                  );
                  onClose();
                }}
                className="text-ink-tertiary hover:bg-accent hover:text-ink-primary flex w-full cursor-pointer items-center gap-1.5 rounded-md px-2 py-1 text-left text-[13px] transition-colors"
              >
                <X className="size-[12.5px]" />
                <span>{t("peerStrip.removeFromGroup")}</span>
              </button>
            </div>
          )}
        </div>
      )}

      {/* Mode 3 (Default): Filterable 2-Line Semantic Session Directory */}
      {activePanel === "list" && (
        <>
          {showFilter && (
            <div className="border-border-subtle/75 shrink-0 border-b px-2.5 py-2">
              <div className="bg-surface-recessed focus-within:border-border-strong focus-within:bg-surface-raised flex h-[28px] items-center gap-2 rounded-[7px] border border-transparent px-2 transition-colors">
                <Search className="text-ink-faint size-[13px] shrink-0 stroke-[1.85]" />
                <input
                  ref={filterInputRef}
                  type="text"
                  value={query}
                  onChange={(e) => setQuery(e.target.value)}
                  {...ime.compositionProps}
                  placeholder={t("nav.filterSessionsPlaceholder")}
                  aria-label={t("nav.filterSessionsPlaceholder")}
                  className="text-ink-primary placeholder:text-ink-faint min-w-0 flex-1 bg-transparent text-[12.5px] select-text focus:outline-none"
                />
                {query.length > 0 && (
                  <button
                    type="button"
                    aria-label={t("sidebar.clearThreadFilter")}
                    onClick={() => setQuery("")}
                    className="text-ink-muted hover:text-ink-primary inline-flex size-[18px] shrink-0 cursor-pointer items-center justify-center rounded-full"
                  >
                    <X className="size-[11px]" />
                  </button>
                )}
              </div>
            </div>
          )}

          <ScrollArea
            className="min-h-0 flex-1"
            viewportClassName="max-h-[340px] overscroll-contain p-1.5"
          >
            {filteredEntries.length === 0 ? (
              <div className="text-ink-muted px-2 py-4 text-center text-[12.5px]">
                {query.trim() ? t("nav.noMatchingSessions") : t("sidebar.emptyGroup")}
              </div>
            ) : (
              <div className="flex flex-col gap-0.5" role="listbox" aria-label={t("nav.workspaceDirectory")}>
                {filteredEntries.map(({ member, indices }, idx) => {
                  const ag = member.agent;
                  const isSelected =
                    workspacePanel === "conversation" &&
                    !isDraftNewSession &&
                    selectedHostId === member.hostId &&
                    selectedAgentId === ag.agent_id;
                  const isFocused = idx === focusedIdx;
                  const isEditingTitle = editingTitleId === ag.agent_id;
                  const isEditingHandle = editingHandleId === ag.agent_id;
                  const semanticHandle =
                    ag.handle && !isGenericHarnessHandle(ag.handle)
                      ? ag.handle.replace(/^@+/, "")
                      : null;

                  const secondary = resolveSessionSecondaryLine({
                    agent: ag,
                    effectiveTitle: member.effectiveTitle,
                    signal: member.signal,
                    pendingPermissionTitle: member.pendingPermissionTitle,
                    waitingApprovalLabel: t("sidebar.waitingForApproval"),
                    runningFallbackLabel: t("stage.working"),
                    errorFallbackLabel: t("sidebar.error"),
                    timerFallbackLabel: t("sidebar.timerArmed"),
                    remoteHostName,
                  });

                  const rowTooltip = buildSessionTooltip({
                    title: member.effectiveTitle,
                    providerLabel: formatProviderShortLabel(ag.provider),
                    modelLabel: ag.model ?? null,
                    handle: semanticHandle,
                    summary: ag.task_summary ?? null,
                    secondaryHint: isSelected
                      ? t("nav.doubleClickToRenameSession")
                      : t("peerStrip.clickToSwitchOrSplit", { mod: isMac ? "⌘" : "Ctrl" }),
                  });

                  return (
                    <div
                      key={ag.agent_id}
                      data-slot="workspace-directory-row"
                      ref={(el) => {
                        if (el) rowRefs.current.set(ag.agent_id, el);
                        else rowRefs.current.delete(ag.agent_id);
                      }}
                      role="option"
                      aria-selected={isSelected}
                      onMouseEnter={() => setFocusedIdx(idx)}
                      className={cn(
                        "group/dirrow relative flex min-h-[44px] items-center rounded-[8px] px-2 py-1.5 transition-colors",
                        isEditingTitle ? "gap-[2px]" : "gap-2",
                        member.signal === "awaiting_permission"
                          ? "bg-signal-warning-bg/65 hover:bg-signal-warning-bg"
                          : isSelected
                            ? "bg-accent"
                            : isFocused
                              ? "bg-accent/70"
                              : "hover:bg-accent/55",
                      )}
                    >
                      <span className="mt-[2px] inline-flex size-[16px] shrink-0 items-center justify-center self-start">
                        <DirectorySignalGlyph
                          signal={member.signal}
                          provider={ag.provider}
                          isSelected={isSelected}
                        />
                      </span>

                      {isEditingTitle ? (
                        <div className="flex min-w-0 flex-1 items-center gap-1">
                          <InlineRenameInput
                            ref={renameInputRef}
                            value={titleDraft}
                            onChange={(e) => setTitleDraft(e.target.value)}
                            onBlur={() => commitTitleRename(member)}
                            {...ime.compositionProps}
                            onKeyDown={(e) => {
                              e.stopPropagation();
                              if (ime.shouldIgnoreKeyDown(e)) return;
                              if (e.key === "Enter") {
                                e.preventDefault();
                                commitTitleRename(member);
                              } else if (e.key === "Escape") {
                                e.preventDefault();
                                setEditingTitleId(null);
                              }
                            }}
                            size="row"
                            surface="base"
                            className={cn(
                              "h-[24px] leading-[22px]",
                              isSelected || member.isUnread ? "font-medium" : "font-normal",
                            )}
                          />
                          {member.isCustomTitle && (
                            <SimpleTooltip label={t("nav.resetAutoTitle")}>
                              <button
                                type="button"
                                aria-label={t("nav.resetAutoTitle")}
                                onMouseDown={(e) => e.preventDefault()}
                                onClick={() => {
                                  orbitActions.renameThread(member.hostId, ag.agent_id, "", {
                                    resetToAuto: true,
                                  });
                                  setEditingTitleId(null);
                                }}
                                className="text-ink-muted hover:text-ink-primary hover:bg-accent inline-flex size-[22px] shrink-0 cursor-pointer items-center justify-center rounded-[5px]"
                              >
                                <RotateCcw className="size-[12px]" />
                              </button>
                            </SimpleTooltip>
                          )}
                        </div>
                      ) : isEditingHandle ? (
                        <div className="flex min-w-0 flex-1 items-center gap-1">
                          <span className="text-ink-faint text-[12px]">@</span>
                          <InlineRenameInput
                            ref={handleInputRef}
                            value={handleDraft}
                            onChange={(e) => setHandleDraft(e.target.value)}
                            onBlur={() => commitHandleRename(member)}
                            {...ime.compositionProps}
                            placeholder={t("nav.handlePlaceholder")}
                            onKeyDown={(e) => {
                              e.stopPropagation();
                              if (ime.shouldIgnoreKeyDown(e)) return;
                              if (e.key === "Enter") {
                                e.preventDefault();
                                commitHandleRename(member);
                              } else if (e.key === "Escape") {
                                e.preventDefault();
                                setEditingHandleId(null);
                              }
                            }}
                            size="row"
                            surface="base"
                            className="h-[24px] leading-[22px]"
                          />
                        </div>
                      ) : (
                        <>
                          <button
                            type="button"
                            title={rowTooltip}
                            onClick={(e) => {
                              if (e.metaKey || e.ctrlKey) {
                                orbitActions.openPeerSplitTab(
                                  member.hostId,
                                  ag.agent_id,
                                  member.effectiveTitle,
                                );
                              } else {
                                orbitActions.selectAgent(member.hostId, ag.agent_id);
                              }
                              onClose();
                            }}
                            className="flex min-w-0 flex-1 cursor-pointer flex-col gap-0.5 text-left outline-none"
                          >
                            {/* Line 1: Stable Semantic Title + Optional @handle */}
                            <span className="flex min-w-0 items-baseline gap-1.5">
                              <span
                                className={cn(
                                  "min-w-0 truncate text-[13px] leading-[18px]",
                                  isSelected || member.isUnread
                                    ? "text-ink-primary font-medium"
                                    : "text-ink-primary/90 font-normal",
                                )}
                              >
                                <HighlightedTitle text={member.effectiveTitle} indices={indices} />
                              </span>
                              {semanticHandle &&
                                semanticHandle.toLowerCase() !==
                                  member.effectiveTitle.trim().toLowerCase() && (
                                  <span className="text-ink-faint shrink-0 font-mono text-[11px] leading-none">
                                    @{semanticHandle}
                                  </span>
                                )}
                            </span>

                            {/* Line 2: Actionable progress / task_summary / branch */}
                            {(secondary.text || ag.worktree_branch) && (
                              <span className="flex min-w-0 items-center gap-1.5 text-[11px] leading-[15px]">
                                {secondary.text && (
                                  <span
                                    className={cn(
                                      "min-w-0 flex-1 truncate",
                                      secondary.tone === "warning"
                                        ? "text-signal-warning font-medium"
                                        : secondary.tone === "danger"
                                          ? "text-signal-danger"
                                          : "text-ink-tertiary",
                                    )}
                                  >
                                    {secondary.text}
                                  </span>
                                )}
                                {ag.worktree_branch && secondary.text !== ag.worktree_branch && (
                                  <span className="text-ink-faint inline-flex max-w-[96px] shrink-0 items-center gap-0.5 truncate font-mono text-[10.5px]">
                                    <GitBranch className="size-[9.5px] shrink-0" />
                                    <span className="truncate">{ag.worktree_branch}</span>
                                  </span>
                                )}
                              </span>
                            )}
                          </button>

                          {/* Right slot: Resting relative time / check crossfades to inline Rename + Split + @handle */}
                          <div className="grid shrink-0 items-center justify-items-end self-start pt-[2px]">
                            <div className="col-start-1 row-start-1 flex items-center gap-1 transition-opacity duration-150 group-hover/dirrow:pointer-events-none group-hover/dirrow:opacity-0 group-focus-within/dirrow:pointer-events-none group-focus-within/dirrow:opacity-0">
                              {isSelected ? (
                                <Check className="text-ink-primary size-[13px] stroke-[2]" />
                              ) : (
                                <SidebarRelativeTime
                                  rfc3339={ag.updated_at_rfc3339}
                                  className="text-ink-faint text-[11px] leading-none tabular-nums"
                                />
                              )}
                            </div>

                            <div className="pointer-events-none col-start-1 row-start-1 flex items-center gap-0.5 opacity-0 transition-opacity duration-150 group-hover/dirrow:pointer-events-auto group-hover/dirrow:opacity-100 group-focus-within/dirrow:pointer-events-auto group-focus-within/dirrow:opacity-100">
                              <SimpleTooltip label={t("common.rename")}>
                                <IconButton
                                  size="xs"
                                  aria-label={t("common.rename")}
                                  onClick={(e) => {
                                    e.stopPropagation();
                                    setTitleDraft(member.effectiveTitle);
                                    setEditingTitleId(ag.agent_id);
                                  }}
                                >
                                  <Pencil className="size-[11.5px]" />
                                </IconButton>
                              </SimpleTooltip>

                              <SimpleTooltip label={t("nav.editHandle")}>
                                <IconButton
                                  size="xs"
                                  aria-label={t("nav.editHandle")}
                                  onClick={(e) => {
                                    e.stopPropagation();
                                    setHandleDraft(semanticHandle ?? "");
                                    setEditingHandleId(ag.agent_id);
                                  }}
                                >
                                  <AtSign className="size-[11.5px]" />
                                </IconButton>
                              </SimpleTooltip>

                              {!isSelected && (
                                <SimpleTooltip
                                  label={t("peerStrip.openSideBySide", {
                                    label: member.effectiveTitle,
                                  })}
                                >
                                  <IconButton
                                    size="xs"
                                    aria-label={t("peerStrip.openSideBySide", {
                                      label: member.effectiveTitle,
                                    })}
                                    onClick={(e) => {
                                      e.stopPropagation();
                                      orbitActions.openPeerSplitTab(
                                        member.hostId,
                                        ag.agent_id,
                                        member.effectiveTitle,
                                      );
                                      onClose();
                                    }}
                                  >
                                    <Columns2 className="size-[11.5px]" />
                                  </IconButton>
                                </SimpleTooltip>
                              )}

                              <SimpleTooltip label={t("sidebar.archiveConversation")}>
                                <IconButton
                                  size="xs"
                                  data-slot="workspace-directory-archive"
                                  aria-label={`${t("sidebar.archiveConversation")}: ${member.effectiveTitle}`}
                                  onClick={(e) => {
                                    e.stopPropagation();
                                    const wasLast = model.members.length <= 1;
                                    orbitActions.archiveThread(member.hostId, ag.agent_id);
                                    if (wasLast) onClose();
                                  }}
                                >
                                  <Archive className="size-[11.5px]" />
                                </IconButton>
                              </SimpleTooltip>
                            </div>
                          </div>
                        </>
                      )}
                    </div>
                  );
                })}
              </div>
            )}
          </ScrollArea>

          {/* Other Curated Workspaces in the Same Project (Quick Cross-Workspace Switch) */}
          {!compact && otherWorkspaces.length > 0 && !query.trim() && (
            <div className="border-border-subtle flex shrink-0 flex-col gap-0.5 border-t px-1.5 py-1.5">
              <div className="text-ink-faint px-2 py-0.5 text-[11px] font-medium">
                {t("nav.otherWorkspaces")}
              </div>
              {otherWorkspaces.slice(0, 4).map((ws) => {
                const wsAgents = (hostDetail?.agents ?? []).filter(
                  (a) =>
                    a.workspace_id === ws.workspace_id &&
                    !a.archived_at_rfc3339 &&
                    !a.background &&
                    !a.parent_agent_id,
                );
                const hasAwaiting = wsAgents.some((a) => a.is_awaiting_permission);
                const hasRunning = wsAgents.some((a) => a.is_running || a.has_running_subagents);
                return (
                  <button
                    key={ws.workspace_id}
                    type="button"
                    onClick={() => {
                      orbitActions.openWorkspacePrimarySession(
                        model.hostId,
                        ws.workspace_id,
                        ws.cwd,
                      );
                      onClose();
                    }}
                    className="text-ink-secondary hover:bg-accent hover:text-ink-primary flex h-[28px] w-full cursor-pointer items-center justify-between gap-2 rounded-[7px] px-2 text-left text-[12.5px] transition-colors"
                  >
                    <span className="flex min-w-0 items-center gap-2">
                      <Layers className="text-ink-muted size-[12.5px] shrink-0" />
                      <span className="truncate">{ws.title}</span>
                    </span>
                    <span className="flex shrink-0 items-center gap-1.5">
                      {hasAwaiting && (
                        <span className="bg-signal-warning size-[5.5px] rounded-full" />
                      )}
                      {!hasAwaiting && hasRunning && (
                        <OrbitSpinner size={10} className="text-ink-secondary" />
                      )}
                      <span className="text-ink-faint font-mono text-[11px] tabular-nums">
                        {wsAgents.length}
                      </span>
                    </span>
                  </button>
                );
              })}
            </div>
          )}
        </>
      )}
    </div>
  );
});
