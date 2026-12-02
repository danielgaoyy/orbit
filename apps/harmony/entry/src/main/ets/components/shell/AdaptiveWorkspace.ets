import { UIUtils, curves } from '@kit.ArkUI';
import {
  DividerShowType,
  HdsNavigation,
  HdsNavigationTitleMode,
  ScrollEffectType
} from '@kit.UIDesignKit';
import { HostCardDto } from '../../model/OrbitTypes';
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
import { OrbitSidePanelStore } from '../../model/stores/OrbitSidePanelStore';
import {
  OrbitTokens,
  orbitCompactMenu,
  orbitMenuItem,
  orbitMenuSymbol,
  orbitTextMeta,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import {
  dismissHarmonyKeyboard,
  resolveHostStatusColor,
  resolveSelectedHost
} from '../common/OrbitCommonControls';
import {
  TopBarDisplayModel,
  isWorkspaceCwdUnset,
  resolveConnectionStateResource,
  resolveTopBarDisplayModel
} from './TopBarDisplayModel';
import { FleetSidebar } from './FleetSidebar';
import { OrbitModalContentRouter } from './OrbitModalContentRouter';
import { OrbitSidePanelContainer } from '../panel/OrbitSidePanelContainer';
import { SubagentCrewMiniDock } from '../panel/SubagentCrewMiniDock';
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
  @Local private shellStore: OrbitShellStore = orbitRuntime().shellStore;
  @Local private sidePanelStore: OrbitSidePanelStore = orbitRuntime().sidePanelStore;
  private mainNavStack: NavPathStack = new NavPathStack();
  @Local private isDraggingSidebarWidth: boolean = false;
  @Local private bottomDockHeightVp: number = 112;
  @Local private renderedSidebarVisible: boolean = false;
  @Local private compactDrawerTranslateX: number = -324;
  @Local private drawerScrimOpacity: number = 0;
  @Local private compactDrawerAnimParam: AnimateParam = { duration: 0, curve: Curve.Linear };
  private lastSidebarBreakpoint: string = '';
  private isSwipingCompactDrawer: boolean = false;
  private compactDrawerPanAxisDecided: boolean = false;
  private compactDrawerDragStartX: number = 0;
  private compactDrawerDragOffsetVp: number = 0;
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
    this.compactDrawerTranslateX = open ? 0 : this.compactDrawerClosedX();
    this.drawerScrimOpacity = open ? 1 : 0;
  }

  private animateCompactDrawerTo(targetOpen: boolean, releaseVelocity: number = 0): void {
    const targetX = targetOpen ? 0 : this.compactDrawerClosedX();
    const targetAlpha = targetOpen ? 1 : 0;

    if (this.shellStore.reducedMotion) {
      this.compactDrawerAnimParam = { duration: 0, curve: Curve.Linear };
      this.renderedSidebarVisible = targetOpen;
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
    return this.hasPairedHosts() && !this.store.showPersonalAgentSetup && this.store.currentAgent === null;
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

  private currentTopBarModel(): TopBarDisplayModel {
    const host = this.selectedHost();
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
      connectionState: host?.connection_state ?? '',
      viaSshTunnel: host?.via_ssh_tunnel === true,
      gitBranch: this.store.resolveWorkspaceBranch(this.store.activeCwd)
    });
  }

  private topBarTitleResource(): ResourceStr {
    const model = this.currentTopBarModel();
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

  private topStatusDotColor(): ResourceColor {
    return resolveHostStatusColor(this.selectedHost(), this.store);
  }

  private topBarSubtitleResource(): ResourceStr {
    const model = this.currentTopBarModel();
    if (model.subtitleKind === 'no_hosts') {
      return $r('app.string.sidebar_noHostsTitle');
    }
    if (model.subtitleKind === 'hosts_count') {
      return $r('app.string.sidebar_hostsCount', this.store.hosts.length);
    }
    if (model.subtitleKind === 'select_project') {
      return $r('app.string.sidebar_selectProject');
    }
    if (model.subtitleKind === 'new_conv') {
      return $r('app.string.sidebar_newConversation');
    }
    if (model.subtitleKind === 'host_select_project') {
      return $r('app.string.sidebar_hostSelectProject', model.subtitleHostName);
    }
    return model.subtitleText;
  }

  private isTopBarConnTargetSubtitle(): boolean {
    return this.currentTopBarModel().subtitleKind === 'conn_target';
  }

  private topBarConnStateResource(): Resource {
    const host = this.selectedHost();
    return resolveConnectionStateResource(host?.connection_state ?? '', host?.via_ssh_tunnel === true);
  }

  private topBarConnTargetText(): string {
    return this.currentTopBarModel().subtitleTarget;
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

  private openActiveWorkspaceScripts(): void {
    const ctx = this.activeWorktreeContext();
    if (ctx === null) {
      return;
    }
    dismissHarmonyKeyboard(this.getUIContext());
    this.store.openWorkspaceScriptsSheet(ctx.hostId, ctx.workspaceId, ctx.title);
  }

  private openFolderFromHeader(): void {
    dismissHarmonyKeyboard(this.getUIContext());
    this.store.browseDirectory(this.isWorkspaceCwdUnset() ? null : this.store.activeCwd);
  }

  private modalSheetDetents(): [(SheetSize | Length), (SheetSize | Length)?, (SheetSize | Length)?] {
    const kind = this.store.shellStore.modalRoute?.kind;
    if (kind === 'rename_workspace') {
      return [240, SheetSize.MEDIUM];
    }
    if (
      kind === 'host_settings' ||
      kind === 'image_viewer' ||
      kind === 'diagram_viewer'
    ) {
      return [SheetSize.LARGE];
    }
    if (
      kind === 'work_picker' ||
      kind === 'archived' ||
      kind === 'create_workspace_v2' ||
      kind === 'workspace_scripts' ||
      kind === 'worktree_handoff' ||
      kind === 'export_transcript' ||
      kind === 'directory_browser'
    ) {
      return [SheetSize.MEDIUM, SheetSize.LARGE];
    }
    return [SheetSize.LARGE, SheetSize.MEDIUM];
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
    if (kind === 'rename_workspace') {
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
    if (kind === 'host_settings') {
      return Math.min(640, this.store.windowWidthVp - 48);
    }
    return Math.min(540, this.store.windowWidthVp - 48);
  }

  private modalSheetBgColor(): ResourceColor {
    const kind = this.store.shellStore.modalRoute?.kind;
    if (kind === 'image_viewer') {
      return this.store.palette.scrim;
    }
    if (
      kind === 'global_search' ||
      kind === 'export_transcript' ||
      kind === 'pa_briefing' ||
      kind === 'diagram_viewer'
    ) {
      return this.store.palette.canvas;
    }
    return this.store.palette.drawer;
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
    return this.shellStore.activeSheetPresentationId > 0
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
  private renderTitleMenu() {
    Menu() {
      MenuItem({
        symbolStartIcon: orbitMenuSymbol($r('sys.symbol.folder'), this.store.palette.iconPrimary),
        content: $r('app.string.sidebar_openFolder')
      })
        .attributeModifier(orbitMenuItem(this.store.palette))
        .onClick(() => {
          this.openFolderFromHeader();
        })

      MenuItem({
        symbolStartIcon: orbitMenuSymbol($r('sys.symbol.square_and_square'), this.store.palette.iconPrimary),
        content: $r('app.string.sidebar_copyPath')
      })
        .attributeModifier(orbitMenuItem(this.store.palette))
        .onClick(() => {
          this.store.copyToClipboard(this.store.activeCwd, '');
        })
    }
    .attributeModifier(orbitCompactMenu(this.store.palette, OrbitTokens.MENU_WIDTH_COMPACT))
  }

  @Builder
  private renderMoreMenu() {
    Menu() {
      MenuItemGroup() {
        MenuItem({
          symbolStartIcon: orbitMenuSymbol($r('sys.symbol.person_2'), this.store.palette.iconPrimary),
          content: $r('app.string.sidebar_personalRouter')
        })
          .attributeModifier(orbitMenuItem(this.store.palette))
          .onClick(() => {
            this.store.openPersonalAgentHome();
          })

        MenuItem({
          symbolStartIcon: orbitMenuSymbol($r('sys.symbol.magnifyingglass'), this.store.palette.iconPrimary),
          content: $r('app.string.nav_search_fleet')
        })
          .attributeModifier(orbitMenuItem(this.store.palette))
          .onClick(() => {
            this.store.openGlobalSearch();
          })

        MenuItem({
          symbolStartIcon: orbitMenuSymbol($r('sys.symbol.folder'), this.store.palette.iconPrimary),
          content: $r('app.string.nav_file_explorer')
        })
          .attributeModifier(orbitMenuItem(this.store.palette))
          .onClick(() => {
            this.store.openFileExplorer();
          })

        MenuItem({
          symbolStartIcon: orbitMenuSymbol($r('sys.symbol.arrow_left_arrow_right'), this.store.palette.iconPrimary),
          content: $r('app.string.nav_git_review'),
          labelInfo: this.diffFileSubtitle()
        })
          .attributeModifier(orbitMenuItem(this.store.palette))
          .onClick(() => {
            this.store.toggleTopBarGitDiff();
          })

        MenuItem({
          symbolStartIcon: orbitMenuSymbol($r('sys.symbol.code_square'), this.store.palette.iconPrimary),
          content: $r('app.string.nav_terminal'),
          labelInfo: this.terminalSubtitle()
        })
          .attributeModifier(orbitMenuItem(this.store.palette))
          .onClick(() => {
            this.store.openPtyTerminal();
          })

        MenuItem({
          symbolStartIcon: orbitMenuSymbol($r('sys.symbol.doc_text'), this.store.palette.iconPrimary),
          content: $r('app.string.nav_workspace_board')
        })
          .attributeModifier(orbitMenuItem(this.store.palette))
          .onClick(() => {
            this.store.openWorkspaceBoard();
          })

        if (this.hasActiveConversation()) {
          MenuItem({
            symbolStartIcon: orbitMenuSymbol($r('sys.symbol.person_2'), this.store.palette.iconPrimary),
            content: $r('app.string.nav_subagent_crew')
          })
            .attributeModifier(orbitMenuItem(this.store.palette))
            .onClick(() => {
              this.store.openSubagentCrewPanel(this.store.selectedHostId, this.store.selectedAgentId);
            })
        }

        if (this.activeWorktreeContext() !== null) {
          MenuItem({
            symbolStartIcon: orbitMenuSymbol($r('sys.symbol.arrow_triangle_divide'), this.store.palette.iconPrimary),
            content: $r('app.string.handoff_title')
          })
            .attributeModifier(orbitMenuItem(this.store.palette))
            .onClick(() => {
              this.openActiveWorktreeHandoff();
            })

          MenuItem({
            symbolStartIcon: orbitMenuSymbol($r('sys.symbol.play_circle'), this.store.palette.iconPrimary),
            content: $r('app.string.scripts_title')
          })
            .attributeModifier(orbitMenuItem(this.store.palette))
            .onClick(() => {
              this.openActiveWorkspaceScripts();
            })
        }

        MenuItem({
          symbolStartIcon: orbitMenuSymbol($r('sys.symbol.message'), this.store.palette.iconPrimary),
          content: $r('app.string.nav_side_question')
        })
          .attributeModifier(orbitMenuItem(this.store.palette))
          .onClick(() => {
            this.store.openSideQuestionSheet();
          })

        MenuItem({
          symbolStartIcon: orbitMenuSymbol($r('sys.symbol.clock'), this.store.palette.iconPrimary),
          content: $r('app.string.nav_automations')
        })
          .attributeModifier(orbitMenuItem(this.store.palette))
          .onClick(() => {
            this.store.openAutomationsSheet();
          })

        MenuItem({
          symbolStartIcon: orbitMenuSymbol($r('sys.symbol.house'), this.store.palette.iconPrimary),
          content: $r('app.string.briefing_ariaLabel')
        })
          .attributeModifier(orbitMenuItem(this.store.palette))
          .onClick(() => {
            this.store.openBriefingPanelTab();
          })

        MenuItem({
          symbolStartIcon: orbitMenuSymbol($r('sys.symbol.link'), this.store.palette.iconPrimary),
          content: $r('app.string.nav_personal_router')
        })
          .attributeModifier(orbitMenuItem(this.store.palette))
          .onClick(() => {
            this.store.openRouterMeshSheet();
          })
      }

      if (this.hasActiveConversation()) {
        MenuItemGroup() {
          MenuItem({
            symbolStartIcon: orbitMenuSymbol($r('sys.symbol.arrow_triangle_divide'), this.store.palette.iconPrimary),
            content: $r('app.string.topbar_forkConversation')
          })
            .attributeModifier(orbitMenuItem(this.store.palette))
            .onClick(() => {
              this.store.forkCurrentSession(false);
            })

          MenuItem({
            symbolStartIcon: orbitMenuSymbol($r('sys.symbol.arrow_triangle_divide'), this.store.palette.iconPrimary),
            content: $r('app.string.topbar_forkInWorktree')
          })
            .attributeModifier(orbitMenuItem(this.store.palette))
            .onClick(() => {
              this.store.forkCurrentSession(true);
            })

          MenuItem({
            symbolStartIcon: orbitMenuSymbol($r('sys.symbol.upload'), this.store.palette.iconPrimary),
            content: $r('app.string.nav_export_transcript')
          })
            .attributeModifier(orbitMenuItem(this.store.palette))
            .onClick(() => {
              this.store.openExportTranscriptSheet();
            })

          MenuItem({
            symbolStartIcon: orbitMenuSymbol($r('sys.symbol.archivebox'), this.store.palette.statusDanger),
            content: $r('app.string.common_archive')
          })
            .attributeModifier(orbitMenuItem(this.store.palette, this.store.palette.statusDanger))
            .onClick(() => {
              if (this.store.currentAgent !== null) {
                this.store.archiveSession(this.store.currentAgent.agent_id);
              }
            })
        }
      }

      MenuItemGroup() {
        MenuItem({
          symbolStartIcon: orbitMenuSymbol($r('sys.symbol.archivebox'), this.store.palette.iconPrimary),
          content: $r('app.string.nav_archived_sessions')
        })
          .attributeModifier(orbitMenuItem(this.store.palette))
          .onClick(() => {
            this.store.openArchivedSessions();
          })
      }
    }
    .attributeModifier(orbitCompactMenu(this.store.palette, OrbitTokens.MENU_WIDTH_STANDARD))
  }

  @Builder
  private renderHdsTitleBarContent() {
    Row({ space: OrbitTokens.SPACE_SM }) {
      Badge({
        count: (this.isCompactLayout() || this.store.shellStore.isSidebarCollapsed)
          ? this.store.totalPendingApprovals
          : 0,
        style: {
          badgeColor: this.store.palette.statusWarning,
          badgeSize: 8
        },
        position: BadgePosition.RightTop
      }) {
        Button({ type: ButtonType.Circle, stateEffect: true }) {
          SymbolGlyph($r('sys.symbol.open_sidebar'))
            .fontSize(20)
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .fontColor([
              !this.isCompactLayout() && this.store.shellStore.isSidebarCollapsed
                ? this.store.palette.iconSecondary
                : this.store.palette.iconPrimary
            ])
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(this.store.palette.subtleSurface)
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
      }

      if (this.hasPairedHosts() && this.isShowingPaSetup()) {
        Column({ space: 2 }) {
          Text($r('app.string.sidebar_personalRouter'))
            .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Bold))
            .maxLines(1)
          Text($r('app.string.sidebar_hostsCount', this.store.hosts.length))
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            .maxLines(1)
        }
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Start)
      } else if (this.hasPairedHosts() && this.isDraftTitle()) {
        Column({ space: 2 }) {
          Text(this.topBarTitleResource())
            .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.topBarSubtitleResource())
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Start)
        .onClick(() => {
          this.openFolderFromHeader();
        })
      } else if (this.hasPairedHosts()) {
        Column({ space: 2 }) {
          Row({ space: 4 }) {
            Text(this.topBarTitleResource())
              .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .flexShrink(1)

            SymbolGlyph($r('sys.symbol.chevron_down'))
              .fontSize(12)
              .fontColor([this.store.palette.fgMuted])
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          Row({ space: OrbitTokens.SPACE_XS }) {
            Row()
              .width(OrbitTokens.DOT_SIZE)
              .height(OrbitTokens.DOT_SIZE)
              .borderRadius(3)
              .backgroundColor(this.topStatusDotColor())

            if (this.isTopBarConnTargetSubtitle()) {
              Text(this.topBarConnStateResource())
                .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Normal))
                .maxLines(1)
                .flexShrink(0)
              if (this.topBarConnTargetText().length > 0) {
                Text('·') // i18n-ignore
                  .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Normal))
                  .flexShrink(0)
                Text(this.topBarConnTargetText())
                  .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Normal))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .flexShrink(1)
              }
            } else {
              Text(this.topBarSubtitleResource())
                .attributeModifier(orbitTextMeta(this.store.palette.fgSecondary, FontWeight.Normal))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .flexShrink(1)
            }
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
        }
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Start)
        .bindMenu(this.renderTitleMenu())
      } else {
        Column({ space: 2 }) {
          Text('Orbit')
            .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')

          Text($r('app.string.sidebar_noHostsTitle'))
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Normal))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
        }
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Start)
        .accessibilityText($r('app.string.sidebar_pairHostAria'))
        .onClick(() => {
          this.store.scanQrAndPair(this.getUIContext().getHostContext());
        })
      }

      if (this.hasPairedHosts()) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          // Briefing toggle button (on compact opens Briefing via single modal router; on wide toggles 304vp rail)
          if (this.isInPersonalAgentSession()) {
            Badge({
              count: this.paNeedsYouCount(),
              style: {
                badgeColor: this.store.palette.statusWarning,
                badgeSize: 8
              },
              position: BadgePosition.RightTop
            }) {
              Button({ type: ButtonType.Circle, stateEffect: true }) {
                Image($r('app.media.orbit_agent_bot'))
                  .width(18)
                  .height(18)
                  .objectFit(ImageFit.Contain)
                  .fillColor($r('app.color.icon_primary'))
                  .draggable(false)
              }
              .width(OrbitTokens.HIT_COMPACT)
              .height(OrbitTokens.HIT_COMPACT)
              .padding(0)
              .backgroundColor(
                (this.isExpandedDesktopLayout() ? this.store.showBriefingPanel : this.store.showBriefingSheet)
                  ? this.store.palette.accentPrimarySoft
                  : this.store.palette.subtleSurface
              )
              .accessibilityText(
                (this.isExpandedDesktopLayout() ? this.store.showBriefingPanel : this.store.showBriefingSheet)
                  ? $r('app.string.briefing_hideBriefing')
                  : $r('app.string.briefing_showBriefing')
              )
              .onClick(() => {
                dismissHarmonyKeyboard(this.getUIContext());
                if (this.isExpandedDesktopLayout()) {
                  this.store.toggleBriefingPanel();
                } else {
                  this.store.openBriefingSheet();
                }
              })
            }
          }

          if (this.hasActiveConversation()) {
            if (this.activeWorktreeContext() !== null && this.activeWorktreeContext()!.isWorktree) {
              Button({ type: ButtonType.Capsule, stateEffect: true }) {
                Row({ space: 4 }) {
                  SymbolGlyph($r('sys.symbol.arrow_triangle_divide'))
                    .fontSize(13)
                    .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                    .fontColor([this.store.palette.accentPrimary])
                  Text($r('app.string.handoff_capsule'))
                    .attributeModifier(orbitTextMeta(this.store.palette.accentPrimary, FontWeight.Medium))
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                    .maxLines(1)
                }
                .alignItems(VerticalAlign.Center)
              }
              .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
              .padding({
                left: OrbitTokens.SPACE_MD,
                right: OrbitTokens.SPACE_MD,
                top: OrbitTokens.SPACE_XS,
                bottom: OrbitTokens.SPACE_XS
              })
              .backgroundColor(this.store.palette.accentPrimarySoft)
              .accessibilityText($r('app.string.handoff_title'))
              .onClick(() => {
                this.openActiveWorktreeHandoff();
              })
            }

            if (!this.isCompactLayout()) {
              SubagentCrewMiniDock({
                hostId: this.store.selectedHostId,
                rootAgentId: this.store.selectedAgentId
              })
            }
          }

          Button({ type: ButtonType.Circle, stateEffect: true }) {
            SymbolGlyph($r('sys.symbol.more'))
              .fontSize(20)
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .fontColor([this.store.palette.iconPrimary])
          }
          .width(OrbitTokens.HIT_COMPACT)
          .height(OrbitTokens.HIT_COMPACT)
          .padding(0)
          .backgroundColor(this.store.palette.subtleSurface)
          .accessibilityText($r('app.string.sidebar_moreActionsAria'))
          .bindMenu(this.renderMoreMenu())
        }
        .alignItems(VerticalAlign.Center)
      } else {
        Button({ type: ButtonType.Circle, stateEffect: true }) {
          SymbolGlyph($r('sys.symbol.gearshape'))
            .fontSize(20)
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .fontColor([this.store.palette.iconPrimary])
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(this.store.palette.subtleSurface)
        .accessibilityText($r('app.string.sidebar_settings'))
        .onClick(() => {
          this.store.openHostSettings();
        })
      }
    }
    .width('100%')
    .constraintSize({ minHeight: OrbitTokens.TOP_BAR_HEIGHT })
    .padding({
      left: OrbitTokens.SPACE_LG,
      right: this.store.shellStore.resolvedTopBarRightPaddingVp()
    })
    .alignItems(VerticalAlign.Center)
    .parallelGesture(
      TapGesture({ count: 1 }).onAction(() => {
        if (this.store.keyboardHeightVp > 0) {
          dismissHarmonyKeyboard(this.getUIContext());
        }
      })
    )
  }

  @Builder
  private renderMainContentHost() {
    Stack({ alignContent: Alignment.Top }) {
      HdsNavigation(this.mainNavStack) {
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
                StreamStage()
              }
              .id('orbit_stage_upper')
              .width('100%')
              .height('100%')
              .parallelGesture(
                TapGesture({ count: 1 }).onAction(() => {
                  if (this.store.keyboardHeightVp > 0) {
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
            }
            .enableAnimation(!this.store.shellStore.reducedMotion)
            .autoHalfFold(true)
            .alignContent(Alignment.Bottom)
            .layoutWeight(1)
            .constraintSize({ minWidth: this.isCompactLayout() ? 0 : 360 })
            .height('100%')
            .backgroundColor(this.store.palette.canvas)
          } else {
            Stack({ alignContent: Alignment.Bottom }) {
              Column() {
                StreamStage({
                  bottomDockInsetVp: this.hasPairedHosts() ? this.bottomDockHeightVp : 0
                })
              }
              .width('100%')
              .height('100%')
              .parallelGesture(
                TapGesture({ count: 1 }).onAction(() => {
                  if (this.store.keyboardHeightVp > 0) {
                    dismissHarmonyKeyboard(this.getUIContext());
                  }
                })
              )

              if (this.hasPairedHosts()) {
                Stack({ alignContent: Alignment.Bottom }) {
                  Column()
                    .width('100%')
                    .height(Math.max(40, Math.round(this.bottomDockHeightVp * 0.55)))
                    .linearGradient({
                      direction: GradientDirection.Bottom,
                      colors: [
                        [Color.Transparent, 0.0],
                        [this.store.palette.canvas, 1.0]
                      ]
                    })
                    .hitTestBehavior(HitTestMode.None)

                  Column() {
                    PlanReviewCard()
                    StickyDecisionDock()
                    OmniComposer()
                  }
                  .width('100%')
                  .alignItems(HorizontalAlign.Center)
                  .onAreaChange((_oldArea: Area, newArea: Area) => {
                    const h = Math.round(Number(newArea.height));
                    if (h > 0 && Math.abs(h - this.bottomDockHeightVp) >= 2) {
                      this.bottomDockHeightVp = h;
                    }
                  })
                }
                .width('100%')
                .hitTestBehavior(HitTestMode.Transparent)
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
        .height('100%')
        .padding({
          left: this.store.safeLeftVp,
          right: this.store.safeRightVp
        })
      }
      .titleMode(HdsNavigationTitleMode.MINI)
      .mode(NavigationMode.Stack)
      .hideBackButton(true)
      .titleBar({
        avoidLayoutSafeArea: true,
        enableComponentSafeArea: true,
        style: {
          scrollEffectOpts: {
            enableScrollEffect: true,
            scrollEffectType: ScrollEffectType.COMMON_BLUR
          },
          originalStyle: {
            backgroundStyle: {
              backgroundColor: this.store.palette.canvas
            }
          }
        },
        content: {
          stackBuilder: (): void => {
            this.renderHdsTitleBarContent();
          },
          divider: {
            showType: this.isDraftTitle() ? DividerShowType.OFF : DividerShowType.AUTO
          }
        }
      })
      .width('100%')
      .height('100%')
      .backgroundColor(this.store.palette.canvas)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.canvas)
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
          this.renderMainContentHost()

          // Edge-to-edge Scrim (GPU opacity synchronized 1:1 with drawer position)
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor(this.store.palette.scrim)
            .opacity(this.drawerScrimOpacity)
            .animation(this.compactDrawerAnimParam)
            .hitTestBehavior(this.renderedSidebarVisible ? HitTestMode.Block : HitTestMode.None)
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
        .bindSheet($$this.store.shellStore.isSheetModalPresented, this.buildSingleModalSheet(), {
          detents: this.modalSheetDetents(),
          preferType: this.modalSheetPreferType(),
          width: this.modalSheetWidth(),
          dragBar: true,
          showClose: false,
          backgroundColor: this.modalSheetBgColor()
        })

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
            ? this.store.palette.scrim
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
