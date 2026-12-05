import {
  HighlightedLineDto,
  RenderDiagramViewDto
} from '../../model/OrbitTypes';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  ORBIT_COLOR,
  OrbitInteractiveRowModifier,
  OrbitTokens,
  orbitButtonMeta,
  orbitInteractiveRowBg,
  orbitTextMeta
} from '../../theme/OrbitTokens';
import { OrbitCopyIconButton, OrbitSpinner } from '../common/OrbitCommonControls';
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
interface ResolvedDiagramMemEntry {
  view: RenderDiagramViewDto;
  filePath: string;
}

const DIAGRAM_MEM_CACHE_MAX: number = 48;
const DIAGRAM_HEADER_COMPACT_WIDTH_VP: number = 400;
const diagramMemCache: Map<string, ResolvedDiagramMemEntry> = new Map<string, ResolvedDiagramMemEntry>();
const DIAGRAM_PREVIEW_PRESS_MOD: OrbitInteractiveRowModifier = orbitInteractiveRowBg(
  Color.Transparent,
  ORBIT_COLOR.headerBtnPressed
);

function getDiagramMemCache(key: string): ResolvedDiagramMemEntry | undefined {
  const hit = diagramMemCache.get(key);
  if (hit !== undefined) {
    diagramMemCache.delete(key);
    diagramMemCache.set(key, hit);
  }
  return hit;
}

function putDiagramMemCache(key: string, entry: ResolvedDiagramMemEntry): void {
  if (diagramMemCache.has(key)) {
    diagramMemCache.delete(key);
  } else if (diagramMemCache.size >= DIAGRAM_MEM_CACHE_MAX) {
    const first = diagramMemCache.keys().next();
    if (!first.done) {
      diagramMemCache.delete(first.value);
    }
  }
  diagramMemCache.set(key, entry);
}

/**
 * Evicts oldest resolved diagram entries down to `targetEntries` (intended for memory-pressure hooks
 * matching `OrbitDiagramSvgCache.trimOnMemoryPressure()`).
 */
export function trimDiagramMemCache(targetEntries: number): void {
  const safeTarget = Math.max(0, Math.floor(targetEntries));
  while (diagramMemCache.size > safeTarget) {
    const first = diagramMemCache.keys().next();
    if (first.done) {
      break;
    }
    diagramMemCache.delete(first.value);
  }
}

/** Clears all in-memory resolved diagram SVG entries. */
export function clearDiagramMemCache(): void {
  diagramMemCache.clear();
}

@ComponentV2
export struct DiagramBlockView {
  @Param diagramKind: string = 'mermaid';
  @Param diagramLanguage: string = '';
  @Param diagramSource: string = '';
  @Param diagramRawCodeLines: string[] = [];
  @Param diagramLines: HighlightedLineDto[] = [];
  @Param diagramContentKey: string = '';
  @Param diagramBlockId: string = '';

  @Local renderedView: RenderDiagramViewDto | null = null;
  @Local svgFilePath: string = '';
  @Local renderFailed: boolean = false;
  @Local isLoading: boolean = true;
  @Local viewMode: string = 'diagram'; // 'diagram' | 'code'
  @Local showCodeLineNumbers: boolean = true;
  @Local isNarrowHeader: boolean = false;

  private requestSeq: number = 0;
  private lastInputSignature: string = '';
  private errorRetryMemKey: string = '';

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  aboutToAppear(): void {
    void this.requestRender(false);
  }

  aboutToDisappear(): void {
    this.requestSeq += 1;
  }

  @Monitor('diagramKind', 'diagramSource', 'diagramContentKey', 'store.palette')
  onDiagramInputsChanged(_mon: IMonitor): void {
    void this.requestRender(false);
  }

  private buildMemKey(isDark: boolean): string {
    const themeKey = isDark ? 'dark' : 'light';
    const keyBody = this.diagramContentKey.length > 0 ? this.diagramContentKey : this.diagramSource;
    return `${this.diagramKind}|${themeKey}|${keyBody}`;
  }

  private handleImageLoadError(): void {
    const memKey = this.buildMemKey(this.store.palette.isDark);
    diagramMemCache.delete(memKey);
    if (this.errorRetryMemKey !== memKey) {
      this.errorRetryMemKey = memKey;
      void this.requestRender(true);
      return;
    }
    this.svgFilePath = '';
    this.renderFailed = true;
    this.viewMode = 'code';
  }

  private async requestRender(forceRetry: boolean): Promise<void> {
    this.requestSeq += 1;
    const curSeq = this.requestSeq;
    const isDark = this.store.palette.isDark;
    const themeKey = isDark ? 'dark' : 'light';
    const memKey = this.buildMemKey(isDark);
    const inputSig = `${this.diagramKind}::${this.diagramSource}`;
    const sourceChanged = inputSig !== this.lastInputSignature;
    this.lastInputSignature = inputSig;
    if (sourceChanged) {
      this.errorRetryMemKey = '';
      this.showCodeLineNumbers = true;
    }

    const svgCache = OrbitDiagramSvgCache.getInstance();
    if (!forceRetry) {
      const memHit = getDiagramMemCache(memKey);
      if (memHit !== undefined) {
        const fileStillExists = await svgCache.hasCachedFileAsync(memHit.filePath);
        if (curSeq !== this.requestSeq) {
          return;
        }
        if (fileStillExists) {
          this.renderedView = memHit.view;
          this.svgFilePath = memHit.filePath;
          this.renderFailed = false;
          this.isLoading = false;
          if (sourceChanged) {
            this.viewMode = 'diagram';
          }
          return;
        }
        diagramMemCache.delete(memKey);
        if (
          memHit.view.error === null &&
          memHit.view.svg !== null &&
          memHit.view.svg.trim().length > 0
        ) {
          if (sourceChanged) {
            this.renderedView = null;
            this.svgFilePath = '';
          }
          this.isLoading = true;
          this.renderFailed = false;
          const rewritten = await svgCache.getOrWriteSvgFileAsync(memHit.view.svg, themeKey);
          if (curSeq !== this.requestSeq) {
            return;
          }
          if (rewritten !== null && rewritten.length > 0) {
            this.renderedView = memHit.view;
            this.svgFilePath = rewritten;
            this.renderFailed = false;
            this.isLoading = false;
            putDiagramMemCache(memKey, { view: memHit.view, filePath: rewritten });
            if (sourceChanged) {
              this.viewMode = 'diagram';
            }
            return;
          }
        }
      }
    } else {
      diagramMemCache.delete(memKey);
    }

    const prevSvg = (!sourceChanged && this.renderedView !== null) ? this.renderedView.svg : null;
    if (sourceChanged) {
      // Clear stale preview immediately when source changes so Lightbox/Image never flash prior SVG;
      // preserve prior preview strictly during dark/light theme-only swaps.
      this.renderedView = null;
      this.svgFilePath = '';
    }
    this.isLoading = true;
    this.renderFailed = false;

    if (forceRetry && prevSvg !== null) {
      svgCache.invalidateEntry(prevSvg, themeKey);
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
      const path = await svgCache.getOrWriteSvgFileAsync(
        view.svg,
        themeKey
      );
      if (curSeq !== this.requestSeq) {
        return;
      }
      if (path !== null && path.length > 0) {
        this.svgFilePath = path;
        this.renderFailed = false;
        putDiagramMemCache(memKey, { view: view, filePath: path });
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
  get clampedAspectRatio(): number {
    if (this.renderedView === null || this.renderedView.height <= 0 || this.renderedView.width <= 0) {
      return 16 / 9;
    }
    const ratio = this.renderedView.width / Math.max(1, this.renderedView.height);
    return Math.max(0.45, Math.min(2.8, ratio));
  }

  @Computed
  get diagramHeaderSymbol(): Resource {
    const kind = this.diagramKind.trim().toLowerCase();
    if (kind === 'graphviz' || kind === 'dot') {
      return $r('sys.symbol.arrow_triangle_merge');
    }
    if (kind === 'svg') {
      return $r('sys.symbol.picture');
    }
    return $r('sys.symbol.mind_map');
  }

  @Computed
  get effectiveCodeBlockId(): string {
    return this.diagramBlockId.length > 0 ? this.diagramBlockId : this.diagramContentKey;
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

  @Builder
  private renderLineNumberToggleButton() {
    Button({ type: ButtonType.Circle, stateEffect: true }) {
      SymbolGlyph($r('sys.symbol.list_number'))
        .fontSize(16)
        .minFontScale(1)
        .maxFontScale(1)
        .fontColor([
          this.showCodeLineNumbers ? ORBIT_COLOR.fgPrimary : ORBIT_COLOR.fgMuted
        ])
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
    }
    .width(OrbitTokens.HIT_COMPACT)
    .height(OrbitTokens.HIT_COMPACT)
    .padding(0)
    .backgroundColor(this.showCodeLineNumbers ? ORBIT_COLOR.subtleSurface : Color.Transparent)
    .accessibilitySelected(this.showCodeLineNumbers)
    .accessibilityText(
      this.showCodeLineNumbers
        ? $r('app.string.a11y_hide_line_numbers')
        : $r('app.string.a11y_show_line_numbers')
    )
    .onClick((): void => {
      this.showCodeLineNumbers = !this.showCodeLineNumbers;
      this.store.triggerHapticPreset('selection');
    })
  }

  build() {
    Column() {
      Row({ space: OrbitTokens.SPACE_XS }) {
        SymbolGlyph(this.diagramHeaderSymbol)
          .fontSize(15)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([ORBIT_COLOR.iconSecondary])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .accessibilityLevel('no')

        Text(this.headerLabel)
          .fontSize(OrbitTokens.FONT_META)
          .fontFamily(OrbitTokens.FAMILY_MONO)
          .fontWeight(FontWeight.Medium)
          .fontColor(ORBIT_COLOR.fgMuted)
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)

        if (this.hasRenderableImage) {
          Row({ space: OrbitTokens.SPACE_MICRO }) {
            if (this.isNarrowHeader) {
              Button({ type: ButtonType.Normal, stateEffect: true }) {
                SymbolGlyph($r('sys.symbol.eye'))
                  .fontSize(15)
                  .minFontScale(1)
                  .maxFontScale(1)
                  .fontColor([
                    this.viewMode === 'diagram'
                      ? ORBIT_COLOR.fgPrimary
                      : ORBIT_COLOR.fgMuted
                  ])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              }
              .width(OrbitTokens.HIT_COMPACT)
              .height(OrbitTokens.HIT_COMPACT)
              .padding(0)
              .backgroundColor(
                this.viewMode === 'diagram' ? ORBIT_COLOR.elevated : Color.Transparent
              )
              .borderRadius(6)
              .accessibilityText($r('app.string.diagram_tab_preview'))
              .accessibilitySelected(this.viewMode === 'diagram')
              .onClick((): void => {
                this.store.triggerHapticPreset('selection');
                this.viewMode = 'diagram';
              })

              Button({ type: ButtonType.Normal, stateEffect: true }) {
                SymbolGlyph($r('sys.symbol.code'))
                  .fontSize(15)
                  .minFontScale(1)
                  .maxFontScale(1)
                  .fontColor([
                    this.viewMode === 'code'
                      ? ORBIT_COLOR.fgPrimary
                      : ORBIT_COLOR.fgMuted
                  ])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              }
              .width(OrbitTokens.HIT_COMPACT)
              .height(OrbitTokens.HIT_COMPACT)
              .padding(0)
              .backgroundColor(
                this.viewMode === 'code' ? ORBIT_COLOR.elevated : Color.Transparent
              )
              .borderRadius(6)
              .accessibilityText($r('app.string.diagram_tab_code'))
              .accessibilitySelected(this.viewMode === 'code')
              .onClick((): void => {
                this.store.triggerHapticPreset('selection');
                this.viewMode = 'code';
              })
            } else {
              Button($r('app.string.diagram_tab_preview'), { type: ButtonType.Normal, stateEffect: true })
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({
                  left: OrbitTokens.SPACE_SM,
                  right: OrbitTokens.SPACE_SM,
                  top: OrbitTokens.SPACE_XS,
                  bottom: OrbitTokens.SPACE_XS
                })
                .fontSize(OrbitTokens.FONT_META)
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .fontColor(
                  this.viewMode === 'diagram'
                    ? ORBIT_COLOR.fgPrimary
                    : ORBIT_COLOR.fgMuted
                )
                .backgroundColor(
                  this.viewMode === 'diagram' ? ORBIT_COLOR.elevated : Color.Transparent
                )
                .borderRadius(6)
                .accessibilityText($r('app.string.diagram_tab_preview'))
                .accessibilitySelected(this.viewMode === 'diagram')
                .onClick((): void => {
                  this.store.triggerHapticPreset('selection');
                  this.viewMode = 'diagram';
                })

              Button($r('app.string.diagram_tab_code'), { type: ButtonType.Normal, stateEffect: true })
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({
                  left: OrbitTokens.SPACE_SM,
                  right: OrbitTokens.SPACE_SM,
                  top: OrbitTokens.SPACE_XS,
                  bottom: OrbitTokens.SPACE_XS
                })
                .fontSize(OrbitTokens.FONT_META)
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                .fontColor(
                  this.viewMode === 'code'
                    ? ORBIT_COLOR.fgPrimary
                    : ORBIT_COLOR.fgMuted
                )
                .backgroundColor(
                  this.viewMode === 'code' ? ORBIT_COLOR.elevated : Color.Transparent
                )
                .borderRadius(6)
                .accessibilityText($r('app.string.diagram_tab_code'))
                .accessibilitySelected(this.viewMode === 'code')
                .onClick((): void => {
                  this.store.triggerHapticPreset('selection');
                  this.viewMode = 'code';
                })
            }
          }
          .padding(OrbitTokens.SPACE_MICRO)
          .borderRadius(OrbitTokens.RADIUS_SM)
          .backgroundColor(ORBIT_COLOR.subtleSurface)

          if (this.viewMode === 'diagram') {
            Button({ type: ButtonType.Circle, stateEffect: true }) {
              SymbolGlyph($r('sys.symbol.arrow_up_left_and_arrow_down_right'))
                .fontSize(15)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([ORBIT_COLOR.iconSecondary])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            }
            .width(OrbitTokens.HIT_COMPACT)
            .height(OrbitTokens.HIT_COMPACT)
            .padding(0)
            .backgroundColor(Color.Transparent)
            .accessibilityText($r('app.string.diagram_expand_a11y'))
            .onClick((): void => {
              this.store.triggerHapticPreset('selection');
              this.openLightbox();
            })
          } else {
            this.renderLineNumberToggleButton()
          }
        } else if (!this.isLoading) {
          this.renderLineNumberToggleButton()
          if (!this.renderFailed) {
            Button($r('app.string.diagram_render_action'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(
                orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.accentPrimarySoft)
              )
              .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
              .padding({
                left: OrbitTokens.SPACE_MD,
                right: OrbitTokens.SPACE_MD,
                top: OrbitTokens.SPACE_XS,
                bottom: OrbitTokens.SPACE_XS
              })
              .onClick((): void => {
                this.store.triggerHapticPreset('selection');
                void this.requestRender(true);
              })
          }
        }

        OrbitCopyIconButton({
          content: this.diagramSource,
          accessibilityLabel: $r('app.string.diagram_copy_source_a11y'),
          buttonSize: OrbitTokens.HIT_COMPACT
        })
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
      .padding({
        left: OrbitTokens.SPACE_MD,
        right: OrbitTokens.SPACE_XS,
        top: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
      .alignItems(VerticalAlign.Center)
      .border({
        width: { bottom: OrbitTokens.HAIRLINE },
        color: ORBIT_COLOR.hairline
      })

      if (this.viewMode === 'diagram' && this.hasRenderableImage) {
        Column() {
          Image(`file://${this.svgFilePath}`)
            .width('100%')
            .aspectRatio(this.clampedAspectRatio)
            .constraintSize({ minHeight: 130, maxHeight: 400 })
            .objectFit(ImageFit.Contain)
            .draggable(false)
            .onError((): void => {
              this.handleImageLoadError();
            })
        }
        .width('100%')
        .padding(OrbitTokens.SPACE_MD)
        .alignItems(HorizontalAlign.Center)
        .attributeModifier(DIAGRAM_PREVIEW_PRESS_MOD)
        .accessibilityGroup(true)
        .accessibilityText(
          $r(
            'app.string.diagram_ready_summary',
            this.headerLabel,
            this.renderedView?.width ?? 0,
            this.renderedView?.height ?? 0
          )
        )
        .onClick((): void => {
          this.store.triggerHapticPreset('selection');
          this.openLightbox();
        })
      } else if (this.isLoading && this.viewMode === 'diagram') {
        Row({ space: OrbitTokens.SPACE_SM }) {
          OrbitSpinner({
            spinnerSize: 16,
            tone: 'muted'
          })
          Text($r('app.string.diagram_rendering', this.kindBaseTitle))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
        }
        .width('100%')
        .constraintSize({ minHeight: 88 })
        .justifyContent(FlexAlign.Center)
      } else {
        Column() {
          if (this.renderFailed) {
            Row({ space: OrbitTokens.SPACE_SM }) {
              Text($r('app.string.diagram_preview_unavailable'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusWarning, FontWeight.Medium))
                .layoutWeight(1)
              Button($r('app.string.common_retry'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface)
                )
                .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                .padding({
                  left: OrbitTokens.SPACE_MD,
                  right: OrbitTokens.SPACE_MD,
                  top: OrbitTokens.SPACE_XS,
                  bottom: OrbitTokens.SPACE_XS
                })
                .onClick((): void => {
                  this.store.triggerHapticPreset('selection');
                  void this.requestRender(true);
                })
            }
            .width('100%')
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_SM,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .alignItems(VerticalAlign.Center)
            .border({
              width: { bottom: OrbitTokens.HAIRLINE },
              color: ORBIT_COLOR.hairline
            })
          }
          CodeHighlightBox({
            blockId: this.effectiveCodeBlockId,
            language: this.diagramLanguage,
            rawCode: this.diagramSource,
            rawCodeLines: this.diagramRawCodeLines,
            lines: this.diagramLines,
            contentKey: this.diagramContentKey,
            embedded: true,
            showLineNumbersOverride: this.showCodeLineNumbers ? 1 : 0
          })
        }
        .width('100%')
      }
    }
    .width('100%')
    .backgroundColor(ORBIT_COLOR.code)
    .borderRadius(OrbitTokens.RADIUS_MD)
    .border({
      width: OrbitTokens.HAIRLINE,
      color: ORBIT_COLOR.hairline
    })
    .clip(true)
    .onAreaChange((_oldArea: Area, newArea: Area): void => {
      if (typeof newArea.width === 'number' && Number.isFinite(newArea.width) && newArea.width > 0) {
        const narrow = newArea.width < DIAGRAM_HEADER_COMPACT_WIDTH_VP;
        if (narrow !== this.isNarrowHeader) {
          this.isNarrowHeader = narrow;
        }
      }
    })
  }
}
