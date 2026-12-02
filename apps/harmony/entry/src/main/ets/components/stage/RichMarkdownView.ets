import {
  HighlightedLineDto,
  HighlightedTokenDto,
  RichBlockDto
} from '../../model/OrbitTypes';
import {
  OrbitInlineSpanModel,
  OrbitRichBlockModel,
  OrbitTableRowModel,
  RenderedQuoteRangeMapping,
  deriveRichBlockKey,
  extractQuotedSourceText
} from '../../model/viewmodels/OrbitStageModels';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import { openExternalWebUrl } from '../../model/OrbitDeviceBridge';
import {
  OrbitThemePalette,
  OrbitTokens,
  orbitSpanBodyFont,
  orbitSpanHeadingFont,
  orbitSpanMonoFont,
  orbitTextMeta,
  orbitTextMono,
  orbitTextSubhead
} from '../../theme/OrbitTokens';
import { OrbitCopyIconButton } from '../common/OrbitCommonControls';
import { DiagramBlockView } from './DiagramBlockView';

const QUOTE_MENU_ID: string = 'orbit_quote';
const QUOTE_MENU_ITEM_ID: TextMenuItemId = TextMenuItemId.of(QUOTE_MENU_ID);
const QUOTE_TEXT_MENU_ITEM: TextMenuItem = {
  content: 'Quote',
  id: QUOTE_MENU_ITEM_ID
};

function adaptSyntaxColor(hex: string, palette: OrbitThemePalette): ResourceColor {
  if (hex.length !== 7 || !hex.startsWith('#')) {
    return palette.fgPrimary;
  }
  const upper = hex.toUpperCase();
  if (upper === '#E2E8F0' || upper === '#C0C5CE' || upper === '#EFF1F5' || upper === '#DFE1E8') {
    return palette.fgPrimary;
  }
  if (upper === '#A3BE8C') {
    return $r('app.color.orbit_syntax_string');
  }
  if (upper === '#EBCB8B') {
    return $r('app.color.orbit_syntax_number');
  }
  if (upper === '#8FA1B3' || upper === '#96B5B4') {
    return $r('app.color.orbit_syntax_keyword');
  }
  if (upper === '#B48EAD') {
    return $r('app.color.orbit_syntax_type');
  }
  if (upper === '#BF616A' || upper === '#D08770') {
    return $r('app.color.orbit_syntax_error');
  }
  return hex;
}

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

function isInlineMathSpan(sp: OrbitInlineSpanModel): boolean {
  return sp.mathMl.length > 0 || sp.mathUnicode.length > 0 || sp.mathComplex;
}

/**
 * Reusable quotable span-text block that allocates its `EditMenuOptions` ONCE per instance
 * (never per `build()`) and slices strictly against the rendered character stream.
 */
@ComponentV2
struct OrbitQuotableSpanText {
  @Param spans: OrbitInlineSpanModel[] = [];
  @Param renderedPlainText: string = '';
  @Param quoteMappings: RenderedQuoteRangeMapping[] = [];
  @Param defaultColor: ResourceColor = Color.Black;
  @Param headingLevel: number = 0;
  @Param listPrefix: string = '';
  @Param turnIndex: number = 0;

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  private readonly quoteEditMenu: EditMenuOptions = {
    onCreateMenu: (menuItems: Array<TextMenuItem>): Array<TextMenuItem> => {
      const out: Array<TextMenuItem> = [];
      for (let i = 0; i < menuItems.length; i++) {
        out.push(menuItems[i]);
      }
      out.push(QUOTE_TEXT_MENU_ITEM);
      return out;
    },
    onMenuItemClick: (menuItem: TextMenuItem, textRange: TextRange): boolean => {
      if (menuItem.id.equals(QUOTE_MENU_ITEM_ID)) {
        const rawStart = textRange.start ?? 0;
        const rawEnd = textRange.end ?? 0;
        const selected = extractQuotedSourceText(
          this.renderedPlainText,
          this.quoteMappings,
          rawStart,
          rawEnd
        );
        if (selected.length > 0) {
          this.store.quoteAssistantReplyIntoComposer(selected, this.turnIndex);
        }
        return true;
      }
      return false;
    }
  };

  build() {
    Text() {
      if (this.listPrefix.length > 0) {
        Span(this.listPrefix)
          .font(orbitSpanBodyFont(FontWeight.Bold, false))
          .fontColor(this.store.palette.fgMuted)
      }
      ForEach(
        this.spans,
        (sp: OrbitInlineSpanModel) => {
          if (isInlineMathSpan(sp)) {
            if (sp.mathComplex) {
              Span(' 公式 ')
                .font(orbitSpanMonoFont(FontWeight.Medium, false))
                .fontColor(this.store.palette.accentPrimary)
                .textBackgroundStyle({
                  color: this.store.palette.accentPrimarySoft,
                  radius: OrbitTokens.RADIUS_XS
                })
                .onClick(() => {
                  this.store.openMathLightbox(sp.text, sp.mathMl, this.store.palette.isDark);
                })
            } else {
              Span(sp.mathUnicode.length > 0 ? sp.mathUnicode : sp.text)
                .font(orbitSpanMonoFont(FontWeight.Normal, true))
                .fontColor(this.defaultColor)
                .onClick(() => {
                  if (sp.mathMl.length > 0) {
                    this.store.openMathLightbox(sp.text, sp.mathMl, this.store.palette.isDark);
                  }
                })
            }
          } else if (sp.inlineCode) {
            Span(` ${sp.text} `)
              .font(orbitSpanMonoFont(FontWeight.Medium))
              .fontColor(this.store.palette.fgPrimary)
              .textBackgroundStyle({
                color: this.store.palette.subtleSurface,
                radius: OrbitTokens.SPACE_XS
              })
          } else if (sp.href.length > 0) {
            Span(sp.text)
              .font(
                this.headingLevel > 0
                  ? orbitSpanHeadingFont(this.headingLevel)
                  : orbitSpanBodyFont(FontWeight.Medium, sp.italic)
              )
              .fontColor(this.store.palette.accentPrimary)
              .decoration({
                type: TextDecorationType.Underline,
                color: this.store.palette.accentPrimary
              })
              .onClick(() => {
                if (!openExternalWebUrl(this.getUIContext().getHostContext(), sp.href)) {
                  this.store.copyToClipboard(sp.href, 'Copied link');
                }
              })
          } else if (sp.strikethrough) {
            Span(sp.text)
              .font(orbitSpanBodyFont(FontWeight.Normal, sp.italic))
              .fontColor(this.store.palette.fgMuted)
              .decoration({
                type: TextDecorationType.LineThrough,
                color: this.store.palette.fgMuted
              })
          } else {
            Span(sp.text)
              .font(
                this.headingLevel > 0
                  ? orbitSpanHeadingFont(this.headingLevel)
                  : orbitSpanBodyFont(sp.bold ? FontWeight.Bold : FontWeight.Normal, sp.italic)
              )
              .fontColor(this.defaultColor)
          }
        },
        (sp: OrbitInlineSpanModel): string => sp.spanKey
      )
    }
    .width('100%')
    .copyOption(CopyOptions.LocalDevice)
    .editMenuOptions(this.quoteEditMenu)
  }
}

@ComponentV2
struct MarkdownTableRowView {
  @Param rowModel: OrbitTableRowModel = new OrbitTableRowModel('', []);
  @Param rowIndex: number = 0;
  @Param totalRows: number = 0;
  @Param colIndices: number[] = [];
  @Param colWidths: number[] = [];
  @Param alignments: string[] = [];

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  private colAlignAt(cIdx: number): string {
    return cIdx < this.alignments.length ? this.alignments[cIdx] : 'left';
  }

  build() {
    Row() {
      ForEach(
        this.colIndices,
        (cIdx: number) => {
          Row() {
            Text(cIdx < this.rowModel.cells.length ? this.rowModel.cells[cIdx] : '')
              .attributeModifier(
                orbitTextMeta(this.store.palette.fgPrimary, FontWeight.Normal)
              )
              .textAlign(alignmentToTextAlign(this.colAlignAt(cIdx)))
              .copyOption(CopyOptions.LocalDevice)
          }
          .width(cIdx < this.colWidths.length ? this.colWidths[cIdx] : 112)
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_SM,
            bottom: OrbitTokens.SPACE_SM
          })
          .border({
            width: {
              right: cIdx < this.colIndices.length - 1 ? OrbitTokens.HAIRLINE : 0
            },
            color: this.store.palette.hairline
          })
          .justifyContent(alignmentToFlexAlign(this.colAlignAt(cIdx)))
          .alignItems(VerticalAlign.Top)
        },
        (cIdx: number): string => `td_${this.rowModel.rowKey}_v${this.rowModel.version}_${cIdx}`
      )
    }
    .backgroundColor(
      this.rowIndex % 2 === 1 ? this.store.palette.listCard : this.store.palette.canvas
    )
    .border({
      width: { bottom: this.rowIndex < this.totalRows - 1 ? OrbitTokens.HAIRLINE : 0 },
      color: this.store.palette.hairline
    })
  }
}

@ComponentV2
export struct MarkdownTableBox {
  @Param headers: string[] = [];
  @Param rows: string[][] = [];
  @Param rowModels: OrbitTableRowModel[] = [];
  @Param contentVersion: number = 0;
  @Param alignments: string[] = [];

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  @Computed
  get effectiveRowModels(): OrbitTableRowModel[] {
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
  get colCount(): number {
    let maxCols = this.headers.length;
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

  @Computed
  get colWidths(): number[] {
    const widths: number[] = [];
    const rows = this.effectiveRowModels;
    for (let c = 0; c < this.colCount; c++) {
      let maxChars = c < this.headers.length ? this.headers[c].length : 4;
      for (let r = 0; r < rows.length; r++) {
        if (c < rows[r].cells.length && rows[r].cells[c].length > maxChars) {
          maxChars = rows[r].cells[c].length;
        }
      }
      const rawVp = Math.ceil((maxChars * 7.8 + 28) / 4) * 4;
      widths.push(Math.min(264, Math.max(96, rawVp)));
    }
    return widths;
  }

  private colAlignAt(cIdx: number): string {
    return cIdx < this.alignments.length ? this.alignments[cIdx] : 'left';
  }

  @Builder
  private renderBodyRows() {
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
            alignments: this.alignments
          })
        },
        (rowModel: OrbitTableRowModel, rIdx: number): string =>
          `${rowModel.rowKey}_v${rowModel.version}_${rIdx}`
      )
    }
    .alignItems(HorizontalAlign.Start)
  }

  build() {
    Column() {
      Scroll() {
        Column() {
          if (this.headers.length > 0) {
            Row() {
              ForEach(
                this.colIndices,
                (cIdx: number) => {
                  Row() {
                    Text(cIdx < this.headers.length ? this.headers[cIdx] : '')
                      .attributeModifier(
                        orbitTextSubhead(this.store.palette.fgPrimary, FontWeight.Bold)
                      )
                      .textAlign(alignmentToTextAlign(this.colAlignAt(cIdx)))
                      .copyOption(CopyOptions.LocalDevice)
                  }
                  .width(cIdx < this.colWidths.length ? this.colWidths[cIdx] : 112)
                  .padding({
                    left: OrbitTokens.SPACE_MD,
                    right: OrbitTokens.SPACE_MD,
                    top: OrbitTokens.SPACE_SM,
                    bottom: OrbitTokens.SPACE_SM
                  })
                  .border({
                    width: {
                      right: cIdx < this.colCount - 1 ? OrbitTokens.HAIRLINE : 0
                    },
                    color: this.store.palette.hairline
                  })
                  .justifyContent(alignmentToFlexAlign(this.colAlignAt(cIdx)))
                  .alignItems(VerticalAlign.Center)
                },
                (cIdx: number): string => `th_v${this.contentVersion}_${cIdx}`
              )
            }
            .backgroundColor(this.store.palette.subtleSurface)
            .border({
              width: { bottom: this.effectiveRowModels.length > 0 ? 1 : 0 },
              color: this.store.palette.borderDefault
            })
          }

          if (this.effectiveRowModels.length > 6) {
            Scroll() {
              this.renderBodyRows()
            }
            .scrollable(ScrollDirection.Vertical)
            .scrollBar(BarState.Auto)
            .constraintSize({ maxHeight: 320 })
            .nestedScroll({
              scrollForward: NestedScrollMode.SELF_FIRST,
              scrollBackward: NestedScrollMode.SELF_FIRST
            })
          } else {
            this.renderBodyRows()
          }
        }
        .alignItems(HorizontalAlign.Start)
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Auto)
      .width('100%')
    }
    .width('100%')
    .borderRadius(OrbitTokens.RADIUS_MD)
    .border({
      width: OrbitTokens.HAIRLINE,
      color: this.store.palette.hairline
    })
    .clip(true)
  }
}

interface HighlightedRunSpan {
  key: string;
  text: string;
  color: ResourceColor;
  bold: boolean;
  italic: boolean;
}

@ComponentV2
export struct CodeHighlightBox {
  @Param language: string = '';
  @Param rawCode: string = '';
  @Param rawCodeLines: string[] = [];
  @Param lines: HighlightedLineDto[] = [];
  @Local showLineNumbers: boolean = true;
  @Local private fallbackRawLines: string[] = [];

  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  aboutToAppear(): void {
    this.syncFallbackLines();
  }

  @Monitor('rawCode', 'rawCodeLines', 'lines')
  onCodeInputChanged(_mon: IMonitor): void {
    this.syncFallbackLines();
  }

  private syncFallbackLines(): void {
    if (this.lines.length > 0 || this.rawCodeLines.length > 0) {
      if (this.fallbackRawLines.length > 0) {
        this.fallbackRawLines = [];
      }
      return;
    }
    this.fallbackRawLines = this.rawCode.length > 0 ? this.rawCode.split('\n') : [];
  }

  @Computed
  get effectiveRawLines(): string[] {
    return this.rawCodeLines.length > 0 ? this.rawCodeLines : this.fallbackRawLines;
  }

  @Computed
  get displayedLineCount(): number {
    if (this.lines.length > 0) {
      return this.lines.length;
    }
    return this.effectiveRawLines.length;
  }

  @Computed
  get codeSpans(): HighlightedRunSpan[] {
    const out: HighlightedRunSpan[] = [];
    if (this.lines.length > 0) {
      for (let lIdx = 0; lIdx < this.lines.length; lIdx++) {
        const ln = this.lines[lIdx];
        if (this.showLineNumbers) {
          const lineNo = ln.line_number > 0 ? ln.line_number : lIdx + 1;
          out.push({
            key: `ln_${lIdx}`,
            text: `${lineNo.toString().padStart(3, ' ')}  `,
            color: this.store.palette.fgMuted,
            bold: false,
            italic: false
          });
        }
        for (let tIdx = 0; tIdx < ln.tokens.length; tIdx++) {
          const tok: HighlightedTokenDto = ln.tokens[tIdx];
          out.push({
            key: `tok_${lIdx}_${tIdx}`,
            text: tok.text,
            color: adaptSyntaxColor(tok.fg_hex, this.store.palette),
            bold: tok.bold,
            italic: tok.italic
          });
        }
        if (lIdx < this.lines.length - 1) {
          out.push({
            key: `nl_${lIdx}`,
            text: '\n',
            color: this.store.palette.fgPrimary,
            bold: false,
            italic: false
          });
        }
      }
      return out;
    }

    const rawLines = this.effectiveRawLines;
    for (let lIdx = 0; lIdx < rawLines.length; lIdx++) {
      if (this.showLineNumbers) {
        out.push({
          key: `rln_${lIdx}`,
          text: `${(lIdx + 1).toString().padStart(3, ' ')}  `,
          color: this.store.palette.fgMuted,
          bold: false,
          italic: false
        });
      }
      out.push({
        key: `raw_${lIdx}`,
        text: rawLines[lIdx],
        color: this.store.palette.fgPrimary,
        bold: false,
        italic: false
      });
      if (lIdx < rawLines.length - 1) {
        out.push({
          key: `rnl_${lIdx}`,
          text: '\n',
          color: this.store.palette.fgPrimary,
          bold: false,
          italic: false
        });
      }
    }
    return out;
  }

  build() {
    Column() {
      Row({ space: OrbitTokens.SPACE_XS }) {
        Text(this.language.trim().length > 0 ? this.language.trim() : 'text')
          .attributeModifier(orbitTextMono(this.store.palette.fgMuted, FontWeight.Medium))

        if (this.displayedLineCount >= 8) {
          Text(`${this.displayedLineCount} lines`)
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted))
        }

        Blank()

        Button({ type: ButtonType.Normal, stateEffect: true }) {
          Text('#')
            .attributeModifier(
              orbitTextMono(
                this.showLineNumbers
                  ? this.store.palette.fgPrimary
                  : this.store.palette.fgMuted,
                FontWeight.Medium
              )
            )
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .borderRadius(OrbitTokens.RADIUS_XS)
        .backgroundColor(
          this.showLineNumbers ? this.store.palette.subtleSurface : Color.Transparent
        )
        .accessibilityText(this.showLineNumbers ? 'Hide line numbers' : 'Show line numbers')
        .onClick(() => {
          this.showLineNumbers = !this.showLineNumbers;
          this.store.triggerHapticPreset('selection');
        })

        OrbitCopyIconButton({
          content: this.rawCode,
          accessibilityLabel: $r('app.string.action_copy'),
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

      Scroll() {
        Column() {
          Text() {
            ForEach(
              this.codeSpans,
              (sp: HighlightedRunSpan) => {
                Span(sp.text)
                  .font(
                    orbitSpanMonoFont(
                      sp.bold ? FontWeight.Bold : FontWeight.Normal,
                      sp.italic
                    )
                  )
                  .fontColor(sp.color)
              },
              (sp: HighlightedRunSpan): string => sp.key
            )
          }
          .copyOption(CopyOptions.LocalDevice)
        }
        .alignItems(HorizontalAlign.Start)
        .padding(OrbitTokens.SPACE_MD)
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Auto)
      .width('100%')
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

/**
 * Pure core-driven rich Markdown renderer.
 * Consumes `OrbitRichBlockModel[]` directly (with off-build DTO bridge for sheet callers),
 * uses `blockKey` for stable identity, renders native tables with sticky header + alignments,
 * grades LaTeX into inline Unicode text or single Lightbox capsules, and NEVER runs regex
 * Markdown parsing, `.split('\n')`, or FFI calls inside `build()`.
 */
@ComponentV2
export struct RichMarkdownView {
  @Param modelBlocks: OrbitRichBlockModel[] = [];
  @Param blocks: RichBlockDto[] = [];
  @Param fallbackText: string = '';
  @Param turnIndex: number = 0;

  @Local private convertedDtoBlocks: OrbitRichBlockModel[] = [];
  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();

  private readonly fallbackQuoteEditMenu: EditMenuOptions = {
    onCreateMenu: (menuItems: Array<TextMenuItem>): Array<TextMenuItem> => {
      const out: Array<TextMenuItem> = [];
      for (let i = 0; i < menuItems.length; i++) {
        out.push(menuItems[i]);
      }
      out.push(QUOTE_TEXT_MENU_ITEM);
      return out;
    },
    onMenuItemClick: (menuItem: TextMenuItem, textRange: TextRange): boolean => {
      if (menuItem.id.equals(QUOTE_MENU_ITEM_ID)) {
        const fullText = this.fallbackText;
        const rawStart = textRange.start ?? 0;
        const rawEnd = textRange.end ?? 0;
        const s = Math.max(0, Math.min(rawStart, rawEnd));
        const e = Math.min(fullText.length, Math.max(rawStart, rawEnd));
        const selected = (e > s ? fullText.substring(s, e) : fullText).trim();
        if (selected.length > 0) {
          this.store.quoteAssistantReplyIntoComposer(selected, this.turnIndex);
        }
        return true;
      }
      return false;
    }
  };

  aboutToAppear(): void {
    this.rebuildDtoBlocksIfNeeded();
  }

  @Monitor('blocks')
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
  private renderMathBlock(blk: OrbitRichBlockModel) {
    if (blk.mathUnicode.length > 0) {
      Column({ space: OrbitTokens.SPACE_XS }) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Text('公式')
            .attributeModifier(orbitTextMeta(this.store.palette.fgMuted, FontWeight.Medium))
          Blank()
          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Row({ space: 4 }) {
              Text('展开')
                .attributeModifier(orbitTextMeta(this.store.palette.accentPrimary, FontWeight.Medium))
              SymbolGlyph($r('sys.symbol.arrow_up_left_and_arrow_down_right'))
                .fontSize(11)
                .fontColor([this.store.palette.accentPrimary])
            }
            .alignItems(VerticalAlign.Center)
          }
          .height(OrbitTokens.CONTROL_PILL_SM)
          .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
          .backgroundColor(this.store.palette.subtleSurface)
          .onClick(() => {
            this.store.openMathLightbox(
              blk.mathTex.length > 0 ? blk.mathTex : blk.plainText,
              blk.mathMl,
              this.store.palette.isDark
            );
          })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        Scroll() {
          Text(blk.mathUnicode)
            .attributeModifier(orbitTextMono(this.store.palette.fgPrimary))
            .copyOption(CopyOptions.LocalDevice)
        }
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .width('100%')
      }
      .width('100%')
      .padding(OrbitTokens.SPACE_MD)
      .backgroundColor(this.store.palette.code)
      .borderRadius(OrbitTokens.RADIUS_MD)
      .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
      .alignItems(HorizontalAlign.Start)
    } else {
      // Complex block math (matrices, aligned equations, nested fractions, >4 KB): capsule -> Lightbox
      Button({ type: ButtonType.Normal, stateEffect: true }) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          Text('公式')
            .attributeModifier(orbitTextMeta(this.store.palette.accentPrimary, FontWeight.Bold))
            .padding({
              left: OrbitTokens.SPACE_SM,
              right: OrbitTokens.SPACE_SM,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .backgroundColor(this.store.palette.accentPrimarySoft)
            .borderRadius(999)

          Text(blk.mathTex.length > 0 ? blk.mathTex : 'Complex formula')
            .attributeModifier(orbitTextMono(this.store.palette.fgSecondary))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)

          SymbolGlyph($r('sys.symbol.arrow_up_left_and_arrow_down_right'))
            .fontSize(13)
            .fontColor([this.store.palette.accentPrimary])
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
      .padding({ left: OrbitTokens.SPACE_MD, right: OrbitTokens.SPACE_MD, top: 8, bottom: 8 })
      .backgroundColor(this.store.palette.code)
      .borderRadius(OrbitTokens.RADIUS_MD)
      .border({ width: OrbitTokens.HAIRLINE, color: this.store.palette.hairline })
      .accessibilityText($r('app.string.a11y_open_formula_lightbox'))
      .onClick(() => {
        this.store.openMathLightbox(
          blk.mathTex.length > 0 ? blk.mathTex : blk.plainText,
          blk.mathMl,
          this.store.palette.isDark
        );
      })
    }
  }

  build() {
    Column({ space: OrbitTokens.SPACE_SM }) {
      if (this.activeBlocks.length > 0) {
        ForEach(
          this.activeBlocks,
          (blk: OrbitRichBlockModel) => {
            if (blk.kind === 'heading') {
              OrbitQuotableSpanText({
                spans: blk.spans,
                renderedPlainText: blk.renderedPlainText,
                quoteMappings: blk.renderedQuoteMappings,
                defaultColor: this.store.palette.fgPrimary,
                headingLevel: blk.level > 0 ? blk.level : 2,
                listPrefix: '',
                turnIndex: this.turnIndex
              })
            } else if (blk.kind === 'paragraph') {
              OrbitQuotableSpanText({
                spans: blk.spans,
                renderedPlainText: blk.renderedPlainText,
                quoteMappings: blk.renderedQuoteMappings,
                defaultColor: this.store.palette.fgPrimary,
                headingLevel: 0,
                listPrefix: '',
                turnIndex: this.turnIndex
              })
            } else if (blk.kind === 'list_item') {
              if (blk.checked !== null) {
                Row({ space: OrbitTokens.SPACE_SM }) {
                  SymbolGlyph(
                    blk.checked === true
                      ? $r('sys.symbol.checkmark_square_fill')
                      : $r('sys.symbol.square')
                  )
                    .fontSize(15)
                    .fontColor([
                      blk.checked === true
                        ? this.store.palette.statusDirect
                        : this.store.palette.fgMuted
                    ])
                    .margin({ top: OrbitTokens.SPACE_MICRO })

                  Column() {
                    OrbitQuotableSpanText({
                      spans: blk.spans,
                      renderedPlainText: blk.renderedPlainText,
                      quoteMappings: blk.renderedQuoteMappings,
                      defaultColor: blk.checked === true
                        ? this.store.palette.fgMuted
                        : this.store.palette.fgPrimary,
                      headingLevel: 0,
                      listPrefix: '',
                      turnIndex: this.turnIndex
                    })
                  }
                  .layoutWeight(1)
                }
                .width('100%')
                .padding({ left: Math.min(4, Math.max(0, blk.depth)) * OrbitTokens.SPACE_LG })
                .alignItems(VerticalAlign.Top)
              } else {
                Column() {
                  OrbitQuotableSpanText({
                    spans: blk.spans,
                    renderedPlainText: blk.renderedPlainText,
                    quoteMappings: blk.renderedQuoteMappings,
                    defaultColor: this.store.palette.fgPrimary,
                    headingLevel: 0,
                    listPrefix: blk.ordered ? `${blk.listIndex}.  ` : '•  ',
                    turnIndex: this.turnIndex
                  })
                }
                .width('100%')
                .padding({ left: Math.min(4, Math.max(0, blk.depth)) * OrbitTokens.SPACE_LG })
                .alignItems(HorizontalAlign.Start)
              }
            } else if (blk.kind === 'block_quote') {
              Row() {
                OrbitQuotableSpanText({
                  spans: blk.spans,
                  renderedPlainText: blk.renderedPlainText,
                  quoteMappings: blk.renderedQuoteMappings,
                  defaultColor: this.store.palette.fgSecondary,
                  headingLevel: 0,
                  listPrefix: '',
                  turnIndex: this.turnIndex
                })
              }
              .width('100%')
              .padding({ left: OrbitTokens.SPACE_MD, top: OrbitTokens.SPACE_MICRO, bottom: OrbitTokens.SPACE_MICRO })
              .border({
                width: { left: 3 },
                color: this.store.palette.borderDefault
              })
            } else if (blk.kind === 'code_block') {
              if (blk.diagramKind.length > 0) {
                DiagramBlockView({
                  diagramKind: blk.diagramKind,
                  diagramLanguage: blk.language,
                  diagramSource: blk.rawCode,
                  diagramRawCodeLines: blk.rawCodeLines,
                  diagramLines: blk.codeLines
                })
              } else {
                CodeHighlightBox({
                  language: blk.language,
                  rawCode: blk.rawCode,
                  rawCodeLines: blk.rawCodeLines,
                  lines: blk.codeLines
                })
              }
            } else if (blk.kind === 'table') {
              MarkdownTableBox({
                headers: blk.tableHeaderTexts,
                rows: blk.tableRowTexts,
                rowModels: blk.tableRowModels,
                contentVersion: blk.tableContentVersion,
                alignments: blk.tableAlignments
              })
            } else if (blk.kind === 'math_block') {
              this.renderMathBlock(blk)
            } else if (blk.kind === 'horizontal_rule') {
              Divider()
                .color(this.store.palette.hairline)
                .strokeWidth(OrbitTokens.HAIRLINE)
                .margin({ top: OrbitTokens.SPACE_XS, bottom: OrbitTokens.SPACE_XS })
            }
          },
          (blk: OrbitRichBlockModel): string => blk.blockKey
        )
      } else if (this.fallbackText.trim().length > 0) {
        Text(this.fallbackText)
          .attributeModifier(orbitTextSubhead(this.store.palette.fgPrimary))
          .width('100%')
          .copyOption(CopyOptions.LocalDevice)
          .editMenuOptions(this.fallbackQuoteEditMenu)
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}
