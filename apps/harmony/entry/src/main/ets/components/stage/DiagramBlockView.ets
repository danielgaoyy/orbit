import { LengthMetrics } from '@kit.ArkUI';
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
import {
  ORBIT_CLICK_DISTANCE_THRESHOLD_VP,
  guardClickAgainstDrawerSwipe
} from '../shell/DrawerGestureLogic';
import { OrbitDiagramSvgCache } from './DiagramSvgCache';
import { OrbitDecodedOvdl } from '../../model/OrbitBinaryStageDecoder';
import { OrbitOvdlCanvasView } from './OrbitOvdlCanvasView';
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
const DIAGRAM_INPUT_DEBOUNCE_MS: number = 280;
const DIAGRAM_COLD_PLACEHOLDER_MIN_HEIGHT_VP: number = 180;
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
  @Param isStreaming: boolean = false;

  @Local renderedView: RenderDiagramViewDto | null = null;
  @Local ovdlDisplayList: OrbitDecodedOvdl | null = null;
  @Local svgFilePath: string = '';
  @Local renderFailed: boolean = false;
  @Local isLoading: boolean = true;
  @Local isRetrying: boolean = false;
  @Local errorCaptionExpanded: boolean = false;
  @Local viewMode: string = 'diagram'; // 'diagram' | 'code'
  @Local showCodeLineNumbers: boolean = true;
  @Local isNarrowHeader: boolean = false;

  private requestSeq: number = 0;
  private lastInputSignature: string = '';
  private lastRenderedIsDark: boolean | null = null;
  private errorRetryMemKey: string = '';
  private debounceTimerId: number = -1;

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  aboutToAppear(): void {
    if (this.isStreaming) {
      this.enterStreamingCodeMode();
      return;
    }
    if (this.tryHydrateFromMemCacheSync(true)) {
      return;
    }
    void this.requestRender(false, false);
  }

  aboutToRecycle(): void {
    this.requestSeq += 1;
    this.clearDebounceTimer();
  }

  aboutToReuse(): void {
    this.clearDebounceTimer();
    this.lastInputSignature = '';
    this.lastRenderedIsDark = null;
    this.errorRetryMemKey = '';
    this.isRetrying = false;
    this.errorCaptionExpanded = false;
    this.showCodeLineNumbers = true;
    if (this.isStreaming) {
      this.enterStreamingCodeMode();
      return;
    }
    if (this.tryHydrateFromMemCacheSync(true)) {
      return;
    }
    this.renderedView = null;
    this.ovdlDisplayList = null;
    this.svgFilePath = '';
    this.renderFailed = false;
    this.isLoading = true;
    this.viewMode = 'diagram';
    void this.requestRender(false, false);
  }

  aboutToDisappear(): void {
    this.requestSeq += 1;
    this.clearDebounceTimer();
  }

  @Monitor('diagramKind', 'diagramSource', 'diagramContentKey', 'isStreaming', 'store.palette')
  onDiagramInputsChanged(_mon: IMonitor): void {
    if (this.isStreaming) {
      this.enterStreamingCodeMode();
      return;
    }
    const inputSig: string = this.buildInputSignature();
    const isDark: boolean = this.store.palette.isDark;
    if (
      this.hasRenderableImage &&
      inputSig === this.lastInputSignature &&
      this.lastRenderedIsDark === isDark
    ) {
      return;
    }
    const sourceChanged: boolean =
      this.lastInputSignature.length > 0 && inputSig !== this.lastInputSignature;
    if (sourceChanged) {
      this.clearDebounceTimer();
      this.requestSeq += 1;
      if (this.tryHydrateFromMemCacheSync(true)) {
        return;
      }
      // Clear stale OVDL/SVG from a previous agent/source immediately so it never lingers across switches.
      this.renderedView = null;
      this.ovdlDisplayList = null;
      this.svgFilePath = '';
      this.renderFailed = false;
      this.errorCaptionExpanded = false;
      this.lastInputSignature = '';
      this.lastRenderedIsDark = null;
      this.scheduleDebouncedRender(false);
      return;
    }
    this.scheduleDebouncedRender(true);
  }

  private clearDebounceTimer(): void {
    if (this.debounceTimerId !== -1) {
      clearTimeout(this.debounceTimerId);
      this.debounceTimerId = -1;
    }
  }

  private enterStreamingCodeMode(): void {
    this.clearDebounceTimer();
    this.requestSeq += 1;
    this.lastInputSignature = '';
    this.lastRenderedIsDark = null;
    this.renderedView = null;
    this.ovdlDisplayList = null;
    this.svgFilePath = '';
    this.isLoading = false;
    this.isRetrying = false;
    this.renderFailed = false;
    this.errorCaptionExpanded = false;
    this.viewMode = 'code';
  }

  private scheduleDebouncedRender(preservePriorPreview: boolean = true): void {
    this.clearDebounceTimer();
    this.debounceTimerId = setTimeout((): void => {
      this.debounceTimerId = -1;
      if (this.isStreaming) {
        this.enterStreamingCodeMode();
        return;
      }
      void this.requestRender(false, preservePriorPreview);
    }, DIAGRAM_INPUT_DEBOUNCE_MS);
  }

  private buildInputSignature(): string {
    return `${this.diagramKind}::${this.diagramSource}`;
  }

  private buildMemKey(isDark: boolean): string {
    const themeKey = isDark ? 'dark' : 'light';
    const keyBody = this.diagramContentKey.length > 0 ? this.diagramContentKey : this.diagramSource;
    return `${this.diagramKind}|${themeKey}|${keyBody}`;
  }

  private tryHydrateFromMemCacheSync(resetViewMode: boolean): boolean {
    const isDark: boolean = this.store.palette.isDark;
    const memKey: string = this.buildMemKey(isDark);
    const memHit: ResolvedDiagramMemEntry | undefined = getDiagramMemCache(memKey);
    if (memHit === undefined || memHit.filePath.length === 0) {
      return false;
    }
    if (!OrbitDiagramSvgCache.getInstance().isTrackedCachedPath(memHit.filePath)) {
      diagramMemCache.delete(memKey);
      return false;
    }
    this.renderedView = memHit.view;
    this.ovdlDisplayList = null;
    this.svgFilePath = memHit.filePath;
    this.isLoading = false;
    this.isRetrying = false;
    this.renderFailed = false;
    this.errorCaptionExpanded = false;
    this.lastInputSignature = this.buildInputSignature();
    this.lastRenderedIsDark = isDark;
    if (resetViewMode) {
      this.viewMode = 'diagram';
    }
    return true;
  }

  private handleImageLoadError(): void {
    const memKey = this.buildMemKey(this.store.palette.isDark);
    diagramMemCache.delete(memKey);
    if (this.errorRetryMemKey !== memKey) {
      this.errorRetryMemKey = memKey;
      void this.requestRender(true, false);
      return;
    }
    this.svgFilePath = '';
    this.renderFailed = true;
    this.isRetrying = false;
    this.viewMode = 'code';
  }

  private async requestRender(
    forceRetry: boolean,
    preservePriorPreview: boolean = false
  ): Promise<void> {
    if (this.isStreaming) {
      this.enterStreamingCodeMode();
      return;
    }
    this.clearDebounceTimer();
    this.requestSeq += 1;
    const curSeq = this.requestSeq;
    const isDark = this.store.palette.isDark;
    const themeKey = isDark ? 'dark' : 'light';
    const memKey = this.buildMemKey(isDark);
    const inputSig = this.buildInputSignature();
    const sourceChanged = inputSig !== this.lastInputSignature;
    this.lastInputSignature = inputSig;
    if (sourceChanged) {
      this.errorRetryMemKey = '';
      this.showCodeLineNumbers = true;
      this.errorCaptionExpanded = false;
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
          this.ovdlDisplayList = null;
          this.svgFilePath = memHit.filePath;
          this.lastRenderedIsDark = isDark;
          this.renderFailed = false;
          this.isLoading = false;
          this.isRetrying = false;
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
          if (sourceChanged && !preservePriorPreview) {
            this.renderedView = null;
            this.ovdlDisplayList = null;
            this.svgFilePath = '';
          }
          this.isLoading = true;
          this.isRetrying = false;
          this.renderFailed = false;
          const rewritten = await svgCache.getOrWriteSvgFileAsync(memHit.view.svg, themeKey);
          if (curSeq !== this.requestSeq) {
            return;
          }
          if (rewritten !== null && rewritten.length > 0) {
            this.renderedView = memHit.view;
            this.ovdlDisplayList = null;
            this.svgFilePath = rewritten;
            this.lastRenderedIsDark = isDark;
            this.renderFailed = false;
            this.isLoading = false;
            this.isRetrying = false;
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
    const retryingFromCode: boolean = forceRetry && this.viewMode === 'code';
    if (sourceChanged && !preservePriorPreview) {
      // Clear stale preview on initial mount or recycled row swap so Image/Lightbox never flash
      // another row's SVG; preserve prior preview during idle debounced edits & theme swaps.
      this.renderedView = null;
      this.ovdlDisplayList = null;
      this.svgFilePath = '';
    }
    this.isLoading = true;
    this.isRetrying = retryingFromCode;
    if (!retryingFromCode) {
      this.renderFailed = false;
    }

    if (forceRetry && prevSvg !== null) {
      svgCache.invalidateEntry(prevSvg, themeKey);
    }

    // Fast path (Native v3): Zero-JSON, zero-disk-IO `OVDL` v1 Canvas 2D vector compilation.
    const compiledOvdl = await this.store.compileDiagramOvdl(
      this.diagramKind,
      this.diagramSource,
      isDark,
      forceRetry
    );
    if (curSeq !== this.requestSeq) {
      return;
    }
    if (compiledOvdl !== null && compiledOvdl.commands.length > 0) {
      this.ovdlDisplayList = compiledOvdl;
      this.renderedView = null;
      this.svgFilePath = '';
      this.lastRenderedIsDark = isDark;
      this.renderFailed = false;
      this.errorCaptionExpanded = false;
      if (forceRetry || sourceChanged) {
        this.viewMode = 'diagram';
      }
      this.isLoading = false;
      this.isRetrying = false;
      return;
    }

    const view = await this.store.renderDiagram(
      this.diagramKind,
      this.diagramSource,
      isDark,
      forceRetry
    );
    if (curSeq !== this.requestSeq) {
      return;
    }
    this.ovdlDisplayList = null;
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
      this.renderedView = view;
      this.lastRenderedIsDark = isDark;
      if (path !== null && path.length > 0) {
        this.svgFilePath = path;
        this.renderFailed = false;
        this.errorCaptionExpanded = false;
        putDiagramMemCache(memKey, { view: view, filePath: path });
        if (forceRetry || sourceChanged) {
          this.viewMode = 'diagram';
        }
      } else {
        // Valid SVG exists in memory (e.g. > 2 MiB bypassed disk cache): fall back to code view
        // while keeping `renderedView.svg` so the user can still open fullscreen Lightbox.
        this.svgFilePath = '';
        this.renderFailed = true;
        this.viewMode = 'code';
      }
    } else {
      this.renderedView = view;
      this.lastRenderedIsDark = isDark;
      this.svgFilePath = '';
      this.renderFailed = true;
      this.viewMode = 'code';
    }
    this.isLoading = false;
    this.isRetrying = false;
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
  get hasInMemorySvg(): boolean {
    return (
      this.renderedView !== null &&
      this.renderedView.error === null &&
      this.renderedView.svg !== null &&
      this.renderedView.svg.trim().length > 0
    );
  }

  @Computed
  get errorDetailText(): string {
    const err = this.renderedView?.error;
    if (err === null || err === undefined) {
      return '';
    }
    return err.trim();
  }

  @Computed
  get hasRenderableImage(): boolean {
    if (!this.renderFailed && this.ovdlDisplayList !== null && this.ovdlDisplayList.commands.length > 0) {
      return true;
    }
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
    if (this.ovdlDisplayList !== null && this.ovdlDisplayList.heightPt > 0 && this.ovdlDisplayList.widthPt > 0) {
      const ovdlRatio = this.ovdlDisplayList.widthPt / Math.max(1, this.ovdlDisplayList.heightPt);
      return Math.max(0.45, Math.min(2.8, ovdlRatio));
    }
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
    const existingSvg = this.renderedView?.svg ?? '';
    if (existingSvg.length > 0) {
      this.store.openDiagramViewerModal(
        this.diagramKind,
        this.diagramLanguage,
        this.diagramSource,
        existingSvg,
        this.headerLabel
      );
      return;
    }
    const seqAtTap = this.requestSeq;
    const isDarkAtTap = this.store.palette.isDark;
    const kindAtTap = this.diagramKind;
    const langAtTap = this.diagramLanguage;
    const sourceAtTap = this.diagramSource;
    const labelAtTap = this.headerLabel;
    void this.store
      .renderDiagram(kindAtTap, sourceAtTap, isDarkAtTap, false)
      .then((view: RenderDiagramViewDto | null): void => {
        if (seqAtTap !== this.requestSeq) {
          return;
        }
        const svg = view?.svg ?? '';
        if (svg.length > 0) {
          this.renderedView = view;
          this.store.openDiagramViewerModal(
            kindAtTap,
            langAtTap,
            sourceAtTap,
            svg,
            labelAtTap
          );
        }
      });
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
      guardClickAgainstDrawerSwipe((): void => {
        this.showCodeLineNumbers = !this.showCodeLineNumbers;
        this.store.triggerHapticPreset('selection');
      });
    }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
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
                guardClickAgainstDrawerSwipe((): void => {
                  this.store.triggerHapticPreset('selection');
                  this.viewMode = 'diagram';
                });
              }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)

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
                guardClickAgainstDrawerSwipe((): void => {
                  this.store.triggerHapticPreset('selection');
                  this.viewMode = 'code';
                });
              }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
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
                  guardClickAgainstDrawerSwipe((): void => {
                    this.store.triggerHapticPreset('selection');
                    this.viewMode = 'diagram';
                  });
                }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)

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
                  guardClickAgainstDrawerSwipe((): void => {
                    this.store.triggerHapticPreset('selection');
                    this.viewMode = 'code';
                  });
                }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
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
              guardClickAgainstDrawerSwipe((): void => {
                this.openLightbox();
              });
            }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
          } else {
            this.renderLineNumberToggleButton()
          }
        } else if (!this.isLoading || this.viewMode === 'code') {
          this.renderLineNumberToggleButton()
          if (!this.isStreaming && !this.isLoading && !this.renderFailed) {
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
                guardClickAgainstDrawerSwipe((): void => {
                  this.store.triggerHapticPreset('selection');
                  void this.requestRender(true, true);
                });
              }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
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
          if (this.ovdlDisplayList !== null) {
            Column() {
              OrbitOvdlCanvasView({ displayList: this.ovdlDisplayList })
            }
            .width('100%')
            .aspectRatio(this.clampedAspectRatio)
            .constraintSize({ minHeight: 130, maxHeight: 400 })
          } else {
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
            Math.round(this.ovdlDisplayList?.widthPt ?? this.renderedView?.width ?? 0),
            Math.round(this.ovdlDisplayList?.heightPt ?? this.renderedView?.height ?? 0)
          )
        )
        .onClick((): void => {
          guardClickAgainstDrawerSwipe((): void => {
            this.openLightbox();
          });
        }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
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
        .constraintSize({ minHeight: DIAGRAM_COLD_PLACEHOLDER_MIN_HEIGHT_VP })
        .justifyContent(FlexAlign.Center)
      } else {
        Column() {
          if (!this.isStreaming && (this.renderFailed || this.isRetrying)) {
            Column({ space: OrbitTokens.SPACE_XS }) {
              Row({ space: OrbitTokens.SPACE_SM }) {
                Column({ space: OrbitTokens.SPACE_MICRO }) {
                  Text($r('app.string.diagram_preview_unavailable'))
                    .attributeModifier(orbitTextMeta(ORBIT_COLOR.statusWarning, FontWeight.Medium))
                  if (this.errorDetailText.length > 0) {
                    Text(this.errorDetailText)
                      .fontSize(OrbitTokens.FONT_META)
                      .fontFamily(OrbitTokens.FAMILY_MONO)
                      .fontColor(ORBIT_COLOR.fgMuted)
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                      .maxLines(this.errorCaptionExpanded ? 8 : 1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .onClick((): void => {
                        guardClickAgainstDrawerSwipe((): void => {
                          this.errorCaptionExpanded = !this.errorCaptionExpanded;
                        });
                      }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
                  }
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)

                if (this.isRetrying) {
                  Row({ space: OrbitTokens.SPACE_XS }) {
                    OrbitSpinner({
                      spinnerSize: 14,
                      tone: 'muted'
                    })
                    Text($r('app.string.diagram_retrying'))
                      .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                      .maxLines(1)
                  }
                  .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
                  .padding({
                    left: OrbitTokens.SPACE_SM,
                    right: OrbitTokens.SPACE_SM
                  })
                  .alignItems(VerticalAlign.Center)
                } else if (!this.hasInMemorySvg) {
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
                      guardClickAgainstDrawerSwipe((): void => {
                        this.store.triggerHapticPreset('selection');
                        void this.requestRender(true, true);
                      });
                    }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
                }
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)

              if (this.hasInMemorySvg) {
                Flex({
                  wrap: FlexWrap.Wrap,
                  alignItems: ItemAlign.Center,
                  space: {
                    main: LengthMetrics.vp(OrbitTokens.SPACE_SM),
                    cross: LengthMetrics.vp(OrbitTokens.SPACE_XS)
                  }
                }) {
                  Button(
                    $r('app.string.diagram_open_lightbox_hint'),
                    { type: ButtonType.Capsule, stateEffect: true }
                  )
                    .attributeModifier(
                      orbitButtonMeta(ORBIT_COLOR.accentPrimary, ORBIT_COLOR.accentPrimarySoft)
                    )
                    .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                    .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: '100%' })
                    .padding({
                      left: OrbitTokens.SPACE_MD,
                      right: OrbitTokens.SPACE_MD,
                      top: OrbitTokens.SPACE_XS,
                      bottom: OrbitTokens.SPACE_XS
                    })
                    .onClick((): void => {
                      guardClickAgainstDrawerSwipe((): void => {
                        this.openLightbox();
                      });
                    }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)

                  if (!this.isRetrying) {
                    Button($r('app.string.common_retry'), { type: ButtonType.Capsule, stateEffect: true })
                      .attributeModifier(
                        orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface)
                      )
                      .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                      .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT, maxWidth: '100%' })
                      .padding({
                        left: OrbitTokens.SPACE_MD,
                        right: OrbitTokens.SPACE_MD,
                        top: OrbitTokens.SPACE_XS,
                        bottom: OrbitTokens.SPACE_XS
                      })
                      .onClick((): void => {
                        guardClickAgainstDrawerSwipe((): void => {
                          this.store.triggerHapticPreset('selection');
                          void this.requestRender(true, true);
                        });
                      }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
                  }
                }
                .width('100%')
              }
            }
            .width('100%')
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_SM,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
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
            isStreaming: this.isStreaming,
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
