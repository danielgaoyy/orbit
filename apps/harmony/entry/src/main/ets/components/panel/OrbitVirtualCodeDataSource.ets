import { HighlightedLineDto, HighlightedTokenDto } from '../../model/OrbitTypes';

export const ORBIT_CODE_HIGHLIGHT_PAGE_LINES: number = 160;
const MAX_DISPLAY_LINE_CHARS: number = 2048;
const MAX_HIGHLIGHT_LINE_CHARS: number = 4096;
const MAX_MEASURED_LINE_CHARS: number = 240;

export interface SplitCodeMetrics {
  lines: string[];
  maxLineChars: number;
  lastLineStartOffset: number;
}

/**
 * Safely clips a UTF-16 string at `maxChars` without splitting a surrogate pair.
 */
export function clipSafeUtf16(raw: string, maxChars: number): string {
  if (raw.length <= maxChars) {
    return raw;
  }
  let end = maxChars;
  if (end > 0) {
    const code = raw.charCodeAt(end - 1);
    if (code >= 0xD800 && code <= 0xDBFF) {
      end -= 1;
    }
  }
  return raw.substring(0, end);
}

/**
 * Single-pass O(N) line splitter that tracks max line width (clamped for layout stability)
 * and the start char offset of the final line so >2 MiB chunk appends can stitch split lines
 * without re-splitting the entire file.
 */
export function splitCodeContentToLines(content: string): SplitCodeMetrics {
  if (content.length === 0) {
    return { lines: [], maxLineChars: 40, lastLineStartOffset: 0 };
  }
  const lines: string[] = [];
  let maxChars = 40;
  let lineStart = 0;
  let lastLineStartOffset = 0;
  const len = content.length;
  for (let i = 0; i < len; i++) {
    if (content.charCodeAt(i) === 10) {
      const lineEnd = (i > lineStart && content.charCodeAt(i - 1) === 13) ? i - 1 : i;
      const lineLen = lineEnd - lineStart;
      if (lineLen > maxChars) {
        maxChars = Math.min(MAX_MEASURED_LINE_CHARS, lineLen);
      }
      lines.push(content.substring(lineStart, lineEnd));
      lastLineStartOffset = lineStart;
      lineStart = i + 1;
    }
  }
  if (lineStart < len) {
    const tailLen = len - lineStart;
    if (tailLen > maxChars) {
      maxChars = Math.min(MAX_MEASURED_LINE_CHARS, tailLen);
    }
    lines.push(content.substring(lineStart, len));
    lastLineStartOffset = lineStart;
  }
  return {
    lines: lines,
    maxLineChars: maxChars,
    lastLineStartOffset: lastLineStartOffset
  };
}

function buildPlainTokens(rawText: string): HighlightedTokenDto[] {
  const display = rawText.length > MAX_DISPLAY_LINE_CHARS
    ? `${clipSafeUtf16(rawText, MAX_DISPLAY_LINE_CHARS)}…`
    : rawText;
  return [
    {
      text: display,
      fg_hex: '',
      light_fg_hex: '',
      bold: false,
      italic: false
    }
  ];
}

/**
 * Lightweight `@ObservedV2` line model handed out lazily by `OrbitVirtualCodeDataSource`.
 * Keeping `rowKey` immutable while mutating `@Trace tokens` lets on-demand syntax highlighting
 * upgrade visible lines in-place with zero `ListItem` teardown or scroll jump.
 */
@ObservedV2
export class OrbitCodeLineItem {
  public readonly rowKey: string;
  public readonly lineNumber: number;
  @Trace public tokens: HighlightedTokenDto[] = [];
  @Trace public highlighted: boolean = false;

  constructor(rowKey: string, lineNumber: number, tokens: HighlightedTokenDto[], highlighted: boolean) {
    this.rowKey = rowKey;
    this.lineNumber = lineNumber;
    this.tokens = tokens;
    this.highlighted = highlighted;
  }
}

/**
 * Virtualized `IDataSource` for mobile file preview:
 * - Exposes ALL lines immediately (`totalCount() === rawLines.length`) with zero "Load Full" button.
 * - Allocates `OrbitCodeLineItem` lazily only for the active viewport window (`pruneDistantItemCache`).
 * - Applies on-demand page syntax highlighting in-place via `@Trace` without resetting scroll offset.
 * - Supports seamless tail chunk appends for >2 MiB files via `DataOperationType.ADD`.
 */
export class OrbitVirtualCodeDataSource implements IDataSource {
  private fileSig: string = '';
  private rawLines: string[] = [];
  private maxLineCharsValue: number = 40;
  private lastLineStartOffsetValue: number = 0;
  private highlightedByIndex: Map<number, HighlightedTokenDto[]> = new Map<number, HighlightedTokenDto[]>();
  private highlightedPages: Set<number> = new Set<number>();
  private itemCache: Map<number, OrbitCodeLineItem> = new Map<number, OrbitCodeLineItem>();
  private readonly listeners: DataChangeListener[] = [];

  public totalCount(): number {
    return this.rawLines.length;
  }

  public get maxLineChars(): number {
    return this.maxLineCharsValue;
  }

  public getData(index: number): OrbitCodeLineItem {
    if (index < 0 || index >= this.rawLines.length) {
      return new OrbitCodeLineItem(`${this.fileSig}_oob_${index}`, index + 1, [], false);
    }
    const existing = this.itemCache.get(index);
    if (existing !== undefined) {
      return existing;
    }
    const hlTokens = this.highlightedByIndex.get(index);
    const item = new OrbitCodeLineItem(
      `${this.fileSig}_${index + 1}`,
      index + 1,
      hlTokens !== undefined ? hlTokens : buildPlainTokens(this.rawLines[index]),
      hlTokens !== undefined
    );
    this.itemCache.set(index, item);
    return item;
  }

  public registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) {
      this.listeners.push(listener);
    }
  }

  public unregisterDataChangeListener(listener: DataChangeListener): void {
    const idx = this.listeners.indexOf(listener);
    if (idx >= 0) {
      this.listeners.splice(idx, 1);
    }
  }

  public clear(): void {
    this.fileSig = '';
    this.rawLines = [];
    this.maxLineCharsValue = 40;
    this.lastLineStartOffsetValue = 0;
    this.highlightedByIndex.clear();
    this.highlightedPages.clear();
    this.itemCache.clear();
    this.notifyReload();
  }

  /**
   * Initializes the full line index from `content` and seeds any initial highlighted lines
   * already computed by the host/daemon.
   */
  public reset(
    fileSig: string,
    content: string,
    initialHighlighted: HighlightedLineDto[],
    pageSize: number = ORBIT_CODE_HIGHLIGHT_PAGE_LINES
  ): number {
    const split = splitCodeContentToLines(content);
    this.fileSig = fileSig;
    this.rawLines = split.lines;
    this.maxLineCharsValue = split.maxLineChars;
    this.lastLineStartOffsetValue = split.lastLineStartOffset;
    this.highlightedByIndex.clear();
    this.highlightedPages.clear();
    this.itemCache.clear();

    if (initialHighlighted.length > 0 && this.rawLines.length > 0) {
      const coveredCountsByPage: Map<number, number> = new Map<number, number>();
      for (let i = 0; i < initialHighlighted.length; i++) {
        const hl = initialHighlighted[i];
        const idx0 = hl.line_number - 1;
        if (idx0 >= 0 && idx0 < this.rawLines.length) {
          this.highlightedByIndex.set(idx0, hl.tokens);
          const pageIdx = Math.floor(idx0 / pageSize);
          coveredCountsByPage.set(pageIdx, (coveredCountsByPage.get(pageIdx) ?? 0) + 1);
        }
      }
      coveredCountsByPage.forEach((count: number, pageIdx: number) => {
        const expected = Math.min(pageSize, this.rawLines.length - pageIdx * pageSize);
        if (expected > 0 && count >= expected) {
          this.highlightedPages.add(pageIdx);
        }
      });
    }

    this.notifyReload();
    return this.rawLines.length;
  }

  /**
   * Seamlessly stitches newly fetched tail content from a >2 MiB chunk merge onto the existing
   * line index, updating a mid-line split in place and emitting `DataOperationType.ADD` for new
   * lines so scroll position stays completely stable.
   */
  public appendMergedContent(mergedContent: string): number {
    if (this.rawLines.length === 0) {
      return this.reset(this.fileSig, mergedContent, []);
    }
    const prevCount = this.rawLines.length;
    const prevEndIdx = this.lastLineStartOffsetValue + this.rawLines[prevCount - 1].length;
    const prevEndedWithNewline =
      (prevEndIdx < mergedContent.length && mergedContent.charCodeAt(prevEndIdx) === 10) ||
      (prevEndIdx + 1 < mergedContent.length &&
        mergedContent.charCodeAt(prevEndIdx) === 13 &&
        mergedContent.charCodeAt(prevEndIdx + 1) === 10);

    // Re-split strictly from the start of the previous final line (O(newChunk), never O(fullFile)).
    const tailSlice = mergedContent.substring(this.lastLineStartOffsetValue);
    const tailSplit = splitCodeContentToLines(tailSlice);
    if (tailSplit.lines.length === 0) {
      return this.rawLines.length;
    }

    if (tailSplit.maxLineChars > this.maxLineCharsValue) {
      this.maxLineCharsValue = tailSplit.maxLineChars;
    }

    const firstNewLine = tailSplit.lines[0];
    if (!prevEndedWithNewline && firstNewLine !== this.rawLines[prevCount - 1]) {
      this.rawLines[prevCount - 1] = firstNewLine;
      const lastPage = Math.floor((prevCount - 1) / ORBIT_CODE_HIGHLIGHT_PAGE_LINES);
      this.highlightedPages.delete(lastPage);
      this.highlightedByIndex.delete(prevCount - 1);
      const cachedLast = this.itemCache.get(prevCount - 1);
      if (cachedLast !== undefined) {
        cachedLast.tokens = buildPlainTokens(firstNewLine);
        cachedLast.highlighted = false;
      }
    }

    const addedCount = tailSplit.lines.length - 1;
    if (addedCount > 0) {
      for (let i = 1; i < tailSplit.lines.length; i++) {
        this.rawLines.push(tailSplit.lines[i]);
      }
      this.lastLineStartOffsetValue = this.lastLineStartOffsetValue + tailSplit.lastLineStartOffset;
      this.notifyAdd(prevCount, addedCount);
    }
    return this.rawLines.length;
  }

  /**
   * Returns unhighlighted 0-based page indices covering `[firstIdx, lastIdx]` (plus lookahead).
   */
  public getUncoveredPages(
    firstIdx: number,
    lastIdx: number,
    pageSize: number = ORBIT_CODE_HIGHLIGHT_PAGE_LINES
  ): number[] {
    if (this.rawLines.length === 0 || pageSize <= 0) {
      return [];
    }
    const clampedStart = Math.max(0, Math.min(this.rawLines.length - 1, firstIdx));
    const clampedEnd = Math.max(clampedStart, Math.min(this.rawLines.length - 1, lastIdx));
    const firstPage = Math.floor(clampedStart / pageSize);
    const lastPage = Math.floor(clampedEnd / pageSize);
    const pages: number[] = [];
    for (let p = firstPage; p <= lastPage; p++) {
      if (!this.highlightedPages.has(p)) {
        pages.push(p);
      }
    }
    return pages;
  }

  public isPageHighlighted(pageIdx: number): boolean {
    return this.highlightedPages.has(pageIdx);
  }

  public markPageHighlighted(pageIdx: number): void {
    this.highlightedPages.add(pageIdx);
  }

  /**
   * Extracts a bounded code slice for page `pageIdx`, clipping any oversized minified line
   * safely on UTF-16 surrogate boundaries so Rust highlighting always completes in < 3 ms.
   */
  public buildPageCodeSlice(
    pageIdx: number,
    pageSize: number = ORBIT_CODE_HIGHLIGHT_PAGE_LINES
  ): string {
    const start = pageIdx * pageSize;
    if (start < 0 || start >= this.rawLines.length) {
      return '';
    }
    const end = Math.min(this.rawLines.length, start + pageSize);
    const parts: string[] = [];
    for (let i = start; i < end; i++) {
      const raw = this.rawLines[i];
      parts.push(
        raw.length > MAX_HIGHLIGHT_LINE_CHARS
          ? `${clipSafeUtf16(raw, MAX_DISPLAY_LINE_CHARS)}…`
          : raw
      );
    }
    return parts.join('\n');
  }

  /**
   * Applies Rust-highlighted lines for `pageIdx` and upgrades any currently mounted
   * `OrbitCodeLineItem` in-place via `@Trace`.
   */
  public applyHighlightedPage(
    pageIdx: number,
    lines: HighlightedLineDto[],
    pageSize: number = ORBIT_CODE_HIGHLIGHT_PAGE_LINES
  ): void {
    const start = pageIdx * pageSize;
    this.highlightedPages.add(pageIdx);
    for (let i = 0; i < lines.length; i++) {
      const idx0 = start + (lines[i].line_number - 1);
      if (idx0 < 0 || idx0 >= this.rawLines.length) {
        continue;
      }
      const rawTokens = lines[i].tokens;
      this.highlightedByIndex.set(idx0, rawTokens);
      const cached = this.itemCache.get(idx0);
      if (cached !== undefined) {
        cached.tokens = rawTokens;
        cached.highlighted = true;
      }
    }
  }

  /**
   * Keeps the live `@ObservedV2` item cache strictly O(viewport) even on 100k-line files.
   */
  public pruneDistantItemCache(firstIdx: number, lastIdx: number, keepRadius: number = 320): void {
    if (this.itemCache.size <= keepRadius * 3) {
      return;
    }
    const minKeep = Math.max(0, firstIdx - keepRadius);
    const maxKeep = lastIdx + keepRadius;
    const staleKeys: number[] = [];
    this.itemCache.forEach((_val: OrbitCodeLineItem, idx: number) => {
      if (idx < minKeep || idx > maxKeep) {
        staleKeys.push(idx);
      }
    });
    for (let i = 0; i < staleKeys.length; i++) {
      this.itemCache.delete(staleKeys[i]);
    }
  }

  private notifyAdd(index: number, count: number): void {
    if (count <= 0 || this.listeners.length === 0) {
      return;
    }
    const ops: DataOperation[] = [
      {
        type: DataOperationType.ADD,
        index: index,
        count: count
      }
    ];
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i].onDatasetChange(ops);
    }
  }

  private notifyReload(): void {
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i].onDataReloaded();
    }
  }
}
