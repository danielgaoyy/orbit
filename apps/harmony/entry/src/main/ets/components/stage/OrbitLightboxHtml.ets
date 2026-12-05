const LIGHTBOX_LIGHT_FG: string = '#14161D'; // orbit_ink_primary (base)
const LIGHTBOX_DARK_FG: string = '#F1F2F7'; // orbit_ink_primary (dark)
const LIGHTBOX_LIGHT_BG: string = '#FCFCFE'; // orbit_surface_base (base)
const LIGHTBOX_DARK_BG: string = '#17181E'; // orbit_surface_base (dark)
const LIGHTBOX_LIGHT_CODE_BG: string = '#F5F6F8'; // orbit_code_bg (base)
const LIGHTBOX_DARK_CODE_BG: string = '#20222B'; // orbit_surface_raised (dark)
const LIGHTBOX_LIGHT_BORDER: string = 'rgba(20,22,29,0.13)'; // orbit_border_default (base)
const LIGHTBOX_DARK_BORDER: string = 'rgba(255,255,255,0.12)'; // orbit_border_default (dark)
const MATH_WRAP_OPEN: string = '<div class="math">';
const MATH_WRAP_CLOSE_WITH_TEX: string = '</div><pre class="tex">';
const MATH_WRAP_CLOSE: string = '</div>';

function escapeHtmlText(raw: string): string {
  return raw
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;');
}

/**
 * Extracts the inner MathML payload previously emitted by `buildMathLightboxHtml`
 * without regex backtracking or prematurely truncating nested `<div>` elements.
 */
export function extractMathMlFromLightboxHtml(html: string): string {
  const startIdx: number = html.indexOf(MATH_WRAP_OPEN);
  if (startIdx < 0) {
    return '';
  }
  const contentStart: number = startIdx + MATH_WRAP_OPEN.length;
  const pairedEnd: number = html.indexOf(MATH_WRAP_CLOSE_WITH_TEX, contentStart);
  if (pairedEnd >= 0) {
    return html.slice(contentStart, pairedEnd);
  }
  const fallbackEnd: number = html.indexOf(MATH_WRAP_CLOSE, contentStart);
  return fallbackEnd >= 0 ? html.slice(contentStart, fallbackEnd) : '';
}

export function buildDiagramLightboxHtml(svg: string, isDark: boolean): string {
  const fgHex: string = isDark ? LIGHTBOX_DARK_FG : LIGHTBOX_LIGHT_FG;
  const bgHex: string = isDark ? LIGHTBOX_DARK_BG : LIGHTBOX_LIGHT_BG;
  const colorScheme: string = isDark ? 'dark' : 'light';
  return [
    '<!doctype html>',
    '<html><head><meta charset="utf-8">',
    '<meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=5.0, user-scalable=yes">',
    '<style>',
    `html, body { margin: 0; padding: 0; width: 100%; height: 100%; color-scheme: ${colorScheme}; background: ${bgHex}; color: ${fgHex}; overflow: auto; font-family: sans-serif; }`,
    '.wrap { width: 100%; min-height: 100%; display: flex; align-items: center; justify-content: center; box-sizing: border-box; padding: 16px; }',
    'svg { display: block; max-width: 100%; height: auto; }',
    '</style></head>',
    `<body><div class="wrap">${svg}</div></body></html>`
  ].join('\n');
}

export function buildMathLightboxHtml(tex: string, mathMl: string, isDark: boolean): string {
  const fgHex: string = isDark ? LIGHTBOX_DARK_FG : LIGHTBOX_LIGHT_FG;
  const bgHex: string = isDark ? LIGHTBOX_DARK_BG : LIGHTBOX_LIGHT_BG;
  const codeBg: string = isDark ? LIGHTBOX_DARK_CODE_BG : LIGHTBOX_LIGHT_CODE_BG;
  const borderHex: string = isDark ? LIGHTBOX_DARK_BORDER : LIGHTBOX_LIGHT_BORDER;
  const colorScheme: string = isDark ? 'dark' : 'light';
  const escapedTex: string = escapeHtmlText(tex);
  const bodyHtml: string = mathMl.trim().length > 0
    ? `${MATH_WRAP_OPEN}${mathMl}${MATH_WRAP_CLOSE_WITH_TEX}${escapedTex}</pre>`
    : `<pre class="tex">${escapedTex}</pre>`;
  return [
    '<!doctype html>',
    '<html><head><meta charset="utf-8">',
    '<meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=5.0, user-scalable=yes">',
    '<style>',
    `html, body { margin: 0; padding: 0; width: 100%; height: 100%; color-scheme: ${colorScheme}; background: ${bgHex}; color: ${fgHex}; overflow: auto; font-family: -apple-system, BlinkMacSystemFont, sans-serif; }`,
    '.wrap { width: 100%; min-height: 100%; display: flex; flex-direction: column; align-items: center; justify-content: center; box-sizing: border-box; padding: 20px; gap: 16px; }',
    '.math { font-size: 22px; line-height: 1.6; max-width: 100%; overflow-x: auto; padding: 12px; }',
    `pre.tex { width: 100%; box-sizing: border-box; margin: 0; padding: 12px 14px; border-radius: 10px; background: ${codeBg}; border: 1px solid ${borderHex}; font-family: monospace; font-size: 13px; white-space: pre-wrap; word-break: break-word; }`,
    '</style></head>',
    `<body><div class="wrap">${bodyHtml}</div></body></html>`
  ].join('\n');
}
