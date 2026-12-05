import { webview } from '@kit.ArkWeb';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { OrbitTokens, orbitTextMeta, orbitTextMono } from '../../theme/OrbitTokens';
import { OrbitHeaderIconButton } from '../common/OrbitCommonControls';
import {
  buildDiagramLightboxHtml,
  buildMathLightboxHtml,
  extractMathMlFromLightboxHtml
} from './OrbitLightboxHtml';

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

  @Local private sourceCopied: boolean = false;
  @Local private copySymbolTrigger: number = 0;
  private readonly store: OrbitHarmonyStore = orbitRuntime();
  private readonly webCtrl: webview.WebviewController = new webview.WebviewController();
  private attached: boolean = false;
  private lastLoadedHtml: string = '';
  private copyResetTimerId: number = -1;

  @Computed
  get hasRenderableHtml(): boolean {
    return this.diagramSvg.length > 0 || this.htmlContent.length > 0;
  }

  @Computed
  get effectiveHtml(): string {
    const isDark: boolean = this.store.palette.isDark;
    if (this.diagramSvg.length > 0) {
      return buildDiagramLightboxHtml(this.diagramSvg, isDark);
    }
    if (this.kind === 'math' && this.sourceText.length > 0 && this.htmlContent.length > 0) {
      return buildMathLightboxHtml(
        this.sourceText,
        extractMathMlFromLightboxHtml(this.htmlContent),
        isDark
      );
    }
    if (this.htmlContent.length > 0) {
      return this.htmlContent;
    }
    return '';
  }

  @Monitor('effectiveHtml')
  onContentChanged(_mon: IMonitor): void {
    this.loadLatestHtml();
  }

  aboutToDisappear(): void {
    this.attached = false;
    this.lastLoadedHtml = '';
    this.clearCopyResetTimer();
  }

  private clearCopyResetTimer(): void {
    if (this.copyResetTimerId !== -1) {
      clearTimeout(this.copyResetTimerId);
      this.copyResetTimerId = -1;
    }
  }

  private handleCopySource(): void {
    if (this.sourceText.length === 0) {
      return;
    }
    this.store.copyToClipboard(this.sourceText);
    this.sourceCopied = true;
    this.copySymbolTrigger += 1;
    this.clearCopyResetTimer();
    this.copyResetTimerId = setTimeout((): void => {
      this.sourceCopied = false;
      this.copySymbolTrigger += 1;
      this.copyResetTimerId = -1;
    }, 1600);
  }

  private resolvedTitle(): ResourceStr {
    if (this.title.length > 0 && !(this.kind === 'math' && this.title === 'Formula')) {
      return this.title;
    }
    return this.kind === 'math'
      ? $r('app.string.math_block_label')
      : $r('app.string.diagram_block_label');
  }

  private loadLatestHtml(): void {
    const html: string = this.effectiveHtml;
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
      Row({ space: OrbitTokens.HEADER_BUTTON_GAP }) {
        Column({ space: OrbitTokens.SPACE_MICRO }) {
          Text(this.resolvedTitle())
            .attributeModifier(orbitTextMono(this.store.palette.fgPrimary, FontWeight.Medium))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(
            this.kind === 'math'
              ? $r('app.string.lightbox_pinch_zoom_math')
              : $r('app.string.lightbox_pinch_zoom_diagram')
          )
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        if (this.sourceText.length > 0) {
          OrbitHeaderIconButton({
            symbol: this.sourceCopied
              ? $r('sys.symbol.checkmark')
              : $r('sys.symbol.plus_square_on_square'),
            iconSize: OrbitTokens.HEADER_SYMBOL_SIZE,
            iconWeight: this.sourceCopied ? FontWeight.Medium : FontWeight.Normal,
            iconColor: this.sourceCopied
              ? this.store.palette.statusDirect
              : this.store.palette.iconPrimary,
            symbolTrigger: this.copySymbolTrigger,
            accessibilityLabel: this.kind === 'math'
              ? $r('app.string.action_copy')
              : $r('app.string.diagram_copy_source_a11y'),
            buttonSize: OrbitTokens.HIT_COMPACT,
            showFallbackBorder: false,
            onAction: (): void => {
              this.handleCopySource();
            }
          })
        }

        OrbitHeaderIconButton({
          symbol: $r('sys.symbol.xmark'),
          iconSize: OrbitTokens.HEADER_SYMBOL_SIZE,
          iconWeight: FontWeight.Normal,
          iconColor: this.store.palette.iconPrimary,
          accessibilityLabel: $r('app.string.action_close'),
          buttonSize: OrbitTokens.HIT_COMPACT,
          showFallbackBorder: false,
          onAction: (): void => {
            this.onClose();
          }
        })
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_LG + this.store.safeLeftVp,
        right: OrbitTokens.SPACE_MD + this.store.safeRightVp,
        top: OrbitTokens.SPACE_SM + this.store.safeTopVp,
        bottom: OrbitTokens.SPACE_SM
      })
      .alignItems(VerticalAlign.Center)

      Divider()
        .strokeWidth(OrbitTokens.HAIRLINE)
        .color(this.store.palette.hairline)
        .width('100%')

      if (this.hasRenderableHtml) {
        Web({ src: '', controller: this.webCtrl })
          .javaScriptAccess(false)
          .zoomAccess(true)
          .backgroundColor(Color.Transparent)
          .layoutWeight(1)
          .width('100%')
          .onControllerAttached((): void => {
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
            .padding({
              left: OrbitTokens.SPACE_LG + this.store.safeLeftVp,
              right: OrbitTokens.SPACE_LG + this.store.safeRightVp,
              top: OrbitTokens.SPACE_LG,
              bottom: OrbitTokens.SPACE_LG + this.store.safeBottomVp
            })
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
