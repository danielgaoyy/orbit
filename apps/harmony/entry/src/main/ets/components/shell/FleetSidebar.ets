import { OrbitGlyph } from '../../theme/OrbitSymbolFont';
import { LengthMetrics } from '@kit.ArkUI';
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
import { OrbitShellStore } from '../../model/stores/OrbitShellStore';
import { ORBIT_CLICK_DISTANCE_THRESHOLD_VP } from './DrawerGestureLogic';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitButtonSubhead,
  orbitInteractiveRowBg,
  orbitNativeContextMenuOptions,
  orbitNativeHeaderMenu,
  orbitNativeHeaderMenuItem,
  orbitNativeMenuOptions,
  orbitSearchIcons,
  orbitTextMeta,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import {
  OrbitHeaderIconButton,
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
  OrbitSidebarRowDisplayState,
  buildProviderModelLabelIndex,
  isAgentAsyncWorkRunning,
  mapAgentCardToListStatus,
  resolveAgentEffortDisplay,
  resolveAgentFallbackLabel,
  resolveCompactAgentModelLabel,
  resolveCompactAgentModelLabelFromIndex,
  resolveSidebarRowDisplayState
} from '../common/OrbitAgentListItem';
import {
  SidebarProjectRowShrinkSpec,
  formatCompactSidebarHostLabel,
  resolveConnectionStateResource,
  resolveSidebarProjectRowShrink
} from './TopBarDisplayModel';
import {
  compactTimeSpecToResource,
  resolveRelativeTimeSpec
} from '../personal-agent/PersonalAgentBriefingModel';
import {
  OrbitAutoRevalidateController,
  createOrbitAutoRevalidateController
} from '../../model/OrbitAutoRevalidate';

const SIDEBAR_SEARCH_DEBOUNCE_MS: number = 140;

type OrbitCollapsedProjectSignal = 'none' | 'approval' | 'running' | 'unread' | 'timer' | 'count';
type OrbitProviderModelLabelIndex = Map<string, Map<string, string>>;
type OrbitHostModelLabelIndexMap = Map<string, OrbitProviderModelLabelIndex>;

class OrbitSidebarA11yDescModifier implements AttributeModifier<CommonAttribute> {
  private readonly desc: Resource | undefined;

  constructor(desc: Resource | undefined) {
    this.desc = desc;
  }

  applyNormalAttribute(instance: CommonAttribute): void {
    if (this.desc !== undefined) {
      instance.accessibilityDescription(this.desc);
    } else {
      instance.accessibilityDescription('');
    }
  }
}

const SIDEBAR_A11Y_DESC_NONE: OrbitSidebarA11yDescModifier =
  new OrbitSidebarA11yDescModifier(undefined);
const SIDEBAR_A11Y_DESC_APPROVAL: OrbitSidebarA11yDescModifier =
  new OrbitSidebarA11yDescModifier($r('app.string.overview_subagentApprovalRequired'));
const SIDEBAR_A11Y_DESC_WORKING: OrbitSidebarA11yDescModifier =
  new OrbitSidebarA11yDescModifier($r('app.string.overview_subagentWorking'));
const SIDEBAR_A11Y_DESC_TIMER: OrbitSidebarA11yDescModifier =
  new OrbitSidebarA11yDescModifier($r('app.string.sidebar_timerArmed'));

function collectHostDisplayNames(hosts: HostCardDto[]): string[] {
  const names: string[] = [];
  for (let i = 0; i < hosts.length; i += 1) {
    names.push(hosts[i].display_name);
  }
  return names;
}

@ComponentV2
struct OrbitSidebarProjectRow {
  @Param @Require projectGroup: SidebarProjectGroupDto;
  @Param isCollapsed: boolean = false;
  @Param hostDisplayNames: string[] = [];

  private readonly store: OrbitHarmonyStore = orbitRuntime();
  @Local private showProjectContextMenu: boolean = false;
  private boundProjectId: string = '';
  private readonly projectContextMenuOpts: ContextMenuOptions = orbitNativeContextMenuOptions(
    (): void => {
      this.showProjectContextMenu = false;
    }
  );

  aboutToAppear(): void {
    this.boundProjectId = this.projectGroup.id;
  }

  aboutToReuse(): void {
    this.boundProjectId = this.projectGroup.id;
    this.showProjectContextMenu = false;
  }

  aboutToRecycle(): void {
    this.showProjectContextMenu = false;
  }

  aboutToDisappear(): void {
    this.showProjectContextMenu = false;
  }

  @Monitor('projectGroup')
  onProjectGroupChanged(_mon: IMonitor): void {
    const nextId = this.projectGroup.id;
    if (nextId !== this.boundProjectId) {
      this.boundProjectId = nextId;
      this.showProjectContextMenu = false;
    }
  }

  @Computed
  get isProjectDraftActive(): boolean {
    return (
      this.store.isNewSessionDraft &&
      this.store.selectedHostId === this.projectGroup.host_id &&
      cwdPathsEquivalent(this.projectGroup.primary_cwd, this.store.activeCwd)
    );
  }

  @Computed
  get projectHost(): HostCardDto | null {
    const hosts = this.store.hosts;
    const targetId = this.projectGroup.host_id;
    for (let i = 0; i < hosts.length; i += 1) {
      if (hosts[i].host_id === targetId) {
        return hosts[i];
      }
    }
    return null;
  }

  @Computed
  get rawHostDisplayName(): string {
    if (this.store.hosts.length <= 1) {
      return '';
    }
    const host = this.projectHost;
    return host !== null ? host.display_name.trim() : '';
  }

  @Computed
  get compactHostLabel(): string {
    const raw = this.rawHostDisplayName;
    if (raw.length === 0) {
      return '';
    }
    const names = this.hostDisplayNames.length > 0
      ? this.hostDisplayNames
      : collectHostDisplayNames(this.store.hosts);
    return formatCompactSidebarHostLabel(raw, names);
  }

  @Computed
  get projectRowShrink(): SidebarProjectRowShrinkSpec {
    return resolveSidebarProjectRowShrink(this.projectGroup.name, this.compactHostLabel);
  }

  @Computed
  get collapsedSignal(): OrbitCollapsedProjectSignal {
    if (!this.isCollapsed) {
      return 'none';
    }
    const list = this.projectGroup.conversations;
    if (list.length === 0) {
      return 'none';
    }
    let hasRunning = false;
    let hasUnread = false;
    let hasTimer = false;
    for (let i = 0; i < list.length; i += 1) {
      const item = list[i];
      const ag = item.agent;
      if (ag.is_awaiting_permission) {
        return 'approval';
      }
      const state: OrbitSidebarRowDisplayState = resolveSidebarRowDisplayState(
        ag,
        item.is_unread,
        false
      );
      if (state.rowStatus === 'running' || ag.has_running_subagents === true) {
        hasRunning = true;
      } else if (!hasRunning && state.isUnread) {
        hasUnread = true;
      } else if (!hasRunning && !hasUnread && state.hasArmedTimers) {
        hasTimer = true;
      }
    }
    if (hasRunning) {
      return 'running';
    }
    if (hasUnread) {
      return 'unread';
    }
    if (hasTimer) {
      return 'timer';
    }
    return 'count';
  }

  @Computed
  get collapsedSignalA11yModifier(): OrbitSidebarA11yDescModifier {
    if (this.collapsedSignal === 'approval') {
      return SIDEBAR_A11Y_DESC_APPROVAL;
    }
    if (this.collapsedSignal === 'running') {
      return SIDEBAR_A11Y_DESC_WORKING;
    }
    if (this.collapsedSignal === 'timer') {
      return SIDEBAR_A11Y_DESC_TIMER;
    }
    return SIDEBAR_A11Y_DESC_NONE;
  }

  private canShowReconnect(): boolean {
    const host = this.projectHost;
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
        fontColor: ORBIT_COLOR.fgSecondary,
        action: (): void => {
          // User canceled project deletion.
        }
      },
      secondaryButton: {
        value: $r('app.string.common_delete'),
        fontColor: ORBIT_COLOR.statusDanger,
        action: (): void => {
          this.store.deleteProject(proj);
        }
      }
    });
  }

  @Builder
  private renderMenuAction(params: OrbitMenuActionParams): void {
    OrbitMenuActionRow({
      icon: params.icon,
      symbol: params.symbol,
      symbolWeight: params.symbolWeight ?? FontWeight.Normal,
      iconColor: params.iconColor,
      label: params.label,
      labelColor: params.labelColor,
      labelInfo: params.labelInfo,
      selected: params.selected ?? false,
      iconSize: params.iconSize ??
        (params.symbol !== undefined ? OrbitTokens.MENU_SYMBOL_SIZE : OrbitTokens.MENU_ICON_SIZE),
      minRowHeight: params.minRowHeight ?? OrbitTokens.HEADER_MENU_ITEM_HEIGHT
    })
  }

  @Builder
  private renderProjectContextMenu() {
    // Aligned 1:1 with Desktop `SharedProjectMenu` (`apps/desktop/src/components/sidebar/sidebar-menus.tsx`)
    Menu() {
      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.pencil_line'),
            iconColor: ORBIT_COLOR.iconPrimary,
            label: $r('app.string.common_rename')
          });
        })
          .attributeModifier(orbitNativeHeaderMenuItem(false))
          .onClick((): void => {
            this.showProjectContextMenu = false;
            this.store.openRenameProjectSheet(this.projectGroup);
          })

        MenuItem(() => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.doc_text_on_doc_text'),
            iconColor: ORBIT_COLOR.iconPrimary,
            label: $r('app.string.sidebar_copyPath')
          });
        })
          .attributeModifier(orbitNativeHeaderMenuItem(false))
          .onClick((): void => {
            this.showProjectContextMenu = false;
            this.store.copyToClipboard(this.projectGroup.primary_cwd, '');
            this.store.showToastResource($r('app.string.sidebar_copiedProjectPath'), false);
          })

        if (this.canShowReconnect()) {
          MenuItem(() => {
            this.renderMenuAction({
              symbol: $r('sys.symbol.arrow_clockwise'),
              iconColor: ORBIT_COLOR.iconPrimary,
              label: $r('app.string.banner_reconnect')
            });
          })
            .attributeModifier(orbitNativeHeaderMenuItem(false))
            .onClick((): void => {
              this.showProjectContextMenu = false;
              this.store.reconnectHost(this.projectGroup.host_id);
            })
        }
      }

      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.folder_badge_plus'),
            iconColor: ORBIT_COLOR.iconPrimary,
            label: $r('app.string.sidebar_newThreadGroup')
          });
        })
          .attributeModifier(orbitNativeHeaderMenuItem(false))
          .onClick((): void => {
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
              symbol: $r('sys.symbol.wand_and_stars'),
              iconColor: ORBIT_COLOR.iconPrimary,
              label: $r('app.string.sidebar_organizeThreads')
            });
          })
            .attributeModifier(orbitNativeHeaderMenuItem(false))
            .onClick((): void => {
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
            symbol: $r('sys.symbol.trash'),
            iconColor: ORBIT_COLOR.statusDanger,
            label: $r('app.string.common_delete'),
            labelColor: ORBIT_COLOR.statusDanger
          });
        })
          .attributeModifier(orbitNativeHeaderMenuItem(false))
          .onClick((): void => {
            this.showProjectContextMenu = false;
            this.confirmDeleteProject();
          })
      }
    }
    .attributeModifier(orbitNativeHeaderMenu(ORBIT_COLOR, OrbitTokens.MENU_WIDTH_SIDEBAR))
  }

  build() {
    Row({ space: OrbitTokens.SPACE_SM }) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Stack({ alignContent: Alignment.Center }) {
          SymbolGlyph($r('sys.symbol.folder'))
            .fontSize(OrbitTokens.SIDEBAR_SYMBOL_SIZE)
            .minFontScale(1)
            .maxFontScale(1)
            .fontWeight(this.isProjectDraftActive ? FontWeight.Medium : FontWeight.Normal)
            .fontColor([
              this.isProjectDraftActive
                ? ORBIT_COLOR.accentPrimary
                : (this.isCollapsed ? ORBIT_COLOR.fgMuted : ORBIT_COLOR.iconSecondary)
            ])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .accessibilityLevel('no')
        }
        .width(OrbitTokens.SPACE_LG)
        .height(OrbitTokens.MENU_ICON_SLOT_SIZE)
        .flexShrink(0)
        .accessibilityLevel('no')

        Row({ space: 0 }) {
          Text(this.projectGroup.name)
            .attributeModifier(
              orbitTextSubhead(
                ORBIT_COLOR.fgPrimary,
                this.isProjectDraftActive ? FontWeight.Bold : FontWeight.Medium
              )
            )
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .wordBreak(WordBreak.BREAK_ALL)
            .constraintSize({ minWidth: this.projectRowShrink.titleMinWidthVp })
            .flexShrink(this.projectRowShrink.titleFlexShrink)

          if (this.compactHostLabel.length > 0) {
            Row()
              .width(OrbitTokens.DOT_SIZE)
              .height(OrbitTokens.DOT_SIZE)
              .borderRadius(OrbitTokens.DOT_SIZE / 2)
              .backgroundColor(resolveHostStatusColor(this.projectHost))
              .margin({
                left: OrbitTokens.SPACE_SM,
                right: OrbitTokens.SPACE_XS
              })
              .flexShrink(0)
              .accessibilityLevel('no')

            Text(this.compactHostLabel)
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .ellipsisMode(EllipsisMode.CENTER)
              .wordBreak(WordBreak.BREAK_ALL)
              .constraintSize({
                minWidth: this.projectRowShrink.hostMinWidthVp,
                maxWidth: '65%'
              })
              .flexShrink(this.projectRowShrink.hostFlexShrink)
              .accessibilityText(this.rawHostDisplayName)
          }
        }
        .layoutWeight(1)
        .justifyContent(FlexAlign.Start)
        .alignItems(VerticalAlign.Center)
        .clip(true)

        if (this.collapsedSignal === 'approval') {
          Row()
            .width(OrbitTokens.DOT_SIZE)
            .height(OrbitTokens.DOT_SIZE)
            .borderRadius(3)
            .backgroundColor(ORBIT_COLOR.statusWarning)
            .flexShrink(0)
            .accessibilityLevel('no')
        } else if (this.collapsedSignal === 'running') {
          OrbitSpinner({
            spinnerSize: 13,
            tone: 'secondary'
          })
        } else if (this.collapsedSignal === 'unread') {
          Row()
            .width(OrbitTokens.DOT_SIZE)
            .height(OrbitTokens.DOT_SIZE)
            .borderRadius(3)
            .backgroundColor(ORBIT_COLOR.unreadBadge)
            .flexShrink(0)
            .accessibilityLevel('no')
        } else if (this.collapsedSignal === 'timer') {
          SymbolGlyph($r('sys.symbol.alarm'))
            .fontSize(13)
            .minFontScale(1)
            .maxFontScale(1)
            .fontWeight(FontWeight.Normal)
            .fontColor([ORBIT_COLOR.fgMuted])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .flexShrink(0)
            .accessibilityLevel('no')
        } else if (this.collapsedSignal === 'count') {
          Text(`${this.projectGroup.conversations.length}`)
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
            .fontFeature('"tnum" 1')
            .maxLines(1)
            .flexShrink(0)
        }
      }
      .layoutWeight(1)
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true)
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .accessibilitySelected(this.isProjectDraftActive)
      .accessibilityStateDescription(
        this.isCollapsed ? $r('app.string.action_expand') : $r('app.string.action_collapse')
      )
      .attributeModifier(this.collapsedSignalA11yModifier)

      Button({ type: ButtonType.Circle, stateEffect: true }) {
        SymbolGlyph($r('sys.symbol.plus'))
          .fontSize(OrbitTokens.SIDEBAR_SYMBOL_SIZE)
          .minFontScale(1)
          .maxFontScale(1)
          .fontWeight(FontWeight.Normal)
          .fontColor([ORBIT_COLOR.iconSecondary])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .accessibilityLevel('no')
      }
      .width(OrbitTokens.HIT_COMPACT)
      .height(OrbitTokens.HIT_COMPACT)
      .padding(0)
      .backgroundColor(Color.Transparent)
      .hoverEffect(HoverEffect.Highlight)
      .flexShrink(0)
      .accessibilityText($r('app.string.sidebar_newConversationInTarget', this.projectGroup.name))
      .onClick((): void => {
        if (this.store.shellStore.shouldSuppressSidebarTap()) {
          return;
        }
        dismissHarmonyKeyboard(this.getUIContext());
        this.store.startNewSessionDraft(this.projectGroup.primary_cwd, this.projectGroup.host_id);
      }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
    }
    .width('100%')
    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
    .padding({
      left: OrbitTokens.SPACE_SM,
      right: OrbitTokens.SPACE_SM,
      top: 0,
      bottom: 0
    })
    .attributeModifier(
      orbitInteractiveRowBg(
        this.isProjectDraftActive
          ? ORBIT_COLOR.subtleSurface
          : Color.Transparent,
        ORBIT_COLOR.headerBtnPressed
      )
    )
    .hoverEffect(HoverEffect.Highlight)
    .borderRadius(OrbitTokens.RADIUS_MD)
    .alignItems(VerticalAlign.Center)
    .onClick((): void => {
      if (this.showProjectContextMenu || this.store.shellStore.shouldSuppressSidebarTap()) {
        return;
      }
      dismissHarmonyKeyboard(this.getUIContext());
      OrbitTheme.animateDisclosure(
        this.getUIContext(),
        this.store.shellStore.reducedMotion,
        (): void => {
          this.store.toggleProjectCollapsed(this.projectGroup.id);
        }
      );
    }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
    .priorityGesture(
      LongPressGesture({ repeat: false, duration: OrbitTokens.LONG_PRESS_DURATION_MS })
        .onAction((): void => {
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
      this.projectContextMenuOpts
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
    Row() {
      Row() {
        Text(
          this.isMoreExpanded
            ? $r('app.string.common_showLess')
            : $r('app.string.common_showMore', this.hiddenCount)
        )
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
      .padding({
        left: OrbitTokens.SPACE_SM + OrbitTokens.SPACE_LG + OrbitTokens.SPACE_SM,
        right: OrbitTokens.SPACE_SM,
        top: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
      .borderRadius(OrbitTokens.RADIUS_MD)
      .attributeModifier(
        orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed)
      )
      .hoverEffect(HoverEffect.Highlight)
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true)
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .onClick((): void => {
        if (this.store.shellStore.shouldSuppressSidebarTap()) {
          return;
        }
        if (this.projectId.length > 0) {
          OrbitTheme.animateDisclosure(
            this.getUIContext(),
            this.store.shellStore.reducedMotion,
            (): void => {
              this.store.toggleProjectMoreExpanded(this.projectId);
            }
          );
        }
      }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
    }
    .width('100%')
    .padding({ left: OrbitTokens.SPACE_MD })
  }
}

@ComponentV2
struct OrbitSidebarConversationRow {
  @Param @Require conv: SidebarConversationDto;
  @Param showWorkspaceHint: boolean = false;
  @Param indentLeft: number = 0;
  @Param timeAnchorMs: number = 0;
  @Param hostDisplayNames: string[] = [];
  @Param modelLabelIndex: OrbitProviderModelLabelIndex | undefined = undefined;

  private readonly store: OrbitHarmonyStore = orbitRuntime();
  @Local private showSessionContextMenu: boolean = false;
  private boundConvKey: string = '';
  private readonly contextMenuOpts: ContextMenuOptions = orbitNativeContextMenuOptions(
    (): void => {
      this.showSessionContextMenu = false;
    }
  );

  private currentConvKey(): string {
    return `${this.conv.host_id}::${this.conv.agent.agent_id}`;
  }

  aboutToAppear(): void {
    this.boundConvKey = this.currentConvKey();
  }

  aboutToReuse(): void {
    this.boundConvKey = this.currentConvKey();
    this.showSessionContextMenu = false;
  }

  aboutToRecycle(): void {
    this.showSessionContextMenu = false;
  }

  aboutToDisappear(): void {
    this.showSessionContextMenu = false;
  }

  @Monitor('conv')
  onConvChanged(_mon: IMonitor): void {
    const nextKey = this.currentConvKey();
    if (nextKey !== this.boundConvKey) {
      this.boundConvKey = nextKey;
      this.showSessionContextMenu = false;
    }
  }

  @Computed
  get isRowSelected(): boolean {
    return (
      !this.store.isNewSessionDraft &&
      !this.store.showPersonalAgentSetup &&
      this.store.selectedHostId === this.conv.host_id &&
      this.store.selectedAgentId === this.conv.agent.agent_id
    );
  }

  @Computed
  get rowDisplayState(): OrbitSidebarRowDisplayState {
    return resolveSidebarRowDisplayState(
      this.conv.agent,
      this.conv.is_unread,
      this.isRowSelected
    );
  }

  @Computed
  get conversationTitle(): string {
    const title = this.conv.agent.title.trim();
    return title.length > 0 ? title : formatProviderLabel(this.conv.agent.provider);
  }

  @Computed
  get conversationModel(): string {
    if (this.modelLabelIndex !== undefined) {
      return resolveCompactAgentModelLabelFromIndex(this.conv.agent, this.modelLabelIndex);
    }
    const rev = this.store.fleetStore.hostDetailRevision;
    if (rev < 0) {
      return '';
    }
    const detail = this.store.fleetStore.getCachedHostDetail(this.conv.host_id);
    const catalogs = detail !== null ? detail.provider_catalogs : [];
    return resolveCompactAgentModelLabel(this.conv.agent, catalogs);
  }

  @Computed
  get conversationEffort(): string {
    return resolveAgentEffortDisplay(this.conv.agent);
  }

  @Computed
  get conversationFallbackLabel(): string {
    return resolveAgentFallbackLabel(this.conv.agent);
  }

  @Computed
  get updatedAtMs(): number {
    return parseRfc3339Ms(this.conv.agent.updated_at_rfc3339);
  }

  @Computed
  get relativeTimeResource(): ResourceStr {
    const ms = this.updatedAtMs;
    if (ms <= 0) {
      return '';
    }
    const nowMs = this.timeAnchorMs > 0 ? this.timeAnchorMs : Date.now();
    return compactTimeSpecToResource(resolveRelativeTimeSpec(ms, nowMs));
  }

  @Computed
  get secondaryMetaText(): string {
    if (!this.showWorkspaceHint) {
      return '';
    }
    const folder = basenameOfPath(this.conv.agent.cwd);
    const hosts = this.store.hosts;
    if (hosts.length > 1) {
      const host = this.store.fleetStore.getHostById(this.conv.host_id);
      if (host !== null) {
        const allNames = this.hostDisplayNames.length > 0
          ? this.hostDisplayNames
          : collectHostDisplayNames(hosts);
        const compactHost = formatCompactSidebarHostLabel(host.display_name, allNames);
        if (compactHost.length > 0) {
          return folder.length > 0 ? `${compactHost} · ${folder}` : compactHost;
        }
      }
    }
    return folder;
  }

  @Builder
  private renderMenuAction(params: OrbitMenuActionParams): void {
    OrbitMenuActionRow({
      icon: params.icon,
      symbol: params.symbol,
      symbolWeight: params.symbolWeight ?? FontWeight.Normal,
      iconColor: params.iconColor,
      label: params.label,
      labelColor: params.labelColor,
      labelInfo: params.labelInfo,
      selected: params.selected ?? false,
      iconSize: params.iconSize ??
        (params.symbol !== undefined ? OrbitTokens.MENU_SYMBOL_SIZE : OrbitTokens.MENU_ICON_SIZE),
      minRowHeight: params.minRowHeight ?? OrbitTokens.HEADER_MENU_ITEM_HEIGHT
    })
  }

  @Builder
  private renderSessionContextMenu() {
    Menu() {
      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuAction({
            symbol: this.conv.is_pinned ? $r('sys.symbol.pin_slash') : $r('sys.symbol.pin'),
            iconColor: ORBIT_COLOR.iconPrimary,
            label: this.conv.is_pinned ? $r('app.string.sidebar_unpin') : $r('app.string.sidebar_pin')
          });
        })
          .attributeModifier(orbitNativeHeaderMenuItem(false))
          .onClick((): void => {
            this.showSessionContextMenu = false;
            this.store.togglePinThread(this.conv.host_id, this.conv.agent.agent_id);
          })

        MenuItem(() => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.pencil_line'),
            iconColor: ORBIT_COLOR.iconPrimary,
            label: $r('app.string.header_rename_session')
          });
        })
          .attributeModifier(orbitNativeHeaderMenuItem(false))
          .onClick((): void => {
            this.showSessionContextMenu = false;
            this.store.triggerHapticPreset('selection');
            this.store.openRenameSessionSheet(
              this.conv.host_id,
              this.conv.agent.agent_id,
              this.conv.agent.title
            );
          })

        if (this.rowDisplayState.isUnread) {
          MenuItem(() => {
            this.renderMenuAction({
              symbol: $r('sys.symbol.checkmark_circle'),
              iconColor: ORBIT_COLOR.iconPrimary,
              label: $r('app.string.sidebar_markRead')
            });
          })
            .attributeModifier(orbitNativeHeaderMenuItem(false))
            .onClick((): void => {
              this.showSessionContextMenu = false;
              this.store.markAgentRead(this.conv.host_id, this.conv.agent.agent_id);
            })
        } else {
          MenuItem(() => {
            this.renderMenuAction({
              symbol: $r('sys.symbol.circle'),
              iconColor: ORBIT_COLOR.iconPrimary,
              label: $r('app.string.sidebar_markUnread')
            });
          })
            .attributeModifier(orbitNativeHeaderMenuItem(false))
            .onClick((): void => {
              this.showSessionContextMenu = false;
              this.store.markAgentUnread(this.conv.host_id, this.conv.agent.agent_id);
            })
        }

        MenuItem(() => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.plus'),
            iconColor: ORBIT_COLOR.iconPrimary,
            label: $r('app.string.sidebar_newSessionHere')
          });
        })
          .attributeModifier(orbitNativeHeaderMenuItem(false))
          .onClick((): void => {
            this.showSessionContextMenu = false;
            this.store.startNewSessionDraft(this.conv.agent.cwd, this.conv.host_id);
          })

        MenuItem(() => {
          this.renderMenuAction({
            icon: OrbitGlyph.FILE_DIFF,
            iconColor: ORBIT_COLOR.iconPrimary,
            label: $r('app.string.nav_git_review')
          });
        })
          .attributeModifier(orbitNativeHeaderMenuItem(false))
          .onClick((): void => {
            this.showSessionContextMenu = false;
            this.store.inspectGitDiffForCwd(this.conv.agent.cwd, this.conv.host_id);
          })

        MenuItem(() => {
          this.renderMenuAction({
            icon: OrbitGlyph.TERMINAL_SQUARE,
            iconColor: ORBIT_COLOR.iconPrimary,
            label: $r('app.string.nav_terminal')
          });
        })
          .attributeModifier(orbitNativeHeaderMenuItem(false))
          .onClick((): void => {
            this.showSessionContextMenu = false;
            this.store.openPtyTerminalInCwd(this.conv.agent.cwd, this.conv.host_id);
          })

        MenuItem(() => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.doc_text_on_doc_text'),
            iconColor: ORBIT_COLOR.iconPrimary,
            label: $r('app.string.sidebar_copyPath')
          });
        })
          .attributeModifier(orbitNativeHeaderMenuItem(false))
          .onClick((): void => {
            this.showSessionContextMenu = false;
            this.store.copyToClipboard(this.conv.agent.cwd, '');
          })
      }

      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.archivebox'),
            iconColor: ORBIT_COLOR.iconSecondary,
            label: $r('app.string.common_archive')
          });
        })
          .attributeModifier(orbitNativeHeaderMenuItem(false))
          .onClick((): void => {
            this.showSessionContextMenu = false;
            this.store.archiveSession(this.conv.agent.agent_id, this.conv.host_id);
          })
      }
    }
    .attributeModifier(orbitNativeHeaderMenu(ORBIT_COLOR, OrbitTokens.MENU_WIDTH_SIDEBAR))
  }

  build() {
    Row() {
      Row() {
        OrbitAgentListItem({
          variant: 'row',
          leadingMode: 'signal',
          showStatusText: false,
          title: this.conversationTitle,
          status: this.rowDisplayState.rowStatus,
          avatarSeedKey: this.conv.agent.agent_id,
          provider: this.conv.agent.provider,
          modelLabel: this.conversationModel,
          effortLabel: this.conversationEffort,
          agentLabel: this.conversationFallbackLabel,
          secondaryMeta: this.secondaryMetaText,
          titleTrailingText: this.relativeTimeResource,
          isUnread: this.rowDisplayState.isUnread,
          isManualUnread: this.conv.agent.attention === 'manual_unread',
          hasArmedTimers: this.rowDisplayState.hasArmedTimers,
          isWorktree: this.conv.is_worktree,
          isSelected: this.isRowSelected,
          onItemClick: (): void => {
            if (this.showSessionContextMenu || this.store.shellStore.shouldSuppressSidebarTap()) {
              return;
            }
            dismissHarmonyKeyboard(this.getUIContext());
            this.store.selectAgentOnHost(this.conv.host_id, this.conv.agent.agent_id, true);
          }
        })
      }
      .width('100%')
      .borderRadius(OrbitTokens.RADIUS_MD)
      .priorityGesture(
        LongPressGesture({ repeat: false, duration: OrbitTokens.LONG_PRESS_DURATION_MS })
          .onAction((): void => {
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
        this.contextMenuOpts
      )
    }
    .width('100%')
    .padding({ left: this.indentLeft })
  }
}

@ComponentV2
export struct FleetSidebar {
  @Param topBarRowHeightVp: number = OrbitTokens.TOP_BAR_HEIGHT;
  private readonly store: OrbitHarmonyStore = orbitRuntime();
  @Local private fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;
  @Local private shellStore: OrbitShellStore = orbitRuntime().shellStore;
  private autoRevalidate: OrbitAutoRevalidateController | null = null;
  @Local private searchFocused: boolean = false;
  @Local private sidebarTimeAnchorMs: number = Date.now();
  private searchDebounceTimerId: number = -1;
  private readonly sortFilterMenuOpts: MenuOptions = orbitNativeMenuOptions(Placement.BottomRight);
  private readonly addProjectMenuOpts: MenuOptions = orbitNativeMenuOptions(Placement.BottomRight);

  private currentRevalidateScope(): string {
    return this.fleetStore.selectedHostId.length > 0 ? this.fleetStore.selectedHostId : '__fleet__';
  }

  private ensureAutoRevalidate(): OrbitAutoRevalidateController {
    if (this.autoRevalidate === null) {
      this.autoRevalidate = createOrbitAutoRevalidateController({
        scopeKey: this.currentRevalidateScope(),
        focusCooldownMs: 10_000,
        pollIntervalMs: 15_000,
        shouldSkip: (): boolean => !this.shellStore.sidebarOpen || this.shellStore.isFullScreenPagePresented,
        onRevalidate: async (): Promise<void> => {
          this.sidebarTimeAnchorMs = Date.now();
          await this.store.revalidateFleetAsync(false);
        }
      });
    }
    return this.autoRevalidate;
  }

  private syncAutoRevalidateVisibility(): void {
    const visible = this.shellStore.sidebarOpen && !this.shellStore.isFullScreenPagePresented;
    this.ensureAutoRevalidate().setVisible(visible);
  }

  aboutToAppear(): void {
    this.sidebarTimeAnchorMs = Date.now();
    this.syncAutoRevalidateVisibility();
  }

  aboutToDisappear(): void {
    this.clearSearchDebounceTimer();
    if (this.searchFocused) {
      this.searchFocused = false;
      this.store.shellStore.setTextInputFocused(false);
    }
    this.autoRevalidate?.dispose();
    this.autoRevalidate = null;
  }

  @Monitor('fleetStore.selectedHostId')
  onSelectedHostChanged(_mon: IMonitor): void {
    this.autoRevalidate?.update({ scopeKey: this.currentRevalidateScope() });
  }

  @Monitor('fleetStore.fleetRevision', 'fleetStore.hostDetailRevision', 'fleetStore.sidebarView')
  onSidebarDataRefreshed(_mon: IMonitor): void {
    this.sidebarTimeAnchorMs = Date.now();
  }

  @Monitor('shellStore.sidebarOpen', 'shellStore.isFullScreenPagePresented')
  onSidebarOpenChanged(_mon: IMonitor): void {
    if (this.shellStore.sidebarOpen) {
      this.sidebarTimeAnchorMs = Date.now();
    }
    this.syncAutoRevalidateVisibility();
  }

  private clearSearchDebounceTimer(): void {
    if (this.searchDebounceTimerId !== -1) {
      clearTimeout(this.searchDebounceTimerId);
      this.searchDebounceTimerId = -1;
    }
  }

  private handleSearchChange(val: string): void {
    if (val === this.store.sidebarSearchQuery) {
      return;
    }
    this.clearSearchDebounceTimer();
    this.fleetStore.setSidebarSearchQuery(val);
    if (val.length === 0) {
      this.store.refreshSidebar();
      return;
    }
    this.searchDebounceTimerId = setTimeout((): void => {
      this.searchDebounceTimerId = -1;
      this.store.refreshSidebar();
    }, SIDEBAR_SEARCH_DEBOUNCE_MS);
  }

  private flushSidebarSearchQuery(val: string): void {
    const hadPending = this.searchDebounceTimerId !== -1;
    this.clearSearchDebounceTimer();
    if (val !== this.store.sidebarSearchQuery) {
      this.fleetStore.setSidebarSearchQuery(val);
      this.store.refreshSidebar();
    } else if (hadPending) {
      this.store.refreshSidebar();
    }
  }

  @Computed
  get normalizedQuery(): string {
    return this.store.sidebarSearchQuery.trim().toLowerCase();
  }

  @Computed
  get fleetHealth(): OrbitFleetHealthSummary {
    return computeOrbitFleetHealth(this.fleetStore.hosts);
  }

  @Computed
  get hostDisplayNames(): string[] {
    return collectHostDisplayNames(this.fleetStore.hosts);
  }

  @Computed
  get modelLabelIndexByHost(): OrbitHostModelLabelIndexMap {
    const rev = this.fleetStore.hostDetailRevision;
    const hosts = this.fleetStore.hosts;
    const out: OrbitHostModelLabelIndexMap = new Map<string, OrbitProviderModelLabelIndex>();
    if (rev < 0) {
      return out;
    }
    for (let i = 0; i < hosts.length; i += 1) {
      const hostId = hosts[i].host_id;
      const detail = this.fleetStore.getCachedHostDetail(hostId);
      if (detail !== null && detail.provider_catalogs.length > 0) {
        out.set(hostId, buildProviderModelLabelIndex(detail.provider_catalogs));
      }
    }
    return out;
  }

  @Computed
  get archivedSessionCount(): number {
    return this.store.totalArchivedSessionsCount();
  }

  @Computed
  get effectiveSidebarKeyboardHeightVp(): number {
    const kb = this.store.keyboardHeightVp;
    if (kb <= 0) {
      return 0;
    }
    if (
      this.shellStore.isStandardSheetPresented ||
      this.shellStore.isFullScreenPagePresented ||
      this.shellStore.isLightboxPresented ||
      this.shellStore.isExternalBrowserPresented
    ) {
      return 0;
    }
    if (this.shellStore.breakpoint === 'sm') {
      if (!this.shellStore.sidebarOpen || this.store.sidePanelStore.isOpen) {
        return 0;
      }
      return kb;
    }
    return this.searchFocused ? kb : 0;
  }

  private singleHostFooterLabel(): string {
    if (this.store.hosts.length === 0) {
      return '';
    }
    const name = this.store.hosts[0].display_name.trim();
    return name.length > 0 ? name : this.store.hosts[0].host_id;
  }

  private fleetHealthDotColor(health: OrbitFleetHealthSummary): ResourceColor {
    if (health.totalCount > 0 && health.onlineCount === health.totalCount) {
      return ORBIT_COLOR.statusDirect;
    }
    if (health.onlineCount > 0 || health.connectingCount > 0) {
      return ORBIT_COLOR.statusWarning;
    }
    return ORBIT_COLOR.statusDanger;
  }

  private fleetHealthA11yLabel(health: OrbitFleetHealthSummary): Resource {
    if (health.totalCount > 1) {
      return $r('app.string.sidebar_hostsOnline', health.onlineCount, health.totalCount);
    }
    if (health.connectingCount > 0) {
      return $r('app.string.sidebar_connectingToHost');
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
      symbol: params.symbol,
      symbolWeight: params.symbolWeight ?? FontWeight.Normal,
      iconColor: params.iconColor,
      label: params.label,
      labelColor: params.labelColor,
      labelInfo: params.labelInfo,
      selected: params.selected ?? false,
      iconSize: params.iconSize ??
        (params.symbol !== undefined ? OrbitTokens.MENU_SYMBOL_SIZE : OrbitTokens.MENU_ICON_SIZE),
      minRowHeight: params.minRowHeight ?? OrbitTokens.HEADER_MENU_ITEM_HEIGHT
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
        this.renderMenuHeader($r('app.string.sidebar_sortBy'), true);
        MenuItem(() => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.clock'),
            iconColor: ORBIT_COLOR.iconPrimary,
            label: $r('app.string.sidebar_sortRecent'),
            selected: this.store.sidebarProjectSort === 'recent'
          });
        })
          .attributeModifier(orbitNativeHeaderMenuItem(false))
          .accessibilitySelected(this.store.sidebarProjectSort === 'recent')
          .onClick((): void => {
            this.store.setSidebarProjectSort('recent');
          })

        MenuItem(() => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.list_letter'),
            iconColor: ORBIT_COLOR.iconPrimary,
            label: $r('app.string.sidebar_sortName'),
            selected: this.store.sidebarProjectSort === 'alphabetical' || this.store.sidebarProjectSort === 'name'
          });
        })
          .attributeModifier(orbitNativeHeaderMenuItem(false))
          .accessibilitySelected(
            this.store.sidebarProjectSort === 'alphabetical' || this.store.sidebarProjectSort === 'name'
          )
          .onClick((): void => {
            this.store.setSidebarProjectSort('alphabetical');
          })

        MenuItem(() => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.text_and_arrow_up_and_down'),
            iconColor: ORBIT_COLOR.iconPrimary,
            label: $r('app.string.sidebar_sortCustom'),
            selected: this.store.sidebarProjectSort === 'manual'
          });
        })
          .attributeModifier(orbitNativeHeaderMenuItem(false))
          .accessibilitySelected(this.store.sidebarProjectSort === 'manual')
          .onClick((): void => {
            this.store.setSidebarProjectSort('manual');
          })
      }

      MenuItemGroup() {
        this.renderMenuHeader($r('app.string.sidebar_show'), false);
        MenuItem(() => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.list_bullet'),
            iconColor: ORBIT_COLOR.iconPrimary,
            label: $r('app.string.sidebar_filterAll'),
            selected: this.store.sidebarThreadFilter === 'all'
          });
        })
          .attributeModifier(orbitNativeHeaderMenuItem(false))
          .accessibilitySelected(this.store.sidebarThreadFilter === 'all')
          .onClick((): void => {
            this.store.setSidebarThreadFilter('all');
          })

        MenuItem(() => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.smallcircle_filled_circle'),
            iconColor: ORBIT_COLOR.iconPrimary,
            label: $r('app.string.sidebar_filterActiveUnread'),
            selected: this.store.sidebarThreadFilter === 'active_unread'
          });
        })
          .attributeModifier(orbitNativeHeaderMenuItem(false))
          .accessibilitySelected(this.store.sidebarThreadFilter === 'active_unread')
          .onClick((): void => {
            this.store.setSidebarThreadFilter('active_unread');
          })
      }

      if (this.store.hosts.length > 0) {
        MenuItemGroup() {
          MenuItem(() => {
            this.renderMenuAction({
              symbol: $r('sys.symbol.archivebox'),
              iconColor: ORBIT_COLOR.iconPrimary,
              label: $r('app.string.sidebar_archived'),
              labelInfo: this.archivedSessionCount > 0 ? `${this.archivedSessionCount}` : undefined
            });
          })
            .attributeModifier(orbitNativeHeaderMenuItem(false))
            .onClick((): void => {
              dismissHarmonyKeyboard(this.getUIContext());
              this.store.openArchivedSessions();
            })
        }
      }
    }
    .attributeModifier(orbitNativeHeaderMenu(ORBIT_COLOR, OrbitTokens.MENU_WIDTH_SIDEBAR))
  }

  @Builder
  private renderAddProjectHostMenu() {
    Menu() {
      MenuItemGroup() {
        this.renderMenuHeader($r('app.string.sidebar_add_project_from'), true);
        ForEach(
          this.store.hosts,
          (host: HostCardDto) => {
            MenuItem(() => {
              this.renderMenuAction({
                symbol: $r('sys.symbol.smallcircle_filled_circle'),
                iconColor: resolveHostStatusColor(host),
                iconSize: 14,
                label: formatCompactSidebarHostLabel(host.display_name, this.hostDisplayNames),
                labelInfo: this.hostConnectionResource(host),
                selected: host.host_id === this.store.selectedHostId
              });
            })
              .attributeModifier(orbitNativeHeaderMenuItem(false))
              .accessibilitySelected(host.host_id === this.store.selectedHostId)
              .onClick((): void => {
                this.openBrowseDirectoryForHost(host.host_id);
                this.store.triggerHapticPreset('selection');
              })
          },
          (host: HostCardDto): string => `add_proj_host_${host.host_id}`
        )
      }
    }
    .attributeModifier(orbitNativeHeaderMenu(ORBIT_COLOR, OrbitTokens.MENU_WIDTH_STANDARD))
  }

  @Builder
  private renderConvSwipeActions(conv: SidebarConversationDto) {
    Row({ space: OrbitTokens.SPACE_XS }) {
      Button({ type: ButtonType.Circle, stateEffect: true }) {
        SymbolGlyph(conv.is_pinned ? $r('sys.symbol.pin_slash') : $r('sys.symbol.pin'))
          .fontSize(16)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([ORBIT_COLOR.onAccent])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .width(OrbitTokens.CONTROL_SM)
      .height(OrbitTokens.CONTROL_SM)
      .padding(0)
      .backgroundColor(ORBIT_COLOR.accentPrimaryFill)
      .accessibilityText(conv.is_pinned ? $r('app.string.sidebar_unpin') : $r('app.string.sidebar_pin'))
      .onClick((): void => {
        this.store.triggerHapticPreset('selection');
        this.store.togglePinThread(conv.host_id, conv.agent.agent_id);
      })

      Button({ type: ButtonType.Circle, stateEffect: true }) {
        SymbolGlyph($r('sys.symbol.archivebox'))
          .fontSize(16)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([ORBIT_COLOR.onAccent])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .width(OrbitTokens.CONTROL_SM)
      .height(OrbitTokens.CONTROL_SM)
      .padding(0)
      .backgroundColor(ORBIT_COLOR.statusWarning)
      .accessibilityText($r('app.string.common_archive'))
      .onClick((): void => {
        this.store.triggerHapticPreset('warning');
        this.store.archiveSession(conv.agent.agent_id, conv.host_id);
      })
    }
    .padding({ left: OrbitTokens.SPACE_XS, right: OrbitTokens.SPACE_SM })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private renderSidebarSectionHeader(
    title: ResourceStr,
    color: ResourceColor
  ): void {
    Text(title)
      .attributeModifier(orbitTextMeta(color, FontWeight.Medium))
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_LG,
        bottom: OrbitTokens.SPACE_XS
      })
  }

  @Builder
  private renderAddProjectIcon(): void {
    SymbolGlyph($r('sys.symbol.folder_badge_plus'))
      .fontSize(OrbitTokens.SIDEBAR_SYMBOL_SIZE)
      .minFontScale(1)
      .maxFontScale(1)
      .fontWeight(FontWeight.Normal)
      .fontColor([
        this.store.showDirBrowser
          ? ORBIT_COLOR.accentPrimary
          : ORBIT_COLOR.iconSecondary
      ])
      .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      .accessibilityLevel('no')
  }

  @Builder
  private renderPrimaryNavEntries() {
    Column({ space: OrbitTokens.SPACE_MICRO }) {
      // 1. Automations row (matches Desktop top global nav order)
      Row({ space: OrbitTokens.SPACE_SM }) {
        Stack({ alignContent: Alignment.Center }) {
          SymbolGlyph($r('sys.symbol.clock'))
            .fontSize(OrbitTokens.SIDEBAR_SYMBOL_SIZE)
            .minFontScale(1)
            .maxFontScale(1)
            .fontWeight(this.isAutomationsActive() ? FontWeight.Medium : FontWeight.Normal)
            .fontColor([
              this.isAutomationsActive()
                ? ORBIT_COLOR.iconPrimary
                : ORBIT_COLOR.iconSecondary
            ])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .accessibilityLevel('no')
        }
        .width(OrbitTokens.SPACE_LG)
        .height(OrbitTokens.MENU_ICON_SLOT_SIZE)
        .flexShrink(0)
        .accessibilityLevel('no')

        Text($r('app.string.sidebar_automations'))
          .attributeModifier(
            orbitTextSubhead(
              this.isAutomationsActive()
                ? ORBIT_COLOR.fgPrimary
                : ORBIT_COLOR.fgSecondary,
              this.isAutomationsActive() ? FontWeight.Medium : FontWeight.Normal
            )
          )
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
      .padding({
        left: OrbitTokens.SPACE_SM,
        right: OrbitTokens.SPACE_SM,
        top: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
      .borderRadius(OrbitTokens.RADIUS_MD)
      .attributeModifier(
        orbitInteractiveRowBg(
          this.isAutomationsActive()
            ? ORBIT_COLOR.subtleSurface
            : Color.Transparent,
          ORBIT_COLOR.headerBtnPressed
        )
      )
      .hoverEffect(HoverEffect.Highlight)
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true)
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .accessibilitySelected(this.isAutomationsActive())
      .onClick((): void => {
        if (this.store.shellStore.shouldSuppressSidebarTap()) {
          return;
        }
        dismissHarmonyKeyboard(this.getUIContext());
        this.store.openAutomationsSheet();
      }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)

      // 2. Personal Agent row (matches Desktop top global nav order)
      Row({ space: OrbitTokens.SPACE_SM }) {
        Stack({ alignContent: Alignment.Center }) {
          SymbolGlyph($r('sys.symbol.AI_person'))
            .fontSize(OrbitTokens.SIDEBAR_SYMBOL_SIZE)
            .minFontScale(1)
            .maxFontScale(1)
            .fontWeight(this.isPersonalAgentActive() ? FontWeight.Medium : FontWeight.Normal)
            .fontColor([
              this.isPersonalAgentActive()
                ? ORBIT_COLOR.iconPrimary
                : ORBIT_COLOR.iconSecondary
            ])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .accessibilityLevel('no')
        }
        .width(OrbitTokens.SPACE_LG)
        .height(OrbitTokens.MENU_ICON_SLOT_SIZE)
        .flexShrink(0)
        .accessibilityLevel('no')

        Text($r('app.string.sidebar_personalRouter'))
          .attributeModifier(
            orbitTextSubhead(
              this.isPersonalAgentActive()
                ? ORBIT_COLOR.fgPrimary
                : ORBIT_COLOR.fgSecondary,
              this.isPersonalAgentActive() ? FontWeight.Medium : FontWeight.Normal
            )
          )
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)

        if (this.paNeedsYouCount() > 0) {
          Text(`${this.paNeedsYouCount()}`)
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusWarning, FontWeight.Medium))
            .fontFeature('"tnum" 1')
            .textAlign(TextAlign.Center)
            .maxLines(1)
            .constraintSize({ minWidth: 22 })
            .padding({
              left: 6,
              right: 6,
              top: OrbitTokens.SPACE_MICRO,
              bottom: OrbitTokens.SPACE_MICRO
            })
            .borderRadius(OrbitTokens.RADIUS_XL)
            .backgroundColor(ORBIT_COLOR.statusWarningSoft)
            .flexShrink(0)
            .accessibilityText($r('app.string.sidebar_personalAgentNeedsYou', this.paNeedsYouCount()))
        }
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
      .padding({
        left: OrbitTokens.SPACE_SM,
        right: OrbitTokens.SPACE_SM,
        top: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
      .borderRadius(OrbitTokens.RADIUS_MD)
      .attributeModifier(
        orbitInteractiveRowBg(
          this.isPersonalAgentActive()
            ? ORBIT_COLOR.subtleSurface
            : Color.Transparent,
          ORBIT_COLOR.headerBtnPressed
        )
      )
      .hoverEffect(HoverEffect.Highlight)
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true)
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .accessibilitySelected(this.isPersonalAgentActive())
      .onClick((): void => {
        if (this.store.shellStore.shouldSuppressSidebarTap()) {
          return;
        }
        dismissHarmonyKeyboard(this.getUIContext());
        this.store.openPersonalAgentHome();
      }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)

      Divider()
        .strokeWidth(OrbitTokens.HAIRLINE)
        .color(ORBIT_COLOR.hairline)
        .margin({ top: OrbitTokens.SPACE_SM, left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
    }
    .width('100%')
    .padding({
      left: OrbitTokens.SPACE_SM,
      right: OrbitTokens.SPACE_SM,
      top: OrbitTokens.SPACE_XS,
      bottom: OrbitTokens.SPACE_XS
    })
  }

  @Builder
  private renderProjectsSectionHeader() {
    Row({ space: OrbitTokens.SPACE_XS }) {
      Text($r('app.string.sidebar_projects'))
        .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)

      Stack({ alignContent: Alignment.TopEnd }) {
        Button({ type: ButtonType.Circle, stateEffect: true }) {
          SymbolGlyph($r('sys.symbol.sort'))
            .fontSize(OrbitTokens.SIDEBAR_SYMBOL_SIZE)
            .minFontScale(1)
            .maxFontScale(1)
            .fontWeight(this.hasCustomSortOrFilter() ? FontWeight.Medium : FontWeight.Normal)
            .fontColor([
              this.hasCustomSortOrFilter()
                ? ORBIT_COLOR.accentPrimary
                : ORBIT_COLOR.iconSecondary
            ])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .accessibilityLevel('no')
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(Color.Transparent)
        .hoverEffect(HoverEffect.Highlight)
        .accessibilityText($r('app.string.sidebar_sortAndFilterAria'))
        .accessibilitySelected(this.hasCustomSortOrFilter())
        .bindMenu(this.renderFilterSortMenu(), this.sortFilterMenuOpts)

        if (this.hasCustomSortOrFilter()) {
          Row()
            .width(OrbitTokens.DOT_SIZE + 2)
            .height(OrbitTokens.DOT_SIZE + 2)
            .borderRadius((OrbitTokens.DOT_SIZE + 2) / 2)
            .backgroundColor(ORBIT_COLOR.accentPrimary)
            .border({ width: 1.5, color: ORBIT_COLOR.drawer })
            .margin({ top: 6, right: 6 })
            .hitTestBehavior(HitTestMode.None)
            .accessibilityLevel('no')
        }
      }
      .width(OrbitTokens.HIT_COMPACT)
      .height(OrbitTokens.HIT_COMPACT)
      .flexShrink(0)

      if (this.store.hosts.length > 1) {
        Button({ type: ButtonType.Circle, stateEffect: true }) {
          this.renderAddProjectIcon()
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(Color.Transparent)
        .hoverEffect(HoverEffect.Highlight)
        .accessibilityText($r('app.string.sidebar_browseDirectoryAria'))
        .bindMenu(this.renderAddProjectHostMenu(), this.addProjectMenuOpts)
      } else {
        Button({ type: ButtonType.Circle, stateEffect: true }) {
          this.renderAddProjectIcon()
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(Color.Transparent)
        .hoverEffect(HoverEffect.Highlight)
        .accessibilityText($r('app.string.sidebar_browseDirectoryAria'))
        .onClick((): void => {
          if (this.store.shellStore.shouldSuppressSidebarTap()) {
            return;
          }
          if (this.store.hosts.length === 1) {
            this.store.triggerHapticPreset('selection');
            this.openBrowseDirectoryForHost(this.store.hosts[0].host_id);
          } else {
            dismissHarmonyKeyboard(this.getUIContext());
            this.store.openHostSettings('pair_host');
          }
        }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
      }
    }
    .width('100%')
    .padding({
      left: OrbitTokens.SPACE_LG,
      right: OrbitTokens.SPACE_LG,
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
        .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgMuted, FontWeight.Normal))

      if (this.normalizedQuery.length > 0) {
        Button($r('app.string.sidebar_clearThreadFilter'), { type: ButtonType.Capsule, stateEffect: true })
          .attributeModifier(orbitButtonSubhead(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface))
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .hoverEffect(HoverEffect.Highlight)
          .onClick((): void => {
            if (this.store.shellStore.shouldSuppressSidebarTap()) {
              return;
            }
            this.clearSearchDebounceTimer();
            this.store.triggerHapticPreset('selection');
            if (this.store.sidebarSearchQuery.length > 0) {
              this.store.setSidebarSearchQuery('');
            }
          }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
      } else if (this.store.sidebarThreadFilter !== 'all') {
        Button($r('app.string.sidebar_showAllConversations'), { type: ButtonType.Capsule, stateEffect: true })
          .attributeModifier(orbitButtonSubhead(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface))
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .hoverEffect(HoverEffect.Highlight)
          .onClick((): void => {
            if (this.store.shellStore.shouldSuppressSidebarTap()) {
              return;
            }
            this.store.setSidebarThreadFilter('all');
          }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
      }
    }
    .width('100%')
    .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG, top: OrbitTokens.SPACE_MD })
    .alignItems(HorizontalAlign.Start)
  }

  private resolvedHeaderRowMinHeightVp(): number {
    const paramH = Number.isFinite(this.topBarRowHeightVp) ? this.topBarRowHeightVp : 0;
    const storeH = Number.isFinite(this.shellStore.topBarRowHeightVp) ? this.shellStore.topBarRowHeightVp : 0;
    return Math.max(OrbitTokens.TOP_BAR_HEIGHT, Math.max(paramH, storeH));
  }

  build() {
    Column() {
      // 1. Sidebar Collapse + Search + New Conversation Row (aligned with Stage Header topBarRowHeightVp datum across font scales)
      Row({ space: OrbitTokens.HEADER_BUTTON_GAP }) {
        OrbitHeaderIconButton({
          symbol: $r('sys.symbol.open_sidebar'),
          iconSize: OrbitTokens.HEADER_SYMBOL_SIZE,
          iconWeight: FontWeight.Normal,
          iconColor: ORBIT_COLOR.iconPrimary,
          accessibilityLabel: this.shellStore.breakpoint === 'sm'
            ? $r('app.string.sidebar_closeDrawerAria')
            : $r('app.string.sidebar_collapseSidebarAria'),
          triggerHaptic: false,
          onAction: (): void => {
            if (this.store.shellStore.shouldSuppressSidebarTap()) {
              return;
            }
            dismissHarmonyKeyboard(this.getUIContext());
            this.store.toggleSidebar();
          }
        })

        Search({
          value: this.store.sidebarSearchQuery,
          placeholder: $r('app.string.sidebar_search')
        })
          .attributeModifier(orbitSearchIcons(ORBIT_COLOR))
          .margin(0)
          .layoutWeight(1)
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .backgroundColor(ORBIT_COLOR.subtleSurface)
          .caretStyle({ color: ORBIT_COLOR.accentPrimary })
          .placeholderColor(ORBIT_COLOR.fgMuted)
          .fontColor(ORBIT_COLOR.fgPrimary)
          .textFont({ size: OrbitTokens.FONT_SUBHEAD })
          .placeholderFont({ size: OrbitTokens.FONT_SUBHEAD })
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .enterKeyType(EnterKeyType.Search)
          .defaultFocus(false)
          .focusOnTouch(true)
          .onFocus((): void => {
            this.searchFocused = true;
            this.store.shellStore.setTextInputFocused(true);
          })
          .onBlur((): void => {
            this.searchFocused = false;
            this.store.shellStore.setTextInputFocused(false);
          })
          .onChange((val: string): void => {
            this.handleSearchChange(val);
          })
          .onSubmit((val: string): void => {
            this.flushSidebarSearchQuery(val);
            dismissHarmonyKeyboard(this.getUIContext());
          })

        OrbitHeaderIconButton({
          symbol: $r('sys.symbol.plus'),
          iconSize: OrbitTokens.HEADER_SYMBOL_SIZE,
          iconWeight: FontWeight.Normal,
          iconColor: this.store.selectedHostId.length > 0
            ? ORBIT_COLOR.iconPrimary
            : ORBIT_COLOR.fgMuted,
          isEnabled: this.store.selectedHostId.length > 0,
          triggerHaptic: false,
          accessibilityLabel: $r('app.string.sidebar_newConversation'),
          onAction: (): void => {
            if (this.store.shellStore.shouldSuppressSidebarTap()) {
              return;
            }
            dismissHarmonyKeyboard(this.getUIContext());
            if (this.store.selectedHostId.length > 0) {
              this.store.startNewSessionDraft();
            }
          }
        })
      }
      .width('100%')
      .constraintSize({ minHeight: this.resolvedHeaderRowMinHeightVp() })
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_LG
      })
      .alignItems(VerticalAlign.Center)

      // 2. Primary Nav (Automations + Personal Agent) + Pull-to-Refresh Virtualized List
      if (this.store.hosts.length === 0) {
        Column({ space: OrbitTokens.SPACE_MD }) {
          Column({ space: OrbitTokens.SPACE_SM }) {
            Text($r('app.string.sidebar_noHostsTitle'))
              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
            Text($r('app.string.sidebar_noHostsBody'))
              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgSecondary, FontWeight.Normal))
              .lineHeight(OrbitTokens.LINE_HEIGHT_CODE)

            Button($r('app.string.sidebar_connectLocalDaemon'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(
                orbitButtonSubhead(ORBIT_COLOR.onAccent, ORBIT_COLOR.accentPrimaryFill)
              )
              .width('100%')
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .margin({ top: OrbitTokens.SPACE_XS })
              .onClick((): void => {
                if (this.store.shellStore.shouldSuppressSidebarTap()) {
                  return;
                }
                this.store.triggerHapticPreset('action');
                this.store.discoverAndPairLocalDaemon();
              }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)

            Button($r('app.string.sidebar_pairRemoteHost'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(
                orbitButtonSubhead(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface)
              )
              .width('100%')
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .onClick((): void => {
                if (this.store.shellStore.shouldSuppressSidebarTap()) {
                  return;
                }
                this.store.triggerHapticPreset('selection');
                this.store.scanQrAndPair(this.getUIContext().getHostContext());
              }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
          }
          .width('100%')
          .padding(OrbitTokens.SPACE_LG)
          .attributeModifier(OrbitTheme.raisedCard(this.store.palette))
          .borderRadius(OrbitTokens.RADIUS_LG)
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .layoutWeight(1)
        .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG, top: OrbitTokens.SPACE_MD })
      } else {
        this.renderPrimaryNavEntries()

        List() {
            if (this.fleetStore.sidebarAttentionRows.length > 0) {
              ListItem() {
                this.renderSidebarSectionHeader(
                  $r('app.string.sidebar_needsAttention'),
                  ORBIT_COLOR.statusWarning
                )
              }
              .padding({ top: OrbitTokens.SPACE_SM })
              Repeat<OrbitSidebarRow>(this.fleetStore.sidebarAttentionRows)
                .key((row: OrbitSidebarRow): string => row.key)
                .each((ri: RepeatItem<OrbitSidebarRow>) => {
                  ListItem() {
                    if (ri.item.conv !== null) {
                      OrbitSidebarConversationRow({
                        conv: ri.item.conv,
                        showWorkspaceHint: ri.item.showWorkspaceHint,
                        indentLeft: 0,
                        timeAnchorMs: this.sidebarTimeAnchorMs,
                        hostDisplayNames: this.hostDisplayNames,
                        modelLabelIndex: this.modelLabelIndexByHost.get(ri.item.conv.host_id)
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
            }

            if (this.fleetStore.sidebarPinnedRows.length > 0) {
              ListItem() {
                this.renderSidebarSectionHeader(
                  $r('app.string.sidebar_pinned'),
                  ORBIT_COLOR.fgMuted
                )
              }
              .padding({
                top: this.fleetStore.sidebarAttentionRows.length === 0
                  ? OrbitTokens.SPACE_SM
                  : OrbitTokens.SPACE_MD
              })
              Repeat<OrbitSidebarRow>(this.fleetStore.sidebarPinnedRows)
                .key((row: OrbitSidebarRow): string => row.key)
                .each((ri: RepeatItem<OrbitSidebarRow>) => {
                  ListItem() {
                    if (ri.item.conv !== null) {
                      OrbitSidebarConversationRow({
                        conv: ri.item.conv,
                        showWorkspaceHint: ri.item.showWorkspaceHint,
                        indentLeft: 0,
                        timeAnchorMs: this.sidebarTimeAnchorMs,
                        hostDisplayNames: this.hostDisplayNames,
                        modelLabelIndex: this.modelLabelIndexByHost.get(ri.item.conv.host_id)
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
                      isCollapsed: ri.item.isProjectCollapsed,
                      hostDisplayNames: this.hostDisplayNames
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
                      indentLeft: ri.item.indentLeft,
                      timeAnchorMs: this.sidebarTimeAnchorMs,
                      hostDisplayNames: this.hostDisplayNames,
                      modelLabelIndex: this.modelLabelIndexByHost.get(ri.item.conv.host_id)
                    })
                  }
                }
                .swipeAction(
                  ri.item.conv !== null
                    ? {
                        end: {
                          builder: (): void => {
                            if (ri.item.conv !== null) {
                              this.renderConvSwipeActions(ri.item.conv);
                            }
                          }
                        }
                      }
                    : {}
                )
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
          .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(16) })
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

      // 3. Thumb-Zone Bottom Bar (Native HarmonyOS: [ Host / Fleet Status ] [ Circular Settings Button ]):
      Divider()
        .strokeWidth(OrbitTokens.HAIRLINE)
        .color(ORBIT_COLOR.hairline)
        .margin({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })

      Row({ space: OrbitTokens.HEADER_BUTTON_GAP }) {
        if (this.store.hosts.length === 0) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            SymbolGlyph($r('sys.symbol.externaldrive'))
              .fontSize(16)
              .minFontScale(1)
              .maxFontScale(1)
              .fontWeight(FontWeight.Normal)
              .fontColor([ORBIT_COLOR.iconSecondary])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .flexShrink(0)
              .accessibilityLevel('no')

            Text($r('app.string.sidebar_pairHostAria'))
              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)

            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(12)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([ORBIT_COLOR.fgFaint])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .flexShrink(0)
              .accessibilityLevel('no')
          }
          .layoutWeight(1)
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({ left: OrbitTokens.SPACE_XS, right: OrbitTokens.SPACE_SM })
          .borderRadius(OrbitTokens.RADIUS_MD)
          .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
          .hoverEffect(HoverEffect.Highlight)
          .alignItems(VerticalAlign.Center)
          .accessibilityGroup(true)
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .accessibilityText($r('app.string.sidebar_pairHostAria'))
          .onClick((): void => {
            if (this.store.shellStore.shouldSuppressSidebarTap()) {
              return;
            }
            dismissHarmonyKeyboard(this.getUIContext());
            this.store.openHostSettings('pair_host');
          }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
        } else {
          Row({ space: OrbitTokens.SPACE_SM }) {
            Row()
              .width(OrbitTokens.DOT_SIZE_LG)
              .height(OrbitTokens.DOT_SIZE_LG)
              .borderRadius(OrbitTokens.DOT_SIZE_LG / 2)
              .backgroundColor(this.fleetHealthDotColor(this.fleetHealth))
              .flexShrink(0)
              .accessibilityLevel('no')

            if (this.fleetHealth.totalCount > 1) {
              Text(
                $r(
                  'app.string.sidebar_hostsOnlineShort',
                  this.fleetHealth.onlineCount,
                  this.fleetHealth.totalCount
                )
              )
                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                .fontFeature('"tnum" 1')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
            } else {
              Text(this.singleHostFooterLabel())
                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .flexShrink(1)
                .constraintSize({ minWidth: 0 })

              if (this.fleetHealth.onlineCount === 0) {
                Text(
                  this.fleetHealth.connectingCount > 0
                    ? $r('app.string.conn_connecting')
                    : $r('app.string.conn_offline')
                )
                  .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Normal))
                  .maxLines(1)
                  .flexShrink(0)
              }

              Blank()
            }
          }
          .layoutWeight(1)
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({ left: OrbitTokens.SPACE_XS, right: OrbitTokens.SPACE_SM })
          .borderRadius(OrbitTokens.RADIUS_MD)
          .attributeModifier(orbitInteractiveRowBg(Color.Transparent, ORBIT_COLOR.headerBtnPressed))
          .hoverEffect(HoverEffect.Highlight)
          .alignItems(VerticalAlign.Center)
          .accessibilityGroup(true)
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .accessibilityText(this.fleetHealthA11yLabel(this.fleetHealth))
          .onClick((): void => {
            if (this.store.shellStore.shouldSuppressSidebarTap()) {
              return;
            }
            dismissHarmonyKeyboard(this.getUIContext());
            this.store.openHostSettings('hosts');
          }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
        }

        OrbitHeaderIconButton({
          symbol: $r('sys.symbol.gearshape'),
          iconSize: OrbitTokens.HEADER_SYMBOL_SIZE,
          iconWeight: FontWeight.Normal,
          iconColor: ORBIT_COLOR.iconPrimary,
          accessibilityLabel: $r('app.string.nav_settings'),
          triggerHaptic: false,
          onAction: (): void => {
            if (this.store.shellStore.shouldSuppressSidebarTap()) {
              return;
            }
            dismissHarmonyKeyboard(this.getUIContext());
            this.store.openHostSettings();
          }
        })
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_LG,
        top: OrbitTokens.SPACE_SM,
        bottom: OrbitTokens.SPACE_SM
      })
      .alignItems(VerticalAlign.Center)
      Column()
        .width('100%')
        .height(this.effectiveSidebarKeyboardHeightVp)
    }
    .width('100%')
    .height('100%')
    .padding({
      top: this.store.safeTopVp,
      bottom: this.effectiveSidebarKeyboardHeightVp > 0
        ? 0
        : Math.max(this.store.safeBottomVp, OrbitTokens.SPACE_SM),
      left: this.store.safeLeftVp
    })
    .backgroundColor(ORBIT_COLOR.drawer)
  }
}
