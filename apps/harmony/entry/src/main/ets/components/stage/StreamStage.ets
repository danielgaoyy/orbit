import { FrameCallback } from '@kit.ArkUI';
import {
  HostCardDto,
  LaunchpadProjectDto,
  basenameOfPath,
  cwdPathsEquivalent,
  formatCompactTopBarConnectionLabel,
  isSubagentActiveStatus
} from '../../model/OrbitTypes';
import { OrbitStageTurnModel } from '../../model/viewmodels/OrbitStageModels';
import { OrbitFleetStore } from '../../model/stores/OrbitFleetStore';
import { OrbitShellStore } from '../../model/stores/OrbitShellStore';
import { OrbitStageStore } from '../../model/stores/OrbitStageStore';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  OrbitTokens,
  orbitButtonMeta,
  orbitButtonSubhead,
  orbitCompactMenu,
  orbitInputMono,
  orbitMenuHeaderItem,
  orbitMenuItem,
  orbitMenuSymbol,
  orbitSurface,
  orbitTextBody,
  orbitTextMeta,
  orbitTextSubhead,
  orbitTextTitle
} from '../../theme/OrbitTokens';
import {
  OrbitMenuSectionHeader,
  dismissHarmonyKeyboard,
  resolveHostStatusColor,
  resolveSelectedHost
} from '../common/OrbitCommonControls';
import { StageTurnView } from './StageTurnView';
import { OrbitPullRefreshController } from '../settings/OrbitSettingsNavModel';

class OlderAnchorFrameCallback extends FrameCallback {
  private readonly runner: () => void;

  constructor(runner: () => void) {
    super();
    this.runner = runner;
  }

  onFrame(_frameTimeInNano: number): void {
    this.runner();
  }
}

interface StageActivityWaveSummary {
  hasContent: boolean;
  isWarning: boolean;
  openSubagents: boolean;
  label: ResourceStr;
}

@ComponentV2
export struct StreamStage {
  /**
   * Measured height (vp) of the floating bottom Composer / Plan / Decision overlay
   * hosted by `AdaptiveWorkspace`. Applied as trailing scroll cushion so conversation
   * text glides smoothly behind the floating Composer (iOS parity) while the final turn
   * settles cleanly above it when scrolled to the bottom.
   */
  @Param bottomDockInsetVp: number = 0;

  @Local firstVisibleIndex: number = 0;
  @Local lastVisibleIndex: number = 0;
  @Local atBottomEdge: boolean = true;
  @Local manualPairUri: string = '';
  @Local isRefreshing: boolean = false;
  @Local private jumpRingAngle: number = 0;
  @Local private jumpSpinnerRunning: boolean = false;
  @Local private waveShimmerOpacity: number = 0.95;
  @Local private waveShimmerRunning: boolean = false;

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  @Local private fleetStore: OrbitFleetStore = OrbitHarmonyStore.getInstance().fleetStore;
  @Local private stageStore: OrbitStageStore = OrbitHarmonyStore.getInstance().stageStore;
  @Local private shellStore: OrbitShellStore = OrbitHarmonyStore.getInstance().shellStore;
  private listScroller: Scroller = new Scroller();
  private readonly pullRefreshCtrl: OrbitPullRefreshController = new OrbitPullRefreshController();
  private isAutoAnchoringResize: boolean = false;
  private pendingOlderHostId: string = '';
  private pendingOlderAgentId: string = '';
  private pendingOlderAnchorKey: string = '';
  private pendingOlderPrevFirstKey: string = '';
  private pendingOlderOffsetY: number = 0;
  private pendingOlderGen: number = 0;
  private refreshTimerId: number = -1;
  private resizeTimerId: number = -1;

  aboutToAppear(): void {
    this.syncJumpSpinnerAnimation();
    this.syncWaveShimmer();
  }

  aboutToDisappear(): void {
    this.jumpSpinnerRunning = false;
    this.waveShimmerRunning = false;
    this.pullRefreshCtrl.unmount();
    this.isRefreshing = false;
    if (this.refreshTimerId !== -1) {
      clearTimeout(this.refreshTimerId);
      this.refreshTimerId = -1;
    }
    if (this.resizeTimerId !== -1) {
      clearTimeout(this.resizeTimerId);
      this.resizeTimerId = -1;
    }
  }

  @Computed
  get isGeneratingActive(): boolean {
    const _rev = this.stageStore.activeRevision + this.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      return false;
    }
    return this.store.isActiveAgentForegroundRunning();
  }

  @Computed
  get showJumpToLatest(): boolean {
    const totalTurns = this.store.stageTurns.length;
    if (totalTurns === 0) {
      return false;
    }
    if (this.lastVisibleIndex < this.lastRealTurnListIndex()) {
      return true;
    }
    return !this.atBottomEdge;
  }

  @Computed
  get activityWaveSummary(): StageActivityWaveSummary {
    const _rev =
      this.stageStore.activeRevision +
      this.store.panelDataRevision +
      this.store.stageSubagents.length +
      this.store.conditionalTimers.length +
      this.store.goalRuns.length;
    if (_rev < 0 || this.store.isNewSessionDraft || this.store.selectedAgentId.length === 0) {
      return { hasContent: false, isWarning: false, openSubagents: false, label: '' };
    }
    let awaitingSubagents = 0;
    let runningSubagents = 0;
    const subs = this.store.stageSubagents;
    for (let i = 0; i < subs.length; i++) {
      const st = subs[i].status.toLowerCase();
      if (st === 'awaiting_permission') {
        awaitingSubagents += 1;
      } else if (isSubagentActiveStatus(st)) {
        runningSubagents += 1;
      }
    }
    // Desktop foreground suppression rule: awaiting-permission subagents ALWAYS surface immediately;
    // all other background activity suppresses while the foreground turn is actively running.
    if (awaitingSubagents > 0) {
      return {
        hasContent: true,
        isWarning: true,
        openSubagents: true,
        label: $r('app.string.stage_activity_awaiting_subagents', awaitingSubagents)
      };
    }
    if (this.isGeneratingActive) {
      return { hasContent: false, isWarning: false, openSubagents: false, label: '' };
    }
    if (runningSubagents > 0) {
      return {
        hasContent: true,
        isWarning: false,
        openSubagents: true,
        label: $r('app.string.stage_activity_running_subagents', runningSubagents)
      };
    }
    let armedTimers = 0;
    const timers = this.store.conditionalTimers;
    for (let i = 0; i < timers.length; i++) {
      if (
        timers[i].agent_id === this.store.selectedAgentId &&
        timers[i].state.toLowerCase() === 'armed'
      ) {
        armedTimers += 1;
      }
    }
    if (armedTimers > 0) {
      return {
        hasContent: true,
        isWarning: false,
        openSubagents: false,
        label: $r('app.string.stage_activity_timers', armedTimers)
      };
    }
    const goals = this.store.goalRuns;
    for (let i = 0; i < goals.length; i++) {
      const g = goals[i];
      if (
        g.agent_id === this.store.selectedAgentId &&
        (g.status === 'running' || g.status === 'active')
      ) {
        return {
          hasContent: true,
          isWarning: false,
          openSubagents: false,
          label: $r('app.string.stage_activity_goal')
        };
      }
    }
    return { hasContent: false, isWarning: false, openSubagents: false, label: '' };
  }

  @Monitor('showJumpToLatest', 'isGeneratingActive', 'shellStore.reducedMotion')
  onJumpSpinnerStateChanged(_mon: IMonitor): void {
    this.syncJumpSpinnerAnimation();
  }

  @Monitor('activityWaveSummary', 'shellStore.reducedMotion')
  onWaveShimmerChanged(_mon: IMonitor): void {
    this.syncWaveShimmer();
  }

  private syncJumpSpinnerAnimation(): void {
    const shouldSpin =
      this.showJumpToLatest && this.isGeneratingActive && !this.shellStore.reducedMotion;
    if (!shouldSpin) {
      this.jumpSpinnerRunning = false;
      this.jumpRingAngle = 0;
    } else if (!this.jumpSpinnerRunning && this.jumpRingAngle === 0) {
      // Only start when Progress is already mounted (e.g. reducedMotion toggled off while visible).
      // Freshly mounted Progress triggers its own 0 -> 360 animation in `onAppear`.
    }
  }

  private syncWaveShimmer(): void {
    const shouldShimmer =
      this.activityWaveSummary.hasContent &&
      !this.activityWaveSummary.isWarning &&
      !this.shellStore.reducedMotion;
    if (!shouldShimmer) {
      this.waveShimmerRunning = false;
      this.waveShimmerOpacity = 0.95;
    }
  }

  @Computed
  get activeHostCard(): HostCardDto | null {
    const resolved = resolveSelectedHost(this.store);
    if (resolved !== null) {
      return resolved;
    }
    return this.store.hosts.length > 0 ? this.store.hosts[0] : null;
  }

  @Computed
  get launchpadProjects(): LaunchpadProjectDto[] {
    return this.store.launchpadProjects();
  }

  @Computed
  get activeProjectLabel(): string {
    const projects = this.launchpadProjects;
    for (let i = 0; i < projects.length; i++) {
      if (cwdPathsEquivalent(projects[i].path, this.store.activeCwd)) {
        return projects[i].name;
      }
    }
    if (this.store.activeCwd.trim().length > 0 && this.store.activeCwd !== '~') {
      return basenameOfPath(this.store.activeCwd);
    }
    const host = this.activeHostCard;
    if (host !== null && host.display_name.trim().length > 0) {
      return host.display_name.trim();
    }
    return 'Orbit';
  }

  private lastRealTurnListIndex(): number {
    const headerOffset = this.store.stageHasOlderHistory ? 1 : 0;
    return Math.max(0, this.store.stageTurns.length + headerOffset - 1);
  }

  private lastListItemIndex(): number {
    // Trailing ActivityWave + floating-composer spacer ListItem sits directly after all turns.
    return this.lastRealTurnListIndex() + 1;
  }

  private effectiveFooterSpacerHeightVp(): number {
    return Math.max(OrbitTokens.SPACE_XL, this.bottomDockInsetVp + OrbitTokens.SPACE_MD);
  }

  private handlePullRefresh(): void {
    const scope = `${this.store.selectedHostId}::${this.store.selectedAgentId}`;
    void this.pullRefreshCtrl.run(
      scope,
      (): Promise<void> => this.store.pullRefreshStageAsync(),
      (refreshing: boolean): void => {
        this.isRefreshing = refreshing;
      }
    );
  }

  @Computed
  get resolvedActiveTurnKey(): string {
    return this.stageStore.activeTurnKey;
  }

  private isApplyingOlderAnchor: boolean = false;

  private clearPendingOlderAnchor(): void {
    this.pendingOlderGen += 1;
    this.pendingOlderHostId = '';
    this.pendingOlderAgentId = '';
    this.pendingOlderAnchorKey = '';
    this.pendingOlderPrevFirstKey = '';
    this.pendingOlderOffsetY = 0;
  }

  private captureFirstVisibleAnchor(): void {
    const turns = this.store.stageTurns;
    if (turns.length === 0) {
      this.clearPendingOlderAnchor();
      return;
    }
    const headerOffset = this.store.stageHasOlderHistory ? 1 : 0;
    // Measure the first REAL turn item, never the "Load older" header ListItem at index 0.
    const targetListIdx = Math.max(headerOffset, this.firstVisibleIndex);
    const safeTurnIdx = Math.max(0, Math.min(targetListIdx - headerOffset, turns.length - 1));
    const measuredListIdx = safeTurnIdx + headerOffset;
    this.pendingOlderGen += 1;
    this.pendingOlderHostId = this.store.selectedHostId;
    this.pendingOlderAgentId = this.store.selectedAgentId;
    this.pendingOlderAnchorKey = turns[safeTurnIdx].turnKey;
    this.pendingOlderPrevFirstKey = turns[0].turnKey;
    let offsetY = 0;
    try {
      const rect = this.listScroller.getItemRect(measuredListIdx);
      if (rect !== undefined && Number.isFinite(rect.y)) {
        offsetY = rect.y;
      }
    } catch (_err) {
      offsetY = 0;
    }
    this.pendingOlderOffsetY = offsetY;
  }

  private restoreCapturedOlderAnchor(forceApply: boolean): boolean {
    const anchorKey = this.pendingOlderAnchorKey;
    if (anchorKey.length === 0) {
      return false;
    }
    if (
      this.pendingOlderHostId !== this.store.selectedHostId ||
      this.pendingOlderAgentId !== this.store.selectedAgentId
    ) {
      this.clearPendingOlderAnchor();
      return false;
    }
    const turns = this.store.stageTurns;
    if (turns.length === 0) {
      this.clearPendingOlderAnchor();
      return false;
    }
    const headChanged = turns[0].turnKey !== this.pendingOlderPrevFirstKey;
    if (!forceApply && !headChanged) {
      // Unrelated bottom streaming delta while older page is still in flight — keep anchor pending.
      return false;
    }
    let hasAnchor = false;
    for (let i = 0; i < turns.length; i++) {
      if (turns[i].turnKey === anchorKey) {
        hasAnchor = true;
        break;
      }
    }
    const offsetY = this.pendingOlderOffsetY;
    const expectedHost = this.pendingOlderHostId;
    const expectedAgent = this.pendingOlderAgentId;
    const restoreGen = this.pendingOlderGen + 1;
    this.pendingOlderGen = restoreGen;
    this.pendingOlderHostId = '';
    this.pendingOlderAgentId = '';
    this.pendingOlderAnchorKey = '';
    this.pendingOlderPrevFirstKey = '';
    this.pendingOlderOffsetY = 0;
    if (!hasAnchor) {
      return false;
    }
    const applyScroll = (): void => {
      if (
        this.pendingOlderGen !== restoreGen ||
        this.store.selectedHostId !== expectedHost ||
        this.store.selectedAgentId !== expectedAgent
      ) {
        return;
      }
      const liveTurns = this.store.stageTurns;
      let freshTurnIdx = -1;
      for (let i = 0; i < liveTurns.length; i++) {
        if (liveTurns[i].turnKey === anchorKey) {
          freshTurnIdx = i;
          break;
        }
      }
      if (freshTurnIdx < 0) {
        return;
      }
      const freshHeaderOffset = this.store.stageHasOlderHistory ? 1 : 0;
      const freshListIdx = freshTurnIdx + freshHeaderOffset;
      this.isApplyingOlderAnchor = true;
      try {
        this.listScroller.scrollToIndex(freshListIdx, false, ScrollAlign.START);
        if (Math.abs(offsetY) > 0.5) {
          this.listScroller.scrollBy(0, -offsetY);
        }
      } finally {
        this.isApplyingOlderAnchor = false;
      }
    };
    try {
      this.getUIContext().postFrameCallback(new OlderAnchorFrameCallback(applyScroll));
    } catch (_err) {
      applyScroll();
    }
    return true;
  }

  private triggerLoadOlderPreservingAnchor(): void {
    if (
      !this.store.stageHasOlderHistory ||
      this.store.stageLoadingOlder ||
      this.store.stageTurns.length === 0
    ) {
      return;
    }
    this.captureFirstVisibleAnchor();
    const inserted = this.store.loadOlderHistory();
    if (inserted > 0) {
      this.restoreCapturedOlderAnchor(true);
    } else if (!this.store.stageLoadingOlder) {
      this.clearPendingOlderAnchor();
    }
  }

  @Monitor('stageStore.activeRevision')
  onStageUpdated(_mon: IMonitor): void {
    if (this.pendingOlderAnchorKey.length > 0 && !this.store.stageLoadingOlder) {
      if (this.restoreCapturedOlderAnchor(false)) {
        return;
      }
    }
    const totalItems = this.store.stageTurns.length;
    if (this.atBottomEdge && totalItems > 0) {
      this.lastVisibleIndex = this.lastListItemIndex();
      this.listScroller.scrollEdge(Edge.Bottom);
    }
  }

  @Monitor('bottomDockInsetVp')
  onBottomDockInsetChanged(_mon: IMonitor): void {
    if (this.atBottomEdge && this.store.stageTurns.length > 0) {
      this.lastVisibleIndex = this.lastListItemIndex();
      this.listScroller.scrollEdge(Edge.Bottom);
    }
  }

  @Monitor('store.selectedAgentId', 'fleetStore.selectedHostId')
  onSelectedAgentChanged(_mon: IMonitor): void {
    this.clearPendingOlderAnchor();
    const scope = `${this.fleetStore.selectedHostId}::${this.store.selectedAgentId}`;
    if (this.pullRefreshCtrl.onScopeChanged(scope)) {
      this.isRefreshing = false;
    }
    this.firstVisibleIndex = 0;
    this.lastVisibleIndex = this.lastListItemIndex();
    this.atBottomEdge = true;
  }

  @Monitor('store.decisionFocusRevision')
  onDecisionFocusRequested(_mon: IMonitor): void {
    this.atBottomEdge = true;
    const totalItems = this.store.stageTurns.length;
    if (totalItems > 0) {
      this.lastVisibleIndex = this.lastListItemIndex();
      this.listScroller.scrollEdge(Edge.Bottom);
    }
  }

  private isHostOnline(host: HostCardDto): boolean {
    return host.connection_state === 'online_direct' || host.connection_state === 'online_relay';
  }

  private hostSubtitle(host: HostCardDto): string {
    const route = formatCompactTopBarConnectionLabel(host.connection_state, host.via_ssh_tunnel);
    if (host.last_ping_ms !== null && host.last_ping_ms !== undefined) {
      return `${route} · ${host.last_ping_ms}ms`;
    }
    return route;
  }

  private isDraftSession(): boolean {
    return this.store.isNewSessionDraft || this.store.selectedAgentId.length === 0;
  }

  @Builder
  private renderOfflineBanner(host: HostCardDto) {
    Row({ space: OrbitTokens.SPACE_SM }) {
      Row()
        .width(OrbitTokens.DOT_SIZE_LG)
        .height(OrbitTokens.DOT_SIZE_LG)
        .borderRadius(4)
        .backgroundColor(resolveHostStatusColor(host, this.store))

      Column({ space: OrbitTokens.SPACE_MICRO }) {
        Text(
          host.connection_state === 'connecting'
            ? $r('app.string.stage_reconnecting_banner')
            : $r('app.string.stage_offline_banner')
        )
          .attributeModifier(orbitTextMeta(this.store.palette.fgPrimary, FontWeight.Medium))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

        if (host.last_error !== null && host.last_error.trim().length > 0) {
          Text(host.last_error.trim())
            .attributeModifier(orbitTextMeta(this.store.palette.statusDanger))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      Button($r('app.string.action_reconnect'), { type: ButtonType.Capsule, stateEffect: true })
        .attributeModifier(
          orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.listCard)
        )
        .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_MD })
        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.borderDefault })
        .onClick(() => {
          this.store.reconnectHost(host.host_id);
        })
    }
    .width('100%')
    .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
    .padding({
      left: OrbitTokens.SPACE_MD,
      right: OrbitTokens.SPACE_MD,
      top: OrbitTokens.SPACE_SM,
      bottom: OrbitTokens.SPACE_SM
    })
    .backgroundColor(
      host.connection_state === 'connecting'
        ? this.store.palette.statusWarningSoft
        : this.store.palette.statusDangerSoft
    )
    .borderRadius(OrbitTokens.RADIUS_MD)
    .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private renderPairHostWelcome() {
    Column({ space: OrbitTokens.SPACE_LG }) {
      Blank()

      Column({ space: OrbitTokens.SPACE_SM }) {
        Text($r('app.string.stage_pair_first_host_title'))
          .attributeModifier(orbitTextTitle(this.store.palette.fgPrimary, FontWeight.Bold))
        Text($r('app.string.stage_pair_first_host_body'))
          .attributeModifier(orbitTextBody(this.store.palette.fgSecondary))
          .textAlign(TextAlign.Center)
      }
      .alignItems(HorizontalAlign.Center)
      .width('100%')

      Column({ space: OrbitTokens.SPACE_MD }) {
        Button($r('app.string.settings_scan_qr_code'))
          .attributeModifier(
            orbitButtonSubhead(this.store.palette.onAccent, this.store.palette.accentPrimaryFill)
          )
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
          .borderRadius(OrbitTokens.RADIUS_MD)
          .accessibilityText($r('app.string.settings_scan_qr_code'))
          .onClick(() => {
            this.store.scanQrAndPair(this.getUIContext().getHostContext());
          })

        Row({ space: OrbitTokens.SPACE_SM }) {
          TextInput({ placeholder: $r('app.string.stage_pair_uri_placeholder'), text: this.manualPairUri })
            .attributeModifier(
              orbitInputMono(
                this.store.palette.fgPrimary,
                this.store.palette.fgMuted,
                this.store.palette.code
              )
            )
            .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
            .borderRadius(OrbitTokens.RADIUS_MD)
            .border({
              width: OrbitTokens.HAIRLINE,
              color: this.store.palette.hairline
            })
            .layoutWeight(1)
            .accessibilityText($r('app.string.settings_pairing_uri_input_a11y'))
            .onChange((val: string) => {
              this.manualPairUri = val;
            })

          Button($r('app.string.settings_pair_host_submit'))
            .attributeModifier(
              orbitButtonSubhead(this.store.palette.fgPrimary, this.store.palette.subtleSurface)
            )
            .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
            .accessibilityText($r('app.string.settings_pair_host_submit'))
            .borderRadius(OrbitTokens.RADIUS_MD)
            .onClick(() => {
              dismissHarmonyKeyboard(this.getUIContext());
              if (this.manualPairUri.trim().length > 0) {
                this.store.pairHost(this.manualPairUri.trim());
                this.manualPairUri = '';
              }
            })
        }
        .width('100%')

        Button('Discover Local Daemon')
          .attributeModifier(orbitButtonSubhead(this.store.palette.fgSecondary, Color.Transparent))
          .height(OrbitTokens.HIT_MIN)
          .onClick(() => {
            this.store.discoverAndPairLocalDaemon();
          })
      }
      .constraintSize({ maxWidth: 460 })
      .width('100%')

      if (this.store.lastError.length > 0) {
        Text(this.store.lastError)
          .attributeModifier(orbitTextMeta(this.store.palette.statusDanger))
          .textAlign(TextAlign.Center)
      } else if (this.store.statusNote.length > 0) {
        Text(this.store.statusNote)
          .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
          .textAlign(TextAlign.Center)
      }

      Blank()
    }
    .width('100%')
    .height('100%')
    .padding({
      left: OrbitTokens.SPACE_XL,
      right: OrbitTokens.SPACE_XL,
      bottom: this.bottomDockInsetVp
    })
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  private renderMenuHeader(title: ResourceStr, isFirst: boolean = true): void {
    OrbitMenuSectionHeader({ title, isFirst })
  }

  @Builder
  private renderProjectPickerMenu() {
    Menu() {
      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuHeader($r('app.string.sidebar_projects'), true);
        })
          .attributeModifier(orbitMenuHeaderItem(true))

        ForEach(
          this.launchpadProjects,
          (proj: LaunchpadProjectDto) => {
            MenuItem({
              symbolStartIcon: orbitMenuSymbol($r('sys.symbol.folder'), this.store.palette.iconPrimary),
              content: proj.name,
              labelInfo: (proj.branch ?? '').length > 0 ? (proj.branch ?? undefined) : undefined,
              symbolEndIcon: cwdPathsEquivalent(proj.path, this.store.activeCwd)
                ? orbitMenuSymbol(
                  $r('sys.symbol.checkmark'),
                  this.store.palette.accentPrimary,
                  OrbitTokens.MENU_END_ICON_SIZE
                )
                : undefined
            })
              .attributeModifier(orbitMenuItem(this.store.palette, undefined, false))
              .onClick(() => {
                this.store.setActiveCwd(proj.path);
              })
          },
          (proj: LaunchpadProjectDto) => proj.id
        )
      }

      MenuItemGroup() {
        MenuItem({
          symbolStartIcon: orbitMenuSymbol($r('sys.symbol.folder_badge_plus'), this.store.palette.accentPrimary),
          content: 'Browse Directories…'
        })
          .attributeModifier(orbitMenuItem(this.store.palette, this.store.palette.accentPrimary))
          .onClick(() => {
            this.store.browseDirectory(
              this.store.activeCwd === '~' ? null : this.store.activeCwd
            );
          })
      }
    }
    .attributeModifier(orbitCompactMenu(this.store.palette, OrbitTokens.MENU_WIDTH_STANDARD))
  }

  @Builder
  private renderHostPickerMenu() {
    Menu() {
      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuHeader($r('app.string.briefing_hostsTitle'), true);
        })
          .attributeModifier(orbitMenuHeaderItem(true))

        ForEach(
          this.store.hosts,
          (host: HostCardDto) => {
            MenuItem({
              symbolStartIcon: orbitMenuSymbol(
                $r('sys.symbol.dot_circle'),
                resolveHostStatusColor(host, this.store),
                OrbitTokens.MENU_END_ICON_SIZE
              ),
              content: host.display_name,
              labelInfo: this.hostSubtitle(host),
              symbolEndIcon: host.host_id === this.store.selectedHostId
                ? orbitMenuSymbol(
                  $r('sys.symbol.checkmark'),
                  this.store.palette.accentPrimary,
                  OrbitTokens.MENU_END_ICON_SIZE
                )
                : undefined
            })
              .attributeModifier(orbitMenuItem(this.store.palette, undefined, false))
              .onClick(() => {
                this.store.selectHost(host.host_id);
                this.store.triggerHapticPreset('selection');
              })
          },
          (host: HostCardDto) => `stage_host_${host.host_id}`
        )
      }
    }
    .attributeModifier(orbitCompactMenu(this.store.palette, OrbitTokens.MENU_WIDTH_STANDARD))
  }

  @Builder
  private renderExecutionModeMenu() {
    Menu() {
      MenuItemGroup() {
        MenuItem(() => {
          this.renderMenuHeader('Execution Environment', true);
        })
          .attributeModifier(orbitMenuHeaderItem(true))

        MenuItem({
          symbolStartIcon: orbitMenuSymbol($r('sys.symbol.pc'), this.store.palette.iconPrimary),
          content: 'Local',
          labelInfo: 'Current directory',
          symbolEndIcon: !this.store.draftUseWorktree
            ? orbitMenuSymbol(
              $r('sys.symbol.checkmark'),
              this.store.palette.accentPrimary,
              OrbitTokens.MENU_END_ICON_SIZE
            )
            : undefined
        })
          .attributeModifier(orbitMenuItem(this.store.palette, undefined, false))
          .onClick(() => {
            this.store.setDraftUseWorktree(false);
          })

        MenuItem({
          symbolStartIcon: orbitMenuSymbol($r('sys.symbol.arrow_triangle_divide'), this.store.palette.iconPrimary),
          content: 'Worktree',
          labelInfo: 'Isolated git worktree',
          symbolEndIcon: this.store.draftUseWorktree
            ? orbitMenuSymbol(
              $r('sys.symbol.checkmark'),
              this.store.palette.accentPrimary,
              OrbitTokens.MENU_END_ICON_SIZE
            )
            : undefined
        })
          .attributeModifier(orbitMenuItem(this.store.palette, undefined, false))
          .onClick(() => {
            this.store.setDraftUseWorktree(true);
          })
      }
    }
    .attributeModifier(orbitCompactMenu(this.store.palette, OrbitTokens.MENU_WIDTH_STANDARD))
  }

  @Builder
  private renderNewSessionWelcome() {
    Column({ space: 0 }) {
      Blank()

      Text($r('app.string.stage_welcome_prompt'))
        .attributeModifier(orbitTextTitle(this.store.palette.fgPrimary, FontWeight.Bold))
        .textAlign(TextAlign.Center)
        .maxLines(2)
        .width('100%')

      Flex({
        wrap: FlexWrap.Wrap,
        justifyContent: FlexAlign.Center,
        alignItems: ItemAlign.Center
      }) {
        Button({ type: ButtonType.Capsule, stateEffect: true }) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            SymbolGlyph($r('sys.symbol.folder'))
              .fontSize(14)
              .fontColor([this.store.palette.iconSecondary])
            Text(this.activeProjectLabel)
              .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .constraintSize({ maxWidth: 160 })
            SymbolGlyph($r('sys.symbol.chevron_down'))
              .fontSize(11)
              .fontColor([this.store.palette.fgMuted])
          }
          .alignItems(VerticalAlign.Center)
        }
        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
        .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
        .margin(OrbitTokens.SPACE_XS)
        .backgroundColor(this.store.palette.subtleSurface)
        .accessibilityText(`Project: ${this.activeProjectLabel}`)
        .bindMenu(this.renderProjectPickerMenu())

        if (this.store.hosts.length > 1 && this.activeHostCard !== null) {
          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Row({ space: OrbitTokens.SPACE_SM }) {
              Row()
                .width(OrbitTokens.DOT_SIZE_LG)
                .height(OrbitTokens.DOT_SIZE_LG)
                .borderRadius(4)
                .backgroundColor(resolveHostStatusColor(this.activeHostCard, this.store))
              Text(this.activeHostCard.display_name)
                .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .constraintSize({ maxWidth: 140 })
              SymbolGlyph($r('sys.symbol.chevron_down'))
                .fontSize(11)
                .fontColor([this.store.palette.fgMuted])
            }
            .alignItems(VerticalAlign.Center)
          }
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
          .margin(OrbitTokens.SPACE_XS)
          .backgroundColor(this.store.palette.subtleSurface)
          .accessibilityText(`Host: ${this.activeHostCard.display_name}`)
          .bindMenu(this.renderHostPickerMenu())
        }

        if (this.isDraftSession()) {
          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Row({ space: OrbitTokens.SPACE_SM }) {
              SymbolGlyph(
                this.store.draftUseWorktree
                  ? $r('sys.symbol.arrow_triangle_divide')
                  : $r('sys.symbol.pc')
              )
                .fontSize(14)
                .fontColor([this.store.palette.iconSecondary])
              Text(this.store.draftUseWorktree ? 'Worktree' : 'Local')
                .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Medium))
                .maxLines(1)
              SymbolGlyph($r('sys.symbol.chevron_down'))
                .fontSize(11)
                .fontColor([this.store.palette.fgMuted])
            }
            .alignItems(VerticalAlign.Center)
          }
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
          .margin(OrbitTokens.SPACE_XS)
          .backgroundColor(this.store.palette.subtleSurface)
          .accessibilityText(
            this.store.draftUseWorktree
              ? $r('app.string.a11y_exec_env_worktree')
              : $r('app.string.a11y_exec_env_local')
          )
          .bindMenu(this.renderExecutionModeMenu())
        }
      }
      .width('100%')
      .margin({ top: OrbitTokens.SPACE_MD })

      if (this.activeHostCard !== null && !this.isHostOnline(this.activeHostCard)) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          Row()
            .width(OrbitTokens.DOT_SIZE)
            .height(OrbitTokens.DOT_SIZE)
            .borderRadius(3)
            .backgroundColor(resolveHostStatusColor(this.activeHostCard, this.store))
          Text(
            `${formatCompactTopBarConnectionLabel(
              this.activeHostCard.connection_state,
              this.activeHostCard.via_ssh_tunnel
            )} · ${this.activeHostCard.display_name}`
          )
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .margin({ top: OrbitTokens.SPACE_SM })
        .alignItems(VerticalAlign.Center)
      } else if (this.store.activeGitBranch().length > 0) {
        Row({ space: 4 }) {
          SymbolGlyph($r('sys.symbol.arrow_triangle_divide'))
            .fontSize(12)
            .fontColor([this.store.palette.fgMuted])
          Text(
            this.store.draftUseWorktree
              ? `Worktree from ${this.store.activeGitBranch()}`
              : this.store.activeGitBranch()
          )
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .margin({ top: OrbitTokens.SPACE_SM })
        .alignItems(VerticalAlign.Center)
      }

      if (this.store.lastError.length > 0) {
        Text(this.store.lastError)
          .attributeModifier(orbitTextMeta(this.store.palette.statusDanger))
          .textAlign(TextAlign.Center)
          .margin({ top: OrbitTokens.SPACE_MD })
      }

      Blank()
    }
    .width('100%')
    .height('100%')
    .padding({
      left: OrbitTokens.SPACE_LG,
      right: OrbitTokens.SPACE_LG,
      bottom: OrbitTokens.SPACE_XL + this.bottomDockInsetVp
    })
    .alignItems(HorizontalAlign.Center)
  }

  /**
   * Desktop-parity scroll-to-latest floating button (`stage-viewport-chrome.tsx:109-194`):
   * - Zero badge dot.
   * - Exactly two visual states: normal arrow button, and actively streaming state with
   *   a smooth perimeter ring hugging the inside of the circle.
   */
  @Builder
  private renderJumpToLatestButton(): void {
    Button({ type: ButtonType.Circle, stateEffect: true }) {
      Stack({ alignContent: Alignment.Center }) {
        if (this.isGeneratingActive) {
          Progress({ value: 26, total: 100, type: ProgressType.Ring })
            .width(32)
            .height(32)
            .color(this.store.palette.fgMuted)
            .backgroundColor(this.store.palette.hairline)
            .style({ strokeWidth: 1.8, shadow: false })
            .rotate({ angle: this.jumpRingAngle })
            .animation(
              this.jumpSpinnerRunning && !this.shellStore.reducedMotion
                ? {
                    duration: 850,
                    curve: Curve.Linear,
                    iterations: -1,
                    playMode: PlayMode.Normal
                  }
                : { duration: 0, curve: Curve.Linear }
            )
            .onAppear(() => {
              if (!this.shellStore.reducedMotion) {
                this.jumpSpinnerRunning = true;
                this.jumpRingAngle = 360;
              }
            })
            .onDisAppear(() => {
              this.jumpSpinnerRunning = false;
              this.jumpRingAngle = 0;
            })
            .hitTestBehavior(HitTestMode.None)
        }

        SymbolGlyph($r('sys.symbol.arrow_down'))
          .fontSize(16)
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .fontColor([this.store.palette.iconPrimary])
      }
      .width('100%')
      .height('100%')
    }
    .width(OrbitTokens.CONTROL_SM)
    .height(OrbitTokens.CONTROL_SM)
    .padding(0)
    .attributeModifier(
      orbitSurface(
        this.store.palette.listCard,
        this.store.palette.borderDefault,
        OrbitTokens.HAIRLINE,
        ShadowStyle.OUTER_FLOATING_SM
      )
    )
    .accessibilityText(
      this.isGeneratingActive
        ? $r('app.string.a11y_scroll_latest_streaming')
        : $r('app.string.a11y_scroll_latest_message')
    )
    .onClick(() => {
      const lastIdx = this.lastListItemIndex();
      this.atBottomEdge = true;
      this.lastVisibleIndex = lastIdx;
      this.listScroller.scrollToIndex(lastIdx, true, ScrollAlign.END);
      this.listScroller.scrollEdge(Edge.Bottom);
      this.store.triggerHaptic('selection');
    })
  }

  private jumpToLatestTransition(): TransitionEffect {
    if (this.shellStore.reducedMotion) {
      return TransitionEffect.IDENTITY;
    }
    return TransitionEffect.asymmetric(
      TransitionEffect.OPACITY
        .combine(TransitionEffect.translate({ y: 24 }))
        .combine(TransitionEffect.scale({ x: 0.92, y: 0.92 }))
        .animation({ duration: 220, curve: Curve.FastOutSlowIn }),
      TransitionEffect.OPACITY
        .combine(TransitionEffect.translate({ y: 24 }))
        .combine(TransitionEffect.scale({ x: 0.92, y: 0.92 }))
        .animation({ duration: 160, curve: Curve.EaseIn })
    );
  }

  @Builder
  private renderActivityWaveRow() {
    if (this.activityWaveSummary.hasContent) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        if (this.activityWaveSummary.isWarning) {
          SymbolGlyph($r('sys.symbol.exclamationmark_triangle_fill'))
            .fontSize(13)
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .fontColor([this.store.palette.statusWarning])
        }
        Text(this.activityWaveSummary.label)
          .attributeModifier(
            orbitTextMeta(
              this.activityWaveSummary.isWarning
                ? this.store.palette.statusWarning
                : this.store.palette.fgMuted,
              FontWeight.Medium
            )
          )
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .opacity(
            !this.activityWaveSummary.isWarning && !this.shellStore.reducedMotion
              ? this.waveShimmerOpacity
              : 1.0
          )
          .animation(
            this.waveShimmerRunning && !this.shellStore.reducedMotion
              ? {
                  duration: 1800,
                  curve: Curve.EaseInOut,
                  iterations: -1,
                  playMode: PlayMode.Alternate
                }
              : { duration: 0, curve: Curve.Linear }
          )
          .onAppear(() => {
            if (!this.activityWaveSummary.isWarning && !this.shellStore.reducedMotion) {
              this.waveShimmerRunning = true;
              this.waveShimmerOpacity = 0.5;
            }
          })
          .onDisAppear(() => {
            this.waveShimmerRunning = false;
            this.waveShimmerOpacity = 0.95;
          })
      }
      .width('100%')
      .constraintSize({
        maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH,
        minHeight: OrbitTokens.CONTROL_PILL_SM
      })
      .padding({ top: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
      .alignItems(VerticalAlign.Center)
      .onClick(() => {
        if (this.activityWaveSummary.openSubagents) {
          this.store.openSubagentCrewPanel(this.store.selectedHostId, this.store.selectedAgentId);
        } else {
          this.store.openAutomationsSheet();
        }
        this.store.triggerHapticPreset('selection');
      })
    }
  }

  build() {
    if (this.store.hosts.length === 0) {
      this.renderPairHostWelcome()
    } else if (this.store.stageTurns.length === 0) {
      Refresh({ refreshing: $$this.isRefreshing }) {
        this.renderNewSessionWelcome()
      }
      .onRefreshing(() => {
        this.handlePullRefresh();
      })
      .width('100%')
      .height('100%')
    } else {
      Stack({ alignContent: Alignment.Bottom }) {
        Column({ space: 0 }) {
          if (this.activeHostCard !== null && !this.isHostOnline(this.activeHostCard)) {
            Column() {
              this.renderOfflineBanner(this.activeHostCard)
            }
            .width('100%')
            .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG, top: OrbitTokens.SPACE_SM })
            .alignItems(HorizontalAlign.Center)
          }

          Refresh({ refreshing: $$this.isRefreshing }) {
            List({
              space: OrbitTokens.SPACE_XL,
              initialIndex: Math.max(0, this.store.stageTurns.length - 1),
              scroller: this.listScroller
            }) {
              if (this.store.stageHasOlderHistory) {
                ListItem() {
                  Row() {
                    if (this.store.stageLoadingOlder) {
                      Row({ space: OrbitTokens.SPACE_SM }) {
                        LoadingProgress()
                          .width(14)
                          .height(14)
                          .color(this.store.palette.fgMuted)
                        Text($r('app.string.stage_loading_older'))
                          .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
                      }
                      .alignItems(VerticalAlign.Center)
                    } else {
                      Button($r('app.string.stage_load_older'), { type: ButtonType.Capsule, stateEffect: true })
                        .attributeModifier(
                          orbitButtonMeta(this.store.palette.fgSecondary, this.store.palette.subtleSurface)
                        )
                        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                        .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })
                        .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
                        .onClick(() => {
                          this.triggerLoadOlderPreservingAnchor();
                        })
                    }
                  }
                  .width('100%')
                  .justifyContent(FlexAlign.Center)
                  .padding({ bottom: OrbitTokens.SPACE_XS })
                }
              }

              Repeat<OrbitStageTurnModel>(this.store.stageTurns)
                .each((ri: RepeatItem<OrbitStageTurnModel>) => {
                  ListItem() {
                    Column() {
                      StageTurnView({
                        turn: ri.item,
                        isTurnActive:
                          this.resolvedActiveTurnKey.length > 0 &&
                          ri.item.turnKey === this.resolvedActiveTurnKey,
                        isLastTurn: ri.index === this.store.stageTurns.length - 1
                      })
                        .constraintSize({ maxWidth: OrbitTokens.STAGE_MAX_READING_WIDTH })
                    }
                    .width('100%')
                    .alignItems(HorizontalAlign.Center)
                  }
                })
                .key((t: OrbitStageTurnModel): string => t.turnKey)
                .virtualScroll()

              // Trailing ActivityWave + floating-composer scroll clearance spacer (iOS overlay parity)
              ListItem() {
                Column({ space: 0 }) {
                  this.renderActivityWaveRow()
                  Column()
                    .width('100%')
                    .height(this.effectiveFooterSpacerHeightVp())
                    .hitTestBehavior(HitTestMode.None)
                }
                .width('100%')
                .alignItems(HorizontalAlign.Center)
              }
            }
            .cachedCount(3)
            .width('100%')
            .height('100%')
            .padding({
              left: OrbitTokens.SPACE_LG,
              right: OrbitTokens.SPACE_LG,
              top: OrbitTokens.SPACE_MD,
              bottom: 0
            })
            .scrollBar(BarState.Auto)
            .edgeEffect(EdgeEffect.Spring)
            .onReachStart(() => {
              this.triggerLoadOlderPreservingAnchor();
            })
            .onScrollStart(() => {
              if (!this.isApplyingOlderAnchor) {
                this.clearPendingOlderAnchor();
              }
              if (this.store.keyboardHeightVp > 0) {
                dismissHarmonyKeyboard(this.getUIContext());
              }
            })
            .onScrollIndex((firstIndex: number, endIndex: number) => {
              const lastTurnIdx = this.lastRealTurnListIndex();
              this.firstVisibleIndex = firstIndex;
              this.lastVisibleIndex = endIndex;
              if (!this.isAutoAnchoringResize && this.store.stageTurns.length > 0) {
                if (endIndex < lastTurnIdx) {
                  this.atBottomEdge = false;
                } else if (this.listScroller.isAtEnd()) {
                  this.atBottomEdge = true;
                }
              }
            })
            .onReachEnd(() => {
              this.atBottomEdge = true;
              this.lastVisibleIndex = this.lastListItemIndex();
            })
            .onScrollFrameBegin((offset: number, state: ScrollState) => {
              if (!this.isApplyingOlderAnchor && state === ScrollState.Scroll && Math.abs(offset) > 0.5) {
                this.clearPendingOlderAnchor();
              }
              if (offset < -2 && this.store.stageTurns.length > 0 && !this.listScroller.isAtEnd()) {
                this.atBottomEdge = false;
              }
              return { offsetRemain: offset };
            })
          }
          .onRefreshing(() => {
            this.handlePullRefresh();
          })
          .width('100%')
          .layoutWeight(1)
        }
        .width('100%')
        .height('100%')

        if (this.showJumpToLatest) {
          Column() {
            this.renderJumpToLatestButton()
          }
          .margin({ bottom: this.bottomDockInsetVp + OrbitTokens.SPACE_MD })
          .transition(this.jumpToLatestTransition())
        }
      }
      .width('100%')
      .height('100%')
      .onAreaChange((oldArea: Area, newArea: Area) => {
        const prevH = Number(oldArea.height);
        const nextH = Number(newArea.height);
        if (
          prevH > 0 &&
          nextH > 0 &&
          nextH < prevH - 4 &&
          this.atBottomEdge &&
          this.store.stageTurns.length > 0
        ) {
          const lastIdx = this.lastListItemIndex();
          this.isAutoAnchoringResize = true;
          this.lastVisibleIndex = lastIdx;
          this.listScroller.scrollToIndex(lastIdx, true, ScrollAlign.END);
          this.listScroller.scrollEdge(Edge.Bottom);
          if (this.resizeTimerId !== -1) {
            clearTimeout(this.resizeTimerId);
          }
          this.resizeTimerId = setTimeout(() => {
            if (this.atBottomEdge && this.store.stageTurns.length > 0) {
              this.listScroller.scrollEdge(Edge.Bottom);
            }
            this.isAutoAnchoringResize = false;
            this.resizeTimerId = -1;
          }, 80);
        }
      })
    }
  }
}
