import {
  HostCardDto,
  SidebarConversationDto,
  SidebarProjectGroupDto,
  WorkspaceDto,
  basenameOfPath,
  cwdPathsEquivalent,
  formatProviderLabel,
  parseRfc3339Ms
} from '../../model/OrbitTypes';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitFleetStore, OrbitSidebarRow } from '../../model/stores/OrbitFleetStore';
import {
  OrbitTokens,
  orbitButtonSubhead,
  orbitCompactMenu,
  orbitMenuCustomItem,
  orbitMenuHeaderItem,
  orbitSearchIcons,
  orbitTextMeta,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import {
  OrbitHostStatusDot,
  OrbitIcon,
  OrbitMenuActionParams,
  OrbitMenuActionRow,
  OrbitMenuSectionHeader,
  OrbitSpinner,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource,
  resolveHostStatusColor,
  resolveSelectedHost
} from '../common/OrbitCommonControls';
import {
  OrbitAgentListItem,
  mapAgentCardToListStatus,
  resolveAgentEffortDisplay,
  resolveAgentFallbackLabel,
  resolveCompactAgentModelLabel
} from '../common/OrbitAgentListItem';
import { resolveConnectionStateResource } from './TopBarDisplayModel';
import {
  compactTimeSpecToResource,
  resolveRelativeTimeSpec
} from '../personal-agent/PersonalAgentBriefingModel';

@ComponentV2
struct OrbitSidebarProjectRow {
  @Param @Require projectGroup: SidebarProjectGroupDto;
  @Param isCollapsed: boolean = false;
  @Event onArchiveWorkspace: (hostId: string, workspaceId: string, keepUnclassified: boolean) => void =
    (_hostId: string, _workspaceId: string, _keepUnclassified: boolean) => {};
  @Event onRestoreWorkspace: (hostId: string, workspaceId: string) => void =
    (_hostId: string, _workspaceId: string) => {};

  private readonly store: OrbitHarmonyStore = orbitRuntime();
  @Local private showProjectContextMenu: boolean = false;

  aboutToDisappear(): void {
    this.showProjectContextMenu = false;
  }

  private isProjectDraftActive(): boolean {
    return (
      this.store.isNewSessionDraft &&
      cwdPathsEquivalent(this.projectGroup.primary_cwd, this.store.activeCwd)
    );
  }

  private resolveActiveProjectWorkspaces(): WorkspaceDto[] {
    const group = this.projectGroup;
    const list = this.store.resolveProjectWorkspaces(
      group.host_id,
      group.primary_cwd,
      group.directories,
      group.id
    );
    const out: WorkspaceDto[] = [];
    for (let i = 0; i < list.length; i++) {
      const archived = list[i].archived_at !== undefined &&
        list[i].archived_at !== null &&
        (list[i].archived_at as string).length > 0;
      if (!archived) {
        out.push(list[i]);
      }
    }
    return out;
  }

  private resolveArchivedProjectWorkspaces(): WorkspaceDto[] {
    const group = this.projectGroup;
    const list = this.store.resolveProjectWorkspaces(
      group.host_id,
      group.primary_cwd,
      group.directories,
      group.id
    );
    const out: WorkspaceDto[] = [];
    for (let i = 0; i < list.length; i++) {
      const archived = list[i].archived_at !== undefined &&
        list[i].archived_at !== null &&
        (list[i].archived_at as string).length > 0;
      if (archived) {
        out.push(list[i]);
      }
    }
    return out;
  }

  private formatWorkspaceMenuLabel(ws: WorkspaceDto): string {
    const cleanTitle = ws.title.trim();
    const base = cleanTitle.length > 0 ? cleanTitle : basenameOfPath(ws.cwd);
    const branch = (ws.git_branch ?? '').trim();
    if (ws.is_worktree && branch.length > 0) {
      return `${base} (${branch})`;
    }
    return base.length > 0 ? base : ws.workspace_id;
  }

  @Builder
  private renderActiveWorkspaceMenuItems(
    targetHostId: string,
    targetWorkspaceId: string,
    label: string,
    rawTitle: string
  ) {
    MenuItem(() => {
      this.renderMenuAction({
        icon: $r('app.media.ic_lucide_play'),
        iconColor: this.store.palette.iconPrimary,
        label: $r('app.string.workspace_menu_scripts_item', label)
      });
    })
      .attributeModifier(orbitMenuCustomItem(false))
      .onClick(() => {
        this.showProjectContextMenu = false;
        this.store.openWorkspaceScriptsSheet(targetHostId, targetWorkspaceId, label);
      })

    MenuItem(() => {
      this.renderMenuAction({
        icon: $r('app.media.ic_lucide_pencil'),
        iconColor: this.store.palette.iconPrimary,
        label: $r('app.string.workspace_menu_rename_item', label)
      });
    })
      .attributeModifier(orbitMenuCustomItem(false))
      .onClick(() => {
        this.showProjectContextMenu = false;
        this.store.openRenameWorkspaceSheet(targetHostId, targetWorkspaceId, rawTitle);
      })

    MenuItem(() => {
      this.renderMenuAction({
        icon: $r('app.media.ic_lucide_archive'),
        iconColor: this.store.palette.statusDanger,
        label: $r('app.string.workspace_menu_archive_item', label),
        labelColor: this.store.palette.statusDanger
      });
    })
      .attributeModifier(orbitMenuCustomItem(false))
      .onClick(() => {
        this.showProjectContextMenu = false;
        this.onArchiveWorkspace(targetHostId, targetWorkspaceId, false);
      })

    MenuItem(() => {
      this.renderMenuAction({
        icon: $r('app.media.ic_lucide_inbox'),
        iconColor: this.store.palette.iconSecondary,
        label: $r('app.string.workspace_menu_archive_keep_item', label)
      });
    })
      .attributeModifier(orbitMenuCustomItem(false))
      .onClick(() => {
        this.showProjectContextMenu = false;
        this.onArchiveWorkspace(targetHostId, targetWorkspaceId, true);
      })
  }

  @Builder
  private renderArchivedWorkspaceMenuItem(targetHostId: string, targetWorkspaceId: string, label: string) {
    MenuItem(() => {
      this.renderMenuAction({
        icon: $r('app.media.ic_lucide_rotate_ccw'),
        iconColor: this.store.palette.accentPrimary,
        label: $r('app.string.workspace_menu_restore_item', label)
      });
    })
      .attributeModifier(orbitMenuCustomItem(false))
      .onClick(() => {
        this.showProjectContextMenu = false;
        this.onRestoreWorkspace(targetHostId, targetWorkspaceId);
      })
  }

  @Builder
  private renderMenuAction(params: OrbitMenuActionParams): void {
    OrbitMenuActionRow({
      icon: params.icon,
      iconColor: params.iconColor,
      label: params.label,
      labelColor: params.labelColor,
      labelInfo: params.labelInfo,
      selected: params.selected ?? false,
      iconSize: params.iconSize ?? OrbitTokens.MENU_ICON_SIZE
    })
  }

  @Builder
  private renderMenuHeader(title: ResourceStr, isFirst: boolean = false): void {
    OrbitMenuSectionHeader({ title, isFirst })
  }

  @Builder
  private renderProjectContextMenu() {
    Menu() {
      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_plus'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.sidebar_newSessionHere')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.showProjectContextMenu = false;
            this.store.startNewSessionDraft(this.projectGroup.primary_cwd);
          })

        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_folder_open'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.sidebar_selectWorkspace')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.showProjectContextMenu = false;
            this.store.startNewSessionDraft(this.projectGroup.primary_cwd);
          })

        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_file'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.nav_file_explorer')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.showProjectContextMenu = false;
            this.store.openFileExplorer(undefined, this.projectGroup.primary_cwd, this.projectGroup.host_id);
          })

        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_file_diff'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.nav_git_review')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.showProjectContextMenu = false;
            this.store.inspectGitDiffForCwd(this.projectGroup.primary_cwd, this.projectGroup.host_id);
          })

        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_square_terminal'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.nav_terminal')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.showProjectContextMenu = false;
            this.store.openPtyTerminalInCwd(this.projectGroup.primary_cwd, this.projectGroup.host_id);
          })

        MenuItem(() => {
          this.renderMenuAction({
            icon: (this.projectGroup.pinned_project_id ?? '').length > 0
              ? $r('app.media.ic_lucide_pin_off')
              : $r('app.media.ic_lucide_pin'),
            iconColor: this.store.palette.iconPrimary,
            label: (this.projectGroup.pinned_project_id ?? '').length > 0
              ? $r('app.string.sidebar_unpinProject')
              : $r('app.string.sidebar_pinProject')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.showProjectContextMenu = false;
            const pinnedProjId = this.projectGroup.pinned_project_id ?? '';
            if (pinnedProjId.length > 0) {
              this.store.removePinnedProject(pinnedProjId);
            } else {
              this.store.pinDirectoryAsProject(this.projectGroup.primary_cwd);
            }
          })

        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_copy'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.sidebar_copyPath')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.showProjectContextMenu = false;
            this.store.copyToClipboard(this.projectGroup.primary_cwd, '');
          })
      }

      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_folder_plus'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.workspace_new_v2')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.showProjectContextMenu = false;
            this.store.openCreateWorkspaceV2Sheet(
              this.projectGroup.host_id,
              this.projectGroup.primary_cwd,
              this.projectGroup.name
            );
          })
      }

      if (this.resolveActiveProjectWorkspaces().length > 0) {
        MenuItemGroup() {
          MenuItem(() => {
            this.renderMenuHeader($r('app.string.workspace_menu_active_group'), false);
          })
            .attributeModifier(orbitMenuHeaderItem(false))

          ForEach(
            this.resolveActiveProjectWorkspaces(),
            (ws: WorkspaceDto) => {
              this.renderActiveWorkspaceMenuItems(
                this.projectGroup.host_id,
                ws.workspace_id,
                this.formatWorkspaceMenuLabel(ws),
                ws.title
              );
            },
            (ws: WorkspaceDto): string => `proj_ws_act_${this.projectGroup.host_id}_${ws.workspace_id}`
          )
        }
      }

      if (this.resolveArchivedProjectWorkspaces().length > 0) {
        MenuItemGroup() {
          MenuItem(() => {
            this.renderMenuHeader($r('app.string.workspace_menu_archived_group'), false);
          })
            .attributeModifier(orbitMenuHeaderItem(false))

          ForEach(
            this.resolveArchivedProjectWorkspaces(),
            (ws: WorkspaceDto) => {
              this.renderArchivedWorkspaceMenuItem(
                this.projectGroup.host_id,
                ws.workspace_id,
                this.formatWorkspaceMenuLabel(ws)
              );
            },
            (ws: WorkspaceDto): string => `proj_ws_arc_${this.projectGroup.host_id}_${ws.workspace_id}`
          )
        }
      }
    }
    .attributeModifier(orbitCompactMenu(this.store.palette, OrbitTokens.MENU_WIDTH_STANDARD))
  }

  private hasCollapsedApproval(): boolean {
    if (!this.isCollapsed) {
      return false;
    }
    const list = this.projectGroup.conversations;
    for (let i = 0; i < list.length; i++) {
      if (list[i].agent.is_awaiting_permission) {
        return true;
      }
    }
    return false;
  }

  private hasCollapsedRunning(): boolean {
    if (!this.isCollapsed || this.hasCollapsedApproval()) {
      return false;
    }
    const list = this.projectGroup.conversations;
    for (let i = 0; i < list.length; i++) {
      const ag = list[i].agent;
      if (mapAgentCardToListStatus(ag) === 'running' || ag.has_running_subagents === true) {
        return true;
      }
    }
    return false;
  }

  private hasCollapsedUnread(): boolean {
    if (!this.isCollapsed || this.hasCollapsedApproval() || this.hasCollapsedRunning()) {
      return false;
    }
    const list = this.projectGroup.conversations;
    for (let i = 0; i < list.length; i++) {
      if (list[i].is_unread) {
        return true;
      }
    }
    return false;
  }

  private hasCollapsedTimer(): boolean {
    if (
      !this.isCollapsed ||
      this.hasCollapsedApproval() ||
      this.hasCollapsedRunning() ||
      this.hasCollapsedUnread()
    ) {
      return false;
    }
    const list = this.projectGroup.conversations;
    for (let i = 0; i < list.length; i++) {
      if (list[i].agent.has_armed_timers === true) {
        return true;
      }
    }
    return false;
  }

  build() {
    Row({ space: OrbitTokens.SPACE_SM }) {
      Stack({ alignContent: Alignment.Center }) {
        OrbitIcon({
          icon: this.isCollapsed
            ? $r('app.media.ic_lucide_folder')
            : $r('app.media.ic_lucide_folder_open'),
          iconSize: 15,
          iconColor: this.isProjectDraftActive()
            ? this.store.palette.accentPrimary
            : this.store.palette.iconSecondary
        })
      }
      .width(OrbitTokens.SPACE_LG)
      .height(OrbitTokens.SPACE_LG)
      .flexShrink(0)

      Text(this.projectGroup.name)
        .attributeModifier(
          orbitTextSubhead(
            this.store.palette.fgPrimary,
            this.isProjectDraftActive() ? FontWeight.Bold : FontWeight.Medium
          )
        )
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)

      if (this.hasCollapsedApproval()) {
        Row()
          .width(OrbitTokens.DOT_SIZE)
          .height(OrbitTokens.DOT_SIZE)
          .borderRadius(3)
          .backgroundColor(this.store.palette.statusWarning)
          .flexShrink(0)
      } else if (this.hasCollapsedRunning()) {
        OrbitSpinner({
          spinnerSize: 13,
          tone: 'secondary'
        })
      } else if (this.hasCollapsedUnread()) {
        Row()
          .width(OrbitTokens.DOT_SIZE)
          .height(OrbitTokens.DOT_SIZE)
          .borderRadius(3)
          .backgroundColor(this.store.palette.unreadBadge)
          .flexShrink(0)
      } else if (this.hasCollapsedTimer()) {
        OrbitIcon({
          icon: $r('app.media.ic_lucide_alarm_clock'),
          iconSize: 12,
          iconColor: this.store.palette.fgFaint
        })
      } else if (this.isCollapsed && this.projectGroup.conversations.length > 0) {
        Text(`${this.projectGroup.conversations.length}`)
          .attributeModifier(orbitTextMeta(this.store.palette.fgFaint))
          .maxLines(1)
          .flexShrink(0)
      }

      Button({ type: ButtonType.Circle, stateEffect: true }) {
        OrbitIcon({
          icon: $r('app.media.ic_lucide_plus'),
          iconSize: 15,
          iconColor: this.store.palette.iconSecondary
        })
      }
      .width(OrbitTokens.CONTROL_SM)
      .height(OrbitTokens.CONTROL_SM)
      .padding(0)
      .backgroundColor(Color.Transparent)
      .accessibilityText($r('app.string.sidebar_newConversationInTarget', this.projectGroup.name))
      .onClick(() => {
        if (this.store.shellStore.shouldSuppressSidebarTap()) {
          return;
        }
        dismissHarmonyKeyboard(this.getUIContext());
        this.store.startNewSessionDraft(this.projectGroup.primary_cwd);
      })
    }
    .width('100%')
    .constraintSize({ minHeight: OrbitTokens.CONTROL_SM })
    .padding({
      left: OrbitTokens.SPACE_SM,
      right: OrbitTokens.SPACE_XS,
      top: 0,
      bottom: 0
    })
    .backgroundColor(
      this.isProjectDraftActive()
        ? this.store.palette.subtleSurface
        : Color.Transparent
    )
    .borderRadius(OrbitTokens.RADIUS_MD)
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      if (this.showProjectContextMenu || this.store.shellStore.shouldSuppressSidebarTap()) {
        return;
      }
      dismissHarmonyKeyboard(this.getUIContext());
      this.store.toggleProjectCollapsed(this.projectGroup.id);
    })
    .priorityGesture(
      LongPressGesture({ repeat: false, duration: OrbitTokens.LONG_PRESS_DURATION_MS })
        .onAction(() => {
          if (this.store.shellStore.shouldSuppressSidebarTap()) {
            return;
          }
          dismissHarmonyKeyboard(this.getUIContext());
          this.showProjectContextMenu = true;
        })
    )
    .bindContextMenu(
      this.showProjectContextMenu,
      this.renderProjectContextMenu(),
      {
        preview: MenuPreviewMode.IMAGE,
        hapticFeedbackMode: HapticFeedbackMode.AUTO,
        aboutToDisappear: () => {
          this.showProjectContextMenu = false;
        },
        onDisappear: () => {
          this.showProjectContextMenu = false;
        }
      }
    )
  }
}

@ComponentV2
struct OrbitSidebarMoreRow {
  @Param projectId: string = '';
  @Param hiddenCount: number = 0;
  @Param isMoreExpanded: boolean = false;

  private readonly store: OrbitHarmonyStore = orbitRuntime();

  build() {
    Button(
      this.isMoreExpanded
        ? $r('app.string.common_showLess')
        : $r('app.string.common_showMore', this.hiddenCount),
      { type: ButtonType.Normal, stateEffect: true }
    )
      .attributeModifier(orbitButtonSubhead(this.store.palette.fgMuted, Color.Transparent))
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
      .padding({ left: 36, right: OrbitTokens.SPACE_MD })
      .onClick(() => {
        if (this.store.shellStore.shouldSuppressSidebarTap()) {
          return;
        }
        if (this.projectId.length > 0) {
          this.store.toggleProjectMoreExpanded(this.projectId);
        }
      })
  }
}

@ComponentV2
struct OrbitSidebarConversationRow {
  @Param @Require conv: SidebarConversationDto;
  @Param showWorkspaceHint: boolean = false;
  @Param indentLeft: number = 0;

  private readonly store: OrbitHarmonyStore = orbitRuntime();
  @Local private showSessionContextMenu: boolean = false;

  aboutToDisappear(): void {
    this.showSessionContextMenu = false;
  }

  private resolveConversationTitle(): string {
    const title = this.conv.agent.title.trim();
    return title.length > 0 ? title : formatProviderLabel(this.conv.agent.provider);
  }

  private resolveConversationModel(): string {
    const detail = this.store.fleetStore.getCachedHostDetail(this.conv.host_id);
    const catalogs = detail !== null ? detail.provider_catalogs : [];
    return resolveCompactAgentModelLabel(this.conv.agent, catalogs);
  }

  private resolveConversationRelativeTime(): ResourceStr {
    const ms = parseRfc3339Ms(this.conv.agent.updated_at_rfc3339);
    if (ms <= 0) {
      return '';
    }
    return compactTimeSpecToResource(resolveRelativeTimeSpec(ms, Date.now()));
  }

  @Builder
  private renderMenuAction(params: OrbitMenuActionParams): void {
    OrbitMenuActionRow({
      icon: params.icon,
      iconColor: params.iconColor,
      label: params.label,
      labelColor: params.labelColor,
      labelInfo: params.labelInfo,
      selected: params.selected ?? false,
      iconSize: params.iconSize ?? OrbitTokens.MENU_ICON_SIZE
    })
  }

  @Builder
  private renderSessionContextMenu() {
    Menu() {
      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuAction({
            icon: this.conv.is_pinned ? $r('app.media.ic_lucide_pin_off') : $r('app.media.ic_lucide_pin'),
            iconColor: this.store.palette.iconPrimary,
            label: this.conv.is_pinned ? $r('app.string.sidebar_unpin') : $r('app.string.sidebar_pin')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.showSessionContextMenu = false;
            this.store.togglePinThread(this.conv.host_id, this.conv.agent.agent_id);
          })

        if (this.conv.is_unread) {
          MenuItem(() => {
            this.renderMenuAction({
              icon: $r('app.media.ic_lucide_circle_check'),
              iconColor: this.store.palette.iconPrimary,
              label: $r('app.string.sidebar_markRead')
            });
          })
            .attributeModifier(orbitMenuCustomItem())
            .onClick(() => {
              this.showSessionContextMenu = false;
              this.store.markAgentRead(this.conv.host_id, this.conv.agent.agent_id);
            })
        } else {
          MenuItem(() => {
            this.renderMenuAction({
              icon: $r('app.media.ic_lucide_circle'),
              iconColor: this.store.palette.iconPrimary,
              label: $r('app.string.sidebar_markUnread')
            });
          })
            .attributeModifier(orbitMenuCustomItem())
            .onClick(() => {
              this.showSessionContextMenu = false;
              this.store.markAgentUnread(this.conv.host_id, this.conv.agent.agent_id);
            })
        }

        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_plus'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.sidebar_newSessionHere')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.showSessionContextMenu = false;
            this.store.startNewSessionDraft(this.conv.agent.cwd);
          })

        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_file_diff'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.nav_git_review')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.showSessionContextMenu = false;
            this.store.inspectGitDiffForCwd(this.conv.agent.cwd, this.conv.host_id);
          })

        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_square_terminal'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.nav_terminal')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.showSessionContextMenu = false;
            this.store.openPtyTerminalInCwd(this.conv.agent.cwd, this.conv.host_id);
          })

        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_copy'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.sidebar_copyPath')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.showSessionContextMenu = false;
            this.store.copyToClipboard(this.conv.agent.cwd, '');
          })
      }

      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_archive'),
            iconColor: this.store.palette.iconSecondary,
            label: $r('app.string.common_archive')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.showSessionContextMenu = false;
            this.store.archiveSession(this.conv.agent.agent_id, this.conv.host_id);
          })
      }
    }
    .attributeModifier(orbitCompactMenu(this.store.palette, OrbitTokens.MENU_WIDTH_STANDARD))
  }

  build() {
    Row() {
      OrbitAgentListItem({
        variant: 'row',
        leadingMode: 'signal',
        showStatusText: false,
        title: this.resolveConversationTitle(),
        status: mapAgentCardToListStatus(this.conv.agent),
        avatarSeedKey: this.conv.agent.agent_id,
        provider: this.conv.agent.provider,
        modelLabel: this.resolveConversationModel(),
        effortLabel: resolveAgentEffortDisplay(this.conv.agent),
        agentLabel: resolveAgentFallbackLabel(this.conv.agent),
        secondaryMeta: this.showWorkspaceHint ? basenameOfPath(this.conv.agent.cwd) : '',
        titleTrailingText: this.resolveConversationRelativeTime(),
        isUnread: this.conv.is_unread,
        hasArmedTimers: this.conv.agent.has_armed_timers === true,
        isWorktree: this.conv.is_worktree,
        isSelected: !this.store.isNewSessionDraft &&
          !this.store.showPersonalAgentSetup &&
          this.store.selectedHostId === this.conv.host_id &&
          this.store.selectedAgentId === this.conv.agent.agent_id,
        onItemClick: () => {
          if (this.showSessionContextMenu || this.store.shellStore.shouldSuppressSidebarTap()) {
            return;
          }
          dismissHarmonyKeyboard(this.getUIContext());
          this.store.selectAgentOnHost(this.conv.host_id, this.conv.agent.agent_id, true);
        }
      })
    }
    .width('100%')
    .padding({ left: this.indentLeft })
    .priorityGesture(
      LongPressGesture({ repeat: false, duration: OrbitTokens.LONG_PRESS_DURATION_MS })
        .onAction(() => {
          if (this.store.shellStore.shouldSuppressSidebarTap()) {
            return;
          }
          dismissHarmonyKeyboard(this.getUIContext());
          this.showSessionContextMenu = true;
        })
    )
    .bindContextMenu(
      this.showSessionContextMenu,
      this.renderSessionContextMenu(),
      {
        preview: MenuPreviewMode.IMAGE,
        hapticFeedbackMode: HapticFeedbackMode.AUTO,
        aboutToDisappear: () => {
          this.showSessionContextMenu = false;
        },
        onDisappear: () => {
          this.showSessionContextMenu = false;
        }
      }
    )
  }
}

@ComponentV2
export struct FleetSidebar {
  private readonly store: OrbitHarmonyStore = orbitRuntime();
  @Local private fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;
  private disposed: boolean = false;

  aboutToAppear(): void {
    this.disposed = false;
  }

  aboutToDisappear(): void {
    this.disposed = true;
  }

  private isOriginHostStillActive(originHostId: string, originHostEpoch: number): boolean {
    return (
      !this.disposed &&
      this.store.selectedHostId === originHostId &&
      this.store.hostSelectionEpoch === originHostEpoch
    );
  }

  @Computed
  get normalizedQuery(): string {
    return this.store.sidebarSearchQuery.trim().toLowerCase();
  }

  @Computed
  get selectedHostCard(): HostCardDto | null {
    return resolveSelectedHost(this.store);
  }

  private hasCustomSortOrFilter(): boolean {
    return (
      this.store.sidebarProjectSort !== 'recent' ||
      this.store.sidebarThreadFilter !== 'all'
    );
  }

  private hostConnectionResource(host: HostCardDto): Resource {
    return resolveConnectionStateResource(host.connection_state, host.via_ssh_tunnel);
  }

  private paNeedsYouCount(): number {
    const briefing = this.store.briefing;
    return briefing !== null ? briefing.counts.needs_you : 0;
  }

  private isPersonalAgentActive(): boolean {
    return this.store.showPersonalAgentSetup || this.store.isCurrentSessionPersonalAgent();
  }

  private isAutomationsActive(): boolean {
    const tab = this.store.sidePanelStore.activeTab;
    return this.store.isSidePanelActuallyVisible() && tab !== null && tab.kind === 'automations';
  }

  private async handleArchiveWorkspaceAction(
    targetHostId: string,
    targetWorkspaceId: string,
    keepAgentsUnclassified: boolean
  ): Promise<void> {
    const originActiveHostId = this.store.selectedHostId;
    const originHostEpoch = this.store.hostSelectionEpoch;
    const outcome = await this.store.archiveWorkspaceV2(targetHostId, targetWorkspaceId, keepAgentsUnclassified);
    if (!this.isOriginHostStillActive(originActiveHostId, originHostEpoch)) {
      return;
    }
    if (outcome.ok) {
      this.store.showToastResource($r('app.string.workspace_archived_toast'), false);
      this.store.triggerHapticPreset('success');
    } else {
      this.store.showToastResource(
        outcome.errorDetail.length > 0
          ? $r('app.string.workspace_archive_failed_detail', outcome.errorDetail)
          : $r('app.string.workspace_archive_failed'),
        true,
        outcome.errorDetail
      );
    }
  }

  private async handleRestoreWorkspaceAction(
    targetHostId: string,
    targetWorkspaceId: string
  ): Promise<void> {
    const originActiveHostId = this.store.selectedHostId;
    const originHostEpoch = this.store.hostSelectionEpoch;
    const outcome = await this.store.unarchiveWorkspace(targetHostId, targetWorkspaceId);
    if (!this.isOriginHostStillActive(originActiveHostId, originHostEpoch)) {
      return;
    }
    if (outcome.ok) {
      this.store.showToastResource($r('app.string.workspace_restored_toast'), false);
      this.store.triggerHapticPreset('success');
    } else {
      this.store.showToastResource(
        outcome.errorDetail.length > 0
          ? $r('app.string.workspace_restore_failed_detail', outcome.errorDetail)
          : $r('app.string.workspace_restore_failed'),
        true,
        outcome.errorDetail
      );
    }
  }

  @Builder
  private renderMenuAction(params: OrbitMenuActionParams): void {
    OrbitMenuActionRow({
      icon: params.icon,
      iconColor: params.iconColor,
      label: params.label,
      labelColor: params.labelColor,
      labelInfo: params.labelInfo,
      selected: params.selected ?? false,
      iconSize: params.iconSize ?? OrbitTokens.MENU_ICON_SIZE
    })
  }

  @Builder
  private renderMenuHeader(title: ResourceStr, isFirst: boolean = false): void {
    OrbitMenuSectionHeader({ title, isFirst })
  }

  @Builder
  private renderFilterSortMenu() {
    Menu() {
      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuHeader($r('app.string.sidebar_sortBy'), true);
        })
          .attributeModifier(orbitMenuHeaderItem(true))

        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_clock'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.sidebar_sortRecent'),
            selected: this.store.sidebarProjectSort === 'recent'
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.store.setSidebarProjectSort('recent');
          })

        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_arrow_down_a_z'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.sidebar_sortName'),
            selected: this.store.sidebarProjectSort === 'name'
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.store.setSidebarProjectSort('name');
          })

        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_arrow_up_down'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.sidebar_sortCustom'),
            selected: this.store.sidebarProjectSort === 'manual'
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.store.setSidebarProjectSort('manual');
          })
      }

      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuHeader($r('app.string.sidebar_show'), false);
        })
          .attributeModifier(orbitMenuHeaderItem(false))

        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_list'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.sidebar_filterAll'),
            selected: this.store.sidebarThreadFilter === 'all'
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.store.setSidebarThreadFilter('all');
          })

        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_circle_dot'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.sidebar_filterActiveUnread'),
            selected: this.store.sidebarThreadFilter === 'active_unread'
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.store.setSidebarThreadFilter('active_unread');
          })
      }
    }
    .attributeModifier(orbitCompactMenu(this.store.palette, OrbitTokens.MENU_WIDTH_COMPACT))
  }

  @Builder
  private renderHostSwitcherMenu() {
    Menu() {
      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuHeader($r('app.string.briefing_hostsTitle'), true);
        })
          .attributeModifier(orbitMenuHeaderItem(true))

        ForEach(
          this.store.hosts,
          (host: HostCardDto) => {
            MenuItem(() => {
              this.renderMenuAction({
                icon: $r('app.media.ic_lucide_circle_dot'),
                iconColor: resolveHostStatusColor(host, this.store),
                iconSize: OrbitTokens.MENU_END_ICON_SIZE,
                label: host.display_name,
                labelInfo: this.hostConnectionResource(host),
                selected: host.host_id === this.store.selectedHostId
              });
            })
              .attributeModifier(orbitMenuCustomItem(false))
              .onClick(() => {
                this.store.selectHost(host.host_id);
                this.store.triggerHapticPreset('selection');
              })
          },
          (host: HostCardDto): string => `host_menu_${host.host_id}`
        )
      }

      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_qr_code'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.sidebar_pairNewHost')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.store.openHostSettings();
          })

        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_zap'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.sidebar_connectLocalHost')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.store.discoverAndPairLocalDaemon();
          })
      }
    }
    .attributeModifier(orbitCompactMenu(this.store.palette, OrbitTokens.MENU_WIDTH_STANDARD))
  }

  @Builder
  private renderPrimaryNavEntries() {
    Column({ space: OrbitTokens.SPACE_MICRO }) {
      // 1. Automations row (matches Desktop top global nav order)
      Row({ space: OrbitTokens.SPACE_SM }) {
        OrbitIcon({
          icon: $r('app.media.ic_lucide_clock'),
          iconSize: 15,
          iconColor: this.isAutomationsActive()
            ? this.store.palette.iconPrimary
            : this.store.palette.iconSecondary
        })

        Text($r('app.string.sidebar_automations'))
          .attributeModifier(
            orbitTextSubhead(
              this.isAutomationsActive()
                ? this.store.palette.fgPrimary
                : this.store.palette.fgSecondary,
              this.isAutomationsActive() ? FontWeight.Medium : FontWeight.Normal
            )
          )
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.CONTROL_SM })
      .padding({
        left: OrbitTokens.SPACE_SM,
        right: OrbitTokens.SPACE_SM,
        top: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
      .borderRadius(OrbitTokens.RADIUS_MD)
      .backgroundColor(
        this.isAutomationsActive()
          ? this.store.palette.subtleSurface
          : Color.Transparent
      )
      .alignItems(VerticalAlign.Center)
      .accessibilityText($r('app.string.sidebar_automations'))
      .onClick(() => {
        if (this.store.shellStore.shouldSuppressSidebarTap()) {
          return;
        }
        dismissHarmonyKeyboard(this.getUIContext());
        this.store.openAutomationsSheet();
      })

      // 2. Personal Agent row (matches Desktop top global nav order)
      Row({ space: OrbitTokens.SPACE_SM }) {
        OrbitIcon({
          icon: $r('app.media.ic_lucide_bot'),
          iconSize: 15,
          iconColor: this.isPersonalAgentActive()
            ? this.store.palette.iconPrimary
            : this.store.palette.iconSecondary
        })

        Text($r('app.string.sidebar_personalRouter'))
          .attributeModifier(
            orbitTextSubhead(
              this.isPersonalAgentActive()
                ? this.store.palette.fgPrimary
                : this.store.palette.fgSecondary,
              this.isPersonalAgentActive() ? FontWeight.Medium : FontWeight.Normal
            )
          )
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)

        if (this.paNeedsYouCount() > 0) {
          Text($r('app.string.sidebar_personalAgentNeedsYou', this.paNeedsYouCount()))
            .attributeModifier(orbitTextMeta(this.store.palette.statusWarning, FontWeight.Medium))
            .maxLines(1)
            .padding({
              left: OrbitTokens.SPACE_SM,
              right: OrbitTokens.SPACE_SM,
              top: OrbitTokens.SPACE_MICRO,
              bottom: OrbitTokens.SPACE_MICRO
            })
            .borderRadius(OrbitTokens.RADIUS_SM)
            .backgroundColor(this.store.palette.statusWarningSoft)
            .flexShrink(0)
        }
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.CONTROL_SM })
      .padding({
        left: OrbitTokens.SPACE_SM,
        right: OrbitTokens.SPACE_SM,
        top: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
      .borderRadius(OrbitTokens.RADIUS_MD)
      .backgroundColor(
        this.isPersonalAgentActive()
          ? this.store.palette.subtleSurface
          : Color.Transparent
      )
      .alignItems(VerticalAlign.Center)
      .accessibilityText($r('app.string.sidebar_personalRouter'))
      .onClick(() => {
        if (this.store.shellStore.shouldSuppressSidebarTap()) {
          return;
        }
        dismissHarmonyKeyboard(this.getUIContext());
        this.store.openPersonalAgentHome();
      })

      Divider()
        .strokeWidth(OrbitTokens.HAIRLINE)
        .color(this.store.palette.hairline)
        .margin({ top: OrbitTokens.SPACE_SM, left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
    }
    .width('100%')
    .padding({
      left: OrbitTokens.SPACE_SM,
      right: OrbitTokens.SPACE_SM,
      bottom: OrbitTokens.SPACE_XS
    })
  }

  @Builder
  private renderProjectsSectionHeader() {
    Row({ space: OrbitTokens.SPACE_XS }) {
      Text($r('app.string.sidebar_projects'))
        .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
        .maxLines(1)
        .layoutWeight(1)

      Button({ type: ButtonType.Circle, stateEffect: true }) {
        OrbitIcon({
          icon: $r('app.media.ic_lucide_list_filter'),
          iconSize: 15,
          iconColor: this.hasCustomSortOrFilter()
            ? this.store.palette.accentPrimary
            : this.store.palette.iconSecondary
        })
      }
      .width(OrbitTokens.CONTROL_SM)
      .height(OrbitTokens.CONTROL_SM)
      .padding(0)
      .backgroundColor(Color.Transparent)
      .accessibilityText($r('app.string.sidebar_sortAndFilterAria'))
      .bindMenu(this.renderFilterSortMenu())

      Button({ type: ButtonType.Circle, stateEffect: true }) {
        OrbitIcon({
          icon: $r('app.media.ic_lucide_folder_plus'),
          iconSize: 15,
          iconColor: this.store.showDirBrowser
            ? this.store.palette.accentPrimary
            : this.store.palette.iconSecondary
        })
      }
      .width(OrbitTokens.CONTROL_SM)
      .height(OrbitTokens.CONTROL_SM)
      .padding(0)
      .backgroundColor(Color.Transparent)
      .accessibilityText($r('app.string.sidebar_browseDirectoryAria'))
      .onClick(() => {
        dismissHarmonyKeyboard(this.getUIContext());
        if (this.store.windowWidthVp < OrbitTokens.BP_FOLDABLE_MIN) {
          this.store.sidebarOpen = false;
        }
        this.store.browseDirectory(
          this.store.activeCwd === '~' ? null : this.store.activeCwd
        );
      })
    }
    .width('100%')
    .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_SM, top: OrbitTokens.SPACE_XS, bottom: 0 })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private renderEmptyProjectsRow() {
    Column({ space: OrbitTokens.SPACE_SM }) {
      Text(
        this.normalizedQuery.length > 0
          ? $r('app.string.sidebar_noMatchingThreads')
          : this.store.sidebarThreadFilter === 'active_unread'
            ? $r('app.string.sidebar_noActiveOrUnread')
            : $r('app.string.sidebar_noProjectsYet')
      )
        .attributeModifier(orbitTextSubhead(this.store.palette.fgMuted, FontWeight.Normal))

      if (this.normalizedQuery.length > 0) {
        Button($r('app.string.sidebar_clearThreadFilter'), { type: ButtonType.Normal, stateEffect: true })
          .attributeModifier(orbitButtonSubhead(this.store.palette.accentPrimary, Color.Transparent))
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({ left: 0, right: OrbitTokens.SPACE_SM })
          .onClick(() => {
            this.store.setSidebarSearchQuery('');
          })
      } else if (this.store.sidebarThreadFilter !== 'all') {
        Button($r('app.string.sidebar_showAllConversations'), { type: ButtonType.Normal, stateEffect: true })
          .attributeModifier(orbitButtonSubhead(this.store.palette.accentPrimary, Color.Transparent))
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({ left: 0, right: OrbitTokens.SPACE_SM })
          .onClick(() => {
            this.store.setSidebarThreadFilter('all');
          })
      }
    }
    .width('100%')
    .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG, top: OrbitTokens.SPACE_MD })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private renderHostSwitcherPillBody() {
    OrbitHostStatusDot({
      host: this.selectedHostCard,
      dotSize: OrbitTokens.DOT_SIZE
    })

    Text(this.selectedHostCard !== null ? this.selectedHostCard.display_name : $r('app.string.sidebar_noHostShort'))
      .attributeModifier(orbitTextMeta(this.store.palette.fgPrimary, FontWeight.Medium))
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .layoutWeight(1)

    if (this.selectedHostCard === null) {
      Text($r('app.string.sidebar_tapToPairHost'))
        .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .flexShrink(0)
    }

    if (this.store.otherHostsPendingApprovals() > 0) {
      Text(`${this.store.otherHostsPendingApprovals()}`)
        .attributeModifier(orbitTextMeta(this.store.palette.statusWarning, FontWeight.Bold))
        .padding({
          left: OrbitTokens.SPACE_SM,
          right: OrbitTokens.SPACE_SM,
          top: OrbitTokens.SPACE_MICRO,
          bottom: OrbitTokens.SPACE_MICRO
        })
        .borderRadius(OrbitTokens.RADIUS_MD)
        .backgroundColor(this.store.palette.statusWarningSoft)
        .flexShrink(0)
    }

    OrbitIcon({
      icon: $r('app.media.ic_lucide_chevron_down'),
      iconSize: 12,
      iconColor: this.store.palette.fgMuted
    })
  }

  build() {
    Column() {
      // 1. Search + New Conversation Row
      Row({ space: OrbitTokens.SPACE_SM }) {
        Search({
          value: this.store.sidebarSearchQuery,
          placeholder: $r('app.string.sidebar_search')
        })
          .attributeModifier(orbitSearchIcons(this.store.palette))
          .layoutWeight(1)
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .backgroundColor(this.store.palette.subtleSurface)
          .placeholderColor(this.store.palette.fgMuted)
          .fontColor(this.store.palette.fgPrimary)
          .textFont({ size: OrbitTokens.FONT_SUBHEAD })
          .placeholderFont({ size: OrbitTokens.FONT_SUBHEAD })
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .defaultFocus(false)
          .focusOnTouch(true)
          .enableKeyboardOnFocus(false)
          .onChange((val: string) => {
            this.store.setSidebarSearchQuery(val);
          })

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_plus'),
            iconSize: 16,
            iconColor: this.store.selectedHostId.length > 0
              ? this.store.palette.iconPrimary
              : this.store.palette.fgMuted
          })
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(this.store.palette.subtleSurface)
        .enabled(this.store.selectedHostId.length > 0)
        .accessibilityText($r('app.string.sidebar_newConversation'))
        .onClick(() => {
          dismissHarmonyKeyboard(this.getUIContext());
          if (this.store.selectedHostId.length > 0) {
            this.store.startNewSessionDraft();
          }
        })
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_MD,
        right: OrbitTokens.SPACE_MD,
        top: OrbitTokens.SPACE_SM,
        bottom: OrbitTokens.SPACE_SM
      })
      .alignItems(VerticalAlign.Center)

      // 2. Primary Nav (Automations + Personal Agent) + Virtualized Flat List
      if (this.store.hosts.length === 0) {
        Column({ space: OrbitTokens.SPACE_MD }) {
          Column({ space: OrbitTokens.SPACE_SM }) {
            Text($r('app.string.sidebar_noHostsTitle'))
              .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Bold))
            Text($r('app.string.sidebar_noHostsBody'))
              .attributeModifier(orbitTextSubhead(this.store.palette.fgSecondary, FontWeight.Normal))

            Button($r('app.string.sidebar_connectLocalDaemon'))
              .attributeModifier(
                orbitButtonSubhead(this.store.palette.onAccent, this.store.palette.accentPrimaryFill)
              )
              .width('100%')
              .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
              .borderRadius(OrbitTokens.RADIUS_MD)
              .onClick(() => {
                this.store.discoverAndPairLocalDaemon();
              })

            Button($r('app.string.sidebar_pairRemoteHost'))
              .attributeModifier(
                orbitButtonSubhead(this.store.palette.fgPrimary, this.store.palette.subtleSurface)
              )
              .width('100%')
              .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
              .borderRadius(OrbitTokens.RADIUS_MD)
              .onClick(() => {
                this.store.scanQrAndPair(this.getUIContext().getHostContext());
              })
          }
          .width('100%')
          .padding(OrbitTokens.SPACE_LG)
          .backgroundColor(this.store.palette.listCard)
          .borderRadius(OrbitTokens.RADIUS_LG)
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .layoutWeight(1)
        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: OrbitTokens.SPACE_LG })
      } else {
        this.renderPrimaryNavEntries()

        List() {
          Repeat<OrbitSidebarRow>(this.fleetStore.sidebarRows)
            .key((row: OrbitSidebarRow): string => row.key)
            .templateId((row: OrbitSidebarRow): string => row.kind)
            .template('hdr_attention', (_ri: RepeatItem<OrbitSidebarRow>) => {
              ListItem() {
                Text($r('app.string.sidebar_needsAttention'))
                  .attributeModifier(orbitTextMeta(this.store.palette.statusWarning, FontWeight.Medium))
                  .padding({
                    left: OrbitTokens.SPACE_LG,
                    right: OrbitTokens.SPACE_LG,
                    top: OrbitTokens.SPACE_SM,
                    bottom: OrbitTokens.SPACE_XS
                  })
              }
            })
            .template('hdr_pinned', (_ri: RepeatItem<OrbitSidebarRow>) => {
              ListItem() {
                Text($r('app.string.sidebar_pinned'))
                  .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
                  .padding({
                    left: OrbitTokens.SPACE_LG,
                    right: OrbitTokens.SPACE_LG,
                    top: OrbitTokens.SPACE_MD,
                    bottom: OrbitTokens.SPACE_XS
                  })
              }
            })
            .template('hdr_projects', (_ri: RepeatItem<OrbitSidebarRow>) => {
              ListItem() {
                this.renderProjectsSectionHeader()
              }
            })
            .template('hdr_empty_projects', (_ri: RepeatItem<OrbitSidebarRow>) => {
              ListItem() {
                this.renderEmptyProjectsRow()
              }
            })
            .template('proj', (ri: RepeatItem<OrbitSidebarRow>) => {
                ListItem() {
                  if (ri.item.project !== null) {
                    OrbitSidebarProjectRow({
                      projectGroup: ri.item.project,
                      isCollapsed: ri.item.isProjectCollapsed,
                      onArchiveWorkspace: (hostId: string, wsId: string, keepUnclassified: boolean) => {
                        void this.handleArchiveWorkspaceAction(hostId, wsId, keepUnclassified);
                      },
                      onRestoreWorkspace: (hostId: string, wsId: string) => {
                        void this.handleRestoreWorkspaceAction(hostId, wsId);
                      }
                    })
                  }
                }
                .padding({
                  left: OrbitTokens.SPACE_SM,
                  right: OrbitTokens.SPACE_SM,
                  top: ri.item.topGapVp ?? 0,
                  bottom: 0
                })
              })
              .template('proj_more', (ri: RepeatItem<OrbitSidebarRow>) => {
                ListItem() {
                  OrbitSidebarMoreRow({
                    projectId: ri.item.project !== null ? ri.item.project.id : '',
                    hiddenCount: ri.item.hiddenCount,
                    isMoreExpanded: ri.item.isMoreExpanded
                  })
                }
                .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
              })
              .template('conv', (ri: RepeatItem<OrbitSidebarRow>) => {
                ListItem() {
                  if (ri.item.conv !== null) {
                    OrbitSidebarConversationRow({
                      conv: ri.item.conv,
                      showWorkspaceHint: ri.item.showWorkspaceHint,
                      indentLeft: ri.item.indentLeft
                    })
                  }
                }
                .padding({
                  left: OrbitTokens.SPACE_SM,
                  right: OrbitTokens.SPACE_SM,
                  top: 0,
                  bottom: OrbitTokens.SPACE_MICRO
                })
              })
              .each((_ri: RepeatItem<OrbitSidebarRow>) => {
                ListItem() {}
              })
              .virtualScroll({ totalCount: this.fleetStore.sidebarRows.length })
        }
        .cachedCount(5)
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.Spring)
        .padding({ bottom: OrbitTokens.SPACE_SM })
        .onWillScroll(
          (scrollOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource): void => {
            if (isUserInitiatedScrollSource(scrollSource) && Math.abs(scrollOffset) > 1) {
              dismissHarmonyKeyboard(this.getUIContext());
            }
          }
        )
      }

      // 3. Thumb-Zone Bottom Bar: [ Host Switcher Capsule ] [ Archived ] [ Settings ]
      Row({ space: OrbitTokens.SPACE_SM }) {
        if (this.store.hosts.length > 0) {
          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Row({ space: OrbitTokens.SPACE_SM }) {
              this.renderHostSwitcherPillBody()
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
          }
          .layoutWeight(1)
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .backgroundColor(this.store.palette.subtleSurface)
          .accessibilityText($r('app.string.sidebar_switchHostAria'))
          .bindMenu(this.renderHostSwitcherMenu())
        } else {
          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Row({ space: OrbitTokens.SPACE_SM }) {
              this.renderHostSwitcherPillBody()
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
          }
          .layoutWeight(1)
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .backgroundColor(this.store.palette.subtleSurface)
          .accessibilityText($r('app.string.sidebar_pairHostAria'))
          .onClick(() => {
            this.store.openHostSettings();
          })
        }

        if (this.store.hosts.length > 0) {
          Button({ type: ButtonType.Circle, stateEffect: true }) {
            OrbitIcon({
              icon: $r('app.media.ic_lucide_archive'),
              iconSize: 16,
              iconColor: this.store.palette.iconPrimary
            })
          }
          .width(OrbitTokens.HIT_COMPACT)
          .height(OrbitTokens.HIT_COMPACT)
          .padding(0)
          .backgroundColor(this.store.palette.subtleSurface)
          .accessibilityText($r('app.string.sidebar_archived'))
          .onClick(() => {
            dismissHarmonyKeyboard(this.getUIContext());
            this.store.openArchivedSessions();
          })
        }

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_settings'),
            iconSize: 17,
            iconColor: this.store.palette.iconPrimary
          })
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(this.store.palette.subtleSurface)
        .accessibilityText($r('app.string.sidebar_settingsAndHostsAria'))
        .onClick(() => {
          dismissHarmonyKeyboard(this.getUIContext());
          this.store.openHostSettings();
        })
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_MD,
        right: OrbitTokens.SPACE_MD,
        top: OrbitTokens.SPACE_SM,
        bottom: OrbitTokens.SPACE_SM
      })
      .alignItems(VerticalAlign.Center)
      Column()
        .width('100%')
        .height(this.store.keyboardHeightVp)
    }
    .width('100%')
    .height('100%')
    .padding({
      top: this.store.safeTopVp,
      bottom: this.store.keyboardHeightVp > 0
        ? 0
        : Math.max(this.store.safeBottomVp, OrbitTokens.SPACE_SM),
      left: this.store.safeLeftVp
    })
    .backgroundColor(this.store.palette.drawer)
  }
}
