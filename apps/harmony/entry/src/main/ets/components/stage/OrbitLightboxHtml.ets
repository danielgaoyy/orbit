const LIGHTBOX_LIGHT_FG: string = '#14161D'; // orbit_ink_primary (base)
const LIGHTBOX_DARK_FG: string = '#F1F2F7'; // orbit_ink_primary (dark)
const LIGHTBOX_LIGHT_BG: string = '#FCFCFE'; // orbit_surface_base (base)
const LIGHTBOX_DARK_BG: string = '#17181E'; // orbit_surface_base (dark)
const LIGHTBOX_LIGHT_CODE_BG: string = '#F5F6F8'; // orbit_code_bg (base)
const LIGHTBOX_DARK_CODE_BG: string = '#20222B'; // orbit_surface_raised (dark)
const LIGHTBOX_LIGHT_ZEBRA_BG: string = '#F8F9FB'; // subtle opaque stripe (base)
const LIGHTBOX_DARK_ZEBRA_BG: string = '#1C1E26'; // subtle opaque stripe (dark)
const LIGHTBOX_LIGHT_BORDER: string = 'rgba(20,22,29,0.13)'; // orbit_border_default (base)
const LIGHTBOX_DARK_BORDER: string = 'rgba(255,255,255,0.12)'; // orbit_border_default (dark)
const LIGHTBOX_LIGHT_STICKY_BORDER: string = 'rgba(20,22,29,0.22)'; // orbit_border_strong (base)
const LIGHTBOX_DARK_STICKY_BORDER: string = 'rgba(255,255,255,0.20)'; // orbit_border_strong (dark)
const LIGHTBOX_CSP_META: string =
  '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; style-src \'unsafe-inline\'; img-src \'none\';">';
const MATH_WRAP_OPEN: string = '<div class="math">';
const MATH_WRAP_CLOSE_WITH_TEX: string = '</div><pre class="tex">';
const MATH_WRAP_CLOSE: string = '</div>';

function escapeHtmlText(raw: string): string {
  return raw
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

function normalizeSafeBottomPx(safeBottomVp: number): number {
  if (!Number.isFinite(safeBottomVp) || safeBottomVp <= 0) {
    return 0;
  }
  return Math.round(safeBottomVp);
}

function resolveTableCellAlign(alignments: string[], colIdx: number): string {
  if (colIdx < 0 || colIdx >= alignments.length) {
    return 'left';
  }
  const normalized: string = alignments[colIdx].trim().toLowerCase();
  if (normalized === 'center' || normalized === 'right') {
    return normalized;
  }
  return 'left';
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

export function buildDiagramLightboxHtml(
  svg: string,
  isDark: boolean,
  safeBottomVp: number = 0
): string {
  const fgHex: string = isDark ? LIGHTBOX_DARK_FG : LIGHTBOX_LIGHT_FG;
  const bgHex: string = isDark ? LIGHTBOX_DARK_BG : LIGHTBOX_LIGHT_BG;
  const colorScheme: string = isDark ? 'dark' : 'light';
  const bottomPadPx: number = 16 + normalizeSafeBottomPx(safeBottomVp);
  return [
    '<!doctype html>',
    '<html><head><meta charset="utf-8">',
    LIGHTBOX_CSP_META,
    '<meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=5.0, user-scalable=yes, viewport-fit=cover">',
    '<style>',
    `html, body { margin: 0; padding: 0; width: 100%; height: 100%; color-scheme: ${colorScheme}; background: ${bgHex}; color: ${fgHex}; overflow: auto; font-family: 'HarmonyOS Sans SC', 'HarmonyOS Sans', sans-serif; }`,
    `.wrap { width: 100%; min-height: 100%; display: flex; align-items: center; justify-content: center; box-sizing: border-box; padding: 16px 16px ${bottomPadPx}px 16px; }`,
    'svg { display: block; max-width: 100%; height: auto; }',
    '</style></head>',
    `<body><div class="wrap">${svg}</div></body></html>`
  ].join('\n');
}

export function buildMathLightboxHtml(
  tex: string,
  mathMl: string,
  isDark: boolean,
  safeBottomVp: number = 0
): string {
  const fgHex: string = isDark ? LIGHTBOX_DARK_FG : LIGHTBOX_LIGHT_FG;
  const bgHex: string = isDark ? LIGHTBOX_DARK_BG : LIGHTBOX_LIGHT_BG;
  const codeBg: string = isDark ? LIGHTBOX_DARK_CODE_BG : LIGHTBOX_LIGHT_CODE_BG;
  const borderHex: string = isDark ? LIGHTBOX_DARK_BORDER : LIGHTBOX_LIGHT_BORDER;
  const colorScheme: string = isDark ? 'dark' : 'light';
  const bottomPadPx: number = 20 + normalizeSafeBottomPx(safeBottomVp);
  const escapedTex: string = escapeHtmlText(tex);
  const bodyHtml: string = mathMl.trim().length > 0
    ? `${MATH_WRAP_OPEN}${mathMl}${MATH_WRAP_CLOSE_WITH_TEX}${escapedTex}</pre>`
    : `<pre class="tex">${escapedTex}</pre>`;
  return [
    '<!doctype html>',
    '<html><head><meta charset="utf-8">',
    LIGHTBOX_CSP_META,
    '<meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=5.0, user-scalable=yes, viewport-fit=cover">',
    '<style>',
    `html, body { margin: 0; padding: 0; width: 100%; height: 100%; color-scheme: ${colorScheme}; background: ${bgHex}; color: ${fgHex}; overflow: auto; font-family: 'HarmonyOS Sans SC', 'HarmonyOS Sans', sans-serif; }`,
    `.wrap { width: 100%; min-height: 100%; display: flex; flex-direction: column; align-items: center; justify-content: center; box-sizing: border-box; padding: 20px 20px ${bottomPadPx}px 20px; gap: 16px; }`,
    '.math { font-size: 22px; line-height: 1.6; max-width: 100%; overflow-x: auto; padding: 12px; }',
    `pre.tex { width: 100%; box-sizing: border-box; margin: 0; padding: 12px 14px; border-radius: 10px; background: ${codeBg}; border: 1px solid ${borderHex}; font-family: monospace; font-size: 13px; white-space: pre-wrap; word-break: break-word; }`,
    '</style></head>',
    `<body><div class="wrap">${bodyHtml}</div></body></html>`
  ].join('\n');
}

export function buildTableLightboxHtml(
  headers: string[],
  rows: string[][],
  alignments: string[],
  isDark: boolean,
  safeBottomVp: number = 0
): string {
  const fgHex: string = isDark ? LIGHTBOX_DARK_FG : LIGHTBOX_LIGHT_FG;
  const bgHex: string = isDark ? LIGHTBOX_DARK_BG : LIGHTBOX_LIGHT_BG;
  const headerBg: string = isDark ? LIGHTBOX_DARK_CODE_BG : LIGHTBOX_LIGHT_CODE_BG;
  const zebraBg: string = isDark ? LIGHTBOX_DARK_ZEBRA_BG : LIGHTBOX_LIGHT_ZEBRA_BG;
  const borderHex: string = isDark ? LIGHTBOX_DARK_BORDER : LIGHTBOX_LIGHT_BORDER;
  const stickyBorderHex: string = isDark ? LIGHTBOX_DARK_STICKY_BORDER : LIGHTBOX_LIGHT_STICKY_BORDER;
  const colorScheme: string = isDark ? 'dark' : 'light';
  const bottomPadPx: number = 16 + normalizeSafeBottomPx(safeBottomVp);

  let colCount: number = headers.length;
  for (let r = 0; r < rows.length; r++) {
    if (rows[r].length > colCount) {
      colCount = rows[r].length;
    }
  }

  const colAligns: string[] = [];
  for (let c = 0; c < colCount; c++) {
    colAligns.push(resolveTableCellAlign(alignments, c));
  }

  const headParts: string[] = [];
  if (headers.length > 0 && colCount > 0) {
    headParts.push('<thead><tr>');
    for (let c = 0; c < colCount; c++) {
      const label: string = c < headers.length ? headers[c] : '';
      headParts.push(`<th style="text-align:${colAligns[c]};">${escapeHtmlText(label)}</th>`);
    }
    headParts.push('</tr></thead>');
  }

  const bodyParts: string[] = ['<tbody>'];
  for (let r = 0; r < rows.length; r++) {
    const row: string[] = rows[r];
    bodyParts.push('<tr>');
    for (let c = 0; c < colCount; c++) {
      const cell: string = c < row.length ? row[c] : '';
      bodyParts.push(`<td style="text-align:${colAligns[c]};">${escapeHtmlText(cell)}</td>`);
    }
    bodyParts.push('</tr>');
  }
  bodyParts.push('</tbody>');

  const tableHtml: string = `<table>${headParts.join('')}${bodyParts.join('')}</table>`;
  return [
    '<!doctype html>',
    '<html><head><meta charset="utf-8">',
    LIGHTBOX_CSP_META,
    '<meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=5.0, user-scalable=yes, viewport-fit=cover">',
    '<style>',
    `html, body { margin: 0; padding: 0; width: 100%; height: 100%; color-scheme: ${colorScheme}; background: ${bgHex}; color: ${fgHex}; overflow: auto; font-family: 'HarmonyOS Sans SC', 'HarmonyOS Sans', sans-serif; }`,
    `.wrap { width: max-content; min-width: 100%; box-sizing: border-box; padding: 12px 16px ${bottomPadPx}px 16px; }`,
    `table { width: 100%; border-collapse: separate; border-spacing: 0; border: 1px solid ${borderHex}; border-radius: 8px; font-size: 13px; line-height: 1.5; }`,
    `th, td { padding: 10px 12px; min-width: 72px; max-width: 320px; border-right: 1px solid ${borderHex}; border-bottom: 1px solid ${borderHex}; vertical-align: top; white-space: pre-wrap; word-break: break-word; }`,
    'th:last-child, td:last-child { border-right: none; }',
    'tbody tr:last-child td { border-bottom: none; }',
    `thead th { position: sticky; top: 0; z-index: 2; background: ${headerBg}; font-weight: 600; }`,
    `tbody td { background: ${bgHex}; }`,
    `tbody tr:nth-child(even) td { background: ${zebraBg}; }`,
    `thead th:first-child { position: sticky; left: 0; top: 0; z-index: 3; max-width: min(44vw, 220px); background: ${headerBg}; border-right: 1px solid ${stickyBorderHex}; }`,
    `tbody td:first-child { position: sticky; left: 0; z-index: 1; max-width: min(44vw, 220px); background: ${bgHex}; font-weight: 500; border-right: 1px solid ${stickyBorderHex}; }`,
    `tbody tr:nth-child(even) td:first-child { background: ${zebraBg}; }`,
    '</style></head>',
    `<body><div class="wrap">${tableHtml}</div></body></html>`
  ].join('\n');
}
