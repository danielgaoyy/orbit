import {
  HostCardDto,
  SidebarConversationDto,
  SidebarProjectGroupDto,
  basenameOfPath,
  cwdPathsEquivalent,
  formatProviderLabel,
  parseRfc3339Ms
} from '../../model/OrbitTypes';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  OrbitFleetHealthSummary,
  OrbitFleetStore,
  OrbitSidebarRow,
  computeOrbitFleetHealth
} from '../../model/stores/OrbitFleetStore';
import { OrbitTheme } from '../../theme/OrbitTheme';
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
  OrbitIcon,
  OrbitMenuActionParams,
  OrbitMenuActionRow,
  OrbitMenuSectionHeader,
  OrbitSpinner,
  dismissHarmonyKeyboard,
  isUserInitiatedScrollSource,
  resolveHostStatusColor
} from '../common/OrbitCommonControls';
import {
  OrbitAgentListItem,
  isAgentAsyncWorkRunning,
  isAgentTimerOnlyWaiting,
  isSidebarConversationEffectiveUnread,
  mapAgentCardToListStatus,
  mapAgentCardToSidebarRowStatus,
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

  private readonly store: OrbitHarmonyStore = orbitRuntime();
  @Local private showProjectContextMenu: boolean = false;

  aboutToDisappear(): void {
    this.showProjectContextMenu = false;
  }

  private isProjectDraftActive(): boolean {
    return (
      this.store.isNewSessionDraft &&
      this.store.selectedHostId === this.projectGroup.host_id &&
      cwdPathsEquivalent(this.projectGroup.primary_cwd, this.store.activeCwd)
    );
  }

  private resolveProjectHost(): HostCardDto | null {
    return this.store.fleetStore.getHostById(this.projectGroup.host_id);
  }

  private canShowReconnect(): boolean {
    const host = this.resolveProjectHost();
    if (host === null) {
      return false;
    }
    return host.connection_state === 'disconnected' || host.connection_state === 'error';
  }

  private canAutoGroup(): boolean {
    const list = this.projectGroup.conversations;
    let eligible = 0;
    for (let i = 0; i < list.length; i += 1) {
      const ag = list[i].agent;
      const archived =
        ag.archived_at_rfc3339 !== undefined &&
        ag.archived_at_rfc3339 !== null &&
        ag.archived_at_rfc3339.length > 0;
      if (!archived) {
        eligible += 1;
        if (eligible >= 2) {
          return true;
        }
      }
    }
    return false;
  }

  private confirmDeleteProject(): void {
    const proj = this.projectGroup;
    let runningCount = 0;
    for (let i = 0; i < proj.conversations.length; i += 1) {
      const ag = proj.conversations[i].agent;
      const archived =
        ag.archived_at_rfc3339 !== undefined &&
        ag.archived_at_rfc3339 !== null &&
        ag.archived_at_rfc3339.length > 0;
      if (
        !archived &&
        (mapAgentCardToListStatus(ag) === 'running' ||
          ag.is_awaiting_permission ||
          isAgentAsyncWorkRunning(ag))
      ) {
        runningCount += 1;
      }
    }
    const detailMsg: ResourceStr =
      runningCount === 1
        ? $r('app.string.sidebar_deleteProjectRunningOne')
        : runningCount > 1
          ? $r('app.string.sidebar_deleteProjectRunningMany', runningCount)
          : $r('app.string.sidebar_filesOnDiskUntouched');
    this.getUIContext().showAlertDialog({
      title: $r('app.string.sidebar_deleteProjectTitle'),
      subtitle: $r('app.string.sidebar_deleteProjectConfirm', proj.name),
      message: detailMsg,
      autoCancel: true,
      primaryButton: {
        value: $r('app.string.common_cancel'),
        fontColor: this.store.palette.fgSecondary,
        action: () => {
          // User canceled project deletion.
        }
      },
      secondaryButton: {
        value: $r('app.string.common_delete'),
        fontColor: this.store.palette.statusDanger,
        action: () => {
          this.store.deleteProject(proj);
        }
      }
    });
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
  private renderProjectContextMenu() {
    // Aligned 1:1 with Desktop `SharedProjectMenu` (`apps/desktop/src/components/sidebar/sidebar-menus.tsx`)
    Menu() {
      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_pencil'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.common_rename')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.showProjectContextMenu = false;
            this.store.openRenameProjectSheet(this.projectGroup);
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
            this.store.showToastResource($r('app.string.sidebar_copiedProjectPath'), false);
          })

        if (this.canShowReconnect()) {
          MenuItem(() => {
            this.renderMenuAction({
              icon: $r('app.media.ic_lucide_refresh_cw'),
              iconColor: this.store.palette.iconPrimary,
              label: $r('app.string.banner_reconnect')
            });
          })
            .attributeModifier(orbitMenuCustomItem())
            .onClick(() => {
              this.showProjectContextMenu = false;
              this.store.reconnectHost(this.projectGroup.host_id);
            })
        }
      }

      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_folder_plus'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.sidebar_newThreadGroup')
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

        if (this.canAutoGroup()) {
          MenuItem(() => {
            this.renderMenuAction({
              icon: $r('app.media.ic_lucide_sparkles'),
              iconColor: this.store.palette.iconPrimary,
              label: $r('app.string.sidebar_organizeThreads')
            });
          })
            .attributeModifier(orbitMenuCustomItem())
            .onClick(() => {
              this.showProjectContextMenu = false;
              this.store.organizeProjectWorkspaces(
                this.projectGroup.host_id,
                this.projectGroup.primary_cwd
              );
            })
        }
      }

      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_trash_2'),
            iconColor: this.store.palette.statusDanger,
            label: $r('app.string.common_delete'),
            labelColor: this.store.palette.statusDanger
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.showProjectContextMenu = false;
            this.confirmDeleteProject();
          })
      }
    }
    .attributeModifier(orbitCompactMenu(this.store.palette, OrbitTokens.MENU_WIDTH_COMPACT))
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
      if (mapAgentCardToListStatus(ag) === 'running' || isAgentAsyncWorkRunning(ag)) {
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
      if (isSidebarConversationEffectiveUnread(list[i].agent, list[i].is_unread, false)) {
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
      if (isAgentTimerOnlyWaiting(list[i].agent)) {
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

      if (this.store.hosts.length > 1 && this.resolveProjectHost() !== null) {
        Row({ space: 4 }) {
          Row()
            .width(OrbitTokens.DOT_SIZE)
            .height(OrbitTokens.DOT_SIZE)
            .borderRadius(3)
            .backgroundColor(resolveHostStatusColor(this.resolveProjectHost()!, this.store))
            .flexShrink(0)
          Text(this.resolveProjectHost()!.display_name)
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .constraintSize({ maxWidth: 84 })
        }
        .alignItems(VerticalAlign.Center)
        .flexShrink(0)
      }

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
        this.store.startNewSessionDraft(this.projectGroup.primary_cwd, this.projectGroup.host_id);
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
      OrbitTheme.animateDisclosure(
        this.getUIContext(),
        this.store.shellStore.reducedMotion,
        () => {
          this.store.toggleProjectCollapsed(this.projectGroup.id);
        }
      );
      this.store.triggerHapticPreset('selection');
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
          OrbitTheme.animateDisclosure(
            this.getUIContext(),
            this.store.shellStore.reducedMotion,
            () => {
              this.store.toggleProjectMoreExpanded(this.projectId);
            }
          );
          this.store.triggerHapticPreset('selection');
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

        if (this.isRowUnread()) {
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
            this.store.startNewSessionDraft(this.conv.agent.cwd, this.conv.host_id);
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

  private isRowSelected(): boolean {
    return (
      !this.store.isNewSessionDraft &&
      !this.store.showPersonalAgentSetup &&
      this.store.selectedHostId === this.conv.host_id &&
      this.store.selectedAgentId === this.conv.agent.agent_id
    );
  }

  private isRowUnread(): boolean {
    return isSidebarConversationEffectiveUnread(
      this.conv.agent,
      this.conv.is_unread,
      this.isRowSelected()
    );
  }

  private resolveSecondaryMeta(): string {
    if (!this.showWorkspaceHint) {
      return '';
    }
    const folder = basenameOfPath(this.conv.agent.cwd);
    if (this.store.hosts.length > 1) {
      const host = this.store.fleetStore.getHostById(this.conv.host_id);
      if (host !== null && host.display_name.trim().length > 0) {
        return folder.length > 0 ? `${host.display_name} · ${folder}` : host.display_name;
      }
    }
    return folder;
  }

  build() {
    Row() {
      OrbitAgentListItem({
        variant: 'row',
        leadingMode: 'signal',
        showStatusText: false,
        title: this.resolveConversationTitle(),
        status: mapAgentCardToSidebarRowStatus(this.conv.agent),
        avatarSeedKey: this.conv.agent.agent_id,
        provider: this.conv.agent.provider,
        modelLabel: this.resolveConversationModel(),
        effortLabel: resolveAgentEffortDisplay(this.conv.agent),
        agentLabel: resolveAgentFallbackLabel(this.conv.agent),
        secondaryMeta: this.resolveSecondaryMeta(),
        titleTrailingText: this.resolveConversationRelativeTime(),
        isUnread: this.isRowUnread(),
        isManualUnread: this.conv.agent.attention === 'manual_unread',
        hasArmedTimers: isAgentTimerOnlyWaiting(this.conv.agent),
        isWorktree: this.conv.is_worktree,
        isSelected: this.isRowSelected(),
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

  @Computed
  get normalizedQuery(): string {
    return this.store.sidebarSearchQuery.trim().toLowerCase();
  }

  @Computed
  get fleetHealth(): OrbitFleetHealthSummary {
    return computeOrbitFleetHealth(this.fleetStore.hosts);
  }

  private fleetHealthDotColor(health: OrbitFleetHealthSummary): ResourceColor {
    if (health.totalCount > 0 && health.onlineCount === health.totalCount) {
      return this.store.palette.statusDirect;
    }
    if (health.onlineCount > 0 || health.connectingCount > 0) {
      return this.store.palette.statusWarning;
    }
    return this.store.palette.statusDanger;
  }

  private fleetHealthPillLabel(health: OrbitFleetHealthSummary): ResourceStr {
    if (health.totalCount > 1) {
      return `${health.onlineCount}/${health.totalCount}`;
    }
    if (health.connectingCount > 0) {
      return $r('app.string.conn_connecting');
    }
    return $r('app.string.conn_offline');
  }

  private fleetHealthA11yLabel(health: OrbitFleetHealthSummary): Resource {
    if (health.totalCount > 1) {
      return $r('app.string.sidebar_hostsOnline', health.onlineCount, health.totalCount);
    }
    if (health.onlineCount === 0) {
      return $r('app.string.sidebar_hostOffline');
    }
    return $r('app.string.sidebar_manageHosts');
  }

  private openBrowseDirectoryForHost(hostId: string): void {
    dismissHarmonyKeyboard(this.getUIContext());
    if (this.store.windowWidthVp < OrbitTokens.BP_FOLDABLE_MIN) {
      this.store.sidebarOpen = false;
    }
    const hostCwd = this.store.getActiveCwdForHost(hostId);
    this.store.browseDirectory(hostCwd.length > 0 ? hostCwd : null, hostId);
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
    return this.store.showAutomationsSheet;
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
            selected: this.store.sidebarProjectSort === 'alphabetical' || this.store.sidebarProjectSort === 'name'
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.store.setSidebarProjectSort('alphabetical');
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
  private renderAddProjectHostMenu() {
    Menu() {
      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuHeader($r('app.string.sidebar_add_project_from'), true);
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
                this.openBrowseDirectoryForHost(host.host_id);
                this.store.triggerHapticPreset('selection');
              })
          },
          (host: HostCardDto): string => `add_proj_host_${host.host_id}`
        )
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

      if (this.store.hosts.length > 1) {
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
        .bindMenu(this.renderAddProjectHostMenu())
      } else {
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
          if (this.store.hosts.length === 1) {
            this.openBrowseDirectoryForHost(this.store.hosts[0].host_id);
          } else {
            dismissHarmonyKeyboard(this.getUIContext());
            this.store.openHostSettings('pair_host');
          }
        })
      }
    }
    .width('100%')
    .padding({
      left: OrbitTokens.SPACE_LG,
      right: OrbitTokens.SPACE_SM,
      top: OrbitTokens.SPACE_XS,
      bottom: OrbitTokens.SPACE_XS
    })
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
          if (this.fleetStore.sidebarAttentionRows.length > 0) {
            ListItem() {
              Column({ space: OrbitTokens.SPACE_MICRO }) {
                Text($r('app.string.sidebar_needsAttention'))
                  .attributeModifier(orbitTextMeta(this.store.palette.statusWarning, FontWeight.Medium))
                  .padding({
                    left: OrbitTokens.SPACE_LG,
                    right: OrbitTokens.SPACE_LG,
                    top: OrbitTokens.SPACE_SM,
                    bottom: OrbitTokens.SPACE_XS
                  })
                ForEach(
                  this.fleetStore.sidebarAttentionRows,
                  (row: OrbitSidebarRow) => {
                    if (row.conv !== null) {
                      Column() {
                        OrbitSidebarConversationRow({
                          conv: row.conv,
                          showWorkspaceHint: row.showWorkspaceHint,
                          indentLeft: row.indentLeft
                        })
                      }
                      .width('100%')
                      .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
                    }
                  },
                  (row: OrbitSidebarRow): string => row.key
                )
              }
              .width('100%')
              .alignItems(HorizontalAlign.Start)
            }
          }

          if (this.fleetStore.sidebarPinnedRows.length > 0) {
            ListItem() {
              Column({ space: OrbitTokens.SPACE_MICRO }) {
                Text($r('app.string.sidebar_pinned'))
                  .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
                  .padding({
                    left: OrbitTokens.SPACE_LG,
                    right: OrbitTokens.SPACE_LG,
                    top: OrbitTokens.SPACE_SM,
                    bottom: OrbitTokens.SPACE_XS
                  })
                ForEach(
                  this.fleetStore.sidebarPinnedRows,
                  (row: OrbitSidebarRow) => {
                    if (row.conv !== null) {
                      Column() {
                        OrbitSidebarConversationRow({
                          conv: row.conv,
                          showWorkspaceHint: row.showWorkspaceHint,
                          indentLeft: row.indentLeft
                        })
                      }
                      .width('100%')
                      .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
                    }
                  },
                  (row: OrbitSidebarRow): string => row.key
                )
              }
              .width('100%')
              .alignItems(HorizontalAlign.Start)
            }
          }

          ListItem() {
            this.renderProjectsSectionHeader()
          }

          Repeat<OrbitSidebarRow>(this.fleetStore.sidebarProjectListRows)
            .key((row: OrbitSidebarRow): string => row.key)
            .templateId((row: OrbitSidebarRow): string => row.kind)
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
                      isCollapsed: ri.item.isProjectCollapsed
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
              .virtualScroll({ totalCount: this.fleetStore.sidebarProjectListRows.length })
        }
        .cachedCount(5)
        .width('100%')
        .layoutWeight(1)
        .clip(true)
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

      // 3. Thumb-Zone Bottom Bar (Desktop Parity + Retained Archived Button):
      //    [ Settings ] [ Conditional Fleet Health Pill ] [ Archived ]
      Row({ space: OrbitTokens.SPACE_SM }) {
        Button({ type: ButtonType.Capsule, stateEffect: true }) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            OrbitIcon({
              icon: $r('app.media.ic_lucide_settings'),
              iconSize: 16,
              iconColor: this.store.palette.iconSecondary
            })
            Text($r('app.string.nav_settings'))
              .attributeModifier(orbitTextMeta(this.store.palette.fgPrimary, FontWeight.Medium))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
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
        .accessibilityText($r('app.string.sidebar_settingsAndHostsAria'))
        .onClick(() => {
          dismissHarmonyKeyboard(this.getUIContext());
          this.store.openHostSettings();
        })

        if (this.fleetHealth.showPill) {
          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Row({ space: 6 }) {
              Row()
                .width(OrbitTokens.DOT_SIZE)
                .height(OrbitTokens.DOT_SIZE)
                .borderRadius(3)
                .backgroundColor(this.fleetHealthDotColor(this.fleetHealth))
                .flexShrink(0)
              Text(this.fleetHealthPillLabel(this.fleetHealth))
                .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Medium))
                .maxLines(1)
                .flexShrink(0)
            }
            .alignItems(VerticalAlign.Center)
          }
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .backgroundColor(this.store.palette.subtleSurface)
          .accessibilityText(this.fleetHealthA11yLabel(this.fleetHealth))
          .onClick(() => {
            dismissHarmonyKeyboard(this.getUIContext());
            this.store.openHostSettings('hosts');
          })
        } else if (this.store.hosts.length === 0) {
          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Row({ space: 6 }) {
              OrbitIcon({
                icon: $r('app.media.ic_lucide_server'),
                iconSize: 14,
                iconColor: this.store.palette.iconSecondary
              })
              Text($r('app.string.sidebar_noHostShort'))
                .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Medium))
                .maxLines(1)
                .flexShrink(0)
            }
            .alignItems(VerticalAlign.Center)
          }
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
            dismissHarmonyKeyboard(this.getUIContext());
            this.store.openHostSettings('pair_host');
          })
        }

        if (this.store.hosts.length > 0) {
          Button({ type: ButtonType.Circle, stateEffect: true }) {
            Stack({ alignContent: Alignment.TopEnd }) {
              OrbitIcon({
                icon: $r('app.media.ic_lucide_archive'),
                iconSize: 16,
                iconColor: this.store.palette.iconPrimary
              })
              if (this.store.totalArchivedSessionsCount() > 0) {
                Row()
                  .width(6)
                  .height(6)
                  .borderRadius(3)
                  .backgroundColor(this.store.palette.accentPrimary)
                  .offset({ x: 3, y: -2 })
              }
            }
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
