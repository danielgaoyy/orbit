import {
  HighlightedLineDto,
  RenderDiagramViewDto
} from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  OrbitTokens,
  orbitButtonMeta,
  orbitTextMeta,
  orbitTextMono
} from '../../theme/OrbitTokens';
import { OrbitCopyIconButton } from '../common/OrbitCommonControls';
import { OrbitDiagramSvgCache } from './DiagramSvgCache';
import { CodeHighlightBox } from './RichMarkdownView';

/**
 * Zero-WebView inline diagram renderer.
 * Fetches pre-rendered SVG from core, writes it to `<cacheDir>/diagrams/<sha1>.svg`
 * via the 48-entry LRU `OrbitDiagramSvgCache`, and renders with native `Image('file://...')`.
 *
 * Architectural invariant (§8.2 P5 / `apps/harmony/AGENTS.md`):
 * NEVER instantiates ArkWeb (`<Web>`) inside `List` / `Repeat` conversation items.
 * Tapping the diagram opens the globally unique lazy Lightbox host (`OrbitWebviewHost`)
 * with `javaScriptAccess(false)`.
 */
@ComponentV2
export struct DiagramBlockView {
  @Param diagramKind: string = 'mermaid';
  @Param diagramLanguage: string = '';
  @Param diagramSource: string = '';
  @Param diagramRawCodeLines: string[] = [];
  @Param diagramLines: HighlightedLineDto[] = [];

  @Local renderedView: RenderDiagramViewDto | null = null;
  @Local svgFilePath: string = '';
  @Local renderFailed: boolean = false;
  @Local isLoading: boolean = true;
  @Local viewMode: string = 'diagram'; // 'diagram' | 'code'

  private requestSeq: number = 0;
  private lastInputSignature: string = '';

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  aboutToAppear(): void {
    void this.requestRender(false);
  }

  @Monitor('diagramKind', 'diagramSource', 'store.palette')
  onDiagramInputsChanged(_mon: IMonitor): void {
    void this.requestRender(false);
  }

  private async requestRender(forceRetry: boolean): Promise<void> {
    this.requestSeq += 1;
    const curSeq = this.requestSeq;
    const inputSig = `${this.diagramKind}::${this.diagramSource}`;
    const sourceChanged = inputSig !== this.lastInputSignature;
    this.lastInputSignature = inputSig;
    this.isLoading = true;
    this.renderFailed = false;
    const isDark = this.store.palette.isDark;
    const themeKey = isDark ? 'dark' : 'light';

    if (forceRetry && this.renderedView !== null && this.renderedView.svg !== null) {
      OrbitDiagramSvgCache.getInstance().invalidateEntry(this.renderedView.svg, themeKey);
    }

    const view = await this.store.renderDiagram(
      this.diagramKind,
      this.diagramSource,
      isDark
    );
    if (curSeq !== this.requestSeq) {
      return;
    }
    this.renderedView = view;
    if (
      view !== null &&
      view.error === null &&
      view.svg !== null &&
      view.svg.trim().length > 0
    ) {
      const path = await OrbitDiagramSvgCache.getInstance().getOrWriteSvgFileAsync(
        view.svg,
        themeKey
      );
      if (curSeq !== this.requestSeq) {
        return;
      }
      if (path !== null && path.length > 0) {
        this.svgFilePath = path;
        this.renderFailed = false;
        if (forceRetry || sourceChanged) {
          this.viewMode = 'diagram';
        }
      } else {
        this.svgFilePath = '';
        this.renderFailed = true;
        this.viewMode = 'code';
      }
    } else {
      this.svgFilePath = '';
      this.renderFailed = true;
      this.viewMode = 'code';
    }
    this.isLoading = false;
  }

  @Computed
  get kindBaseTitle(): string {
    if (this.diagramKind === 'graphviz') {
      return 'Graphviz';
    }
    if (this.diagramKind === 'svg') {
      return 'SVG';
    }
    return 'Mermaid';
  }

  @Computed
  get headerLabel(): string {
    const typeLabel = this.renderedView?.diagram_type_label ?? '';
    if (typeLabel.length > 0 && typeLabel !== this.kindBaseTitle) {
      return `${this.kindBaseTitle} · ${typeLabel}`;
    }
    return this.kindBaseTitle;
  }

  @Computed
  get hasRenderableImage(): boolean {
    return (
      !this.renderFailed &&
      this.svgFilePath.length > 0 &&
      this.renderedView !== null &&
      this.renderedView.error === null &&
      this.renderedView.svg !== null &&
      this.renderedView.svg.length > 0
    );
  }

  @Computed
  get previewSnippet(): string {
    const lines = this.diagramSource.split('\n');
    const kept: string[] = [];
    for (let i = 0; i < lines.length && kept.length < 4; i++) {
      const trimmed = lines[i].trim();
      if (trimmed.length > 0) {
        kept.push(trimmed);
      }
    }
    return kept.join('\n');
  }

  @Computed
  get inlineCardHeightVp(): number {
    if (this.renderedView === null || this.renderedView.height <= 0 || this.renderedView.width <= 0) {
      return 180;
    }
    const ratio = this.renderedView.width / Math.max(1, this.renderedView.height);
    const est = Math.round(320 / Math.max(0.45, Math.min(2.8, ratio)));
    return Math.max(130, Math.min(400, est));
  }

  private openLightbox(): void {
    const svg = this.renderedView?.svg ?? '';
    if (svg.length === 0) {
      return;
    }
    this.store.openDiagramViewerModal(
      this.diagramKind,
      this.diagramLanguage,
      this.diagramSource,
      svg,
      this.headerLabel
    );
  }

  build() {
    Column() {
      Row({ space: OrbitTokens.SPACE_XS }) {
        SymbolGlyph($r('sys.symbol.code'))
          .fontSize(14)
          .fontColor([this.store.palette.iconSecondary])

        Text(this.headerLabel)
          .attributeModifier(orbitTextMono(this.store.palette.fgMuted, FontWeight.Medium))
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)

        if (this.hasRenderableImage) {
          Row({ space: OrbitTokens.SPACE_MICRO }) {
            Button($r('app.string.diagram_tab_preview'), { type: ButtonType.Normal, stateEffect: true })
              .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_SM })
              .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
              .fontSize(OrbitTokens.FONT_META)
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .fontColor(
                this.viewMode === 'diagram'
                  ? this.store.palette.fgPrimary
                  : this.store.palette.fgMuted
              )
              .backgroundColor(
                this.viewMode === 'diagram' ? this.store.palette.elevated : Color.Transparent
              )
              .borderRadius(6)
              .accessibilityText($r('app.string.diagram_tab_preview'))
              .onClick(() => {
                this.store.triggerHapticPreset('selection');
                this.viewMode = 'diagram';
              })

            Button($r('app.string.diagram_tab_code'), { type: ButtonType.Normal, stateEffect: true })
              .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_SM })
              .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
              .fontSize(OrbitTokens.FONT_META)
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .fontColor(
                this.viewMode === 'code'
                  ? this.store.palette.fgPrimary
                  : this.store.palette.fgMuted
              )
              .backgroundColor(
                this.viewMode === 'code' ? this.store.palette.elevated : Color.Transparent
              )
              .borderRadius(6)
              .accessibilityText($r('app.string.diagram_tab_code'))
              .onClick(() => {
                this.store.triggerHapticPreset('selection');
                this.viewMode = 'code';
              })
          }
          .padding(OrbitTokens.SPACE_MICRO)
          .borderRadius(8)
          .backgroundColor(this.store.palette.subtleSurface)

          Button({ type: ButtonType.Normal, stateEffect: true }) {
            SymbolGlyph($r('sys.symbol.arrow_up_left_and_arrow_down_right'))
              .fontSize(14)
              .fontColor([this.store.palette.iconSecondary])
          }
          .width(OrbitTokens.HIT_COMPACT)
          .height(OrbitTokens.HIT_COMPACT)
          .backgroundColor(Color.Transparent)
          .accessibilityText($r('app.string.diagram_expand_a11y'))
          .onClick(() => {
            this.openLightbox();
          })
        } else if (!this.isLoading) {
          Button('Render', { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(
              orbitButtonMeta(this.store.palette.accentPrimary, this.store.palette.accentPrimarySoft)
            )
            .constraintSize({ minHeight: OrbitTokens.CONTROL_PILL_SM })
            .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
            .onClick(() => {
              void this.requestRender(true);
              this.store.triggerHapticPreset('selection');
            })
        }

        OrbitCopyIconButton({
          content: this.diagramSource,
          accessibilityLabel: $r('app.string.diagram_copy_source_a11y'),
          buttonSize: OrbitTokens.HIT_COMPACT
        })
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_XS })
      .alignItems(VerticalAlign.Center)
      .border({
        width: { bottom: OrbitTokens.HAIRLINE },
        color: this.store.palette.hairline
      })

      if (this.viewMode === 'diagram' && this.hasRenderableImage) {
        Column({ space: OrbitTokens.SPACE_XS }) {
          Image(`file://${this.svgFilePath}`)
            .width('100%')
            .height(this.inlineCardHeightVp)
            .objectFit(ImageFit.Contain)
            .draggable(false)
            .padding(OrbitTokens.SPACE_SM)
            .onError(() => {
              this.renderFailed = true;
              this.viewMode = 'code';
            })
        }
        .width('100%')
        .padding(OrbitTokens.SPACE_SM)
        .alignItems(HorizontalAlign.Center)
        .onClick(() => {
          this.openLightbox();
        })
      } else if (this.isLoading && this.viewMode === 'diagram') {
        Row({ space: OrbitTokens.SPACE_SM }) {
          LoadingProgress()
            .width(18)
            .height(18)
            .color(this.store.palette.accentPrimary)
          Text($r('app.string.diagram_rendering', this.kindBaseTitle))
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
        }
        .width('100%')
        .constraintSize({ minHeight: 88 })
        .justifyContent(FlexAlign.Center)
      } else {
        Column({ space: OrbitTokens.SPACE_XS }) {
          if (this.renderFailed) {
            Row({ space: OrbitTokens.SPACE_SM }) {
              Text($r('app.string.diagram_preview_unavailable'))
                .attributeModifier(orbitTextMeta(this.store.palette.statusWarning, FontWeight.Medium))
                .layoutWeight(1)
              Button('Retry', { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonMeta(this.store.palette.fgPrimary, this.store.palette.subtleSurface)
                )
                .height(OrbitTokens.CONTROL_PILL_SM)
                .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD })
                .onClick(() => {
                  void this.requestRender(true);
                })
            }
            .width('100%')
            .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM, top: OrbitTokens.SPACE_XS })
            .alignItems(VerticalAlign.Center)
          }
          CodeHighlightBox({
            language: this.diagramLanguage,
            rawCode: this.diagramSource,
            rawCodeLines: this.diagramRawCodeLines,
            lines: this.diagramLines
          })
        }
        .width('100%')
        .padding(OrbitTokens.SPACE_XS)
      }
    }
    .width('100%')
    .backgroundColor(this.store.palette.code)
    .borderRadius(OrbitTokens.RADIUS_MD)
    .border({
      width: OrbitTokens.HAIRLINE,
      color: this.store.palette.hairline
    })
    .clip(true)
  }
}
