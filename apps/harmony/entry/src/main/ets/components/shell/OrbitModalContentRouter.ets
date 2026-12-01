import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitModalRoute } from '../../model/stores/OrbitShellStore';
import {
  OrbitTokens,
  orbitTextMeta,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { ContextPickerSheet } from '../composer/ContextPickerSheet';
import { ArchivedSessionsSheet } from '../sheets/ArchivedSessionsSheet';
import { DirectoryBrowserSheet } from '../sheets/DirectoryBrowserSheet';
import { ExportTranscriptSheet } from '../sheets/ExportTranscriptSheet';
import { GlobalSearchSheet } from '../sheets/GlobalSearchSheet';
import { OrbitSettingsRoot } from '../settings/OrbitSettingsRoot';
import { WorktreeHandoffSheet } from '../sheets/WorktreeHandoffSheet';
import { WorkspaceScriptsSheet } from '../sheets/WorkspaceScriptsSheet';
import { CreateWorkspaceV2Sheet } from '../sheets/CreateWorkspaceV2Sheet';
import { RenameWorkspaceSheet } from '../sheets/RenameWorkspaceSheet';
import { PersonalAgentBriefingPanel } from '../personal-agent/PersonalAgentBriefingPanel';
import { OrbitWebviewHost } from '../stage/OrbitWebviewHost';

@ComponentV2
struct OrbitImageViewerContent {
  @Param imageUri: string = '';
  @Param imageLabel: string = '';
  @Event onClose: () => void = () => {};

  @Local private zoomScale: number = 1;
  private readonly store: OrbitHarmonyStore = orbitRuntime();

  build() {
    Stack({ alignContent: Alignment.TopEnd }) {
      // Full-bleed lightbox scrim extending cleanly behind system bars and camera cutouts
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.store.palette.scrim)
        .expandSafeArea(
          [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
          [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END]
        )
        .onClick(() => {
          this.onClose();
        })

      Column({ space: OrbitTokens.SPACE_MD }) {
        if (this.imageUri.length > 0) {
          Image(this.imageUri)
            .objectFit(ImageFit.Contain)
            .width('100%')
            .layoutWeight(1)
            .scale({ x: this.zoomScale, y: this.zoomScale })
            .onClick(() => {
              this.zoomScale = this.zoomScale > 1 ? 1 : 2;
            })
        }
        if (this.imageLabel.length > 0) {
          Text(this.imageLabel)
            .attributeModifier(orbitTextMeta(this.store.palette.onAccent))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .width('100%')
      .height('100%')
      .padding({
        left: OrbitTokens.SPACE_LG + this.store.safeLeftVp,
        right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
        top: OrbitTokens.SPACE_XL + this.store.safeTopVp,
        bottom: OrbitTokens.SPACE_XL + this.store.safeBottomVp
      })
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Center)

      Button({ type: ButtonType.Circle, stateEffect: true }) {
        SymbolGlyph($r('sys.symbol.xmark'))
          .fontSize(16)
          .fontColor([this.store.palette.iconPrimary])
      }
      .width(OrbitTokens.HIT_COMPACT)
      .height(OrbitTokens.HIT_COMPACT)
      .padding(0)
      .margin({
        top: OrbitTokens.SPACE_MD + this.store.safeTopVp,
        right: OrbitTokens.SPACE_LG + this.store.safeRightVp
      })
      .backgroundColor(this.store.palette.overlay)
      .accessibilityText($r('app.string.action_close'))
      .onClick(() => {
        this.onClose();
      })
    }
    .width('100%')
    .height('100%')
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

  private effectivePresentationId(): number {
    return this.capturedPresentationId > 0 ? this.capturedPresentationId : this.presentationId;
  }

  build() {
    Column() {
      if (this.route === null) {
        Column() {
          Text('')
            .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary))
        }
        .width('100%')
        .height('100%')
      } else if (this.route.kind === 'host_settings') {
        OrbitSettingsRoot({
          initialDestination: this.route.initialPath ?? '',
          initialHostId: this.route.hostId ?? ''
        })
      } else if (this.route.kind === 'global_search') {
        GlobalSearchSheet()
      } else if (this.route.kind === 'archived') {
        ArchivedSessionsSheet()
      } else if (this.route.kind === 'export_transcript') {
        ExportTranscriptSheet()
      } else if (this.route.kind === 'directory_browser') {
        DirectoryBrowserSheet()
      } else if (this.route.kind === 'work_picker') {
        ContextPickerSheet()
      } else if (this.route.kind === 'pa_briefing') {
        PersonalAgentBriefingPanel({
          embedded: false,
          onClose: () => {
            this.store.closeBriefingSheet();
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.route.kind === 'worktree_handoff') {
        WorktreeHandoffSheet({
          hostId: this.route.hostId ?? '',
          workspaceId: this.route.workspaceId ?? '',
          sourceAgentId: this.route.agentId ?? '',
          cwd: this.route.cwd ?? '',
          title: this.route.title ?? '',
          onClose: () => {
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.route.kind === 'workspace_scripts') {
        WorkspaceScriptsSheet({
          hostId: this.route.hostId ?? '',
          workspaceId: this.route.workspaceId ?? '',
          title: this.route.title ?? '',
          onClose: () => {
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.route.kind === 'create_workspace_v2') {
        CreateWorkspaceV2Sheet({
          hostId: this.route.hostId ?? '',
          sourceCwd: this.route.cwd ?? '',
          projectTitle: this.route.title ?? '',
          onClose: () => {
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.route.kind === 'rename_workspace') {
        RenameWorkspaceSheet({
          hostId: this.route.hostId ?? '',
          workspaceId: this.route.workspaceId ?? '',
          initialTitle: this.route.title ?? '',
          onClose: () => {
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else if (this.route.kind === 'image_viewer') {
        OrbitImageViewerContent({
          imageUri: this.route.imageUri ?? '',
          imageLabel: this.route.imageLabel ?? '',
          onClose: () => {
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      } else {
        OrbitWebviewHost({
          title: this.route.title ?? (this.route.lightboxContentKind === 'math' ? 'Formula' : 'Diagram'),
          kind: this.route.lightboxContentKind ?? 'diagram',
          htmlContent: this.route.lightboxHtml ?? '',
          diagramSvg: this.route.diagramSvg ?? '',
          sourceText: this.route.diagramSource ?? '',
          onClose: () => {
            const id = this.presentationId > 0 ? this.presentationId : this.effectivePresentationId();
            this.onClose(id);
          }
        })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.drawer)
    .expandSafeArea(
      [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
      [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END]
    )
  }
}
