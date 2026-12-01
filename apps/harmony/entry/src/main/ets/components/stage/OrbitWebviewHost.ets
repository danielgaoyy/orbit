import { webview } from '@kit.ArkWeb';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { OrbitTokens, orbitTextMeta, orbitTextMono } from '../../theme/OrbitTokens';
import { OrbitCopyIconButton } from '../common/OrbitCommonControls';
import { buildDiagramLightboxHtml, buildMathLightboxHtml } from './OrbitLightboxHtml';

export { buildDiagramLightboxHtml, buildMathLightboxHtml };

@ComponentV2
struct OrbitWebviewLightboxContent {
  @Param title: string = '';
  @Param kind: 'diagram' | 'math' = 'diagram';
  @Param htmlContent: string = '';
  @Param sourceText: string = '';
  @Param onClose: () => void = () => {};

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private webCtrl: webview.WebviewController = new webview.WebviewController();
  private attached: boolean = false;
  private lastLoadedHtml: string = '';

  @Monitor('htmlContent')
  onHtmlChanged(_mon: IMonitor): void {
    this.loadLatestHtml();
  }

  private loadLatestHtml(): void {
    if (!this.attached || this.htmlContent.length === 0 || this.htmlContent === this.lastLoadedHtml) {
      return;
    }
    this.lastLoadedHtml = this.htmlContent;
    try {
      this.webCtrl.loadData(this.htmlContent, 'text/html', 'UTF-8');
    } catch (_err) {
      // Ignore lifecycle races when closing sheet
    }
  }

  build() {
    Column() {
      Row({ space: OrbitTokens.SPACE_SM }) {
        Column({ space: 2 }) {
          Text(this.title.length > 0 ? this.title : (this.kind === 'math' ? 'Formula' : 'Diagram'))
            .attributeModifier(orbitTextMono(this.store.palette.fgPrimary, FontWeight.Medium))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.kind === 'math' ? 'Pinch to zoom formula' : 'Pinch to zoom diagram')
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        if (this.sourceText.length > 0) {
          OrbitCopyIconButton({
            content: this.sourceText,
            toastLabel: this.kind === 'math' ? 'Copied LaTeX' : 'Copied diagram source',
            accessibilityLabel: this.kind === 'math' ? 'Copy LaTeX' : 'Copy diagram source',
            buttonSize: OrbitTokens.HIT_COMPACT
          })
        }

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          SymbolGlyph($r('sys.symbol.xmark'))
            .fontSize(16)
            .fontColor([this.store.palette.iconPrimary])
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .backgroundColor(this.store.palette.subtleSurface)
        .accessibilityText('Close Lightbox')
        .onClick(() => {
          this.onClose();
        })
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_LG,
        right: OrbitTokens.SPACE_MD,
        top: OrbitTokens.SPACE_SM,
        bottom: OrbitTokens.SPACE_SM
      })
      .border({
        width: { bottom: OrbitTokens.HAIRLINE },
        color: this.store.palette.hairline
      })

      Web({ src: '', controller: this.webCtrl })
        .javaScriptAccess(false)
        .zoomAccess(true)
        .backgroundColor(Color.Transparent)
        .layoutWeight(1)
        .width('100%')
        .onControllerAttached(() => {
          this.attached = true;
          this.lastLoadedHtml = '';
          this.loadLatestHtml();
        })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.canvas)
  }
}

/**
 * Globally unique lazy WebView Lightbox host mounted once at the workspace root.
 * Instantiates `<Web>` ONLY while the Lightbox sheet is open and tears it down
 * immediately upon dismissal so scrolling lists keep zero `<Web>` instances.
 */
@ComponentV2
export struct OrbitWebviewHost {
  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  @Builder
  private buildLightboxSheet() {
    if (this.store.webviewLightboxVisible) {
      OrbitWebviewLightboxContent({
        title: this.store.webviewLightboxTitle,
        kind: this.store.webviewLightboxKind,
        htmlContent: this.store.webviewLightboxHtml,
        sourceText: this.store.webviewLightboxSource,
        onClose: () => {
          this.store.closeWebviewLightbox();
        }
      })
    }
  }

  build() {
    Column()
      .width('100%')
      .height('100%')
      .hitTestBehavior(HitTestMode.None)
      .bindSheet($$this.store.webviewLightboxVisible, this.buildLightboxSheet(), {
        detents: [SheetSize.LARGE],
        dragBar: true,
        backgroundColor: this.store.palette.canvas,
        onDisappear: () => {
          this.store.closeWebviewLightbox();
        }
      })
  }
}
