import { LengthMetrics } from '@kit.ArkUI';
import { HighlightedLineDto, HighlightedTokenDto } from '../../model/OrbitTypes';
import {
  OrbitInlineSpanModel,
  resolveInlineMathCapsulePiece
} from '../../model/viewmodels/OrbitStageModels';
import { OrbitTokens } from '../../theme/OrbitTokens';

const CODE_STYLED_CACHE_LIMIT: number = 96;
const RICH_STYLED_CACHE_LIMIT: number = 256;
const CODE_STYLE_POOL_LIMIT: number = 256;
const INLINE_STYLE_POOL_LIMIT: number = 256;
const INLINE_DECORATION_POOL_LIMIT: number = 64;

const codeStyledCache: Map<string, StyledString> = new Map<string, StyledString>();
const richStyledCache: Map<string, StyledString> = new Map<string, StyledString>();
const codeTextStylePool: Map<string, TextStyle> = new Map<string, TextStyle>();
const inlineTextStylePool: Map<string, TextStyle> = new Map<string, TextStyle>();
const inlineDecorationPool: Map<string, DecorationStyle> = new Map<string, DecorationStyle>();

interface StyledTextDefaults {
  codeFontSize: LengthMetrics;
  codeLineHeight: LineHeightStyle;
  bodyLineHeight: LineHeightStyle;
  headingLineHeight: LineHeightStyle;
  headingSmLineHeight: LineHeightStyle;
  breakWordParagraph: ParagraphStyle;
  inlineCodeBgLight: BackgroundColorStyle;
  inlineCodeBgDark: BackgroundColorStyle;
  mathCapsuleBgLight: BackgroundColorStyle;
  mathCapsuleBgDark: BackgroundColorStyle;
}

let cachedStyleDefaults: StyledTextDefaults | null = null;

function getStyleDefaults(): StyledTextDefaults {
  if (cachedStyleDefaults !== null) {
    return cachedStyleDefaults;
  }
  cachedStyleDefaults = {
    codeFontSize: LengthMetrics.fp(OrbitTokens.FONT_META),
    codeLineHeight: new LineHeightStyle(LengthMetrics.fp(OrbitTokens.LINE_HEIGHT_CODE)),
    bodyLineHeight: new LineHeightStyle(LengthMetrics.fp(OrbitTokens.LINE_HEIGHT_PROSE)),
    headingLineHeight: new LineHeightStyle(LengthMetrics.fp(OrbitTokens.LINE_HEIGHT_HEADING)),
    headingSmLineHeight: new LineHeightStyle(LengthMetrics.fp(OrbitTokens.LINE_HEIGHT_HEADING_SM)),
    breakWordParagraph: new ParagraphStyle({
      wordBreak: WordBreak.BREAK_WORD
    }),
    inlineCodeBgLight: new BackgroundColorStyle({
      color: '#F0F2F6',
      radius: 4
    }),
    inlineCodeBgDark: new BackgroundColorStyle({
      color: '#232630',
      radius: 4
    }),
    mathCapsuleBgLight: new BackgroundColorStyle({
      color: '#E9ECF5',
      radius: 4
    }),
    mathCapsuleBgDark: new BackgroundColorStyle({
      color: '#2A2D3B',
      radius: 4
    })
  };
  return cachedStyleDefaults;
}

function resolveTokenHexColor(tok: HighlightedTokenDto, isDark: boolean): string {
  if (!isDark) {
    if (tok.light_fg_hex !== undefined && tok.light_fg_hex.length === 7 && tok.light_fg_hex.startsWith('#')) {
      return tok.light_fg_hex;
    }
    return '#24292F';
  }
  if (tok.fg_hex.length === 7 && tok.fg_hex.startsWith('#')) {
    return tok.fg_hex;
  }
  return '#E2E8F0';
}

function getMapLru<V>(cache: Map<string, V>, key: string): V | undefined {
  const hit = cache.get(key);
  if (hit !== undefined) {
    cache.delete(key);
    cache.set(key, hit);
  }
  return hit;
}

function putMapLru<V>(cache: Map<string, V>, key: string, value: V, limit: number): void {
  if (cache.has(key)) {
    cache.delete(key);
  } else if (cache.size >= limit) {
    const firstKey = cache.keys().next();
    if (!firstKey.done) {
      cache.delete(firstKey.value);
    }
  }
  cache.set(key, value);
}

function getPooledCodeTextStyle(hex: string, bold: boolean, italic: boolean): TextStyle {
  const key = `${hex}|${bold ? 1 : 0}|${italic ? 1 : 0}`;
  const hit = getMapLru<TextStyle>(codeTextStylePool, key);
  if (hit !== undefined) {
    return hit;
  }
  const style = new TextStyle({
    fontColor: hex,
    fontFamily: OrbitTokens.FAMILY_MONO,
    fontSize: getStyleDefaults().codeFontSize,
    fontWeight: bold ? FontWeight.Bold : FontWeight.Normal,
    fontStyle: italic ? FontStyle.Italic : FontStyle.Normal
  });
  putMapLru<TextStyle>(codeTextStylePool, key, style, CODE_STYLE_POOL_LIMIT);
  return style;
}

function getPooledInlineTextStyle(
  hex: string,
  sizeFp: number,
  weight: FontWeight,
  italic: boolean,
  mono: boolean
): TextStyle {
  const key = `${hex}|${sizeFp}|${weight}|${italic ? 1 : 0}|${mono ? 1 : 0}`;
  const hit = getMapLru<TextStyle>(inlineTextStylePool, key);
  if (hit !== undefined) {
    return hit;
  }
  const style = mono
    ? new TextStyle({
        fontColor: hex,
        fontFamily: OrbitTokens.FAMILY_MONO,
        fontSize: LengthMetrics.fp(sizeFp),
        fontWeight: weight,
        fontStyle: italic ? FontStyle.Italic : FontStyle.Normal
      })
    : new TextStyle({
        fontColor: hex,
        fontSize: LengthMetrics.fp(sizeFp),
        fontWeight: weight,
        fontStyle: italic ? FontStyle.Italic : FontStyle.Normal
      });
  putMapLru<TextStyle>(inlineTextStylePool, key, style, INLINE_STYLE_POOL_LIMIT);
  return style;
}

function getPooledDecoration(type: TextDecorationType, hex: string): DecorationStyle {
  const key = `${type}|${hex}`;
  const hit = getMapLru<DecorationStyle>(inlineDecorationPool, key);
  if (hit !== undefined) {
    return hit;
  }
  const dec = new DecorationStyle({
    type: type,
    color: hex
  });
  putMapLru<DecorationStyle>(inlineDecorationPool, key, dec, INLINE_DECORATION_POOL_LIMIT);
  return dec;
}

function fnv1aMixStr(hash: number, str: string, prime: number): number {
  let h = hash >>> 0;
  for (let i = 0; i < str.length; i++) {
    h ^= str.charCodeAt(i);
    h = Math.imul(h, prime) >>> 0;
  }
  return h;
}

function fnv1aMixInt(hash: number, val: number, prime: number): number {
  let h = (hash ^ (val >>> 0)) >>> 0;
  h = Math.imul(h, prime) >>> 0;
  return h;
}

/**
 * Computes a collision-resistant dual-32-bit content fingerprint for unkeyed code blocks so
 * `CodeHighlightBox` hits `codeStyledCache` without returning stale text on same-length swaps.
 */
export function computeCodeContentFingerprint(
  language: string,
  rawCode: string,
  rawCodeLines: string[],
  lines: HighlightedLineDto[]
): string {
  const p1 = 16777619;
  const p2 = 2246822519;
  let h1 = 2166136261;
  let h2 = 374761393;
  h1 = fnv1aMixStr(h1, language, p1);
  h2 = fnv1aMixStr(h2, language, p2);
  let totalChars = 0;
  let lineCount = 0;
  if (lines.length > 0) {
    lineCount = lines.length;
    for (let i = 0; i < lines.length; i++) {
      const ln = lines[i];
      h1 = fnv1aMixInt(h1, ln.line_number, p1);
      h2 = fnv1aMixInt(h2, ln.line_number, p2);
      const tokens = ln.tokens;
      for (let t = 0; t < tokens.length; t++) {
        const tok = tokens[t];
        totalChars += tok.text.length;
        h1 = fnv1aMixStr(h1, tok.text, p1);
        h2 = fnv1aMixStr(h2, tok.text, p2);
        const flags = (tok.bold ? 1 : 0) | (tok.italic ? 2 : 0);
        h1 = fnv1aMixInt(h1, flags, p1);
        h1 = fnv1aMixStr(h1, tok.fg_hex, p1);
        if (tok.light_fg_hex !== undefined) {
          h2 = fnv1aMixStr(h2, tok.light_fg_hex, p2);
        }
      }
      h1 = fnv1aMixInt(h1, 0x1e, p1);
      h2 = fnv1aMixInt(h2, 0x1e, p2);
    }
  } else if (rawCodeLines.length > 0) {
    lineCount = rawCodeLines.length;
    for (let i = 0; i < rawCodeLines.length; i++) {
      const lineStr = rawCodeLines[i];
      totalChars += lineStr.length;
      h1 = fnv1aMixStr(h1, lineStr, p1);
      h2 = fnv1aMixStr(h2, lineStr, p2);
      h1 = fnv1aMixInt(h1, 0x0a, p1);
      h2 = fnv1aMixInt(h2, 0x0a, p2);
    }
  } else {
    totalChars = rawCode.length;
    lineCount = rawCode.length > 0 ? 1 : 0;
    for (let i = 0; i < rawCode.length; i++) {
      const ch = rawCode.charCodeAt(i);
      if (ch === 10) {
        lineCount += 1;
      }
      h1 = Math.imul((h1 ^ ch) >>> 0, p1) >>> 0;
      h2 = Math.imul((h2 ^ ch) >>> 0, p2) >>> 0;
    }
  }
  return `fp:${language}:${lineCount}:${totalChars}:${h1.toString(36)}_${h2.toString(36)}`;
}

/**
 * Builds or retrieves a single cached `StyledString` for an entire syntax-highlighted code block.
 * Replaces hundreds of `Span` ArkUI nodes inside `ForEach` with ONE `Text` node backed by Rust's
 * dual-theme `fg_hex` (dark) / `light_fg_hex` (light `InspiredGitHub`) tokens.
 */
export function buildOrGetCodeStyledString(
  cacheKey: string,
  lines: HighlightedLineDto[],
  rawLines: string[],
  isDark: boolean,
  showLineNumbers: boolean,
  rawCode: string = '',
  cacheable: boolean = true
): StyledString {
  const canCache = cacheable && cacheKey.length > 0;
  let fullKey = '';
  if (canCache) {
    fullKey = `${cacheKey}|${isDark ? 'd' : 'l'}|${showLineNumbers ? '1' : '0'}`;
    const cached = getMapLru<StyledString>(codeStyledCache, fullKey);
    if (cached !== undefined) {
      return cached;
    }
  }

  const defaultHex = isDark ? '#E2E8F0' : '#24292F';
  // `#61677A` on `#F5F6F8` (`orbit_code_bg`) = 5.21:1; `#83889C` on `#121318` = 5.27:1 (WCAG AA).
  const mutedHex = isDark ? '#83889C' : '#61677A';
  const defaultStyle = getPooledCodeTextStyle(defaultHex, false, false);
  const mutedStyle = getPooledCodeTextStyle(mutedHex, false, false);

  const chunks: string[] = [];
  const styles: StyleOptions[] = [];
  let offset = 0;

  if (lines.length > 0) {
    let gutterWidth = 3;
    if (showLineNumbers) {
      let maxLineNo = lines.length;
      for (let lIdx = 0; lIdx < lines.length; lIdx++) {
        const lineNo = lines[lIdx].line_number > 0 ? lines[lIdx].line_number : lIdx + 1;
        if (lineNo > maxLineNo) {
          maxLineNo = lineNo;
        }
      }
      gutterWidth = Math.max(3, maxLineNo.toString().length);
    }
    for (let lIdx = 0; lIdx < lines.length; lIdx++) {
      const ln = lines[lIdx];
      if (showLineNumbers) {
        const lineNo = ln.line_number > 0 ? ln.line_number : lIdx + 1;
        const prefix = `${lineNo.toString().padStart(gutterWidth, ' ')}  `;
        chunks.push(prefix);
        styles.push({
          start: offset,
          length: prefix.length,
          styledKey: StyledStringKey.FONT,
          styledValue: mutedStyle
        });
        offset += prefix.length;
      }
      const tokens = ln.tokens;
      for (let tIdx = 0; tIdx < tokens.length; tIdx++) {
        const tok = tokens[tIdx];
        if (tok.text.length === 0) {
          continue;
        }
        const tokHex = resolveTokenHexColor(tok, isDark);
        chunks.push(tok.text);
        if (tokHex !== defaultHex || tok.bold || tok.italic) {
          styles.push({
            start: offset,
            length: tok.text.length,
            styledKey: StyledStringKey.FONT,
            styledValue: getPooledCodeTextStyle(tokHex, tok.bold, tok.italic)
          });
        }
        offset += tok.text.length;
      }
      if (lIdx < lines.length - 1) {
        chunks.push('\n');
        offset += 1;
      }
    }
  } else if (rawLines.length > 0) {
    const gutterWidth = showLineNumbers ? Math.max(3, rawLines.length.toString().length) : 3;
    for (let lIdx = 0; lIdx < rawLines.length; lIdx++) {
      if (showLineNumbers) {
        const prefix = `${(lIdx + 1).toString().padStart(gutterWidth, ' ')}  `;
        chunks.push(prefix);
        styles.push({
          start: offset,
          length: prefix.length,
          styledKey: StyledStringKey.FONT,
          styledValue: mutedStyle
        });
        offset += prefix.length;
      }
      const lineStr = rawLines[lIdx];
      if (lineStr.length > 0) {
        chunks.push(lineStr);
        offset += lineStr.length;
      }
      if (lIdx < rawLines.length - 1) {
        chunks.push('\n');
        offset += 1;
      }
    }
  } else if (rawCode.length > 0) {
    if (!showLineNumbers) {
      chunks.push(rawCode);
      offset += rawCode.length;
    } else {
      let totalLines = 1;
      let scan = rawCode.indexOf('\n', 0);
      while (scan >= 0) {
        totalLines += 1;
        scan = rawCode.indexOf('\n', scan + 1);
      }
      const gutterWidth = Math.max(3, totalLines.toString().length);
      let pos = 0;
      let lineIdx = 0;
      while (true) {
        const nlIdx = rawCode.indexOf('\n', pos);
        const prefix = `${(lineIdx + 1).toString().padStart(gutterWidth, ' ')}  `;
        chunks.push(prefix);
        styles.push({
          start: offset,
          length: prefix.length,
          styledKey: StyledStringKey.FONT,
          styledValue: mutedStyle
        });
        offset += prefix.length;
        const end = nlIdx >= 0 ? nlIdx : rawCode.length;
        if (end > pos) {
          const lineSlice = rawCode.substring(pos, end);
          chunks.push(lineSlice);
          offset += lineSlice.length;
        }
        if (nlIdx < 0) {
          break;
        }
        chunks.push('\n');
        offset += 1;
        pos = nlIdx + 1;
        lineIdx += 1;
      }
    }
  }

  const fullText = chunks.join('');
  if (fullText.length > 0) {
    // Base font + line-height span first so token-specific FONT styles layered after override cleanly.
    const orderedStyles: StyleOptions[] = [
      {
        start: 0,
        length: fullText.length,
        styledKey: StyledStringKey.FONT,
        styledValue: defaultStyle
      },
      {
        start: 0,
        length: fullText.length,
        styledKey: StyledStringKey.LINE_HEIGHT,
        styledValue: getStyleDefaults().codeLineHeight
      }
    ];
    for (let i = 0; i < styles.length; i++) {
      orderedStyles.push(styles[i]);
    }
    const built = new StyledString(fullText, orderedStyles);
    if (canCache) {
      putMapLru<StyledString>(codeStyledCache, fullKey, built, CODE_STYLED_CACHE_LIMIT);
    }
    return built;
  }

  const empty = new StyledString(' ');
  return empty;
}

export type InlineDefaultColorKind = 'primary' | 'secondary' | 'muted';

function isInlineMath(sp: OrbitInlineSpanModel): boolean {
  return sp.mathMl.length > 0 || sp.mathUnicode.length > 0 || sp.mathComplex;
}

function resolveInlineBaseHex(colorKind: InlineDefaultColorKind, isDark: boolean): string {
  if (colorKind === 'secondary') {
    return isDark ? '#B2B6C7' : '#4A5060';
  }
  if (colorKind === 'muted') {
    return isDark ? '#83889C' : '#6E7487';
  }
  return isDark ? '#F1F2F7' : '#14161D';
}

/**
 * Builds or retrieves a single `StyledString` for a rich inline Markdown block
 * (`heading`, `paragraph`, `list_item`, `block_quote`), rendering all inline formatting,
 * code pills, links, and math capsules inside ONE `Text` node with zero `ForEach`/`Span` trees.
 */
export function buildOrGetInlineStyledString(
  cacheKey: string,
  spans: OrbitInlineSpanModel[],
  headingLevel: number,
  isDark: boolean,
  colorKind: InlineDefaultColorKind,
  onTapLink?: (href: string) => void,
  onTapMath?: (tex: string, mathMl: string) => void,
  cacheable: boolean = true
): StyledString {
  const hasLinkTap = onTapLink !== undefined;
  const hasMathTap = onTapMath !== undefined;
  let hasInteractive = false;
  for (let i = 0; i < spans.length; i++) {
    const sp = spans[i];
    if (
      (hasLinkTap && sp.href.length > 0) ||
      (hasMathTap && (sp.mathComplex || sp.mathMl.length > 0))
    ) {
      hasInteractive = true;
      break;
    }
  }

  const canCache = cacheable && !hasInteractive && cacheKey.length > 0;
  let fullKey = '';
  if (canCache) {
    fullKey = `${cacheKey}|h${headingLevel}|${colorKind}|${isDark ? 'd' : 'l'}`;
    const cached = getMapLru<StyledString>(richStyledCache, fullKey);
    if (cached !== undefined) {
      return cached;
    }
  }

  const baseSizeFp = headingLevel > 0
    ? (headingLevel <= 2 ? OrbitTokens.FONT_SHEET_TITLE : OrbitTokens.FONT_BODY)
    : OrbitTokens.FONT_BODY;
  const inlineCodeSizeFp = headingLevel > 0 && headingLevel <= 2
    ? OrbitTokens.FONT_BODY
    : OrbitTokens.FONT_META;
  const baseWeight = headingLevel > 0
    ? (headingLevel <= 3 ? FontWeight.Bold : FontWeight.Medium)
    : FontWeight.Normal;
  const baseHex = resolveInlineBaseHex(colorKind, isDark);
  const accentHex = isDark ? '#F1F2F7' : '#14161D';
  const mutedHex = isDark ? '#83889C' : '#6E7487';
  const codeFgHex = isDark ? '#F1F2F7' : '#14161D';
  const defaults = getStyleDefaults();
  const lineHeightStyle = headingLevel > 0
    ? (headingLevel <= 2 ? defaults.headingLineHeight : defaults.headingSmLineHeight)
    : defaults.bodyLineHeight;

  const chunks: string[] = [];
  const overlayStyles: StyleOptions[] = [];
  let offset = 0;

  for (let i = 0; i < spans.length; i++) {
    const sp = spans[i];
    if (isInlineMath(sp)) {
      if (sp.mathComplex) {
        const piece = sp.mathCapsulePiece.length > 0
          ? sp.mathCapsulePiece
          : resolveInlineMathCapsulePiece();
        chunks.push(piece);
        overlayStyles.push({
          start: offset,
          length: piece.length,
          styledKey: StyledStringKey.FONT,
          styledValue: getPooledInlineTextStyle(
            accentHex,
            OrbitTokens.FONT_META,
            FontWeight.Medium,
            false,
            true
          )
        });
        overlayStyles.push({
          start: offset,
          length: piece.length,
          styledKey: StyledStringKey.BACKGROUND_COLOR,
          styledValue: isDark ? defaults.mathCapsuleBgDark : defaults.mathCapsuleBgLight
        });
        if (onTapMath !== undefined) {
          const capturedTex = sp.text;
          const capturedMl = sp.mathMl;
          overlayStyles.push({
            start: offset,
            length: piece.length,
            styledKey: StyledStringKey.GESTURE,
            styledValue: new GestureStyle({
              onClick: () => {
                onTapMath(capturedTex, capturedMl);
              }
            })
          });
        }
        offset += piece.length;
      } else {
        const piece = sp.mathUnicode.length > 0 ? sp.mathUnicode : sp.text;
        if (piece.length > 0) {
          chunks.push(piece);
          overlayStyles.push({
            start: offset,
            length: piece.length,
            styledKey: StyledStringKey.FONT,
            styledValue: getPooledInlineTextStyle(
              baseHex,
              OrbitTokens.FONT_META,
              FontWeight.Normal,
              true,
              true
            )
          });
          if (sp.mathMl.length > 0 && onTapMath !== undefined) {
            const capturedTex = sp.text;
            const capturedMl = sp.mathMl;
            overlayStyles.push({
              start: offset,
              length: piece.length,
              styledKey: StyledStringKey.GESTURE,
              styledValue: new GestureStyle({
                onClick: () => {
                  onTapMath(capturedTex, capturedMl);
                }
              })
            });
          }
          offset += piece.length;
        }
      }
    } else if (sp.inlineCode) {
      const piece = `\u202F${sp.text}\u202F`;
      chunks.push(piece);
      overlayStyles.push({
        start: offset,
        length: piece.length,
        styledKey: StyledStringKey.FONT,
        styledValue: getPooledInlineTextStyle(
          sp.href.length > 0 ? accentHex : codeFgHex,
          inlineCodeSizeFp,
          FontWeight.Medium,
          false,
          true
        )
      });
      overlayStyles.push({
        start: offset,
        length: piece.length,
        styledKey: StyledStringKey.BACKGROUND_COLOR,
        styledValue: isDark ? defaults.inlineCodeBgDark : defaults.inlineCodeBgLight
      });
      if (sp.href.length > 0) {
        overlayStyles.push({
          start: offset,
          length: piece.length,
          styledKey: StyledStringKey.DECORATION,
          styledValue: getPooledDecoration(TextDecorationType.Underline, accentHex)
        });
        if (onTapLink !== undefined) {
          const capturedHref = sp.href;
          overlayStyles.push({
            start: offset,
            length: piece.length,
            styledKey: StyledStringKey.GESTURE,
            styledValue: new GestureStyle({
              onClick: () => {
                onTapLink(capturedHref);
              }
            })
          });
        }
      }
      offset += piece.length;
    } else if (sp.href.length > 0) {
      if (sp.text.length > 0) {
        chunks.push(sp.text);
        overlayStyles.push({
          start: offset,
          length: sp.text.length,
          styledKey: StyledStringKey.FONT,
          styledValue: getPooledInlineTextStyle(
            accentHex,
            baseSizeFp,
            headingLevel > 0
              ? (headingLevel > 3 && sp.bold ? FontWeight.Bold : baseWeight)
              : (sp.bold ? FontWeight.Bold : FontWeight.Medium),
            sp.italic,
            false
          )
        });
        overlayStyles.push({
          start: offset,
          length: sp.text.length,
          styledKey: StyledStringKey.DECORATION,
          styledValue: getPooledDecoration(TextDecorationType.Underline, accentHex)
        });
        if (onTapLink !== undefined) {
          const capturedHref = sp.href;
          overlayStyles.push({
            start: offset,
            length: sp.text.length,
            styledKey: StyledStringKey.GESTURE,
            styledValue: new GestureStyle({
              onClick: () => {
                onTapLink(capturedHref);
              }
            })
          });
        }
        offset += sp.text.length;
      }
    } else if (sp.strikethrough) {
      if (sp.text.length > 0) {
        chunks.push(sp.text);
        overlayStyles.push({
          start: offset,
          length: sp.text.length,
          styledKey: StyledStringKey.FONT,
          styledValue: getPooledInlineTextStyle(
            mutedHex,
            baseSizeFp,
            FontWeight.Normal,
            sp.italic,
            false
          )
        });
        overlayStyles.push({
          start: offset,
          length: sp.text.length,
          styledKey: StyledStringKey.DECORATION,
          styledValue: getPooledDecoration(TextDecorationType.LineThrough, mutedHex)
        });
        offset += sp.text.length;
      }
    } else if (sp.text.length > 0) {
      chunks.push(sp.text);
      const needsBold = sp.bold && (headingLevel === 0 || headingLevel > 3);
      if (needsBold || sp.italic) {
        overlayStyles.push({
          start: offset,
          length: sp.text.length,
          styledKey: StyledStringKey.FONT,
          styledValue: getPooledInlineTextStyle(
            baseHex,
            baseSizeFp,
            needsBold ? FontWeight.Bold : baseWeight,
            sp.italic,
            false
          )
        });
      }
      offset += sp.text.length;
    }
  }

  const fullText = chunks.join('');
  if (fullText.length === 0) {
    return new StyledString('');
  }

  const baseStyles: StyleOptions[] = [
    {
      start: 0,
      length: fullText.length,
      styledKey: StyledStringKey.FONT,
      styledValue: getPooledInlineTextStyle(baseHex, baseSizeFp, baseWeight, false, false)
    },
    {
      start: 0,
      length: fullText.length,
      styledKey: StyledStringKey.LINE_HEIGHT,
      styledValue: lineHeightStyle
    },
    {
      start: 0,
      length: fullText.length,
      styledKey: StyledStringKey.PARAGRAPH_STYLE,
      styledValue: defaults.breakWordParagraph
    }
  ];
  for (let i = 0; i < overlayStyles.length; i++) {
    baseStyles.push(overlayStyles[i]);
  }
  const built = new StyledString(fullText, baseStyles);
  if (canCache) {
    putMapLru<StyledString>(richStyledCache, fullKey, built, RICH_STYLED_CACHE_LIMIT);
  }
  return built;
}

export function clearStyledTextCaches(): void {
  codeStyledCache.clear();
  richStyledCache.clear();
  codeTextStylePool.clear();
  inlineTextStylePool.clear();
  inlineDecorationPool.clear();
}
