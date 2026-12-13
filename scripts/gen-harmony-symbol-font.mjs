#!/usr/bin/env node
/**
 * Generate HarmonyOS optical-weight-matched custom icon font (`orbit_symbols.ttf`)
 * and its synchronized ArkTS codepoint registry (`OrbitSymbolFont.ets`).
 *
 * Optical calibration (matched to HarmonyOS 6/7 `sys.symbol.*` Regular / FontWeight.Normal):
 * - Grid: 24x24 design space mapped into 1024 UPM (ascender 896, descender -128)
 * - Optical scale: 0.88 around (12, 12) => ~12.5% optical safe padding matching `sys.symbol.*`
 * - Stroke weight: 1.54px on 24x24 grid (~58 font units at 1024 UPM), rounded caps & joins
 * - Winding rule: TrueType non-zero (CW outer = +1 solid, CCW inner = -1 cutout)
 *
 * Usage:
 *   node scripts/gen-harmony-symbol-font.mjs
 *   node scripts/gen-harmony-symbol-font.mjs --check
 *   node scripts/gen-harmony-symbol-font.mjs --contact-sheet /tmp/orbit_symbols.png
 */
import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';
import { fileURLToPath } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, '..');

const TTF_OUT_PATH = path.join(
  REPO_ROOT,
  'apps/harmony/entry/src/main/resources/rawfile/fonts/orbit_symbols.ttf'
);
const ETS_OUT_PATH = path.join(
  REPO_ROOT,
  'apps/harmony/entry/src/main/ets/theme/OrbitSymbolFont.ets'
);

const UPM = 1024;
const ASCENDER = 896;
const DESCENDER = -128;
const OPTICAL_SCALE = 0.88;
const STROKE_WIDTH = 1.54;
const HALF_W = STROKE_WIDTH / 2;

// 21 curated developer / Git / IDE glyphs not covered by `sys.symbol.*` (PUA U+E900..U+E914).
// Proportioned and corner-softened to harmonize optically with HarmonyOS 6/7 `sys.symbol.*`.
export const ORBIT_GLYPH_SPECS = [
  {
    codepoint: 0xe900,
    key: 'GIT_BRANCH',
    name: 'git_branch',
    shapes: [
      { type: 'path', d: 'M15 6a9 9 0 0 0-9 9V3' },
      { type: 'circle', cx: 18, cy: 6, r: 3 },
      { type: 'circle', cx: 6, cy: 18, r: 3 }
    ]
  },
  {
    codepoint: 0xe901,
    key: 'GIT_FORK',
    name: 'git_fork',
    shapes: [
      { type: 'circle', cx: 12, cy: 18, r: 3 },
      { type: 'circle', cx: 6, cy: 6, r: 3 },
      { type: 'circle', cx: 18, cy: 6, r: 3 },
      { type: 'path', d: 'M18 9v1.5a1.5 1.5 0 0 1-1.5 1.5h-9A1.5 1.5 0 0 1 6 10.5V9' },
      { type: 'path', d: 'M12 12v3' }
    ]
  },
  {
    codepoint: 0xe902,
    key: 'GIT_PULL_REQUEST',
    name: 'git_pull_request',
    shapes: [
      { type: 'circle', cx: 18, cy: 18, r: 3 },
      { type: 'circle', cx: 6, cy: 6, r: 3 },
      { type: 'path', d: 'M13 6h2.5A2.5 2.5 0 0 1 18 8.5V15' },
      { type: 'line', x1: 6, y1: 9, x2: 6, y2: 21 }
    ]
  },
  {
    codepoint: 0xe903,
    key: 'GIT_COMPARE',
    name: 'git_compare',
    shapes: [
      { type: 'circle', cx: 5, cy: 6, r: 2.8 },
      { type: 'path', d: 'M12 6h4.5A2.5 2.5 0 0 1 19 8.5V15.2' },
      { type: 'path', d: 'm15 9-3-3 3-3' },
      { type: 'circle', cx: 19, cy: 18, r: 2.8 },
      { type: 'path', d: 'M12 18H7.5A2.5 2.5 0 0 1 5 15.5V8.8' },
      { type: 'path', d: 'm9 15 3 3-3 3' }
    ]
  },
  {
    codepoint: 0xe904,
    key: 'FILE_DIFF',
    name: 'file_diff',
    shapes: [
      {
        type: 'path',
        d: 'M6.5 21.5A2.5 2.5 0 0 1 4 19V5a2.5 2.5 0 0 1 2.5-2.5H14a2.4 2.4 0 0 1 1.7.7l3.6 3.6A2.4 2.4 0 0 1 20 8.5V19a2.5 2.5 0 0 1-2.5 2.5Z'
      },
      { type: 'path', d: 'M9 10h6' },
      { type: 'path', d: 'M12 13V7' },
      { type: 'path', d: 'M9 17h6' }
    ]
  },
  {
    codepoint: 0xe905,
    key: 'FOLDER_GIT',
    name: 'folder_git',
    shapes: [
      { type: 'path', d: 'M18 19a5 5 0 0 1-5-5v6.5' },
      {
        type: 'path',
        d: 'M9 20H4.5A2.5 2.5 0 0 1 2 17.5v-12A2.5 2.5 0 0 1 4.5 3h3.4a2 2 0 0 1 1.68.9l.84 1.2A2 2 0 0 0 12.1 6h7.4A2.5 2.5 0 0 1 22 8.5V13'
      },
      { type: 'circle', cx: 13, cy: 12, r: 2 },
      { type: 'circle', cx: 20, cy: 19, r: 2 }
    ]
  },
  {
    codepoint: 0xe906,
    key: 'TERMINAL',
    name: 'terminal',
    shapes: [
      { type: 'path', d: 'M12 19h8' },
      { type: 'path', d: 'm4 17 6-6-6-6' }
    ]
  },
  {
    codepoint: 0xe907,
    key: 'TERMINAL_SQUARE',
    name: 'terminal_square',
    shapes: [
      { type: 'rect', x: 3, y: 3, width: 18, height: 18, rx: 3.5 },
      { type: 'path', d: 'm7.5 11.5 2.5-2.5-2.5-2.5' },
      { type: 'path', d: 'M12 14h4.5' }
    ]
  },
  {
    codepoint: 0xe908,
    key: 'WORKFLOW',
    name: 'workflow',
    shapes: [
      { type: 'rect', x: 3, y: 3, width: 8, height: 8, rx: 2.5 },
      { type: 'path', d: 'M7 11v3.5A2.5 2.5 0 0 0 9.5 17H13' },
      { type: 'rect', x: 13, y: 13, width: 8, height: 8, rx: 2.5 }
    ]
  },
  {
    codepoint: 0xe909,
    key: 'BRAIN',
    name: 'brain',
    shapes: [
      { type: 'path', d: 'M12 18V5' },
      { type: 'path', d: 'M15 13a4.17 4.17 0 0 1-3-4 4.17 4.17 0 0 1-3 4' },
      { type: 'path', d: 'M17.707 6.294A3 3 0 1 0 12 5a3 3 0 1 0-5.707 1.294' },
      { type: 'path', d: 'M17.996 5.125a4 4 0 0 1 2.526 5.77' },
      { type: 'path', d: 'M18 18a4 4 0 0 0 2-7.465' },
      { type: 'path', d: 'M19.967 17.482a4 4 0 1 1-7.967.517 4 4 0 1 1-7.967-.517' },
      { type: 'path', d: 'M6 18a4 4 0 0 1-2-7.465' },
      { type: 'path', d: 'M6.004 5.125a4 4 0 0 0-2.526 5.77' }
    ]
  },
  {
    codepoint: 0xe90a,
    key: 'PLUG_MCP',
    name: 'plug_mcp',
    shapes: [
      { type: 'path', d: 'M12 22v-5' },
      { type: 'path', d: 'M15 8V2.5' },
      { type: 'path', d: 'M9 8V2.5' },
      {
        type: 'path',
        d: 'M16.5 8A1.5 1.5 0 0 1 18 9.5V13a4 4 0 0 1-4 4h-4a4 4 0 0 1-4-4V9.5A1.5 1.5 0 0 1 7.5 8Z'
      }
    ]
  },
  {
    codepoint: 0xe90b,
    key: 'FOLD_VERTICAL',
    name: 'fold_vertical',
    shapes: [
      { type: 'path', d: 'M12 22v-6' },
      { type: 'path', d: 'M12 8V2' },
      { type: 'path', d: 'm15 19-3-3-3 3' },
      { type: 'path', d: 'm15 5-3 3-3-3' },
      { type: 'path', d: 'M4 12H2' },
      { type: 'path', d: 'M10 12H8' },
      { type: 'path', d: 'M16 12h-2' },
      { type: 'path', d: 'M22 12h-2' }
    ]
  },
  {
    codepoint: 0xe90c,
    key: 'CHEVRONS_UP_DOWN',
    name: 'chevrons_up_down',
    shapes: [
      { type: 'path', d: 'm7 15 5 5 5-5' },
      { type: 'path', d: 'm7 9 5-5 5 5' }
    ]
  },
  {
    codepoint: 0xe90d,
    key: 'GRIP_VERTICAL',
    name: 'grip_vertical',
    shapes: [
      { type: 'dot', cx: 9, cy: 5.5, r: 1.2 },
      { type: 'dot', cx: 9, cy: 12, r: 1.2 },
      { type: 'dot', cx: 9, cy: 18.5, r: 1.2 },
      { type: 'dot', cx: 15, cy: 5.5, r: 1.2 },
      { type: 'dot', cx: 15, cy: 12, r: 1.2 },
      { type: 'dot', cx: 15, cy: 18.5, r: 1.2 }
    ]
  },
  {
    codepoint: 0xe90e,
    key: 'CORNER_DOWN_RIGHT',
    name: 'corner_down_right',
    shapes: [
      { type: 'path', d: 'm15 10 5 5-5 5' },
      { type: 'path', d: 'M4 4v7a4 4 0 0 0 4 4h12' }
    ]
  },
  {
    codepoint: 0xe90f,
    key: 'DATABASE',
    name: 'database',
    shapes: [
      { type: 'ellipse', cx: 12, cy: 5.5, rx: 8.5, ry: 2.8 },
      { type: 'path', d: 'M3.5 5.5v13a8.5 2.8 0 0 0 17 0v-13' },
      { type: 'path', d: 'M3.5 12a8.5 2.8 0 0 0 17 0' }
    ]
  },
  {
    codepoint: 0xe910,
    key: 'FILM',
    name: 'film',
    shapes: [
      { type: 'rect', x: 3, y: 3, width: 18, height: 18, rx: 3 },
      { type: 'path', d: 'M7.5 3v18' },
      { type: 'path', d: 'M16.5 3v18' },
      { type: 'path', d: 'M3 7.5h4.5' },
      { type: 'path', d: 'M3 12h18' },
      { type: 'path', d: 'M3 16.5h4.5' },
      { type: 'path', d: 'M16.5 7.5H21' },
      { type: 'path', d: 'M16.5 16.5H21' }
    ]
  },
  {
    codepoint: 0xe911,
    key: 'MUSIC',
    name: 'music',
    shapes: [
      { type: 'path', d: 'M20.5 16V3.5a1 1 0 0 0-1.28-.96l-9.5 2.75a1 1 0 0 0-.72.96V18.5' },
      { type: 'circle', cx: 17.5, cy: 16, r: 3 },
      { type: 'circle', cx: 6, cy: 18.5, r: 3 }
    ]
  },
  {
    codepoint: 0xe912,
    key: 'FILE_CODE',
    name: 'file_code',
    shapes: [
      {
        type: 'path',
        d: 'M4 12.15V5a2.5 2.5 0 0 1 2.5-2.5H14a2.4 2.4 0 0 1 1.7.7l3.6 3.6A2.4 2.4 0 0 1 20 8.5V19a2.5 2.5 0 0 1-2.5 2.5h-2.85'
      },
      { type: 'path', d: 'M14 2.5V7a1.5 1.5 0 0 0 1.5 1.5H20' },
      { type: 'path', d: 'm5 15.5-3 3 3 3' },
      { type: 'path', d: 'm9 21.5 3-3-3-3' }
    ]
  },
  {
    codepoint: 0xe913,
    key: 'FILE_JSON',
    name: 'file_json',
    shapes: [
      {
        type: 'path',
        d: 'M14 21.5h3.5A2.5 2.5 0 0 0 20 19V8.5a2.4 2.4 0 0 0-.7-1.7l-3.6-3.6a2.4 2.4 0 0 0-1.7-.7H6.5A2.5 2.5 0 0 0 4 5v5'
      },
      { type: 'path', d: 'M14 2.5V7a1.5 1.5 0 0 0 1.5 1.5H20' },
      { type: 'path', d: 'M5 14a1 1 0 0 0-1 1v2a1 1 0 0 1-1 1 1 1 0 0 1 1 1v2a1 1 0 0 0 1 1' },
      { type: 'path', d: 'M9 22a1 1 0 0 0 1-1v-2a1 1 0 0 1 1-1 1 1 0 0 1-1-1v-2a1 1 0 0 0-1-1' }
    ]
  },
  {
    codepoint: 0xe914,
    key: 'FILE_COG',
    name: 'file_cog',
    shapes: [
      { type: 'path', d: 'M14 2.5V7a1.5 1.5 0 0 0 1.5 1.5H20' },
      { type: 'path', d: 'M20 8.5V19a2.5 2.5 0 0 1-2.5 2.5h-3.7' },
      {
        type: 'path',
        d: 'M4 10.6V5a2.5 2.5 0 0 1 2.5-2.5H14a2.4 2.4 0 0 1 1.7.7l3.6 3.6A2.4 2.4 0 0 1 20 8.5'
      },
      { type: 'circle', cx: 7, cy: 18, r: 2.6 },
      { type: 'path', d: 'm3.6 19.4.9-.37' },
      { type: 'path', d: 'm4.5 16.97-.9-.37' },
      { type: 'path', d: 'm5.97 15.5-.37-.9' },
      { type: 'path', d: 'm5.97 20.5-.37.9' },
      { type: 'path', d: 'm8.03 15.5.37-.9' },
      { type: 'path', d: 'm8.4 21.4-.37-.9' },
      { type: 'path', d: 'm9.5 16.97.9-.37' },
      { type: 'path', d: 'm9.5 19.03.9.37' }
    ]
  }
];

function tokenizePath(d) {
  const tokens = [];
  const re = /([AaCcHhLlMmQqSsTtVvZz])|([+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)/g;
  let m;
  while ((m = re.exec(d)) !== null) {
    if (m[1]) tokens.push({ type: 'cmd', value: m[1] });
    else tokens.push({ type: 'num', value: parseFloat(m[2]) });
  }
  return tokens;
}

function sampleArc(x1, y1, rxIn, ryIn, phiDeg, largeArc, sweep, x2, y2, out) {
  let rx = Math.abs(rxIn);
  let ry = Math.abs(ryIn);
  if (rx < 1e-6 || ry < 1e-6 || Math.hypot(x2 - x1, y2 - y1) < 1e-6) {
    out.push([x2, y2]);
    return;
  }
  const phi = (phiDeg * Math.PI) / 180;
  const cosP = Math.cos(phi);
  const sinP = Math.sin(phi);
  const dx2 = (x1 - x2) / 2;
  const dy2 = (y1 - y2) / 2;
  const x1p = cosP * dx2 + sinP * dy2;
  const y1p = -sinP * dx2 + cosP * dy2;

  const lam = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry);
  if (lam > 1) {
    const s = Math.sqrt(lam);
    rx *= s;
    ry *= s;
  }
  const rx2 = rx * rx;
  const ry2 = ry * ry;
  const num = Math.max(0, rx2 * ry2 - rx2 * y1p * y1p - ry2 * x1p * x1p);
  const den = rx2 * y1p * y1p + ry2 * x1p * x1p;
  const coef = (largeArc === sweep ? -1 : 1) * Math.sqrt(den > 1e-12 ? num / den : 0);
  const cxp = coef * ((rx * y1p) / ry);
  const cyp = coef * (-(ry * x1p) / rx);
  const cx = cosP * cxp - sinP * cyp + (x1 + x2) / 2;
  const cy = sinP * cxp + cosP * cyp + (y1 + y2) / 2;

  const vecAngle = (ux, uy, vx, vy) => {
    const dot = ux * vx + uy * vy;
    const len = Math.hypot(ux, uy) * Math.hypot(vx, vy);
    let ang = Math.acos(Math.max(-1, Math.min(1, dot / (len || 1))));
    if (ux * vy - uy * vx < 0) ang = -ang;
    return ang;
  };
  const theta1 = vecAngle(1, 0, (x1p - cxp) / rx, (y1p - cyp) / ry);
  let dTheta = vecAngle((x1p - cxp) / rx, (y1p - cyp) / ry, (-x1p - cxp) / rx, (-y1p - cyp) / ry);
  if (!sweep && dTheta > 0) dTheta -= Math.PI * 2;
  if (sweep && dTheta < 0) dTheta += Math.PI * 2;

  const steps = Math.max(6, Math.ceil(Math.abs(dTheta) / (Math.PI / 14)));
  for (let i = 1; i <= steps; i++) {
    const t = theta1 + (dTheta * i) / steps;
    const ct = Math.cos(t);
    const st = Math.sin(t);
    out.push([
      cosP * (rx * ct) - sinP * (ry * st) + cx,
      sinP * (rx * ct) + cosP * (ry * st) + cy
    ]);
  }
}

function parseSvgPathToPolylines(d) {
  const tokens = tokenizePath(d);
  const polylines = [];
  let idx = 0;
  let cx = 0;
  let cy = 0;
  let sx = 0;
  let sy = 0;
  let lastCmd = '';
  let cur = null;

  const nextNum = () => {
    if (idx >= tokens.length || tokens[idx].type !== 'num') {
      throw new Error(`Expected number in path: ${d}`);
    }
    return tokens[idx++].value;
  };
  const hasNum = () => idx < tokens.length && tokens[idx].type === 'num';

  const startSubpath = (x, y) => {
    cur = { pts: [[x, y]], closed: false };
    polylines.push(cur);
    cx = sx = x;
    cy = sy = y;
  };

  while (idx < tokens.length) {
    let cmd;
    if (tokens[idx].type === 'cmd') {
      cmd = tokens[idx++].value;
    } else {
      cmd = lastCmd === 'M' ? 'L' : lastCmd === 'm' ? 'l' : lastCmd;
    }
    switch (cmd) {
      case 'M':
      case 'm': {
        let first = true;
        while (hasNum()) {
          let x = nextNum();
          let y = nextNum();
          if (cmd === 'm') { x += cx; y += cy; }
          if (first) { startSubpath(x, y); first = false; }
          else { cur.pts.push([x, y]); cx = x; cy = y; }
        }
        break;
      }
      case 'L':
      case 'l': {
        while (hasNum()) {
          let x = nextNum();
          let y = nextNum();
          if (cmd === 'l') { x += cx; y += cy; }
          cur.pts.push([x, y]);
          cx = x; cy = y;
        }
        break;
      }
      case 'H':
      case 'h': {
        while (hasNum()) {
          let x = nextNum();
          if (cmd === 'h') x += cx;
          cur.pts.push([x, cy]);
          cx = x;
        }
        break;
      }
      case 'V':
      case 'v': {
        while (hasNum()) {
          let y = nextNum();
          if (cmd === 'v') y += cy;
          cur.pts.push([cx, y]);
          cy = y;
        }
        break;
      }
      case 'C':
      case 'c': {
        while (hasNum()) {
          let x1 = nextNum(), y1 = nextNum(), x2 = nextNum(), y2 = nextNum(), x = nextNum(), y = nextNum();
          if (cmd === 'c') { x1 += cx; y1 += cy; x2 += cx; y2 += cy; x += cx; y += cy; }
          for (let i = 1; i <= 12; i++) {
            const t = i / 12, mt = 1 - t;
            cur.pts.push([
              mt*mt*mt*cx + 3*mt*mt*t*x1 + 3*mt*t*t*x2 + t*t*t*x,
              mt*mt*mt*cy + 3*mt*mt*t*y1 + 3*mt*t*t*y2 + t*t*t*y
            ]);
          }
          cx = x; cy = y;
        }
        break;
      }
      case 'A':
      case 'a': {
        while (hasNum()) {
          const rx = nextNum(), ry = nextNum(), rot = nextNum();
          const large = nextNum() !== 0;
          const sweep = nextNum() !== 0;
          let x = nextNum(), y = nextNum();
          if (cmd === 'a') { x += cx; y += cy; }
          sampleArc(cx, cy, rx, ry, rot, large, sweep, x, y, cur.pts);
          cx = x; cy = y;
        }
        break;
      }
      case 'Z':
      case 'z': {
        if (cur) { cur.closed = true; cx = sx; cy = sy; }
        break;
      }
      default:
        throw new Error(`Unsupported SVG path command "${cmd}" in: ${d}`);
    }
    lastCmd = cmd;
  }
  return polylines;
}

function dedupePts(pts, closed) {
  const out = [];
  for (const p of pts) {
    if (out.length === 0 || Math.hypot(p[0] - out[out.length - 1][0], p[1] - out[out.length - 1][1]) > 1e-4) {
      out.push(p);
    }
  }
  if (closed && out.length > 1 && Math.hypot(out[0][0] - out[out.length - 1][0], out[0][1] - out[out.length - 1][1]) < 1e-4) {
    out.pop();
  }
  return out;
}

function signedArea(pts) {
  let a = 0;
  for (let i = 0; i < pts.length; i++) {
    const [x1, y1] = pts[i];
    const [x2, y2] = pts[(i + 1) % pts.length];
    a += x1 * y2 - x2 * y1;
  }
  return a / 2;
}

function addArcFan(out, cx, cy, r, aStart, aEnd, ccw) {
  let delta = aEnd - aStart;
  if (ccw) { while (delta <= 0) delta += Math.PI * 2; }
  else { while (delta >= 0) delta -= Math.PI * 2; }
  const steps = Math.max(2, Math.ceil(Math.abs(delta) / (Math.PI / 8)));
  for (let i = 0; i <= steps; i++) {
    const a = aStart + (delta * i) / steps;
    out.push([cx + Math.cos(a) * r, cy + Math.sin(a) * r]);
  }
}

function expandOpenPolyline(rawPts, hw) {
  const pts = dedupePts(rawPts, false);
  if (pts.length === 0) return [];
  if (pts.length === 1) {
    const [cx, cy] = pts[0];
    const c = [];
    for (let i = 0; i < 20; i++) {
      const a = (i / 20) * Math.PI * 2;
      c.push([cx + Math.cos(a) * hw, cy + Math.sin(a) * hw]);
    }
    return [c];
  }
  const nSeg = pts.length - 1;
  const norms = [];
  for (let i = 0; i < nSeg; i++) {
    const dx = pts[i + 1][0] - pts[i][0];
    const dy = pts[i + 1][1] - pts[i][1];
    const len = Math.hypot(dx, dy) || 1;
    norms.push([dy / len, -dx / len]);
  }

  const leftSide = [[pts[0][0] + norms[0][0] * hw, pts[0][1] + norms[0][1] * hw]];
  for (let i = 1; i < nSeg; i++) {
    const [n1x, n1y] = norms[i - 1];
    const [n2x, n2y] = norms[i];
    const cross = n1x * n2y - n1y * n2x;
    const dot = Math.max(-1, Math.min(1, n1x * n2x + n1y * n2y));
    const [px, py] = pts[i];
    if (dot > 0.995) {
      leftSide.push([px + n2x * hw, py + n2y * hw]);
    } else if (cross > 0) {
      addArcFan(leftSide, px, py, hw, Math.atan2(n1y, n1x), Math.atan2(n2y, n2x), true);
    } else {
      const denom = 1 + dot;
      if (denom > 0.15) {
        const bx = (n1x + n2x) / denom;
        const by = (n1y + n2y) / denom;
        if (Math.hypot(bx, by) <= 2.2) leftSide.push([px + bx * hw, py + by * hw]);
        else { leftSide.push([px + n1x * hw, py + n1y * hw], [px + n2x * hw, py + n2y * hw]); }
      } else {
        leftSide.push([px + n1x * hw, py + n1y * hw], [px + n2x * hw, py + n2y * hw]);
      }
    }
  }
  leftSide.push([pts[nSeg][0] + norms[nSeg - 1][0] * hw, pts[nSeg][1] + norms[nSeg - 1][1] * hw]);

  const endCap = [];
  const [enx, eny] = norms[nSeg - 1];
  addArcFan(endCap, pts[nSeg][0], pts[nSeg][1], hw, Math.atan2(eny, enx), Math.atan2(-eny, -enx), true);

  const rightSide = [[pts[nSeg][0] - norms[nSeg - 1][0] * hw, pts[nSeg][1] - norms[nSeg - 1][1] * hw]];
  for (let i = nSeg - 1; i >= 1; i--) {
    const n1x = -norms[i][0], n1y = -norms[i][1];
    const n2x = -norms[i - 1][0], n2y = -norms[i - 1][1];
    const cross = n1x * n2y - n1y * n2x;
    const dot = Math.max(-1, Math.min(1, n1x * n2x + n1y * n2y));
    const [px, py] = pts[i];
    if (dot > 0.995) {
      rightSide.push([px + n2x * hw, py + n2y * hw]);
    } else if (cross > 0) {
      addArcFan(rightSide, px, py, hw, Math.atan2(n1y, n1x), Math.atan2(n2y, n2x), true);
    } else {
      const denom = 1 + dot;
      if (denom > 0.15) {
        const bx = (n1x + n2x) / denom;
        const by = (n1y + n2y) / denom;
        if (Math.hypot(bx, by) <= 2.2) rightSide.push([px + bx * hw, py + by * hw]);
        else { rightSide.push([px + n1x * hw, py + n1y * hw], [px + n2x * hw, py + n2y * hw]); }
      } else {
        rightSide.push([px + n1x * hw, py + n1y * hw], [px + n2x * hw, py + n2y * hw]);
      }
    }
  }
  rightSide.push([pts[0][0] - norms[0][0] * hw, pts[0][1] - norms[0][1] * hw]);

  const startCap = [];
  const [snx, sny] = norms[0];
  addArcFan(startCap, pts[0][0], pts[0][1], hw, Math.atan2(-sny, -snx), Math.atan2(sny, snx), true);

  return [dedupePts([...leftSide, ...endCap.slice(1, -1), ...rightSide, ...startCap.slice(1, -1)], true)];
}

function expandClosedPolyline(rawPts, hw) {
  let pts = dedupePts(rawPts, true);
  if (pts.length < 3) return expandOpenPolyline(rawPts, hw).map((p) => ({ pts: p, isHole: false }));
  if (signedArea(pts) < 0) pts = [...pts].reverse();
  const n = pts.length;
  const outNorms = [];
  for (let i = 0; i < n; i++) {
    const p1 = pts[i], p2 = pts[(i + 1) % n];
    const dx = p2[0] - p1[0], dy = p2[1] - p1[1];
    const len = Math.hypot(dx, dy) || 1;
    outNorms.push([dy / len, -dx / len]);
  }
  const outer = [];
  const inner = [];
  for (let i = 0; i < n; i++) {
    const [n1x, n1y] = outNorms[(i - 1 + n) % n];
    const [n2x, n2y] = outNorms[i];
    const [px, py] = pts[i];
    const cross = n1x * n2y - n1y * n2x;
    const dot = Math.max(-1, Math.min(1, n1x * n2x + n1y * n2y));
    if (dot > 0.995) {
      outer.push([px + n2x * hw, py + n2y * hw]);
      inner.push([px - n2x * hw, py - n2y * hw]);
    } else if (cross > 0) {
      addArcFan(outer, px, py, hw, Math.atan2(n1y, n1x), Math.atan2(n2y, n2x), true);
      const denom = Math.max(0.25, 1 + dot);
      inner.push([px - ((n1x + n2x) / denom) * hw, py - ((n1y + n2y) / denom) * hw]);
    } else {
      const denom = Math.max(0.25, 1 + dot);
      outer.push([px + ((n1x + n2x) / denom) * hw, py + ((n1y + n2y) / denom) * hw]);
      addArcFan(inner, px, py, hw, Math.atan2(-n1y, -n1x), Math.atan2(-n2y, -n2x), false);
    }
  }
  return [
    { pts: dedupePts(outer, true), isHole: false },
    { pts: dedupePts(inner, true), isHole: true }
  ];
}

function sampleCircle(cx, cy, r, steps = 32) {
  const pts = [];
  for (let i = 0; i < steps; i++) {
    const a = (i / steps) * Math.PI * 2;
    pts.push([cx + Math.cos(a) * r, cy + Math.sin(a) * r]);
  }
  return pts;
}

function sampleEllipse(cx, cy, rx, ry, steps = 36) {
  const pts = [];
  for (let i = 0; i < steps; i++) {
    const a = (i / steps) * Math.PI * 2;
    pts.push([cx + Math.cos(a) * rx, cy + Math.sin(a) * ry]);
  }
  return pts;
}

function sampleRoundedRect(x, y, w, h, rx) {
  const r = Math.min(rx, w / 2, h / 2);
  const d = r > 0
    ? `M${x + r} ${y}H${x + w - r}A${r} ${r} 0 0 1 ${x + w} ${y + r}V${y + h - r}A${r} ${r} 0 0 1 ${x + w - r} ${y + h}H${x + r}A${r} ${r} 0 0 1 ${x} ${y + h - r}V${y + r}A${r} ${r} 0 0 1 ${x + r} ${y}Z`
    : `M${x} ${y}H${x + w}V${y + h}H${x}Z`;
  return parseSvgPathToPolylines(d)[0].pts;
}

function svgToFontCoords(pt) {
  const sx = 12 + (pt[0] - 12) * OPTICAL_SCALE;
  const sy = 12 + (pt[1] - 12) * OPTICAL_SCALE;
  return [Math.round((sx / 24) * UPM), Math.round(ASCENDER - (sy / 24) * UPM)];
}

function normalizeTtfContour(svgPts, wantHole) {
  const clean = [];
  for (const raw of svgPts) {
    const p = svgToFontCoords(raw);
    if (clean.length === 0 || p[0] !== clean[clean.length - 1][0] || p[1] !== clean[clean.length - 1][1]) {
      clean.push(p);
    }
  }
  if (clean.length > 1 && clean[0][0] === clean[clean.length - 1][0] && clean[0][1] === clean[clean.length - 1][1]) {
    clean.pop();
  }
  if (clean.length < 3) return null;
  const area = signedArea(clean);
  if (Math.abs(area) < 4) return null;
  if (!wantHole && area > 0) clean.reverse();
  if (wantHole && area < 0) clean.reverse();
  return clean;
}

function buildGlyphContours(spec) {
  const contours = [];
  for (const shape of spec.shapes) {
    if (shape.type === 'dot') {
      const c = normalizeTtfContour(sampleCircle(shape.cx, shape.cy, shape.r, 24), false);
      if (c) contours.push(c);
    } else if (shape.type === 'circle') {
      const outer = normalizeTtfContour(sampleCircle(shape.cx, shape.cy, shape.r + HALF_W, 32), false);
      if (outer) contours.push(outer);
      if (shape.r - HALF_W > 0.25) {
        const inner = normalizeTtfContour(sampleCircle(shape.cx, shape.cy, shape.r - HALF_W, 28), true);
        if (inner) contours.push(inner);
      }
    } else if (shape.type === 'ellipse') {
      const outer = normalizeTtfContour(sampleEllipse(shape.cx, shape.cy, shape.rx + HALF_W, shape.ry + HALF_W, 36), false);
      const inner = normalizeTtfContour(
        sampleEllipse(shape.cx, shape.cy, Math.max(0.3, shape.rx - HALF_W), Math.max(0.3, shape.ry - HALF_W), 32),
        true
      );
      if (outer) contours.push(outer);
      if (inner) contours.push(inner);
    } else if (shape.type === 'rect') {
      const pts = sampleRoundedRect(shape.x, shape.y, shape.width, shape.height, shape.rx ?? 0);
      for (const piece of expandClosedPolyline(pts, HALF_W)) {
        const c = normalizeTtfContour(piece.pts, piece.isHole);
        if (c) contours.push(c);
      }
    } else if (shape.type === 'line') {
      for (const ring of expandOpenPolyline([[shape.x1, shape.y1], [shape.x2, shape.y2]], HALF_W)) {
        const c = normalizeTtfContour(ring, false);
        if (c) contours.push(c);
      }
    } else if (shape.type === 'path') {
      for (const poly of parseSvgPathToPolylines(shape.d)) {
        if (poly.closed) {
          for (const piece of expandClosedPolyline(poly.pts, HALF_W)) {
            const c = normalizeTtfContour(piece.pts, piece.isHole);
            if (c) contours.push(c);
          }
        } else {
          for (const ring of expandOpenPolyline(poly.pts, HALF_W)) {
            const c = normalizeTtfContour(ring, false);
            if (c) contours.push(c);
          }
        }
      }
    }
  }
  return contours;
}

function u16(v) { const b = Buffer.alloc(2); b.writeUInt16BE(v & 0xffff, 0); return b; }
function i16(v) { const b = Buffer.alloc(2); b.writeInt16BE(v, 0); return b; }
function u32(v) { const b = Buffer.alloc(4); b.writeUInt32BE(v >>> 0, 0); return b; }

function tableChecksum(buf) {
  let sum = 0;
  const padded = buf.length % 4 === 0 ? buf : Buffer.concat([buf, Buffer.alloc(4 - (buf.length % 4))]);
  for (let i = 0; i < padded.length; i += 4) {
    sum = (sum + padded.readUInt32BE(i)) >>> 0;
  }
  return sum;
}

function encodeSimpleGlyph(contours) {
  if (contours.length === 0) {
    return { buf: Buffer.alloc(0), xMin: 0, yMin: 0, xMax: 0, yMax: 0, nPts: 0, nContours: 0 };
  }
  let xMin = 32767, yMin = 32767, xMax = -32768, yMax = -32768;
  const endPts = [];
  const allPts = [];
  for (const c of contours) {
    for (const [x, y] of c) {
      if (x < xMin) xMin = x;
      if (y < yMin) yMin = y;
      if (x > xMax) xMax = x;
      if (y > yMax) yMax = y;
      allPts.push([x, y]);
    }
    endPts.push(allPts.length - 1);
  }
  const flags = [];
  const xBytes = [];
  const yBytes = [];
  let px = 0, py = 0;
  for (const [x, y] of allPts) {
    const dx = x - px;
    const dy = y - py;
    px = x; py = y;
    let flag = 0x01;
    if (dx === 0) {
      flag |= 0x10;
    } else if (dx >= -255 && dx <= 255) {
      flag |= 0x02 | (dx > 0 ? 0x10 : 0);
      xBytes.push(Math.abs(dx));
    } else {
      xBytes.push((dx >> 8) & 0xff, dx & 0xff);
    }
    if (dy === 0) {
      flag |= 0x20;
    } else if (dy >= -255 && dy <= 255) {
      flag |= 0x04 | (dy > 0 ? 0x20 : 0);
      yBytes.push(Math.abs(dy));
    } else {
      yBytes.push((dy >> 8) & 0xff, dy & 0xff);
    }
    flags.push(flag);
  }
  const header = Buffer.concat([
    i16(contours.length), i16(xMin), i16(yMin), i16(xMax), i16(yMax),
    ...endPts.map(u16),
    u16(0),
    Buffer.from(flags),
    Buffer.from(xBytes),
    Buffer.from(yBytes)
  ]);
  const padLen = (4 - (header.length % 4)) % 4;
  return {
    buf: padLen > 0 ? Buffer.concat([header, Buffer.alloc(padLen)]) : header,
    xMin, yMin, xMax, yMax,
    nPts: allPts.length,
    nContours: contours.length
  };
}

function buildTrueTypeFont(glyphRecords) {
  const all = [{ codepoint: 0, name: '.notdef', contours: [] }, ...glyphRecords];
  const encoded = all.map((g) => encodeSimpleGlyph(g.contours));

  let maxPts = 0, maxContours = 0;
  let fXMin = 32767, fYMin = 32767, fXMax = -32768, fYMax = -32768;
  const locaOffsets = [];
  let curOff = 0;
  for (const e of encoded) {
    locaOffsets.push(curOff);
    curOff += e.buf.length;
    if (e.nPts > maxPts) maxPts = e.nPts;
    if (e.nContours > maxContours) maxContours = e.nContours;
    if (e.buf.length > 0) {
      if (e.xMin < fXMin) fXMin = e.xMin;
      if (e.yMin < fYMin) fYMin = e.yMin;
      if (e.xMax > fXMax) fXMax = e.xMax;
      if (e.yMax > fYMax) fYMax = e.yMax;
    }
  }
  locaOffsets.push(curOff);

  const glyf = Buffer.concat(encoded.map((e) => e.buf));
  const loca = Buffer.concat(locaOffsets.map((o) => u32(o)));

  const head = Buffer.alloc(54);
  head.writeUInt32BE(0x00010000, 0);
  head.writeUInt32BE(0x00010000, 4);
  head.writeUInt32BE(0, 8);
  head.writeUInt32BE(0x5f0f3cf5, 12);
  head.writeUInt16BE(0x000b, 16);
  head.writeUInt16BE(UPM, 18);
  head.writeBigInt64BE(3850041600n, 20);
  head.writeBigInt64BE(3850041600n, 28);
  head.writeInt16BE(fXMin, 36);
  head.writeInt16BE(fYMin, 38);
  head.writeInt16BE(fXMax, 40);
  head.writeInt16BE(fYMax, 42);
  head.writeUInt16BE(0, 44);
  head.writeUInt16BE(8, 46);
  head.writeInt16BE(2, 48);
  head.writeInt16BE(1, 50);
  head.writeInt16BE(0, 52);

  const hhea = Buffer.alloc(36);
  hhea.writeUInt32BE(0x00010000, 0);
  hhea.writeInt16BE(ASCENDER, 4);
  hhea.writeInt16BE(DESCENDER, 6);
  hhea.writeInt16BE(0, 8);
  hhea.writeUInt16BE(UPM, 10);
  hhea.writeInt16BE(fXMin, 12);
  hhea.writeInt16BE(UPM - fXMax, 14);
  hhea.writeInt16BE(fXMax, 16);
  hhea.writeInt16BE(1, 18);
  hhea.writeInt16BE(0, 20);
  hhea.writeInt16BE(0, 22);
  hhea.writeInt16BE(0, 32);
  hhea.writeUInt16BE(all.length, 34);

  const hmtx = Buffer.concat(encoded.map((e) => Buffer.concat([u16(UPM), i16(e.buf.length > 0 ? e.xMin : 0)])));

  const maxp = Buffer.alloc(32);
  maxp.writeUInt32BE(0x00010000, 0);
  maxp.writeUInt16BE(all.length, 4);
  maxp.writeUInt16BE(maxPts, 6);
  maxp.writeUInt16BE(maxContours, 8);

  const os2 = Buffer.alloc(96);
  os2.writeUInt16BE(4, 0);
  os2.writeInt16BE(UPM, 2);
  os2.writeUInt16BE(400, 4);
  os2.writeUInt16BE(5, 6);
  os2.writeUInt16BE(0, 8);
  os2.writeInt16BE(650, 10); os2.writeInt16BE(600, 12); os2.writeInt16BE(0, 14); os2.writeInt16BE(75, 16);
  os2.writeInt16BE(650, 18); os2.writeInt16BE(600, 20); os2.writeInt16BE(0, 22); os2.writeInt16BE(350, 24);
  os2.writeInt16BE(50, 26); os2.writeInt16BE(300, 28);
  os2.writeInt16BE(0, 30);
  os2.write('ORBT', 58, 'ascii');
  os2.writeUInt16BE(0x0040 | 0x0080, 62);
  const firstChar = glyphRecords[0].codepoint;
  const lastChar = glyphRecords[glyphRecords.length - 1].codepoint;
  os2.writeUInt16BE(firstChar, 64);
  os2.writeUInt16BE(lastChar, 66);
  os2.writeInt16BE(ASCENDER, 68);
  os2.writeInt16BE(DESCENDER, 70);
  os2.writeInt16BE(0, 72);
  os2.writeUInt16BE(ASCENDER, 74);
  os2.writeUInt16BE(Math.abs(DESCENDER), 76);
  os2.writeUInt32BE(1, 78);
  os2.writeInt16BE(512, 86);
  os2.writeInt16BE(768, 88);
  os2.writeUInt16BE(0, 90);
  os2.writeUInt16BE(0x20, 92);
  os2.writeUInt16BE(1, 94);

  // Verify contiguous codepoints so single-segment Format 4 cmap is exact
  for (let i = 0; i < glyphRecords.length; i++) {
    if (glyphRecords[i].codepoint !== firstChar + i) {
      throw new Error(`Codepoints must be contiguous starting at 0x${firstChar.toString(16)}`);
    }
  }
  const idDelta0 = (1 - firstChar) & 0xffff;
  const fmt4 = Buffer.concat([
    u16(4), u16(32), u16(0),
    u16(4), u16(4), u16(1), u16(0),
    u16(lastChar), u16(0xffff),
    u16(0),
    u16(firstChar), u16(0xffff),
    u16(idDelta0), u16(1),
    u16(0), u16(0)
  ]);
  const cmap = Buffer.concat([
    u16(0), u16(2),
    u16(0), u16(3), u32(20),
    u16(3), u16(1), u32(20),
    fmt4
  ]);

  const nameEntries = [
    [0, 'Orbit HarmonyOS Optical Symbol Font'],
    [1, 'OrbitSymbols'],
    [2, 'Regular'],
    [3, 'OrbitSymbols-Regular-1.0'],
    [4, 'OrbitSymbols'],
    [5, 'Version 1.000'],
    [6, 'OrbitSymbols-Regular']
  ];
  const strChunks = [];
  const records = [];
  let strOff = 0;
  for (const [id, text] of nameEntries) {
    const macBuf = Buffer.from(text, 'latin1');
    records.push([1, 0, 0, id, macBuf.length, strOff]);
    strChunks.push(macBuf);
    strOff += macBuf.length;
    const utf16 = Buffer.alloc(text.length * 2);
    for (let i = 0; i < text.length; i++) utf16.writeUInt16BE(text.charCodeAt(i), i * 2);
    records.push([3, 1, 0x0409, id, utf16.length, strOff]);
    strChunks.push(utf16);
    strOff += utf16.length;
  }
  records.sort((a, b) => a[0] - b[0] || a[1] - b[1] || a[2] - b[2] || a[3] - b[3]);
  const nameTable = Buffer.concat([
    u16(0), u16(records.length), u16(6 + records.length * 12),
    ...records.map((r) => Buffer.concat([u16(r[0]), u16(r[1]), u16(r[2]), u16(r[3]), u16(r[4]), u16(r[5])])),
    ...strChunks
  ]);

  const post = Buffer.alloc(32);
  post.writeUInt32BE(0x00030000, 0);
  post.writeInt16BE(-100, 8);
  post.writeInt16BE(50, 10);

  const tables = [
    ['OS/2', os2],
    ['cmap', cmap],
    ['glyf', glyf],
    ['head', head],
    ['hhea', hhea],
    ['hmtx', hmtx],
    ['loca', loca],
    ['maxp', maxp],
    ['name', nameTable],
    ['post', post]
  ].sort((a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0));

  const numTables = tables.length;
  const maxPow2 = 1 << Math.floor(Math.log2(numTables));
  const sfntHeader = Buffer.concat([
    u32(0x00010000),
    u16(numTables),
    u16(maxPow2 * 16),
    u16(Math.floor(Math.log2(numTables))),
    u16((numTables - maxPow2) * 16)
  ]);

  let offset = 12 + numTables * 16;
  const dirEntries = [];
  const bodyChunks = [];
  let headOffset = 0;

  for (const [tag, raw] of tables) {
    const padLen = (4 - (raw.length % 4)) % 4;
    const padded = padLen > 0 ? Buffer.concat([raw, Buffer.alloc(padLen)]) : raw;
    if (tag === 'head') headOffset = offset;
    dirEntries.push(Buffer.concat([
      Buffer.from(tag, 'ascii'),
      u32(tableChecksum(raw)),
      u32(offset),
      u32(raw.length)
    ]));
    bodyChunks.push(padded);
    offset += padded.length;
  }

  const fullFont = Buffer.concat([sfntHeader, ...dirEntries, ...bodyChunks]);
  fullFont.writeUInt32BE((0xb1b0afba - tableChecksum(fullFont)) >>> 0, headOffset + 8);
  return fullFont;
}

function buildArkTsRegistry() {
  const lines = [
    '// Generated by scripts/gen-harmony-symbol-font.mjs. Do not edit manually.',
    "import { UIContext } from '@kit.ArkUI';",
    "import { orbitLogWarn } from '../model/OrbitLogger';",
    '',
    "export const ORBIT_SYMBOL_FONT_FAMILY: string = 'OrbitSymbols';",
    '',
    '/** Unified icon source: native `Resource` (`sys.symbol.*`) or `OrbitGlyph.*` font codepoint. */',
    'export type OrbitSymbolSource = Resource | string;',
    '',
    'let symbolFontRegistered: boolean = false;',
    '',
    '/**',
    ' * Registers the HarmonyOS optical-weight-matched `OrbitSymbols` icon font (`rawfile/fonts/orbit_symbols.ttf`)',
    ' * via `UIContext.getFont().registerFont(...)` so developer/Git glyphs share identical stroke weight',
    ' * (~1.54px/24, 12.5% optical inset) and instant GPU text rendering alongside native `sys.symbol.*`.',
    ' */',
    'export function registerOrbitSymbolFont(uiContext: UIContext | null | undefined): void {',
    '  if (symbolFontRegistered || uiContext === null || uiContext === undefined) {',
    '    return;',
    '  }',
    '  try {',
    '    uiContext.getFont().registerFont({',
    '      familyName: ORBIT_SYMBOL_FONT_FAMILY,',
    "      familySrc: $rawfile('fonts/orbit_symbols.ttf')",
    '    });',
    '    symbolFontRegistered = true;',
    '  } catch (err) {',
    "    orbitLogWarn('OrbitSymbolFont', 'Failed to register OrbitSymbols icon font', err as Object);",
    '  }',
    '}',
    '',
    'export class OrbitGlyph {'
  ];
  for (const spec of ORBIT_GLYPH_SPECS) {
    const hex = spec.codepoint.toString(16).toUpperCase().padStart(4, '0');
    lines.push(`  public static readonly ${spec.key}: string = '\\u${hex}';`);
  }
  lines.push('}');
  lines.push('');
  return lines.join('\n');
}

function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) {
    c ^= buf[i];
    for (let k = 0; k < 8; k++) c = (c >>> 1) ^ (0xedb88320 & -(c & 1));
  }
  return (c ^ 0xffffffff) >>> 0;
}

function writeContactSheet(outPath, records) {
  const cols = 7, rows = Math.ceil(records.length / cols), tile = 84, pad = 16;
  const imgW = cols * (tile + pad) + pad;
  const imgH = rows * (tile + pad) + pad;
  const rgba = Buffer.alloc(imgW * imgH * 4);
  for (let i = 0; i < imgW * imgH; i++) {
    rgba[i * 4] = 252; rgba[i * 4 + 1] = 252; rgba[i * 4 + 2] = 254; rgba[i * 4 + 3] = 255;
  }
  const ss = 3;
  records.forEach((rec, idx) => {
    const ox = pad + (idx % cols) * (tile + pad);
    const oy = pad + Math.floor(idx / cols) * (tile + pad);
    for (let py = 0; py < tile; py++) {
      for (let px = 0; px < tile; px++) {
        let cov = 0;
        for (let sy = 0; sy < ss; sy++) {
          const fy = ASCENDER - ((py + (sy + 0.5) / ss) / tile) * UPM;
          for (let sx = 0; sx < ss; sx++) {
            const fx = ((px + (sx + 0.5) / ss) / tile) * UPM;
            let w = 0;
            for (const c of rec.contours) {
              const n = c.length;
              for (let i = 0; i < n; i++) {
                const [x1, y1] = c[i];
                const [x2, y2] = c[(i + 1) % n];
                if (y1 <= fy) {
                  if (y2 > fy && (x2 - x1) * (fy - y1) - (fx - x1) * (y2 - y1) > 0) w++;
                } else if (y2 <= fy && (x2 - x1) * (fy - y1) - (fx - x1) * (y2 - y1) < 0) {
                  w--;
                }
              }
            }
            if (w !== 0) cov++;
          }
        }
        if (cov > 0) {
          const a = cov / (ss * ss);
          const dst = ((oy + py) * imgW + (ox + px)) * 4;
          rgba[dst] = Math.round(252 * (1 - a) + 20 * a);
          rgba[dst + 1] = Math.round(252 * (1 - a) + 22 * a);
          rgba[dst + 2] = Math.round(254 * (1 - a) + 29 * a);
        }
      }
    }
  });
  const chunk = (type, data) => {
    const t = Buffer.from(type, 'ascii');
    return Buffer.concat([u32(data.length), t, data, u32(crc32(Buffer.concat([t, data])))]);
  };
  const ihdr = Buffer.concat([u32(imgW), u32(imgH), Buffer.from([8, 6, 0, 0, 0])]);
  const stride = imgW * 4;
  const raw = Buffer.alloc((stride + 1) * imgH);
  for (let y = 0; y < imgH; y++) {
    raw[y * (stride + 1)] = 0;
    rgba.copy(raw, y * (stride + 1) + 1, y * stride, (y + 1) * stride);
  }
  fs.writeFileSync(outPath, Buffer.concat([
    Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]),
    chunk('IHDR', ihdr),
    chunk('IDAT', zlib.deflateSync(raw, { level: 9 })),
    chunk('IEND', Buffer.alloc(0))
  ]));
}

function main() {
  const args = process.argv.slice(2);
  const checkMode = args.includes('--check');
  const sheetIdx = args.indexOf('--contact-sheet');
  const sheetPath = sheetIdx >= 0 ? args[sheetIdx + 1] : null;

  const records = ORBIT_GLYPH_SPECS.map((spec) => ({
    codepoint: spec.codepoint,
    name: spec.name,
    contours: buildGlyphContours(spec)
  }));
  const expectedTtf = buildTrueTypeFont(records);
  const expectedEts = buildArkTsRegistry();

  if (sheetPath) {
    writeContactSheet(sheetPath, records);
    console.log(`Wrote contact sheet: ${sheetPath}`);
  }

  if (checkMode) {
    const errs = [];
    if (!fs.existsSync(TTF_OUT_PATH) || !fs.readFileSync(TTF_OUT_PATH).equals(expectedTtf)) {
      errs.push(`Out-of-sync font binary: ${TTF_OUT_PATH}`);
    }
    if (!fs.existsSync(ETS_OUT_PATH) || fs.readFileSync(ETS_OUT_PATH, 'utf8') !== expectedEts) {
      errs.push(`Out-of-sync ArkTS glyph registry: ${ETS_OUT_PATH}`);
    }
    if (errs.length > 0) {
      console.error('gen-harmony-symbol-font --check failed:');
      for (const e of errs) console.error(`  - ${e}`);
      console.error('Run `node scripts/gen-harmony-symbol-font.mjs` to regenerate.');
      process.exit(1);
    }
    console.log(`Verified HarmonyOS OrbitSymbols font (${records.length} glyphs, ${expectedTtf.length} bytes) & OrbitSymbolFont.ets.`);
    return;
  }

  fs.mkdirSync(path.dirname(TTF_OUT_PATH), { recursive: true });
  fs.writeFileSync(TTF_OUT_PATH, expectedTtf);
  fs.mkdirSync(path.dirname(ETS_OUT_PATH), { recursive: true });
  fs.writeFileSync(ETS_OUT_PATH, expectedEts, 'utf8');
  console.log(`Generated ${TTF_OUT_PATH} (${expectedTtf.length} bytes, ${records.length} glyphs) & OrbitSymbolFont.ets.`);
}

main();
