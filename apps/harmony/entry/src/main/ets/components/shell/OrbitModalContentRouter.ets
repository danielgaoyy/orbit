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
import { OrbitArchivedSessionsPage } from '../archived/OrbitArchivedSessionsPage';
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
import { OrbitImageViewerContent, OrbitMediaViewerContent } from './OrbitMediaLightboxView';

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
            const id = this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'automations') {
        OrbitAutomationsPage({
          initialHostId: this.activeRoute()!.hostId ?? '',
          initialAgentId: this.activeRoute()!.agentId ?? null,
          initialCwd: this.activeRoute()!.cwd ?? null,
          onClose: () => {
            const id = this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'global_search') {
        GlobalSearchSheet({
          initialAgentId: this.activeRoute()!.agentId ?? '',
          onClose: () => {
            const id = this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'archived') {
        OrbitArchivedSessionsPage({
          onClose: () => {
            const id = this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'export_transcript') {
        ExportTranscriptSheet({
          hostId: this.activeRoute()!.hostId ?? '',
          agentId: this.activeRoute()!.agentId ?? '',
          onClose: () => {
            const id = this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'directory_browser') {
        DirectoryBrowserSheet({
          onClose: () => {
            const id = this.effectivePresentationId();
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
            const id = this.effectivePresentationId();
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
            const id = this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'workspace_scripts') {
        WorkspaceScriptsSheet({
          hostId: this.activeRoute()!.hostId ?? '',
          workspaceId: this.activeRoute()!.workspaceId ?? '',
          title: this.activeRoute()!.title ?? '',
          onClose: () => {
            const id = this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'create_workspace_v2') {
        CreateWorkspaceV2Sheet({
          hostId: this.activeRoute()!.hostId ?? '',
          sourceCwd: this.activeRoute()!.cwd ?? '',
          projectTitle: this.activeRoute()!.title ?? '',
          onClose: () => {
            const id = this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'rename_workspace') {
        RenameWorkspaceSheet({
          hostId: this.activeRoute()!.hostId ?? '',
          workspaceId: this.activeRoute()!.workspaceId ?? '',
          initialTitle: this.activeRoute()!.title ?? '',
          onClose: () => {
            const id = this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'rename_session') {
        RenameWorkspaceSheet({
          hostId: this.activeRoute()!.hostId ?? '',
          agentId: this.activeRoute()!.agentId ?? '',
          initialTitle: this.activeRoute()!.title ?? '',
          onClose: () => {
            const id = this.effectivePresentationId();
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
            const id = this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'context_occupancy') {
        ContextOccupancyDetailSheet({
          hostId: this.activeRoute()!.hostId ?? '',
          agentId: this.activeRoute()!.agentId ?? '',
          onClose: () => {
            const id = this.effectivePresentationId();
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
          presentationId: this.effectivePresentationId(),
          galleryUris: this.activeRoute()!.imageGalleryUris ?? [],
          galleryLabels: this.activeRoute()!.imageGalleryLabels ?? [],
          initialIndex: this.activeRoute()!.imageGalleryIndex ?? 0,
          onClose: () => {
            const id = this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.activeRoute()!.kind === 'media_viewer') {
        OrbitMediaViewerContent({
          mediaUrl: this.activeRoute()!.mediaUrl ?? '',
          title: this.activeRoute()!.title ?? '',
          mediaKind: this.activeRoute()!.mediaKind ?? 'video',
          onClose: () => {
            const id = this.effectivePresentationId();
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
            const id = this.effectivePresentationId();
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
