import { webview } from '@kit.ArkWeb';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitTokens, orbitTextMeta, orbitTextMono } from '../../theme/OrbitTokens';
import { OrbitCopyIconButton, OrbitIcon } from '../common/OrbitCommonControls';
import { buildDiagramLightboxHtml, buildMathLightboxHtml } from './OrbitLightboxHtml';

export { buildDiagramLightboxHtml, buildMathLightboxHtml };

/**
 * Sole lazy WebView Lightbox content component in the HarmonyOS app.
 * Mounted ONLY inside `OrbitModalContentRouter`'s unified `diagram_viewer` full-screen Lightbox
 * route (coordinated by `OrbitShellStore` with immutable `presentationId`) so scrolling lists
 * retain zero `<Web>` instances and there is never a parallel secondary `bindSheet`.
 */
@ComponentV2
export struct OrbitWebviewHost {
  @Param title: string = '';
  @Param kind: 'diagram' | 'math' = 'diagram';
  @Param htmlContent: string = '';
  @Param diagramSvg: string = '';
  @Param sourceText: string = '';
  @Event onClose: () => void = () => {};

  @Local private store: OrbitHarmonyStore = orbitRuntime();
  private webCtrl: webview.WebviewController = new webview.WebviewController();
  private attached: boolean = false;
  private lastLoadedHtml: string = '';

  @Monitor('htmlContent', 'diagramSvg', 'kind', 'store.palette', 'store.themeMode', 'store.systemIsDark')
  onContentChanged(_mon: IMonitor): void {
    this.loadLatestHtml();
  }

  private resolveEffectiveHtml(): string {
    const isDark = this.store.palette.isDark;
    if (this.diagramSvg.length > 0) {
      return buildDiagramLightboxHtml(this.diagramSvg, isDark);
    }
    if (this.kind === 'math' && this.sourceText.length > 0 && this.htmlContent.length > 0) {
      const match = /<div class="math">([\s\S]*?)<\/div>/.exec(this.htmlContent);
      return buildMathLightboxHtml(this.sourceText, match !== null ? match[1] : '', isDark);
    }
    if (this.htmlContent.length > 0) {
      return this.htmlContent;
    }
    return '';
  }

  private loadLatestHtml(): void {
    const html = this.resolveEffectiveHtml();
    if (!this.attached || html.length === 0 || html === this.lastLoadedHtml) {
      return;
    }
    this.lastLoadedHtml = html;
    try {
      this.webCtrl.loadData(html, 'text/html', 'UTF-8');
    } catch (_err) {
      // Ignore transient lifecycle errors while dismissing the Lightbox
    }
  }

  build() {
    Column({ space: 0 }) {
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
            accessibilityLabel: this.kind === 'math'
              ? $r('app.string.action_copy')
              : $r('app.string.diagram_copy_source_a11y'),
            buttonSize: OrbitTokens.HIT_COMPACT
          })
        }

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          OrbitIcon({
            icon: $r('app.media.ic_lucide_x'),
            iconSize: 16,
            iconColor: this.store.palette.iconPrimary
          })
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(this.store.palette.subtleSurface)
        .accessibilityText($r('app.string.action_close'))
        .onClick(() => {
          this.onClose();
        })
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_LG + this.store.safeLeftVp,
        right: OrbitTokens.SPACE_MD + this.store.safeRightVp,
        top: OrbitTokens.SPACE_SM + this.store.safeTopVp,
        bottom: OrbitTokens.SPACE_SM
      })
      .border({
        width: { bottom: OrbitTokens.HAIRLINE },
        color: this.store.palette.hairline
      })

      if (this.resolveEffectiveHtml().length > 0) {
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
      } else {
        Scroll() {
          Text(this.sourceText)
            .attributeModifier(orbitTextMono(this.store.palette.fgPrimary))
            .copyOption(CopyOptions.LocalDevice)
            .width('100%')
            .padding(OrbitTokens.SPACE_LG)
        }
        .align(Alignment.TopStart)
        .width('100%')
        .layoutWeight(1)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.store.palette.canvas)
    .expandSafeArea(
      [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
      [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END]
    )
  }
}
