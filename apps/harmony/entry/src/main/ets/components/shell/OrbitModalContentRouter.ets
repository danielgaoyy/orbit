import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitModalRoute } from '../../model/stores/OrbitShellStore';
import {
  OrbitTokens,
  orbitTextMeta,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitIcon } from '../common/OrbitCommonControls';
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

@ComponentV2
struct OrbitImageViewerContent {
  @Param imageUri: string = '';
  @Param imageLabel: string = '';
  @Param galleryUris: string[] = [];
  @Param galleryLabels: string[] = [];
  @Param initialIndex: number = 0;
  @Event onClose: () => void = () => {};

  @Local private activeIndex: number = 0;
  @Local private zoomScale: number = 1;
  @Local private offsetX: number = 0;
  @Local private offsetY: number = 0;
  private pinchBaseScale: number = 1;
  private panBaseX: number = 0;
  private panBaseY: number = 0;
  private readonly store: OrbitHarmonyStore = orbitRuntime();

  aboutToAppear(): void {
    this.syncInitialIndex();
  }

  @Monitor('initialIndex', 'galleryUris')
  onGalleryChanged(_mon: IMonitor): void {
    this.syncInitialIndex();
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
    this.store.triggerHapticPreset('selection');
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

  private resetZoom(): void {
    this.zoomScale = 1;
    this.offsetX = 0;
    this.offsetY = 0;
  }

  build() {
    Stack({ alignContent: Alignment.TopEnd }) {
      // Full-bleed dark gallery backdrop extending cleanly behind system bars and camera cutouts
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.store.palette.terminalBg)
        .expandSafeArea(
          [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
          [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END]
        )

      Column({ space: OrbitTokens.SPACE_MD }) {
        if (this.currentUri.length > 0) {
          Image(this.currentUri)
            .objectFit(ImageFit.Contain)
            .width('100%')
            .layoutWeight(1)
            .scale({ x: this.zoomScale, y: this.zoomScale })
            .translate({ x: this.offsetX, y: this.offsetY })
            .onClick(() => {})
            .gesture(
              GestureGroup(
                GestureMode.Parallel,
                TapGesture({ count: 2 }).onAction(() => {
                  if (this.zoomScale > 1.05) {
                    this.resetZoom();
                  } else {
                    this.zoomScale = 2.2;
                  }
                }),
                PinchGesture({ fingers: 2 })
                  .onActionStart(() => {
                    this.pinchBaseScale = this.zoomScale;
                  })
                  .onActionUpdate((event: GestureEvent) => {
                    const nextScale = this.clampZoom(this.pinchBaseScale * event.scale);
                    this.zoomScale = nextScale;
                    if (nextScale <= 1.01) {
                      this.offsetX = 0;
                      this.offsetY = 0;
                    }
                  })
                  .onActionEnd(() => {
                    if (this.zoomScale <= 1.05) {
                      this.resetZoom();
                    }
                  }),
                PanGesture({ fingers: 1, distance: 4 })
                  .onActionStart(() => {
                    this.panBaseX = this.offsetX;
                    this.panBaseY = this.offsetY;
                  })
                  .onActionUpdate((event: GestureEvent) => {
                    if (this.zoomScale <= 1.05) {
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
              )
            )
        }

        if (this.galleryUris.length > 1) {
          Row({ space: OrbitTokens.SPACE_MD }) {
            Button({ type: ButtonType.Circle, stateEffect: true }) {
              OrbitIcon({
                icon: $r('app.media.ic_lucide_chevron_left'),
                iconSize: 16,
                iconColor: this.store.palette.terminalFg
              })
            }
            .width(OrbitTokens.CONTROL_SM)
            .height(OrbitTokens.CONTROL_SM)
            .padding(0)
            .backgroundColor('#242733')
            .border({ width: 0.5, color: '#29FFFFFF' })
            .onClick(() => {
              this.stepGallery(-1);
            })

            Text($r('app.string.stage_image_gallery_counter', this.activeIndex + 1, this.galleryUris.length))
              .attributeModifier(orbitTextMeta(this.store.palette.terminalFg, FontWeight.Medium))

            Button({ type: ButtonType.Circle, stateEffect: true }) {
              OrbitIcon({
                icon: $r('app.media.ic_lucide_chevron_right'),
                iconSize: 16,
                iconColor: this.store.palette.terminalFg
              })
            }
            .width(OrbitTokens.CONTROL_SM)
            .height(OrbitTokens.CONTROL_SM)
            .padding(0)
            .backgroundColor('#242733')
            .border({ width: 0.5, color: '#29FFFFFF' })
            .onClick(() => {
              this.stepGallery(1);
            })
          }
          .alignItems(VerticalAlign.Center)
          .onClick(() => {})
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
            .backgroundColor('#1E212B')
            .borderRadius(OrbitTokens.RADIUS_XXL)
            .border({ width: 0.5, color: '#26FFFFFF' })
            .onClick(() => {})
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
      .onClick(() => {
        this.onClose();
      })

      Button({ type: ButtonType.Circle, stateEffect: true }) {
        OrbitIcon({
          icon: $r('app.media.ic_lucide_x'),
          iconSize: 16,
          iconColor: this.store.palette.terminalFg
        })
      }
      .width(OrbitTokens.HIT_COMPACT)
      .height(OrbitTokens.HIT_COMPACT)
      .padding(0)
      .margin({
        top: OrbitTokens.SPACE_MD + this.store.safeTopVp,
        right: OrbitTokens.SPACE_LG + this.store.safeRightVp
      })
      .backgroundColor('#242733')
      .border({ width: 0.5, color: '#29FFFFFF' })
      .accessibilityText($r('app.string.action_close'))
      .onClick(() => {
        this.onClose();
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.terminalBg)
    .expandSafeArea(
      [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
      [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END]
    )
  }
}

/**
 * Single Modal Content Router rendered inside AdaptiveWorkspace's sole `bindSheet`
 * and full-screen Lightbox host (`image_viewer` / `diagram_viewer` for diagrams & formulas).
 */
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
    return this.route !== null ? this.route : this.latchedRoute;
  }

  private containerBackgroundColor(): ResourceColor {
    const current = this.activeRoute();
    if (current === null) {
      return this.store.palette.drawer;
    }
    if (current.kind === 'image_viewer') {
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
      current.kind === 'export_transcript'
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
        GlobalSearchSheet()
      } else if (this.activeRoute()!.kind === 'archived') {
        ArchivedSessionsSheet()
      } else if (this.activeRoute()!.kind === 'export_transcript') {
        ExportTranscriptSheet()
      } else if (this.activeRoute()!.kind === 'directory_browser') {
        DirectoryBrowserSheet()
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
      } else if (this.activeRoute()!.kind === 'image_viewer') {
        OrbitImageViewerContent({
          imageUri: this.activeRoute()!.imageUri ?? '',
          imageLabel: this.activeRoute()!.imageLabel ?? '',
          galleryUris: this.activeRoute()!.imageGalleryUris ?? [],
          galleryLabels: this.activeRoute()!.imageGalleryLabels ?? [],
          initialIndex: this.activeRoute()!.imageGalleryIndex ?? 0,
          onClose: () => {
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else {
        OrbitWebviewHost({
          title: this.activeRoute()!.title ?? (this.activeRoute()!.lightboxContentKind === 'math' ? 'Formula' : 'Diagram'),
          kind: this.activeRoute()!.lightboxContentKind ?? 'diagram',
          htmlContent: this.activeRoute()!.lightboxHtml ?? '',
          diagramSvg: this.activeRoute()!.diagramSvg ?? '',
          sourceText: this.activeRoute()!.diagramSource ?? '',
          onClose: () => {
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
