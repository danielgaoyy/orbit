import { UIUtils, curves } from '@kit.ArkUI';
import { HostCardDto, isSubagentActiveStatus } from '../../model/OrbitTypes';
import {
  OrbitHarmonyStore,
  OrbitWorktreeHandoffContext
} from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { orbitLogWarn } from '../../model/OrbitLogger';
import {
  ORBIT_KEYCODE_ALT_LEFT,
  ORBIT_KEYCODE_ALT_RIGHT,
  ORBIT_KEYCODE_BACKSLASH,
  ORBIT_KEYCODE_CTRL_LEFT,
  ORBIT_KEYCODE_CTRL_RIGHT,
  ORBIT_KEYCODE_K,
  ORBIT_KEYCODE_META_LEFT,
  ORBIT_KEYCODE_META_RIGHT,
  ORBIT_KEYCODE_N,
  ORBIT_KEYCODE_SHIFT_LEFT,
  ORBIT_KEYCODE_SHIFT_RIGHT,
  ORBIT_KEYCODE_T,
  ORBIT_KEYCODE_W,
  OrbitShellLayoutGeometry,
  OrbitShellStore,
  OrbitShortcutAction,
  OrbitShortcutContext,
  resolveOrbitKeyboardShortcut
} from '../../model/stores/OrbitShellStore';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import { OrbitSidePanelStore } from '../../model/stores/OrbitSidePanelStore';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  OrbitTokens,
  orbitCompactMenu,
  orbitMenuCustomItem,
  orbitTextMeta,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import {
  OrbitIcon,
  OrbitMenuActionParams,
  OrbitMenuActionRow,
  OrbitSpinner,
  dismissHarmonyKeyboard,
  resolveSelectedHost
} from '../common/OrbitCommonControls';
import {
  TopBarDisplayModel,
  isWorkspaceCwdUnset,
  resolveTopBarDisplayModel
} from './TopBarDisplayModel';
import { FleetSidebar } from './FleetSidebar';
import { OrbitExternalBrowserOverlay } from './OrbitExternalBrowserOverlay';
import { OrbitModalContentRouter } from './OrbitModalContentRouter';
import { OrbitSidePanelContainer } from '../panel/OrbitSidePanelContainer';
import { PersonalAgentBriefingPanel } from '../personal-agent/PersonalAgentBriefingPanel';
import { PersonalAgentSetupCard } from '../personal-agent/PersonalAgentSetupCard';
import { StreamStage } from '../stage/StreamStage';
import { PlanReviewCard } from '../stage/PlanReviewCard';
import { StickyDecisionDock } from '../stage/StickyDecisionDock';
import { OmniComposer } from '../composer/OmniComposer';

const BRIEFING_RAIL_WIDTH_VP: number = 304;
const DRAWER_OFFSCREEN_SHADOW_MARGIN_VP: number = 24;

/**
 * Three-form-factor responsive workspace shell + single-modal router:
 * - `sm` (`< 680 vp`): Overlay sidebar drawer + bottom-Sheet side panel (with unread dot on auto open)
 * - `md` (`680–1023 vp`): Embed sidebar (260 vp, auto-yields when right panel opens) + inline right panel (320–420 vp), Stage >= 360 vp
 * - `lg` (`>= 1024 vp`): Three panes side-by-side with persisted draggable sidebar (240–360 vp) and right panel (320–680 vp), Stage >= 360 vp
 * - Half-folded hover: `FolderStack` (upper Stage, lower Composer, honoring `reducedMotion`)
 * - Single `bindSheet` for `shellStore.modalRoute` + single unified `OrbitSidePanelContainer`
 * - External keyboard shortcuts on `md`/`lg`
 */
@ComponentV2
export struct AdaptiveWorkspace {
  @Local private store: OrbitHarmonyStore = orbitRuntime();
  @Local private fleetStore: OrbitFleetStore = orbitRuntime().fleetStore;
  @Local private shellStore: OrbitShellStore = orbitRuntime().shellStore;
  @Local private sidePanelStore: OrbitSidePanelStore = orbitRuntime().sidePanelStore;
  @Local private isDraggingSidebarWidth: boolean = false;
  @Local private bottomDockHeightVp: number = 112;
  @Local private isStageScrolledFromTop: boolean = false;
  @Local private renderedSidebarVisible: boolean = false;
  @Local private compactDrawerScrimBlocking: boolean = false;
  @Local private compactDrawerTranslateX: number = -324;
  @Local private drawerScrimOpacity: number = 0;
  @Local private compactDrawerAnimParam: AnimateParam = { duration: 0, curve: Curve.Linear };
  private lastSidebarBreakpoint: string = '';
  private isSwipingCompactDrawer: boolean = false;
  private isEdgePullingOpenDrawer: boolean = false;
  private compactDrawerPanAxisDecided: boolean = false;
  private compactDrawerDragStartX: number = 0;
  private compactDrawerDragOffsetVp: number = 0;
  private compactDrawerScrimTimerId: number = -1;
  private sidebarDragStartWidthVp: number = 280;
  private pressedCtrl: boolean = false;
  private pressedMeta: boolean = false;
  private pressedShift: boolean = false;
  private pressedAlt: boolean = false;
  private lastShortcutSig: string = '';
  private lastShortcutTs: number = 0;

  private compactDrawerClosedX(): number {
    return -(Math.max(240, this.shellLayout.sidebarWidthVp) + DRAWER_OFFSCREEN_SHADOW_MARGIN_VP);
  }

  aboutToAppear(): void {
    const open = this.shellLayout.sidebarVisible;
    this.lastSidebarBreakpoint = this.shellStore.breakpoint;
    this.compactDrawerAnimParam = { duration: 0, curve: Curve.Linear };
    this.renderedSidebarVisible = open;
    this.compactDrawerScrimBlocking = open;
    this.compactDrawerTranslateX = open ? 0 : this.compactDrawerClosedX();
    this.drawerScrimOpacity = open ? 1 : 0;
  }

  aboutToDisappear(): void {
    if (this.compactDrawerScrimTimerId !== -1) {
      clearTimeout(this.compactDrawerScrimTimerId);
      this.compactDrawerScrimTimerId = -1;
    }
  }

  private clearCompactDrawerScrimTimer(): void {
    if (this.compactDrawerScrimTimerId !== -1) {
      clearTimeout(this.compactDrawerScrimTimerId);
      this.compactDrawerScrimTimerId = -1;
    }
  }

  private animateCompactDrawerTo(targetOpen: boolean, releaseVelocity: number = 0): void {
    const targetX = targetOpen ? 0 : this.compactDrawerClosedX();
    const targetAlpha = targetOpen ? 1 : 0;
    this.clearCompactDrawerScrimTimer();

    if (this.shellStore.reducedMotion) {
      this.compactDrawerAnimParam = { duration: 0, curve: Curve.Linear };
      this.renderedSidebarVisible = targetOpen;
      this.compactDrawerScrimBlocking = targetOpen;
      this.compactDrawerTranslateX = targetX;
      this.drawerScrimOpacity = targetAlpha;
      return;
    }

    // Native HarmonyOS physical spring (mass=1, stiffness=155, damping=25 -> critically damped
    // ζ≈1.00, ~420–450ms silky glide with zero bounce and velocity-continuous interruption).
    // Bound via declarative `.animation(this.compactDrawerAnimParam)` so ArkUI V2's async
    // microtask flush ALWAYS triggers 120Hz GPU Render Service interpolation (never snapping).
    this.compactDrawerAnimParam = {
      curve: curves.interpolatingSpring(releaseVelocity, 1, 155, 25)
    };
    this.renderedSidebarVisible = targetOpen;
    if (targetOpen) {
      this.compactDrawerScrimBlocking = true;
    } else {
      // Keep scrim blocking hits briefly during the close glide so rapid taps do not
      // bleed through onto Stage controls underneath while the drawer is still sliding out.
      this.compactDrawerScrimBlocking = true;
      this.compactDrawerScrimTimerId = setTimeout(() => {
        this.compactDrawerScrimTimerId = -1;
        if (!this.renderedSidebarVisible && !this.isSwipingCompactDrawer) {
          this.compactDrawerScrimBlocking = false;
        }
      }, 280);
    }
    this.compactDrawerTranslateX = targetX;
    this.drawerScrimOpacity = targetAlpha;
  }

  @Monitor(
    'shellStore.sidebarOpen',
    'shellStore.isSidebarCollapsed',
    'shellStore.breakpoint',
    'sidePanelStore.stateRevision'
  )
  onSidebarLayoutStateChanged(_mon: IMonitor): void {
    const target = this.shellLayout.sidebarVisible;
    const bpChanged = this.lastSidebarBreakpoint !== this.shellStore.breakpoint;
    this.lastSidebarBreakpoint = this.shellStore.breakpoint;

    if (bpChanged) {
      this.compactDrawerAnimParam = { duration: 0, curve: Curve.Linear };
      this.renderedSidebarVisible = target;
      this.compactDrawerTranslateX = target ? 0 : this.compactDrawerClosedX();
      this.drawerScrimOpacity = target ? 1 : 0;
      return;
    }

    if (this.isCompactLayout()) {
      if (this.isSwipingCompactDrawer) {
        return;
      }
      const targetX = target ? 0 : this.compactDrawerClosedX();
      if (target === this.renderedSidebarVisible && this.compactDrawerTranslateX === targetX) {
        return;
      }
      this.animateCompactDrawerTo(target, 0);
      return;
    }

    if (target === this.renderedSidebarVisible) {
      return;
    }
    if (this.shellStore.reducedMotion) {
      this.renderedSidebarVisible = target;
      return;
    }
    this.getUIContext().animateTo(
      {
        curve: curves.interpolatingSpring(0, 1, 155, 25)
      },
      () => {
        UIUtils.applySync(() => {
          this.renderedSidebarVisible = target;
        });
      }
    );
  }

  @Monitor(
    'fleetStore.selectedHostId',
    'store.selectedAgentId',
    'store.isNewSessionDraft',
    'store.showPersonalAgentSetup'
  )
  onHeaderSessionScopeChanged(_mon: IMonitor): void {
    this.isStageScrolledFromTop = false;
  }

  @Monitor('store.toastRevision')
  onToastRevisionChanged(_mon: IMonitor): void {
    const msg: ResourceStr | null = this.store.toastResource !== null
      ? this.store.toastResource
      : (this.store.toastMessage.trim().length > 0 ? this.store.toastMessage.trim() : null);
    if (msg === null) {
      return;
    }
    try {
      this.getUIContext().getPromptAction().openToast({
        message: msg,
        duration: 2000
      }).catch((err: Object) => {
        orbitLogWarn('OrbitToast', 'openToast failed', err);
      });
    } catch (err) {
      orbitLogWarn('OrbitToast', 'PromptAction unavailable', err as Object);
    }
  }

  @Computed
  get shellLayout(): OrbitShellLayoutGeometry {
    return this.store.shellStore.resolveLayout(this.store.sidePanelStore.isOpen);
  }

  private isCompactLayout(): boolean {
    return this.store.shellStore.breakpoint === 'sm';
  }

  private isExpandedDesktopLayout(): boolean {
    return this.store.windowWidthVp >= OrbitTokens.BP_EXPANDED_MIN;
  }

  private isHalfFoldedHover(): boolean {
    return this.store.shellStore.isHalfFoldedHover;
  }

  private isShowingPaSetup(): boolean {
    return this.hasPairedHosts() && this.store.showPersonalAgentSetup;
  }

  private isInPersonalAgentSession(): boolean {
    return this.hasPairedHosts() && !this.store.showPersonalAgentSetup && this.store.isCurrentSessionPersonalAgent();
  }

  private shouldDockBriefingRail(): boolean {
    return this.isExpandedDesktopLayout() &&
      this.isInPersonalAgentSession() &&
      this.store.showBriefingPanel;
  }

  private hasPairedHosts(): boolean {
    return this.store.hosts.length > 0;
  }

  private selectedHost(): HostCardDto | null {
    const resolved = resolveSelectedHost(this.store);
    if (resolved !== null) {
      return resolved;
    }
    return this.store.hosts.length > 0 ? this.store.hosts[0] : null;
  }

  private selectedHostDisplayName(): string {
    const host = this.selectedHost();
    if (host === null) {
      return '';
    }
    const rawHost = host.display_name.trim();
    return rawHost.length > 0 ? rawHost : host.host_id;
  }

  private hasActiveConversation(): boolean {
    return this.hasPairedHosts() &&
      !this.store.showPersonalAgentSetup &&
      this.store.currentAgent !== null &&
      !this.store.isNewSessionDraft;
  }

  private isDraftTitle(): boolean {
    return this.hasPairedHosts() &&
      !this.store.showPersonalAgentSetup &&
      (this.store.isNewSessionDraft ||
        (this.store.selectedAgentId.length === 0 && this.store.currentAgent === null));
  }

  private isWorkspaceCwdUnset(): boolean {
    return isWorkspaceCwdUnset(this.store.activeCwd);
  }

  private isConnectionHealthy(): boolean {
    const host = this.selectedHost();
    if (host === null) {
      return false;
    }
    return host.connection_state === 'online_direct' || host.connection_state === 'online_relay';
  }

  private focusedSubagentParentHostId(): string {
    const cur = this.store.currentAgent;
    if (cur === null || cur.parent_agent_id === null || cur.parent_agent_id.trim().length === 0) {
      return '';
    }
    const rawParentHost = cur.parent_host_id !== undefined && cur.parent_host_id !== null
      ? cur.parent_host_id.trim()
      : '';
    return rawParentHost.length > 0 ? rawParentHost : this.store.selectedHostId.trim();
  }

  private focusedSubagentParentAgentId(): string {
    const cur = this.store.currentAgent;
    if (cur === null || cur.parent_agent_id === null) {
      return '';
    }
    return cur.parent_agent_id.trim();
  }

  private focusedSubagentParentTitle(): string | null {
    const parentId = this.focusedSubagentParentAgentId();
    if (parentId.length === 0) {
      return null;
    }
    const parentHost = this.focusedSubagentParentHostId();
    const parentCard = this.store.findAgentCardOnHost(parentHost, parentId);
    if (parentCard !== null && parentCard.title.trim().length > 0) {
      return parentCard.title.trim();
    }
    return parentId;
  }

  private navigateBackToParentSubagent(): void {
    const parentHost = this.focusedSubagentParentHostId();
    const parentAgent = this.focusedSubagentParentAgentId();
    if (parentHost.length === 0 || parentAgent.length === 0) {
      return;
    }
    dismissHarmonyKeyboard(this.getUIContext());
    this.store.openSessionFromDeepLink(parentHost, parentAgent, '');
    this.store.triggerHapticPreset('selection');
  }

  @Computed
  get headerModel(): TopBarDisplayModel {
    const _rev =
      this.fleetStore.hostDetailRevision +
      this.store.gitPanelRevision +
      this.store.panelDataRevision;
    if (_rev < 0) {
      return this.currentTopBarModel();
    }
    return this.currentTopBarModel();
  }

  private currentTopBarModel(): TopBarDisplayModel {
    const host = this.selectedHost();
    const wt = this.activeWorktreeContext();
    return resolveTopBarDisplayModel({
      hasPairedHosts: this.hasPairedHosts(),
      isShowingPaSetup: this.isShowingPaSetup(),
      isPersonalAgentSession: this.isInPersonalAgentSession(),
      isDraft: this.isDraftTitle(),
      currentAgentTitle: this.store.currentAgent?.title ?? '',
      activeCwd: this.store.activeCwd,
      hostName: this.selectedHostDisplayName(),
      hostCount: this.store.hosts.length,
      isConnectionHealthy: this.isConnectionHealthy(),
      isNetworkOffline: this.store.isNetworkOffline,
      connectionState: host?.connection_state ?? '',
      viaSshTunnel: host?.via_ssh_tunnel === true,
      gitBranch: this.store.resolveWorkspaceBranch(this.store.activeCwd),
      isWorktree: wt !== null && wt.isWorktree,
      parentAgentTitle: this.isDraftTitle() ? null : this.focusedSubagentParentTitle()
    });
  }

  private topBarTitleResource(): ResourceStr {
    const model = this.headerModel;
    if (model.titleKind === 'orbit') {
      return 'Orbit'; // i18n-ignore
    }
    if (model.titleKind === 'pa') {
      return $r('app.string.sidebar_personalRouter');
    }
    if (model.titleKind === 'text' && model.titleText.length > 0) {
      return model.titleText;
    }
    return $r('app.string.sidebar_newConversation');
  }

  private topBarSubtitleResource(model: TopBarDisplayModel): ResourceStr {
    if (model.subtitleKind === 'hosts_count') {
      return $r('app.string.sidebar_hostsCount', this.store.hosts.length);
    }
    if (model.subtitleKind === 'network_offline') {
      return $r('app.string.header_no_internet');
    }
    if (model.subtitleKind === 'connecting') {
      return $r('app.string.header_reconnecting');
    }
    if (model.subtitleKind === 'offline') {
      return $r('app.string.header_offline_tap_reconnect');
    }
    if (model.subtitleKind === 'subagent_parent') {
      return $r('app.string.header_subagent_parent', model.subtitleTarget);
    }
    if (model.subtitleKind === 'select_project') {
      return $r('app.string.sidebar_selectProject');
    }
    if (model.subtitleKind === 'host_select_project') {
      return $r('app.string.sidebar_hostSelectProject', model.subtitleHostName);
    }
    return model.subtitleText;
  }

  private topBarSubtitleColor(model: TopBarDisplayModel): ResourceColor {
    if (model.degradedTone === 'danger') {
      return this.store.palette.statusDanger;
    }
    if (model.degradedTone === 'warning') {
      return this.store.palette.statusWarning;
    }
    if (model.degradedTone === 'connecting') {
      return this.store.palette.fgSecondary;
    }
    return this.store.palette.fgMuted;
  }

  private overviewDotColor(model: TopBarDisplayModel): ResourceColor | null {
    if (model.mode === 'personal_agent') {
      return this.paNeedsYouCount() > 0 ? this.store.palette.statusWarning : null;
    }
    if (model.mode !== 'active_session') {
      return null;
    }
    const _rev =
      this.store.stageRevision +
      this.store.panelDataRevision +
      this.store.fleetStore.hostDetailRevision +
      this.store.archivedSubagentKeys.length;
    if (_rev < 0) {
      return null;
    }
    const subs = this.store.getScopedSubagentsForSession(
      this.store.selectedHostId,
      this.store.selectedAgentId
    );
    let hasActiveSub = false;
    for (let i = 0; i < subs.length; i++) {
      if (subs[i].status.toLowerCase() === 'awaiting_permission') {
        return this.store.palette.statusWarning;
      }
      if (isSubagentActiveStatus(subs[i].status)) {
        hasActiveSub = true;
      }
    }
    if (hasActiveSub) {
      return this.store.palette.statusDirect;
    }
    return null;
  }

  private triggerHeaderOverviewOrBriefing(model: TopBarDisplayModel): void {
    dismissHarmonyKeyboard(this.getUIContext());
    if (model.mode === 'personal_agent') {
      if (this.isExpandedDesktopLayout()) {
        this.store.toggleBriefingPanel();
      } else {
        this.store.openBriefingSheet();
      }
      return;
    }
    if (this.hasSessionSubagents()) {
      this.store.openSubagentCrewPanel(this.store.selectedHostId, this.store.selectedAgentId);
    } else {
      this.store.toggleTopBarGitDiff();
    }
  }

  private isCurrentConversationPinned(): boolean {
    if (!this.hasActiveConversation()) {
      return false;
    }
    return this.store.isThreadPinned(this.store.selectedHostId, this.store.selectedAgentId);
  }

  private openActiveWorkspaceScripts(): void {
    const wsId = this.store.activeWorkspaceId();
    if (wsId.length === 0 || this.store.selectedHostId.length === 0) {
      return;
    }
    const wt = this.activeWorktreeContext();
    this.store.openWorkspaceScriptsSheet(
      this.store.selectedHostId,
      wsId,
      wt !== null ? wt.title : ''
    );
  }

  private diffFileSubtitle(): ResourceStr | undefined {
    const count = this.store.totalDiffFileCount();
    if (count <= 0) {
      return undefined;
    }
    return count === 1
      ? $r('app.string.sidebar_filesCountOne')
      : $r('app.string.sidebar_filesCountMany', count);
  }

  private terminalSubtitle(): ResourceStr | undefined {
    const count = this.store.activeTerminalCount();
    return count > 0 ? $r('app.string.sidebar_activeCount', count) : undefined;
  }

  private paNeedsYouCount(): number {
    return this.store.briefing !== null ? this.store.briefing.counts.needs_you : 0;
  }

  private activeWorktreeContext(): OrbitWorktreeHandoffContext | null {
    return this.store.resolveActiveWorktreeWorkspace();
  }

  private openActiveWorktreeHandoff(): void {
    const ctx = this.activeWorktreeContext();
    if (ctx === null) {
      return;
    }
    dismissHarmonyKeyboard(this.getUIContext());
    this.store.openWorktreeHandoffSheet(
      ctx.hostId,
      ctx.workspaceId,
      ctx.sourceAgentId,
      ctx.cwd,
      ctx.title
    );
  }

  private hasSessionSubagents(): boolean {
    if (!this.hasActiveConversation()) {
      return false;
    }
    const _rev =
      this.store.stageRevision +
      this.store.panelDataRevision +
      this.store.fleetStore.hostDetailRevision +
      this.store.archivedSubagentKeys.length;
    if (_rev < 0) {
      return false;
    }
    return this.store.getScopedSubagentsForSession(
      this.store.selectedHostId,
      this.store.selectedAgentId
    ).length > 0;
  }

  private openFolderFromHeader(): void {
    dismissHarmonyKeyboard(this.getUIContext());
    this.store.browseDirectory(this.isWorkspaceCwdUnset() ? null : this.store.activeCwd);
  }

  private modalSheetDetents(): [(SheetSize | Length), (SheetSize | Length)?, (SheetSize | Length)?] {
    const kind = this.store.shellStore.modalRoute?.kind;
    const kbVp = Math.round(this.store.keyboardHeightVp);
    if (kind === 'rename_workspace' || kind === 'rename_project' || kind === 'rename_session') {
      if (kbVp > 0 && this.store.windowWidthVp < OrbitTokens.BP_FOLDABLE_MIN) {
        const lifted = Math.min(Math.round(this.store.windowHeightVp * 0.9), 268 + kbVp);
        return [lifted];
      }
      return [260, SheetSize.MEDIUM];
    }
    if (
      kind === 'host_settings' ||
      kind === 'automations' ||
      kind === 'image_viewer' ||
      kind === 'diagram_viewer' ||
      kind === 'directory_browser'
    ) {
      return [SheetSize.LARGE];
    }
    if (kbVp > 0 && this.store.windowWidthVp < OrbitTokens.BP_FOLDABLE_MIN) {
      return [SheetSize.LARGE];
    }
    if (
      kind === 'work_picker' ||
      kind === 'archived' ||
      kind === 'create_workspace_v2' ||
      kind === 'workspace_scripts' ||
      kind === 'worktree_handoff' ||
      kind === 'export_transcript'
    ) {
      return [SheetSize.MEDIUM, SheetSize.LARGE];
    }
    return [SheetSize.LARGE, SheetSize.MEDIUM];
  }

  private stageKeyboardAvoidanceHeightVp(): number {
    if (
      this.store.shellStore.isStandardSheetPresented ||
      this.store.shellStore.isFullScreenPagePresented ||
      this.store.shellStore.isLightboxPresented ||
      (this.store.sidePanelStore.isOpen && !this.shellLayout.sidePanelInline)
    ) {
      return 0;
    }
    return this.store.keyboardHeightVp;
  }

  private modalSheetPreferType(): SheetType {
    return this.store.windowWidthVp >= OrbitTokens.BP_FOLDABLE_MIN
      ? SheetType.CENTER
      : SheetType.BOTTOM;
  }

  private modalSheetWidth(): Dimension {
    if (this.store.windowWidthVp < OrbitTokens.BP_FOLDABLE_MIN) {
      return '100%';
    }
    const kind = this.store.shellStore.modalRoute?.kind;
    if (kind === 'rename_workspace' || kind === 'rename_project' || kind === 'rename_session') {
      return Math.min(400, this.store.windowWidthVp - 48);
    }
    if (
      kind === 'create_workspace_v2' ||
      kind === 'workspace_scripts' ||
      kind === 'worktree_handoff' ||
      kind === 'export_transcript' ||
      kind === 'work_picker'
    ) {
      return Math.min(460, this.store.windowWidthVp - 48);
    }
    if (kind === 'host_settings' || kind === 'automations') {
      return Math.min(640, this.store.windowWidthVp - 48);
    }
    return Math.min(540, this.store.windowWidthVp - 48);
  }

  private modalSheetBgColor(): ResourceColor {
    const kind = this.store.shellStore.modalRoute?.kind;
    if (kind === 'image_viewer') {
      return this.store.palette.terminalBg;
    }
    if (
      kind === 'pa_briefing' ||
      kind === 'diagram_viewer'
    ) {
      return this.store.palette.canvas;
    }
    if (
      kind === 'host_settings' ||
      kind === 'automations' ||
      kind === 'archived' ||
      kind === 'global_search' ||
      kind === 'directory_browser' ||
      kind === 'work_picker' ||
      kind === 'export_transcript'
    ) {
      return this.store.palette.groupedCanvas;
    }
    return this.store.palette.drawer;
  }

  private fullScreenPageTransition(): TransitionEffect {
    if (this.shellStore.reducedMotion) {
      return TransitionEffect.IDENTITY;
    }
    return TransitionEffect.asymmetric(
      TransitionEffect.move(TransitionEdge.END).animation({
        curve: curves.interpolatingSpring(0, 1, 260, 32)
      }),
      TransitionEffect.move(TransitionEdge.END).animation({
        curve: curves.interpolatingSpring(0, 1, 260, 32)
      })
    );
  }

  private closeCurrentPanelTabShortcut(): void {
    if (!this.store.isSidePanelActuallyVisible()) {
      return;
    }
    const activeId = this.store.sidePanelStore.activeTabId;
    if (activeId.length > 0) {
      this.store.sidePanelStore.close(activeId);
    } else if (this.store.sidePanelStore.isOpen) {
      this.store.sidePanelStore.dismissPanel();
    }
  }

  private buildShortcutContext(): OrbitShortcutContext {
    return {
      breakpoint: this.store.shellStore.breakpoint,
      isModalOpen: this.store.shellStore.isModalSheetPresented,
      isTextInputFocused: this.store.shellStore.isTextInputFocused,
      isTerminalFocused: this.store.shellStore.isTerminalFocused,
      isSidePanelVisible: this.store.isSidePanelActuallyVisible()
    };
  }

  private executeShortcutAction(action: OrbitShortcutAction): boolean {
    if (action === 'none') {
      return false;
    }
    const now = Date.now();
    if (this.lastShortcutSig === action && now - this.lastShortcutTs < 45) {
      return true;
    }
    this.lastShortcutSig = action;
    this.lastShortcutTs = now;
    if (action === 'toggle_sidebar') {
      this.store.toggleSidebar();
      return true;
    }
    if (action === 'open_launchpad') {
      this.store.sidePanelStore.openLaunchpad();
      return true;
    }
    if (action === 'reopen_last_tab') {
      this.store.sidePanelStore.reopenLast();
      return true;
    }
    if (action === 'close_panel_tab') {
      this.closeCurrentPanelTabShortcut();
      return true;
    }
    if (action === 'global_search') {
      this.store.openGlobalSearch();
      return true;
    }
    if (action === 'new_session') {
      this.store.startNewSessionDraft();
      return true;
    }
    return false;
  }

  private dispatchAnchoredCtrlShortcut(keyCode: number, hasShift: boolean): void {
    const action = resolveOrbitKeyboardShortcut(
      keyCode,
      true,
      false,
      hasShift,
      false,
      this.buildShortcutContext()
    );
    this.executeShortcutAction(action);
  }

  private queryModifierState(event: KeyEvent, modName: string, fallback: boolean): boolean {
    if (event.getModifierKeyState !== undefined) {
      try {
        return event.getModifierKeyState([modName]);
      } catch (_err) {
        return fallback;
      }
    }
    return fallback;
  }

  private handleWorkspaceKeyEvent(event: KeyEvent): void {
    const kc = event.keyCode;
    const isDown = event.type === KeyType.Down;
    if (kc === ORBIT_KEYCODE_CTRL_LEFT || kc === ORBIT_KEYCODE_CTRL_RIGHT) {
      this.pressedCtrl = isDown;
      return;
    }
    if (kc === ORBIT_KEYCODE_META_LEFT || kc === ORBIT_KEYCODE_META_RIGHT) {
      this.pressedMeta = isDown;
      return;
    }
    if (kc === ORBIT_KEYCODE_SHIFT_LEFT || kc === ORBIT_KEYCODE_SHIFT_RIGHT) {
      this.pressedShift = isDown;
      return;
    }
    if (kc === ORBIT_KEYCODE_ALT_LEFT || kc === ORBIT_KEYCODE_ALT_RIGHT) {
      this.pressedAlt = isDown;
      return;
    }
    if (!isDown) {
      return;
    }

    const hasCtrl = this.queryModifierState(event, 'Ctrl', this.pressedCtrl);
    const hasShift = this.queryModifierState(event, 'Shift', this.pressedShift);
    const hasAlt = this.queryModifierState(event, 'Alt', this.pressedAlt);
    const hasMeta = event.metaKey === 1 || this.pressedMeta;

    const action = resolveOrbitKeyboardShortcut(
      kc,
      hasCtrl,
      hasMeta,
      hasShift,
      hasAlt,
      this.buildShortcutContext()
    );
    if (this.executeShortcutAction(action)) {
      event.stopPropagation();
    }
  }

  private sheetPresentationIds(): number[] {
    return this.shellStore.activeSerializedHostKind === 'sheet' &&
      this.shellStore.activeSheetPresentationId > 0
      ? [this.shellStore.activeSheetPresentationId]
      : [];
  }

  private fullScreenPagePresentationIds(): number[] {
    return this.shellStore.activeSerializedHostKind === 'fullscreen' &&
      this.shellStore.activeSheetPresentationId > 0
      ? [this.shellStore.activeSheetPresentationId]
      : [];
  }

  private lightboxPresentationIds(): number[] {
    return this.shellStore.activeLightboxPresentationId > 0
      ? [this.shellStore.activeLightboxPresentationId]
      : [];
  }

  @Builder
  private buildSingleModalSheet() {
    ForEach(
      this.sheetPresentationIds(),
      (sheetId: number) => {
        OrbitModalContentRouter({
          route: this.shellStore.modalRoute,
          presentationId: sheetId,
          onClose: (id: number) => {
            this.shellStore.closeModalByPresentationId(id);
          },
          onNativeAppear: (id: number) => {
            this.shellStore.onModalSheetAppear(id);
          },
          onNativeDisappear: (id: number) => {
            this.shellStore.onModalSheetDisappear(id);
          }
        })
      },
      (sheetId: number): string => `sheet_${sheetId}`
    )
  }

  @Builder
  private buildFullScreenPageCover() {
    ForEach(
      this.fullScreenPagePresentationIds(),
      (pageId: number) => {
        OrbitModalContentRouter({
          route: this.shellStore.modalRoute,
          presentationId: pageId,
          onClose: (id: number) => {
            this.shellStore.closeModalByPresentationId(id);
          },
          onNativeAppear: (id: number) => {
            this.shellStore.onModalSheetAppear(id);
          },
          onNativeDisappear: (id: number) => {
            this.shellStore.onModalSheetDisappear(id);
          }
        })
      },
      (pageId: number): string => `fspage_${pageId}`
    )
  }

  private externalBrowserPresentationIds(): number[] {
    const id = this.shellStore.externalBrowserPresentationId;
    return this.shellStore.isExternalBrowserPresented && id > 0 ? [id] : [];
  }

  @Builder
  private buildExternalBrowserCover() {
    ForEach(
      this.externalBrowserPresentationIds(),
      (browserId: number) => {
        OrbitExternalBrowserOverlay({
          initialUrl: this.shellStore.externalBrowserUrl,
          presentationId: browserId,
          onClose: (id: number) => {
            this.shellStore.closeExternalBrowserById(id);
          },
          onNativeDisappear: (id: number) => {
            this.shellStore.onExternalBrowserDisappeared(id);
          }
        })
      },
      (browserId: number): string => `ext_browser_${browserId}`
    )
  }

  @Builder
  private renderKeyboardShortcutAnchors() {
    // Dedicated one-shortcut-per-node host active on md/lg external keyboards for Ctrl combos
    // (paired with root `onKeyEvent` handling both Meta and Ctrl with full focus/modal/panel guards).
    if (!this.isCompactLayout()) {
      Row() {
        Blank()
          .width(0)
          .height(0)
          .keyboardShortcut('\\', [ModifierKey.CTRL], () => {
            this.dispatchAnchoredCtrlShortcut(ORBIT_KEYCODE_BACKSLASH, false);
          })

        Blank()
          .width(0)
          .height(0)
          .keyboardShortcut('t', [ModifierKey.CTRL], () => {
            this.dispatchAnchoredCtrlShortcut(ORBIT_KEYCODE_T, false);
          })

        Blank()
          .width(0)
          .height(0)
          .keyboardShortcut('t', [ModifierKey.CTRL, ModifierKey.SHIFT], () => {
            this.dispatchAnchoredCtrlShortcut(ORBIT_KEYCODE_T, true);
          })

        Blank()
          .width(0)
          .height(0)
          .keyboardShortcut('w', [ModifierKey.CTRL], () => {
            this.dispatchAnchoredCtrlShortcut(ORBIT_KEYCODE_W, false);
          })

        Blank()
          .width(0)
          .height(0)
          .keyboardShortcut('k', [ModifierKey.CTRL], () => {
            this.dispatchAnchoredCtrlShortcut(ORBIT_KEYCODE_K, false);
          })

        Blank()
          .width(0)
          .height(0)
          .keyboardShortcut('n', [ModifierKey.CTRL], () => {
            this.dispatchAnchoredCtrlShortcut(ORBIT_KEYCODE_N, false);
          })
      }
      .width(0)
      .height(0)
      .hitTestBehavior(HitTestMode.None)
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
  private renderWorkspaceEnvironmentMenuGroups() {
    MenuItemGroup() {
      MenuItem(() => {
        this.renderMenuAction({
          icon: $r('app.media.ic_lucide_folder_open'),
          iconColor: this.store.palette.iconPrimary,
          label: $r('app.string.sidebar_openFolder')
        });
      })
        .attributeModifier(orbitMenuCustomItem())
        .onClick(() => {
          this.openFolderFromHeader();
        })

      if (!this.isWorkspaceCwdUnset()) {
        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_copy'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.sidebar_copyPath')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.store.copyToClipboard(this.store.activeCwd, '');
          })
      }
    }

    MenuItemGroup() {
      MenuItem(() => {
        this.renderMenuAction({
          icon: $r('app.media.ic_lucide_file'),
          iconColor: this.store.palette.iconPrimary,
          label: $r('app.string.nav_file_explorer')
        });
      })
        .attributeModifier(orbitMenuCustomItem())
        .onClick(() => {
          this.store.openFileExplorer();
        })

      MenuItem(() => {
        this.renderMenuAction({
          icon: $r('app.media.ic_lucide_file_diff'),
          iconColor: this.store.palette.iconPrimary,
          label: $r('app.string.nav_git_review'),
          labelInfo: this.diffFileSubtitle()
        });
      })
        .attributeModifier(orbitMenuCustomItem(this.diffFileSubtitle() === undefined))
        .onClick(() => {
          this.store.toggleTopBarGitDiff();
        })

      MenuItem(() => {
        this.renderMenuAction({
          icon: $r('app.media.ic_lucide_square_terminal'),
          iconColor: this.store.palette.iconPrimary,
          label: $r('app.string.nav_terminal'),
          labelInfo: this.terminalSubtitle()
        });
      })
        .attributeModifier(orbitMenuCustomItem(this.terminalSubtitle() === undefined))
        .onClick(() => {
          this.store.openPtyTerminal();
        })

      if (this.store.activeWorkspaceId().length > 0) {
        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_layers'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.nav_workspace_board')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.store.openWorkspaceBoard();
          })

        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_play'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.board_dev_scripts')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.openActiveWorkspaceScripts();
          })
      }

      if (this.activeWorktreeContext() !== null) {
        MenuItem(() => {
          this.renderMenuAction({
            icon: $r('app.media.ic_lucide_arrow_left_right'),
            iconColor: this.store.palette.iconPrimary,
            label: $r('app.string.handoff_title')
          });
        })
          .attributeModifier(orbitMenuCustomItem())
          .onClick(() => {
            this.openActiveWorktreeHandoff();
          })
      }
    }
  }

  @Builder
  private renderTitleMenu() {
    Menu() {
      this.renderWorkspaceEnvironmentMenuGroups()
    }
    .attributeModifier(orbitCompactMenu(this.store.palette, OrbitTokens.MENU_WIDTH_STANDARD))
  }

  @Builder
  private renderMoreMenu() {
    Menu() {
      if (this.hasActiveConversation()) {
        // Pure Conversation Actions (1:1 aligned with Desktop TopBar `•••` menu)
        MenuItemGroup() {
          MenuItem(() => {
            this.renderMenuAction({
              icon: $r('app.media.ic_lucide_search'),
              iconColor: this.store.palette.iconPrimary,
              label: $r('app.string.header_find_in_chat')
            });
          })
            .attributeModifier(orbitMenuCustomItem())
            .onClick(() => {
              this.store.openGlobalSearch();
            })

          if (!this.isInPersonalAgentSession()) {
            if (this.hasSessionSubagents()) {
              MenuItem(() => {
                this.renderMenuAction({
                  icon: $r('app.media.ic_lucide_users'),
                  iconColor: this.store.palette.iconPrimary,
                  label: $r('app.string.nav_subagent_crew')
                });
              })
                .attributeModifier(orbitMenuCustomItem())
                .onClick(() => {
                  this.store.openSubagentCrewPanel(this.store.selectedHostId, this.store.selectedAgentId);
                })
            }

            MenuItem(() => {
              this.renderMenuAction({
                icon: $r('app.media.ic_lucide_message_circle_question'),
                iconColor: this.store.palette.iconPrimary,
                label: $r('app.string.nav_side_question')
              });
            })
              .attributeModifier(orbitMenuCustomItem())
              .onClick(() => {
                this.store.openSideQuestionSheet();
              })

            MenuItem(() => {
              this.renderMenuAction({
                icon: $r('app.media.ic_lucide_fold_vertical'),
                iconColor: this.store.palette.iconPrimary,
                label: $r('app.string.context_occupancy_compact')
              });
            })
              .attributeModifier(orbitMenuCustomItem())
              .onClick(() => {
                void this.store.compactActiveAgentContext();
              })
          }
        }

        MenuItemGroup() {
          if (!this.isInPersonalAgentSession()) {
            MenuItem(() => {
              this.renderMenuAction({
                icon: $r('app.media.ic_lucide_git_fork'),
                iconColor: this.store.palette.iconPrimary,
                label: $r('app.string.topbar_forkConversation')
              });
            })
              .attributeModifier(orbitMenuCustomItem())
              .onClick(() => {
                this.store.forkCurrentSession(false);
              })

            if (this.store.canForkCurrentSessionInWorktree()) {
              MenuItem(() => {
                this.renderMenuAction({
                  icon: $r('app.media.ic_lucide_git_branch'),
                  iconColor: this.store.palette.iconPrimary,
                  label: $r('app.string.topbar_forkInWorktree')
                });
              })
                .attributeModifier(orbitMenuCustomItem())
                .onClick(() => {
                  this.store.forkCurrentSession(true);
                })
            }
          }

          MenuItem(() => {
            this.renderMenuAction({
              icon: this.isCurrentConversationPinned()
                ? $r('app.media.ic_lucide_pin_off')
                : $r('app.media.ic_lucide_pin'),
              iconColor: this.store.palette.iconPrimary,
              label: this.isCurrentConversationPinned()
                ? $r('app.string.sidebar_unpin')
                : $r('app.string.sidebar_pin')
            });
          })
            .attributeModifier(orbitMenuCustomItem())
            .onClick(() => {
              this.store.togglePinThread(this.store.selectedHostId, this.store.selectedAgentId);
            })

          if (!this.isInPersonalAgentSession()) {
            MenuItem(() => {
              this.renderMenuAction({
                icon: $r('app.media.ic_lucide_pencil'),
                iconColor: this.store.palette.iconPrimary,
                label: $r('app.string.header_rename_session')
              });
            })
              .attributeModifier(orbitMenuCustomItem())
              .onClick(() => {
                if (this.store.currentAgent !== null) {
                  this.store.openRenameSessionSheet(
                    this.store.selectedHostId,
                    this.store.currentAgent.agent_id,
                    this.store.currentAgent.title
                  );
                }
              })
          }
        }

        MenuItemGroup() {
          MenuItem(() => {
            this.renderMenuAction({
              icon: $r('app.media.ic_lucide_copy'),
              iconColor: this.store.palette.iconPrimary,
              label: $r('app.string.header_copy_transcript')
            });
          })
            .attributeModifier(orbitMenuCustomItem())
            .onClick(() => {
              this.store.exportCurrentSessionMarkdown();
            })

          MenuItem(() => {
            this.renderMenuAction({
              icon: $r('app.media.ic_lucide_download'),
              iconColor: this.store.palette.iconPrimary,
              label: $r('app.string.nav_export_transcript')
            });
          })
            .attributeModifier(orbitMenuCustomItem())
            .onClick(() => {
              this.store.openExportTranscriptSheet();
            })
        }

        MenuItemGroup() {
          if (this.focusedSubagentParentAgentId().length > 0) {
            MenuItem(() => {
              this.renderMenuAction({
                icon: $r('app.media.ic_lucide_arrow_up_right'),
                iconColor: this.store.palette.iconPrimary,
                label: $r('app.string.header_detach_subagent')
              });
            })
              .attributeModifier(orbitMenuCustomItem())
              .onClick(() => {
                if (this.store.currentAgent !== null) {
                  this.store.detachSession(this.store.currentAgent.agent_id, this.store.selectedHostId);
                }
              })
          }

          MenuItem(() => {
            this.renderMenuAction({
              icon: $r('app.media.ic_lucide_archive'),
              iconColor: this.store.palette.statusDanger,
              label: $r('app.string.common_archive'),
              labelColor: this.store.palette.statusDanger
            });
          })
            .attributeModifier(orbitMenuCustomItem())
            .onClick(() => {
              if (this.store.currentAgent !== null) {
                const parentHost = this.focusedSubagentParentHostId();
                const parentAgent = this.focusedSubagentParentAgentId();
                const archived = this.store.archiveSession(this.store.currentAgent.agent_id);
                if (archived && parentHost.length > 0 && parentAgent.length > 0) {
                  this.store.openSessionFromDeepLink(parentHost, parentAgent, '');
                }
              }
            })
        }
      } else {
        // Draft / PA setup: keep workspace environment tools directly reachable via `•••`
        this.renderWorkspaceEnvironmentMenuGroups()
      }
    }
    .attributeModifier(orbitCompactMenu(this.store.palette, OrbitTokens.MENU_WIDTH_STANDARD))
  }

  @Builder
  private renderTopBarTitleContent() {
    Column({ space: 1 }) {
      Text(this.topBarTitleResource())
        .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })

      if (this.headerModel.subtitleKind !== 'none') {
        Row({ space: OrbitTokens.SPACE_XS }) {
          if (this.headerModel.degradedTone === 'connecting') {
            OrbitSpinner({
              spinnerSize: 10,
              tone: 'muted'
            })
          } else if (this.headerModel.degradedTone === 'danger') {
            Row()
              .width(6)
              .height(6)
              .borderRadius(3)
              .backgroundColor(this.store.palette.statusDanger)
          } else if (this.headerModel.degradedTone === 'warning') {
            Row()
              .width(6)
              .height(6)
              .borderRadius(3)
              .backgroundColor(this.store.palette.statusWarning)
          } else if (
            this.headerModel.subtitleKind === 'worktree_branch' ||
            this.headerModel.subtitleKind === 'host_worktree'
          ) {
            OrbitIcon({
              icon: $r('app.media.ic_lucide_git_branch'),
              iconSize: 10,
              iconColor: this.store.palette.fgMuted
            })
          }

          Text(this.topBarSubtitleResource(this.headerModel))
            .attributeModifier(orbitTextMeta(this.topBarSubtitleColor(this.headerModel), FontWeight.Normal))
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .flexShrink(1)

          if (this.headerModel.showsTitleChevron) {
            OrbitIcon({
              icon: $r('app.media.ic_lucide_chevron_down'),
              iconSize: 11,
              iconColor: this.store.palette.fgMuted
            })
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
    }
    .width('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private renderTopBarContent() {
    Row({ space: OrbitTokens.SPACE_XS }) {
      // 1. Leading Slot: `<` Back to Parent (focused subagent) OR borderless Sidebar toggle + 6vp amber dot
      if (this.headerModel.showsLeadingBack) {
        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_chevron_left'),
            iconSize: 19,
            iconColor: this.store.palette.iconPrimary
          })
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(Color.Transparent)
        .accessibilityText($r('app.string.header_back_to_parent'))
        .onClick(() => {
          this.navigateBackToParentSubagent();
        })
      } else {
        Stack({ alignContent: Alignment.TopEnd }) {
          Button({ type: ButtonType.Circle, stateEffect: true }) {
            OrbitIcon({
              icon: $r('app.media.ic_lucide_panel_left'),
              iconSize: 18,
              iconColor: !this.isCompactLayout() && this.store.shellStore.isSidebarCollapsed
                ? this.store.palette.iconSecondary
                : this.store.palette.iconPrimary
            })
          }
          .width(OrbitTokens.HIT_COMPACT)
          .height(OrbitTokens.HIT_COMPACT)
          .padding(0)
          .backgroundColor(Color.Transparent)
          .accessibilityText(
            this.isCompactLayout()
              ? (this.store.shellStore.sidebarOpen
                ? $r('app.string.sidebar_closeDrawerAria')
                : $r('app.string.sidebar_openDrawerAria'))
              : (this.store.shellStore.isSidebarCollapsed
                ? $r('app.string.sidebar_expandSidebarAria')
                : $r('app.string.sidebar_collapseSidebarAria'))
          )
          .onClick(() => {
            dismissHarmonyKeyboard(this.getUIContext());
            this.store.toggleSidebar();
          })

          if (
            (this.isCompactLayout() || this.store.shellStore.isSidebarCollapsed) &&
            this.store.totalPendingApprovals > 0
          ) {
            Row()
              .width(6)
              .height(6)
              .borderRadius(3)
              .backgroundColor(this.store.palette.statusWarning)
              .margin({ top: 9, right: 9 })
              .hitTestBehavior(HitTestMode.None)
          }
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
      }

      // 2. Center Title Block (blank on Draft; silent-when-healthy 2-line identity otherwise)
      if (this.headerModel.mode === 'draft') {
        Blank()
          .layoutWeight(1)
      } else if (this.headerModel.titleAction === 'pair_host') {
        Column() {
          this.renderTopBarTitleContent()
        }
        .layoutWeight(1)
        .accessibilityText($r('app.string.sidebar_pairHostAria'))
        .onClick(() => {
          this.store.scanQrAndPair(this.getUIContext().getHostContext());
        })
      } else if (this.headerModel.titleAction === 'reconnect') {
        Column() {
          this.renderTopBarTitleContent()
        }
        .layoutWeight(1)
        .onClick(() => {
          const h = this.selectedHost();
          if (h !== null) {
            this.store.reconnectHost(h.host_id);
          }
        })
      } else if (this.headerModel.titleAction === 'workspace_menu') {
        Column() {
          this.renderTopBarTitleContent()
        }
        .layoutWeight(1)
        .bindMenu(this.renderTitleMenu())
      } else {
        Column() {
          this.renderTopBarTitleContent()
        }
        .layoutWeight(1)
      }

      // 3. Trailing Controls: strictly <= 2 monochrome borderless glyphs ([Overview/Briefing] + [•••])
      if (this.hasPairedHosts()) {
        Row({ space: 2 }) {
          if (this.headerModel.showsOverviewButton) {
            Stack({ alignContent: Alignment.TopEnd }) {
              Button({ type: ButtonType.Circle, stateEffect: true }) {
                OrbitIcon({
                  icon: $r('app.media.ic_lucide_layout_list'),
                  iconSize: 18,
                  iconColor: (this.headerModel.mode === 'personal_agent' &&
                    (this.isExpandedDesktopLayout() ? this.store.showBriefingPanel : this.store.showBriefingSheet))
                    ? this.store.palette.accentPrimary
                    : this.store.palette.iconPrimary
                })
              }
              .width(OrbitTokens.HIT_COMPACT)
              .height(OrbitTokens.HIT_COMPACT)
              .padding(0)
              .backgroundColor(Color.Transparent)
              .accessibilityText(
                this.headerModel.mode === 'personal_agent'
                  ? ((this.isExpandedDesktopLayout() ? this.store.showBriefingPanel : this.store.showBriefingSheet)
                    ? $r('app.string.briefing_hideBriefing')
                    : $r('app.string.briefing_showBriefing'))
                  : $r('app.string.topbar_showOverview')
              )
              .onClick(() => {
                this.triggerHeaderOverviewOrBriefing(this.headerModel);
              })

              if (this.overviewDotColor(this.headerModel) !== null) {
                Row()
                  .width(6)
                  .height(6)
                  .borderRadius(3)
                  .backgroundColor(this.overviewDotColor(this.headerModel)!)
                  .margin({ top: 9, right: 9 })
                  .hitTestBehavior(HitTestMode.None)
              }
            }
            .width(OrbitTokens.HIT_COMPACT)
            .height(OrbitTokens.HIT_COMPACT)
          }

          Button({ type: ButtonType.Circle, stateEffect: true }) {
            OrbitIcon({
              icon: $r('app.media.ic_lucide_ellipsis'),
              iconSize: 18,
              iconColor: this.store.palette.iconPrimary
            })
          }
          .width(OrbitTokens.HIT_COMPACT)
          .height(OrbitTokens.HIT_COMPACT)
          .padding(0)
          .backgroundColor(Color.Transparent)
          .accessibilityText($r('app.string.sidebar_moreActionsAria'))
          .bindMenu(this.renderMoreMenu())
        }
        .alignItems(VerticalAlign.Center)
      } else {
        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_settings'),
            iconSize: 18,
            iconColor: this.store.palette.iconPrimary
          })
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(Color.Transparent)
        .accessibilityText($r('app.string.sidebar_settings'))
        .onClick(() => {
          this.store.openHostSettings();
        })
      }
    }
    .width('100%')
    .constraintSize({ minHeight: OrbitTokens.TOP_BAR_HEIGHT })
    .padding({
      left: Math.max(OrbitTokens.SPACE_SM, this.store.safeLeftVp),
      right: Math.max(this.store.shellStore.resolvedTopBarRightPaddingVp(), this.store.safeRightVp)
    })
    .alignItems(VerticalAlign.Center)
    .parallelGesture(
      TapGesture({ count: 1 }).onAction(() => {
        if (this.store.canDismissKeyboardOnTap()) {
          dismissHarmonyKeyboard(this.getUIContext());
        }
      })
    )
  }

  @Builder
  private renderMainContentHost() {
    Column({ space: 0 }) {
      // Solid top header (zero HdsNavigation blur/ghost-crossfade flicker across session switches)
      // with scroll-reactive bottom hairline (0 opacity at y == 0 and on Draft/Unpaired).
      Column({ space: 0 }) {
        this.renderTopBarContent()
        Divider()
          .strokeWidth(OrbitTokens.HAIRLINE)
          .color(this.store.palette.hairline)
          .opacity(this.headerModel.allowsScrollDivider && this.isStageScrolledFromTop ? 1 : 0)
          .animation({
            duration: OrbitTheme.resolveDuration(150, this.store.shellStore.reducedMotion),
            curve: Curve.EaseOut
          })
      }
      .width('100%')
      .padding({ top: this.store.safeTopVp })
      .backgroundColor(this.store.palette.canvas)
      .expandSafeArea([SafeAreaType.SYSTEM, SafeAreaType.CUTOUT], [SafeAreaEdge.TOP])
      .zIndex(3)

      Row({ space: 0 }) {
        if (this.isShowingPaSetup()) {
          Column() {
            PersonalAgentSetupCard()
          }
          .layoutWeight(1)
          .constraintSize({ minWidth: this.isCompactLayout() ? 0 : 360 })
          .height('100%')
          .backgroundColor(this.store.palette.canvas)
        } else if (this.isHalfFoldedHover()) {
          FolderStack({ upperItems: ['orbit_stage_upper'] }) {
            Column() {
              StreamStage({
                onScrolledFromTopChange: (scrolled: boolean): void => {
                  if (this.isStageScrolledFromTop !== scrolled) {
                    this.isStageScrolledFromTop = scrolled;
                  }
                }
              })
            }
            .id('orbit_stage_upper')
            .width('100%')
            .height('100%')
            .zIndex(2)
            .parallelGesture(
              TapGesture({ count: 1 }).onAction(() => {
                if (this.store.canDismissKeyboardOnTap()) {
                  dismissHarmonyKeyboard(this.getUIContext());
                }
              })
            )

            Column() {
              if (this.hasPairedHosts()) {
                PlanReviewCard()
                StickyDecisionDock()
                OmniComposer()
              }
            }
            .width('100%')
            .alignItems(HorizontalAlign.Center)
            .backgroundColor(Color.Transparent)
            .zIndex(1)
          }
          .enableAnimation(!this.store.shellStore.reducedMotion)
          .autoHalfFold(true)
          .alignContent(Alignment.Bottom)
          .layoutWeight(1)
          .constraintSize({ minWidth: this.isCompactLayout() ? 0 : 360 })
          .height('100%')
          .backgroundColor(this.store.palette.canvas)
        } else {
          // Seamless unified canvas: full-height StreamStage with canvas-colored feather veil
          // beneath a completely transparent floating Composer dock (Desktop seamless canvas +
          // iOS scroll-under ergonomics, zero opaque dock background or dark seam).
          Stack({ alignContent: Alignment.Bottom }) {
            Column() {
              StreamStage({
                bottomDockInsetVp: this.hasPairedHosts() ? this.bottomDockHeightVp : 0,
                onScrolledFromTopChange: (scrolled: boolean): void => {
                  if (this.isStageScrolledFromTop !== scrolled) {
                    this.isStageScrolledFromTop = scrolled;
                  }
                }
              })
            }
            .width('100%')
            .height('100%')
            .parallelGesture(
              TapGesture({ count: 1 }).onAction(() => {
                if (this.store.canDismissKeyboardOnTap()) {
                  dismissHarmonyKeyboard(this.getUIContext());
                }
              })
            )

            if (this.hasPairedHosts()) {
              Column() {
                PlanReviewCard()
                StickyDecisionDock()
                OmniComposer()
              }
              .width('100%')
              .alignItems(HorizontalAlign.Center)
              .backgroundColor(Color.Transparent)
              .onTouch((_ev: TouchEvent): void => {})
              .onAreaChange((_oldArea: Area, newArea: Area) => {
                const h = Math.round(Number(newArea.height));
                if (h > 0 && Math.abs(h - this.bottomDockHeightVp) >= 2) {
                  this.bottomDockHeightVp = h;
                }
              })
            }
          }
          .layoutWeight(1)
          .constraintSize({ minWidth: this.isCompactLayout() ? 0 : 360 })
          .height('100%')
          .backgroundColor(this.store.palette.canvas)
        }

        // Wide (>= 1024vp) persistent 304vp Personal Agent Briefing rail (yields when side panel opens)
        if (this.shouldDockBriefingRail() && !this.store.sidePanelStore.isOpen) {
          Column() {
            PersonalAgentBriefingPanel({
              embedded: true,
              onClose: () => {
                this.store.closeBriefingPanel();
              }
            })
          }
          .width(BRIEFING_RAIL_WIDTH_VP)
          .height('100%')
          .border({
            width: { left: OrbitTokens.HAIRLINE },
            color: this.store.palette.hairline
          })
        }

        // Single unified Side Panel Container (sm or tight insets: bottom Sheet; md/lg: inline right pane)
        if (this.hasPairedHosts()) {
          OrbitSidePanelContainer({
            inlineWidthVp: this.shellLayout.sidePanelWidthVp,
            sidePanelInline: this.shellLayout.sidePanelInline,
            launchpadHostId: this.store.selectedHostId,
            launchpadAgentId: this.store.isNewSessionDraft
              ? null
              : (this.store.selectedAgentId.length > 0 ? this.store.selectedAgentId : null),
            launchpadCwd: this.store.activeCwd
          })
        }
      }
      .width('100%')
      .layoutWeight(1)
      .padding({
        left: this.store.safeLeftVp,
        right: this.store.safeRightVp
      })

      // Dedicated keyboard avoidance spacer animated inside UIContext.animateTo + UIUtils.applySync.
      // Disabled when a foreground modal sheet / cover / compact side-panel sheet owns the IME so
      // background Stage / OmniComposer never jumps behind the scrim (BUG-003).
      Column()
        .width('100%')
        .height(this.stageKeyboardAvoidanceHeightVp())
        .backgroundColor(this.store.palette.canvas)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.canvas)
  }

  private canSwipeOpenCompactDrawer(): boolean {
    return (
      this.isCompactLayout() &&
      !this.renderedSidebarVisible &&
      !this.store.shellStore.isModalSheetPresented &&
      !this.store.sidePanelStore.isOpen &&
      !this.store.showModelPickerSheet &&
      !this.store.composerOverlayVisible
    );
  }

  private handleStageSwipeOpenStart(): void {
    this.isEdgePullingOpenDrawer = false;
    this.compactDrawerPanAxisDecided = false;
    this.compactDrawerDragStartX = this.compactDrawerClosedX();
    this.compactDrawerDragOffsetVp = this.compactDrawerClosedX();
  }

  private handleStageSwipeOpenUpdate(offsetX: number, offsetY: number): void {
    if (!this.canSwipeOpenCompactDrawer()) {
      return;
    }
    if (!this.compactDrawerPanAxisDecided) {
      const absX = Math.abs(offsetX);
      const absY = Math.abs(offsetY);
      if (absX < 10 && absY < 10) {
        return;
      }
      this.compactDrawerPanAxisDecided = true;
      if (offsetX > 0 && absX > absY * 1.45) {
        this.isEdgePullingOpenDrawer = true;
        this.isSwipingCompactDrawer = true;
        this.clearCompactDrawerScrimTimer();
        this.compactDrawerScrimBlocking = true;
        this.store.shellStore.setCompactDrawerSwipeActive(true);
        this.compactDrawerAnimParam = { duration: 0, curve: Curve.Linear };
      } else {
        this.isEdgePullingOpenDrawer = false;
        return;
      }
    }
    if (!this.isEdgePullingOpenDrawer) {
      return;
    }
    const width = Math.max(240, this.shellLayout.sidebarWidthVp);
    const closedX = this.compactDrawerClosedX();
    const clamped = Math.max(closedX, Math.min(0, closedX + offsetX));
    this.compactDrawerDragOffsetVp = clamped;
    this.compactDrawerTranslateX = clamped;
    this.drawerScrimOpacity = Math.max(0, Math.min(1, 1 + clamped / width));
  }

  private handleStageSwipeOpenEnd(velocityX: number): void {
    const wasPulling = this.isEdgePullingOpenDrawer;
    this.isEdgePullingOpenDrawer = false;
    this.isSwipingCompactDrawer = false;
    this.compactDrawerPanAxisDecided = false;
    if (!wasPulling) {
      return;
    }
    this.store.shellStore.setCompactDrawerSwipeActive(false);
    const width = Math.max(240, this.shellLayout.sidebarWidthVp);
    const shouldOpen = this.compactDrawerDragOffsetVp > -width * 0.72 || velocityX > 420;
    const targetX = shouldOpen ? 0 : this.compactDrawerClosedX();
    const remaining = targetX - this.compactDrawerTranslateX;
    const normVel = Math.abs(remaining) >= 1
      ? Math.max(-12, Math.min(12, velocityX / remaining))
      : 0;
    if (shouldOpen) {
      dismissHarmonyKeyboard(this.getUIContext());
      this.store.shellStore.sidebarOpen = true;
      this.animateCompactDrawerTo(true, normVel);
    } else {
      this.store.shellStore.sidebarOpen = false;
      this.animateCompactDrawerTo(false, normVel);
    }
  }

  private handleStageSwipeOpenCancel(): void {
    const wasPulling = this.isEdgePullingOpenDrawer;
    this.isEdgePullingOpenDrawer = false;
    this.isSwipingCompactDrawer = false;
    this.compactDrawerPanAxisDecided = false;
    if (wasPulling) {
      this.store.shellStore.setCompactDrawerSwipeActive(false);
      this.animateCompactDrawerTo(false, 0);
    }
  }

  private handleCompactDrawerPanStart(requireHorizontalDominance: boolean): void {
    this.compactDrawerPanAxisDecided = !requireHorizontalDominance;
    this.isSwipingCompactDrawer = !requireHorizontalDominance;
    this.compactDrawerDragStartX = this.compactDrawerTranslateX;
    this.compactDrawerDragOffsetVp = this.compactDrawerTranslateX;
    if (!requireHorizontalDominance) {
      this.store.shellStore.setCompactDrawerSwipeActive(true);
      this.compactDrawerAnimParam = { duration: 0, curve: Curve.Linear };
    }
  }

  private handleCompactDrawerPanUpdate(offsetX: number, offsetY: number): void {
    if (!this.compactDrawerPanAxisDecided) {
      const absX = Math.abs(offsetX);
      const absY = Math.abs(offsetY);
      if (absX < 6 && absY < 6) {
        return;
      }
      this.compactDrawerPanAxisDecided = true;
      if (offsetX < 0 && absX > absY * 1.2) {
        this.isSwipingCompactDrawer = true;
        this.store.shellStore.setCompactDrawerSwipeActive(true);
        this.compactDrawerAnimParam = { duration: 0, curve: Curve.Linear };
      } else {
        this.isSwipingCompactDrawer = false;
        return;
      }
    }
    if (!this.isSwipingCompactDrawer) {
      return;
    }
    const width = Math.max(240, this.shellLayout.sidebarWidthVp);
    const closedX = this.compactDrawerClosedX();
    const clamped = Math.max(closedX, Math.min(0, this.compactDrawerDragStartX + offsetX));
    this.compactDrawerDragOffsetVp = clamped;
    this.compactDrawerTranslateX = clamped;
    this.drawerScrimOpacity = Math.max(0, Math.min(1, 1 + clamped / width));
  }

  private handleCompactDrawerPanEnd(velocityX: number): void {
    const wasSwiping = this.isSwipingCompactDrawer;
    this.isSwipingCompactDrawer = false;
    this.compactDrawerPanAxisDecided = false;
    if (!wasSwiping) {
      return;
    }
    this.store.shellStore.setCompactDrawerSwipeActive(false);
    const width = Math.max(240, this.shellLayout.sidebarWidthVp);
    const shouldClose = this.compactDrawerDragOffsetVp < -width * 0.28 || velocityX < -420;
    const targetX = shouldClose ? this.compactDrawerClosedX() : 0;
    const remaining = targetX - this.compactDrawerTranslateX;
    const normVel = Math.abs(remaining) >= 1
      ? Math.max(-12, Math.min(12, velocityX / remaining))
      : 0;
    if (shouldClose) {
      this.store.shellStore.sidebarOpen = false;
      this.animateCompactDrawerTo(false, normVel);
    } else {
      this.animateCompactDrawerTo(true, normVel);
    }
  }

  private handleCompactDrawerPanCancel(): void {
    const wasSwiping = this.isSwipingCompactDrawer;
    this.isSwipingCompactDrawer = false;
    this.compactDrawerPanAxisDecided = false;
    if (wasSwiping) {
      this.store.shellStore.setCompactDrawerSwipeActive(false);
      this.animateCompactDrawerTo(this.store.shellStore.sidebarOpen, 0);
    }
  }

  build() {
    Stack() {
      if (this.isCompactLayout()) {
        // Compact (`sm`) GPU-Composited Native Spring Overlay Drawer (zero relayout, warm FleetSidebar,
        // 120Hz RSNode translateX + synchronized scrim opacity + interactive left-swipe dismiss)
        Stack({ alignContent: Alignment.Start }) {
          Column() {
            this.renderMainContentHost()
          }
          .width('100%')
          .height('100%')
          .parallelGesture(
            PanGesture({ direction: PanDirection.Right, distance: 16 })
              .onActionStart(() => {
                this.handleStageSwipeOpenStart();
              })
              .onActionUpdate((event: GestureEvent) => {
                this.handleStageSwipeOpenUpdate(event.offsetX, event.offsetY);
              })
              .onActionEnd((event: GestureEvent) => {
                this.handleStageSwipeOpenEnd(event.velocityX);
              })
              .onActionCancel(() => {
                this.handleStageSwipeOpenCancel();
              })
          )

          // Edge-to-edge Scrim (GPU opacity synchronized 1:1 with drawer position)
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor(this.store.palette.scrim)
            .opacity(this.drawerScrimOpacity)
            .animation(this.compactDrawerAnimParam)
            .hitTestBehavior(
              this.renderedSidebarVisible || this.compactDrawerScrimBlocking
                ? HitTestMode.Block
                : HitTestMode.None
            )
            .accessibilityLevel(this.renderedSidebarVisible ? 'auto' : 'no')
            .expandSafeArea(
              [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
              [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END]
            )
            .onClick(() => {
              dismissHarmonyKeyboard(this.getUIContext());
              this.store.shellStore.sidebarOpen = false;
            })
            .gesture(
              PanGesture({ direction: PanDirection.Horizontal, distance: 8 })
                .onActionStart(() => {
                  this.handleCompactDrawerPanStart(false);
                })
                .onActionUpdate((event: GestureEvent) => {
                  this.handleCompactDrawerPanUpdate(event.offsetX, event.offsetY);
                })
                .onActionEnd((event: GestureEvent) => {
                  this.handleCompactDrawerPanEnd(event.velocityX);
                })
                .onActionCancel(() => {
                  this.handleCompactDrawerPanCancel();
                })
            )

          // Warm Overlay Drawer Panel (always-mounted offscreen GPU node for zero frame-1 pop)
          Column() {
            FleetSidebar()
          }
          .width(this.shellLayout.sidebarWidthVp)
          .height('100%')
          .backgroundColor(this.store.palette.drawer)
          .shadow(ShadowStyle.OUTER_DEFAULT_MD)
          .expandSafeArea(
            [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
            [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START]
          )
          .translate({ x: this.compactDrawerTranslateX })
          .animation(this.compactDrawerAnimParam)
          .hitTestBehavior(this.renderedSidebarVisible ? HitTestMode.Default : HitTestMode.None)
          .accessibilityLevel(this.renderedSidebarVisible ? 'auto' : 'no-hide-descendants')
          .parallelGesture(
            PanGesture({ direction: PanDirection.Left, distance: 12 })
              .onActionStart(() => {
                this.handleCompactDrawerPanStart(true);
              })
              .onActionUpdate((event: GestureEvent) => {
                this.handleCompactDrawerPanUpdate(event.offsetX, event.offsetY);
              })
              .onActionEnd((event: GestureEvent) => {
                this.handleCompactDrawerPanEnd(event.velocityX);
              })
              .onActionCancel(() => {
                this.handleCompactDrawerPanCancel();
              })
          )
        }
        .width('100%')
        .height('100%')
      } else {
        SideBarContainer(SideBarContainerType.Embed) {
          // Left Pane: FleetSidebar + lg draggable right-edge resize sash (240–360 vp persisted)
          Row({ space: 0 }) {
            Column() {
              FleetSidebar()
            }
            .layoutWeight(1)
            .height('100%')

            if (this.store.shellStore.breakpoint === 'lg') {
              Stack({ alignContent: Alignment.Center }) {
                Column()
                  .width(this.isDraggingSidebarWidth ? 2 : OrbitTokens.HAIRLINE)
                  .height('100%')
                  .backgroundColor(
                    this.isDraggingSidebarWidth
                      ? this.store.palette.borderStrong
                      : this.store.palette.hairline
                  )
              }
              .width(OrbitTokens.SPACE_SM)
              .height('100%')
              .backgroundColor(Color.Transparent)
              .accessibilityText($r('app.string.sidebar_expandSidebarAria'))
              .gesture(
                PanGesture({ direction: PanDirection.Horizontal, distance: 2 })
                  .onActionStart(() => {
                    this.isDraggingSidebarWidth = true;
                    this.sidebarDragStartWidthVp = this.store.shellStore.sidebarWidthLgVp;
                  })
                  .onActionUpdate((event: GestureEvent) => {
                    this.store.shellStore.setSidebarWidthLgVp(
                      this.sidebarDragStartWidthVp + event.offsetX,
                      false
                    );
                  })
                  .onActionEnd(() => {
                    this.isDraggingSidebarWidth = false;
                    this.store.shellStore.setSidebarWidthLgVp(
                      this.store.shellStore.sidebarWidthLgVp,
                      true
                    );
                  })
                  .onActionCancel(() => {
                    this.isDraggingSidebarWidth = false;
                  })
              )
            }
          }
          .width('100%')
          .height('100%')

          this.renderMainContentHost()
        }
        .showControlButton(false)
        .showSideBar(this.renderedSidebarVisible)
        .sideBarWidth(this.shellLayout.sidebarWidthVp)
        .minSideBarWidth(this.store.shellStore.resolvedMinSideBarWidth())
        .maxSideBarWidth(this.store.shellStore.resolvedMaxSideBarWidth())
        .divider({
          strokeWidth: this.store.shellStore.breakpoint === 'lg' ? 0 : OrbitTokens.HAIRLINE,
          color: this.store.palette.hairline
        })
        .onChange((isOpen: boolean) => {
          this.renderedSidebarVisible = isOpen;
          this.store.shellStore.isSidebarCollapsed = !isOpen;
          this.store.shellStore.sidebarOpen = isOpen;
        })
        .width('100%')
        .height('100%')
      }

      // External keyboard shortcut host (md / lg)
      this.renderKeyboardShortcutAnchors()

      // Sole bindSheet in AdaptiveWorkspace: Standard Single Modal Sheet Router.
      // Exit confirmation is routed EXCLUSIVELY through the mounted `OrbitModalContentRouter`'s
      // immutable `presentationId` (`aboutToAppear` / `aboutToDisappear`) — NO secondary mutable
      // `bindSheet.onDisappear` callback reading live state (R3-P1-8).
      Column()
        .width('100%')
        .height('100%')
        .hitTestBehavior(HitTestMode.None)
        .bindSheet($$this.store.shellStore.isStandardSheetPresented, this.buildSingleModalSheet(), {
          detents: this.modalSheetDetents(),
          preferType: this.modalSheetPreferType(),
          width: this.modalSheetWidth(),
          dragBar: true,
          showClose: false,
          radius: { topLeft: 20, topRight: 20, bottomLeft: 0, bottomRight: 0 },
          keyboardAvoidMode: SheetKeyboardAvoidMode.NONE,
          backgroundColor: this.modalSheetBgColor(),
          onWillDismiss: (action: DismissSheetAction) => {
            if (action.reason === DismissReason.PRESS_BACK && this.store.keyboardHeightVp > 0) {
              dismissHarmonyKeyboard(this.getUIContext());
              return;
            }
            dismissHarmonyKeyboard(this.getUIContext());
            action.dismiss();
          }
        })

      // Full-Screen Native Page Host (Settings aligned with Claude / ChatGPT / HarmonyOS Settings).
      // Shares the same serialized wait-for-disappear lifecycle as `bindSheet` so sheet <-> page swaps
      // never overlap, while supporting native right-edge spring push and subpage-aware Back gestures.
      Column()
        .width(0)
        .height(0)
        .hitTestBehavior(HitTestMode.None)
        .bindContentCover(
          $$this.store.shellStore.isFullScreenPagePresented,
          this.buildFullScreenPageCover(),
          {
            backgroundColor: this.store.palette.groupedCanvas,
            enableSafeArea: false,
            transition: this.fullScreenPageTransition(),
            onWillDismiss: (action: DismissContentCoverAction) => {
              if (action.reason === DismissReason.PRESS_BACK) {
                if (this.shellStore.tryConsumeFullScreenSubpageBack()) {
                  return;
                }
              }
              dismissHarmonyKeyboard(this.getUIContext());
              action.dismiss();
            }
          }
        )

      // Independent Non-Dismissing External Link In-App Browser Cover.
      // Stacks above any open sheet (`bindSheet`) or full-screen page (`bindContentCover`) without
      // touching `shellStore.modalRoute` so Board / `/btw` / Files / Scripts stay intact underneath.
      // Exit cleanup is routed EXCLUSIVELY through the mounted overlay's immutable `presentationId`
      // (`aboutToDisappear` / `onClose`) so a late exit from A can NEVER close a newer browser B.
      Column()
        .width(0)
        .height(0)
        .hitTestBehavior(HitTestMode.None)
        .bindContentCover(
          $$this.store.shellStore.isExternalBrowserPresented,
          this.buildExternalBrowserCover(),
          {
            backgroundColor: this.store.palette.canvas,
            enableSafeArea: false,
            transition: this.fullScreenPageTransition(),
            onWillDismiss: (action: DismissContentCoverAction) => {
              if (action.reason === DismissReason.PRESS_BACK) {
                if (this.shellStore.tryConsumeExternalBrowserBack()) {
                  return;
                }
              }
              dismissHarmonyKeyboard(this.getUIContext());
              action.dismiss();
            }
          }
        )

      // True Full-Screen Edge-to-Edge Lightbox Host for `image_viewer` & `diagram_viewer` (diagrams + math) (P1-9 + R3-P1-8 + PM-01).
      // Keyed by `activeLightboxPresentationId` via `ForEach` so consecutive image->diagram->math swaps
      // mount a fresh `OrbitModalContentRouter` capturing the new immutable `presentationId`.
      if (this.store.shellStore.isLightboxPresented && this.store.shellStore.modalRoute !== null) {
        Column() {
          ForEach(
            this.lightboxPresentationIds(),
            (lbId: number) => {
              OrbitModalContentRouter({
                route: this.store.shellStore.modalRoute,
                presentationId: lbId,
                onClose: (id: number) => {
                  this.shellStore.closeModalByPresentationId(id);
                },
                onNativeDisappear: (id: number) => {
                  this.shellStore.closeModalByPresentationId(id);
                }
              })
            },
            (lbId: number): string => `lb_${lbId}`
          )
        }
        .width('100%')
        .height('100%')
        .zIndex(999)
        .backgroundColor(
          this.store.shellStore.modalRoute.kind === 'image_viewer'
            ? this.store.palette.terminalBg
            : this.store.palette.canvas
        )
        .expandSafeArea(
          [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
          [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END]
        )
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.canvas)
    .onKeyEvent((event: KeyEvent) => {
      this.handleWorkspaceKeyEvent(event);
    })
    .onAreaChange((_oldArea: Area, newArea: Area) => {
      const w = Number(newArea.width);
      const h = Number(newArea.height);
      if (w > 0 || h > 0) {
        this.store.updateWindowSize(w, h);
        if (this.isCompactLayout() && !this.renderedSidebarVisible && !this.isSwipingCompactDrawer) {
          const closedX = this.compactDrawerClosedX();
          if (this.compactDrawerTranslateX !== closedX) {
            this.compactDrawerAnimParam = { duration: 0, curve: Curve.Linear };
            this.compactDrawerTranslateX = closedX;
          }
        }
      }
    })
  }
}
