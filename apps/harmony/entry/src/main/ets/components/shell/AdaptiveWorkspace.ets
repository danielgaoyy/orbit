import { OrbitGlyph } from '../../theme/OrbitSymbolFont';
import { common } from '@kit.AbilityKit';
import { LengthMetrics, UIUtils, curves, promptAction } from '@kit.ArkUI';
import {
  ContextOccupancyBreakdownDto,
  HostCardDto,
  isSubagentActiveStatus
} from '../../model/OrbitTypes';
import { isAgentSessionInFlight } from '../../model/OrbitAgentDisplayModel';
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
import { OrbitStageStore } from '../../model/stores/OrbitStageStore';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  ORBIT_COLOR,
  OrbitTextModifier,
  OrbitTokens,
  orbitNativeHeaderMenu,
  orbitNativeHeaderMenuItem,
  orbitNativeMenuOptions,
  orbitTextHeaderSubtitle,
  orbitTextHeaderTitle,
  orbitTextMeta,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import {
  OrbitHeaderIconButton,
  OrbitHostStatusDot,
  OrbitIcon,
  OrbitInsetScrollBar,
  OrbitMenuActionParams,
  OrbitMenuActionRow,
  OrbitSpinner,
  dismissHarmonyKeyboard,
  resolveSelectedHost
} from '../common/OrbitCommonControls';
import {
  TopBarDisplayModel,
  TopBarSubtitleParts,
  TopBarTitleAction,
  isWorkspaceCwdUnset,
  resolveConnectionStateResource,
  resolveTopBarDisplayModel,
  resolveTopBarSubtitleParts
} from './TopBarDisplayModel';
import {
  ORBIT_COMPACT_DRAWER_CLOSE_PAN_TAG,
  ORBIT_COMPACT_DRAWER_OPEN_PAN_TAG,
  handleOrbitCompactDrawerHostTouch,
  hasCompetingHorizontalRecognizer,
  isTaggedCustomPanRecognizer,
  notifyOrbitDrawerSheetDismissed,
  orbitDrawerHorizontalScrollArbiter
} from './DrawerGestureLogic';
import { FleetSidebar } from './FleetSidebar';
import { OrbitExternalBrowserOverlay } from './OrbitExternalBrowserOverlay';
import { OrbitModalContentRouter } from './OrbitModalContentRouter';
import { OrbitSidePanelContainer } from '../panel/OrbitSidePanelContainer';
import { PersonalAgentBriefingPanel } from '../personal-agent/PersonalAgentBriefingPanel';
import { PersonalAgentSetupCard } from '../personal-agent/PersonalAgentSetupCard';
import { StreamStage } from '../stage/StreamStage';
import { PlanReviewCard } from '../stage/PlanReviewCard';
import { StickyDecisionDock } from '../stage/StickyDecisionDock';
import {
  ContextOccupancyMenuSection,
  resolveActiveContextOccupancy,
  resolveCompactActionIconColor,
  resolveCompactActionLabel,
  resolveCompactActionLabelColor
} from '../composer/ContextOccupancyPill';
import {
  OmniComposer,
  resolveComposerOuterBottomPaddingVp
} from '../composer/OmniComposer';

const BRIEFING_RAIL_WIDTH_VP: number = 304;
const DRAWER_OFFSCREEN_SHADOW_MARGIN_VP: number = 24;

type WorkspaceSubagentTone = 'none' | 'active' | 'awaiting_permission';

interface WorkspaceSubagentSummary {
  readonly hasAny: boolean;
  readonly tone: WorkspaceSubagentTone;
}

const EMPTY_WORKSPACE_SUBAGENT_SUMMARY: WorkspaceSubagentSummary = {
  hasAny: false,
  tone: 'none'
};

const TELEMETRY_MONO_MUTED_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.fgMuted,
  FontWeight.Normal,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);

const TELEMETRY_MONO_FAINT_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.fgMuted,
  FontWeight.Normal,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);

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
  @Local private stageStore: OrbitStageStore = orbitRuntime().stageStore;
  @Local private isDraggingSidebarWidth: boolean = false;
  @Local private isInNativeHoverMode: boolean = false;
  @Local private bottomDockHeightVp: number = 116;
  @Local private composerCardHeightVp: number = 100;
  @Local private autocompletePopoverHeightVp: number = 0;
  @Local private topBarRowHeightVp: number = OrbitTokens.TOP_BAR_HEIGHT;
  @Local private isStageScrolledFromTop: boolean = false;
  @Local private headerVeilOpacity: number = 0;
  @Local private headerVeilAnimParam: AnimateParam = { duration: 0, curve: Curve.Linear };
  @Local private headerBackdropBlurMounted: boolean = false;
  @Local private isTitleMenuOpen: boolean = false;
  @Local private isMoreMenuOpen: boolean = false;
  @Local private isTitlePressed: boolean = false;
  @Local private leadingSymbolTrigger: number = 0;
  @Local private renderedSidebarVisible: boolean = false;
  @Local private compactDrawerScrimBlocking: boolean = false;
  @Local private compactDrawerTranslateX: number = -324;
  @Local private drawerScrimOpacity: number = 0;
  @Local private compactDrawerAnimParam: AnimateParam = { duration: 0, curve: Curve.Linear };
  private rawBottomDockHeightVp: number = 116;
  private headerBlurUnmountTimerId: number = -1;
  private wasCompactSidePanelOpen: boolean = false;
  private lastSidebarBreakpoint: string = '';
  private lastLeadingSymbolKey: string = '';
  private isSwipingCompactDrawer: boolean = false;
  private isEdgePullingOpenDrawer: boolean = false;
  private isCompactDrawerOpenBlocked: boolean = false;
  private compactDrawerPanAxisDecided: boolean = false;
  private readonly stageListScroller: Scroller = new Scroller();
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
    this.lastLeadingSymbolKey = this.resolveLeadingSymbolKey();
    this.wasCompactSidePanelOpen = !this.shellLayout.sidePanelInline && this.sidePanelStore.isOpen;
    this.compactDrawerAnimParam = { duration: 0, curve: Curve.Linear };
    this.renderedSidebarVisible = open;
    this.compactDrawerScrimBlocking = this.isCompactLayout() && open;
    this.compactDrawerTranslateX = open ? 0 : this.compactDrawerClosedX();
    this.drawerScrimOpacity = open ? 1 : 0;
  }

  aboutToDisappear(): void {
    this.clearHeaderBlurUnmountTimer();
    this.clearCompactDrawerScrimTimer();
    this.resetCompactDrawerSwipeState();
    this.resetPressedModifiers();
  }

  private setCompactDrawerSwipeActive(active: boolean): void {
    this.store.shellStore.setCompactDrawerSwipeActive(active);
    orbitDrawerHorizontalScrollArbiter.setDrawerSwipeActive(active);
  }

  private resetCompactDrawerSwipeState(): void {
    const hadActiveSwipe = this.isSwipingCompactDrawer || this.isEdgePullingOpenDrawer;
    this.isSwipingCompactDrawer = false;
    this.isEdgePullingOpenDrawer = false;
    this.isCompactDrawerOpenBlocked = false;
    this.compactDrawerPanAxisDecided = false;
    orbitDrawerHorizontalScrollArbiter.setDrawerSwipeActive(false);
    if (hadActiveSwipe) {
      this.store.shellStore.setCompactDrawerSwipeActive(false);
    }
  }

  private clearHeaderBlurUnmountTimer(): void {
    if (this.headerBlurUnmountTimerId !== -1) {
      clearTimeout(this.headerBlurUnmountTimerId);
      this.headerBlurUnmountTimerId = -1;
    }
  }

  private syncHeaderScrollEffect(active: boolean, immediate: boolean): void {
    this.clearHeaderBlurUnmountTimer();
    const shouldSnap = immediate || this.shellStore.reducedMotion;
    const nextAnim: AnimateParam = shouldSnap
      ? { duration: 0, curve: Curve.Linear }
      : { duration: OrbitTokens.DUR_DISCLOSURE, curve: Curve.FastOutSlowIn };
    if (active) {
      this.headerBackdropBlurMounted = true;
      this.headerVeilAnimParam = nextAnim;
      this.headerVeilOpacity = 1;
      return;
    }
    this.headerVeilAnimParam = nextAnim;
    this.headerVeilOpacity = 0;
    if (shouldSnap || !this.headerBackdropBlurMounted) {
      this.headerBackdropBlurMounted = false;
      return;
    }
    this.headerBlurUnmountTimerId = setTimeout((): void => {
      this.headerBlurUnmountTimerId = -1;
      if (!this.isHeaderScrollEffectActive()) {
        this.headerBackdropBlurMounted = false;
      }
    }, OrbitTokens.DUR_DISCLOSURE + 16);
  }

  private handleStageScrolledFromTopChange(scrolled: boolean, immediate: boolean = false): void {
    const prevActive = this.isHeaderScrollEffectActive();
    if (this.isStageScrolledFromTop !== scrolled) {
      this.isStageScrolledFromTop = scrolled;
    }
    const nextActive = this.isHeaderScrollEffectActive();
    const targetOpacity = nextActive ? 1 : 0;
    if (nextActive !== prevActive || (immediate && this.headerVeilOpacity !== targetOpacity)) {
      this.syncHeaderScrollEffect(nextActive, immediate);
    }
  }

  private resetPressedModifiers(): void {
    this.pressedCtrl = false;
    this.pressedMeta = false;
    this.pressedShift = false;
    this.pressedAlt = false;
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
    this.renderedSidebarVisible = targetOpen;
    if (targetOpen) {
      this.compactDrawerAnimParam = {
        curve: curves.interpolatingSpring(releaseVelocity, 1, 155, 25)
      };
      this.compactDrawerScrimBlocking = true;
    } else {
      // Keep scrim blocking hits briefly during the close glide so rapid taps do not
      // bleed through onto Stage controls underneath while the drawer is still sliding out.
      this.compactDrawerScrimBlocking = true;
      this.compactDrawerAnimParam = {
        curve: curves.interpolatingSpring(releaseVelocity, 1, 155, 25),
        onFinish: (): void => {
          this.clearCompactDrawerScrimTimer();
          if (!this.renderedSidebarVisible && !this.isSwipingCompactDrawer) {
            this.compactDrawerScrimBlocking = false;
          }
        }
      };
      this.compactDrawerScrimTimerId = setTimeout(() => {
        this.compactDrawerScrimTimerId = -1;
        if (!this.renderedSidebarVisible && !this.isSwipingCompactDrawer) {
          this.compactDrawerScrimBlocking = false;
        }
      }, 420);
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
    const compactSidePanelOpen = !this.shellLayout.sidePanelInline && this.sidePanelStore.isOpen;
    if (this.wasCompactSidePanelOpen && !compactSidePanelOpen) {
      notifyOrbitDrawerSheetDismissed();
    }
    this.wasCompactSidePanelOpen = compactSidePanelOpen;

    const target = this.shellLayout.sidebarVisible;
    const bpChanged = this.lastSidebarBreakpoint !== this.shellStore.breakpoint;
    this.lastSidebarBreakpoint = this.shellStore.breakpoint;

    if (bpChanged) {
      this.closeHeaderMenus();
      this.clearCompactDrawerScrimTimer();
      this.resetCompactDrawerSwipeState();
      this.compactDrawerAnimParam = { duration: 0, curve: Curve.Linear };
      this.renderedSidebarVisible = target;
      this.compactDrawerScrimBlocking = this.isCompactLayout() && target;
      this.compactDrawerTranslateX = target ? 0 : this.compactDrawerClosedX();
      this.drawerScrimOpacity = target ? 1 : 0;
      return;
    }

    if (this.isCompactLayout()) {
      if (this.store.shellStore.sidebarOpen) {
        this.store.scheduleSidebarSessionPrewarm();
      } else {
        this.store.cancelSidebarSessionPrewarm();
      }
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
    if (target) {
      this.store.scheduleSidebarSessionPrewarm();
    } else {
      this.store.cancelSidebarSessionPrewarm();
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
    this.syncHeaderScrollEffect(false, true);
    this.closeHeaderMenus();
    this.syncLeadingSymbolTrigger();
  }

  @Computed
  get headerTitleAction(): TopBarTitleAction {
    return this.headerModel.titleAction;
  }

  @Computed
  get pairedHostsCount(): number {
    return this.fleetStore.hosts.length;
  }

  @Monitor(
    'headerTitleAction',
    'shellStore.modalRoute',
    'pairedHostsCount',
    'store.appBackgroundSeq'
  )
  onHeaderMenuInvalidationChanged(_mon: IMonitor): void {
    this.closeHeaderMenus();
    if (
      !this.headerModel.allowsScrollDivider &&
      (this.headerVeilOpacity !== 0 || this.headerBackdropBlurMounted)
    ) {
      this.syncHeaderScrollEffect(false, true);
    }
  }

  @Monitor('shellStore.isSidebarCollapsed', 'shellStore.breakpoint')
  onLeadingSidebarSymbolChanged(_mon: IMonitor): void {
    this.syncLeadingSymbolTrigger();
  }

  private resolveLeadingSymbolKey(): string {
    if (this.headerModel.showsLeadingBack) {
      return 'back';
    }
    if (!this.isCompactLayout() && !this.store.shellStore.isSidebarCollapsed) {
      return 'close_sidebar';
    }
    return 'open_sidebar';
  }

  private syncLeadingSymbolTrigger(): void {
    const nextKey = this.resolveLeadingSymbolKey();
    if (this.lastLeadingSymbolKey.length > 0 && this.lastLeadingSymbolKey !== nextKey) {
      this.leadingSymbolTrigger += 1;
    }
    this.lastLeadingSymbolKey = nextKey;
  }

  @Computed
  get hasStageRows(): boolean {
    return this.store.stageRows.length > 0;
  }

  private effectiveTopHeaderHeightVp(): number {
    return this.store.safeTopVp + Math.max(OrbitTokens.TOP_BAR_HEIGHT, this.topBarRowHeightVp);
  }

  private effectiveComposerBottomInsetVp(): number {
    if (this.isInNativeHoverMode || !this.hasPairedHosts()) {
      return 0;
    }
    return Math.max(
      0,
      this.composerCardHeightVp + resolveComposerOuterBottomPaddingVp(
        this.stageKeyboardAvoidanceHeightVp(),
        this.store.safeBottomVp
      )
    );
  }

  private updateEffectiveBottomDockHeight(): void {
    const popoverExtraVp = this.autocompletePopoverHeightVp > 0
      ? this.autocompletePopoverHeightVp + OrbitTokens.SPACE_SM
      : 0;
    const adjusted = Math.max(
      this.effectiveComposerBottomInsetVp(),
      this.rawBottomDockHeightVp - popoverExtraVp
    );
    if (adjusted > 0 && Math.abs(adjusted - this.bottomDockHeightVp) >= 2) {
      this.bottomDockHeightVp = adjusted;
    }
  }

  private floatingDockMaxCardHeightVp(): number {
    const winH = this.store.windowHeightVp;
    if (!Number.isFinite(winH) || winH <= 0) {
      return 320;
    }
    const composerReserve = Math.max(
      this.composerCardHeightVp,
      this.effectiveComposerBottomInsetVp()
    );
    const available =
      winH -
      this.effectiveTopHeaderHeightVp() -
      this.stageKeyboardAvoidanceHeightVp() -
      composerReserve -
      120;
    return Math.max(120, Math.floor(available));
  }

  private floatingDockMaxHeightVp(): number {
    const winH = this.store.windowHeightVp;
    if (!Number.isFinite(winH) || winH <= 0) {
      return 640;
    }
    const visibleH = Math.max(
      0,
      winH - this.effectiveTopHeaderHeightVp() - this.stageKeyboardAvoidanceHeightVp()
    );
    const minStageReserve = this.autocompletePopoverHeightVp > 0
      ? 12
      : (visibleH >= 360 ? 120 : 64);
    const budget = Math.floor(visibleH - minStageReserve);
    return Math.max(this.effectiveComposerBottomInsetVp() + 24, budget);
  }

  @Computed
  get hasActiveStageApprovalGate(): boolean {
    if (this.stageStore.activePendingPlanApproval !== null) {
      return true;
    }
    const sess = this.stageStore.activeSession;
    return sess !== null && (sess.pendingPermissions.length > 0 || sess.pendingQuestions.length > 0);
  }

  private topHeaderVeilTotalHeightVp(): number {
    return this.effectiveTopHeaderHeightVp() + OrbitTokens.HEADER_FEATHER_TAIL_VP;
  }

  private mainPaneSafeLeftVp(): number {
    return !this.isCompactLayout() && this.renderedSidebarVisible ? 0 : this.store.safeLeftVp;
  }

  private isHeaderScrollEffectActive(): boolean {
    return this.headerModel.allowsScrollDivider && this.isStageScrolledFromTop;
  }

  @Computed
  get topHeaderVeilColors(): Array<[ResourceColor, number]> {
    const headerH = this.effectiveTopHeaderHeightVp();
    const totalH = Math.max(headerH + 1, this.topHeaderVeilTotalHeightVp());
    const solidEndStop = Math.max(0.25, Math.min(0.84, (headerH - 2) / totalH));
    const veil96Stop = Math.max(solidEndStop + 0.015, Math.min(0.87, (headerH + 1) / totalH));
    const headerEdgeStop = Math.max(veil96Stop + 0.02, Math.min(0.90, (headerH + 6) / totalH));
    const fadeMidStop = Math.max(headerEdgeStop + 0.03, Math.min(0.94, (headerH + 15) / totalH));
    const fadeTailStop = Math.max(fadeMidStop + 0.03, Math.min(0.98, (headerH + 24) / totalH));
    return [
      [ORBIT_COLOR.canvas, 0.0],
      [ORBIT_COLOR.canvas, solidEndStop],
      [ORBIT_COLOR.headerVeil96, veil96Stop],
      [ORBIT_COLOR.headerVeil84, headerEdgeStop],
      [ORBIT_COLOR.headerVeil56, fadeMidStop],
      [ORBIT_COLOR.headerVeil22, fadeTailStop],
      [ORBIT_COLOR.canvasTransparent, 1.0]
    ];
  }

  private closeHeaderMenus(): void {
    this.isTitleMenuOpen = false;
    this.isMoreMenuOpen = false;
    this.isTitlePressed = false;
  }

  @Computed
  get headerBranchLabel(): string {
    const _rev = this.fleetStore.hostDetailRevision + this.store.gitPanelRevision;
    if (_rev < 0) {
      return '';
    }
    return this.store.resolveWorkspaceBranch(this.store.activeCwd).trim();
  }

  @Computed
  get activeSelectedHostPingSuffix(): string {
    const host = this.activeSelectedHost;
    if (host === null) {
      return '';
    }
    if (this.isConnectionHealthy() && host.last_ping_ms !== null && host.last_ping_ms >= 0) {
      return ` · ${host.last_ping_ms}ms`;
    }
    return '';
  }

  private telemetryHostFirstLineHeightVp(): number {
    try {
      const rawCtx = this.getUIContext().getHostContext();
      if (rawCtx !== undefined) {
        const uiAbilityCtx = rawCtx as common.UIAbilityContext;
        const rawScale = uiAbilityCtx.config?.fontSizeScale;
        if (rawScale !== undefined && Number.isFinite(rawScale) && rawScale > 0) {
          const clamped = Math.max(0.85, Math.min(OrbitTokens.MAX_FONT_SCALE_CHROME, rawScale));
          return Math.round(20 * clamped);
        }
      }
    } catch (_err) {
      // Fall back to default unscaled line height when host context is unavailable.
    }
    return 20;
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
        duration: 2000,
        showMode: promptAction.ToastShowMode.TOP_MOST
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

  private isShowingPaSetup(): boolean {
    return this.hasPairedHosts() && this.store.showPersonalAgentSetup;
  }

  @Computed
  get isInPaSession(): boolean {
    return this.hasPairedHosts() &&
      !this.store.showPersonalAgentSetup &&
      this.store.isCurrentSessionPersonalAgent();
  }

  private canFitDockedBriefingRail(): boolean {
    const remainingVp = this.shellLayout.effectiveContentWidthVp -
      (this.renderedSidebarVisible ? this.shellLayout.sidebarWidthVp : 0);
    return remainingVp >= 360 + BRIEFING_RAIL_WIDTH_VP;
  }

  private usesDockedBriefingRail(): boolean {
    return this.isExpandedDesktopLayout() && this.canFitDockedBriefingRail();
  }

  private shouldDockBriefingRail(): boolean {
    return this.usesDockedBriefingRail() &&
      this.isInPaSession &&
      this.store.showBriefingPanel;
  }

  private hasPairedHosts(): boolean {
    return this.store.hosts.length > 0;
  }

  @Computed
  get activeSelectedHost(): HostCardDto | null {
    const resolved = resolveSelectedHost(this.store);
    if (resolved !== null) {
      return resolved;
    }
    return this.store.hosts.length > 0 ? this.store.hosts[0] : null;
  }

  private hostDisplayName(host: HostCardDto): string {
    const rawHost = host.display_name.trim();
    return rawHost.length > 0 ? rawHost : host.host_id;
  }

  @Computed
  get hostDisplayNames(): string[] {
    const hosts = this.fleetStore.hosts;
    const names: string[] = [];
    for (let i = 0; i < hosts.length; i += 1) {
      names.push(this.hostDisplayName(hosts[i]));
    }
    return names;
  }

  private selectedHostDisplayName(): string {
    const host = this.activeSelectedHost;
    if (host === null) {
      return '';
    }
    return this.hostDisplayName(host);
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
    const host = this.activeSelectedHost;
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
    const host = this.activeSelectedHost;
    const wt = this.activeWorktreeCtx;
    return resolveTopBarDisplayModel({
      hasPairedHosts: this.hasPairedHosts(),
      isShowingPaSetup: this.isShowingPaSetup(),
      isPersonalAgentSession: this.isInPaSession,
      isDraft: this.isDraftTitle(),
      currentAgentTitle: this.store.currentAgent?.title ?? '',
      activeCwd: this.store.activeCwd,
      hostName: this.selectedHostDisplayName(),
      hostCount: this.store.hosts.length,
      isConnectionHealthy: this.isConnectionHealthy(),
      isNetworkOffline: this.store.isNetworkOffline,
      connectionState: host?.connection_state ?? '',
      viaSshTunnel: host?.via_ssh_tunnel === true,
      gitBranch: this.headerBranchLabel,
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

  @Computed
  get scopedSubagentSummary(): WorkspaceSubagentSummary {
    if (!this.hasActiveConversation()) {
      return EMPTY_WORKSPACE_SUBAGENT_SUMMARY;
    }
    const _rev =
      this.stageStore.activeAuxRevision +
      this.store.panelDataRevision +
      this.fleetStore.hostDetailRevision +
      this.store.archivedSubagentKeys.length;
    const _turnKey = this.stageStore.activeTurnKey;
    const _insights = this.stageStore.activeSession?.insights ?? null;
    if (_rev < 0 && _turnKey.length < 0 && _insights === null) {
      return EMPTY_WORKSPACE_SUBAGENT_SUMMARY;
    }
    const subs = this.store.getScopedSubagentsForSession(
      this.store.selectedHostId,
      this.store.selectedAgentId
    );
    if (subs.length === 0) {
      return EMPTY_WORKSPACE_SUBAGENT_SUMMARY;
    }
    let hasActiveSub = false;
    for (let i = 0; i < subs.length; i++) {
      if (subs[i].status.toLowerCase() === 'awaiting_permission') {
        return { hasAny: true, tone: 'awaiting_permission' };
      }
      if (isSubagentActiveStatus(subs[i].status)) {
        hasActiveSub = true;
      }
    }
    return { hasAny: true, tone: hasActiveSub ? 'active' : 'none' };
  }

  @Computed
  get headerOverviewDotColor(): ResourceColor | null {
    if (this.headerModel.mode === 'personal_agent') {
      return this.paNeedsYouCount() > 0 ? ORBIT_COLOR.statusWarning : null;
    }
    if (this.headerModel.mode !== 'active_session') {
      return null;
    }
    const tone = this.scopedSubagentSummary.tone;
    if (tone === 'awaiting_permission') {
      return ORBIT_COLOR.statusWarning;
    }
    if (tone === 'active') {
      return ORBIT_COLOR.statusDirect;
    }
    return null;
  }

  @Computed
  get headerOverviewBadgeHint(): Resource | undefined {
    if (this.headerModel.mode === 'personal_agent') {
      return this.paNeedsYouCount() > 0
        ? $r('app.string.a11y_header_badge_attention')
        : undefined;
    }
    if (this.headerModel.mode !== 'active_session') {
      return undefined;
    }
    const tone = this.scopedSubagentSummary.tone;
    if (tone === 'awaiting_permission') {
      return $r('app.string.a11y_header_badge_attention');
    }
    if (tone === 'active') {
      return $r('app.string.a11y_header_badge_active');
    }
    return undefined;
  }

  @Computed
  get isHeaderOverviewActive(): boolean {
    if (this.headerModel.mode === 'personal_agent') {
      return this.usesDockedBriefingRail()
        ? this.store.showBriefingPanel
        : this.store.showBriefingSheet;
    }
    const _rev = this.sidePanelStore.stateRevision;
    if (_rev < 0 || !this.shellLayout.sidePanelInline || !this.sidePanelStore.isOpen) {
      return false;
    }
    const activeTab = this.sidePanelStore.activeTab;
    if (activeTab === null) {
      return false;
    }
    return activeTab.kind === 'review' || activeTab.kind === 'subagent';
  }

  private showsSidebarAttentionBadge(): boolean {
    return (
      (this.isCompactLayout() || this.store.shellStore.isSidebarCollapsed) &&
      this.store.totalPendingApprovals > 0
    );
  }

  private isCompactTelemetryMenu(): boolean {
    const winH = this.store.windowHeightVp;
    return Number.isFinite(winH) && winH > 0 && winH < 500;
  }

  private shouldConfirmArchiveCurrentSession(): boolean {
    const cur = this.store.currentAgent;
    if (cur === null) {
      return false;
    }
    if (
      isAgentSessionInFlight(cur) ||
      cur.is_awaiting_permission === true ||
      this.hasActiveStageApprovalGate ||
      this.scopedSubagentSummary.tone === 'awaiting_permission' ||
      this.store.isVoiceRecording
    ) {
      return true;
    }
    return (
      this.store.isStagingAttachment ||
      this.store.stagedAttachments.length > 0 ||
      this.store.composerText.trim().length > 0 ||
      this.store.composerBadges.length > 0 ||
      this.store.quotedSnippets.length > 0 ||
      this.store.activeSlashDirective.trim().length > 0 ||
      this.store.activeQueuedPrompts.length > 0
    );
  }

  private performArchiveSession(
    hostId: string,
    agentId: string,
    parentHost: string,
    parentAgent: string
  ): void {
    const wasViewingTarget =
      this.store.selectedHostId === hostId && this.store.selectedAgentId === agentId;
    const archived = this.store.archiveSession(agentId, hostId);
    if (archived && wasViewingTarget && parentHost.length > 0 && parentAgent.length > 0) {
      this.store.openSessionFromDeepLink(parentHost, parentAgent, '');
    }
  }

  private requestArchiveCurrentSession(): void {
    const cur = this.store.currentAgent;
    if (cur === null) {
      return;
    }
    const targetHostId = this.store.selectedHostId;
    const targetAgentId = cur.agent_id;
    const parentHost = this.focusedSubagentParentHostId();
    const parentAgent = this.focusedSubagentParentAgentId();
    if (!this.shouldConfirmArchiveCurrentSession()) {
      this.performArchiveSession(targetHostId, targetAgentId, parentHost, parentAgent);
      return;
    }
    const buttons: AlertDialogButtonOptions[] = [
      {
        value: $r('app.string.common_archive'),
        fontColor: ORBIT_COLOR.statusDanger,
        action: (): void => {
          this.performArchiveSession(targetHostId, targetAgentId, parentHost, parentAgent);
        }
      },
      {
        value: $r('app.string.common_cancel'),
        fontColor: ORBIT_COLOR.fgSecondary,
        action: (): void => {}
      }
    ];
    this.getUIContext().showAlertDialog({
      title: $r('app.string.archive_confirm_title'),
      message: $r('app.string.archive_confirm_message'),
      autoCancel: true,
      alignment: DialogAlignment.Center,
      buttonDirection: DialogButtonDirection.VERTICAL,
      buttons: buttons
    });
  }

  @Computed
  get activeContextOccupancy(): ContextOccupancyBreakdownDto | null {
    return resolveActiveContextOccupancy(this.store);
  }

  private triggerHeaderOverviewOrBriefing(model: TopBarDisplayModel): void {
    dismissHarmonyKeyboard(this.getUIContext());
    if (model.mode === 'personal_agent') {
      if (this.usesDockedBriefingRail()) {
        this.store.toggleBriefingPanel();
      } else {
        this.store.openBriefingSheet();
      }
      return;
    }
    if (this.scopedSubagentSummary.hasAny) {
      this.store.openSubagentCrewPanel(this.store.selectedHostId, this.store.selectedAgentId);
    } else {
      this.store.toggleTopBarGitDiff();
    }
  }

  @Computed
  get isConversationPinned(): boolean {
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
    const wt = this.activeWorktreeCtx;
    this.store.openWorkspaceScriptsSheet(
      this.store.selectedHostId,
      wsId,
      wt !== null ? wt.title : ''
    );
  }

  @Computed
  get activeDiffFileSubtitle(): ResourceStr | undefined {
    const _rev = this.store.gitPanelRevision;
    if (_rev < 0) {
      return undefined;
    }
    const count = this.store.totalDiffFileCount();
    if (count <= 0) {
      return undefined;
    }
    return count === 1
      ? $r('app.string.sidebar_filesCountOne')
      : $r('app.string.sidebar_filesCountMany', count);
  }

  @Computed
  get activeTerminalSubtitle(): ResourceStr | undefined {
    const _rev = this.fleetStore.hostDetailRevision + this.store.panelDataRevision;
    if (_rev < 0) {
      return undefined;
    }
    const count = this.store.activeTerminalCount();
    return count > 0 ? $r('app.string.sidebar_activeCount', count) : undefined;
  }

  private paNeedsYouCount(): number {
    return this.store.briefing !== null ? this.store.briefing.counts.needs_you : 0;
  }

  @Computed
  get activeWorktreeCtx(): OrbitWorktreeHandoffContext | null {
    const _rev = this.fleetStore.hostDetailRevision + this.store.panelDataRevision;
    if (_rev < 0) {
      return null;
    }
    return this.store.resolveActiveWorktreeWorkspace();
  }

  private openActiveWorktreeHandoff(): void {
    const ctx = this.activeWorktreeCtx;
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
      kind === 'media_viewer' ||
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
      kind === 'create_workspace_v2' ||
      kind === 'workspace_scripts' ||
      kind === 'worktree_handoff' ||
      kind === 'export_transcript' ||
      kind === 'context_occupancy'
    ) {
      return [SheetSize.MEDIUM, SheetSize.LARGE];
    }
    return [SheetSize.LARGE, SheetSize.MEDIUM];
  }

  private stageKeyboardAvoidanceHeightVp(): number {
    if (
      this.store.shellStore.isStandardSheetPresented ||
      this.store.shellStore.isFullScreenPagePresented ||
      this.store.shellStore.isExternalBrowserPresented ||
      this.store.shellStore.isLightboxPresented ||
      (this.isCompactLayout() && this.renderedSidebarVisible) ||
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
    if (
      kind === 'rename_workspace' ||
      kind === 'rename_project' ||
      kind === 'rename_session' ||
      kind === 'context_occupancy'
    ) {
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
    if (kind === 'image_viewer' || kind === 'media_viewer') {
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
      kind === 'export_transcript' ||
      kind === 'context_occupancy'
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

  private lightboxCoverTransition(): TransitionEffect {
    if (this.shellStore.reducedMotion) {
      return TransitionEffect.IDENTITY;
    }
    const springParam: AnimateParam = OrbitTheme.MOTION_OVERLAY;
    return TransitionEffect.OPACITY
      .combine(TransitionEffect.scale({ x: 0.96, y: 0.96 }))
      .animation(springParam);
  }

  private lightboxCoverBgColor(): ResourceColor {
    const kind = this.store.shellStore.modalRoute?.kind;
    if (kind === 'image_viewer' || kind === 'media_viewer') {
      return this.store.palette.terminalBg;
    }
    return this.store.palette.canvas;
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
      isModalOpen: this.store.shellStore.isModalSheetPresented ||
        this.store.shellStore.isExternalBrowserPresented,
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
    this.closeHeaderMenus();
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
    if (!hasCtrl) {
      this.pressedCtrl = false;
    }
    if (!hasShift) {
      this.pressedShift = false;
    }
    if (!hasAlt) {
      this.pressedAlt = false;
    }
    if (event.metaKey === 0) {
      this.pressedMeta = false;
    }
    const hasMeta = event.metaKey === 1 || (event.metaKey !== 0 && this.pressedMeta);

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
          onNativeDisappear: (id: number): void => {
            this.shellStore.onModalSheetDisappear(id);
            notifyOrbitDrawerSheetDismissed();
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
  private buildLightboxCover() {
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
    .backgroundColor(this.lightboxCoverBgColor())
    .expandSafeArea(
      [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
      [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END]
    )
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
    if (
      !this.isCompactLayout() &&
      !this.store.shellStore.isModalSheetPresented &&
      !this.store.shellStore.isExternalBrowserPresented &&
      !this.store.shellStore.isTerminalFocused
    ) {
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

        if (!this.store.shellStore.isTextInputFocused && this.store.isSidePanelActuallyVisible()) {
          Blank()
            .width(0)
            .height(0)
            .keyboardShortcut('w', [ModifierKey.CTRL], () => {
              this.dispatchAnchoredCtrlShortcut(ORBIT_KEYCODE_W, false);
            })
        }

        if (!this.store.shellStore.isTextInputFocused) {
          Blank()
            .width(0)
            .height(0)
            .keyboardShortcut('k', [ModifierKey.CTRL], () => {
              this.dispatchAnchoredCtrlShortcut(ORBIT_KEYCODE_K, false);
            })
        }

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
  private renderWorkspaceTelemetryBody(host: HostCardDto) {
    Column({ space: this.isCompactTelemetryMenu() ? 2 : 4 }) {
      Row({ space: 6 }) {
        Row() {
          OrbitHostStatusDot({
            host: host,
            dotSize: OrbitTokens.DOT_SIZE
          })
        }
        .height(this.telemetryHostFirstLineHeightVp())
        .alignItems(VerticalAlign.Center)
        .flexShrink(0)
        .accessibilityLevel('no')

        Text(this.hostDisplayName(host))
          .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary, FontWeight.Medium))
          .lineHeight(20)
          .maxLines(this.isCompactTelemetryMenu() ? 1 : 2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .wordBreak(WordBreak.BREAK_ALL)
          .layoutWeight(1)
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)

      Row({ space: 0 }) {
        Text(
          resolveConnectionStateResource(
            host.connection_state,
            host.via_ssh_tunnel === true
          )
        )
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .flexShrink(1)

        if (this.activeSelectedHostPingSuffix.length > 0) {
          Text(this.activeSelectedHostPingSuffix)
            .attributeModifier(TELEMETRY_MONO_MUTED_MOD)
            .fontFeature('"tnum" 1')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .flexShrink(0)
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (this.headerBranchLabel.length > 0) {
        Row({ space: 4 }) {
          OrbitIcon({
            icon: OrbitGlyph.GIT_BRANCH,
            iconSize: 11,
            iconColor: ORBIT_COLOR.fgMuted
          })
            .accessibilityLevel('no')
          Text(this.headerBranchLabel)
            .attributeModifier(TELEMETRY_MONO_MUTED_MOD)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .ellipsisMode(EllipsisMode.CENTER)
            .wordBreak(WordBreak.BREAK_ALL)
            .layoutWeight(1)
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }

      if (!this.isWorkspaceCwdUnset() && !this.isCompactTelemetryMenu()) {
        Text(this.store.activeCwd)
          .attributeModifier(TELEMETRY_MONO_FAINT_MOD)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .ellipsisMode(EllipsisMode.CENTER)
          .wordBreak(WordBreak.BREAK_ALL)
          .width('100%')
      }
    }
    .width('100%')
    .padding({
      left: 0,
      right: 0,
      top: this.isCompactTelemetryMenu() ? 6 : OrbitTokens.MENU_TELEMETRY_PAD_Y,
      bottom: this.isCompactTelemetryMenu() ? 6 : OrbitTokens.MENU_TELEMETRY_PAD_Y
    })
    .alignItems(HorizontalAlign.Start)
    .focusable(false)
    .hitTestBehavior(HitTestMode.None)
  }

  @Builder
  private renderWorkspaceTelemetryGroupHeader(host: HostCardDto | null) {
    // Rendered inside `MenuItemGroup({ header })`, which natively supplies `12vp` horizontal inset
    // matching `menuItemGroupDivider` start/end margins and `OrbitMenuActionRow` leading icons.
    if (host !== null) {
      Column({ space: 0 }) {
        this.renderWorkspaceTelemetryBody(host)
        Divider()
          .strokeWidth(OrbitTokens.HAIRLINE)
          .color(ORBIT_COLOR.hairline)
          .width('100%')
      }
      .width('100%')
      .focusable(false)
      .hitTestBehavior(HitTestMode.None)
    }
  }

  @Builder
  private renderWorkspacePrimaryFolderItems() {
    MenuItem(() => {
      this.renderMenuAction({
        symbol: $r('sys.symbol.folder'),
        iconColor: ORBIT_COLOR.iconPrimary,
        label: $r('app.string.sidebar_openFolder')
      });
    })
      .attributeModifier(orbitNativeHeaderMenuItem(false))
      .onClick(() => {
        this.closeHeaderMenus();
        this.store.triggerHapticPreset('selection');
        this.openFolderFromHeader();
      })

    if (!this.isWorkspaceCwdUnset()) {
      MenuItem(() => {
        this.renderMenuAction({
          symbol: $r('sys.symbol.doc_text_on_doc_text'),
          iconColor: ORBIT_COLOR.iconPrimary,
          label: $r('app.string.sidebar_copyPath')
        });
      })
        .attributeModifier(orbitNativeHeaderMenuItem(false))
        .onClick(() => {
          this.closeHeaderMenus();
          this.store.copyToClipboard(this.store.activeCwd, $r('app.string.sidebar_copiedPath'));
        })
    }
  }

  @Builder
  private renderWorkspaceEnvironmentMenuGroups() {
    if (this.activeSelectedHost !== null) {
      MenuItemGroup({
        header: () => {
          this.renderWorkspaceTelemetryGroupHeader(this.activeSelectedHost);
        }
      }) {
        this.renderWorkspacePrimaryFolderItems()
      }
    } else {
      MenuItemGroup() {
        this.renderWorkspacePrimaryFolderItems()
      }
    }

    MenuItemGroup() {
      MenuItem(() => {
        this.renderMenuAction({
          symbol: $r('sys.symbol.doc_text'),
          iconColor: ORBIT_COLOR.iconPrimary,
          label: $r('app.string.nav_file_explorer')
        });
      })
        .attributeModifier(orbitNativeHeaderMenuItem(false))
        .onClick(() => {
          this.closeHeaderMenus();
          this.store.openFileExplorer();
        })

      MenuItem(() => {
        this.renderMenuAction({
          icon: OrbitGlyph.FILE_DIFF,
          iconColor: ORBIT_COLOR.iconPrimary,
          label: $r('app.string.nav_git_review'),
          labelInfo: this.activeDiffFileSubtitle
        });
      })
        .attributeModifier(orbitNativeHeaderMenuItem(false))
        .onClick(() => {
          this.closeHeaderMenus();
          this.store.toggleTopBarGitDiff();
        })

      MenuItem(() => {
        this.renderMenuAction({
          icon: OrbitGlyph.TERMINAL_SQUARE,
          iconColor: ORBIT_COLOR.iconPrimary,
          label: $r('app.string.nav_terminal'),
          labelInfo: this.activeTerminalSubtitle
        });
      })
        .attributeModifier(orbitNativeHeaderMenuItem(false))
        .onClick(() => {
          this.closeHeaderMenus();
          this.store.openPtyTerminal();
        })

      if (this.store.activeWorkspaceId().length > 0) {
        MenuItem(() => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.square_stack_3d'),
            iconColor: ORBIT_COLOR.iconPrimary,
            label: $r('app.string.nav_workspace_board')
          });
        })
          .attributeModifier(orbitNativeHeaderMenuItem(false))
          .onClick(() => {
            this.closeHeaderMenus();
            this.store.openWorkspaceBoard();
          })

        MenuItem(() => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.play'),
            iconColor: ORBIT_COLOR.iconPrimary,
            label: $r('app.string.board_dev_scripts')
          });
        })
          .attributeModifier(orbitNativeHeaderMenuItem(false))
          .onClick(() => {
            this.closeHeaderMenus();
            this.store.triggerHapticPreset('selection');
            this.openActiveWorkspaceScripts();
          })
      }

      if (this.activeWorktreeCtx !== null) {
        MenuItem(() => {
          this.renderMenuAction({
            symbol: $r('sys.symbol.arrow_left_arrow_right'),
            iconColor: ORBIT_COLOR.iconPrimary,
            label: $r('app.string.handoff_title')
          });
        })
          .attributeModifier(orbitNativeHeaderMenuItem(false))
          .onClick(() => {
            this.closeHeaderMenus();
            this.store.triggerHapticPreset('selection');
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
    .attributeModifier(orbitNativeHeaderMenu(ORBIT_COLOR, OrbitTokens.MENU_WIDTH_STANDARD))
  }

  @Builder
  private renderContextOccupancyMenuItem(): void {
    Column() {
      ContextOccupancyMenuSection({ showChevron: true })
    }
    .width('100%')
    .constraintSize({ minHeight: 70 })
    .justifyContent(FlexAlign.Center)
  }

  @Builder
  private renderMoreMenu() {
    Menu() {
      if (this.hasActiveConversation()) {
        if (!this.isInPaSession) {
          MenuItemGroup() {
            MenuItem(() => {
              this.renderContextOccupancyMenuItem();
            })
              .attributeModifier(orbitNativeHeaderMenuItem(false))
              .onClick((): void => {
                this.closeHeaderMenus();
                this.store.openContextOccupancySheet();
              })
          }
        }

        // Pure Conversation Actions (1:1 aligned with Desktop TopBar `•••` menu)
        MenuItemGroup() {
          MenuItem(() => {
            this.renderMenuAction({
              symbol: $r('sys.symbol.magnifyingglass'),
              iconColor: ORBIT_COLOR.iconPrimary,
              label: $r('app.string.header_find_in_chat')
            });
          })
            .attributeModifier(orbitNativeHeaderMenuItem(false))
            .onClick((): void => {
              this.closeHeaderMenus();
              this.store.openGlobalSearch(this.store.selectedAgentId);
            })

          if (!this.isInPaSession) {
            if (this.scopedSubagentSummary.hasAny) {
              MenuItem(() => {
                this.renderMenuAction({
                  symbol: $r('sys.symbol.person_2'),
                  iconColor: ORBIT_COLOR.iconPrimary,
                  label: $r('app.string.nav_subagent_crew')
                });
              })
                .attributeModifier(orbitNativeHeaderMenuItem(false))
                .onClick(() => {
                  this.closeHeaderMenus();
                  this.store.openSubagentCrewPanel(this.store.selectedHostId, this.store.selectedAgentId);
                })
            }

            MenuItem(() => {
              this.renderMenuAction({
                symbol: $r('sys.symbol.questionmark_circle'),
                iconColor: ORBIT_COLOR.iconPrimary,
                label: $r('app.string.nav_side_question')
              });
            })
              .attributeModifier(orbitNativeHeaderMenuItem(false))
              .onClick(() => {
                this.closeHeaderMenus();
                this.store.openSideQuestionSheet();
              })

            MenuItem(() => {
              this.renderMenuAction({
                symbol: $r('sys.symbol.arrow_down_and_line_horizontal_and_arrow_up'),
                iconColor: resolveCompactActionIconColor(
                  this.activeContextOccupancy,
                  ORBIT_COLOR
                ),
                label: resolveCompactActionLabel(
                  this.activeContextOccupancy,
                  this.store.compactContextBusy
                ),
                labelColor: resolveCompactActionLabelColor(
                  this.activeContextOccupancy,
                  ORBIT_COLOR
                )
              });
            })
              .attributeModifier(orbitNativeHeaderMenuItem(false))
              .enabled(!this.store.compactContextBusy)
              .opacity(this.store.compactContextBusy ? 0.5 : 1)
              .onClick(() => {
                if (!this.store.compactContextBusy) {
                  this.closeHeaderMenus();
                  this.store.triggerHapticPreset('selection');
                  void this.store.compactActiveAgentContext(
                    this.store.selectedHostId,
                    this.store.selectedAgentId
                  );
                }
              })
          }
        }

        MenuItemGroup() {
          if (!this.isInPaSession) {
            MenuItem(() => {
              this.renderMenuAction({
                icon: OrbitGlyph.GIT_FORK,
                iconColor: ORBIT_COLOR.iconPrimary,
                label: $r('app.string.topbar_forkConversation')
              });
            })
              .attributeModifier(orbitNativeHeaderMenuItem(false))
              .onClick(() => {
                this.closeHeaderMenus();
                this.store.triggerHapticPreset('selection');
                void this.store.forkCurrentSession(false);
              })

            if (this.store.canForkCurrentSessionInWorktree()) {
              MenuItem(() => {
                this.renderMenuAction({
                  icon: OrbitGlyph.GIT_BRANCH,
                  iconColor: ORBIT_COLOR.iconPrimary,
                  label: $r('app.string.topbar_forkInWorktree')
                });
              })
                .attributeModifier(orbitNativeHeaderMenuItem(false))
                .onClick(() => {
                  this.closeHeaderMenus();
                  this.store.triggerHapticPreset('selection');
                  void this.store.forkCurrentSession(true);
                })
            }
          }

          MenuItem(() => {
            this.renderMenuAction({
              symbol: this.isConversationPinned
                ? $r('sys.symbol.pin_slash')
                : $r('sys.symbol.pin'),
              iconColor: ORBIT_COLOR.iconPrimary,
              label: this.isConversationPinned
                ? $r('app.string.sidebar_unpin')
                : $r('app.string.sidebar_pin')
            });
          })
            .attributeModifier(orbitNativeHeaderMenuItem(false))
            .onClick(() => {
              this.closeHeaderMenus();
              this.store.togglePinThread(this.store.selectedHostId, this.store.selectedAgentId);
            })

          if (!this.isInPaSession) {
            MenuItem(() => {
              this.renderMenuAction({
                symbol: $r('sys.symbol.pencil_line'),
                iconColor: ORBIT_COLOR.iconPrimary,
                label: $r('app.string.header_rename_session')
              });
            })
              .attributeModifier(orbitNativeHeaderMenuItem(false))
              .onClick(() => {
                this.closeHeaderMenus();
                if (this.store.currentAgent !== null) {
                  this.store.triggerHapticPreset('selection');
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
              symbol: $r('sys.symbol.doc_text_on_doc_text'),
              iconColor: ORBIT_COLOR.iconPrimary,
              label: $r('app.string.header_copy_transcript')
            });
          })
            .attributeModifier(orbitNativeHeaderMenuItem(false))
            .onClick(() => {
              this.closeHeaderMenus();
              this.store.exportCurrentSessionMarkdown();
            })

          MenuItem(() => {
            this.renderMenuAction({
              symbol: $r('sys.symbol.arrow_down_to_line'),
              iconColor: ORBIT_COLOR.iconPrimary,
              label: $r('app.string.nav_export_transcript')
            });
          })
            .attributeModifier(orbitNativeHeaderMenuItem(false))
            .onClick(() => {
              this.closeHeaderMenus();
              this.store.openExportTranscriptSheet();
            })
        }

        if (!this.isInPaSession && this.headerModel.titleAction !== 'workspace_menu') {
          // Offline / reconnecting / focused subagent modes lack the title workspace menu; keep
          // workspace environment tools directly reachable inside `•••`.
          this.renderWorkspaceEnvironmentMenuGroups()
        }

        if (this.focusedSubagentParentAgentId().length > 0) {
          MenuItemGroup() {
            MenuItem(() => {
              this.renderMenuAction({
                symbol: $r('sys.symbol.arrow_up_right'),
                iconColor: ORBIT_COLOR.iconPrimary,
                label: $r('app.string.header_detach_subagent')
              });
            })
              .attributeModifier(orbitNativeHeaderMenuItem(false))
              .onClick((): void => {
                this.closeHeaderMenus();
                if (this.store.currentAgent !== null) {
                  this.store.detachSession(this.store.currentAgent.agent_id, this.store.selectedHostId);
                }
              })
          }
        }

        MenuItemGroup() {
          MenuItem(() => {
            this.renderMenuAction({
              symbol: $r('sys.symbol.archivebox'),
              iconColor: ORBIT_COLOR.statusDanger,
              label: $r('app.string.common_archive'),
              labelColor: ORBIT_COLOR.statusDanger
            });
          })
            .attributeModifier(orbitNativeHeaderMenuItem(false))
            .onClick((): void => {
              this.closeHeaderMenus();
              this.requestArchiveCurrentSession();
            })
        }
      } else {
        // Draft / PA setup: keep workspace environment tools directly reachable via `•••`
        this.renderWorkspaceEnvironmentMenuGroups()
      }
    }
    .attributeModifier(orbitNativeHeaderMenu(ORBIT_COLOR, OrbitTokens.MENU_WIDTH_STANDARD))
  }

  @Computed
  get headerSubtitleParts(): TopBarSubtitleParts {
    return resolveTopBarSubtitleParts(this.headerModel, this.hostDisplayNames);
  }

  @Builder
  private renderTopBarSubtitleRow() {
    Row({ space: 3 }) {
      if (this.headerModel.degradedTone === 'connecting') {
        OrbitSpinner({
          spinnerSize: 10,
          tone: 'muted'
        })
          .flexShrink(0)
      } else if (this.headerModel.degradedTone === 'danger') {
        Row()
          .width(OrbitTokens.DOT_SIZE)
          .height(OrbitTokens.DOT_SIZE)
          .borderRadius(3)
          .backgroundColor(this.store.palette.statusDanger)
          .flexShrink(0)
          .accessibilityLevel('no')
      } else if (this.headerModel.degradedTone === 'warning') {
        Row()
          .width(OrbitTokens.DOT_SIZE)
          .height(OrbitTokens.DOT_SIZE)
          .borderRadius(3)
          .backgroundColor(this.store.palette.statusWarning)
          .flexShrink(0)
          .accessibilityLevel('no')
      } else if (
        this.headerModel.subtitleKind === 'worktree_branch' ||
        this.headerModel.subtitleKind === 'host_worktree'
      ) {
        OrbitIcon({
          icon: OrbitGlyph.GIT_BRANCH,
          iconSize: 11,
          iconColor: this.store.palette.fgMuted
        })
          .flexShrink(0)
          .accessibilityLevel('no')
      }

      if (this.headerSubtitleParts.isSplit) {
        Text(this.headerSubtitleParts.leadingText)
          .attributeModifier(
            orbitTextHeaderSubtitle(this.topBarSubtitleColor(this.headerModel), FontWeight.Normal)
          )
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .wordBreak(WordBreak.BREAK_ALL)
          .constraintSize({ minWidth: this.headerSubtitleParts.leadingMinWidthVp })
          .flexShrink(this.headerSubtitleParts.leadingFlexShrink)

        Text(this.headerSubtitleParts.separator)
          .attributeModifier(orbitTextHeaderSubtitle(this.store.palette.fgMuted, FontWeight.Normal))
          .maxLines(1)
          .flexShrink(0)
          .accessibilityLevel('no')

        Text(
          this.headerSubtitleParts.trailingIsSelectProject
            ? $r('app.string.sidebar_selectProject')
            : this.headerSubtitleParts.trailingText
        )
          .attributeModifier(
            orbitTextHeaderSubtitle(this.topBarSubtitleColor(this.headerModel), FontWeight.Normal)
          )
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .wordBreak(WordBreak.BREAK_ALL)
          .constraintSize({ minWidth: this.headerSubtitleParts.trailingMinWidthVp })
          .flexShrink(this.headerSubtitleParts.trailingFlexShrink)
      } else {
        Text(this.topBarSubtitleResource(this.headerModel))
          .attributeModifier(
            orbitTextHeaderSubtitle(this.topBarSubtitleColor(this.headerModel), FontWeight.Normal)
          )
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .wordBreak(WordBreak.BREAK_ALL)
          .constraintSize({ minWidth: 0 })
          .flexShrink(1)
      }

      if (this.headerModel.showsTitleChevron) {
        SymbolGlyph($r('sys.symbol.chevron_down'))
          .fontSize(11)
          .minFontScale(1)
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .fontWeight(FontWeight.Medium)
          .fontColor([this.store.palette.fgMuted])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .margin({ left: 1 })
          .rotate({ angle: this.isTitleMenuOpen ? 180 : 0 })
          .animation(
            OrbitTheme.resolveMotion(OrbitTheme.MOTION_DISCLOSURE, this.shellStore.reducedMotion)
          )
          .flexShrink(0)
          .accessibilityLevel('no')
      }
    }
    .width('100%')
    .constraintSize({ minWidth: 0, maxWidth: '100%' })
    .justifyContent(FlexAlign.Start)
    .alignItems(VerticalAlign.Center)
    .clip(true)
  }

  @Builder
  private renderTopBarTitleContent() {
    Column({ space: OrbitTokens.SPACE_MICRO }) {
      Text(this.topBarTitleResource())
        .attributeModifier(
          orbitTextHeaderTitle(
            this.store.palette.fgPrimary,
            this.headerModel.subtitleKind === 'none'
          )
        )
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .wordBreak(WordBreak.BREAK_ALL)
        .width('100%')
        .constraintSize({ minWidth: 0 })

      if (this.headerModel.subtitleKind !== 'none') {
        this.renderTopBarSubtitleRow()
      }
    }
    .width('100%')
    .constraintSize({ minWidth: 0, maxWidth: '100%' })
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Start)
    .clip(true)
  }

  private handleTitleTouch(ev: TouchEvent): void {
    if (ev.type === TouchType.Down) {
      this.isTitlePressed = true;
    } else if (ev.type === TouchType.Up || ev.type === TouchType.Cancel) {
      this.isTitlePressed = false;
    }
  }

  @Builder
  private renderTopBarContent() {
    Row({ space: 6 }) {
      // 1. Leading Slot: `<` Back to Parent (focused subagent) OR Sidebar toggle circle + ringed amber dot
      if (this.headerModel.showsLeadingBack) {
        OrbitHeaderIconButton({
          symbol: $r('sys.symbol.chevron_backward'),
          iconSize: OrbitTokens.HEADER_SYMBOL_SIZE,
          iconWeight: FontWeight.Normal,
          iconColor: this.store.palette.iconPrimary,
          accessibilityLabel: $r('app.string.header_back_to_parent'),
          symbolTrigger: this.leadingSymbolTrigger,
          triggerHaptic: false,
          onAction: () => {
            this.navigateBackToParentSubagent();
          }
        })
      } else {
        OrbitHeaderIconButton({
          symbol: !this.isCompactLayout() && !this.store.shellStore.isSidebarCollapsed
            ? $r('sys.symbol.close_sidebar')
            : $r('sys.symbol.open_sidebar'),
          iconSize: OrbitTokens.HEADER_SYMBOL_SIZE,
          iconWeight: FontWeight.Normal,
          iconColor: !this.isCompactLayout() && this.store.shellStore.isSidebarCollapsed
            ? this.store.palette.iconSecondary
            : this.store.palette.iconPrimary,
          accessibilityLabel: this.isCompactLayout()
            ? (this.store.shellStore.sidebarOpen
              ? $r('app.string.sidebar_closeDrawerAria')
              : $r('app.string.sidebar_openDrawerAria'))
            : (this.store.shellStore.isSidebarCollapsed
              ? $r('app.string.sidebar_expandSidebarAria')
              : $r('app.string.sidebar_collapseSidebarAria')),
          accessibilityHint: this.showsSidebarAttentionBadge()
            ? $r('app.string.a11y_header_badge_attention')
            : undefined,
          badgeColor: this.showsSidebarAttentionBadge()
            ? this.store.palette.statusWarning
            : null,
          symbolTrigger: this.leadingSymbolTrigger,
          triggerHaptic: false,
          onAction: () => {
            dismissHarmonyKeyboard(this.getUIContext());
            this.store.toggleSidebar();
          }
        })
      }

      // 2. Center Title Block (blank on Draft; native 16/20fp Bold + tight segmented subtitle otherwise)
      if (this.headerModel.mode === 'draft') {
        Blank()
          .layoutWeight(1)
          .hitTestBehavior(HitTestMode.Transparent)
      } else if (this.headerModel.titleAction === 'pair_host') {
        Row() {
          Column() {
            this.renderTopBarTitleContent()
          }
          .width('100%')
          .padding({ left: 6, right: 6, top: 4, bottom: 4 })
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Start)
          .borderRadius(OrbitTokens.RADIUS_MD)
          .backgroundColor(this.isTitlePressed ? this.store.palette.headerBtnPressed : Color.Transparent)
          .scale(
            !this.shellStore.reducedMotion && this.isTitlePressed
              ? { x: 0.98, y: 0.98 }
              : { x: 1, y: 1 }
          )
          .animation(OrbitTheme.resolveMotion(OrbitTheme.MOTION_FAST, this.shellStore.reducedMotion))
          .constraintSize({
            minWidth: 0,
            maxWidth: '100%',
            minHeight: OrbitTokens.HIT_COMPACT
          })
          .clip(true)
          .accessibilityGroup(true)
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .accessibilityText($r('app.string.sidebar_pairHostAria'))
          .accessibilityDescription($r('app.string.sidebar_tapToPairHost'))
          .onTouch((ev: TouchEvent): void => {
            this.handleTitleTouch(ev);
          })
          .onClick(() => {
            this.store.triggerHapticPreset('selection');
            this.store.scanQrAndPair(this.getUIContext().getHostContext());
          })
        }
        .layoutWeight(1)
        .constraintSize({ minWidth: 0 })
        .clip(true)
        .alignItems(VerticalAlign.Center)
        .justifyContent(FlexAlign.Start)
        .hitTestBehavior(HitTestMode.Transparent)
      } else if (this.headerModel.titleAction === 'reconnect') {
        Row() {
          Column() {
            this.renderTopBarTitleContent()
          }
          .width('100%')
          .padding({ left: 6, right: 6, top: 4, bottom: 4 })
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Start)
          .borderRadius(OrbitTokens.RADIUS_MD)
          .backgroundColor(this.isTitlePressed ? this.store.palette.headerBtnPressed : Color.Transparent)
          .scale(
            !this.shellStore.reducedMotion && this.isTitlePressed
              ? { x: 0.98, y: 0.98 }
              : { x: 1, y: 1 }
          )
          .animation(OrbitTheme.resolveMotion(OrbitTheme.MOTION_FAST, this.shellStore.reducedMotion))
          .constraintSize({
            minWidth: 0,
            maxWidth: '100%',
            minHeight: OrbitTokens.HIT_COMPACT
          })
          .clip(true)
          .accessibilityGroup(true)
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .accessibilityDescription($r('app.string.action_reconnect'))
          .onTouch((ev: TouchEvent): void => {
            this.handleTitleTouch(ev);
          })
          .onClick((): void => {
            if (this.store.isNetworkOffline) {
              this.store.showToastResource($r('app.string.header_no_internet'), false);
              return;
            }
            this.store.triggerHapticPreset('selection');
            const h = this.activeSelectedHost;
            if (h !== null) {
              this.store.reconnectHost(h.host_id);
            }
          })
        }
        .layoutWeight(1)
        .constraintSize({ minWidth: 0 })
        .clip(true)
        .alignItems(VerticalAlign.Center)
        .justifyContent(FlexAlign.Start)
        .hitTestBehavior(HitTestMode.Transparent)
      } else if (this.headerModel.titleAction === 'workspace_menu') {
        Row() {
          Column() {
            this.renderTopBarTitleContent()
          }
          .width('100%')
          .padding({ left: 6, right: 6, top: 4, bottom: 4 })
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Start)
          .borderRadius(OrbitTokens.RADIUS_MD)
          .backgroundColor(
            this.isTitlePressed || this.isTitleMenuOpen
              ? this.store.palette.headerBtnPressed
              : Color.Transparent
          )
          .scale(
            !this.shellStore.reducedMotion && this.isTitlePressed
              ? { x: 0.98, y: 0.98 }
              : { x: 1, y: 1 }
          )
          .animation(OrbitTheme.resolveMotion(OrbitTheme.MOTION_FAST, this.shellStore.reducedMotion))
          .constraintSize({
            minWidth: 0,
            maxWidth: '100%',
            minHeight: OrbitTokens.HIT_COMPACT
          })
          .clip(true)
          .accessibilityGroup(true)
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .accessibilitySelected(this.isTitleMenuOpen)
          .onTouch((ev: TouchEvent): void => {
            this.handleTitleTouch(ev);
          })
          .onClick(() => {
            dismissHarmonyKeyboard(this.getUIContext());
            this.store.triggerHapticPreset('selection');
            this.isTitleMenuOpen = !this.isTitleMenuOpen;
          })
          .bindMenu(
            this.isTitleMenuOpen,
            this.renderTitleMenu(),
            orbitNativeMenuOptions(Placement.BottomLeft, HapticFeedbackMode.DISABLED, () => {
              this.isTitleMenuOpen = false;
            })
          )
        }
        .layoutWeight(1)
        .constraintSize({ minWidth: 0 })
        .clip(true)
        .alignItems(VerticalAlign.Center)
        .justifyContent(FlexAlign.Start)
        .hitTestBehavior(HitTestMode.Transparent)
      } else {
        Row() {
          Column() {
            this.renderTopBarTitleContent()
          }
          .width('100%')
          .padding({ left: 6, right: 6, top: 4, bottom: 4 })
          .alignItems(HorizontalAlign.Start)
          .constraintSize({ minWidth: 0, maxWidth: '100%' })
          .clip(true)
          .accessibilityGroup(true)
          .accessibilityRole(AccessibilityRoleType.TITLE_BAR)
          .hitTestBehavior(HitTestMode.None)
        }
        .layoutWeight(1)
        .constraintSize({ minWidth: 0 })
        .clip(true)
        .alignItems(VerticalAlign.Center)
        .justifyContent(FlexAlign.Start)
        .hitTestBehavior(HitTestMode.Transparent)
      }

      // 3. Trailing Controls: strictly <= 2 independent 40×40vp HarmonyOS circular controls (8vp gap)
      if (this.hasPairedHosts()) {
        Row({ space: OrbitTokens.HEADER_BUTTON_GAP }) {
          if (this.headerModel.showsOverviewButton) {
            OrbitHeaderIconButton({
              symbol: $r('sys.symbol.list_bullet_square'),
              iconSize: OrbitTokens.HEADER_SYMBOL_SIZE,
              iconWeight: FontWeight.Normal,
              iconColor: this.store.palette.iconPrimary,
              isActive: this.isHeaderOverviewActive,
              accessibilityLabel: this.headerModel.mode === 'personal_agent'
                ? ((this.usesDockedBriefingRail()
                  ? this.store.showBriefingPanel
                  : this.store.showBriefingSheet)
                  ? $r('app.string.briefing_hideBriefing')
                  : $r('app.string.briefing_showBriefing'))
                : $r('app.string.topbar_showOverview'),
              accessibilityHint: this.headerOverviewBadgeHint,
              badgeColor: this.headerOverviewDotColor,
              triggerHaptic: false,
              onAction: () => {
                this.triggerHeaderOverviewOrBriefing(this.headerModel);
              }
            })
          }

          Column() {
            OrbitHeaderIconButton({
              symbol: $r('sys.symbol.dot_grid_2x2'),
              iconSize: OrbitTokens.HEADER_SYMBOL_SIZE,
              iconWeight: FontWeight.Normal,
              iconColor: this.store.palette.iconPrimary,
              isActive: this.isMoreMenuOpen,
              accessibilityLabel: $r('app.string.sidebar_moreActionsAria'),
              onAction: () => {
                dismissHarmonyKeyboard(this.getUIContext());
                this.isMoreMenuOpen = !this.isMoreMenuOpen;
                if (
                  this.isMoreMenuOpen &&
                  this.hasActiveConversation() &&
                  !this.isInPaSession
                ) {
                  void this.store.refreshContextOccupancy();
                }
              }
            })
          }
          .bindMenu(
            this.isMoreMenuOpen,
            this.renderMoreMenu(),
            orbitNativeMenuOptions(Placement.BottomRight, HapticFeedbackMode.DISABLED, () => {
              this.isMoreMenuOpen = false;
            })
          )
        }
        .alignItems(VerticalAlign.Center)
        .flexShrink(0)
        .hitTestBehavior(HitTestMode.Transparent)
      } else {
        OrbitHeaderIconButton({
          symbol: $r('sys.symbol.gearshape'),
          iconSize: OrbitTokens.HEADER_SYMBOL_SIZE,
          iconWeight: FontWeight.Normal,
          iconColor: this.store.palette.iconPrimary,
          accessibilityLabel: $r('app.string.sidebar_settings'),
          triggerHaptic: false,
          onAction: () => {
            dismissHarmonyKeyboard(this.getUIContext());
            this.store.openHostSettings();
          }
        })
      }
    }
    .width('100%')
    .constraintSize({ minHeight: OrbitTokens.TOP_BAR_HEIGHT })
    .padding({
      left: this.mainPaneSafeLeftVp() + OrbitTokens.SPACE_LG,
      right: Math.max(
        this.store.shellStore.resolvedTopBarRightPaddingVp(),
        this.store.safeRightVp + OrbitTokens.SPACE_LG
      )
    })
    .alignItems(VerticalAlign.Center)
    .hitTestBehavior(
      this.isHeaderScrollEffectActive() ? HitTestMode.Default : HitTestMode.Transparent
    )
    .onAreaChange((_oldArea: Area, newArea: Area) => {
      const h = Math.round(Number(newArea.height));
      if (h >= OrbitTokens.TOP_BAR_HEIGHT && Math.abs(h - this.topBarRowHeightVp) >= 1) {
        this.topBarRowHeightVp = h;
        this.store.shellStore.topBarRowHeightVp = h;
      }
    })
    .parallelGesture(
      TapGesture({ count: 1 }).onAction(() => {
        if (this.store.canDismissKeyboardOnTap()) {
          dismissHarmonyKeyboard(this.getUIContext());
        }
      })
    )
  }

  @Builder
  private renderFloatingHeaderBackdrop() {
    // Separate the non-animated sized wrapper from the opacity-animated inner layer so rotation
    // and font-scale width/height updates never lag behind the 180ms veil fade; keep
    // `backdropBlur(8)` mounted through fade-out and unmount only after the timer fires.
    Stack({ alignContent: Alignment.Top }) {
      Stack({ alignContent: Alignment.Top }) {
        if (this.headerBackdropBlurMounted) {
          Column()
            .width('100%')
            .height(this.effectiveTopHeaderHeightVp())
            .backdropBlur(8)
            .hitTestBehavior(HitTestMode.None)
        }

        Column()
          .width('100%')
          .height('100%')
          .linearGradient({
            direction: GradientDirection.Bottom,
            colors: this.topHeaderVeilColors
          })
          .hitTestBehavior(HitTestMode.None)
      }
      .opacity(this.headerVeilOpacity)
      .animation(this.headerVeilAnimParam)
      .width('100%')
      .height('100%')
      .hitTestBehavior(HitTestMode.None)
    }
    .width('100%')
    .height(this.topHeaderVeilTotalHeightVp())
    .hitTestBehavior(HitTestMode.None)
    .expandSafeArea([SafeAreaType.SYSTEM, SafeAreaType.CUTOUT], [SafeAreaEdge.TOP])
    .zIndex(1)
  }

  @Builder
  private renderMainContentHost() {
    Column({ space: 0 }) {
      Stack({ alignContent: Alignment.Top }) {
        Row({ space: 0 }) {
          if (this.isShowingPaSetup()) {
            Column() {
              PersonalAgentSetupCard()
            }
            .layoutWeight(1)
            .constraintSize({ minWidth: this.isCompactLayout() ? 0 : 360 })
            .height('100%')
            .padding({ top: this.effectiveTopHeaderHeightVp() })
            .backgroundColor(this.store.palette.canvas)
          } else {
            // Persistent concrete Column wrapping FolderStack so FolderStack's immediate parent is
            // never an if/else node (preserving foldable hover mode without remounting StreamStage).
            // Seamless unified canvas: full-height StreamStage scrolling behind both the column-scoped
            // top Header veil and the floating bottom Composer dock.
            Column() {
              FolderStack({ upperItems: ['orbit_stage_upper'] }) {
                Stack({ alignContent: Alignment.Top }) {
                  Column() {
                    StreamStage({
                      topHeaderInsetVp: this.effectiveTopHeaderHeightVp(),
                      bottomDockInsetVp: this.isInNativeHoverMode
                        ? 0
                        : (this.hasPairedHosts() ? this.bottomDockHeightVp : 0),
                      listScroller: this.stageListScroller,
                      onScrolledFromTopChange: (scrolled: boolean, immediate?: boolean): void => {
                        this.handleStageScrolledFromTopChange(scrolled, immediate === true);
                      }
                    })
                  }
                  .width('100%')
                  .height('100%')
                  .gesture(
                    TapGesture({ count: 1 }).onAction((): void => {
                      if (this.store.canDismissKeyboardOnTap()) {
                        dismissHarmonyKeyboard(this.getUIContext());
                      }
                    })
                  )
                  .zIndex(0)

                  this.renderFloatingHeaderBackdrop()

                  // Block ghost taps on messages scrolled underneath the solid header band
                  // (`0..effectiveTopHeaderHeightVp()`) while keeping the 32vp feather tail
                  // strictly `HitTestMode.None` and preserving ancestor drawer swipe gestures.
                  if (this.isHeaderScrollEffectActive()) {
                    Column()
                      .width('100%')
                      .height(this.effectiveTopHeaderHeightVp())
                      .hitTestBehavior(HitTestMode.Default)
                      .onTouch((_ev: TouchEvent): void => {})
                      .zIndex(1)
                  }

                  // Render native ScrollBar ABOVE both the top Header feather veil (zIndex 1) and
                  // StreamStage's bottom feather veil (zIndex 0) so neither gradient washes out the
                  // scrollbar thumb near either edge. Bottom bound stays aligned to the top edge of
                  // `OmniComposer`'s main input card (extending below `计划进度` in the right 16vp gutter).
                  if (this.hasPairedHosts() && this.hasStageRows) {
                    OrbitInsetScrollBar({
                      scroller: this.stageListScroller,
                      state: BarState.Auto,
                      topInsetVp: Math.max(0, this.effectiveTopHeaderHeightVp()) + OrbitTokens.SPACE_XS,
                      bottomInsetVp: Math.max(0, this.effectiveComposerBottomInsetVp()) + OrbitTokens.SPACE_XS
                    })
                      .position({
                        end: LengthMetrics.vp(this.shellLayout.sidePanelInline ? 4 : 0),
                        top: LengthMetrics.vp(0)
                      })
                      .zIndex(2)
                  }
                }
                .id('orbit_stage_upper')
                .width('100%')
                .height('100%')
                .zIndex(1)

                if (this.hasPairedHosts()) {
                  Column() {
                    if (this.hasActiveStageApprovalGate) {
                      Scroll() {
                        Column() {
                          if (this.stageStore.activePendingPlanApproval !== null) {
                            PlanReviewCard({
                              maxCardHeightVp: this.floatingDockMaxCardHeightVp()
                            })
                          } else {
                            StickyDecisionDock({
                              maxCardHeightVp: this.floatingDockMaxCardHeightVp()
                            })
                          }
                        }
                        .width('100%')
                        .alignItems(HorizontalAlign.Center)
                        .hitTestBehavior(HitTestMode.Transparent)
                      }
                      .width('100%')
                      .flexShrink(1)
                      .constraintSize({ maxHeight: this.floatingDockMaxCardHeightVp() })
                      .scrollable(
                        this.floatingDockMaxCardHeightVp() < 420
                          ? ScrollDirection.Vertical
                          : ScrollDirection.None
                      )
                      .scrollBar(BarState.Off)
                      .edgeEffect(EdgeEffect.None)
                      .hitTestBehavior(HitTestMode.Transparent)
                    }
                    OmniComposer({
                      effectiveKeyboardHeightVp: this.stageKeyboardAvoidanceHeightVp(),
                      onComposerCardHeightChange: (heightVp: number): void => {
                        const nextH = Math.ceil(heightVp);
                        if (nextH > 0 && Math.abs(nextH - this.composerCardHeightVp) >= 1) {
                          this.composerCardHeightVp = nextH;
                          this.updateEffectiveBottomDockHeight();
                        }
                      },
                      onAutocompleteHeightChange: (heightVp: number): void => {
                        const nextH = Math.max(0, Math.ceil(heightVp));
                        if (Math.abs(nextH - this.autocompletePopoverHeightVp) >= 1) {
                          this.autocompletePopoverHeightVp = nextH;
                          this.updateEffectiveBottomDockHeight();
                        }
                      }
                    })
                  }
                  .width('100%')
                  .constraintSize({
                    maxHeight: this.isInNativeHoverMode ? '100%' : this.floatingDockMaxHeightVp()
                  })
                  .justifyContent(FlexAlign.End)
                  .alignItems(HorizontalAlign.Center)
                  .backgroundColor(Color.Transparent)
                  .hitTestBehavior(HitTestMode.Transparent)
                  .zIndex(2)
                  .onAreaChange((_oldArea: Area, newArea: Area): void => {
                    const h = Math.ceil(Number(newArea.height));
                    if (Number.isFinite(h) && h > 0 && Math.abs(h - this.rawBottomDockHeightVp) >= 1) {
                      this.rawBottomDockHeightVp = h;
                      this.updateEffectiveBottomDockHeight();
                    }
                  })
                }
              }
              .enableAnimation(!this.store.shellStore.reducedMotion)
              .autoHalfFold(true)
              .alignContent(Alignment.Bottom)
              .onHoverStatusChange((param: HoverEventParam): void => {
                if (this.isInNativeHoverMode !== param.isHoverMode) {
                  this.isInNativeHoverMode = param.isHoverMode;
                }
              })
              .width('100%')
              .height('100%')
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
            .padding({ top: this.effectiveTopHeaderHeightVp() })
            .backgroundColor(this.store.palette.canvas)
            .border({
              width: { left: OrbitTokens.HAIRLINE },
              color: this.store.palette.hairline
            })
          }

          // Single unified Side Panel Container (sm or tight insets: bottom Sheet; md/lg: inline right pane)
          if (this.hasPairedHosts()) {
            Column() {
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
            .height(this.shellLayout.sidePanelInline ? '100%' : 0)
            .padding(this.shellLayout.sidePanelInline ? { top: this.effectiveTopHeaderHeightVp() } : 0)
            .backgroundColor(this.shellLayout.sidePanelInline ? this.store.palette.canvas : Color.Transparent)
          }
        }
        .width('100%')
        .height('100%')
        .padding({
          left: this.mainPaneSafeLeftVp(),
          right: this.store.safeRightVp
        })
        .zIndex(1)

        // Floating native HarmonyOS 7 Header foreground controls (feather backdrop scoped to Stage column above)
        Column({ space: 0 }) {
          this.renderTopBarContent()
        }
        .width('100%')
        .padding({ top: this.store.safeTopVp })
        .hitTestBehavior(
          this.isHeaderScrollEffectActive() ? HitTestMode.Default : HitTestMode.Transparent
        )
        .zIndex(3)
      }
      .width('100%')
      .layoutWeight(1)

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
      !this.store.shellStore.isExternalBrowserPresented &&
      !this.store.sidePanelStore.isOpen &&
      !this.store.showModelPickerSheet &&
      !this.store.composerOverlayVisible
    );
  }

  private judgeCompactDrawerOpenGesture(
    current: GestureRecognizer,
    recognizers: Array<GestureRecognizer>
  ): GestureJudgeResult {
    if (!isTaggedCustomPanRecognizer(current, ORBIT_COMPACT_DRAWER_OPEN_PAN_TAG)) {
      return GestureJudgeResult.CONTINUE;
    }
    if (
      !this.canSwipeOpenCompactDrawer() ||
      orbitDrawerHorizontalScrollArbiter.shouldBlockDrawerOpen() ||
      hasCompetingHorizontalRecognizer(
        current,
        recognizers,
        'open_right',
        ORBIT_COMPACT_DRAWER_OPEN_PAN_TAG
      )
    ) {
      this.isCompactDrawerOpenBlocked = true;
      return GestureJudgeResult.REJECT;
    }
    this.isCompactDrawerOpenBlocked = false;
    return GestureJudgeResult.CONTINUE;
  }

  private judgeCompactDrawerCloseGesture(
    current: GestureRecognizer,
    recognizers: Array<GestureRecognizer>
  ): GestureJudgeResult {
    if (!isTaggedCustomPanRecognizer(current, ORBIT_COMPACT_DRAWER_CLOSE_PAN_TAG)) {
      return GestureJudgeResult.CONTINUE;
    }
    if (
      !this.renderedSidebarVisible ||
      hasCompetingHorizontalRecognizer(
        current,
        recognizers,
        'close_left',
        ORBIT_COMPACT_DRAWER_CLOSE_PAN_TAG
      )
    ) {
      return GestureJudgeResult.REJECT;
    }
    return GestureJudgeResult.CONTINUE;
  }

  private handleStageSwipeOpenStart(): void {
    this.isEdgePullingOpenDrawer = false;
    this.isCompactDrawerOpenBlocked = orbitDrawerHorizontalScrollArbiter.shouldBlockDrawerOpen();
    this.compactDrawerPanAxisDecided = this.isCompactDrawerOpenBlocked;
    this.compactDrawerDragStartX = this.compactDrawerClosedX();
    this.compactDrawerDragOffsetVp = this.compactDrawerClosedX();
  }

  private handleStageSwipeOpenUpdate(offsetX: number, offsetY: number): void {
    if (!this.canSwipeOpenCompactDrawer()) {
      return;
    }
    if (
      !this.isEdgePullingOpenDrawer &&
      (this.isCompactDrawerOpenBlocked || orbitDrawerHorizontalScrollArbiter.shouldBlockDrawerOpen())
    ) {
      this.isCompactDrawerOpenBlocked = true;
      this.compactDrawerPanAxisDecided = true;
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
        this.setCompactDrawerSwipeActive(true);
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
    const rawX = closedX + offsetX;
    const damped = rawX > 0 ? Math.min(24, rawX * 0.16) : Math.max(closedX, rawX);
    this.compactDrawerDragOffsetVp = Math.min(0, damped);
    this.compactDrawerTranslateX = damped;
    this.drawerScrimOpacity = Math.max(0, Math.min(1, 1 + Math.min(0, damped) / width));
  }

  private handleStageSwipeOpenEnd(velocityX: number): void {
    const wasPulling = this.isEdgePullingOpenDrawer;
    this.isEdgePullingOpenDrawer = false;
    this.isCompactDrawerOpenBlocked = false;
    this.isSwipingCompactDrawer = false;
    this.compactDrawerPanAxisDecided = false;
    if (!wasPulling) {
      return;
    }
    this.setCompactDrawerSwipeActive(false);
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
    this.isCompactDrawerOpenBlocked = false;
    this.isSwipingCompactDrawer = false;
    this.compactDrawerPanAxisDecided = false;
    if (wasPulling) {
      this.setCompactDrawerSwipeActive(false);
      this.animateCompactDrawerTo(false, 0);
    }
  }

  private handleCompactDrawerPanStart(requireHorizontalDominance: boolean): void {
    if (!this.renderedSidebarVisible) {
      this.compactDrawerPanAxisDecided = true;
      this.isSwipingCompactDrawer = false;
      return;
    }
    this.compactDrawerPanAxisDecided = !requireHorizontalDominance;
    this.isSwipingCompactDrawer = !requireHorizontalDominance;
    this.compactDrawerDragStartX = this.compactDrawerTranslateX;
    this.compactDrawerDragOffsetVp = this.compactDrawerTranslateX;
    if (!requireHorizontalDominance) {
      this.setCompactDrawerSwipeActive(true);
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
        this.setCompactDrawerSwipeActive(true);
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
    const rawX = this.compactDrawerDragStartX + offsetX;
    const damped = rawX > 0 ? Math.min(24, rawX * 0.16) : Math.max(closedX, rawX);
    this.compactDrawerDragOffsetVp = Math.min(0, damped);
    this.compactDrawerTranslateX = damped;
    this.drawerScrimOpacity = Math.max(0, Math.min(1, 1 + Math.min(0, damped) / width));
  }

  private handleCompactDrawerPanEnd(velocityX: number): void {
    const wasSwiping = this.isSwipingCompactDrawer;
    this.isSwipingCompactDrawer = false;
    this.compactDrawerPanAxisDecided = false;
    if (!wasSwiping) {
      return;
    }
    this.setCompactDrawerSwipeActive(false);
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
      this.store.shellStore.sidebarOpen = true;
      this.animateCompactDrawerTo(true, normVel);
    }
  }

  private handleCompactDrawerPanCancel(): void {
    const wasSwiping = this.isSwipingCompactDrawer;
    this.isSwipingCompactDrawer = false;
    this.compactDrawerPanAxisDecided = false;
    if (wasSwiping) {
      this.setCompactDrawerSwipeActive(false);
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
          .accessibilityLevel(this.renderedSidebarVisible ? 'no-hide-descendants' : 'auto')
          .onTouch((event: TouchEvent): void => {
            handleOrbitCompactDrawerHostTouch(event);
          })
          .onGestureRecognizerJudgeBegin(
            (
              _event: BaseGestureEvent,
              current: GestureRecognizer,
              recognizers: Array<GestureRecognizer>
            ): GestureJudgeResult => {
              return this.judgeCompactDrawerOpenGesture(current, recognizers);
            }
          )
          .parallelGesture(
            PanGesture({ direction: PanDirection.Right, distance: 16 })
              .tag(ORBIT_COMPACT_DRAWER_OPEN_PAN_TAG)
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
            .accessibilityRole(AccessibilityRoleType.BUTTON)
            .accessibilityText($r('app.string.sidebar_closeDrawerAria'))
            .expandSafeArea(
              [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
              [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END]
            )
            .onClick(() => {
              dismissHarmonyKeyboard(this.getUIContext());
              if (this.renderedSidebarVisible && !this.store.shellStore.sidebarOpen) {
                this.animateCompactDrawerTo(false, 0);
                return;
              }
              if (
                !this.renderedSidebarVisible &&
                !this.store.shellStore.sidebarOpen &&
                this.compactDrawerScrimTimerId === -1
              ) {
                this.compactDrawerScrimBlocking = false;
                return;
              }
              this.store.shellStore.sidebarOpen = false;
            })
            .gesture(
              PanGesture({ direction: PanDirection.Left, distance: 8 })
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
          .border({ width: { right: OrbitTokens.HAIRLINE }, color: this.store.palette.hairline })
          .shadow(ShadowStyle.OUTER_DEFAULT_MD)
          .expandSafeArea(
            [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
            [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START]
          )
          .translate({ x: this.compactDrawerTranslateX })
          .animation(this.compactDrawerAnimParam)
          .visibility(
            this.renderedSidebarVisible || this.isSwipingCompactDrawer || this.compactDrawerScrimBlocking
              ? Visibility.Visible
              : Visibility.Hidden
          )
          .hitTestBehavior(this.renderedSidebarVisible ? HitTestMode.Default : HitTestMode.None)
          .accessibilityLevel(this.renderedSidebarVisible ? 'auto' : 'no-hide-descendants')
          .onGestureRecognizerJudgeBegin(
            (
              _event: BaseGestureEvent,
              current: GestureRecognizer,
              recognizers: Array<GestureRecognizer>
            ): GestureJudgeResult => {
              return this.judgeCompactDrawerCloseGesture(current, recognizers);
            }
          )
          .parallelGesture(
            PanGesture({ direction: PanDirection.Left, distance: 12 })
              .tag(ORBIT_COMPACT_DRAWER_CLOSE_PAN_TAG)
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
        .accessibilityLevel(this.store.shellStore.isLightboxPresented ? 'no-hide-descendants' : 'auto')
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
                      ? this.store.palette.accentPrimary
                      : this.store.palette.hairline
                  )

                Column()
                  .width(this.isDraggingSidebarWidth ? 4 : 3)
                  .height(32)
                  .borderRadius(2)
                  .backgroundColor(
                    this.isDraggingSidebarWidth
                      ? this.store.palette.accentPrimary
                      : this.store.palette.borderDefault
                  )
                  .animation(
                    OrbitTheme.resolveMotion(OrbitTheme.MOTION_FAST, this.shellStore.reducedMotion)
                  )
              }
              .width(OrbitTokens.SPACE_SM)
              .height('100%')
              .responseRegion({ x: -8, y: 0, width: 24, height: '100%' })
              .backgroundColor(Color.Transparent)
              .accessibilityText($r('app.string.sidebar_expandSidebarAria'))
              .gesture(
                PanGesture({ direction: PanDirection.Horizontal, distance: 2 })
                  .onActionStart(() => {
                    this.isDraggingSidebarWidth = true;
                    this.sidebarDragStartWidthVp = this.store.shellStore.sidebarWidthLgVp;
                    this.store.triggerHapticPreset('selection');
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
        .sideBarWidth(this.shellLayout.sidebarWidthVp + this.store.safeLeftVp)
        .minSideBarWidth(this.store.shellStore.resolvedMinSideBarWidth() + this.store.safeLeftVp)
        .maxSideBarWidth(this.store.shellStore.resolvedMaxSideBarWidth() + this.store.safeLeftVp)
        .divider({
          strokeWidth: this.store.shellStore.breakpoint === 'lg' ? 0 : OrbitTokens.HAIRLINE,
          color: this.store.palette.hairline
        })
        .onChange((isOpen: boolean) => {
          this.renderedSidebarVisible = isOpen;
          if (isOpen !== this.shellLayout.sidebarVisible) {
            this.store.shellStore.isSidebarCollapsed = !isOpen;
            this.store.shellStore.sidebarOpen = isOpen;
          }
        })
        .width('100%')
        .height('100%')
        .accessibilityLevel(this.store.shellStore.isLightboxPresented ? 'no-hide-descendants' : 'auto')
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
          radius: this.modalSheetPreferType() === SheetType.CENTER
            ? { topLeft: 20, topRight: 20, bottomLeft: 20, bottomRight: 20 }
            : { topLeft: 20, topRight: 20, bottomLeft: 0, bottomRight: 0 },
          keyboardAvoidMode: SheetKeyboardAvoidMode.NONE,
          backgroundColor: this.modalSheetBgColor(),
          onWillDismiss: (action: DismissSheetAction): void => {
            if (action.reason === DismissReason.PRESS_BACK && this.store.keyboardHeightVp > 0) {
              dismissHarmonyKeyboard(this.getUIContext());
              return;
            }
            dismissHarmonyKeyboard(this.getUIContext());
            notifyOrbitDrawerSheetDismissed();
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

      // True Full-Screen Edge-to-Edge Lightbox Cover Host for `image_viewer`, `media_viewer` &
      // `diagram_viewer` (diagrams + math) (P1-9 + R3-P1-8 + PM-01).
      // Mounted via native `bindContentCover` before `ExternalBrowserCover` so Lightbox gets
      // system modal window layering, native Back interception, and spring scale+fade transitions,
      // while external links opened from a Lightbox still stack cleanly above it.
      Column()
        .width(0)
        .height(0)
        .hitTestBehavior(HitTestMode.None)
        .bindContentCover(
          $$this.store.shellStore.isLightboxPresented,
          this.buildLightboxCover(),
          {
            backgroundColor: this.lightboxCoverBgColor(),
            enableSafeArea: false,
            transition: this.lightboxCoverTransition(),
            onWillDismiss: (action: DismissContentCoverAction): void => {
              dismissHarmonyKeyboard(this.getUIContext());
              const activeId = this.shellStore.activeLightboxPresentationId;
              if (activeId > 0) {
                this.shellStore.closeModalByPresentationId(activeId);
              }
              action.dismiss();
            }
          }
        )

      // Independent Non-Dismissing External Link In-App Browser Cover.
      // Stacks above any open sheet (`bindSheet`), full-screen page, or lightbox (`bindContentCover`)
      // without touching `shellStore.modalRoute` so Board / `/btw` / Files / Scripts stay intact underneath.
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
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.canvas)
    .onBlur(() => {
      this.resetPressedModifiers();
    })
    .onKeyEvent((event: KeyEvent) => {
      this.handleWorkspaceKeyEvent(event);
    })
    .onAreaChange((_oldArea: Area, newArea: Area) => {
      const w = Number(newArea.width);
      const h = Number(newArea.height);
      if (w > 0 || h > 0) {
        if (
          Math.abs(Math.round(w) - Math.round(this.store.windowWidthVp)) >= 1 ||
          Math.abs(Math.round(h) - Math.round(this.store.windowHeightVp)) >= 1
        ) {
          this.store.updateWindowSize(w, h);
        }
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
