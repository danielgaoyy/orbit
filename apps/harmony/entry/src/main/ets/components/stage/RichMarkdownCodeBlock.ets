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
  CODE_COLLAPSED_VISIBLE_LINES,
  CODE_COLLAPSE_THRESHOLD_LINES,
  MAX_DISPLAY_CODE_LINE_CHARS,
  UNKEYED_CODE_CACHE_MAX_CHARS
} from './RichMarkdownTableLayout';

interface OrbitCodePreparedHighlightedLines {
  lines: HighlightedLineDto[];
  truncatedLine: boolean;
}

interface OrbitCodePreparedRawLines {
  lines: string[];
  truncatedLine: boolean;
}

interface OrbitCodePreparedRawCode {
  text: string;
  truncatedLine: boolean;
}

function safeSliceCodePrefix(text: string, maxChars: number): string {
  if (maxChars <= 0) {
    return '';
  }
  if (text.length <= maxChars) {
    return text;
  }
  let cut: number = maxChars;
  const lastCode: number = text.charCodeAt(cut - 1);
  if (lastCode >= 0xD800 && lastCode <= 0xDBFF) {
    cut -= 1;
  }
  return text.substring(0, cut);
}

function truncateDisplayCodeLine(line: string, maxChars: number): string {
  if (line.length <= maxChars) {
    return line;
  }
  return `${safeSliceCodePrefix(line, maxChars)}…`;
}

function prepareHighlightedLinesForDisplay(
  lines: HighlightedLineDto[],
  lineLimit: number,
  maxLineChars: number
): OrbitCodePreparedHighlightedLines {
  const count: number = Math.min(lines.length, lineLimit);
  let needsRewrite: boolean = count < lines.length;
  let truncatedAny: boolean = false;
  for (let i = 0; i < count; i++) {
    const tokens = lines[i].tokens;
    let lineLen: number = 0;
    for (let t = 0; t < tokens.length; t++) {
      lineLen += tokens[t].text.length;
      if (lineLen > maxLineChars) {
        needsRewrite = true;
        truncatedAny = true;
        break;
      }
    }
    if (truncatedAny) {
      break;
    }
  }
  if (!needsRewrite) {
    return { lines: lines, truncatedLine: false };
  }
  const out: HighlightedLineDto[] = [];
  for (let i = 0; i < count; i++) {
    const ln = lines[i];
    const tokens = ln.tokens;
    let lineLen: number = 0;
    let lineTooLong: boolean = false;
    for (let t = 0; t < tokens.length; t++) {
      lineLen += tokens[t].text.length;
      if (lineLen > maxLineChars) {
        lineTooLong = true;
        break;
      }
    }
    if (!lineTooLong) {
      out.push(ln);
      continue;
    }
    truncatedAny = true;
    const clippedTokens: HighlightedTokenDto[] = [];
    let remaining: number = maxLineChars;
    for (let t = 0; t < tokens.length; t++) {
      const tok = tokens[t];
      if (tok.text.length <= remaining) {
        clippedTokens.push(tok);
        remaining -= tok.text.length;
      } else {
        const prefix: string = safeSliceCodePrefix(tok.text, remaining);
        clippedTokens.push({
          text: `${prefix}…`,
          fg_hex: tok.fg_hex,
          light_fg_hex: tok.light_fg_hex,
          bold: tok.bold,
          italic: tok.italic
        });
        break;
      }
    }
    out.push({
      line_number: ln.line_number,
      tokens: clippedTokens
    });
  }
  return { lines: out, truncatedLine: truncatedAny };
}

function prepareRawLinesForDisplay(
  rawLines: string[],
  lineLimit: number,
  maxLineChars: number
): OrbitCodePreparedRawLines {
  const count: number = Math.min(rawLines.length, lineLimit);
  let needsRewrite: boolean = count < rawLines.length;
  let truncatedAny: boolean = false;
  for (let i = 0; i < count; i++) {
    if (rawLines[i].length > maxLineChars) {
      needsRewrite = true;
      truncatedAny = true;
      break;
    }
  }
  if (!needsRewrite) {
    return { lines: rawLines, truncatedLine: false };
  }
  const out: string[] = [];
  for (let i = 0; i < count; i++) {
    const ln = rawLines[i];
    if (ln.length > maxLineChars) {
      truncatedAny = true;
      out.push(truncateDisplayCodeLine(ln, maxLineChars));
    } else {
      out.push(ln);
    }
  }
  return { lines: out, truncatedLine: truncatedAny };
}

function prepareRawCodeForDisplay(
  rawCode: string,
  lineLimit: number,
  maxLineChars: number
): OrbitCodePreparedRawCode {
  if (rawCode.length === 0) {
    return { text: '', truncatedLine: false };
  }
  let scanPos: number = 0;
  let scanLineIdx: number = 0;
  let needsRewrite: boolean = false;
  while (true) {
    const nlIdx: number = rawCode.indexOf('\n', scanPos);
    const end: number = nlIdx >= 0 ? nlIdx : rawCode.length;
    if (end - scanPos > maxLineChars) {
      needsRewrite = true;
      break;
    }
    scanLineIdx += 1;
    if (nlIdx < 0) {
      break;
    }
    if (scanLineIdx >= lineLimit) {
      needsRewrite = true;
      break;
    }
    scanPos = nlIdx + 1;
  }
  if (!needsRewrite) {
    return { text: rawCode, truncatedLine: false };
  }
  const outLines: string[] = [];
  let pos: number = 0;
  let lineIdx: number = 0;
  let truncatedAny: boolean = false;
  while (true) {
    const nlIdx: number = rawCode.indexOf('\n', pos);
    const end: number = nlIdx >= 0 ? nlIdx : rawCode.length;
    if (end - pos > maxLineChars) {
      truncatedAny = true;
      outLines.push(`${safeSliceCodePrefix(rawCode.substring(pos, end), maxLineChars)}…`);
    } else {
      outLines.push(rawCode.substring(pos, end));
    }
    lineIdx += 1;
    if (nlIdx < 0 || lineIdx >= lineLimit) {
      break;
    }
    pos = nlIdx + 1;
  }
  return { text: outLines.join('\n'), truncatedLine: truncatedAny };
}

function buildCodeGutterText(lines: HighlightedLineDto[], visibleCount: number): string {
  if (visibleCount <= 0) {
    return '';
  }
  const nums: string[] = [];
  if (lines.length > 0) {
    const count: number = Math.min(visibleCount, lines.length);
    for (let i = 0; i < count; i++) {
      const lineNo: number = lines[i].line_number > 0 ? lines[i].line_number : i + 1;
      nums.push(lineNo.toString());
    }
  } else {
    for (let i = 0; i < visibleCount; i++) {
      nums.push((i + 1).toString());
    }
  }
  return nums.join('\n');
}

function computeTotalCodeChars(
  rawCode: string,
  rawCodeLines: string[],
  lines: HighlightedLineDto[]
): number {
  if (rawCode.length > 0) {
    return rawCode.length;
  }
  let total: number = 0;
  if (rawCodeLines.length > 0) {
    for (let i = 0; i < rawCodeLines.length; i++) {
      total += rawCodeLines[i].length;
    }
    return total + Math.max(0, rawCodeLines.length - 1);
  }
  for (let i = 0; i < lines.length; i++) {
    const tokens = lines[i].tokens;
    for (let t = 0; t < tokens.length; t++) {
      total += tokens[t].text.length;
    }
  }
  return total + Math.max(0, lines.length - 1);
}


@ComponentV2
export struct CodeHighlightBox {
  @Param blockId: string = '';
  @Param language: string = '';
  @Param rawCode: string = '';
  @Param rawCodeLines: string[] = [];
  @Param lines: HighlightedLineDto[] = [];
  @Param contentKey: string = '';
  @Param blockVersion: number = 0;
  @Param embedded: boolean = false;
  @Param showLineNumbersOverride: number = -1; // -1 = self-managed, 0 = hidden, 1 = shown
  @Param isStreaming: boolean = false;
  @Param inSheet: boolean = false;

  @Local showLineNumbers: boolean = true;
  @Local private codeExpanded: boolean = false;
  @Local private hasTruncatedCodeLine: boolean = false;
  @Local private store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly textController: TextController = new TextController();
  private readonly codeHScroller: Scroller = new Scroller();
  private lastAppliedSig: string = '';
  private lastAppliedRawCode: string = '';
  private lastAppliedLines: HighlightedLineDto[] | null = null;
  private lastAppliedRawCodeLines: string[] | null = null;
  private isTextAttached: boolean = false;

  private clearAppliedCache(): void {
    this.lastAppliedSig = '';
    this.lastAppliedRawCode = '';
    this.lastAppliedLines = null;
    this.lastAppliedRawCodeLines = null;
  }

  aboutToAppear(): void {
    // StyledString is applied in Text.onAppear once textController attaches.
  }

  aboutToRecycle(): void {
    this.isTextAttached = false;
    this.codeExpanded = false;
    this.hasTruncatedCodeLine = false;
    this.clearAppliedCache();
  }

  aboutToReuse(): void {
    if (!this.showLineNumbers) {
      this.showLineNumbers = true;
    }
    if (this.codeExpanded) {
      this.codeExpanded = false;
    }
    if (this.hasTruncatedCodeLine) {
      this.hasTruncatedCodeLine = false;
    }
    try {
      this.codeHScroller.scrollTo({ xOffset: 0, yOffset: 0 });
    } catch (_err) {
      // Ignore when scroller is detached during recycle.
    }
    this.isTextAttached = true;
    this.applyCodeStyledString(true);
  }

  @Monitor('blockId')
  onBlockIdChanged(_mon: IMonitor): void {
    if (!this.showLineNumbers) {
      this.showLineNumbers = true;
    }
    if (this.codeExpanded) {
      this.codeExpanded = false;
    }
    if (this.hasTruncatedCodeLine) {
      this.hasTruncatedCodeLine = false;
    }
    try {
      this.codeHScroller.scrollTo({ xOffset: 0, yOffset: 0 });
    } catch (_err) {
      // Ignore when scroller is detached during recycle.
    }
    if (this.isTextAttached) {
      this.applyCodeStyledString(false);
    }
  }

  @Monitor(
    'contentKey',
    'blockVersion',
    'language',
    'rawCode',
    'rawCodeLines',
    'lines',
    'codeExpanded',
    'store.palette'
  )
  onCodeInputChanged(_mon: IMonitor): void {
    if (this.isTextAttached) {
      this.applyCodeStyledString(false);
    }
  }

  @Computed
  get normalizedLanguage(): ResourceStr {
    const trimmed = this.language.trim();
    return trimmed.length > 0 ? trimmed : $r('app.string.code_block_plain_text');
  }

  @Computed
  get effectiveShowLineNumbers(): boolean {
    return this.showLineNumbersOverride >= 0
      ? this.showLineNumbersOverride > 0
      : this.showLineNumbers;
  }

  @Computed
  get displayedLineCount(): number {
    if (this.lines.length > 0) {
      return this.lines.length;
    }
    if (this.rawCodeLines.length > 0) {
      return this.rawCodeLines.length;
    }
    if (this.rawCode.length === 0) {
      return 0;
    }
    let count = 1;
    for (let i = 0; i < this.rawCode.length; i++) {
      if (this.rawCode.charCodeAt(i) === 10) {
        count += 1;
      }
    }
    return count;
  }

  @Computed
  get isCollapsibleCode(): boolean {
    return this.displayedLineCount > CODE_COLLAPSE_THRESHOLD_LINES;
  }

  @Computed
  get isCodeCollapsed(): boolean {
    return this.isCollapsibleCode && !this.codeExpanded;
  }

  @Computed
  get visibleLineCount(): number {
    if (this.isCodeCollapsed) {
      return Math.min(CODE_COLLAPSED_VISIBLE_LINES, this.displayedLineCount);
    }
    return this.displayedLineCount;
  }

  @Computed
  get gutterLineNumbersText(): string {
    if (!this.effectiveShowLineNumbers || this.visibleLineCount <= 0) {
      return '';
    }
    return buildCodeGutterText(this.lines, this.visibleLineCount);
  }

  @Computed
  get totalRawCharCount(): number {
    return computeTotalCodeChars(this.rawCode, this.rawCodeLines, this.lines);
  }

  private applyCodeStyledString(force: boolean): void {
    const isDark = this.store.palette.isDark;
    const isCollapsed = this.isCodeCollapsed;
    const lineLimit: number = isCollapsed ? CODE_COLLAPSED_VISIBLE_LINES : Number.MAX_SAFE_INTEGER;
    const collapseTag: string = isCollapsed ? `c${CODE_COLLAPSED_VISIBLE_LINES}` : 'f';
    const modeSuffix = `${isDark ? 1 : 0}|${collapseTag}`;
    let effectiveKey = '';
    let nextSig = '';
    let canCache: boolean = !this.isStreaming;
    if (this.contentKey.length > 0) {
      nextSig = `k:${this.contentKey}|${modeSuffix}`;
      if (!force && nextSig === this.lastAppliedSig) {
        return;
      }
      effectiveKey = isCollapsed ? `${this.contentKey}|${collapseTag}` : this.contentKey;
    } else {
      const sameRefs =
        this.rawCode === this.lastAppliedRawCode &&
        this.lines === this.lastAppliedLines &&
        this.rawCodeLines === this.lastAppliedRawCodeLines;
      nextSig = `u:${this.language}|${this.blockVersion}|${modeSuffix}`;
      if (!force && sameRefs && nextSig === this.lastAppliedSig) {
        return;
      }
      if (canCache && this.rawCode.length <= UNKEYED_CODE_CACHE_MAX_CHARS) {
        const baseFp = computeCodeContentFingerprint(
          this.language,
          this.rawCode,
          this.rawCodeLines,
          this.lines
        );
        effectiveKey = isCollapsed ? `${baseFp}|${collapseTag}` : baseFp;
      } else {
        canCache = false;
      }
    }

    let displayLines: HighlightedLineDto[] = [];
    let displayRawLines: string[] = [];
    let displayRawCode: string = '';
    let truncatedLine: boolean = false;
    if (this.lines.length > 0) {
      const prepared = prepareHighlightedLinesForDisplay(
        this.lines,
        lineLimit,
        MAX_DISPLAY_CODE_LINE_CHARS
      );
      displayLines = prepared.lines;
      truncatedLine = prepared.truncatedLine;
    } else if (this.rawCodeLines.length > 0) {
      const prepared = prepareRawLinesForDisplay(
        this.rawCodeLines,
        lineLimit,
        MAX_DISPLAY_CODE_LINE_CHARS
      );
      displayRawLines = prepared.lines;
      truncatedLine = prepared.truncatedLine;
    } else {
      const prepared = prepareRawCodeForDisplay(
        this.rawCode,
        lineLimit,
        MAX_DISPLAY_CODE_LINE_CHARS
      );
      displayRawCode = prepared.text;
      truncatedLine = prepared.truncatedLine;
    }

    if (this.hasTruncatedCodeLine !== truncatedLine) {
      this.hasTruncatedCodeLine = truncatedLine;
    }

    const styled = buildOrGetCodeStyledString(
      effectiveKey,
      displayLines,
      displayRawLines,
      isDark,
      false,
      displayRawCode,
      canCache
    );
    try {
      this.textController.setStyledString(styled);
      this.lastAppliedSig = nextSig;
      if (this.contentKey.length === 0) {
        this.lastAppliedRawCode = this.rawCode;
        this.lastAppliedLines = this.lines;
        this.lastAppliedRawCodeLines = this.rawCodeLines;
      }
    } catch (_err) {
      // Clear cached signature so `Text.onAppear` reliably retries once attached.
      this.clearAppliedCache();
    }
  }

  build() {
    Column() {
      if (!this.embedded) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            Text(this.normalizedLanguage)
              .fontSize(OrbitTokens.FONT_META)
              .fontFamily(OrbitTokens.FAMILY_MONO)
              .fontWeight(FontWeight.Medium)
              .fontColor(ORBIT_COLOR.fgMuted)
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .flexShrink(1)

            if (this.displayedLineCount >= 8) {
              Text($r('app.string.code_block_line_count', this.displayedLineCount))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .fontFeature('"tnum" 1')
                .maxLines(1)
                .flexShrink(0)
            }
          }
          .layoutWeight(1)
          .alignItems(VerticalAlign.Center)

          Button({ type: ButtonType.Circle, stateEffect: true }) {
            SymbolGlyph($r('sys.symbol.list_number'))
              .fontSize(16)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([
                this.effectiveShowLineNumbers
                  ? ORBIT_COLOR.fgPrimary
                  : ORBIT_COLOR.fgMuted
              ])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
          .width(OrbitTokens.HIT_COMPACT)
          .height(OrbitTokens.HIT_COMPACT)
          .padding(0)
          .backgroundColor(
            this.effectiveShowLineNumbers ? ORBIT_COLOR.subtleSurface : Color.Transparent
          )
          .accessibilitySelected(this.effectiveShowLineNumbers)
          .accessibilityText(
            this.effectiveShowLineNumbers
              ? $r('app.string.a11y_hide_line_numbers')
              : $r('app.string.a11y_show_line_numbers')
          )
          .onClick((): void => {
            guardClickAgainstDrawerSwipe((): void => {
              this.showLineNumbers = !this.showLineNumbers;
              this.store.triggerHapticPreset('selection');
            });
          }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)

          OrbitCopyIconButton({
            content: this.rawCode,
            accessibilityLabel: $r('app.string.action_copy'),
            buttonSize: OrbitTokens.HIT_COMPACT
          })
        }
        .width('100%')
        .constraintSize({ minHeight: 44 })
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_XS,
          top: OrbitTokens.SPACE_MICRO,
          bottom: OrbitTokens.SPACE_MICRO
        })
        .alignItems(VerticalAlign.Center)
        .border({
          width: { bottom: OrbitTokens.HAIRLINE },
          color: ORBIT_COLOR.hairline
        })
      }

      Row() {
        if (this.effectiveShowLineNumbers && this.visibleLineCount > 0) {
          Text(this.gutterLineNumbersText)
            .fontSize(OrbitTokens.FONT_META)
            .fontFamily(OrbitTokens.FAMILY_MONO)
            .fontColor(ORBIT_COLOR.fgMuted)
            .lineHeight(`${OrbitTokens.LINE_HEIGHT_CODE}fp`)
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
            .fontFeature('"tnum" 1')
            .textAlign(TextAlign.End)
            .copyOption(CopyOptions.None)
            .accessibilityLevel('no')
            .constraintSize({ minWidth: 34 })
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_SM,
              top: OrbitTokens.SPACE_MD,
              bottom: OrbitTokens.SPACE_MD
            })
            .border({
              width: { right: OrbitTokens.HAIRLINE },
              color: ORBIT_COLOR.hairline
            })
            .flexShrink(0)
        }

        Scroll(this.codeHScroller) {
          Column() {
            Text(undefined, { controller: this.textController })
              .fontFeature('"tnum" 1')
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
              .copyOption(CopyOptions.LocalDevice)
              .onAppear((): void => {
                this.isTextAttached = true;
                this.applyCodeStyledString(false);
              })
              .onDisAppear((): void => {
                this.isTextAttached = false;
                this.clearAppliedCache();
              })
          }
          .alignItems(HorizontalAlign.Start)
          .padding({
            left: (this.effectiveShowLineNumbers && this.visibleLineCount > 0)
              ? OrbitTokens.SPACE_SM
              : OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_MD,
            bottom: OrbitTokens.SPACE_MD
          })
        }
        .align(Alignment.TopStart)
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Auto)
        .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(18) })
        .onTouch((event: TouchEvent): void => {
          if (!this.inSheet) {
            handleOrbitHorizontalScrollTouch(event, this.codeHScroller);
          }
        })
        .onWillScroll(
          (xOffset: number, _yOffset: number, scrollState: ScrollState, scrollSource: ScrollSource): OffsetResult | void => {
            if (!this.inSheet) {
              return handleOrbitHorizontalWillScroll(xOffset, scrollState, scrollSource, this.codeHScroller);
            }
          }
        )
        .onDidScroll((xOffset: number, _yOffset: number, scrollState: ScrollState): void => {
          if (!this.inSheet) {
            handleOrbitHorizontalDidScroll(xOffset, scrollState);
          }
        })
        .layoutWeight(1)
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)

      if (this.hasTruncatedCodeLine) {
        Text($r('app.string.stage_output_truncated_hint', this.totalRawCharCount))
          .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
          .fontFeature('"tnum" 1')
          .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
          .width('100%')
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_XS,
            bottom: this.isCollapsibleCode ? OrbitTokens.SPACE_XS : OrbitTokens.SPACE_SM
          })
          .border({
            width: { top: OrbitTokens.HAIRLINE },
            color: ORBIT_COLOR.hairline
          })
      }

      if (this.isCollapsibleCode) {
        Button({ type: ButtonType.Normal, stateEffect: true }) {
          Row({ space: OrbitTokens.SPACE_XS }) {
            SymbolGlyph(
              this.codeExpanded
                ? $r('sys.symbol.chevron_up')
                : $r('sys.symbol.chevron_down')
            )
              .fontSize(12)
              .minFontScale(1)
              .maxFontScale(1)
              .fontColor([ORBIT_COLOR.fgSecondary])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)

            Text(
              this.codeExpanded
                ? $r('app.string.stage_code_collapse')
                : $r('app.string.git_show_all_lines', this.displayedLineCount)
            )
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary, FontWeight.Medium))
              .fontFeature('"tnum" 1')
              .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              .maxLines(1)
          }
          .alignItems(VerticalAlign.Center)
          .justifyContent(FlexAlign.Center)
        }
        .width('100%')
        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_XS,
          bottom: OrbitTokens.SPACE_XS
        })
        .backgroundColor(Color.Transparent)
        .border({
          width: { top: OrbitTokens.HAIRLINE },
          color: ORBIT_COLOR.hairline
        })
        .onClick((): void => {
          guardClickAgainstDrawerSwipe((): void => {
            this.codeExpanded = !this.codeExpanded;
            this.store.triggerHapticPreset('selection');
          });
        }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
      }
    }
    .width('100%')
    .backgroundColor(this.embedded ? Color.Transparent : ORBIT_COLOR.code)
    .borderRadius(this.embedded ? 0 : OrbitTokens.RADIUS_MD)
    .border(
      this.embedded
        ? { width: 0 }
        : {
            width: OrbitTokens.HAIRLINE,
            color: ORBIT_COLOR.hairline
          }
    )
    .clip(!this.embedded)
  }
}

/**
 * Reusable standalone MathBlock card (shared between flattened `StreamStage` rows and `RichMarkdownView`).
 */
