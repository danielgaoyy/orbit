import { common } from '@kit.AbilityKit';
import { LengthMetrics, MeasureOptions, UIContext } from '@kit.ArkUI';
import {
  HighlightedLineDto,
  HighlightedTokenDto,
  InlineSpanDto,
  RichBlockDto,
  inferMediaModalityFromPath,
  resolveScopedCwd
} from '../../model/OrbitTypes';
import {
  OrbitInlineSpanModel,
  OrbitRichBlockModel,
  OrbitTableRowModel,
  RenderedQuoteRangeMapping,
  deriveRichBlockKey,
  extractQuotedSourceText,
  resolveInlineMathCapsulePiece
} from '../../model/viewmodels/OrbitStageModels';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { orbitRuntime } from '../../model/OrbitRuntime';
import { openExternalLinkSmart } from '../../model/OrbitDeviceBridge';
import { parseStageLinkTarget, resolveStageFileLinkPath } from './StageLinkLogic';
import {
  ORBIT_COLOR,
  OrbitTokens,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitGlyph } from '../../theme/OrbitSymbolFont';
import { OrbitCopyIconButton, OrbitIcon } from '../common/OrbitCommonControls';
import {
  ORBIT_CLICK_DISTANCE_THRESHOLD_VP,
  guardClickAgainstDrawerSwipe,
  handleOrbitHorizontalDidScroll,
  handleOrbitHorizontalScrollTouch,
  handleOrbitHorizontalWillScroll
} from '../shell/DrawerGestureLogic';
import { DiagramBlockView } from './DiagramBlockView';
import {
  InlineDefaultColorKind,
  buildOrGetCodeStyledString,
  buildOrGetInlineStyledString,
  computeCodeContentFingerprint,
  stripInlineCodePadding
} from './OrbitStyledTextCache';

import {
  EMPTY_HEADER_SPANS,
  EMPTY_INLINE_SPANS,
  TABLE_CELL_CHROME_VP,
  TABLE_CELL_HPAD_VP,
  TABLE_FALLBACK_VIEWPORT_WIDTH_VP,
  TABLE_MIN_COL_WIDTH_VP,
  TableCellCandidate,
  TableColumnMetrics,
  TableRowScore,
  buildBodyCellCandidate,
  buildHeaderCellCandidate,
  clearStageHostContext,
  clearTableMetricsFallbackCache,
  computeInitialTableViewportWidthVp,
  dispatchCachedMarkdownLink,
  dispatchCachedMathLightbox,
  extractRichHeaderSpans,
  hashTableHeaderSpanKey,
  hashTableSpanKey,
  headerCellHasRichFormatting,
  isInlineMathDto,
  isInlineMathModel,
  joinInlineSpanModelTexts,
  measureTableCellContentVp,
  openStageMarkdownLink,
  packTableColumnMetrics,
  recordStageHostContext,
  resolveAdaptiveTableColumnWidths,
  resolveClampedTableFontScale,
  resolveHeadingFontSize,
  resolveHeadingFontWeight,
  resolveHeadingLineHeight,
  resolveInlineMathDtoDisplayText,
  resolveInlineMathModelCapsuleText,
  scoreBodyCellForRanking,
  resolveInlineMathModelDisplayText,
  stripSyntheticInlinePadding,
  tableMetricsFallbackCache,
  unpackTableColumnMetrics,
  writeFallbackTableMetricsCache
} from './RichMarkdownTableLayout';
import { CodeHighlightBox } from './RichMarkdownCodeBlock';
import { OrbitInlineMediaCard, OrbitMathBlockCard } from './RichMarkdownMediaBlock';

export {
  CodeHighlightBox,
  OrbitInlineMediaCard,
  OrbitMathBlockCard,
  TableColumnMetrics,
  clearStageHostContext,
  clearTableMetricsFallbackCache,
  extractRichHeaderSpans,
  resolveAdaptiveTableColumnWidths
};

const QUOTE_MENU_ID: string = 'orbit_quote';
const QUOTE_MENU_ITEM_ID: TextMenuItemId = TextMenuItemId.of(QUOTE_MENU_ID);
const QUOTE_TEXT_MENU_ITEM: TextMenuItem = {
  content: $r('app.string.action_quote'),
  id: QUOTE_MENU_ITEM_ID
};

function alignmentToTextAlign(align: string): TextAlign {
  if (align === 'right') {
    return TextAlign.End;
  }
  if (align === 'center') {
    return TextAlign.Center;
  }
  return TextAlign.Start;
}

function alignmentToFlexAlign(align: string): FlexAlign {
  if (align === 'right') {
    return FlexAlign.End;
  }
  if (align === 'center') {
    return FlexAlign.Center;
  }
  return FlexAlign.Start;
}

function resolveBlockTopMargin(blocks: OrbitRichBlockModel[], index: number): number {
  if (index <= 0 || index >= blocks.length) {
    return 0;
  }
  const blk = blocks[index];
  const prev = blocks[index - 1];
  if (blk.kind === 'heading') {
    return blk.level <= 2 ? OrbitTokens.SPACE_LG : OrbitTokens.SPACE_MD;
  }
  if (blk.kind === 'list_item') {
    return prev.kind === 'list_item' ? 6 : OrbitTokens.SPACE_SM;
  }
  if (blk.kind === 'paragraph') {
    return prev.kind === 'heading' ? OrbitTokens.SPACE_SM : OrbitTokens.SPACE_MD;
  }
  return OrbitTokens.SPACE_MD;
}

function resolveInlineColor(kind: InlineDefaultColorKind): ResourceColor {
  if (kind === 'secondary') {
    return ORBIT_COLOR.fgSecondary;
  }
  if (kind === 'muted') {
    return ORBIT_COLOR.fgMuted;
  }
  return ORBIT_COLOR.fgPrimary;
}

/**
 * Ultra-fast 1-node `Repeat`-recyclable text component for plain single-span paragraphs, headings,
 * blockquotes, and list items (zero `ForEach`, zero `Span`, zero `StyledString` overhead).
 */
@ComponentV2
export struct OrbitPlainQuotableText {
  @Param text: string = '';
  @Param colorKind: InlineDefaultColorKind = 'primary';
  @Param headingLevel: number = 0;
  @Param turnIndex: number = -1;

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly textController: TextController = new TextController();

  private readonly quoteEditMenu: EditMenuOptions = {
    onCreateMenu: (menuItems: Array<TextMenuItem>): Array<TextMenuItem> => {
      const out: Array<TextMenuItem> = [];
      for (let i = 0; i < menuItems.length; i++) {
        out.push(menuItems[i]);
      }
      if (this.turnIndex >= 0) {
        out.push(QUOTE_TEXT_MENU_ITEM);
      }
      return out;
    },
    onMenuItemClick: (menuItem: TextMenuItem, textRange: TextRange): boolean => {
      if (this.turnIndex >= 0 && menuItem.id.equals(QUOTE_MENU_ITEM_ID)) {
        const rawStart = textRange.start ?? 0;
        const rawEnd = textRange.end ?? 0;
        const s = Math.max(0, Math.min(rawStart, rawEnd));
        const e = Math.min(this.text.length, Math.max(rawStart, rawEnd));
        const selected = (e > s ? this.text.substring(s, e) : this.text).trim();
        if (selected.length > 0) {
          this.store.quoteAssistantReplyIntoComposer(selected, this.turnIndex);
        }
        try {
          this.textController.closeSelectionMenu();
        } catch (_err) {
          // Ignore when controller is detached.
        }
        return true;
      }
      return false;
    }
  };

  build() {
    Text(this.text, { controller: this.textController })
      .width('100%')
      .fontSize(resolveHeadingFontSize(this.headingLevel))
      .fontWeight(resolveHeadingFontWeight(this.headingLevel))
      .fontColor(resolveInlineColor(this.colorKind))
      .lineHeight(`${resolveHeadingLineHeight(this.headingLevel)}fp`)
      .letterSpacing(this.headingLevel === 1 ? -0.2 : (this.headingLevel === 2 ? -0.15 : 0.15))
      .wordBreak(WordBreak.BREAK_WORD)
      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
      .copyOption(CopyOptions.LocalDevice)
      .editMenuOptions(this.quoteEditMenu)
  }
}

/**
 * `Repeat`-recyclable single-node `StyledString` rich inline Markdown text block.
 * Renders bold, italic, strikethrough, inline code pills, links, and math capsules inside
 * ONE `Text` node (zero `ForEach` / zero `Span` node explosion) with full Quote menu support.
 */
@ComponentV2
export struct OrbitQuotableSpanText {
  @Param rowKey: string = '';
  @Param spans: OrbitInlineSpanModel[] = [];
  @Param contentKey: string = '';
  @Param blockVersion: number = 0;
  @Param renderedPlainText: string = '';
  @Param quoteMappings: RenderedQuoteRangeMapping[] = [];
  @Param colorKind: InlineDefaultColorKind = 'primary';
  @Param headingLevel: number = 0;
  @Param turnIndex: number = -1;
  @Param hostId: string = '';
  @Param cwd: string = '';
  @Param baseFilePath: string = '';
  @Param isStreaming: boolean = false;

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly textController: TextController = new TextController();
  private lastAppliedSig: string = '';
  private isTextAttached: boolean = false;

  private readonly quoteEditMenu: EditMenuOptions = {
    onCreateMenu: (menuItems: Array<TextMenuItem>): Array<TextMenuItem> => {
      const out: Array<TextMenuItem> = [];
      for (let i = 0; i < menuItems.length; i++) {
        out.push(menuItems[i]);
      }
      if (this.turnIndex >= 0) {
        out.push(QUOTE_TEXT_MENU_ITEM);
      }
      return out;
    },
    onMenuItemClick: (menuItem: TextMenuItem, textRange: TextRange): boolean => {
      if (menuItem.id.equals(TextMenuItemId.COPY)) {
        const rawStart = textRange.start ?? 0;
        const rawEnd = textRange.end ?? 0;
        const s = Math.max(0, Math.min(rawStart, rawEnd));
        const e = Math.min(this.renderedPlainText.length, Math.max(rawStart, rawEnd));
        if (e > s) {
          const cleanSlice = stripSyntheticInlinePadding(this.renderedPlainText.substring(s, e));
          if (cleanSlice.length > 0) {
            this.store.copyToClipboard(cleanSlice);
            try {
              this.textController.closeSelectionMenu();
            } catch (_err) {
              // Ignore when controller is detached.
            }
            return true;
          }
        }
        return false;
      }
      if (this.turnIndex >= 0 && menuItem.id.equals(QUOTE_MENU_ITEM_ID)) {
        const rawStart = textRange.start ?? 0;
        const rawEnd = textRange.end ?? 0;
        const selected = stripSyntheticInlinePadding(
          extractQuotedSourceText(
            this.renderedPlainText,
            this.quoteMappings,
            rawStart,
            rawEnd
          )
        ).trim();
        if (selected.length > 0) {
          this.store.quoteAssistantReplyIntoComposer(selected, this.turnIndex);
        }
        try {
          this.textController.closeSelectionMenu();
        } catch (_err) {
          // Ignore when controller is detached.
        }
        return true;
      }
      return false;
    }
  };

  aboutToAppear(): void {
    try {
      recordStageHostContext(this.getUIContext());
    } catch (_err) {
      // Ignore if detached.
    }
  }

  @Monitor(
    'rowKey',
    'contentKey',
    'blockVersion',
    'spans',
    'renderedPlainText',
    'headingLevel',
    'colorKind',
    'hostId',
    'cwd',
    'baseFilePath',
    'store.palette'
  )
  onRichTextInputsChanged(_mon: IMonitor): void {
    if (this.isTextAttached) {
      this.applyStyledString(false);
    }
  }

  aboutToRecycle(): void {
    this.isTextAttached = false;
    this.lastAppliedSig = '';
  }

  aboutToReuse(): void {
    try {
      recordStageHostContext(this.getUIContext());
    } catch (_err) {
      // Ignore if detached.
    }
    this.isTextAttached = true;
    this.applyStyledString(true);
  }

  private applyStyledString(force: boolean): void {
    const isDark = this.store.palette.isDark;
    const scopeHostId = this.hostId;
    const scopeCwd = this.cwd;
    const scopeBaseFilePath = this.baseFilePath;
    const sig = `${this.rowKey}|${this.contentKey}|v${this.blockVersion}|h${this.headingLevel}|${this.colorKind}|${isDark ? 1 : 0}|${this.spans.length}|${this.renderedPlainText.length}|${scopeHostId}|${scopeCwd}|${scopeBaseFilePath}`;
    if (!force && sig === this.lastAppliedSig) {
      return;
    }
    const interactiveScopeKey = `${scopeHostId}\u0000${scopeCwd}\u0000${scopeBaseFilePath}`;
    const styled = buildOrGetInlineStyledString(
      this.contentKey,
      this.spans,
      this.headingLevel,
      isDark,
      this.colorKind,
      (href: string): void => {
        dispatchCachedMarkdownLink(href, scopeHostId, scopeCwd, scopeBaseFilePath);
      },
      dispatchCachedMathLightbox,
      !this.isStreaming,
      interactiveScopeKey
    );
    try {
      this.textController.setStyledString(styled);
      this.lastAppliedSig = sig;
    } catch (_err) {
      // Clear sig so `Text.onAppear` reliably retries once controller attaches.
      this.lastAppliedSig = '';
    }
  }

  build() {
    Text(undefined, { controller: this.textController })
      .width('100%')
      .letterSpacing(this.headingLevel === 1 ? -0.2 : (this.headingLevel === 2 ? -0.15 : 0.15))
      .wordBreak(WordBreak.BREAK_WORD)
      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
      .copyOption(CopyOptions.LocalDevice)
      .editMenuOptions(this.quoteEditMenu)
      .onAppear(() => {
        try {
          recordStageHostContext(this.getUIContext());
        } catch (_err) {
          // Ignore if detached.
        }
        this.isTextAttached = true;
        this.applyStyledString(false);
      })
      .onDisAppear(() => {
        this.isTextAttached = false;
        this.lastAppliedSig = '';
      })
  }
}

@ComponentV2
struct MarkdownTableRowView {
  @Param @Require rowModel: OrbitTableRowModel;
  @Param rowIndex: number = 0;
  @Param totalRows: number = 0;
  @Param colIndices: number[] = [];
  @Param colWidths: number[] = [];
  @Param alignments: string[] = [];
  @Param hostId: string = '';
  @Param cwd: string = '';
  @Param baseFilePath: string = '';

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  private colAlignAt(cIdx: number): string {
    return cIdx < this.alignments.length ? this.alignments[cIdx] : 'left';
  }

  private cellSpansAt(cIdx: number): InlineSpanDto[] {
    return cIdx < this.rowModel.cellSpans.length ? this.rowModel.cellSpans[cIdx] : EMPTY_INLINE_SPANS;
  }

  private cellHasRichFormatting(cIdx: number): boolean {
    const spans = this.cellSpansAt(cIdx);
    for (let i = 0; i < spans.length; i++) {
      const sp = spans[i];
      if (
        (sp.link_url !== null && sp.link_url.length > 0) ||
        sp.bold ||
        sp.italic ||
        sp.strikethrough ||
        sp.inline_code ||
        isInlineMathDto(sp)
      ) {
        return true;
      }
    }
    return false;
  }

  build() {
    Row() {
      ForEach(
        this.colIndices,
        (cIdx: number) => {
          Row() {
            if (this.cellHasRichFormatting(cIdx)) {
              Text() {
                ForEach(
                  this.cellSpansAt(cIdx),
                  (sp: InlineSpanDto) => {
                    if (isInlineMathDto(sp)) {
                      if (sp.math_complex === true) {
                        Span(resolveInlineMathCapsulePiece())
                          .fontSize(OrbitTokens.FONT_META)
                          .fontWeight(FontWeight.Medium)
                          .fontColor(ORBIT_COLOR.fgPrimary)
                          .fontFamily(OrbitTokens.FAMILY_MONO)
                          .textBackgroundStyle({ color: ORBIT_COLOR.accentPrimarySoft, radius: 4 })
                          .onClick((): void => {
                            guardClickAgainstDrawerSwipe((): void => {
                              this.store.openMathLightbox(
                                sp.text,
                                sp.math_ml ?? '',
                                this.store.palette.isDark
                              );
                            });
                          })
                      } else if (sp.math_ml !== undefined && sp.math_ml !== null && sp.math_ml.length > 0) {
                        Span(resolveInlineMathDtoDisplayText(sp))
                          .fontSize(OrbitTokens.FONT_META)
                          .fontWeight(sp.bold ? FontWeight.Bold : FontWeight.Normal)
                          .fontStyle(FontStyle.Italic)
                          .fontColor(sp.strikethrough ? ORBIT_COLOR.fgMuted : ORBIT_COLOR.fgPrimary)
                          .fontFamily(OrbitTokens.FAMILY_MONO)
                          .decoration({
                            type: sp.strikethrough ? TextDecorationType.LineThrough : TextDecorationType.None,
                            color: sp.strikethrough ? ORBIT_COLOR.fgMuted : Color.Transparent
                          })
                          .onClick((): void => {
                            guardClickAgainstDrawerSwipe((): void => {
                              this.store.openMathLightbox(
                                sp.text,
                                sp.math_ml ?? '',
                                this.store.palette.isDark
                              );
                            });
                          })
                      } else {
                        Span(resolveInlineMathDtoDisplayText(sp))
                          .fontSize(OrbitTokens.FONT_META)
                          .fontWeight(sp.bold ? FontWeight.Bold : FontWeight.Normal)
                          .fontStyle(FontStyle.Italic)
                          .fontColor(sp.strikethrough ? ORBIT_COLOR.fgMuted : ORBIT_COLOR.fgPrimary)
                          .fontFamily(OrbitTokens.FAMILY_MONO)
                          .decoration({
                            type: sp.strikethrough ? TextDecorationType.LineThrough : TextDecorationType.None,
                            color: sp.strikethrough ? ORBIT_COLOR.fgMuted : Color.Transparent
                          })
                      }
                    } else if (sp.link_url !== null && sp.link_url.length > 0) {
                      Span(sp.inline_code ? `\u202F${sp.text}\u202F` : sp.text)
                        .fontSize(OrbitTokens.FONT_META)
                        .fontWeight(sp.bold ? FontWeight.Bold : FontWeight.Medium)
                        .fontStyle(sp.italic ? FontStyle.Italic : FontStyle.Normal)
                        .fontColor(sp.strikethrough ? ORBIT_COLOR.fgMuted : ORBIT_COLOR.fgPrimary)
                        .fontFamily(sp.inline_code ? OrbitTokens.FAMILY_MONO : undefined)
                        .textBackgroundStyle({
                          color: sp.inline_code ? ORBIT_COLOR.subtleSurface : Color.Transparent,
                          radius: sp.inline_code ? 4 : 0
                        })
                        .decoration({
                          type: sp.strikethrough
                            ? TextDecorationType.LineThrough
                            : TextDecorationType.Underline,
                          color: sp.strikethrough ? ORBIT_COLOR.fgMuted : ORBIT_COLOR.fgPrimary
                        })
                        .onClick((): void => {
                          guardClickAgainstDrawerSwipe((): void => {
                            if (sp.link_url !== null) {
                              openStageMarkdownLink(
                                this.store,
                                this.getUIContext().getHostContext(),
                                sp.link_url,
                                this.hostId,
                                this.cwd,
                                this.baseFilePath
                              );
                            }
                          });
                        })
                    } else {
                      Span(sp.inline_code ? `\u202F${sp.text}\u202F` : sp.text)
                        .fontSize(OrbitTokens.FONT_META)
                        .fontWeight(
                          sp.bold
                            ? FontWeight.Bold
                            : (sp.inline_code ? FontWeight.Medium : FontWeight.Normal)
                        )
                        .fontStyle(sp.italic ? FontStyle.Italic : FontStyle.Normal)
                        .fontColor(sp.strikethrough ? ORBIT_COLOR.fgMuted : ORBIT_COLOR.fgPrimary)
                        .fontFamily(sp.inline_code ? OrbitTokens.FAMILY_MONO : undefined)
                        .textBackgroundStyle({
                          color: sp.inline_code ? ORBIT_COLOR.subtleSurface : Color.Transparent,
                          radius: sp.inline_code ? 4 : 0
                        })
                        .decoration({
                          type: sp.strikethrough ? TextDecorationType.LineThrough : TextDecorationType.None,
                          color: sp.strikethrough ? ORBIT_COLOR.fgMuted : Color.Transparent
                        })
                    }
                  },
                  (sp: InlineSpanDto, sIdx: number): string => hashTableSpanKey(cIdx, sIdx, sp)
                )
              }
              .width('100%')
              .lineHeight(`${OrbitTokens.LINE_HEIGHT_META}fp`)
              .textAlign(alignmentToTextAlign(this.colAlignAt(cIdx)))
              .wordBreak(WordBreak.BREAK_WORD)
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
              .copyOption(CopyOptions.LocalDevice)
            } else {
              Text(cIdx < this.rowModel.cells.length ? this.rowModel.cells[cIdx] : '')
                .width('100%')
                .fontSize(OrbitTokens.FONT_META)
                .fontWeight(FontWeight.Normal)
                .fontColor(ORBIT_COLOR.fgPrimary)
                .lineHeight(`${OrbitTokens.LINE_HEIGHT_META}fp`)
                .textAlign(alignmentToTextAlign(this.colAlignAt(cIdx)))
                .wordBreak(WordBreak.BREAK_WORD)
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                .copyOption(CopyOptions.LocalDevice)
            }
          }
          .width(cIdx < this.colWidths.length ? this.colWidths[cIdx] : 88)
          .padding({
            left: TABLE_CELL_HPAD_VP,
            right: TABLE_CELL_HPAD_VP,
            top: OrbitTokens.SPACE_SM,
            bottom: OrbitTokens.SPACE_SM
          })
          .justifyContent(alignmentToFlexAlign(this.colAlignAt(cIdx)))
          .alignItems(VerticalAlign.Top)
        },
        (cIdx: number): string => `td_${cIdx}`
      )
    }
    .constraintSize({ minWidth: '100%' })
    .alignItems(VerticalAlign.Top)
    .backgroundColor(
      this.rowIndex % 2 === 1 ? $r('app.color.orbit_table_stripe') : ORBIT_COLOR.canvas
    )
    .border({
      width: { bottom: this.rowIndex < this.totalRows - 1 ? OrbitTokens.HAIRLINE : 0 },
      color: ORBIT_COLOR.hairline
    })
  }
}

@ReusableV2
@ComponentV2
export struct MarkdownTableBox {
  @Param blockId: string = '';
  @Param blockModel: OrbitRichBlockModel | null = null;
  @Param headers: string[] = [];
  @Param headerSpans: OrbitInlineSpanModel[][] = [];
  @Param rows: string[][] = [];
  @Param rowModels: OrbitTableRowModel[] = [];
  @Param contentVersion: number = 0;
  @Param alignments: string[] = [];
  @Param hostId: string = '';
  @Param cwd: string = '';
  @Param baseFilePath: string = '';
  @Param inSheet: boolean = false;

  @Local private viewportWidthVp: number = computeInitialTableViewportWidthVp(
    OrbitHarmonyStore.getInstance().windowWidthVp
  );
  @Local private fontScaleFactor: number = 1.0;
  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly tableHScroller: Scroller = new Scroller();

  private resetHorizontalScroll(): void {
    try {
      this.tableHScroller.scrollTo({ xOffset: 0, yOffset: 0 });
    } catch (_err) {
      // Ignore when scroller is detached during recycle.
    }
  }

  private refreshFontScale(): void {
    try {
      const next: number = resolveClampedTableFontScale(this.getUIContext());
      if (Math.abs(next - this.fontScaleFactor) >= 0.05) {
        this.fontScaleFactor = next;
      }
    } catch (_err) {
      // Ignore when detached.
    }
  }

  aboutToAppear(): void {
    if (this.viewportWidthVp <= 0) {
      this.viewportWidthVp = computeInitialTableViewportWidthVp(this.store.windowWidthVp);
    }
    this.refreshFontScale();
  }

  aboutToRecycle(): void {
    this.resetHorizontalScroll();
  }

  aboutToReuse(): void {
    this.resetHorizontalScroll();
    this.refreshFontScale();
  }

  @Monitor('blockId')
  onTableBlockIdChanged(_mon: IMonitor): void {
    this.resetHorizontalScroll();
  }

  @Computed
  get effectiveRowModels(): OrbitTableRowModel[] {
    if (this.contentVersion < 0) {
      return [];
    }
    if (this.rowModels.length > 0) {
      return this.rowModels;
    }
    const out: OrbitTableRowModel[] = [];
    for (let i = 0; i < this.rows.length; i++) {
      const m = new OrbitTableRowModel(`raw_tr_${i}`, this.rows[i]);
      m.version = this.contentVersion;
      out.push(m);
    }
    return out;
  }

  @Computed
  get hasHeaderRow(): boolean {
    return this.headers.length > 0 || this.headerSpans.length > 0;
  }

  @Computed
  get colCount(): number {
    let maxCols = Math.max(this.headers.length, this.headerSpans.length);
    const rows = this.effectiveRowModels;
    for (let i = 0; i < rows.length; i++) {
      if (rows[i].cells.length > maxCols) {
        maxCols = rows[i].cells.length;
      }
    }
    return maxCols;
  }

  @Computed
  get colIndices(): number[] {
    const out: number[] = [];
    for (let i = 0; i < this.colCount; i++) {
      out.push(i);
    }
    return out;
  }

  private headerPlainTextAt(cIdx: number): string {
    if (cIdx < this.headers.length && this.headers[cIdx].length > 0) {
      return this.headers[cIdx];
    }
    if (cIdx < this.headerSpans.length) {
      return joinInlineSpanModelTexts(this.headerSpans[cIdx]);
    }
    return '';
  }

  private headerSpansAt(cIdx: number): OrbitInlineSpanModel[] {
    return cIdx < this.headerSpans.length ? this.headerSpans[cIdx] : [];
  }

  private isHeaderCellRich(cIdx: number): boolean {
    return cIdx < this.headerSpans.length && headerCellHasRichFormatting(this.headerSpans[cIdx]);
  }

  private tryGetMeasureUIContext(): UIContext | null {
    try {
      return this.getUIContext();
    } catch (_err) {
      return null;
    }
  }

  private computeColumnMetrics(
    uiCtx: UIContext | null,
    rows: OrbitTableRowModel[],
    colCount: number,
    headerLen: number,
    clampedScale: number
  ): TableColumnMetrics[] {
    const capScale: number = 1.0 + (clampedScale - 1.0) * 0.5;
    const floorVp: number = Math.round(TABLE_MIN_COL_WIDTH_VP * Math.min(clampedScale, 1.35));
    const shortHeaderLimitVp: number = 92 * capScale;
    const maxHeaderMinVp: number = Math.round(132 * capScale);
    const wrapHeaderFloorVp: number = Math.round(76 * capScale);
    const compactBodyLimitVp: number = 68 * capScale;
    const metrics: TableColumnMetrics[] = [];

    for (let c = 0; c < colCount; c++) {
      let headerVp: number = 0;
      if (c < headerLen) {
        const headerCand: TableCellCandidate = buildHeaderCellCandidate(
          this.headerPlainTextAt(c),
          this.headerSpansAt(c)
        );
        const headerTextVp: number = measureTableCellContentVp(uiCtx, headerCand, clampedScale, true);
        if (headerTextVp > 0) {
          headerVp = headerTextVp + TABLE_CELL_CHROME_VP;
        }
      }

      const scores: TableRowScore[] = [];
      for (let r = 0; r < rows.length; r++) {
        const row: OrbitTableRowModel = rows[r];
        const rawCell: string = c < row.cells.length ? row.cells[c] : '';
        const cellSpans: InlineSpanDto[] = c < row.cellSpans.length ? row.cellSpans[c] : EMPTY_INLINE_SPANS;
        if (rawCell.length === 0 && cellSpans.length === 0) {
          continue;
        }
        const s: number = scoreBodyCellForRanking(rawCell, cellSpans);
        if (s > 0) {
          scores.push({ score: s, rowIndex: r });
        }
      }

      let bodyP85Vp: number = 0;
      let bodyMaxVp: number = 0;
      if (scores.length > 0) {
        scores.sort((a: TableRowScore, b: TableRowScore): number => a.score - b.score);
        const maxRowIdx: number = scores[scores.length - 1].rowIndex;
        const maxRow: OrbitTableRowModel = rows[maxRowIdx];
        const maxCand: TableCellCandidate = buildBodyCellCandidate(
          c < maxRow.cells.length ? maxRow.cells[c] : '',
          c < maxRow.cellSpans.length ? maxRow.cellSpans[c] : EMPTY_INLINE_SPANS
        );
        const maxTextVp: number = measureTableCellContentVp(uiCtx, maxCand, clampedScale, false);
        if (maxTextVp > 0) {
          bodyMaxVp = maxTextVp + TABLE_CELL_CHROME_VP;
        }

        const p85Pos: number = Math.floor((scores.length - 1) * 0.85);
        const p85RowIdx: number = scores[p85Pos].rowIndex;
        if (p85RowIdx === maxRowIdx) {
          bodyP85Vp = bodyMaxVp;
        } else {
          const p85Row: OrbitTableRowModel = rows[p85RowIdx];
          const p85Cand: TableCellCandidate = buildBodyCellCandidate(
            c < p85Row.cells.length ? p85Row.cells[c] : '',
            c < p85Row.cellSpans.length ? p85Row.cellSpans[c] : EMPTY_INLINE_SPANS
          );
          const p85TextVp: number = measureTableCellContentVp(uiCtx, p85Cand, clampedScale, false);
          if (p85TextVp > 0) {
            bodyP85Vp = Math.min(bodyMaxVp > 0 ? bodyMaxVp : p85TextVp + TABLE_CELL_CHROME_VP, p85TextVp + TABLE_CELL_CHROME_VP);
          }
        }
      }

      const maxVp: number = Math.max(floorVp, headerVp, bodyMaxVp);
      let headerMinVp: number = floorVp;
      if (headerVp > 0) {
        if (headerVp <= shortHeaderLimitVp) {
          headerMinVp = headerVp;
        } else {
          headerMinVp = Math.min(
            maxHeaderMinVp,
            Math.max(wrapHeaderFloorVp, Math.ceil(headerVp * 0.56))
          );
        }
      }
      const compactBodyMinVp: number =
        (bodyP85Vp > 0 && bodyP85Vp <= compactBodyLimitVp) ? bodyP85Vp : floorVp;
      const minVp: number = Math.min(maxVp, Math.max(floorVp, headerMinVp, compactBodyMinVp));

      let rawPrefVp: number = maxVp;
      if (scores.length > 2 && bodyP85Vp > 0 && maxVp > bodyP85Vp * 1.35) {
        rawPrefVp = Math.min(maxVp, Math.max(headerVp * 0.65, bodyP85Vp * 1.2));
      }
      const prefVp: number = Math.min(maxVp, Math.max(minVp, Math.ceil(rawPrefVp)));
      metrics.push({ minVp: minVp, prefVp: prefVp, maxVp: maxVp });
    }
    return metrics;
  }

  private resolveOrCacheColumnMetrics(
    rows: OrbitTableRowModel[],
    colCount: number,
    headerLen: number,
    clampedScale: number
  ): TableColumnMetrics[] {
    const uiCtx: UIContext | null = this.tryGetMeasureUIContext();
    const scaleBucket: number = Math.round(clampedScale * 20);
    const hasMeasure: number = uiCtx !== null ? 1 : 0;
    const baseKey: string = `${this.contentVersion}|${scaleBucket}|${hasMeasure}|${colCount}|${headerLen}|${rows.length}`;
    const model: OrbitRichBlockModel | null = this.blockModel;

    if (model !== null) {
      if (model.cachedTableColWidthsKey === baseKey) {
        const cached: TableColumnMetrics[] | null = unpackTableColumnMetrics(
          model.cachedTableNaturalWidths,
          colCount
        );
        if (cached !== null) {
          return cached;
        }
      }
      const computed: TableColumnMetrics[] = this.computeColumnMetrics(
        uiCtx,
        rows,
        colCount,
        headerLen,
        clampedScale
      );
      // Plain non-@Trace fields on OrbitRichBlockModel (cleared in patchFromDto on table mutation).
      model.cachedTableColWidthsKey = baseKey;
      model.cachedTableNaturalWidths = packTableColumnMetrics(computed);
      return computed;
    }

    if (this.blockId.length > 0) {
      const firstH: string = headerLen > 0 ? this.headerPlainTextAt(0) : '';
      const firstCell: string = (rows.length > 0 && rows[0].cells.length > 0) ? rows[0].cells[0] : '';
      const fallbackKey: string = `${this.blockId}|${baseKey}|${firstH.length}|${firstCell.length}`;
      const hit: number[] | undefined = tableMetricsFallbackCache.get(fallbackKey);
      if (hit !== undefined) {
        const cached: TableColumnMetrics[] | null = unpackTableColumnMetrics(hit, colCount);
        if (cached !== null) {
          return cached;
        }
      }
      const computed: TableColumnMetrics[] = this.computeColumnMetrics(
        uiCtx,
        rows,
        colCount,
        headerLen,
        clampedScale
      );
      writeFallbackTableMetricsCache(fallbackKey, packTableColumnMetrics(computed));
      return computed;
    }

    return this.computeColumnMetrics(uiCtx, rows, colCount, headerLen, clampedScale);
  }

  @Computed
  get colWidths(): number[] {
    const colCount: number = this.colCount;
    if (colCount <= 0) {
      return [];
    }
    const rows: OrbitTableRowModel[] = this.effectiveRowModels;
    const headerLen: number = Math.max(this.headers.length, this.headerSpans.length);
    const clampedScale: number = Math.max(1.0, Math.min(2.0, this.fontScaleFactor));
    const metrics: TableColumnMetrics[] = this.resolveOrCacheColumnMetrics(
      rows,
      colCount,
      headerLen,
      clampedScale
    );
    return resolveAdaptiveTableColumnWidths(metrics, this.viewportWidthVp, clampedScale);
  }

  private colAlignAt(cIdx: number): string {
    return cIdx < this.alignments.length ? this.alignments[cIdx] : 'left';
  }

  build() {
    Column() {
      // Place horizontal Scroll directly inside the bordered Column (never inside an auto-height
      // Stack alongside a `height('100%')` sibling, which expands the ListItem to viewport height
      // and leaves large vertical whitespace above & below the table). Use native `fadingEdge`
      // for wide-table horizontal scroll cues with zero extra layout nodes.
      Scroll(this.tableHScroller) {
        Column() {
          if (this.hasHeaderRow) {
            Row() {
              ForEach(
                this.colIndices,
                (cIdx: number) => {
                  Row() {
                    if (this.isHeaderCellRich(cIdx)) {
                      Text() {
                        ForEach(
                          this.headerSpansAt(cIdx),
                          (hSpan: OrbitInlineSpanModel) => {
                            if (isInlineMathModel(hSpan)) {
                              if (hSpan.mathComplex) {
                                Span(resolveInlineMathModelCapsuleText(hSpan))
                                  .fontSize(OrbitTokens.FONT_META)
                                  .fontWeight(FontWeight.Bold)
                                  .fontColor(ORBIT_COLOR.fgPrimary)
                                  .fontFamily(OrbitTokens.FAMILY_MONO)
                                  .textBackgroundStyle({ color: ORBIT_COLOR.accentPrimarySoft, radius: 4 })
                                  .onClick((): void => {
                                    guardClickAgainstDrawerSwipe((): void => {
                                      this.store.openMathLightbox(
                                        hSpan.text,
                                        hSpan.mathMl,
                                        this.store.palette.isDark
                                      );
                                    });
                                  })
                              } else if (hSpan.mathMl.length > 0) {
                                Span(resolveInlineMathModelDisplayText(hSpan))
                                  .fontSize(OrbitTokens.FONT_META)
                                  .fontWeight(FontWeight.Bold)
                                  .fontStyle(FontStyle.Italic)
                                  .fontColor(hSpan.strikethrough ? ORBIT_COLOR.fgMuted : ORBIT_COLOR.fgPrimary)
                                  .fontFamily(OrbitTokens.FAMILY_MONO)
                                  .decoration({
                                    type: hSpan.strikethrough
                                      ? TextDecorationType.LineThrough
                                      : TextDecorationType.None,
                                    color: hSpan.strikethrough ? ORBIT_COLOR.fgMuted : Color.Transparent
                                  })
                                  .onClick((): void => {
                                    guardClickAgainstDrawerSwipe((): void => {
                                      this.store.openMathLightbox(
                                        hSpan.text,
                                        hSpan.mathMl,
                                        this.store.palette.isDark
                                      );
                                    });
                                  })
                              } else {
                                Span(resolveInlineMathModelDisplayText(hSpan))
                                  .fontSize(OrbitTokens.FONT_META)
                                  .fontWeight(FontWeight.Bold)
                                  .fontStyle(FontStyle.Italic)
                                  .fontColor(hSpan.strikethrough ? ORBIT_COLOR.fgMuted : ORBIT_COLOR.fgPrimary)
                                  .fontFamily(OrbitTokens.FAMILY_MONO)
                                  .decoration({
                                    type: hSpan.strikethrough
                                      ? TextDecorationType.LineThrough
                                      : TextDecorationType.None,
                                    color: hSpan.strikethrough ? ORBIT_COLOR.fgMuted : Color.Transparent
                                  })
                              }
                            } else if (hSpan.href.length > 0) {
                              Span(hSpan.inlineCode ? `\u202F${hSpan.text}\u202F` : hSpan.text)
                                .fontSize(OrbitTokens.FONT_META)
                                .fontWeight(FontWeight.Bold)
                                .fontStyle(hSpan.italic ? FontStyle.Italic : FontStyle.Normal)
                                .fontColor(hSpan.strikethrough ? ORBIT_COLOR.fgMuted : ORBIT_COLOR.fgPrimary)
                                .fontFamily(hSpan.inlineCode ? OrbitTokens.FAMILY_MONO : undefined)
                                .textBackgroundStyle({
                                  color: hSpan.inlineCode ? ORBIT_COLOR.canvas : Color.Transparent,
                                  radius: hSpan.inlineCode ? 4 : 0
                                })
                                .decoration({
                                  type: hSpan.strikethrough
                                    ? TextDecorationType.LineThrough
                                    : TextDecorationType.Underline,
                                  color: hSpan.strikethrough ? ORBIT_COLOR.fgMuted : ORBIT_COLOR.fgPrimary
                                })
                                .onClick((): void => {
                                  guardClickAgainstDrawerSwipe((): void => {
                                    openStageMarkdownLink(
                                      this.store,
                                      this.getUIContext().getHostContext(),
                                      hSpan.href,
                                      this.hostId,
                                      this.cwd,
                                      this.baseFilePath
                                    );
                                  });
                                })
                            } else {
                              Span(hSpan.inlineCode ? `\u202F${hSpan.text}\u202F` : hSpan.text)
                                .fontSize(OrbitTokens.FONT_META)
                                .fontWeight(FontWeight.Bold)
                                .fontStyle(hSpan.italic ? FontStyle.Italic : FontStyle.Normal)
                                .fontColor(hSpan.strikethrough ? ORBIT_COLOR.fgMuted : ORBIT_COLOR.fgPrimary)
                                .fontFamily(hSpan.inlineCode ? OrbitTokens.FAMILY_MONO : undefined)
                                .textBackgroundStyle({
                                  color: hSpan.inlineCode ? ORBIT_COLOR.canvas : Color.Transparent,
                                  radius: hSpan.inlineCode ? 4 : 0
                                })
                                .decoration({
                                  type: hSpan.strikethrough
                                    ? TextDecorationType.LineThrough
                                    : TextDecorationType.None,
                                  color: hSpan.strikethrough ? ORBIT_COLOR.fgMuted : Color.Transparent
                                })
                            }
                          },
                          (hSpan: OrbitInlineSpanModel, hsIdx: number): string =>
                            hashTableHeaderSpanKey(cIdx, hsIdx, hSpan)
                        )
                      }
                      .width('100%')
                      .lineHeight(`${OrbitTokens.LINE_HEIGHT_META}fp`)
                      .textAlign(alignmentToTextAlign(this.colAlignAt(cIdx)))
                      .wordBreak(WordBreak.BREAK_WORD)
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                      .copyOption(CopyOptions.LocalDevice)
                    } else {
                      Text(this.headerPlainTextAt(cIdx))
                        .width('100%')
                        .fontSize(OrbitTokens.FONT_META)
                        .fontWeight(FontWeight.Bold)
                        .fontColor(ORBIT_COLOR.fgPrimary)
                        .lineHeight(`${OrbitTokens.LINE_HEIGHT_META}fp`)
                        .textAlign(alignmentToTextAlign(this.colAlignAt(cIdx)))
                        .wordBreak(WordBreak.BREAK_WORD)
                        .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                        .copyOption(CopyOptions.LocalDevice)
                    }
                  }
                  .width(cIdx < this.colWidths.length ? this.colWidths[cIdx] : 88)
                  .padding({
                    left: TABLE_CELL_HPAD_VP,
                    right: TABLE_CELL_HPAD_VP,
                    top: OrbitTokens.SPACE_SM,
                    bottom: OrbitTokens.SPACE_SM
                  })
                  .justifyContent(alignmentToFlexAlign(this.colAlignAt(cIdx)))
                  .alignItems(VerticalAlign.Top)
                },
                (cIdx: number): string => `th_${cIdx}`
              )
            }
            .constraintSize({ minWidth: '100%' })
            .alignItems(VerticalAlign.Top)
            .backgroundColor(ORBIT_COLOR.subtleSurface)
            .border({
              width: { bottom: this.effectiveRowModels.length > 0 ? 1 : 0 },
              color: ORBIT_COLOR.borderDefault
            })
          }

          Column() {
            ForEach(
              this.effectiveRowModels,
              (rowModel: OrbitTableRowModel, rIdx: number) => {
                MarkdownTableRowView({
                  rowModel: rowModel,
                  rowIndex: rIdx,
                  totalRows: this.effectiveRowModels.length,
                  colIndices: this.colIndices,
                  colWidths: this.colWidths,
                  alignments: this.alignments,
                  hostId: this.hostId,
                  cwd: this.cwd,
                  baseFilePath: this.baseFilePath
                })
              },
              (rowModel: OrbitTableRowModel, rIdx: number): string => `${rowModel.rowKey}_${rIdx}`
            )
          }
          .constraintSize({ minWidth: '100%' })
          .alignItems(HorizontalAlign.Start)
        }
        .constraintSize({ minWidth: '100%' })
        .alignItems(HorizontalAlign.Start)
      }
      .align(Alignment.TopStart)
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Auto)
      .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(18) })
      .onAreaChange((_oldArea: Area, newArea: Area): void => {
        if (typeof newArea.width === 'number' && Number.isFinite(newArea.width) && newArea.width > 0) {
          if (Math.abs(newArea.width - this.viewportWidthVp) >= 1) {
            this.viewportWidthVp = newArea.width;
          }
        }
      })
      .onTouch((event: TouchEvent): void => {
        if (!this.inSheet) {
          handleOrbitHorizontalScrollTouch(event, this.tableHScroller);
        }
      })
      .onWillScroll(
        (xOffset: number, _yOffset: number, scrollState: ScrollState, scrollSource: ScrollSource): OffsetResult | void => {
          if (!this.inSheet) {
            return handleOrbitHorizontalWillScroll(xOffset, scrollState, scrollSource, this.tableHScroller);
          }
        }
      )
      .onDidScroll((xOffset: number, _yOffset: number, scrollState: ScrollState): void => {
        if (!this.inSheet) {
          handleOrbitHorizontalDidScroll(xOffset, scrollState);
        }
      })
      .width('100%')
    }
    .width('100%')
    .borderRadius(OrbitTokens.RADIUS_MD)
    .border({
      width: OrbitTokens.HAIRLINE,
      color: ORBIT_COLOR.hairline
    })
    .clip(true)
  }
}

/**
 * 120Hz `Repeat`-recyclable syntax-highlighted code block backed by a single cached `StyledString`
 * + `TextController` (1 `Text` node instead of 1,000+ `Span` nodes in `ForEach`).
 */

@ComponentV2
export struct RichMarkdownView {
  @Param modelBlocks: OrbitRichBlockModel[] = [];
  @Param blocks: RichBlockDto[] = [];
  @Param fallbackText: string = '';
  @Param turnIndex: number = -1;
  @Param hostId: string = '';
  @Param cwd: string = '';
  @Param baseFilePath: string = '';
  @Param isStreaming: boolean = false;
  @Param inSheet: boolean = false;

  @Local private convertedDtoBlocks: OrbitRichBlockModel[] = [];

  aboutToAppear(): void {
    this.rebuildDtoBlocksIfNeeded();
  }

  aboutToReuse(): void {
    this.rebuildDtoBlocksIfNeeded();
  }

  @Monitor('blocks', 'modelBlocks')
  onDtoBlocksChanged(_mon: IMonitor): void {
    this.rebuildDtoBlocksIfNeeded();
  }

  private rebuildDtoBlocksIfNeeded(): void {
    if (this.modelBlocks.length > 0 || this.blocks.length === 0) {
      if (this.convertedDtoBlocks.length > 0) {
        this.convertedDtoBlocks = [];
      }
      return;
    }
    const next: OrbitRichBlockModel[] = [];
    for (let i = 0; i < this.blocks.length; i++) {
      next.push(new OrbitRichBlockModel(deriveRichBlockKey(this.blocks[i], i), this.blocks[i]));
    }
    this.convertedDtoBlocks = next;
  }

  @Computed
  get activeBlocks(): OrbitRichBlockModel[] {
    return this.modelBlocks.length > 0 ? this.modelBlocks : this.convertedDtoBlocks;
  }

  @Builder
  private renderInlineBlockContent(
    blk: OrbitRichBlockModel,
    colorKind: InlineDefaultColorKind,
    headingLevel: number
  ) {
    if (blk.isPlainSingleSpan) {
      OrbitPlainQuotableText({
        text: blk.renderedPlainText,
        colorKind: colorKind,
        headingLevel: headingLevel,
        turnIndex: this.turnIndex
      })
    } else {
      OrbitQuotableSpanText({
        spans: blk.spans,
        contentKey: blk.contentSig,
        blockVersion: blk.blockVersion,
        renderedPlainText: blk.renderedPlainText,
        quoteMappings: blk.renderedQuoteMappings,
        colorKind: colorKind,
        headingLevel: headingLevel,
        turnIndex: this.turnIndex,
        hostId: this.hostId,
        cwd: this.cwd,
        baseFilePath: this.baseFilePath,
        isStreaming: this.isStreaming
      })
    }
  }

  build() {
    Column({ space: 0 }) {
      if (this.activeBlocks.length > 0) {
        ForEach(
          this.activeBlocks,
          (blk: OrbitRichBlockModel, idx: number) => {
            if (blk.kind === 'heading') {
              Column() {
                this.renderInlineBlockContent(blk, 'primary', blk.level > 0 ? blk.level : 2)
              }
              .width('100%')
              .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx) })
            } else if (blk.kind === 'paragraph') {
              Column() {
                this.renderInlineBlockContent(blk, 'primary', 0)
              }
              .width('100%')
              .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx) })
            } else if (blk.kind === 'list_item') {
              if (blk.checked !== null) {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  Stack({ alignContent: Alignment.Center }) {
                    // Zero-width prose-line spacer keeps the checkbox vertically centered against
                    // the first line of text at every font scale (1.0x–2.0x) without fixed top-margin drift.
                    Text(' ') // i18n-ignore
                      .fontSize(OrbitTokens.FONT_BODY)
                      .lineHeight(OrbitTokens.LINE_HEIGHT_PROSE)
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                      .width(0)
                      .accessibilityLevel('no')

                    SymbolGlyph(
                      blk.checked === true
                        ? $r('sys.symbol.checkmark_square_fill')
                        : $r('sys.symbol.square')
                    )
                      .fontSize(16)
                      .minFontScale(1)
                      .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
                      .fontColor([
                        blk.checked === true
                          ? ORBIT_COLOR.statusDirect
                          : ORBIT_COLOR.fgMuted
                      ])
                      .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                      .accessibilityLevel('no')
                  }
                  .flexShrink(0)

                  Column() {
                    this.renderInlineBlockContent(blk, blk.checked === true ? 'muted' : 'primary', 0)
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)
                }
                .width('100%')
                .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx) })
                .padding({ left: Math.min(4, Math.max(0, blk.depth)) * OrbitTokens.SPACE_LG })
                .alignItems(VerticalAlign.Top)
                .accessibilityChecked(blk.checked === true)
              } else if (blk.ordered) {
                Row({ space: 6 }) {
                  Text(`${blk.listIndex}.`)
                    .fontSize(OrbitTokens.FONT_BODY)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(ORBIT_COLOR.fgMuted)
                    .fontFeature('"tnum" 1')
                    .lineHeight(`${OrbitTokens.LINE_HEIGHT_PROSE}fp`)
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                    .constraintSize({ minWidth: 24 })
                    .textAlign(TextAlign.End)
                    .flexShrink(0)

                  Column() {
                    this.renderInlineBlockContent(blk, 'primary', 0)
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)
                }
                .width('100%')
                .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx) })
                .padding({ left: Math.min(4, Math.max(0, blk.depth)) * OrbitTokens.SPACE_LG })
                .alignItems(VerticalAlign.Top)
              } else {
                Row({ space: 6 }) {
                  Text('•') // i18n-ignore
                    .fontSize(OrbitTokens.FONT_BODY)
                    .fontWeight(FontWeight.Bold)
                    .fontColor(ORBIT_COLOR.fgMuted)
                    .lineHeight(`${OrbitTokens.LINE_HEIGHT_PROSE}fp`)
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                    .constraintSize({ minWidth: 12 })
                    .textAlign(TextAlign.Center)
                    .flexShrink(0)
                    .accessibilityLevel('no')

                  Column() {
                    this.renderInlineBlockContent(blk, 'primary', 0)
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)
                }
                .width('100%')
                .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx) })
                .padding({ left: Math.min(4, Math.max(0, blk.depth)) * OrbitTokens.SPACE_LG })
                .alignItems(VerticalAlign.Top)
              }
            } else if (blk.kind === 'block_quote') {
              Row() {
                this.renderInlineBlockContent(blk, 'secondary', 0)
              }
              .width('100%')
              .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx) })
              .padding({ left: OrbitTokens.SPACE_MD, top: 2, bottom: 2 })
              .border({
                width: { left: 2.5 },
                color: $r('app.color.orbit_blockquote_bar')
              })
            } else if (blk.kind === 'code_block') {
              if (blk.diagramKind.length > 0) {
                DiagramBlockView({
                  diagramKind: blk.diagramKind,
                  diagramLanguage: blk.language,
                  diagramSource: blk.rawCode,
                  diagramRawCodeLines: blk.blockVersion >= 0 ? blk.rawCodeLines : [],
                  diagramLines: blk.blockVersion >= 0 ? blk.codeLines : [],
                  diagramContentKey: blk.contentSig,
                  diagramBlockId: blk.blockKey,
                  isStreaming: this.isStreaming
                })
                  .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx) })
              } else {
                CodeHighlightBox({
                  blockId: blk.blockKey,
                  language: blk.language,
                  rawCode: blk.rawCode,
                  rawCodeLines: blk.rawCodeLines,
                  lines: blk.codeLines,
                  contentKey: blk.contentSig,
                  blockVersion: blk.blockVersion,
                  isStreaming: this.isStreaming,
                  inSheet: this.inSheet
                })
                  .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx) })
              }
            } else if (blk.kind === 'table') {
              MarkdownTableBox({
                blockId: blk.blockKey,
                blockModel: blk,
                headers: blk.tableHeaderTexts,
                headerSpans: extractRichHeaderSpans(blk.tableHeaderSpans),
                rows: blk.tableRowTexts,
                rowModels: blk.tableRowModels,
                contentVersion: blk.tableContentVersion,
                alignments: blk.tableAlignments,
                hostId: this.hostId,
                cwd: this.cwd,
                baseFilePath: this.baseFilePath,
                inSheet: this.inSheet
              })
                .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx) })
            } else if (blk.kind === 'math_block') {
              OrbitMathBlockCard({ block: blk, inSheet: this.inSheet })
                .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx) })
            } else if (blk.kind === 'media') {
              OrbitInlineMediaCard({ block: blk, hostId: this.hostId, cwd: this.cwd })
                .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx) })
            } else if (blk.kind === 'horizontal_rule') {
              Divider()
                .color(ORBIT_COLOR.hairline)
                .strokeWidth(OrbitTokens.HAIRLINE)
                .margin({ top: resolveBlockTopMargin(this.activeBlocks, idx), bottom: OrbitTokens.SPACE_XS })
            }
          },
          (blk: OrbitRichBlockModel): string => blk.blockKey
        )
      } else if (this.fallbackText.trim().length > 0) {
        OrbitPlainQuotableText({
          text: this.fallbackText,
          colorKind: 'primary',
          headingLevel: 0,
          turnIndex: this.turnIndex
        })
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}
