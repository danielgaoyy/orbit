import { LengthMetrics } from '@kit.ArkUI';
import { HighlightedLineDto, HighlightedTokenDto } from '../../model/OrbitTypes';
import {
  OrbitInlineSpanModel,
  resolveInlineMathCapsulePiece
} from '../../model/viewmodels/OrbitStageModels';
import { OrbitTokens } from '../../theme/OrbitTokens';

const CODE_STYLED_CACHE_LIMIT: number = 96;
const RICH_STYLED_CACHE_LIMIT: number = 256;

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
    codeLineHeight: new LineHeightStyle(LengthMetrics.vp(OrbitTokens.LINE_HEIGHT_CODE)),
    bodyLineHeight: new LineHeightStyle(LengthMetrics.vp(OrbitTokens.LINE_HEIGHT_PROSE)),
    headingLineHeight: new LineHeightStyle(LengthMetrics.vp(OrbitTokens.LINE_HEIGHT_HEADING)),
    headingSmLineHeight: new LineHeightStyle(LengthMetrics.vp(OrbitTokens.LINE_HEIGHT_HEADING_SM)),
    breakWordParagraph: new ParagraphStyle({
      wordBreak: WordBreak.BREAK_WORD
    }),
    inlineCodeBgLight: new BackgroundColorStyle({
      color: '#EFF1F5',
      radius: 4
    }),
    inlineCodeBgDark: new BackgroundColorStyle({
      color: '#282B36',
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

function getPooledCodeTextStyle(hex: string, bold: boolean, italic: boolean): TextStyle {
  const key = `${hex}|${bold ? 1 : 0}|${italic ? 1 : 0}`;
  const hit = codeTextStylePool.get(key);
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
  if (codeTextStylePool.size < 256) {
    codeTextStylePool.set(key, style);
  }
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
  const hit = inlineTextStylePool.get(key);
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
  if (inlineTextStylePool.size < 256) {
    inlineTextStylePool.set(key, style);
  }
  return style;
}

function getPooledDecoration(type: TextDecorationType, hex: string): DecorationStyle {
  const key = `${type}|${hex}`;
  const hit = inlineDecorationPool.get(key);
  if (hit !== undefined) {
    return hit;
  }
  const dec = new DecorationStyle({
    type: type,
    color: hex
  });
  if (inlineDecorationPool.size < 64) {
    inlineDecorationPool.set(key, dec);
  }
  return dec;
}

function getLru(cache: Map<string, StyledString>, key: string): StyledString | undefined {
  const hit = cache.get(key);
  if (hit !== undefined) {
    cache.delete(key);
    cache.set(key, hit);
  }
  return hit;
}

function putLru(cache: Map<string, StyledString>, key: string, value: StyledString, limit: number): void {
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
  showLineNumbers: boolean
): StyledString {
  const fullKey = `${cacheKey}|${isDark ? 'd' : 'l'}|${showLineNumbers ? '1' : '0'}`;
  if (cacheKey.length > 0) {
    const cached = getLru(codeStyledCache, fullKey);
    if (cached !== undefined) {
      return cached;
    }
  }

  const defaultHex = isDark ? '#E2E8F0' : '#24292F';
  const mutedHex = isDark ? '#7B8196' : '#6E7487';
  const defaultStyle = getPooledCodeTextStyle(defaultHex, false, false);
  const mutedStyle = getPooledCodeTextStyle(mutedHex, false, false);

  const chunks: string[] = [];
  const styles: StyleOptions[] = [];
  let offset = 0;

  if (lines.length > 0) {
    for (let lIdx = 0; lIdx < lines.length; lIdx++) {
      const ln = lines[lIdx];
      if (showLineNumbers) {
        const lineNo = ln.line_number > 0 ? ln.line_number : lIdx + 1;
        const prefix = `${lineNo.toString().padStart(3, ' ')}  `;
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
  } else {
    for (let lIdx = 0; lIdx < rawLines.length; lIdx++) {
      if (showLineNumbers) {
        const prefix = `${(lIdx + 1).toString().padStart(3, ' ')}  `;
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
    if (cacheKey.length > 0) {
      putLru(codeStyledCache, fullKey, built, CODE_STYLED_CACHE_LIMIT);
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
  onTapMath?: (tex: string, mathMl: string) => void
): StyledString {
  let hasInteractive = false;
  for (let i = 0; i < spans.length; i++) {
    const sp = spans[i];
    if (sp.href.length > 0 || isInlineMath(sp)) {
      hasInteractive = true;
      break;
    }
  }

  const fullKey = `${cacheKey}|h${headingLevel}|${colorKind}|${isDark ? 'd' : 'l'}`;
  if (!hasInteractive && cacheKey.length > 0) {
    const cached = getLru(richStyledCache, fullKey);
    if (cached !== undefined) {
      return cached;
    }
  }

  const baseSizeFp = headingLevel > 0
    ? (headingLevel <= 2 ? OrbitTokens.FONT_SHEET_TITLE : OrbitTokens.FONT_BODY)
    : OrbitTokens.FONT_BODY;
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
            headingLevel > 0 ? baseWeight : FontWeight.Medium,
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
      if (headingLevel === 0 && (sp.bold || sp.italic)) {
        overlayStyles.push({
          start: offset,
          length: sp.text.length,
          styledKey: StyledStringKey.FONT,
          styledValue: getPooledInlineTextStyle(
            baseHex,
            baseSizeFp,
            sp.bold ? FontWeight.Bold : FontWeight.Normal,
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
  if (!hasInteractive && cacheKey.length > 0) {
    putLru(richStyledCache, fullKey, built, RICH_STYLED_CACHE_LIMIT);
  }
  return built;
}

export function clearStyledTextCaches(): void {
  codeStyledCache.clear();
  richStyledCache.clear();
}
