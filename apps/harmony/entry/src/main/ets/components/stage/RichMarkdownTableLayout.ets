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


export const EMPTY_INLINE_SPANS: InlineSpanDto[] = [];
export const EMPTY_HEADER_SPANS: OrbitInlineSpanModel[][] = [];
export const UNKEYED_CODE_CACHE_MAX_CHARS: number = 65536;
export const CODE_COLLAPSE_THRESHOLD_LINES: number = 30;
export const CODE_COLLAPSED_VISIBLE_LINES: number = 24;
export const MAX_DISPLAY_CODE_LINE_CHARS: number = 4096;
export const TABLE_CELL_HPAD_VP: number = 10;
export const TABLE_CELL_CHROME_VP: number = TABLE_CELL_HPAD_VP * 2 + 4;
export const TABLE_MIN_COL_WIDTH_VP: number = 44;
const TABLE_SCROLL_MAX_COL_WIDTH_VP: number = 220;
const TABLE_SHORT_COL_THRESHOLD_VP: number = 104;
const TABLE_MAX_MEASURE_CHARS: number = 240;
const TABLE_MAX_SCALED_MEASURE_VP: number = 1200;
export const TABLE_FALLBACK_VIEWPORT_WIDTH_VP: number = 390;
const TABLE_METRICS_FALLBACK_CACHE_CAP: number = 128;
export const tableMetricsFallbackCache: Map<string, number[]> = new Map<string, number[]>();

export function clearTableMetricsFallbackCache(): void {
  tableMetricsFallbackCache.clear();
}

export interface TableColumnMetrics {
  minVp: number;
  prefVp: number;
  maxVp: number;
}

export interface TableCellCandidate {
  text: string;
  units: number;
  capsuleCount: number;
  predominantlyMono: boolean;
  hasBold: boolean;
}

export interface TableRowScore {
  score: number;
  rowIndex: number;
}

interface TableRemainderEntry {
  colIndex: number;
  frac: number;
  tieWeight: number;
}
let latestStageHostContext: common.Context | undefined = undefined;

export function recordStageHostContext(uiContext: UIContext): void {
  if (latestStageHostContext !== undefined) {
    return;
  }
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

export function stripSyntheticInlinePadding(text: string): string {
  return stripInlineCodePadding(text);
}

export function openStageMarkdownLink(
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

export function dispatchCachedMarkdownLink(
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

export function dispatchCachedMathLightbox(tex: string, mathMl: string): void {
  guardClickAgainstDrawerSwipe((): void => {
    const store = OrbitHarmonyStore.getInstance();
    store.openMathLightbox(tex, mathMl, store.palette.isDark);
  });
}

export function resolveHeadingFontSize(level: number): number {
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

export function resolveHeadingLineHeight(level: number): number {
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

export function resolveHeadingFontWeight(level: number): FontWeight {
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

export function buildBodyCellCandidate(rawText: string, spans: InlineSpanDto[]): TableCellCandidate {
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

export function scoreBodyCellForRanking(rawText: string, spans: InlineSpanDto[]): number {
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

export function buildHeaderCellCandidate(rawText: string, spans: OrbitInlineSpanModel[]): TableCellCandidate {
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

export function measureTableCellContentVp(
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

export function packTableColumnMetrics(metrics: TableColumnMetrics[]): number[] {
  const flat: number[] = [];
  for (let i = 0; i < metrics.length; i++) {
    flat.push(metrics[i].minVp);
    flat.push(metrics[i].prefVp);
    flat.push(metrics[i].maxVp);
  }
  return flat;
}

export function unpackTableColumnMetrics(flat: number[], colCount: number): TableColumnMetrics[] | null {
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

export function writeFallbackTableMetricsCache(key: string, flat: number[]): void {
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

export function computeInitialTableViewportWidthVp(windowWidthVp: number): number {
  const safeWidth: number = Number.isFinite(windowWidthVp) && windowWidthVp > 0
    ? windowWidthVp
    : TABLE_FALLBACK_VIEWPORT_WIDTH_VP;
  return Math.min(
    OrbitTokens.STAGE_MAX_READING_WIDTH,
    Math.max(280, Math.floor(safeWidth - OrbitTokens.SPACE_LG * 2))
  );
}

export function resolveClampedTableFontScale(uiContext: UIContext): number {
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

export function isInlineMathDto(sp: InlineSpanDto): boolean {
  return (
    (sp.math_ml !== undefined && sp.math_ml !== null && sp.math_ml.length > 0) ||
    (sp.math_unicode !== undefined && sp.math_unicode !== null && sp.math_unicode.length > 0) ||
    sp.math_complex === true
  );
}

export function isInlineMathModel(sp: OrbitInlineSpanModel): boolean {
  return sp.mathMl.length > 0 || sp.mathUnicode.length > 0 || sp.mathComplex;
}

export function resolveInlineMathDtoDisplayText(sp: InlineSpanDto): string {
  if (sp.math_unicode !== undefined && sp.math_unicode !== null && sp.math_unicode.length > 0) {
    return sp.math_unicode;
  }
  return sp.text;
}

export function resolveInlineMathModelDisplayText(sp: OrbitInlineSpanModel): string {
  return sp.mathUnicode.length > 0 ? sp.mathUnicode : sp.text;
}

export function resolveInlineMathModelCapsuleText(sp: OrbitInlineSpanModel): string {
  return sp.mathCapsulePiece.length > 0 ? sp.mathCapsulePiece : resolveInlineMathCapsulePiece();
}

export function hashTableSpanKey(cIdx: number, sIdx: number, sp: InlineSpanDto): string {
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

export function hashTableHeaderSpanKey(cIdx: number, sIdx: number, sp: OrbitInlineSpanModel): string {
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

export function headerCellHasRichFormatting(spans: OrbitInlineSpanModel[]): boolean {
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

export function joinInlineSpanModelTexts(spans: OrbitInlineSpanModel[]): string {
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

