function escapeHtmlText(raw: string): string {
  return raw
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;');
}

export function buildDiagramLightboxHtml(svg: string, isDark: boolean): string {
  const fgHex = isDark ? '#F1F2F7' : '#14161D';
  const bgHex = isDark ? '#17181E' : '#FCFCFE';
  return [
    '<!doctype html>',
    '<html><head><meta charset="utf-8">',
    '<meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=5.0, user-scalable=yes">',
    '<style>',
    `html, body { margin: 0; padding: 0; width: 100%; height: 100%; background: ${bgHex}; color: ${fgHex}; overflow: auto; font-family: sans-serif; }`,
    '.wrap { width: 100%; min-height: 100%; display: flex; align-items: center; justify-content: center; box-sizing: border-box; padding: 16px; }',
    'svg { display: block; max-width: 100%; height: auto; }',
    '</style></head>',
    `<body><div class="wrap">${svg}</div></body></html>`
  ].join('\n');
}

export function buildMathLightboxHtml(tex: string, mathMl: string, isDark: boolean): string {
  const fgHex = isDark ? '#F1F2F7' : '#14161D';
  const bgHex = isDark ? '#17181E' : '#FCFCFE';
  const codeBg = isDark ? '#20222B' : '#F5F6F8';
  const borderHex = isDark ? 'rgba(255,255,255,0.12)' : 'rgba(20,22,29,0.12)';
  const escapedTex = escapeHtmlText(tex);
  const bodyHtml = mathMl.trim().length > 0
    ? `<div class="math">${mathMl}</div><pre class="tex">${escapedTex}</pre>`
    : `<pre class="tex">${escapedTex}</pre>`;
  return [
    '<!doctype html>',
    '<html><head><meta charset="utf-8">',
    '<meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=5.0, user-scalable=yes">',
    '<style>',
    `html, body { margin: 0; padding: 0; width: 100%; height: 100%; background: ${bgHex}; color: ${fgHex}; overflow: auto; font-family: -apple-system, BlinkMacSystemFont, sans-serif; }`,
    '.wrap { width: 100%; min-height: 100%; display: flex; flex-direction: column; align-items: center; justify-content: center; box-sizing: border-box; padding: 20px; gap: 16px; }',
    '.math { font-size: 22px; line-height: 1.6; max-width: 100%; overflow-x: auto; padding: 12px; }',
    `pre.tex { width: 100%; box-sizing: border-box; margin: 0; padding: 12px 14px; border-radius: 10px; background: ${codeBg}; border: 1px solid ${borderHex}; font-family: monospace; font-size: 13px; white-space: pre-wrap; word-break: break-word; }`,
    '</style></head>',
    `<body><div class="wrap">${bodyHtml}</div></body></html>`
  ].join('\n');
}
