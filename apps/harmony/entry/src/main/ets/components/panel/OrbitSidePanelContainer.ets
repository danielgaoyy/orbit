import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import {
  OrbitSidePanelStore,
  OrbitSidePanelTab
} from '../../model/stores/OrbitSidePanelStore';
import {
  OrbitSerializedSheetHost,
  OrbitShellStore,
  clampSidePanelWidthForBreakpoint,
  syncCompactSidePanelSheetHost
} from '../../model/stores/OrbitShellStore';
import { OrbitTheme } from '../../theme/OrbitTheme';
import { ORBIT_COLOR, OrbitTokens } from '../../theme/OrbitTokens';
import {
  OrbitHeaderIconButton,
  OrbitSheetHeader,
  dismissHarmonyKeyboard
} from '../common/OrbitCommonControls';
import {
  OrbitSubagentTabAvatar,
  isIndividualSubagentTab
} from './OrbitScopedAgentTabs';
import { OrbitSidePanelLaunchpad } from './OrbitSidePanelLaunchpad';
import { OrbitSidePanelTabBar } from './OrbitSidePanelTabBar';
import { OrbitSidePanelTabContent } from './OrbitSidePanelTabContent';
import {
  OrbitCrewArchiveDoneButton,
  countSettledCrewSubagents,
  isCrewSubagentTab
} from './OrbitSubagentCrewPanel';

/**
 * Pure title resolver for compact mobile side-panel sheets (no Desktop tab bar).
 * Shows a single clear tool title matching the active panel kind.
 */
export function resolveCompactSidePanelTitle(
  tab: OrbitSidePanelTab | null,
  inPlaceFilePreview: boolean = false
): ResourceStr {
  if (tab === null) {
    return $r('app.string.side_panel_launchpad_title');
  }
  if (tab.kind === 'file' || (tab.kind === 'files' && inPlaceFilePreview)) {
    return $r('app.string.sidepanel_tile_file_preview');
  }
  if (tab.kind === 'files') {
    return $r('app.string.sidepanel_tile_files');
  }
  if (tab.kind === 'review') {
    return $r('app.string.sidepanel_tile_review');
  }
  if (tab.kind === 'terminal') {
    return $r('app.string.sidepanel_tile_terminal');
  }
  if (tab.kind === 'board') {
    return $r('app.string.sidepanel_tile_board');
  }
  if (tab.kind === 'side_question') {
    return $r('app.string.sidepanel_tile_side_question');
  }
  if (tab.kind === 'briefing') {
    return $r('app.string.sidepanel_tile_briefing');
  }
  if (tab.kind === 'subagent') {
    if (tab.tabId.startsWith('crew:')) {
      return $r('app.string.sidepanel_tile_subagent');
    }
    const clean = tab.title.trim();
    return clean.length > 0 ? clean : $r('app.string.sidepanel_tile_subagent');
  }
  if (tab.kind === 'peer') {
    const clean = tab.title.trim();
    return clean.length > 0 ? clean : $r('app.string.sidepanel_tile_peer');
  }
  return $r('app.string.sidepanel_tile_files');
}

/**
 * Captures the immutable `presentationId` for each compact sheet mount so native `aboutToAppear`
 * and `aboutToDisappear` callbacks are strictly bound to their originating sheet instance (R3-P1-8).
 */
@ComponentV2
struct OrbitCompactSheetPanelContent {
  @Param presentationId: number = 0;
  @Param launchpadHostId: string = '';
  @Param launchpadAgentId: string | null = null;
  @Param launchpadCwd: string | null = null;
  @Event onNativeAppear: (id: number) => void = (_id: number) => {};
  @Event onNativeDisappear: (id: number) => void = (_id: number) => {};
  @Event onRequestClose: () => void = () => {};

  @Local private filesInPlacePreviewing: boolean = false;
  @Local private sidePanelStore: OrbitSidePanelStore = orbitRuntime().sidePanelStore;
  private capturedPresentationId: number = 0;
  private readonly store: OrbitHarmonyStore = orbitRuntime();

  aboutToAppear(): void {
    this.capturedPresentationId = this.presentationId;
    if (this.capturedPresentationId > 0) {
      this.onNativeAppear(this.capturedPresentationId);
    }
  }

  aboutToDisappear(): void {
    const id = this.capturedPresentationId > 0 ? this.capturedPresentationId : this.presentationId;
    if (id > 0) {
      this.onNativeDisappear(id);
    }
  }

  @Computed
  get activeTab(): OrbitSidePanelTab | null {
    const _rev = this.sidePanelStore.stateRevision;
    if (_rev < 0) {
      return null;
    }
    return this.sidePanelStore.activeSnapshot.getActiveTab();
  }

  @Computed
  get hasCrewArchiveDoneAction(): boolean {
    const tab = this.activeTab;
    if (!isCrewSubagentTab(tab)) {
      return false;
    }
    return countSettledCrewSubagents(this.store, tab as OrbitSidePanelTab) > 0;
  }

  private navigateBackToSubagentCrew(): boolean {
    const tab = this.activeTab;
    if (!isIndividualSubagentTab(tab) || tab === null) {
      return false;
    }
    const parentHost =
      tab.parentHostId !== null && tab.parentHostId.trim().length > 0
        ? tab.parentHostId.trim()
        : tab.hostId.trim();
    const parentAgent =
      tab.parentAgentId !== undefined && tab.parentAgentId !== null && tab.parentAgentId.trim().length > 0
        ? tab.parentAgentId.trim()
        : this.store.selectedAgentId.trim();
    if (parentHost.length === 0 || parentAgent.length === 0) {
      return false;
    }
    dismissHarmonyKeyboard(this.getUIContext());
    this.store.openSubagentCrewPanel(parentHost, parentAgent);
    return true;
  }

  @Builder
  private renderLeadingHeaderAvatar() {
    if (isIndividualSubagentTab(this.activeTab)) {
      Row({ space: OrbitTokens.SPACE_XS }) {
        OrbitHeaderIconButton({
          symbol: $r('sys.symbol.chevron_backward'),
          iconSize: 16,
          iconWeight: FontWeight.Medium,
          iconColor: ORBIT_COLOR.iconPrimary,
          accessibilityLabel: $r('app.string.automations_detail_back'),
          buttonSize: 32,
          useImmersiveMaterial: false,
          showFallbackBorder: false,
          triggerHaptic: false,
          onAction: () => {
            this.navigateBackToSubagentCrew();
          }
        })
        OrbitSubagentTabAvatar({
          tab: this.activeTab as OrbitSidePanelTab,
          avatarSize: 28,
          showStatusBadge: true,
          cutoutColor: ORBIT_COLOR.canvas
        })
      }
      .alignItems(VerticalAlign.Center)
    }
  }

  @Builder
  private renderTrailingHeaderActions() {
    if (this.hasCrewArchiveDoneAction && this.activeTab !== null) {
      OrbitCrewArchiveDoneButton({
        tab: this.activeTab as OrbitSidePanelTab
      })
    }
  }

  build() {
    Column({ space: 0 }) {
      OrbitSheetHeader({
        title: resolveCompactSidePanelTitle(this.activeTab, this.filesInPlacePreviewing),
        showLeadingContent: isIndividualSubagentTab(this.activeTab),
        showTrailingActions: this.hasCrewArchiveDoneAction,
        leadingContent: (): void => {
          this.renderLeadingHeaderAvatar();
        },
        trailingActions: (): void => {
          this.renderTrailingHeaderActions();
        },
        onClose: () => {
          this.onRequestClose();
        }
      })

      Column() {
        if (this.activeTab !== null) {
          OrbitSidePanelTabContent({
            tab: this.activeTab,
            scopeKey: this.store.sidePanelStore.activeScopeKey,
            compactSheetMode: true,
            onFilesPreviewChange: (previewing: boolean) => {
              this.filesInPlacePreviewing = previewing;
            }
          })
        } else {
          OrbitSidePanelLaunchpad({
            boundHostId: this.launchpadHostId,
            boundAgentId: this.launchpadAgentId,
            boundCwd: this.launchpadCwd,
            compactSheetMode: true
          })
        }
      }
      .width('100%')
      .layoutWeight(1)

      if (
        this.store.keyboardHeightVp > 0 &&
        this.store.windowWidthVp < OrbitTokens.BP_FOLDABLE_MIN
      ) {
        Column()
          .width('100%')
          .height(this.store.keyboardHeightVp)
          .backgroundColor(this.store.palette.canvas)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.canvas)
  }
}

/**
 * Unified Right Side Panel Container:
 * - On compact sheet mode (`sm` or when safe insets force `sidePanelInline === false`):
 *   hosts the bottom Sheet with horizontal tab capsules + `+` Launchpad.
 *   Yields while a single-route modal is presented and gates `onDisappear` by immutable instance ID
 *   so stale or duplicate disappear callbacks from a yielded sheet never dismiss a newly opened panel.
 * - On `md` / `lg` inline mode: renders inline right pane with left hairline border and drag resize sash.
 */
@ComponentV2
export struct OrbitSidePanelContainer {
  @Param inlineWidthVp: number = 360;
  @Param sidePanelInline: boolean = false;
  @Param launchpadHostId: string = '';
  @Param launchpadAgentId: string | null = null;
  @Param launchpadCwd: string | null = null;

  @Local private smSheetOpen: boolean = false;
  @Local private smSheetPresentationId: number = 0;
  @Local private isDraggingWidth: boolean = false;
  @Local private dragPreviewWidthVp: number = 360;
  @Local private sidePanelStore: OrbitSidePanelStore = orbitRuntime().sidePanelStore;
  @Local private shellStore: OrbitShellStore = orbitRuntime().shellStore;
  private dragStartWidthVp: number = 360;
  private smSheetHost: OrbitSerializedSheetHost = new OrbitSerializedSheetHost();

  private readonly store: OrbitHarmonyStore = orbitRuntime();

  aboutToAppear(): void {
    this.syncSmSheetBinding();
  }

  aboutToDisappear(): void {
    this.isDraggingWidth = false;
  }

  private clampDragWidthVp(targetW: number): number {
    const bp = this.shellStore.breakpoint;
    const sidebarW = bp === 'lg' && !this.shellStore.isSidebarCollapsed
      ? this.shellStore.sidebarWidthLgVp
      : 0;
    return clampSidePanelWidthForBreakpoint(
      targetW,
      bp === 'sm' ? 'lg' : bp,
      this.shellStore.windowWidthVp,
      sidebarW
    );
  }

  @Monitor(
    'sidePanelStore.stateRevision',
    'shellStore.breakpoint',
    'shellStore.isStandardSheetPresented',
    'shellStore.isFullScreenPagePresented',
    'shellStore.isLightboxPresented',
    'shellStore.pendingModalRoute',
    'sidePanelInline'
  )
  onPanelVisibilityMonitor(_mon: IMonitor): void {
    this.syncSmSheetBinding();
  }

  private get useCompactSheetHost(): boolean {
    return this.store.shellStore.breakpoint === 'sm' || !this.sidePanelInline;
  }

  private syncSmSheetBinding(): void {
    syncCompactSidePanelSheetHost(
      this.smSheetHost,
      this.useCompactSheetHost,
      this.store.sidePanelStore.isOpen,
      this.store.shellStore.isModalSheetPresented
    );
    this.smSheetOpen = this.smSheetHost.boundOpen;
    this.smSheetPresentationId = this.smSheetHost.activePresentationId;
  }

  private get activeTab(): OrbitSidePanelTab | null {
    return this.store.sidePanelStore.activeSnapshot.getActiveTab();
  }

  private requestCloseSidePanelWithDraftGuard(dismissAction?: () => void): void {
    const performClose = (): void => {
      dismissHarmonyKeyboard(this.getUIContext());
      if (dismissAction !== undefined) {
        dismissAction();
      } else {
        this.store.sidePanelStore.dismissPanel();
      }
      this.store.triggerHapticPreset('selection');
    };
    if (!this.store.hasUnsavedSidePanelDraft()) {
      performClose();
      return;
    }
    this.getUIContext().showAlertDialog({
      title: $r('app.string.sidepanel_unsaved_title'),
      message: $r('app.string.sidepanel_unsaved_message'),
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: {
        value: $r('app.string.sidepanel_keep_editing'),
        action: () => {}
      },
      secondaryButton: {
        value: $r('app.string.sidepanel_discard_and_close'),
        fontColor: this.store.palette.statusDanger,
        action: () => {
          this.store.clearUnsavedSidePanelDraftFlags();
          performClose();
        }
      }
    });
  }

  private tryConsumeSubagentBack(): boolean {
    const tab = this.activeTab;
    if (!isIndividualSubagentTab(tab) || tab === null) {
      return false;
    }
    const parentHost =
      tab.parentHostId !== null && tab.parentHostId.trim().length > 0
        ? tab.parentHostId.trim()
        : tab.hostId.trim();
    const parentAgent =
      tab.parentAgentId !== undefined && tab.parentAgentId !== null && tab.parentAgentId.trim().length > 0
        ? tab.parentAgentId.trim()
        : this.store.selectedAgentId.trim();
    if (parentHost.length === 0 || parentAgent.length === 0) {
      return false;
    }
    dismissHarmonyKeyboard(this.getUIContext());
    this.store.openSubagentCrewPanel(parentHost, parentAgent);
    return true;
  }

  private compactSheetDetents(): [(SheetSize | Length), (SheetSize | Length)?] {
    // Single tall detent on compact mobile sheets: no mid-height snap stop when swiping down.
    return [SheetSize.LARGE];
  }

  @Builder
  private renderPanelInner(isCompactSheet: boolean) {
    Column({ space: 0 }) {
      OrbitSidePanelTabBar({
        isCompactSheet: isCompactSheet,
        onClosePanel: () => {
          this.requestCloseSidePanelWithDraftGuard();
        }
      })

      Column() {
        if (this.activeTab !== null) {
          OrbitSidePanelTabContent({
            tab: this.activeTab,
            scopeKey: this.store.sidePanelStore.activeScopeKey
          })
        } else {
          OrbitSidePanelLaunchpad({
            boundHostId: this.launchpadHostId,
            boundAgentId: this.launchpadAgentId,
            boundCwd: this.launchpadCwd
          })
        }
      }
      .width('100%')
      .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.canvas)
  }

  private compactSheetPresentationIds(): number[] {
    return this.smSheetPresentationId > 0 ? [this.smSheetPresentationId] : [];
  }

  private handleCompactSheetDisappear(instanceId: number): void {
    const userDismissed = this.smSheetHost.onDisappear(instanceId);
    this.smSheetOpen = this.smSheetHost.boundOpen;
    this.smSheetPresentationId = this.smSheetHost.activePresentationId;
    if (
      userDismissed &&
      this.useCompactSheetHost &&
      !this.store.shellStore.isModalSheetPresented &&
      this.store.sidePanelStore.isOpen
    ) {
      this.store.sidePanelStore.dismissPanel();
    }
  }

  @Builder
  private renderCompactSheetBuilder() {
    ForEach(
      this.compactSheetPresentationIds(),
      (compactId: number) => {
        OrbitCompactSheetPanelContent({
          presentationId: compactId,
          launchpadHostId: this.launchpadHostId,
          launchpadAgentId: this.launchpadAgentId,
          launchpadCwd: this.launchpadCwd,
          onNativeAppear: (id: number) => {
            this.smSheetHost.onAppear(id);
          },
          onNativeDisappear: (id: number) => {
            this.handleCompactSheetDisappear(id);
          },
          onRequestClose: () => {
            this.requestCloseSidePanelWithDraftGuard();
          }
        })
      },
      (compactId: number): string => `compact_${compactId}`
    )
  }

  build() {
    if (this.useCompactSheetHost) {
      // Zero-footprint compact sheet host (avoids any layout impact on narrow phone Stage).
      // Exit confirmation is routed EXCLUSIVELY through `OrbitCompactSheetPanelContent`'s
      // immutable `presentationId` — NO secondary mutable `bindSheet.onDisappear` callback (R3-P1-8).
      Column()
        .width(0)
        .height(0)
        .hitTestBehavior(HitTestMode.None)
        .bindSheet($$this.smSheetOpen, this.renderCompactSheetBuilder(), {
          detents: this.compactSheetDetents(),
          dragBar: true,
          showClose: false,
          radius: { topLeft: 20, topRight: 20, bottomLeft: 0, bottomRight: 0 },
          keyboardAvoidMode: SheetKeyboardAvoidMode.NONE,
          backgroundColor: this.store.palette.canvas,
          onWillDismiss: (action: DismissSheetAction) => {
            if (action.reason === DismissReason.PRESS_BACK) {
              if (this.store.keyboardHeightVp > 0) {
                dismissHarmonyKeyboard(this.getUIContext());
                return;
              }
              if (this.store.tryConsumeFileViewerBack()) {
                return;
              }
              if (this.tryConsumeSubagentBack()) {
                return;
              }
            }
            this.requestCloseSidePanelWithDraftGuard(() => {
              action.dismiss();
            });
          }
        })
    } else if (this.store.sidePanelStore.isOpen && this.sidePanelInline) {
      Row({ space: 0 }) {
        // Interactive resize sash with hairline + tactile HarmonyOS pill grabber & generous hit target
        Stack({ alignContent: Alignment.Center }) {
          Column()
            .width(this.isDraggingWidth ? 2 : OrbitTokens.HAIRLINE)
            .height('100%')
            .backgroundColor(
              this.isDraggingWidth
                ? this.store.palette.accentPrimary
                : this.store.palette.hairline
            )

          Column()
            .width(this.isDraggingWidth ? 4 : 3)
            .height(32)
            .borderRadius(2)
            .backgroundColor(
              this.isDraggingWidth
                ? this.store.palette.accentPrimary
                : this.store.palette.borderDefault
            )
            .animation(
              OrbitTheme.resolveMotion(OrbitTheme.MOTION_FAST, this.store.shellStore.reducedMotion)
            )
        }
        .width(OrbitTokens.SPACE_SM)
        .height('100%')
        .responseRegion({ x: -8, y: 0, width: 24, height: '100%' })
        .backgroundColor(Color.Transparent)
        .accessibilityText($r('app.string.side_panel_resize_a11y'))
        .gesture(
          PanGesture({ direction: PanDirection.Horizontal, distance: 2 })
            .onActionStart((): void => {
              this.isDraggingWidth = true;
              this.dragStartWidthVp = this.inlineWidthVp;
              this.dragPreviewWidthVp = this.inlineWidthVp;
              this.store.triggerHapticPreset('selection');
            })
            .onActionUpdate((event: GestureEvent): void => {
              // Dragging left (negative offsetX) expands the right panel.
              const targetW = this.dragStartWidthVp - event.offsetX;
              this.dragPreviewWidthVp = this.clampDragWidthVp(targetW);
            })
            .onActionEnd((): void => {
              const finalW = this.dragPreviewWidthVp;
              this.isDraggingWidth = false;
              this.store.shellStore.setSidePanelWidthVp(finalW, true);
              this.store.sidePanelStore.setWidthVp(this.store.shellStore.sidePanelWidthVp, true);
            })
            .onActionCancel((): void => {
              this.isDraggingWidth = false;
              this.dragPreviewWidthVp = this.dragStartWidthVp;
            })
        )

        Column() {
          this.renderPanelInner(false)
        }
        .layoutWeight(1)
        .height('100%')
      }
      .width(this.isDraggingWidth ? this.dragPreviewWidthVp : this.inlineWidthVp)
      .height('100%')
      .backgroundColor(this.store.palette.canvas)
    }
  }
}
