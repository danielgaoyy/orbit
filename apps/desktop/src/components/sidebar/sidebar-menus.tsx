import { copyTextToClipboard } from "@/lib/clipboard";
import {
  Archive,
  ArrowLeftRight,
  Check,
  CheckCircle2,
  Circle,
  Columns2,
  Copy,
  Download,
  FileText,
  FolderInput,
  FolderOpen,
  FolderPlus,
  GitBranch,
  GitFork,
  GitMerge,
  Hash,
  Inbox,
  Layers,
  MoreHorizontal,
  Pencil,
  Pin,
  PinOff,
  Plus,
  RefreshCw,
  Sparkles,
  Trash2,
  Unlink,
  UserCircle2,
  UserPlus,
  type LucideIcon,
} from "lucide-react";
import { useMemo, type ReactNode } from "react";
import {
  MULTI_ACCOUNT_PROVIDERS,
  countSignedInAccounts,
  formatAccountDisplayName,
  formatAccountShortLabel,
  getSlotRemainingPercent,
  projectAccountSlotKey,
} from "@/lib/accounts";
import {
  type AgentCardView,
  type HostCardView,
  type ProviderKind,
  formatProviderLabel,
  isWindowsDesktop,
  type SidebarProjectGroupView,
  type SidebarWorkspaceGroupView,
  isAgentBackgroundWaiting,
  isAgentForegroundRunning,
  isRoutedConversationCard,
  isSubagentCard,
  orbitIpc,
  semanticAgentTabLabel,
} from "@/lib/orbit-ipc";
import { isAgentInGitRepo, isLocalHostCard, normalizeProjectPath } from "@/lib/projects";
import { useI18n } from "@/lib/i18n";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuGroup,
  DropdownMenuItem,
  DropdownMenuLabel,
  DropdownMenuSeparator,
  DropdownMenuSub,
  DropdownMenuSubContent,
  DropdownMenuSubTrigger,
} from "@/components/ui/overlays";
import {
  type ArchivedThreadEntry,
  orbitActions,
  threadScopeKey,
  useOrbitSelector,
} from "@/state/orbit-store";

export interface MenuAnchorBox {
  left: number;
  top: number;
  width: number;
  height: number;
}

export interface ActiveConversationMenuState {
  threadKey: string;
  host: HostCardView;
  agent: AgentCardView;
  isPinned: boolean;
  isUnread: boolean;
  anchor: MenuAnchorBox;
}

export interface ActiveProjectMenuState {
  project: SidebarProjectGroupView;
  host: HostCardView;
  anchor: MenuAnchorBox;
}

export interface ActiveWorkspaceMenuState {
  workspace: SidebarWorkspaceGroupView;
  project: SidebarProjectGroupView;
  host: HostCardView;
  anchor: MenuAnchorBox;
}

export interface CreateWorkspaceRequest {
  projectId?: string;
  hostId: string;
  projectRoot: string;
  moveAgentId?: string | null;
}

export interface DeleteConversationTarget {
  host: HostCardView;
  agent: AgentCardView;
  title: string;
}

export function createVirtualMenuAnchor(anchor: MenuAnchorBox) {
  const { left, top, width, height } = anchor;
  return {
    getBoundingClientRect: () => ({
      x: left,
      y: top,
      left,
      top,
      right: left + width,
      bottom: top + height,
      width,
      height,
    }),
  };
}

function AnchoredMenu({
  menuKey,
  anchor,
  onClose,
  children,
}: {
  menuKey: string;
  anchor: MenuAnchorBox;
  onClose: () => void;
  children: ReactNode;
}) {
  const virtualAnchor = useMemo(
    () => createVirtualMenuAnchor(anchor),
    [anchor.left, anchor.top, anchor.width, anchor.height],
  );

  return (
    <DropdownMenu
      key={`${menuKey}:${anchor.left}:${anchor.top}`}
      open
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
    >
      <DropdownMenuContent
        anchor={virtualAnchor}
        positionMethod="fixed"
        disableAnchorTracking
        align="start"
        sideOffset={4}
        finalFocus={false}
      >
        {children}
      </DropdownMenuContent>
    </DropdownMenu>
  );
}

function MenuAction({
  icon: Icon,
  label,
  onSelect,
  destructive = false,
  truncate = false,
}: {
  icon: LucideIcon;
  label: string;
  onSelect: () => void;
  destructive?: boolean;
  truncate?: boolean;
}) {
  return (
    <DropdownMenuItem variant={destructive ? "destructive" : undefined} onSelect={onSelect}>
      <span className={truncate ? "flex min-w-0 items-center gap-2" : "flex items-center gap-2 whitespace-nowrap"}>
        <Icon className={destructive ? "size-[13.5px] stroke-[1.75]" : "text-ink-muted size-[13.5px] stroke-[1.75]"} />
        <span className={truncate ? "truncate" : undefined}>{label}</span>
      </span>
    </DropdownMenuItem>
  );
}

function MenuSubHeader({ icon: Icon, label }: { icon: LucideIcon; label: string }) {
  return (
    <DropdownMenuSubTrigger>
      <span className="flex items-center gap-2 whitespace-nowrap">
        <Icon className="text-ink-muted size-[13.5px] stroke-[1.75]" />
        <span>{label}</span>
      </span>
    </DropdownMenuSubTrigger>
  );
}

/**
 * Single shared Conversation Action/Context Menu for the entire `FleetSidebar`.
 * Replaces mounting N idle `DropdownMenu` roots across every sidebar row.
 */
export function SharedConversationMenu({
  target,
  onClose,
  onStartRename,
  onRequestCreateWorkspace,
  onRequestDelete,
}: {
  target: ActiveConversationMenuState | null;
  onClose: () => void;
  onStartRename: (threadKey: string) => void;
  onRequestCreateWorkspace?: (req: CreateWorkspaceRequest) => void;
  onRequestDelete: (target: DeleteConversationTarget) => void;
}) {
  const { t } = useI18n();
  const hostDetail = useOrbitSelector((s) =>
    target ? (s.hostDetails[target.host.host_id] ?? null) : null,
  );
  const customTitle = useOrbitSelector((s) =>
    target ? s.threadCustomTitles[target.threadKey] : undefined,
  );
  const sidebarView = useOrbitSelector((s) => s.sidebarView);
  if (!target) return null;
  const { threadKey, host, agent, isPinned, isUnread, anchor } = target;
  const effectiveTitle = customTitle || agent.title;
  const isForegroundRunning = isAgentForegroundRunning(agent);
  const activeWs = hostDetail?.workspaces.find((w) => w.workspace_id === agent.workspace_id);
  const isCuratedWs = Boolean(activeWs?.is_curated);
  const projectRoot = activeWs?.project_root || activeWs?.source_cwd || activeWs?.cwd || agent.cwd;
  const normRoot = normalizeProjectPath(projectRoot);
  const isGitRepo = isAgentInGitRepo(host.host_id, agent, hostDetail, sidebarView);
  const otherWorkspaces = (hostDetail?.workspaces ?? [])
    .filter((w) => {
      if (!w.is_curated || w.workspace_id === agent.workspace_id || w.archived_at || w.background) {
        return false;
      }
      const wRoot = normalizeProjectPath(w.project_root || w.source_cwd || w.cwd);
      const wCwd = normalizeProjectPath(w.cwd);
      return (
        wRoot === normRoot ||
        wCwd === normRoot ||
        wRoot.startsWith(`${normRoot}/`) ||
        normRoot.startsWith(`${wRoot}/`)
      );
    })
    .slice(0, 8);
  const availableProviders =
    hostDetail?.host.available_providers.length
      ? hostDetail.host.available_providers
      : [agent.provider];
  const directProviders = availableProviders.filter((p) => p !== "acp");
  const altProvider =
    directProviders.find((p) => p !== agent.provider) ??
    (agent.provider !== "acp" ? agent.provider : (directProviders[0] ?? "claude_code"));
  const tabLabel = semanticAgentTabLabel(agent);

  return (
    <AnchoredMenu menuKey={threadKey} anchor={anchor} onClose={onClose}>
      <DropdownMenuGroup>
        <MenuAction
          icon={Pencil}
          label={t("common.rename")}
          onSelect={() => {
            onClose();
            window.requestAnimationFrame(() => onStartRename(threadKey));
          }}
        />
        <MenuAction
          icon={isPinned ? PinOff : Pin}
          label={isPinned ? t("sidebar.unpin") : t("sidebar.pin")}
          onSelect={() => orbitActions.togglePinThread(host.host_id, agent.agent_id)}
        />
        {!isForegroundRunning && (
          <MenuAction
            icon={isUnread ? CheckCircle2 : Circle}
            label={isUnread ? t("sidebar.markRead") : t("sidebar.markUnread")}
            onSelect={() =>
              isUnread
                ? orbitActions.markThreadRead(host.host_id, agent.agent_id)
                : orbitActions.markThreadUnread(host.host_id, agent.agent_id)
            }
          />
        )}
      </DropdownMenuGroup>

      <DropdownMenuSeparator />

      <DropdownMenuGroup>
        <MenuAction
          icon={Columns2}
          label={t("sidebar.openSplit")}
          onSelect={() => orbitActions.openPeerSplitTab(host.host_id, agent.agent_id, tabLabel)}
        />

        {isGitRepo ? (
          <DropdownMenuSub>
            <MenuSubHeader icon={GitFork} label={t("sidebar.fork")} />
            <DropdownMenuSubContent>
              <DropdownMenuGroup>
                <MenuAction
                  icon={GitFork}
                  label={t("sidebar.forkHere")}
                  onSelect={() => void orbitActions.forkAgent({ hostId: host.host_id, sourceAgentId: agent.agent_id })}
                />
                <MenuAction
                  icon={GitBranch}
                  label={t("sidebar.forkInNewWorktree")}
                  onSelect={() =>
                    void orbitActions.forkAgent({ hostId: host.host_id, sourceAgentId: agent.agent_id, worktree: true })
                  }
                />
              </DropdownMenuGroup>
            </DropdownMenuSubContent>
          </DropdownMenuSub>
        ) : (
          <MenuAction
            icon={GitFork}
            label={t("sidebar.fork")}
            onSelect={() => void orbitActions.forkAgent({ hostId: host.host_id, sourceAgentId: agent.agent_id })}
          />
        )}

        {activeWs?.is_worktree && (
          <MenuAction
            icon={ArrowLeftRight}
            label={t("topbar.applyToLocal")}
            onSelect={() => {
              onClose();
              orbitActions.openWorktreeHandoffDialog({
                hostId: host.host_id,
                workspaceId: activeWs.workspace_id,
                direction: "worktree_to_local",
                defaultMode: "apply",
                sourceCwd: activeWs.cwd,
              });
            }}
          />
        )}

        <DropdownMenuSub>
          <MenuSubHeader icon={Layers} label={t("sidebar.group")} />
          <DropdownMenuSubContent>
            {otherWorkspaces.length > 0 && (
              <>
                <DropdownMenuGroup>
                  <DropdownMenuLabel>{t("sidebar.moveTo")}</DropdownMenuLabel>
                  {otherWorkspaces.map((ws) => (
                    <MenuAction
                      key={ws.workspace_id}
                      icon={FolderInput}
                      label={ws.title}
                      truncate
                      onSelect={() =>
                        void orbitActions.moveAgentToWorkspace(host.host_id, agent.agent_id, ws.workspace_id)
                      }
                    />
                  ))}
                </DropdownMenuGroup>
                <DropdownMenuSeparator />
              </>
            )}

            <DropdownMenuGroup>
              {onRequestCreateWorkspace && (
                <MenuAction
                  icon={FolderPlus}
                  label={t("sidebar.newGroup")}
                  onSelect={() => {
                    onClose();
                    onRequestCreateWorkspace({ hostId: host.host_id, projectRoot, moveAgentId: agent.agent_id });
                  }}
                />
              )}
              {!isCuratedWs && (
                <MenuAction
                  icon={Sparkles}
                  label={t("sidebar.assignAutomatically")}
                  onSelect={() =>
                    void orbitActions.organizeProjectWorkspaces(host.host_id, projectRoot, [agent.agent_id], true)
                  }
                />
              )}
              {isCuratedWs && (
                <MenuAction
                  icon={FileText}
                  label={t("sidebar.groupNotes")}
                  onSelect={() =>
                    orbitActions.openWorkspaceBoardTab(host.host_id, agent.workspace_id, activeWs?.title)
                  }
                />
              )}
            </DropdownMenuGroup>

            {isCuratedWs && (
              <>
                <DropdownMenuSeparator />
                <DropdownMenuGroup>
                  <MenuAction
                    icon={Inbox}
                    label={t("sidebar.removeFromGroup")}
                    onSelect={() =>
                      void orbitActions.moveAgentToWorkspace(host.host_id, agent.agent_id, null, {
                        makeUnclassified: true,
                      })
                    }
                  />
                </DropdownMenuGroup>
              </>
            )}
          </DropdownMenuSubContent>
        </DropdownMenuSub>

        <DropdownMenuSub>
          <MenuSubHeader icon={MoreHorizontal} label={t("common.more")} />
          <DropdownMenuSubContent>
            <DropdownMenuGroup>
              <MenuAction
                icon={UserPlus}
                label={t("sidebar.addReviewer")}
                onSelect={() =>
                  void orbitActions.spawnWorkspacePeer(
                    {
                      host_id: host.host_id,
                      workspace_id: agent.workspace_id,
                      cwd: agent.cwd,
                      provider: altProvider,
                      mode: "plan",
                      handle: "reviewer",
                      initial_prompt: `Join this group alongside @${tabLabel}. Read BOARD.md and inspect recent changes to provide a concise code review.`,
                    },
                    { openInSplit: true },
                  )
                }
              />
              <MenuAction
                icon={Sparkles}
                label={t("topbar.summarize")}
                onSelect={() => void orbitActions.summarizeAgent(host.host_id, agent.agent_id)}
              />
            </DropdownMenuGroup>

            <DropdownMenuSeparator />

            <DropdownMenuGroup>
              <MenuAction
                icon={Download}
                label={t("topbar.export")}
                onSelect={() => {
                  onClose();
                  orbitActions.openExportDialog(host.host_id, agent.agent_id);
                }}
              />
              <MenuAction
                icon={Copy}
                label={t("topbar.copyTranscript")}
                onSelect={() => void orbitActions.copyThread(host.host_id, agent.agent_id)}
              />
              <MenuAction
                icon={Hash}
                label={t("sidebar.copyId")}
                onSelect={() =>
                  void copyTextToClipboard(agent.agent_id, () => orbitActions.showToast(t("sidebar.copiedId", { id: agent.agent_id })))
                }
              />
            </DropdownMenuGroup>
          </DropdownMenuSubContent>
        </DropdownMenuSub>
      </DropdownMenuGroup>

      <DropdownMenuSeparator />

      <DropdownMenuGroup>
        {isSubagentCard(agent) && (
          <MenuAction
            icon={Unlink}
            label={t("sidebar.detach")}
            onSelect={() => void orbitActions.detachAgent(host.host_id, agent.agent_id)}
          />
        )}
        {isRoutedConversationCard(agent) && !isForegroundRunning && (
          <MenuAction
            icon={Inbox}
            label={t("sidebar.reclaimConversation")}
            onSelect={() =>
              void orbitActions.harvestConversation(host.host_id, agent.agent_id, {
                appendToWorkspaceBoard: isCuratedWs,
              })
            }
          />
        )}
        <MenuAction
          icon={Archive}
          label={t("common.archive")}
          onSelect={() => orbitActions.archiveThread(host.host_id, agent.agent_id)}
        />
        <MenuAction
          icon={Trash2}
          label={t("common.delete")}
          destructive
          onSelect={() => {
            onClose();
            onRequestDelete({ host, agent, title: effectiveTitle });
          }}
        />
      </DropdownMenuGroup>
    </AnchoredMenu>
  );
}

/**
 * Single shared Project Options Menu for the entire `FleetSidebar`.
 */
export function SharedProjectMenu({
  target,
  isMac,
  onClose,
  onStartRenameProject,
  onRequestDelete,
  onRequestCreateWorkspace,
}: {
  target: ActiveProjectMenuState | null;
  isMac: boolean;
  onClose: () => void;
  onStartRenameProject: (project: SidebarProjectGroupView) => void;
  onRequestDelete: (project: SidebarProjectGroupView) => void;
  onRequestCreateWorkspace?: (req: CreateWorkspaceRequest) => void;
}) {
  const { t } = useI18n();
  const hostAccountSlots = useOrbitSelector((s) =>
    target ? (s.hostDetails[target.host.host_id]?.account_slots ?? null) : null,
  );
  const hostQuotas = useOrbitSelector((s) =>
    target ? (s.hostDetails[target.host.host_id]?.quotas ?? null) : null,
  );
  const projectAccountSlots = useOrbitSelector((s) => s.projectAccountSlots);
  if (!target) return null;
  const { project: proj, host, anchor } = target;
  const isLocal = isLocalHostCard(host);
  const isDisconnected = host.connection_state === "disconnected";
  const canAutoGroup =
    (proj.unclassified_conversations ?? proj.conversations).filter(
      (c) => !c.agent.background && !c.agent.archived_at_rfc3339,
    ).length >= 2;
  const multiAccountProviders: ProviderKind[] = hostAccountSlots
    ? MULTI_ACCOUNT_PROVIDERS.filter((p) => countSignedInAccounts(hostAccountSlots, p) >= 2)
    : [];

  const renderProviderAccountItems = (prov: ProviderKind) => {
    const slots = (hostAccountSlots ?? []).filter(
      (s) => s.provider === prov && s.auth_state !== "unauthenticated" && s.auth_state !== "auth_required",
    );
    const quotas = hostQuotas ?? [];
    const pinKey = projectAccountSlotKey(proj.host_id, proj.primary_cwd, prov);
    const pinnedSlotId = pinKey ? (projectAccountSlots[pinKey] ?? null) : null;
    const providerLabel = formatProviderLabel(prov);
    const defaultLabel = t("accounts.defaultLabel");
    return (
      <>
        <DropdownMenuItem
          onSelect={() => {
            orbitActions.setProjectAccountSlot(proj.host_id, proj.primary_cwd, prov, null);
            orbitActions.showToast(t("accounts.projectPinClearedToast", { provider: providerLabel }));
          }}
        >
          <span className="flex w-full items-center justify-between gap-3">
            <span className="flex items-center gap-2 whitespace-nowrap">
              <Sparkles className="text-ink-muted size-[13px]" />
              <span>{t("accounts.projectUseHostPolicy")}</span>
            </span>
            {!pinnedSlotId && <Check className="text-ink-primary size-[13px] shrink-0" />}
          </span>
        </DropdownMenuItem>
        <DropdownMenuSeparator />
        {slots.map((slot) => {
          const displayName = formatAccountDisplayName(slot, defaultLabel);
          const rem = getSlotRemainingPercent(slot, quotas, { preferWeekly: true });
          const isSelected = pinnedSlotId === slot.slot_id;
          return (
            <DropdownMenuItem
              key={slot.slot_id}
              onSelect={() => {
                orbitActions.setProjectAccountSlot(proj.host_id, proj.primary_cwd, prov, slot.slot_id);
                orbitActions.showToast(
                  t("accounts.projectPinnedToast", { provider: providerLabel, label: displayName }),
                );
              }}
            >
              <span className="flex w-full min-w-0 items-center justify-between gap-3">
                <span className="truncate">{displayName}</span>
                <span className="flex shrink-0 items-center gap-1.5">
                  {rem !== null && (
                    <span className="text-ink-muted font-mono text-[11px] tabular-nums">
                      {rem}%
                    </span>
                  )}
                  {isSelected && <Check className="text-ink-primary size-[13px]" />}
                </span>
              </span>
            </DropdownMenuItem>
          );
        })}
      </>
    );
  };

  return (
    <AnchoredMenu menuKey={proj.id} anchor={anchor} onClose={onClose}>
      <DropdownMenuGroup>
        <MenuAction
          icon={Pencil}
          label={t("common.rename")}
          onSelect={() => {
            onClose();
            window.requestAnimationFrame(() => onStartRenameProject(proj));
          }}
        />
        {isLocal && (
          <MenuAction
            icon={FolderOpen}
            label={
              isMac
                ? t("sidebar.revealInFinder")
                : isWindowsDesktop()
                  ? t("sidebar.revealInExplorer")
                  : t("sidebar.openFolder")
            }
            onSelect={() => void orbitIpc.openInEditor("file_manager", proj.primary_cwd, null)}
          />
        )}
        <MenuAction
          icon={Copy}
          label={t("sidebar.copyPath")}
          onSelect={() => {
            void copyTextToClipboard(proj.primary_cwd, () => orbitActions.showToast(t("sidebar.copiedProjectPath")));
          }}
        />
        {!isLocal && isDisconnected && (
          <MenuAction
            icon={RefreshCw}
            label={t("banner.reconnect")}
            onSelect={() => {
              void orbitIpc.connectHost(host.host_id);
              void orbitIpc.refreshHost(host.host_id);
            }}
          />
        )}
      </DropdownMenuGroup>

      {multiAccountProviders.length > 0 && (
        <>
          <DropdownMenuSeparator />
          <DropdownMenuGroup>
            <DropdownMenuSub>
              <MenuSubHeader icon={UserCircle2} label={t("accounts.projectDefaultMenu")} />
              <DropdownMenuSubContent>
                {multiAccountProviders.length === 1
                  ? renderProviderAccountItems(multiAccountProviders[0])
                  : multiAccountProviders.map((prov) => {
                      const pinKey = projectAccountSlotKey(proj.host_id, proj.primary_cwd, prov);
                      const pinnedId = pinKey ? (projectAccountSlots[pinKey] ?? null) : null;
                      const pinnedSlot = pinnedId
                        ? (hostAccountSlots ?? []).find(
                            (s) => s.provider === prov && s.slot_id === pinnedId,
                          )
                        : null;
                      const shortPin = pinnedSlot
                        ? formatAccountShortLabel(pinnedSlot, t("accounts.defaultLabel"))
                        : null;
                      return (
                        <DropdownMenuSub key={prov}>
                          <DropdownMenuSubTrigger>
                            <span className="flex items-center gap-2 whitespace-nowrap">
                              <span>{formatProviderLabel(prov)}</span>
                              {shortPin && (
                                <span className="text-ink-muted text-[11px]">({shortPin})</span>
                              )}
                            </span>
                          </DropdownMenuSubTrigger>
                          <DropdownMenuSubContent>
                            {renderProviderAccountItems(prov)}
                          </DropdownMenuSubContent>
                        </DropdownMenuSub>
                      );
                    })}
              </DropdownMenuSubContent>
            </DropdownMenuSub>
          </DropdownMenuGroup>
        </>
      )}

      {(onRequestCreateWorkspace || canAutoGroup) && (
        <>
          <DropdownMenuSeparator />
          <DropdownMenuGroup>
            {onRequestCreateWorkspace && (
              <MenuAction
                icon={FolderPlus}
                label={t("sidebar.newThreadGroup")}
                onSelect={() => {
                  onClose();
                  onRequestCreateWorkspace({
                    projectId: proj.id,
                    hostId: proj.host_id,
                    projectRoot: proj.primary_cwd,
                  });
                }}
              />
            )}
            {canAutoGroup && (
              <MenuAction
                icon={Sparkles}
                label={t("sidebar.organizeThreads")}
                onSelect={() =>
                  void orbitActions.organizeProjectWorkspaces(proj.host_id, proj.primary_cwd, [], true)
                }
              />
            )}
          </DropdownMenuGroup>
        </>
      )}

      <DropdownMenuSeparator />

      <DropdownMenuGroup>
        <MenuAction
          icon={Trash2}
          label={t("common.delete")}
          destructive
          onSelect={() => {
            onClose();
            onRequestDelete(proj);
          }}
        />
      </DropdownMenuGroup>
    </AnchoredMenu>
  );
}

function formatConversationDeleteSummary(
  activeCount: number,
  archivedCount: number,
  t: ReturnType<typeof useI18n>["t"],
): string {
  const parts: string[] = [];
  if (activeCount > 0) {
    parts.push(
      activeCount === 1
        ? t("sidebar.deleteProjectActiveOne")
        : t("sidebar.deleteProjectActiveMany", { count: activeCount }),
    );
  }
  if (archivedCount > 0) {
    parts.push(
      archivedCount === 1
        ? t("sidebar.deleteProjectArchivedOne")
        : t("sidebar.deleteProjectArchivedMany", { count: archivedCount }),
    );
  }
  if (parts.length === 2) {
    return t("sidebar.deleteProjectSummaryJoin", { a: parts[0], b: parts[1] });
  }
  return parts[0] ?? "";
}

export function DeleteConversationDialog({
  target,
  onClose,
}: {
  target: DeleteConversationTarget | null;
  onClose: () => void;
}) {
  const { t } = useI18n();

  const isRunning = Boolean(
    target &&
      (isAgentForegroundRunning(target.agent) ||
        isAgentBackgroundWaiting(target.agent) ||
        target.agent.is_awaiting_permission),
  );

  const handleConfirm = async () => {
    if (!target) return;
    try {
      await orbitActions.deleteThreadPermanently(target.host.host_id, target.agent.agent_id);
    } catch (err) {
      orbitActions.showToast(t("sidebar.failedDeleteConversation"));
      throw err;
    }
  };

  return (
    <ConfirmDialog
      open={Boolean(target)}
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      tone="danger"
      title={t("sidebar.deleteConversationTitle")}
      description={t("sidebar.deleteConversationConfirm", { title: target?.title ?? "" })}
      detail={
        <div className="flex flex-col gap-1.5">
          {isRunning && (
            <p className="text-signal-warning">{t("sidebar.deleteConversationRunningWarn")}</p>
          )}
          <p className="text-ink-muted">{t("sidebar.filesOnDiskUntouched")}</p>
        </div>
      }
      confirmLabel={t("common.delete")}
      cancelLabel={t("common.cancel")}
      onConfirm={handleConfirm}
    />
  );
}

export function DeleteProjectDialog({
  project,
  archivedThreads,
  onClose,
}: {
  project: SidebarProjectGroupView | null;
  archivedThreads: Record<string, ArchivedThreadEntry>;
  onClose: () => void;
}) {
  const { t } = useI18n();

  let activeCount = 0;
  let archivedCount = 0;
  let runningCount = 0;
  if (project) {
    for (const { agent } of project.conversations) {
      if (agent.background) continue;
      const isArchived = Boolean(
        agent.archived_at_rfc3339 ||
          archivedThreads[threadScopeKey(project.host_id, agent.agent_id)],
      );
      if (isArchived) {
        archivedCount += 1;
      } else {
        activeCount += 1;
        if (
          isAgentForegroundRunning(agent) ||
          isAgentBackgroundWaiting(agent) ||
          agent.is_awaiting_permission
        ) {
          runningCount += 1;
        }
      }
    }
  }
  const conversationSummary = formatConversationDeleteSummary(activeCount, archivedCount, t);

  const handleConfirm = async () => {
    if (!project) return;
    await orbitActions.deleteProject(project);
  };

  return (
    <ConfirmDialog
      open={Boolean(project)}
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      tone="danger"
      title={t("sidebar.deleteProjectTitle")}
      description={t("sidebar.deleteProjectConfirm", { project: project?.name ?? "" })}
      detail={
        <div className="flex flex-col gap-1.5">
          {conversationSummary && (
            <p className="text-ink-secondary">
              {t("sidebar.deleteProjectSummary", { summary: conversationSummary })}
            </p>
          )}
          {runningCount > 0 && (
            <p className="text-signal-warning">
              {runningCount === 1
                ? t("sidebar.deleteProjectRunningOne")
                : t("sidebar.deleteProjectRunningMany", { count: runningCount })}
            </p>
          )}
          <p className="text-ink-muted">{t("sidebar.filesOnDiskUntouched")}</p>
        </div>
      }
      confirmLabel={t("common.delete")}
      cancelLabel={t("common.cancel")}
      onConfirm={handleConfirm}
    />
  );
}

export type PendingWorkspaceConfirm =
  | {
      kind: "archive_all";
      hostId: string;
      workspaceId: string;
      workspaceTitle: string;
      threadCount: number;
      runningCount: number;
    }
  | {
      kind: "merge";
      hostId: string;
      sourceWorkspaceId: string;
      sourceTitle: string;
      targetWorkspaceId: string;
      targetTitle: string;
      threadCount: number;
    }
  | {
      kind: "delete";
      hostId: string;
      workspaceId: string;
      workspaceTitle: string;
    };

/**
 * Shared Confirmation Dialog for destructive Curated Mission Workspace actions
 * (`Archive all`, `Merge into`, and empty-group `Delete`). Mounted as a sibling
 * to `SharedWorkspaceMenu` in `FleetSidebar` so closing the context menu never
 * unmounts the dialog before confirmation completes.
 */
export function WorkspaceConfirmDialog({
  target,
  onClose,
}: {
  target: PendingWorkspaceConfirm | null;
  onClose: () => void;
}) {
  const { t } = useI18n();

  const confirmTitle = !target
    ? ""
    : target.kind === "archive_all"
      ? t("sidebar.archiveGroupTitle")
      : target.kind === "merge"
        ? t("sidebar.mergeGroupTitle")
        : t("sidebar.deleteGroupTitle");

  const confirmDescription = !target
    ? undefined
    : target.kind === "archive_all"
      ? t("sidebar.archiveGroupConfirm", { title: target.workspaceTitle })
      : target.kind === "merge"
        ? t("sidebar.mergeGroupConfirm", {
            source: target.sourceTitle,
            target: target.targetTitle,
          })
        : t("sidebar.deleteGroupConfirm", { title: target.workspaceTitle });

  const confirmDetail = !target ? undefined : (
    <div className="flex flex-col gap-1.5">
      {target.kind === "archive_all" && target.threadCount > 0 && (
        <p className="text-ink-secondary">
          {target.threadCount === 1
            ? t("sidebar.deleteProjectActiveOne")
            : t("sidebar.deleteProjectActiveMany", { count: target.threadCount })}
        </p>
      )}
      {target.kind === "archive_all" && target.runningCount > 0 && (
        <p className="text-signal-warning">
          {target.runningCount === 1
            ? t("sidebar.deleteProjectRunningOne")
            : t("sidebar.deleteProjectRunningMany", { count: target.runningCount })}
        </p>
      )}
      {target.kind === "merge" && target.threadCount > 0 && (
        <p className="text-ink-secondary">
          {target.threadCount === 1
            ? t("sidebar.deleteProjectActiveOne")
            : t("sidebar.deleteProjectActiveMany", { count: target.threadCount })}
        </p>
      )}
      <p className="text-ink-muted">{t("sidebar.filesOnDiskUntouched")}</p>
    </div>
  );

  const confirmActionLabel = !target
    ? t("common.confirm")
    : target.kind === "archive_all"
      ? t("sidebar.archiveAll")
      : target.kind === "merge"
        ? t("sidebar.mergeInto")
        : t("common.delete");

  return (
    <ConfirmDialog
      open={target !== null}
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      tone="danger"
      title={confirmTitle}
      description={confirmDescription}
      detail={confirmDetail}
      confirmLabel={confirmActionLabel}
      cancelLabel={t("common.cancel")}
      onConfirm={async () => {
        if (!target) return;
        if (target.kind === "archive_all") {
          await orbitActions.archiveWorkspace(
            target.hostId,
            target.workspaceId,
            false,
            { rethrow: true },
          );
        } else if (target.kind === "merge") {
          await orbitActions.mergeWorkspaces(
            target.hostId,
            target.sourceWorkspaceId,
            target.targetWorkspaceId,
          );
        } else {
          await orbitActions.archiveWorkspace(
            target.hostId,
            target.workspaceId,
            true,
            { emptyDelete: true, rethrow: true },
          );
        }
      }}
    />
  );
}

/**
 * Shared Context Menu for Curated Mission Workspaces in `FleetSidebar`.
 */
export function SharedWorkspaceMenu({
  target,
  onClose,
  onStartRenameWorkspace,
  onRequestConfirm,
}: {
  target: ActiveWorkspaceMenuState | null;
  onClose: () => void;
  onStartRenameWorkspace: (workspaceId: string) => void;
  onRequestConfirm: (target: PendingWorkspaceConfirm) => void;
}) {
  const { t } = useI18n();
  const hostDetail = useOrbitSelector((s) =>
    target ? (s.hostDetails[target.project.host_id] ?? null) : null,
  );
  const wsSummary = useOrbitSelector((s) =>
    target
      ? (s.hostDetails[target.project.host_id]?.workspaces.find(
          (w) => w.workspace_id === target.workspace.workspace_id,
        ) ?? null)
      : null,
  );

  const isExpandedInSidebar = useOrbitSelector((s) =>
    target ? s.collapsedWorkspaceIds[target.workspace.workspace_id] === false : false,
  );
  if (!target) return null;
  const { workspace: ws, project: proj, anchor } = target;
  const isWorktreeWs = Boolean(wsSummary?.is_worktree);
  const canHandoff = isWorktreeWs || Boolean(proj.is_git_repo);
  const siblingWorkspaces = (proj.workspaces ?? []).filter(
    (w) => w.workspace_id !== ws.workspace_id && w.is_curated !== false,
  );
  const activeThreads = hostDetail
    ? hostDetail.agents.filter(
        (a) =>
          a.workspace_id === ws.workspace_id &&
          !a.archived_at_rfc3339 &&
          !a.background &&
          !isSubagentCard(a),
      )
    : ws.conversations.map((c) => c.agent);
  const activeThreadCount = activeThreads.length || ws.peer_count;
  const runningThreadCount = activeThreads.filter(
    (a) =>
      isAgentForegroundRunning(a) ||
      isAgentBackgroundWaiting(a) ||
      a.is_awaiting_permission,
  ).length;
  const hasThreads = activeThreadCount > 0;

  return (
    <AnchoredMenu menuKey={ws.workspace_id} anchor={anchor} onClose={onClose}>
      <DropdownMenuGroup>
        <MenuAction
          icon={Plus}
          label={t("sidebar.groupNewConversation")}
          onSelect={() => {
            onClose();
            orbitActions.startNewThreadDraft(
              proj.host_id,
              ws.cwd || proj.primary_cwd,
              undefined,
              undefined,
              ws.workspace_id,
            );
          }}
        />
        <MenuAction
          icon={Pencil}
          label={t("common.rename")}
          onSelect={() => {
            onClose();
            window.requestAnimationFrame(() => onStartRenameWorkspace(ws.workspace_id));
          }}
        />
        <MenuAction
          icon={FileText}
          label={t("sidebar.groupNotes")}
          onSelect={() => {
            onClose();
            orbitActions.openWorkspaceBoardTab(proj.host_id, ws.workspace_id, ws.title);
          }}
        />
        {hasThreads && (
          <MenuAction
            icon={Layers}
            label={isExpandedInSidebar ? t("nav.collapseToSingleRow") : t("nav.expandMembersInSidebar")}
            onSelect={() => {
              onClose();
              orbitActions.toggleWorkspaceCollapsed(ws.workspace_id);
            }}
          />
        )}
      </DropdownMenuGroup>

      {(canHandoff || siblingWorkspaces.length > 0) && (
        <>
          <DropdownMenuSeparator />
          <DropdownMenuGroup>
            {canHandoff && (
              <MenuAction
                icon={ArrowLeftRight}
                label={isWorktreeWs ? t("topbar.applyToLocal") : t("sidebar.moveToWorktree")}
                onSelect={() => {
                  onClose();
                  orbitActions.openWorktreeHandoffDialog({
                    hostId: proj.host_id,
                    workspaceId: ws.workspace_id,
                    direction: isWorktreeWs ? "worktree_to_local" : "local_to_worktree",
                    defaultMode: isWorktreeWs ? "apply" : "move",
                    sourceCwd: wsSummary?.cwd || ws.cwd || proj.primary_cwd,
                  });
                }}
              />
            )}

            {siblingWorkspaces.length > 0 && (
              <DropdownMenuSub>
                <MenuSubHeader icon={GitMerge} label={t("sidebar.mergeInto")} />
                <DropdownMenuSubContent>
                  <DropdownMenuGroup>
                    {siblingWorkspaces.slice(0, 8).map((other) => (
                      <MenuAction
                        key={other.workspace_id}
                        icon={Layers}
                        label={other.title}
                        truncate
                        onSelect={() => {
                          onClose();
                          onRequestConfirm({
                            kind: "merge",
                            hostId: proj.host_id,
                            sourceWorkspaceId: ws.workspace_id,
                            sourceTitle: ws.title,
                            targetWorkspaceId: other.workspace_id,
                            targetTitle: other.title,
                            threadCount: activeThreadCount,
                          });
                        }}
                      />
                    ))}
                  </DropdownMenuGroup>
                </DropdownMenuSubContent>
              </DropdownMenuSub>
            )}
          </DropdownMenuGroup>
        </>
      )}

      <DropdownMenuSeparator />

      <DropdownMenuGroup>
        {hasThreads ? (
          <>
            <MenuAction
              icon={Inbox}
              label={t("sidebar.ungroup")}
              onSelect={() => void orbitActions.archiveWorkspace(proj.host_id, ws.workspace_id, true)}
            />
            <MenuAction
              icon={Archive}
              label={t("sidebar.archiveAll")}
              destructive
              onSelect={() => {
                onClose();
                onRequestConfirm({
                  kind: "archive_all",
                  hostId: proj.host_id,
                  workspaceId: ws.workspace_id,
                  workspaceTitle: ws.title,
                  threadCount: activeThreadCount,
                  runningCount: runningThreadCount,
                });
              }}
            />
          </>
        ) : (
          <MenuAction
            icon={Trash2}
            label={t("common.delete")}
            destructive
            onSelect={() => {
              onClose();
              onRequestConfirm({
                kind: "delete",
                hostId: proj.host_id,
                workspaceId: ws.workspace_id,
                workspaceTitle: ws.title,
              });
            }}
          />
        )}
      </DropdownMenuGroup>
    </AnchoredMenu>
  );
}
