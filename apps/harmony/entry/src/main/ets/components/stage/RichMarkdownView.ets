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

const EMPTY_INLINE_SPANS: InlineSpanDto[] = [];
const EMPTY_HEADER_SPANS: OrbitInlineSpanModel[][] = [];
const UNKEYED_CODE_CACHE_MAX_CHARS: number = 65536;
const CODE_COLLAPSE_THRESHOLD_LINES: number = 30;
const CODE_COLLAPSED_VISIBLE_LINES: number = 24;
const MAX_DISPLAY_CODE_LINE_CHARS: number = 4096;
const TABLE_CELL_HPAD_VP: number = 10;
const TABLE_CELL_CHROME_VP: number = TABLE_CELL_HPAD_VP * 2 + 4;
const TABLE_MIN_COL_WIDTH_VP: number = 44;
const TABLE_SCROLL_MAX_COL_WIDTH_VP: number = 220;
const TABLE_SHORT_COL_THRESHOLD_VP: number = 104;
const TABLE_MAX_MEASURE_CHARS: number = 240;
const TABLE_MAX_SCALED_MEASURE_VP: number = 1200;
const TABLE_FALLBACK_VIEWPORT_WIDTH_VP: number = 390;
const TABLE_METRICS_FALLBACK_CACHE_CAP: number = 128;
const tableMetricsFallbackCache: Map<string, number[]> = new Map<string, number[]>();

export interface TableColumnMetrics {
  minVp: number;
  prefVp: number;
  maxVp: number;
}

interface TableCellCandidate {
  text: string;
  units: number;
  capsuleCount: number;
  predominantlyMono: boolean;
  hasBold: boolean;
}

interface TableRowScore {
  score: number;
  rowIndex: number;
}

interface TableRemainderEntry {
  colIndex: number;
  frac: number;
  tieWeight: number;
}
let latestStageHostContext: common.Context | undefined = undefined;

function recordStageHostContext(uiContext: UIContext): void {
  try {
    const ctx = uiContext.getHostContext();
    if (ctx !== undefined) {
      latestStageHostContext = ctx;
    }
  } catch (_err) {
    // Ignore when detached during recycle.
  }
}

export function clearStageHostContext(ctx?: common.Context): void {
  if (ctx === undefined || latestStageHostContext === ctx) {
    latestStageHostContext = undefined;
  }
}

function stripSyntheticInlinePadding(text: string): string {
  return stripInlineCodePadding(text);
}

function dispatchCachedMarkdownLink(
  href: string,
  hostId: string,
  cwd: string,
  baseFilePath: string = ''
): void {
  guardClickAgainstDrawerSwipe((): void => {
    const store = OrbitHarmonyStore.getInstance();
    openStageMarkdownLink(store, latestStageHostContext, href, hostId, cwd, baseFilePath);
  });
}

function dispatchCachedMathLightbox(tex: string, mathMl: string): void {
  guardClickAgainstDrawerSwipe((): void => {
    const store = OrbitHarmonyStore.getInstance();
    store.openMathLightbox(tex, mathMl, store.palette.isDark);
  });
}

function resolveHeadingFontSize(level: number): number {
  if (level === 1) {
    return 18;
  }
  if (level === 2) {
    return OrbitTokens.FONT_SHEET_TITLE;
  }
  if (level === 3) {
    return 14.5;
  }
  return OrbitTokens.FONT_BODY;
}

function resolveHeadingLineHeight(level: number): number {
  if (level === 1) {
    return 26;
  }
  if (level === 2) {
    return OrbitTokens.LINE_HEIGHT_HEADING;
  }
  if (level >= 3) {
    return OrbitTokens.LINE_HEIGHT_HEADING_SM;
  }
  return OrbitTokens.LINE_HEIGHT_PROSE;
}

function resolveHeadingFontWeight(level: number): FontWeight {
  if (level >= 1 && level <= 3) {
    return FontWeight.Bold;
  }
  if (level > 3) {
    return FontWeight.Medium;
  }
  return FontWeight.Normal;
}

function isNarrowAsciiCode(code: number): boolean {
  return (
    code === 0x20 || // ' '
    code === 0x21 || // '!'
    code === 0x27 || // '\''
    code === 0x28 || // '('
    code === 0x29 || // ')'
    code === 0x2C || // ','
    code === 0x2E || // '.'
    code === 0x2F || // '/'
    code === 0x31 || // '1'
    code === 0x3A || // ':'
    code === 0x3B || // ';'
    code === 0x49 || // 'I'
    code === 0x5B || // '['
    code === 0x5D || // ']'
    code === 0x60 || // '`'
    code === 0x69 || // 'i'
    code === 0x6C || // 'l'
    code === 0x7C    // '|'
  );
}

function isWideAsciiCode(code: number): boolean {
  return (
    code === 0x25 || // '%'
    code === 0x26 || // '&'
    code === 0x40 || // '@'
    code === 0x4D || // 'M'
    code === 0x57 || // 'W'
    code === 0x6D || // 'm'
    code === 0x77    // 'w'
  );
}

function estimateSingleLineDisplayUnits(text: string): number {
  let units: number = 0;
  for (let i = 0; i < text.length; i++) {
    const code: number = text.charCodeAt(i);
    if (
      (code >= 0x200B && code <= 0x200D) ||
      code === 0xFE0E ||
      code === 0xFE0F ||
      code === 0xFEFF ||
      code === 0x2009 ||
      code === 0x202F
    ) {
      continue;
    }
    if (code >= 0xD800 && code <= 0xDBFF && i + 1 < text.length) {
      const next: number = text.charCodeAt(i + 1);
      if (next >= 0xDC00 && next <= 0xDFFF) {
        units += 1.85;
        i += 1;
        continue;
      }
    }
    if ((code >= 0x2600 && code <= 0x27BF) || code >= 0x2E80) {
      units += 1.68;
    } else if (isNarrowAsciiCode(code)) {
      units += 0.55;
    } else if (isWideAsciiCode(code)) {
      units += 1.15;
    } else {
      units += 0.9;
    }
  }
  return units;
}

function longestLineOf(text: string): string {
  if (text.indexOf('\n') < 0 && text.indexOf('\r') < 0) {
    return text;
  }
  const lines: string[] = text.split(/\r\n|\r|\n/);
  let bestLine: string = '';
  let bestUnits: number = -1;
  for (let i = 0; i < lines.length; i++) {
    const lineUnits: number = estimateSingleLineDisplayUnits(lines[i]);
    if (lineUnits > bestUnits) {
      bestUnits = lineUnits;
      bestLine = lines[i];
    }
  }
  return bestLine;
}

function estimateDisplayUnits(text: string): number {
  if (text.length === 0) {
    return 0;
  }
  return estimateSingleLineDisplayUnits(longestLineOf(text));
}

function buildBodyCellCandidate(rawText: string, spans: InlineSpanDto[]): TableCellCandidate {
  if (spans.length === 0) {
    const line: string = longestLineOf(rawText).trim();
    return {
      text: line,
      units: estimateSingleLineDisplayUnits(line),
      capsuleCount: 0,
      predominantlyMono: false,
      hasBold: false
    };
  }
  let capsuleCount: number = 0;
  let monoChars: number = 0;
  let totalChars: number = 0;
  let hasBold: boolean = false;
  let hasMath: boolean = false;
  for (let i = 0; i < spans.length; i++) {
    const sp: InlineSpanDto = spans[i];
    const isMath: boolean = isInlineMathDto(sp);
    if (isMath) {
      hasMath = true;
      capsuleCount += 1;
      const pieceLen: number = sp.math_complex === true
        ? resolveInlineMathCapsulePiece().length
        : resolveInlineMathDtoDisplayText(sp).length;
      monoChars += pieceLen;
      totalChars += pieceLen;
    } else {
      const len: number = sp.text.length;
      totalChars += len;
      if (sp.inline_code) {
        capsuleCount += 1;
        monoChars += len;
      }
    }
    if (sp.bold) {
      hasBold = true;
    }
  }
  let displayText: string = rawText;
  if (hasMath || rawText.length === 0) {
    let joined: string = '';
    for (let i = 0; i < spans.length; i++) {
      const sp: InlineSpanDto = spans[i];
      if (isInlineMathDto(sp)) {
        joined += sp.math_complex === true
          ? resolveInlineMathCapsulePiece()
          : resolveInlineMathDtoDisplayText(sp);
      } else {
        joined += sp.text;
      }
    }
    displayText = joined;
  }
  const line: string = longestLineOf(displayText).trim();
  return {
    text: line,
    units: estimateSingleLineDisplayUnits(line),
    capsuleCount: capsuleCount,
    predominantlyMono: totalChars > 0 && monoChars * 2 >= totalChars,
    hasBold: hasBold
  };
}

function scoreBodyCellForRanking(rawText: string, spans: InlineSpanDto[]): number {
  if (spans.length === 0) {
    const trimmed: string = rawText.trim();
    return trimmed.length === 0 ? 0 : estimateDisplayUnits(trimmed);
  }
  const cand: TableCellCandidate = buildBodyCellCandidate(rawText, spans);
  if (cand.text.length === 0) {
    return 0;
  }
  const monoFactor: number = cand.predominantlyMono ? 1.08 : 1.0;
  return cand.units * monoFactor + cand.capsuleCount * 0.5;
}

function buildHeaderCellCandidate(rawText: string, spans: OrbitInlineSpanModel[]): TableCellCandidate {
  if (spans.length === 0) {
    const line: string = longestLineOf(rawText).trim();
    return {
      text: line,
      units: estimateSingleLineDisplayUnits(line),
      capsuleCount: 0,
      predominantlyMono: false,
      hasBold: true
    };
  }
  let capsuleCount: number = 0;
  let monoChars: number = 0;
  let totalChars: number = 0;
  let hasMath: boolean = false;
  for (let i = 0; i < spans.length; i++) {
    const sp: OrbitInlineSpanModel = spans[i];
    if (isInlineMathModel(sp)) {
      hasMath = true;
      capsuleCount += 1;
      const pieceLen: number = sp.mathComplex
        ? resolveInlineMathModelCapsuleText(sp).length
        : resolveInlineMathModelDisplayText(sp).length;
      monoChars += pieceLen;
      totalChars += pieceLen;
    } else {
      const len: number = sp.text.length;
      totalChars += len;
      if (sp.inlineCode) {
        capsuleCount += 1;
        monoChars += len;
      }
    }
  }
  let displayText: string = rawText;
  if (hasMath || rawText.length === 0) {
    let joined: string = '';
    for (let i = 0; i < spans.length; i++) {
      const sp: OrbitInlineSpanModel = spans[i];
      if (isInlineMathModel(sp)) {
        joined += sp.mathComplex
          ? resolveInlineMathModelCapsuleText(sp)
          : resolveInlineMathModelDisplayText(sp);
      } else {
        joined += sp.text;
      }
    }
    displayText = joined;
  }
  const line: string = longestLineOf(displayText).trim();
  return {
    text: line,
    units: estimateSingleLineDisplayUnits(line),
    capsuleCount: capsuleCount,
    predominantlyMono: totalChars > 0 && monoChars * 2 >= totalChars,
    hasBold: true
  };
}

function measureTableCellContentVp(
  uiCtx: UIContext | null,
  cand: TableCellCandidate,
  clampedScale: number,
  isHeader: boolean
): number {
  const text: string = cand.text;
  if (text.length === 0) {
    return 0;
  }
  const capsuleCushionVp: number = cand.capsuleCount * 4.0 * clampedScale;
  const weight: FontWeight = (isHeader || cand.hasBold)
    ? FontWeight.Bold
    : (cand.predominantlyMono ? FontWeight.Medium : FontWeight.Normal);
  if (uiCtx !== null) {
    try {
      const truncated: boolean = text.length > TABLE_MAX_MEASURE_CHARS;
      const sample: string = truncated ? text.slice(0, TABLE_MAX_MEASURE_CHARS) : text;
      const opts: MeasureOptions = {
        textContent: sample,
        fontSize: `${OrbitTokens.FONT_META * clampedScale}vp`,
        fontWeight: weight,
        maxLines: 1
      };
      if (cand.predominantlyMono) {
        opts.fontFamily = OrbitTokens.FAMILY_MONO;
      }
      const measuredW: Length | undefined = uiCtx.getMeasureUtils().measureTextSize(opts).width;
      if (typeof measuredW === 'number' && Number.isFinite(measuredW) && measuredW >= 0) {
        let widthVp: number = uiCtx.px2vp(measuredW);
        if (Number.isFinite(widthVp) && widthVp >= 0) {
          if (truncated) {
            widthVp = Math.min(
              TABLE_MAX_SCALED_MEASURE_VP,
              widthVp * (text.length / TABLE_MAX_MEASURE_CHARS)
            );
          }
          const monoMixFactor: number = (!cand.predominantlyMono && cand.capsuleCount > 0) ? 1.04 : 1.0;
          return Math.ceil(widthVp * monoMixFactor + capsuleCushionVp);
        }
      }
    } catch (_err) {
      // Fall through to character-unit fallback when UIContext is detached.
    }
  }
  const monoFactor: number = cand.predominantlyMono ? 1.08 : 1.0;
  const weightFactor: number = isHeader ? 1.06 : (cand.hasBold ? 1.04 : 1.0);
  const estVp: number = cand.units * 7.2 * clampedScale * monoFactor * weightFactor + capsuleCushionVp;
  return Math.ceil(Math.min(TABLE_MAX_SCALED_MEASURE_VP, estVp));
}

function distributeIntegerRemainder(
  intWidths: number[],
  floatWidths: number[],
  tieWeights: number[],
  indices: number[],
  targetSum: number
): void {
  let currentSum: number = 0;
  for (let i = 0; i < intWidths.length; i++) {
    currentSum += intWidths[i];
  }
  let leftover: number = targetSum - currentSum;
  if (leftover <= 0 || indices.length === 0) {
    return;
  }
  const entries: TableRemainderEntry[] = [];
  for (let i = 0; i < indices.length; i++) {
    const col: number = indices[i];
    entries.push({
      colIndex: col,
      frac: floatWidths[col] - intWidths[col],
      tieWeight: tieWeights[col]
    });
  }
  entries.sort((a: TableRemainderEntry, b: TableRemainderEntry): number => {
    const fracDiff: number = b.frac - a.frac;
    if (Math.abs(fracDiff) > 1e-6) {
      return fracDiff;
    }
    const weightDiff: number = b.tieWeight - a.tieWeight;
    if (Math.abs(weightDiff) > 1e-6) {
      return weightDiff;
    }
    return b.colIndex - a.colIndex;
  });
  let cursor: number = 0;
  while (leftover > 0) {
    intWidths[entries[cursor].colIndex] += 1;
    leftover -= 1;
    cursor = (cursor + 1) % entries.length;
  }
}

function expandWidthsToViewport(
  baseWidths: number[],
  viewport: number,
  shortThresholdVp: number
): number[] {
  const n: number = baseWidths.length;
  const result: number[] = [];
  let sumBase: number = 0;
  for (let c = 0; c < n; c++) {
    const w: number = Math.max(1, Math.ceil(baseWidths[c]));
    result.push(w);
    sumBase += w;
  }
  let extra: number = viewport - sumBase;
  if (extra <= 0 || n === 0) {
    return result;
  }
  const compactIndices: number[] = [];
  const flexIndices: number[] = [];
  for (let c = 0; c < n; c++) {
    if (result[c] > shortThresholdVp) {
      flexIndices.push(c);
    } else {
      compactIndices.push(c);
    }
  }
  let targetIndices: number[] = flexIndices;
  if (compactIndices.length > 0 && flexIndices.length > 0) {
    const compactShareEach: number = Math.min(
      16,
      Math.floor((extra * 0.15) / compactIndices.length)
    );
    if (compactShareEach > 0) {
      for (let i = 0; i < compactIndices.length; i++) {
        result[compactIndices[i]] += compactShareEach;
      }
      extra -= compactShareEach * compactIndices.length;
    }
  } else {
    targetIndices = [];
    for (let c = 0; c < n; c++) {
      targetIndices.push(c);
    }
  }
  if (extra <= 0 || targetIndices.length === 0) {
    return result;
  }
  let weightSum: number = 0;
  for (let i = 0; i < targetIndices.length; i++) {
    weightSum += result[targetIndices[i]];
  }
  const floatWidths: number[] = [];
  const tieWeights: number[] = [];
  for (let c = 0; c < n; c++) {
    floatWidths.push(result[c]);
    tieWeights.push(result[c]);
  }
  for (let i = 0; i < targetIndices.length; i++) {
    const col: number = targetIndices[i];
    const share: number = weightSum > 0
      ? (extra * result[col]) / weightSum
      : extra / targetIndices.length;
    const exact: number = result[col] + share;
    floatWidths[col] = exact;
    result[col] = Math.floor(exact);
  }
  distributeIntegerRemainder(result, floatWidths, tieWeights, targetIndices, viewport);
  return result;
}

function waterFillWidths(
  floatWidths: number[],
  targets: number[],
  remaining: number,
  exponent: number
): number {
  const n: number = floatWidths.length;
  let rem: number = remaining;
  for (let round = 0; round < n && rem > 1e-4; round++) {
    let sumW: number = 0;
    const weights: number[] = [];
    for (let c = 0; c < n; c++) {
      const need: number = targets[c] - floatWidths[c];
      if (need > 1e-4) {
        const w: number = Math.pow(need, exponent);
        weights.push(w);
        sumW += w;
      } else {
        weights.push(0);
      }
    }
    if (sumW <= 1e-6) {
      break;
    }
    let consumed: number = 0;
    let cappedAny: boolean = false;
    for (let c = 0; c < n; c++) {
      if (weights[c] <= 0) {
        continue;
      }
      const need: number = targets[c] - floatWidths[c];
      const alloc: number = (rem * weights[c]) / sumW;
      if (alloc >= need) {
        floatWidths[c] = targets[c];
        consumed += need;
        cappedAny = true;
      } else {
        floatWidths[c] += alloc;
        consumed += alloc;
      }
    }
    rem -= consumed;
    if (!cappedAny) {
      break;
    }
  }
  return rem;
}

/**
 * Browser-like two-stage adaptive column sizing (`table-layout: auto`):
 * 1. Narrow tables (`sum(maxVp) <= viewport`) fill 100% width while shielding short columns from bloat.
 * 2. Medium tables (all fittable 2-col, 3-col up to 1.45x, 4+-col up to 1.18x) fit the viewport cleanly
 *    via concave water-filling (`need^0.72`) with zero horizontal scrolling.
 * 3. Genuinely wide tables scroll horizontally with a viewport-relative column cap so ~1.75+ columns
 *    remain visible simultaneously.
 */
export function resolveAdaptiveTableColumnWidths(
  metrics: TableColumnMetrics[],
  viewportWidthVp: number,
  fontScale: number = 1.0
): number[] {
  const n: number = metrics.length;
  if (n === 0) {
    return [];
  }
  const safeViewport: number = Number.isFinite(viewportWidthVp) && viewportWidthVp > 0
    ? viewportWidthVp
    : TABLE_FALLBACK_VIEWPORT_WIDTH_VP;
  const viewport: number = Math.max(240, Math.floor(safeViewport));
  if (n === 1) {
    return [viewport];
  }

  const safeScale: number = Number.isFinite(fontScale) ? fontScale : 1.0;
  const clampedScale: number = Math.max(1.0, Math.min(2.0, safeScale));
  const capScale: number = 1.0 + (clampedScale - 1.0) * 0.5;
  const shortThresholdVp: number = TABLE_SHORT_COL_THRESHOLD_VP * capScale;

  const mins: number[] = [];
  const prefs: number[] = [];
  const maxs: number[] = [];
  let sumMin: number = 0;
  let sumPref: number = 0;
  let sumMax: number = 0;
  for (let c = 0; c < n; c++) {
    const m: TableColumnMetrics = metrics[c];
    const rawMin: number = Number.isFinite(m.minVp) ? m.minVp : TABLE_MIN_COL_WIDTH_VP;
    const rawMax: number = Number.isFinite(m.maxVp) ? m.maxVp : rawMin;
    const rawPref: number = Number.isFinite(m.prefVp) ? m.prefVp : rawMax;
    const minV: number = Math.max(1, Math.ceil(rawMin));
    const maxV: number = Math.max(minV, Math.ceil(rawMax));
    const prefV: number = Math.min(maxV, Math.max(minV, Math.ceil(rawPref)));
    mins.push(minV);
    prefs.push(prefV);
    maxs.push(maxV);
    sumMin += minV;
    sumPref += prefV;
    sumMax += maxV;
  }

  // Case 1: entire table fits naturally without wrapping any cell.
  if (sumMax <= viewport) {
    return expandWidthsToViewport(maxs, viewport, shortThresholdVp);
  }

  // Case 2: fit to viewport without horizontal scroll via concave water-filling.
  const canFitViewport: boolean =
    sumMin <= viewport && (
      n === 2 ||
      (n === 3 && sumPref <= viewport * 1.45) ||
      (n >= 4 && sumPref <= viewport * 1.18)
    );
  if (canFitViewport) {
    const floatWidths: number[] = [];
    const allIndices: number[] = [];
    for (let c = 0; c < n; c++) {
      floatWidths.push(mins[c]);
      allIndices.push(c);
    }
    let remaining: number = viewport - sumMin;
    remaining = waterFillWidths(floatWidths, prefs, remaining, 0.72);
    if (remaining > 1e-4) {
      remaining = waterFillWidths(floatWidths, maxs, remaining, 0.72);
    }
    const intWidths: number[] = [];
    for (let c = 0; c < n; c++) {
      intWidths.push(Math.max(mins[c], Math.floor(floatWidths[c])));
    }
    distributeIntegerRemainder(intWidths, floatWidths, maxs, allIndices, viewport);
    return intWidths;
  }

  // Case 3: horizontal scroll for genuinely wide tables with viewport-relative cap.
  const ratio: number = n === 3 ? 0.58 : 0.56;
  const scrollCapVp: number = Math.min(
    Math.round(TABLE_SCROLL_MAX_COL_WIDTH_VP * capScale),
    Math.floor(viewport * ratio)
  );
  const scrollWidths: number[] = [];
  let sumScroll: number = 0;
  for (let c = 0; c < n; c++) {
    const colCap: number = Math.max(mins[c], scrollCapVp);
    const w: number = Math.round(Math.min(Math.max(mins[c], prefs[c]), colCap));
    scrollWidths.push(w);
    sumScroll += w;
  }
  if (sumScroll < viewport) {
    return expandWidthsToViewport(scrollWidths, viewport, shortThresholdVp);
  }
  return scrollWidths;
}

function packTableColumnMetrics(metrics: TableColumnMetrics[]): number[] {
  const flat: number[] = [];
  for (let i = 0; i < metrics.length; i++) {
    flat.push(metrics[i].minVp);
    flat.push(metrics[i].prefVp);
    flat.push(metrics[i].maxVp);
  }
  return flat;
}

function unpackTableColumnMetrics(flat: number[], colCount: number): TableColumnMetrics[] | null {
  if (flat.length !== colCount * 3) {
    return null;
  }
  const out: TableColumnMetrics[] = [];
  for (let i = 0; i < colCount; i++) {
    const base: number = i * 3;
    out.push({
      minVp: flat[base],
      prefVp: flat[base + 1],
      maxVp: flat[base + 2]
    });
  }
  return out;
}

function writeFallbackTableMetricsCache(key: string, flat: number[]): void {
  if (tableMetricsFallbackCache.has(key)) {
    tableMetricsFallbackCache.delete(key);
  } else if (tableMetricsFallbackCache.size >= TABLE_METRICS_FALLBACK_CACHE_CAP) {
    const oldest = tableMetricsFallbackCache.keys().next();
    if (!oldest.done) {
      tableMetricsFallbackCache.delete(oldest.value);
    }
  }
  tableMetricsFallbackCache.set(key, flat);
}

function computeInitialTableViewportWidthVp(windowWidthVp: number): number {
  const safeWidth: number = Number.isFinite(windowWidthVp) && windowWidthVp > 0
    ? windowWidthVp
    : TABLE_FALLBACK_VIEWPORT_WIDTH_VP;
  return Math.min(
    OrbitTokens.STAGE_MAX_READING_WIDTH,
    Math.max(280, Math.floor(safeWidth - OrbitTokens.SPACE_LG * 2))
  );
}

function resolveClampedTableFontScale(uiContext: UIContext): number {
  try {
    const rawCtx = uiContext.getHostContext();
    if (rawCtx !== undefined) {
      const uiAbilityCtx = rawCtx as common.UIAbilityContext;
      const rawScale = uiAbilityCtx.config?.fontSizeScale;
      if (rawScale !== undefined && Number.isFinite(rawScale) && rawScale > 0) {
        return Math.max(1.0, Math.min(1.6, rawScale));
      }
    }
  } catch (_err) {
    // Fall back cleanly when host context is detached.
  }
  return 1.0;
}

function isInlineMathDto(sp: InlineSpanDto): boolean {
  return (
    (sp.math_ml !== undefined && sp.math_ml !== null && sp.math_ml.length > 0) ||
    (sp.math_unicode !== undefined && sp.math_unicode !== null && sp.math_unicode.length > 0) ||
    sp.math_complex === true
  );
}

function isInlineMathModel(sp: OrbitInlineSpanModel): boolean {
  return sp.mathMl.length > 0 || sp.mathUnicode.length > 0 || sp.mathComplex;
}

function resolveInlineMathDtoDisplayText(sp: InlineSpanDto): string {
  if (sp.math_unicode !== undefined && sp.math_unicode !== null && sp.math_unicode.length > 0) {
    return sp.math_unicode;
  }
  return sp.text;
}

function resolveInlineMathModelDisplayText(sp: OrbitInlineSpanModel): string {
  return sp.mathUnicode.length > 0 ? sp.mathUnicode : sp.text;
}

function resolveInlineMathModelCapsuleText(sp: OrbitInlineSpanModel): string {
  return sp.mathCapsulePiece.length > 0 ? sp.mathCapsulePiece : resolveInlineMathCapsulePiece();
}

function hashTableSpanKey(cIdx: number, sIdx: number, sp: InlineSpanDto): string {
  let h = 2166136261;
  for (let i = 0; i < sp.text.length; i++) {
    h = Math.imul((h ^ sp.text.charCodeAt(i)) >>> 0, 16777619) >>> 0;
  }
  const hasMathMl = sp.math_ml !== undefined && sp.math_ml !== null && sp.math_ml.length > 0;
  const mathUni = sp.math_unicode ?? '';
  const flags =
    (sp.bold ? 1 : 0) |
    (sp.italic ? 2 : 0) |
    (sp.strikethrough ? 4 : 0) |
    (sp.inline_code ? 8 : 0) |
    (sp.math_complex === true ? 16 : 0) |
    (hasMathMl ? 32 : 0);
  return `tc_${cIdx}_${sIdx}_${flags}_${sp.text.length}_${mathUni.length}_${h.toString(36)}_${sp.link_url ?? ''}`;
}

function hashTableHeaderSpanKey(cIdx: number, sIdx: number, sp: OrbitInlineSpanModel): string {
  let h = 2166136261;
  for (let i = 0; i < sp.text.length; i++) {
    h = Math.imul((h ^ sp.text.charCodeAt(i)) >>> 0, 16777619) >>> 0;
  }
  const flags =
    (sp.bold ? 1 : 0) |
    (sp.italic ? 2 : 0) |
    (sp.strikethrough ? 4 : 0) |
    (sp.inlineCode ? 8 : 0) |
    (sp.mathComplex ? 16 : 0) |
    (sp.mathMl.length > 0 ? 32 : 0);
  return `thc_${cIdx}_${sIdx}_${flags}_${sp.text.length}_${sp.mathUnicode.length}_${h.toString(36)}_${sp.href}`;
}

function headerCellHasRichFormatting(spans: OrbitInlineSpanModel[]): boolean {
  for (let i = 0; i < spans.length; i++) {
    const sp = spans[i];
    if (
      sp.href.length > 0 ||
      sp.italic ||
      sp.strikethrough ||
      sp.inlineCode ||
      isInlineMathModel(sp)
    ) {
      return true;
    }
  }
  return false;
}

function joinInlineSpanModelTexts(spans: OrbitInlineSpanModel[]): string {
  let out: string = '';
  for (let i = 0; i < spans.length; i++) {
    const sp = spans[i];
    if (isInlineMathModel(sp) && !sp.mathComplex && sp.mathUnicode.length > 0) {
      out += sp.mathUnicode;
    } else {
      out += sp.text;
    }
  }
  return out;
}

export function extractRichHeaderSpans(cells: InlineSpanDto[][]): OrbitInlineSpanModel[][] {
  if (cells.length === 0) {
    return EMPTY_HEADER_SPANS;
  }
  let anyRich: boolean = false;
  for (let c = 0; c < cells.length && !anyRich; c++) {
    const spans = cells[c];
    for (let s = 0; s < spans.length; s++) {
      const sp = spans[s];
      if (
        (sp.link_url !== null && sp.link_url.length > 0) ||
        sp.italic ||
        sp.strikethrough ||
        sp.inline_code ||
        isInlineMathDto(sp)
      ) {
        anyRich = true;
        break;
      }
    }
  }
  if (!anyRich) {
    return EMPTY_HEADER_SPANS;
  }
  const out: OrbitInlineSpanModel[][] = [];
  for (let c = 0; c < cells.length; c++) {
    const dtoSpans = cells[c];
    const cellModels: OrbitInlineSpanModel[] = [];
    for (let s = 0; s < dtoSpans.length; s++) {
      cellModels.push(new OrbitInlineSpanModel(`th_${c}_${s}`, dtoSpans[s]));
    }
    out.push(cellModels);
  }
  return out;
}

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
function openStageMarkdownLink(
  store: OrbitHarmonyStore,
  hostContext: common.Context | undefined,
  href: string,
  hostIdOverride: string = '',
  cwdOverride: string = '',
  baseFilePath: string = ''
): void {
  const target = parseStageLinkTarget(href);
  if (target === null) {
    return;
  }
  if (target.kind === 'anchor') {
    store.showToastResource($r('app.string.stage_anchor_not_supported'), false);
    return;
  }
  const effectiveHostId = hostIdOverride.trim().length > 0
    ? hostIdOverride.trim()
    : store.selectedHostId.trim();
  const effectiveCwd = resolveScopedCwd(effectiveHostId, cwdOverride, store.selectedHostId, store.activeCwd);
  if (target.kind === 'file') {
    const cachedFiles = store.getCachedWorkspaceFilesForScope(effectiveHostId, effectiveCwd);
    const resolvedPath = resolveStageFileLinkPath(
      target.rawPath,
      effectiveCwd,
      cachedFiles,
      baseFilePath.length > 0 ? baseFilePath : undefined
    );
    if (resolvedPath.length > 0) {
      store.openFileExplorerScoped(
        effectiveHostId,
        effectiveCwd,
        resolvedPath,
        target.startLine,
        target.endLine
      );
      return;
    }
  }
  if (
    target.kind === 'external' &&
    openExternalLinkSmart(
      hostContext,
      target.url,
      (url: string): void => {
        store.openExternalBrowserUrl(url);
      },
      'smart',
      (): void => {
        store.copyToClipboard(href, $r('app.string.stage_copied_link'));
      }
    )
  ) {
    return;
  }
  store.copyToClipboard(href, $r('app.string.stage_copied_link'));
}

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
@ComponentV2
export struct OrbitMathBlockCard {
  @Param @Require block: OrbitRichBlockModel;
  @Param inSheet: boolean = false;

  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly mathHScroller: Scroller = new Scroller();
  private lastBlockKey: string = '';

  @Computed
  get rawLatexSource(): string {
    return this.block.mathTex.length > 0 ? this.block.mathTex : this.block.plainText;
  }

  private openFormulaLightbox(): void {
    this.store.openMathLightbox(
      this.rawLatexSource,
      this.block.mathMl,
      this.store.palette.isDark
    );
  }

  aboutToAppear(): void {
    this.lastBlockKey = this.block.blockKey;
  }

  aboutToReuse(): void {
    const nextKey = this.block.blockKey;
    if (nextKey !== this.lastBlockKey) {
      this.lastBlockKey = nextKey;
      try {
        this.mathHScroller.scrollTo({ xOffset: 0, yOffset: 0 });
      } catch (_err) {
        // Ignore when scroller is detached during recycle.
      }
    }
  }

  @Monitor('block')
  onMathBlockChanged(_mon: IMonitor): void {
    const nextKey = this.block.blockKey;
    if (nextKey !== this.lastBlockKey) {
      this.lastBlockKey = nextKey;
      try {
        this.mathHScroller.scrollTo({ xOffset: 0, yOffset: 0 });
      } catch (_err) {
        // Ignore when scroller is detached during recycle.
      }
    }
  }

  build() {
    if (this.block.mathUnicode.length > 0) {
      Column() {
        Row({ space: OrbitTokens.SPACE_XS }) {
          Text($r('app.string.math_block_label'))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted, FontWeight.Medium))
          Blank()
          if (this.rawLatexSource.length > 0) {
            OrbitCopyIconButton({
              content: this.rawLatexSource,
              accessibilityLabel: $r('app.string.action_copy'),
              buttonSize: OrbitTokens.HIT_COMPACT
            })
          }
          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Row({ space: 4 }) {
              Text($r('app.string.action_expand'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.accentPrimary, FontWeight.Medium))
                .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
              SymbolGlyph($r('sys.symbol.arrow_up_left_and_arrow_down_right'))
                .fontSize(12)
                .minFontScale(1)
                .maxFontScale(1)
                .fontColor([ORBIT_COLOR.accentPrimary])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            }
            .alignItems(VerticalAlign.Center)
          }
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
          .padding({
            left: OrbitTokens.SPACE_SM,
            right: OrbitTokens.SPACE_SM,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .backgroundColor(ORBIT_COLOR.subtleSurface)
          .accessibilityText($r('app.string.a11y_open_formula_lightbox'))
          .onClick((): void => {
            guardClickAgainstDrawerSwipe((): void => {
              this.openFormulaLightbox();
            });
          }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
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

        Scroll(this.mathHScroller) {
          Text(this.block.mathUnicode)
            .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary))
            .fontFeature('"tnum" 1')
            .lineHeight(`${OrbitTokens.LINE_HEIGHT_CODE}fp`)
            .padding(OrbitTokens.SPACE_MD)
            .copyOption(CopyOptions.LocalDevice)
        }
        .align(Alignment.TopStart)
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Auto)
        .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(18) })
        .onTouch((event: TouchEvent): void => {
          if (!this.inSheet) {
            handleOrbitHorizontalScrollTouch(event, this.mathHScroller);
          }
        })
        .onWillScroll(
          (xOffset: number, _yOffset: number, scrollState: ScrollState, scrollSource: ScrollSource): OffsetResult | void => {
            if (!this.inSheet) {
              return handleOrbitHorizontalWillScroll(xOffset, scrollState, scrollSource, this.mathHScroller);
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
      .backgroundColor(ORBIT_COLOR.code)
      .borderRadius(OrbitTokens.RADIUS_MD)
      .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      .clip(true)
      .alignItems(HorizontalAlign.Start)
    } else {
      Row({ space: OrbitTokens.SPACE_XS }) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          Text($r('app.string.math_block_label'))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.accentPrimary, FontWeight.Bold))
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .padding({
              left: OrbitTokens.SPACE_SM,
              right: OrbitTokens.SPACE_SM,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .backgroundColor(ORBIT_COLOR.accentPrimarySoft)
            .borderRadius(999)

          Text(
            this.block.mathTex.length > 0
              ? this.block.mathTex
              : $r('app.string.math_complex_formula')
          )
            .fontSize(OrbitTokens.FONT_META)
            .fontFamily(OrbitTokens.FAMILY_MONO)
            .fontWeight(FontWeight.Normal)
            .fontColor(ORBIT_COLOR.fgSecondary)
            .fontFeature('"tnum" 1')
            .maxFontScale(OrbitTokens.MAX_FONT_SCALE_CHROME)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
        .layoutWeight(1)
        .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })
        .alignItems(VerticalAlign.Center)
        .accessibilityText($r('app.string.a11y_open_formula_lightbox'))
        .onClick((): void => {
          guardClickAgainstDrawerSwipe((): void => {
            this.openFormulaLightbox();
          });
        }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)

        if (this.rawLatexSource.length > 0) {
          OrbitCopyIconButton({
            content: this.rawLatexSource,
            accessibilityLabel: $r('app.string.action_copy'),
            buttonSize: OrbitTokens.HIT_COMPACT
          })
        }

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          SymbolGlyph($r('sys.symbol.arrow_up_left_and_arrow_down_right'))
            .fontSize(14)
            .minFontScale(1)
            .maxFontScale(1)
            .fontColor([ORBIT_COLOR.accentPrimary])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(OrbitTokens.HIT_COMPACT)
        .height(OrbitTokens.HIT_COMPACT)
        .padding(0)
        .backgroundColor(Color.Transparent)
        .accessibilityText($r('app.string.a11y_open_formula_lightbox'))
        .onClick((): void => {
          guardClickAgainstDrawerSwipe((): void => {
            this.openFormulaLightbox();
          });
        }, ORBIT_CLICK_DISTANCE_THRESHOLD_VP)
      }
      .width('100%')
      .constraintSize({ minHeight: OrbitTokens.HIT_MIN })
      .padding({
        left: OrbitTokens.SPACE_MD,
        right: OrbitTokens.SPACE_XS,
        top: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
      .backgroundColor(ORBIT_COLOR.code)
      .borderRadius(OrbitTokens.RADIUS_MD)
      .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      .alignItems(VerticalAlign.Center)
    }
  }
}

@ComponentV2
export struct OrbitInlineMediaCard {
  @Param @Require block: OrbitRichBlockModel;
  @Param hostId: string = '';
  @Param cwd: string = '';

  @Local private resolvedUri: string = '';
  @Local private imageFailed: boolean = false;
  private readonly store: OrbitHarmonyStore = orbitRuntime();

  aboutToAppear(): void {
    this.resolveMediaSource();
  }

  aboutToReuse(): void {
    this.resolveMediaSource();
  }

  @Monitor('block.mediaUrl', 'hostId', 'cwd')
  onMediaInputsChanged(_mon: IMonitor): void {
    this.resolveMediaSource();
  }

  private effectiveHostId(): string {
    const clean = this.hostId.trim();
    return clean.length > 0 ? clean : this.store.selectedHostId.trim();
  }

  private effectiveCwd(): string {
    return resolveScopedCwd(this.effectiveHostId(), this.cwd, this.store.selectedHostId, this.store.activeCwd);
  }

  private normalizedKind(): 'image' | 'video' | 'audio' | 'pdf' {
    const k = this.block.mediaKind.trim().toLowerCase();
    if (k === 'video' || k === 'audio' || k === 'pdf') {
      return k;
    }
    const inferred = inferMediaModalityFromPath(this.block.mediaUrl);
    if (inferred === 'image' || inferred === 'video' || inferred === 'audio' || inferred === 'pdf') {
      return inferred;
    }
    return 'image';
  }

  private displayTitle(): string {
    const cleanAlt = this.block.mediaAlt.trim();
    if (cleanAlt.length > 0) {
      return cleanAlt;
    }
    const raw = this.block.mediaUrl.trim();
    const slash = raw.lastIndexOf('/');
    return slash >= 0 && slash < raw.length - 1 ? raw.substring(slash + 1) : raw;
  }

  private resolveMediaSource(): void {
    this.imageFailed = false;
    const raw = this.block.mediaUrl.trim();
    if (raw.length === 0) {
      this.resolvedUri = '';
      return;
    }
    const lower = raw.toLowerCase();
    if (lower.startsWith('http://') || lower.startsWith('https://') || lower.startsWith('data:')) {
      this.resolvedUri = raw;
      return;
    }
    const resolved = this.store.resolveMediaUrl(this.effectiveHostId(), this.effectiveCwd(), raw);
    this.resolvedUri = resolved !== null ? resolved.url : '';
  }

  build() {
    Column({ space: 4 }) {
      if (this.normalizedKind() === 'image') {
        if (this.resolvedUri.length > 0 && !this.imageFailed) {
          Image(this.resolvedUri)
            .width('100%')
            .constraintSize({ maxHeight: 300 })
            .objectFit(ImageFit.Contain)
            .borderRadius(OrbitTokens.RADIUS_MD)
            .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
            .backgroundColor(ORBIT_COLOR.code)
            .onError(() => {
              this.imageFailed = true;
            })
            .onClick(() => {
              this.store.openImageViewerModal(this.resolvedUri, this.displayTitle());
            })
        } else {
          Row({ space: OrbitTokens.SPACE_SM }) {
            OrbitIcon({
              icon: $r('sys.symbol.picture'),
              iconSize: 16,
              iconColor: ORBIT_COLOR.fgSecondary
            })
            Column({ space: 2 }) {
              Text(this.displayTitle())
                .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Text($r('app.string.media_tap_preview'))
                .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
                .maxLines(1)
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
          }
          .width('100%')
          .padding(OrbitTokens.SPACE_SM)
          .backgroundColor(ORBIT_COLOR.code)
          .borderRadius(OrbitTokens.RADIUS_MD)
          .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
          .onClick(() => {
            if (this.resolvedUri.length > 0) {
              this.store.openImageViewerModal(this.resolvedUri, this.displayTitle());
            } else {
              this.store.openSidePanelFileTab(this.effectiveHostId(), this.effectiveCwd(), this.block.mediaUrl);
            }
          })
        }
        if (this.block.mediaAlt.trim().length > 0) {
          Text(this.block.mediaAlt.trim())
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      } else {
        Row({ space: OrbitTokens.SPACE_SM }) {
          Stack({ alignContent: Alignment.Center }) {
            OrbitIcon({
              icon: this.normalizedKind() === 'video'
                ? $r('sys.symbol.play')
                : (this.normalizedKind() === 'audio'
                  ? OrbitGlyph.MUSIC
                  : $r('sys.symbol.doc_text')),
              iconSize: 16,
              iconColor: this.normalizedKind() === 'video' ? ORBIT_COLOR.terminalFg : ORBIT_COLOR.fgSecondary
            })
          }
          .width(this.normalizedKind() === 'video' ? 48 : 34)
          .height(36)
          .borderRadius(OrbitTokens.RADIUS_SM)
          .backgroundColor(this.normalizedKind() === 'video' ? ORBIT_COLOR.overlayPillBg : ORBIT_COLOR.elevated)

          Column({ space: 2 }) {
            Text(this.displayTitle())
              .attributeModifier(orbitTextSubhead(ORBIT_COLOR.fgPrimary))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(
              this.normalizedKind() === 'video'
                ? $r('app.string.media_tap_play_video')
                : (this.normalizedKind() === 'audio'
                  ? $r('app.string.media_tap_play_audio')
                  : $r('app.string.media_tap_view_pdf'))
            )
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
              .maxLines(1)
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)

          OrbitIcon({
            icon: $r('sys.symbol.chevron_right'),
            iconSize: 14,
            iconColor: ORBIT_COLOR.fgMuted
          })
        }
        .width('100%')
        .padding(OrbitTokens.SPACE_SM)
        .backgroundColor(ORBIT_COLOR.code)
        .borderRadius(OrbitTokens.RADIUS_MD)
        .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
        .onClick(() => {
          const kind = this.normalizedKind();
          if ((kind === 'video' || kind === 'audio') && this.resolvedUri.length > 0) {
            this.store.openMediaViewerModal(this.resolvedUri, this.displayTitle(), kind);
          } else {
            this.store.openSidePanelFileTab(this.effectiveHostId(), this.effectiveCwd(), this.block.mediaUrl, null, null, true);
          }
        })
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}

/**
 * Pure core-driven rich Markdown renderer used by modal sheets, agent cards, and subagent views.
 * Main `StreamStage` flattens blocks directly into virtualized `ListItem` rows while sharing
 * the exact same `OrbitPlainQuotableText`, `OrbitQuotableSpanText`, `CodeHighlightBox`,
 * `MarkdownTableBox`, `OrbitMathBlockCard`, and `DiagramBlockView` primitives.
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
                  diagramRawCodeLines: blk.rawCodeLines,
                  diagramLines: blk.codeLines,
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
