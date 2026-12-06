import { util } from '@kit.ArkTS';
import { webview } from '@kit.ArkWeb';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { RenderDiagramViewDto } from '../../model/OrbitTypes';
import { OrbitTokens, orbitTextMeta, orbitTextMono } from '../../theme/OrbitTokens';
import { OrbitHeaderIconButton } from '../common/OrbitCommonControls';
import {
  buildDiagramLightboxHtml,
  buildMathLightboxHtml,
  buildTableLightboxHtml,
  extractMathMlFromLightboxHtml
} from './OrbitLightboxHtml';

export { buildDiagramLightboxHtml, buildMathLightboxHtml, buildTableLightboxHtml };

function computeLightboxHtmlKey(html: string, kind: string, isDark: boolean): string {
  const p1: number = 16777619;
  const p2: number = 2246822519;
  let h1: number = 2166136261;
  let h2: number = 374761393;
  for (let i = 0; i < html.length; i++) {
    const ch: number = html.charCodeAt(i);
    h1 = Math.imul((h1 ^ ch) >>> 0, p1) >>> 0;
    h2 = Math.imul((h2 ^ ch) >>> 0, p2) >>> 0;
  }
  return `${kind}|${isDark ? 'd' : 'l'}|${html.length}|${h1.toString(36)}_${h2.toString(36)}`;
}

/**
 * Sole lazy WebView Lightbox content component in the HarmonyOS app.
 * Mounted ONLY inside `OrbitModalContentRouter`'s unified `diagram_viewer` full-screen Lightbox
 * route (coordinated by `OrbitShellStore` with immutable `presentationId`) so scrolling lists
 * retain zero `<Web>` instances and there is never a parallel secondary `bindSheet`.
 */
@ComponentV2
export struct OrbitWebviewHost {
  @Param title: string = '';
  @Param kind: 'diagram' | 'math' | 'table' = 'diagram';
  @Param htmlContent: string = '';
  @Param diagramSvg: string = '';
  @Param diagramKind: string = '';
  @Param sourceText: string = '';
  @Event onClose: () => void = () => {};

  @Local private sourceCopied: boolean = false;
  @Local private copySymbolTrigger: number = 0;
  @Local private themedDiagramSvg: string = '';
  @Local private store: OrbitHarmonyStore = orbitRuntime();
  private readonly webCtrl: webview.WebviewController = new webview.WebviewController();
  private readonly utf8Encoder: util.TextEncoder = new util.TextEncoder();
  private readonly base64Helper: util.Base64Helper = new util.Base64Helper();
  private attached: boolean = false;
  private isAlive: boolean = true;
  private lastLoadedKey: string = '';
  private copyResetTimerId: number = -1;
  private themeRenderSeq: number = 0;
  private initialThemeIsDark: boolean = false;
  private lastObservedIsDark: boolean = false;

  @Computed
  get isTableLightbox(): boolean {
    return this.kind === 'table' || this.diagramKind === 'table';
  }

  @Computed
  get hasRenderableHtml(): boolean {
    return (
      this.themedDiagramSvg.length > 0 ||
      this.diagramSvg.length > 0 ||
      this.htmlContent.length > 0
    );
  }

  @Computed
  get effectiveHtml(): string {
    const isDark: boolean = this.store.palette.isDark;
    const safeBottomVp: number = this.store.safeBottomVp;
    const activeSvg: string = this.themedDiagramSvg.length > 0
      ? this.themedDiagramSvg
      : this.diagramSvg;
    if (activeSvg.length > 0) {
      return buildDiagramLightboxHtml(activeSvg, isDark, safeBottomVp);
    }
    if (this.kind === 'math' && this.sourceText.length > 0 && this.htmlContent.length > 0) {
      return buildMathLightboxHtml(
        this.sourceText,
        extractMathMlFromLightboxHtml(this.htmlContent),
        isDark,
        safeBottomVp
      );
    }
    if (this.htmlContent.length > 0) {
      return this.htmlContent;
    }
    return '';
  }

  aboutToAppear(): void {
    this.isAlive = true;
    const isDark: boolean = this.store.palette.isDark;
    this.initialThemeIsDark = isDark;
    this.lastObservedIsDark = isDark;
  }

  @Monitor('diagramSvg', 'sourceText', 'diagramKind')
  onDiagramInputParamsChanged(_mon: IMonitor): void {
    this.themeRenderSeq += 1;
    this.themedDiagramSvg = '';
    const isDark: boolean = this.store.palette.isDark;
    this.initialThemeIsDark = isDark;
    this.lastObservedIsDark = isDark;
  }

  @Monitor('store.palette')
  onPaletteChanged(_mon: IMonitor): void {
    const isDark: boolean = this.store.palette.isDark;
    if (isDark === this.lastObservedIsDark) {
      return;
    }
    this.lastObservedIsDark = isDark;
    if (
      this.kind !== 'diagram' ||
      this.isTableLightbox ||
      this.sourceText.length === 0 ||
      this.diagramKind.length === 0
    ) {
      return;
    }
    if (isDark === this.initialThemeIsDark && this.diagramSvg.length > 0) {
      this.themeRenderSeq += 1;
      this.themedDiagramSvg = '';
      return;
    }
    void this.refreshThemedDiagramSvg(isDark);
  }

  @Monitor('effectiveHtml')
  onContentChanged(_mon: IMonitor): void {
    this.loadLatestHtml();
  }

  aboutToDisappear(): void {
    this.isAlive = false;
    this.themeRenderSeq += 1;
    this.attached = false;
    this.lastLoadedKey = '';
    this.clearCopyResetTimer();
  }

  private async refreshThemedDiagramSvg(isDark: boolean): Promise<void> {
    this.themeRenderSeq += 1;
    const seq: number = this.themeRenderSeq;
    const kindSnapshot: string = this.diagramKind;
    const sourceSnapshot: string = this.sourceText;
    const view: RenderDiagramViewDto | null = await this.store.renderDiagram(
      kindSnapshot,
      sourceSnapshot,
      isDark
    );
    if (!this.isAlive || seq !== this.themeRenderSeq || this.store.palette.isDark !== isDark) {
      return;
    }
    if (view !== null && view.error === null && view.svg !== null && view.svg.trim().length > 0) {
      this.themedDiagramSvg = view.svg;
    }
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
    if (this.kind === 'math') {
      return $r('app.string.math_block_label');
    }
    if (this.isTableLightbox) {
      return $r('app.string.stage_table_fullscreen');
    }
    return $r('app.string.diagram_block_label');
  }

  private loadLatestHtml(): void {
    const html: string = this.effectiveHtml;
    if (!this.attached || html.length === 0) {
      return;
    }
    const key: string = computeLightboxHtmlKey(html, this.kind, this.store.palette.isDark);
    if (key === this.lastLoadedKey) {
      return;
    }
    try {
      const bytes: Uint8Array = this.utf8Encoder.encodeInto(html);
      const b64: string = this.base64Helper.encodeToStringSync(bytes);
      this.webCtrl.loadData(b64, 'text/html', 'base64');
      this.lastLoadedKey = key;
    } catch (_err) {
      this.lastLoadedKey = '';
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
          if (!this.isTableLightbox) {
            Text(
              this.kind === 'math'
                ? $r('app.string.lightbox_pinch_zoom_math')
                : $r('app.string.lightbox_pinch_zoom_diagram')
            )
              .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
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
            accessibilityLabel: this.kind === 'diagram' && !this.isTableLightbox
              ? $r('app.string.diagram_copy_source_a11y')
              : $r('app.string.action_copy'),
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
          .fileAccess(false)
          .onlineImageAccess(false)
          .domStorageAccess(false)
          .geolocationAccess(false)
          .databaseAccess(false)
          .zoomAccess(true)
          .backgroundColor(Color.Transparent)
          .layoutWeight(1)
          .width('100%')
          .onLoadIntercept((event: OnLoadInterceptEvent): boolean => {
            const url: string = event?.data?.getRequestUrl() ?? '';
            return !(url === 'about:blank' || url.startsWith('data:'));
          })
          .onControllerAttached((): void => {
            this.attached = true;
            this.lastLoadedKey = '';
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
