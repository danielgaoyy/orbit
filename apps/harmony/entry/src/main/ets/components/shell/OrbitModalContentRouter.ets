import { UIUtils } from '@kit.ArkUI';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { orbitApplyWindowSystemBars } from '../../model/OrbitWindowTheme';
import { OrbitModalRoute } from '../../model/stores/OrbitShellStore';
import { OrbitTheme } from '../../theme/OrbitTheme';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitTextMeta,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitHeaderIconButton, OrbitSpinner, OrbitSpinnerTone } from '../common/OrbitCommonControls';
import { ContextOccupancyDetailSheet } from '../composer/ContextOccupancyPill';
import { ContextPickerSheet } from '../composer/ContextPickerSheet';
import { ArchivedSessionsSheet } from '../sheets/ArchivedSessionsSheet';
import { DirectoryBrowserSheet } from '../sheets/DirectoryBrowserSheet';
import { ExportTranscriptSheet } from '../sheets/ExportTranscriptSheet';
import { GlobalSearchSheet } from '../sheets/GlobalSearchSheet';
import { OrbitAutomationsPage } from '../automations/OrbitAutomationsPage';
import { OrbitSettingsRoot } from '../settings/OrbitSettingsRoot';
import { WorktreeHandoffSheet } from '../sheets/WorktreeHandoffSheet';
import { WorkspaceScriptsSheet } from '../sheets/WorkspaceScriptsSheet';
import { CreateWorkspaceV2Sheet } from '../sheets/CreateWorkspaceV2Sheet';
import { RenameWorkspaceSheet } from '../sheets/RenameWorkspaceSheet';
import { RenameProjectSheet } from '../sheets/RenameProjectSheet';
import { PersonalAgentBriefingPanel } from '../personal-agent/PersonalAgentBriefingPanel';
import { OrbitWebviewHost } from '../stage/OrbitWebviewHost';

let activeImageViewerCount: number = 0;

@ComponentV2
struct OrbitImageViewerContent {
  @Param imageUri: string = '';
  @Param imageLabel: string = '';
  @Param imageError: Resource | null = null;
  @Param retryHostId: string = '';
  @Param retryCwd: string = '';
  @Param retryPath: string = '';
  @Param presentationId: number = 0;
  @Param galleryUris: string[] = [];
  @Param galleryLabels: string[] = [];
  @Param initialIndex: number = 0;
  @Event onClose: () => void = () => {};

  @Local private activeIndex: number = 0;
  @Local private zoomScale: number = 1;
  @Local private offsetX: number = 0;
  @Local private offsetY: number = 0;
  @Local private dismissDragY: number = 0;
  @Local private gallerySwipeX: number = 0;
  private pinchBaseScale: number = 1;
  private panBaseX: number = 0;
  private panBaseY: number = 0;
  private isDismissDragging: boolean = false;
  private isGallerySwiping: boolean = false;
  private isMounted: boolean = false;
  private readonly store: OrbitHarmonyStore = orbitRuntime();

  aboutToAppear(): void {
    this.syncInitialIndex();
    this.isMounted = true;
    activeImageViewerCount += 1;
    orbitApplyWindowSystemBars(true);
  }

  aboutToDisappear(): void {
    this.isMounted = false;
    if (activeImageViewerCount > 0) {
      activeImageViewerCount -= 1;
    }
    if (activeImageViewerCount === 0) {
      orbitApplyWindowSystemBars(this.store.palette.isDark);
    }
  }

  @Computed
  get themeSyncKey(): string {
    return `${this.store.themeMode}|${this.store.systemIsDark ? 1 : 0}|${this.store.palette.isDark ? 1 : 0}`;
  }

  @Monitor('themeSyncKey')
  onThemeChanged(_mon: IMonitor): void {
    if (this.isMounted) {
      orbitApplyWindowSystemBars(true);
    }
  }

  @Monitor('initialIndex')
  onInitialIndexChanged(_mon: IMonitor): void {
    this.syncInitialIndex();
  }

  @Monitor('galleryUris')
  onGalleryUrisChanged(_mon: IMonitor): void {
    const count = this.galleryUris.length;
    if (count === 0) {
      if (this.activeIndex !== 0) {
        this.activeIndex = 0;
        this.resetZoom();
      }
      return;
    }
    if (this.activeIndex < 0 || this.activeIndex >= count) {
      this.activeIndex = Math.max(0, Math.min(count - 1, this.initialIndex));
      this.resetZoom();
    }
  }

  private syncInitialIndex(): void {
    const count = this.galleryUris.length;
    if (count > 0) {
      this.activeIndex = Math.max(0, Math.min(count - 1, this.initialIndex));
    } else {
      this.activeIndex = 0;
    }
    this.resetZoom();
  }

  @Computed
  get currentUri(): string {
    if (this.galleryUris.length > 0 && this.activeIndex >= 0 && this.activeIndex < this.galleryUris.length) {
      return this.galleryUris[this.activeIndex];
    }
    return this.imageUri;
  }

  @Computed
  get currentLabel(): string {
    if (this.galleryLabels.length > 0 && this.activeIndex >= 0 && this.activeIndex < this.galleryLabels.length) {
      return this.galleryLabels[this.activeIndex];
    }
    return this.imageLabel;
  }

  private stepGallery(delta: number): void {
    if (this.galleryUris.length <= 1) {
      return;
    }
    const next = (this.activeIndex + delta + this.galleryUris.length) % this.galleryUris.length;
    this.activeIndex = next;
    this.resetZoom();
  }

  private clampZoom(scale: number): number {
    return Math.max(1, Math.min(4, scale));
  }

  private clampPanOffset(val: number, scale: number, extentVp: number): number {
    if (scale <= 1.01) {
      return 0;
    }
    const maxOffset = Math.max(0, ((scale - 1) * extentVp) * 0.5);
    return Math.max(-maxOffset, Math.min(maxOffset, val));
  }

  private resolveLoadingSpinnerTone(): OrbitSpinnerTone {
    // OrbitSpinner selects hex colors from `store.palette.isDark` rather than `WithTheme(DARK)`,
    // so pick a light-on-dark tone against `terminalBg` under both system color modes.
    return this.store.palette.isDark ? 'secondary' : 'onAccent';
  }

  private resetZoom(animated: boolean = false): void {
    const applyReset = (): void => {
      this.zoomScale = 1;
      this.offsetX = 0;
      this.offsetY = 0;
      this.dismissDragY = 0;
      this.gallerySwipeX = 0;
      this.isDismissDragging = false;
      this.isGallerySwiping = false;
    };
    if (animated && !this.store.shellStore.reducedMotion) {
      this.getUIContext().animateTo(OrbitTheme.MOTION_SPRING_STANDARD, (): void => {
        UIUtils.applySync(applyReset);
      });
      return;
    }
    applyReset();
  }

  private animateSpringTransform(applyFn: () => void): void {
    if (this.store.shellStore.reducedMotion) {
      applyFn();
      return;
    }
    this.getUIContext().animateTo(OrbitTheme.MOTION_SPRING_STANDARD, (): void => {
      UIUtils.applySync(applyFn);
    });
  }

  private backdropDismissOpacity(): number {
    if (this.dismissDragY <= 0) {
      return 1;
    }
    return Math.max(0.35, 1 - this.dismissDragY / 320);
  }

  build() {
    WithTheme({ colorMode: ThemeColorMode.DARK }) {
      Stack({ alignContent: Alignment.TopEnd }) {
        Column({ space: OrbitTokens.SPACE_MD }) {
          if (this.currentUri.length > 0) {
            Image(this.currentUri)
              .objectFit(ImageFit.Contain)
              .width('100%')
              .layoutWeight(1)
              .accessibilityText(this.currentLabel)
              .scale({ x: this.zoomScale, y: this.zoomScale })
              .translate({ x: this.offsetX + this.gallerySwipeX, y: this.offsetY + this.dismissDragY })
              .onClick((): void => {})
              .gesture(
                GestureGroup(
                  GestureMode.Parallel,
                  TapGesture({ count: 2 }).onAction((): void => {
                    if (this.zoomScale > 1.05) {
                      this.resetZoom(true);
                    } else {
                      this.animateSpringTransform((): void => {
                        this.zoomScale = 2.2;
                      });
                    }
                  }),
                  PinchGesture({ fingers: 2 })
                    .onActionStart((): void => {
                      this.pinchBaseScale = this.zoomScale;
                      this.dismissDragY = 0;
                      this.gallerySwipeX = 0;
                      this.isDismissDragging = false;
                      this.isGallerySwiping = false;
                    })
                    .onActionUpdate((event: GestureEvent): void => {
                      const nextScale = this.clampZoom(this.pinchBaseScale * event.scale);
                      this.zoomScale = nextScale;
                      if (nextScale <= 1.01) {
                        this.offsetX = 0;
                        this.offsetY = 0;
                      }
                    })
                    .onActionEnd((): void => {
                      if (this.zoomScale <= 1.05) {
                        this.resetZoom(true);
                      }
                    }),
                  PanGesture({ fingers: 1, distance: 4 })
                    .onActionStart((): void => {
                      this.panBaseX = this.offsetX;
                      this.panBaseY = this.offsetY;
                      this.isDismissDragging = false;
                      this.isGallerySwiping = false;
                    })
                    .onActionUpdate((event: GestureEvent): void => {
                      if (this.zoomScale <= 1.05) {
                        if (!this.isDismissDragging && !this.isGallerySwiping) {
                          if (
                            event.offsetY > 6 &&
                            Math.abs(event.offsetY) >= Math.abs(event.offsetX)
                          ) {
                            this.isDismissDragging = true;
                          } else if (
                            this.galleryUris.length > 1 &&
                            Math.abs(event.offsetX) > 10 &&
                            Math.abs(event.offsetX) > Math.abs(event.offsetY) * 1.25
                          ) {
                            this.isGallerySwiping = true;
                          }
                        }
                        if (this.isDismissDragging) {
                          this.dismissDragY = Math.max(0, event.offsetY);
                        } else if (this.isGallerySwiping) {
                          this.gallerySwipeX = Math.max(-180, Math.min(180, event.offsetX));
                        }
                        return;
                      }
                      this.offsetX = this.clampPanOffset(
                        this.panBaseX + event.offsetX,
                        this.zoomScale,
                        Math.max(320, this.store.windowWidthVp)
                      );
                      this.offsetY = this.clampPanOffset(
                        this.panBaseY + event.offsetY,
                        this.zoomScale,
                        Math.max(480, this.store.windowHeightVp)
                      );
                    })
                    .onActionEnd((event: GestureEvent): void => {
                      if (this.isDismissDragging) {
                        const shouldDismiss = this.dismissDragY >= 96 || event.velocityY > 650;
                        this.isDismissDragging = false;
                        if (shouldDismiss) {
                          this.dismissDragY = 0;
                          this.onClose();
                        } else {
                          this.animateSpringTransform((): void => {
                            this.dismissDragY = 0;
                          });
                        }
                        return;
                      }
                      if (this.isGallerySwiping) {
                        const dx = this.gallerySwipeX;
                        const vx = event.velocityX;
                        this.isGallerySwiping = false;
                        if (dx <= -64 || vx < -480) {
                          this.gallerySwipeX = 0;
                          this.stepGallery(1);
                          this.store.triggerHapticPreset('selection');
                        } else if (dx >= 64 || vx > 480) {
                          this.gallerySwipeX = 0;
                          this.stepGallery(-1);
                          this.store.triggerHapticPreset('selection');
                        } else {
                          this.animateSpringTransform((): void => {
                            this.gallerySwipeX = 0;
                          });
                        }
                      }
                    })
                    .onActionCancel((): void => {
                      this.isDismissDragging = false;
                      this.isGallerySwiping = false;
                      this.animateSpringTransform((): void => {
                        this.dismissDragY = 0;
                        this.gallerySwipeX = 0;
                      });
                    })
                )
              )
          } else if (this.imageError !== null) {
            Column({ space: OrbitTokens.SPACE_MD }) {
              SymbolGlyph($r('sys.symbol.picture'))
                .fontSize(32)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([this.store.palette.terminalFg])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                .opacity(0.68)
                .accessibilityLevel('no')

              Text(this.imageError)
                .attributeModifier(orbitTextSubhead(this.store.palette.terminalFg, FontWeight.Medium))
                .textAlign(TextAlign.Center)
                .maxLines(3)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .padding({ left: OrbitTokens.SPACE_LG, right: OrbitTokens.SPACE_LG })

              if (this.retryHostId.length > 0 && this.retryPath.length > 0) {
                Button({ type: ButtonType.Capsule, stateEffect: true }) {
                  Text($r('app.string.common_retry'))
                    .attributeModifier(orbitTextMeta(this.store.palette.terminalFg, FontWeight.Medium))
                    .maxLines(1)
                }
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({
                  left: OrbitTokens.SPACE_LG,
                  right: OrbitTokens.SPACE_LG,
                  top: OrbitTokens.SPACE_XS,
                  bottom: OrbitTokens.SPACE_XS
                })
                .backgroundColor(this.store.palette.overlayPillBg)
                .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.borderDefault })
                .accessibilityText($r('app.string.common_retry'))
                .onClick((): void => {
                  this.store.retryWorkspaceImagePreview(
                    this.retryHostId,
                    this.retryCwd,
                    this.retryPath,
                    this.presentationId
                  );
                })
              }
            }
            .width('100%')
            .layoutWeight(1)
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
            .onClick((): void => {})
          } else {
            Column({ space: OrbitTokens.SPACE_SM }) {
              OrbitSpinner({
                spinnerSize: 24,
                tone: this.resolveLoadingSpinnerTone(),
                accessibilityLabel: $r('app.string.common_loading')
              })
              Text($r('app.string.common_loading'))
                .attributeModifier(orbitTextMeta(this.store.palette.terminalFg, FontWeight.Medium))
            }
            .width('100%')
            .layoutWeight(1)
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
            .hitTestBehavior(HitTestMode.None)
          }

          if (this.galleryUris.length > 1) {
            Row({ space: OrbitTokens.SPACE_MD }) {
              OrbitHeaderIconButton({
                symbol: $r('sys.symbol.chevron_backward'),
                iconSize: OrbitTokens.HEADER_SYMBOL_SIZE,
                iconWeight: FontWeight.Normal,
                iconColor: ORBIT_COLOR.terminalFg,
                fallbackBgColor: ORBIT_COLOR.overlayPillBg,
                accessibilityLabel: $r('app.string.lightbox_prev_image_a11y'),
                buttonSize: OrbitTokens.HIT_COMPACT,
                onAction: (): void => {
                  this.stepGallery(-1);
                }
              })

              Text($r('app.string.stage_image_gallery_counter', this.activeIndex + 1, this.galleryUris.length))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.terminalFg, FontWeight.Medium))
                .fontFeature('"tnum" 1')

              OrbitHeaderIconButton({
                symbol: $r('sys.symbol.chevron_forward'),
                iconSize: OrbitTokens.HEADER_SYMBOL_SIZE,
                iconWeight: FontWeight.Normal,
                iconColor: ORBIT_COLOR.terminalFg,
                fallbackBgColor: ORBIT_COLOR.overlayPillBg,
                accessibilityLabel: $r('app.string.lightbox_next_image_a11y'),
                buttonSize: OrbitTokens.HIT_COMPACT,
                onAction: (): void => {
                  this.stepGallery(1);
                }
              })
            }
            .alignItems(VerticalAlign.Center)
            .onClick((): void => {})
          }

          if (this.currentLabel.length > 0) {
            Text(this.currentLabel)
              .attributeModifier(orbitTextMeta(this.store.palette.terminalFg, FontWeight.Medium))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .padding({
                left: OrbitTokens.SPACE_MD,
                right: OrbitTokens.SPACE_MD,
                top: 6,
                bottom: 6
              })
              .backgroundColor(this.store.palette.overlayPillBg)
              .borderRadius(OrbitTokens.RADIUS_XXL)
              .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.borderDefault })
              .onClick((): void => {})
          }
        }
        .width('100%')
        .height('100%')
        .padding({
          left: OrbitTokens.SPACE_LG + this.store.safeLeftVp,
          right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
          top: OrbitTokens.SPACE_XL + OrbitTokens.HIT_COMPACT + this.store.safeTopVp,
          bottom: OrbitTokens.SPACE_XL + this.store.safeBottomVp
        })
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .onClick((): void => {
          this.onClose();
        })

        Column() {
          OrbitHeaderIconButton({
            symbol: $r('sys.symbol.xmark'),
            iconSize: OrbitTokens.HEADER_SYMBOL_SIZE,
            iconWeight: FontWeight.Normal,
            iconColor: ORBIT_COLOR.terminalFg,
            fallbackBgColor: ORBIT_COLOR.overlayPillBg,
            accessibilityLabel: $r('app.string.action_close'),
            buttonSize: OrbitTokens.HIT_COMPACT,
            onAction: (): void => {
              this.onClose();
            }
          })
        }
        .margin({
          top: OrbitTokens.SPACE_MD + this.store.safeTopVp,
          right: OrbitTokens.SPACE_LG + this.store.safeRightVp
        })
      }
      .width('100%')
      .height('100%')
      .backgroundColor(this.store.palette.terminalBg)
      .opacity(this.backdropDismissOpacity())
      .expandSafeArea(
        [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
        [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END]
      )
    }
  }
}

/**
 * Single Modal Content Router rendered inside AdaptiveWorkspace's sole `bindSheet`
 * and full-screen Lightbox host (`image_viewer` / `diagram_viewer` for diagrams & formulas).
 */
@ComponentV2
struct OrbitMediaViewerContent {
  @Param mediaUrl: string = '';
  @Param title: string = '';
  @Param mediaKind: string = 'video';
  @Event onClose: () => void = () => {};

  private readonly videoController: VideoController = new VideoController();
  private readonly store: OrbitHarmonyStore = orbitRuntime();
  private isMounted: boolean = false;

  aboutToAppear(): void {
    this.isMounted = true;
    activeImageViewerCount += 1;
    orbitApplyWindowSystemBars(true);
  }

  aboutToDisappear(): void {
    this.isMounted = false;
    this.videoController.stop();
    if (activeImageViewerCount > 0) {
      activeImageViewerCount -= 1;
    }
    if (activeImageViewerCount === 0) {
      orbitApplyWindowSystemBars(this.store.palette.isDark);
    }
  }

  @Computed
  get themeSyncKey(): string {
    return `${this.store.themeMode}|${this.store.systemIsDark ? 1 : 0}|${this.store.palette.isDark ? 1 : 0}`;
  }

  @Monitor('themeSyncKey')
  onThemeChanged(_mon: IMonitor): void {
    if (this.isMounted) {
      orbitApplyWindowSystemBars(true);
    }
  }

  build() {
    WithTheme({ colorMode: ThemeColorMode.DARK }) {
      Stack({ alignContent: Alignment.Top }) {
        Column() {
          Video({
            src: this.mediaUrl,
            controller: this.videoController
          })
            .width('100%')
            .height('100%')
            .autoPlay(true)
            .controls(true)
            .objectFit(ImageFit.Contain)
        }
        .width('100%')
        .height('100%')
        .padding({
          left: this.store.safeLeftVp,
          right: this.store.safeRightVp,
          bottom: this.store.safeBottomVp
        })
        .backgroundColor(ORBIT_COLOR.terminalBg)
        .justifyContent(FlexAlign.Center)

        Row({ space: OrbitTokens.SPACE_SM }) {
          Text(this.title)
            .attributeModifier(orbitTextSubhead(ORBIT_COLOR.terminalFg))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)

          OrbitHeaderIconButton({
            symbol: $r('sys.symbol.xmark'),
            iconSize: OrbitTokens.HEADER_SYMBOL_SIZE,
            iconWeight: FontWeight.Normal,
            iconColor: ORBIT_COLOR.terminalFg,
            fallbackBgColor: ORBIT_COLOR.overlayPillBg,
            accessibilityLabel: $r('app.string.action_close'),
            buttonSize: OrbitTokens.HIT_COMPACT,
            onAction: (): void => {
              this.onClose();
            }
          })
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_LG + this.store.safeLeftVp,
          right: OrbitTokens.SPACE_MD + this.store.safeRightVp,
          top: Math.max(OrbitTokens.SPACE_MD, this.store.safeTopVp + OrbitTokens.SPACE_XS),
          bottom: OrbitTokens.SPACE_SM
        })
        .backgroundColor(ORBIT_COLOR.overlayPillBg)
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .height('100%')
      .backgroundColor(ORBIT_COLOR.terminalBg)
      .expandSafeArea(
        [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
        [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END]
      )
    }
  }
}

@ComponentV2
export struct OrbitModalContentRouter {
  @Param route: OrbitModalRoute | null = null;
  @Param presentationId: number = 0;
  @Event onClose: (presentationId: number) => void = (_id: number) => {};
  @Event onNativeAppear: (presentationId: number) => void = (_id: number) => {};
  @Event onNativeDisappear: (presentationId: number) => void = (_id: number) => {};

  private capturedPresentationId: number = 0;
  @Local private latchedRoute: OrbitModalRoute | null = null;
  private readonly store: OrbitHarmonyStore = orbitRuntime();

  aboutToAppear(): void {
    this.capturedPresentationId = this.presentationId;
    if (this.route !== null) {
      this.latchedRoute = this.route;
    }
    if (this.capturedPresentationId > 0) {
      this.onNativeAppear(this.capturedPresentationId);
    }
  }

  @Monitor('route')
  onRouteChanged(_mon: IMonitor): void {
    if (this.route !== null) {
      this.latchedRoute = this.route;
    }
  }

  aboutToDisappear(): void {
    const id = this.capturedPresentationId > 0 ? this.capturedPresentationId : this.presentationId;
    if (id > 0) {
      this.onNativeDisappear(id);
    }
  }

  private effectivePresentationId(): number {
    return this.capturedPresentationId > 0 ? this.capturedPresentationId : this.presentationId;
  }

  private activeRoute(): OrbitModalRoute | null {
    const id = this.effectivePresentationId();
    if (
      id > 0 &&
      this.store.shellStore.isLightboxPresented &&
      this.store.shellStore.activeLightboxPresentationId === id &&
      this.store.shellStore.modalRoute !== null
    ) {
      return this.store.shellStore.modalRoute;
    }
    return this.route !== null ? this.route : this.latchedRoute;
  }

  private containerBackgroundColor(): ResourceColor {
    const current = this.activeRoute();
    if (current === null) {
      return this.store.palette.drawer;
    }
    if (current.kind === 'image_viewer' || current.kind === 'media_viewer') {
      return this.store.palette.terminalBg;
    }
    if (current.kind === 'pa_briefing' || current.kind === 'diagram_viewer') {
      return this.store.palette.canvas;
    }
    if (
      current.kind === 'host_settings' ||
      current.kind === 'automations' ||
      current.kind === 'archived' ||
      current.kind === 'global_search' ||
      current.kind === 'directory_browser' ||
      current.kind === 'work_picker' ||
      current.kind === 'export_transcript' ||
      current.kind === 'context_occupancy'
    ) {
      return this.store.palette.groupedCanvas;
    }
    return this.store.palette.drawer;
  }

  private sheetKeyboardSpacerHeightVp(): number {
    const current = this.activeRoute();
    if (
      current === null ||
      current.kind === 'host_settings' ||
      current.kind === 'automations' ||
      current.kind === 'image_viewer' ||
      current.kind === 'media_viewer' ||
      current.kind === 'diagram_viewer'
    ) {
      return 0;
    }
    if (this.store.windowWidthVp >= OrbitTokens.BP_FOLDABLE_MIN) {
      return 0;
    }
    return this.store.keyboardHeightVp;
  }

  build() {
    Column({ space: 0 }) {
      Column() {
      if (this.activeRoute() === null) {
        Column() {
          Text('')
            .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary))
        }
        .width('100%')
        .height('100%')
      } else if (this.activeRoute()!.kind === 'host_settings') {
        OrbitSettingsRoot({
          initialDestination: this.activeRoute()!.initialPath ?? '',
          initialHostId: this.activeRoute()!.hostId ?? '',
          onClose: () => {
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'automations') {
        OrbitAutomationsPage({
          initialHostId: this.activeRoute()!.hostId ?? '',
          initialAgentId: this.activeRoute()!.agentId ?? null,
          initialCwd: this.activeRoute()!.cwd ?? null,
          onClose: () => {
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'global_search') {
        GlobalSearchSheet({
          initialAgentId: this.activeRoute()!.agentId ?? '',
          onClose: () => {
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'archived') {
        ArchivedSessionsSheet({
          onClose: () => {
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'export_transcript') {
        ExportTranscriptSheet({
          hostId: this.activeRoute()!.hostId ?? '',
          agentId: this.activeRoute()!.agentId ?? '',
          onClose: () => {
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'directory_browser') {
        DirectoryBrowserSheet({
          onClose: () => {
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'work_picker') {
        ContextPickerSheet()
      } else if (this.activeRoute()!.kind === 'pa_briefing') {
        PersonalAgentBriefingPanel({
          embedded: false,
          onClose: () => {
            this.store.closeBriefingSheet();
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'worktree_handoff') {
        WorktreeHandoffSheet({
          hostId: this.activeRoute()!.hostId ?? '',
          workspaceId: this.activeRoute()!.workspaceId ?? '',
          sourceAgentId: this.activeRoute()!.agentId ?? '',
          cwd: this.activeRoute()!.cwd ?? '',
          title: this.activeRoute()!.title ?? '',
          onClose: () => {
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'workspace_scripts') {
        WorkspaceScriptsSheet({
          hostId: this.activeRoute()!.hostId ?? '',
          workspaceId: this.activeRoute()!.workspaceId ?? '',
          title: this.activeRoute()!.title ?? '',
          onClose: () => {
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'create_workspace_v2') {
        CreateWorkspaceV2Sheet({
          hostId: this.activeRoute()!.hostId ?? '',
          sourceCwd: this.activeRoute()!.cwd ?? '',
          projectTitle: this.activeRoute()!.title ?? '',
          onClose: () => {
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'rename_workspace') {
        RenameWorkspaceSheet({
          hostId: this.activeRoute()!.hostId ?? '',
          workspaceId: this.activeRoute()!.workspaceId ?? '',
          initialTitle: this.activeRoute()!.title ?? '',
          onClose: () => {
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'rename_session') {
        RenameWorkspaceSheet({
          hostId: this.activeRoute()!.hostId ?? '',
          agentId: this.activeRoute()!.agentId ?? '',
          initialTitle: this.activeRoute()!.title ?? '',
          onClose: () => {
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'rename_project') {
        RenameProjectSheet({
          hostId: this.activeRoute()!.hostId ?? '',
          pinnedProjectId: this.activeRoute()!.projectId ?? '',
          primaryCwd: this.activeRoute()!.cwd ?? '',
          directories: this.activeRoute()!.projectDirectories ?? [],
          initialName: this.activeRoute()!.title ?? '',
          onClose: () => {
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'context_occupancy') {
        ContextOccupancyDetailSheet({
          hostId: this.activeRoute()!.hostId ?? '',
          agentId: this.activeRoute()!.agentId ?? '',
          onClose: () => {
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'image_viewer') {
        OrbitImageViewerContent({
          imageUri: this.activeRoute()!.imageUri ?? '',
          imageLabel: this.activeRoute()!.imageLabel ?? '',
          imageError: this.activeRoute()!.imageError ?? null,
          retryHostId: this.activeRoute()!.imageRetryHostId ?? '',
          retryCwd: this.activeRoute()!.imageRetryCwd ?? '',
          retryPath: this.activeRoute()!.imageRetryPath ?? '',
          presentationId: this.presentationId > 0 ? this.presentationId : this.effectivePresentationId(),
          galleryUris: this.activeRoute()!.imageGalleryUris ?? [],
          galleryLabels: this.activeRoute()!.imageGalleryLabels ?? [],
          initialIndex: this.activeRoute()!.imageGalleryIndex ?? 0,
          onClose: () => {
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'media_viewer') {
        OrbitMediaViewerContent({
          mediaUrl: this.activeRoute()!.mediaUrl ?? '',
          title: this.activeRoute()!.title ?? '',
          mediaKind: this.activeRoute()!.mediaKind ?? 'video',
          onClose: () => {
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else {
        OrbitWebviewHost({
          title: this.activeRoute()!.title ?? '',
          kind: this.activeRoute()!.lightboxContentKind ?? 'diagram',
          htmlContent: this.activeRoute()!.lightboxHtml ?? '',
          diagramSvg: this.activeRoute()!.diagramSvg ?? '',
          diagramKind: this.activeRoute()!.diagramKind ?? '',
          sourceText: this.activeRoute()!.diagramSource ?? '',
          onClose: (): void => {
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      }
      }
      .width('100%')
      .layoutWeight(1)

      if (this.sheetKeyboardSpacerHeightVp() > 0) {
        Column()
          .width('100%')
          .height(this.sheetKeyboardSpacerHeightVp())
          .backgroundColor(this.containerBackgroundColor())
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.containerBackgroundColor())
    .expandSafeArea(
      [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
      [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END]
    )
  }
}
