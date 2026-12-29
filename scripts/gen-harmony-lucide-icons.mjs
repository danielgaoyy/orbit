#!/usr/bin/env node
/**
 * Generate canonical filled-outline SVG icon resources (`assets/icons/lucide/ic_lucide_*.svg`)
 * from `lucide-react` ESM icon definitions (override source directory via `ORBIT_LUCIDE_REACT_ICONS_DIR`).
 *
 * Why filled-outline SVGs?
 * HarmonyOS ArkUI `Image($r('app.media.ic_lucide_*')).fillColor(color)` tints `fill`
 * geometry cleanly across Light/Dark themes and semantic colors, whereas stroke-based
 * SVGs (`fill="none" stroke="currentColor"`) turn into solid blobs when `.fillColor()`
 * overrides `fill`. Expanding each Lucide stroke with macOS CoreGraphics
 * (`CGPath.copy(strokingWithWidth:lineCap:lineJoin:)`) produces crisp, exact, single-path
 * outlined vector icons in `assets/icons/lucide`.
 *
 * Usage:
 *   ORBIT_LUCIDE_REACT_ICONS_DIR=/path/to/lucide-react/dist/esm/icons node scripts/gen-harmony-lucide-icons.mjs
 *   ORBIT_LUCIDE_REACT_ICONS_DIR=/path/to/lucide-react/dist/esm/icons node scripts/gen-harmony-lucide-icons.mjs --contact-sheet /tmp/lucide_sheet.png
 */

import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, '..');
const LUCIDE_DIR =
  process.env.ORBIT_LUCIDE_REACT_ICONS_DIR ||
  path.join(REPO_ROOT, 'node_modules/lucide-react/dist/esm/icons');
const HARMONY_MEDIA_DIR = path.join(REPO_ROOT, 'assets/icons/lucide');

// Canonical Lucide icon manifest (output snake_case key -> lucide-react ESM filename)
export const LUCIDE_ICON_MANIFEST = {
  alarm_clock: 'alarm-clock',
  archive: 'archive',
  arrow_down: 'arrow-down',
  arrow_down_a_z: 'arrow-down-a-z',
  arrow_left_right: 'arrow-left-right',
  arrow_right: 'arrow-right',
  arrow_up: 'arrow-up',
  arrow_up_down: 'arrow-up-down',
  arrow_up_right: 'arrow-up-right',
  arrow_up_to_line: 'arrow-up-to-line',
  bar_chart_3: 'bar-chart-3',
  bell: 'bell',
  blocks: 'blocks',
  book_open: 'book-open',
  bot: 'bot',
  brain: 'brain',
  camera: 'camera',
  check: 'check',
  check_check: 'check-check',
  chevron_down: 'chevron-down',
  chevron_left: 'chevron-left',
  chevron_right: 'chevron-right',
  chevron_up: 'chevron-up',
  chevrons_down_up: 'chevrons-down-up',
  chevrons_up: 'chevrons-up',
  chevrons_up_down: 'chevrons-up-down',
  circle: 'circle',
  circle_alert: 'circle-alert',
  circle_check: 'circle-check',
  circle_dot: 'circle-dot',
  circle_pause: 'circle-pause',
  circle_play: 'circle-play',
  circle_stop: 'circle-stop',
  circle_x: 'circle-x',
  clock: 'clock',
  cloud: 'cloud',
  code_2: 'code-2',
  columns_2: 'columns-2',
  copy: 'copy',
  corner_down_right: 'corner-down-right',
  cpu: 'cpu',
  database: 'database',
  download: 'download',
  ellipsis: 'ellipsis',
  file: 'file',
  file_code_2: 'file-code-2',
  file_cog: 'file-cog',
  file_diff: 'file-diff',
  file_image: 'file-image',
  file_json_2: 'file-json-2',
  file_lock_2: 'file-lock-2',
  file_pen_line: 'file-pen-line',
  file_plus_2: 'file-plus-2',
  file_search: 'file-search',
  file_symlink: 'file-symlink',
  file_terminal: 'file-terminal',
  file_text: 'file-text',
  film: 'film',
  fold_vertical: 'fold-vertical',
  folder: 'folder',
  folder_git_2: 'folder-git-2',
  folder_open: 'folder-open',
  folder_plus: 'folder-plus',
  folder_tree: 'folder-tree',
  git_branch: 'git-branch',
  git_compare_arrows: 'git-compare-arrows',
  git_fork: 'git-fork',
  git_pull_request: 'git-pull-request',
  globe: 'globe',
  grip_vertical: 'grip-vertical',
  image: 'image',
  inbox: 'inbox',
  info: 'info',
  laptop: 'laptop',
  layers: 'layers',
  layout_list: 'layout-list',
  link_2: 'link-2',
  list: 'list',
  list_filter: 'list-filter',
  list_todo: 'list-todo',
  lock: 'lock',
  maximize_2: 'maximize-2',
  message_circle_question: 'message-circle-question',
  message_square: 'message-square',
  message_square_text: 'message-square-text',
  mic: 'mic',
  minimize_2: 'minimize-2',
  minus: 'minus',
  music: 'music',
  palette: 'palette',
  panel_left: 'panel-left',
  paperclip: 'paperclip',
  pause: 'pause',
  pen_line: 'pen-line',
  pencil: 'pencil',
  pin: 'pin',
  pin_off: 'pin-off',
  play: 'play',
  plug: 'plug',
  plus: 'plus',
  puzzle: 'puzzle',
  qr_code: 'qr-code',
  quote: 'quote',
  refresh_cw: 'refresh-cw',
  rotate_ccw: 'rotate-ccw',
  rotate_cw: 'rotate-cw',
  scroll_text: 'scroll-text',
  search: 'search',
  send: 'send',
  server: 'server',
  settings: 'settings',
  settings_2: 'settings-2',
  shield: 'shield',
  shield_alert: 'shield-alert',
  shield_check: 'shield-check',
  shield_off: 'shield-off',
  sparkles: 'sparkles',
  square: 'square',
  square_check: 'square-check',
  square_pen: 'square-pen',
  square_terminal: 'square-terminal',
  target: 'target',
  terminal: 'terminal',
  timer: 'timer',
  trash_2: 'trash-2',
  triangle_alert: 'triangle-alert',
  undo_2: 'undo-2',
  user: 'user',
  users: 'users',
  wifi_off: 'wifi-off',
  workflow: 'workflow',
  wrench: 'wrench',
  x: 'x',
  zap: 'zap'
};

function readLucideNodes(lucideName, seen = new Set()) {
  if (seen.has(lucideName)) {
    throw new Error(`Circular lucide alias: ${lucideName}`);
  }
  seen.add(lucideName);
  const filePath = path.join(LUCIDE_DIR, `${lucideName}.mjs`);
  if (!fs.existsSync(filePath)) {
    throw new Error(`Missing lucide-react icon module: ${filePath}`);
  }
  const src = fs.readFileSync(filePath, 'utf8');
  const aliasMatch = src.match(/export\s*\{\s*default\s*\}\s*from\s*['"]\.\/([^'"]+)\.mjs['"]/);
  if (aliasMatch) {
    return readLucideNodes(aliasMatch[1], seen);
  }
  const dataMatch = src.match(/const\s+__iconData\s*=\s*(\{[\s\S]*?\n\});/);
  if (!dataMatch) {
    throw new Error(`Could not extract __iconData from ${filePath}`);
  }
  // Safe evaluation of static lucide icon descriptor object literal
  const obj = Function(`"use strict"; return (${dataMatch[1]});`)();
  if (!Array.isArray(obj.node)) {
    throw new Error(`Invalid node array in ${filePath}`);
  }
  return obj.node;
}

/**
 * Parse an SVG `d` path string into normalized segments:
 *   - { op: 'M', x, y }
 *   - { op: 'L', x, y }
 *   - { op: 'C', x1, y1, x2, y2, x, y }
 *   - { op: 'Z' }
 *   - { op: 'DOT', x, y }  (for zero-length / <=0.05 dot paths like `M12 17h.01`)
 */
function parseSvgPath(d) {
  let pos = 0;
  const len = d.length;

  const skipSep = () => {
    while (pos < len && (d[pos] === ' ' || d[pos] === '\t' || d[pos] === '\n' || d[pos] === '\r' || d[pos] === ',')) {
      pos++;
    }
  };

  const hasMore = () => {
    skipSep();
    return pos < len;
  };

  const peekIsCmd = () => {
    skipSep();
    return pos < len && /[a-zA-Z]/.test(d[pos]);
  };

  const readCmd = () => {
    skipSep();
    return d[pos++];
  };

  const readNumber = () => {
    skipSep();
    const slice = d.slice(pos);
    const m = slice.match(/^[-+]?(?:\d+\.\d*|\.\d+|\d+)(?:[eE][-+]?\d+)?/);
    if (!m) {
      throw new Error(`Expected number at pos ${pos} in SVG path: ${d}`);
    }
    pos += m[0].length;
    return parseFloat(m[0]);
  };

  // Per W3C SVG 1.1 Path EBNF: arc flags are strictly single '0' or '1' chars
  // and may be concatenated with no separator (e.g., `0022` -> flag=0, flag=0, x=22).
  const readFlag = () => {
    skipSep();
    const ch = d[pos];
    if (ch !== '0' && ch !== '1') {
      throw new Error(`Expected arc flag '0' or '1' at pos ${pos} ('${ch}') in SVG path: ${d}`);
    }
    pos++;
    return ch === '1';
  };

  const segs = [];
  let cmd = '';
  let cx = 0;
  let cy = 0;
  let sx = 0;
  let sy = 0;
  let lastCpX = 0;
  let lastCpY = 0;
  let lastCmd = '';

  const emitLine = (x, y) => {
    const dx = x - cx;
    const dy = y - cy;
    const dist = Math.hypot(dx, dy);
    if (dist <= 0.05) {
      // Lucide dot convention (`M12 17h.01`)
      if (segs.length > 0 && segs[segs.length - 1].op === 'M') {
        segs[segs.length - 1] = { op: 'DOT', x: cx, y: cy };
      } else {
        segs.push({ op: 'DOT', x: cx, y: cy });
      }
    } else {
      segs.push({ op: 'L', x, y });
    }
    cx = x;
    cy = y;
  };

  // W3C SVG 1.1 F.6.5 / F.6.6 elliptical arc to cubic Bezier conversion
  const emitArc = (rxIn, ryIn, phiDeg, largeArcFlag, sweepFlag, x2, y2) => {
    let rx = Math.abs(rxIn);
    let ry = Math.abs(ryIn);
    if (Math.hypot(x2 - cx, y2 - cy) < 1e-6) return;
    if (rx < 1e-6 || ry < 1e-6) {
      emitLine(x2, y2);
      return;
    }
    const phi = (phiDeg * Math.PI) / 180;
    const cosPhi = Math.cos(phi);
    const sinPhi = Math.sin(phi);
    const dx2 = (cx - x2) / 2;
    const dy2 = (cy - y2) / 2;
    const x1p = cosPhi * dx2 + sinPhi * dy2;
    const y1p = -sinPhi * dx2 + cosPhi * dy2;

    const lambda = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry);
    if (lambda > 1) {
      const s = Math.sqrt(lambda);
      rx *= s;
      ry *= s;
    }

    const rx2 = rx * rx;
    const ry2 = ry * ry;
    const x1p2 = x1p * x1p;
    const y1p2 = y1p * y1p;
    const numTerm = Math.max(0, rx2 * ry2 - rx2 * y1p2 - ry2 * x1p2);
    const denTerm = rx2 * y1p2 + ry2 * x1p2;
    const coef = (largeArcFlag === sweepFlag ? -1 : 1) * Math.sqrt(denTerm > 0 ? numTerm / denTerm : 0);
    const cxp = coef * ((rx * y1p) / ry);
    const cyp = coef * (-(ry * x1p) / rx);

    const centerX = cosPhi * cxp - sinPhi * cyp + (cx + x2) / 2;
    const centerY = sinPhi * cxp + cosPhi * cyp + (cy + y2) / 2;

    const vecAngle = (ux, uy, vx, vy) => {
      const sign = ux * vy - uy * vx < 0 ? -1 : 1;
      const dot = ux * vx + uy * vy;
      const len = Math.hypot(ux, uy) * Math.hypot(vx, vy);
      const ratio = Math.max(-1, Math.min(1, len > 0 ? dot / len : 1));
      return sign * Math.acos(ratio);
    };

    const ux = (x1p - cxp) / rx;
    const uy = (y1p - cyp) / ry;
    const vx = (-x1p - cxp) / rx;
    const vy = (-y1p - cyp) / ry;

    const theta1 = vecAngle(1, 0, ux, uy);
    let dTheta = vecAngle(ux, uy, vx, vy);
    if (!sweepFlag && dTheta > 0) dTheta -= 2 * Math.PI;
    if (sweepFlag && dTheta < 0) dTheta += 2 * Math.PI;

    const nSegs = Math.max(1, Math.ceil(Math.abs(dTheta) / (Math.PI / 2)));
    const delta = dTheta / nSegs;
    const alpha = (4 / 3) * Math.tan(delta / 4);

    const mapPt = (px, py) => ({
      x: centerX + cosPhi * rx * px - sinPhi * ry * py,
      y: centerY + sinPhi * rx * px + cosPhi * ry * py
    });

    for (let i = 0; i < nSegs; i++) {
      const t1 = theta1 + i * delta;
      const t2 = t1 + delta;
      const c1 = Math.cos(t1);
      const s1 = Math.sin(t1);
      const c2 = Math.cos(t2);
      const s2 = Math.sin(t2);
      const p1 = mapPt(c1 - alpha * s1, s1 + alpha * c1);
      const p2 = mapPt(c2 + alpha * s2, s2 - alpha * c2);
      const p3 = i === nSegs - 1 ? { x: x2, y: y2 } : mapPt(c2, s2);
      segs.push({ op: 'C', x1: p1.x, y1: p1.y, x2: p2.x, y2: p2.y, x: p3.x, y: p3.y });
    }
    cx = x2;
    cy = y2;
  };

  while (hasMore()) {
    if (peekIsCmd()) {
      cmd = readCmd();
    } else if (cmd === 'M') {
      cmd = 'L';
    } else if (cmd === 'm') {
      cmd = 'l';
    }

    switch (cmd) {
      case 'M':
      case 'm': {
        const rel = cmd === 'm';
        const x = readNumber() + (rel ? cx : 0);
        const y = readNumber() + (rel ? cy : 0);
        cx = x;
        cy = y;
        sx = x;
        sy = y;
        segs.push({ op: 'M', x, y });
        lastCmd = cmd;
        break;
      }
      case 'L':
      case 'l': {
        const rel = cmd === 'l';
        const x = readNumber() + (rel ? cx : 0);
        const y = readNumber() + (rel ? cy : 0);
        emitLine(x, y);
        lastCmd = cmd;
        break;
      }
      case 'H':
      case 'h': {
        const rel = cmd === 'h';
        const x = readNumber() + (rel ? cx : 0);
        emitLine(x, cy);
        lastCmd = cmd;
        break;
      }
      case 'V':
      case 'v': {
        const rel = cmd === 'v';
        const y = readNumber() + (rel ? cy : 0);
        emitLine(cx, y);
        lastCmd = cmd;
        break;
      }
      case 'C':
      case 'c': {
        const rel = cmd === 'c';
        const x1 = readNumber() + (rel ? cx : 0);
        const y1 = readNumber() + (rel ? cy : 0);
        const x2 = readNumber() + (rel ? cx : 0);
        const y2 = readNumber() + (rel ? cy : 0);
        const x = readNumber() + (rel ? cx : 0);
        const y = readNumber() + (rel ? cy : 0);
        segs.push({ op: 'C', x1, y1, x2, y2, x, y });
        lastCpX = x2;
        lastCpY = y2;
        cx = x;
        cy = y;
        lastCmd = cmd;
        break;
      }
      case 'S':
      case 's': {
        const rel = cmd === 's';
        const isPrevC = 'CcSs'.includes(lastCmd);
        const x1 = isPrevC ? 2 * cx - lastCpX : cx;
        const y1 = isPrevC ? 2 * cy - lastCpY : cy;
        const x2 = readNumber() + (rel ? cx : 0);
        const y2 = readNumber() + (rel ? cy : 0);
        const x = readNumber() + (rel ? cx : 0);
        const y = readNumber() + (rel ? cy : 0);
        segs.push({ op: 'C', x1, y1, x2, y2, x, y });
        lastCpX = x2;
        lastCpY = y2;
        cx = x;
        cy = y;
        lastCmd = cmd;
        break;
      }
      case 'Q':
      case 'q': {
        const rel = cmd === 'q';
        const qx = readNumber() + (rel ? cx : 0);
        const qy = readNumber() + (rel ? cy : 0);
        const x = readNumber() + (rel ? cx : 0);
        const y = readNumber() + (rel ? cy : 0);
        const x1 = cx + (2 / 3) * (qx - cx);
        const y1 = cy + (2 / 3) * (qy - cy);
        const x2 = x + (2 / 3) * (qx - x);
        const y2 = y + (2 / 3) * (qy - y);
        segs.push({ op: 'C', x1, y1, x2, y2, x, y });
        lastCpX = qx;
        lastCpY = qy;
        cx = x;
        cy = y;
        lastCmd = cmd;
        break;
      }
      case 'T':
      case 't': {
        const rel = cmd === 't';
        const isPrevQ = 'QqTt'.includes(lastCmd);
        const qx = isPrevQ ? 2 * cx - lastCpX : cx;
        const qy = isPrevQ ? 2 * cy - lastCpY : cy;
        const x = readNumber() + (rel ? cx : 0);
        const y = readNumber() + (rel ? cy : 0);
        const x1 = cx + (2 / 3) * (qx - cx);
        const y1 = cy + (2 / 3) * (qy - cy);
        const x2 = x + (2 / 3) * (qx - x);
        const y2 = y + (2 / 3) * (qy - y);
        segs.push({ op: 'C', x1, y1, x2, y2, x, y });
        lastCpX = qx;
        lastCpY = qy;
        cx = x;
        cy = y;
        lastCmd = cmd;
        break;
      }
      case 'A':
      case 'a': {
        const rel = cmd === 'a';
        const rx = readNumber();
        const ry = readNumber();
        const rot = readNumber();
        const largeArc = readFlag();
        const sweep = readFlag();
        const x = readNumber() + (rel ? cx : 0);
        const y = readNumber() + (rel ? cy : 0);
        emitArc(rx, ry, rot, largeArc, sweep, x, y);
        lastCmd = cmd;
        break;
      }
      case 'Z':
      case 'z': {
        segs.push({ op: 'Z' });
        cx = sx;
        cy = sy;
        lastCmd = cmd;
        break;
      }
      default:
        throw new Error(`Unsupported SVG path command "${cmd}" in: ${d}`);
    }
  }
  return segs;
}

function lucideNodeToShapes(nodes) {
  const shapes = [];
  for (const [tag, attrs] of nodes) {
    if (tag === 'path') {
      shapes.push({ kind: 'path', segs: parseSvgPath(attrs.d) });
    } else if (tag === 'circle') {
      shapes.push({
        kind: 'circle',
        cx: parseFloat(attrs.cx),
        cy: parseFloat(attrs.cy),
        r: parseFloat(attrs.r)
      });
    } else if (tag === 'ellipse') {
      shapes.push({
        kind: 'ellipse',
        cx: parseFloat(attrs.cx),
        cy: parseFloat(attrs.cy),
        rx: parseFloat(attrs.rx),
        ry: parseFloat(attrs.ry)
      });
    } else if (tag === 'rect') {
      shapes.push({
        kind: 'rect',
        x: parseFloat(attrs.x || '0'),
        y: parseFloat(attrs.y || '0'),
        w: parseFloat(attrs.width),
        h: parseFloat(attrs.height),
        rx: parseFloat(attrs.rx || attrs.ry || '0'),
        ry: parseFloat(attrs.ry || attrs.rx || '0')
      });
    } else if (tag === 'line') {
      shapes.push({
        kind: 'line',
        x1: parseFloat(attrs.x1),
        y1: parseFloat(attrs.y1),
        x2: parseFloat(attrs.x2),
        y2: parseFloat(attrs.y2)
      });
    } else if (tag === 'polyline' || tag === 'polygon') {
      const coords = (attrs.points || '')
        .trim()
        .split(/[\s,]+/)
        .map(parseFloat)
        .filter((n) => !Number.isNaN(n));
      const pts = [];
      for (let i = 0; i + 1 < coords.length; i += 2) {
        pts.push([coords[i], coords[i + 1]]);
      }
      shapes.push({ kind: tag, pts });
    } else {
      throw new Error(`Unsupported Lucide primitive tag: ${tag}`);
    }
  }
  return shapes;
}

const SWIFT_STROKE_EXPAND_SOURCE = `
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

struct Seg: Decodable {
  let op: String
  let x: Double?
  let y: Double?
  let x1: Double?
  let y1: Double?
  let x2: Double?
  let y2: Double?
}

struct ShapeSpec: Decodable {
  let kind: String
  let segs: [Seg]?
  let cx: Double?
  let cy: Double?
  let r: Double?
  let rx: Double?
  let ry: Double?
  let x: Double?
  let y: Double?
  let w: Double?
  let h: Double?
  let x1: Double?
  let y1: Double?
  let x2: Double?
  let y2: Double?
  let pts: [[Double]]?
}

struct IconSpec: Decodable {
  let key: String
  let lucide: String
  let shapes: [ShapeSpec]
}

struct InputSpec: Decodable {
  let strokeWidth: Double
  let icons: [IconSpec]
  let contactSheetPath: String?
}

struct OutputIcon: Encodable {
  let key: String
  let d: String
}

func fmt(_ v: CGFloat) -> String {
  let rounded = (Double(v) * 100.0).rounded() / 100.0
  let clean = abs(rounded) < 0.005 ? 0.0 : rounded
  let s = String(format: "%.2f", clean)
  if s.contains(".") {
    var trimmed = s
    while trimmed.hasSuffix("0") { trimmed.removeLast() }
    if trimmed.hasSuffix(".") { trimmed.removeLast() }
    return trimmed
  }
  return s
}

func cgPathToSvgD(_ path: CGPath) -> String {
  var parts: [String] = []
  path.applyWithBlock { elemPtr in
    let elem = elemPtr.pointee
    let pts = elem.points
    switch elem.type {
    case .moveToPoint:
      parts.append("M\\(fmt(pts[0].x)) \\(fmt(pts[0].y))")
    case .addLineToPoint:
      parts.append("L\\(fmt(pts[0].x)) \\(fmt(pts[0].y))")
    case .addQuadCurveToPoint:
      parts.append("Q\\(fmt(pts[0].x)) \\(fmt(pts[0].y)) \\(fmt(pts[1].x)) \\(fmt(pts[1].y))")
    case .addCurveToPoint:
      parts.append("C\\(fmt(pts[0].x)) \\(fmt(pts[0].y)) \\(fmt(pts[1].x)) \\(fmt(pts[1].y)) \\(fmt(pts[2].x)) \\(fmt(pts[2].y))")
    case .closeSubpath:
      parts.append("Z")
    @unknown default:
      break
    }
  }
  return parts.joined(separator: " ")
}

func expandIcon(_ icon: IconSpec, strokeWidth: CGFloat) -> CGPath {
  var pieces: [CGPath] = []
  let dotRadius = strokeWidth * 0.52

  for s in icon.shapes {
    switch s.kind {
    case "path":
      let openPath = CGMutablePath()
      var hasOpen = false
      for seg in (s.segs ?? []) {
        switch seg.op {
        case "DOT":
          let cx = CGFloat(seg.x ?? 0)
          let cy = CGFloat(seg.y ?? 0)
          let dotRect = CGRect(x: cx - dotRadius, y: cy - dotRadius, width: dotRadius * 2, height: dotRadius * 2)
          pieces.append(CGPath(ellipseIn: dotRect, transform: nil))
        case "M":
          openPath.move(to: CGPoint(x: seg.x ?? 0, y: seg.y ?? 0))
        case "L":
          openPath.addLine(to: CGPoint(x: seg.x ?? 0, y: seg.y ?? 0))
          hasOpen = true
        case "C":
          openPath.addCurve(
            to: CGPoint(x: seg.x ?? 0, y: seg.y ?? 0),
            control1: CGPoint(x: seg.x1 ?? 0, y: seg.y1 ?? 0),
            control2: CGPoint(x: seg.x2 ?? 0, y: seg.y2 ?? 0)
          )
          hasOpen = true
        case "Z":
          openPath.closeSubpath()
          hasOpen = true
        default:
          break
        }
      }
      if hasOpen {
        let stroked = openPath.copy(
          strokingWithWidth: strokeWidth,
          lineCap: .round,
          lineJoin: .round,
          miterLimit: 4.0
        )
        pieces.append(stroked)
      }
    case "circle":
      let cx = CGFloat(s.cx ?? 0)
      let cy = CGFloat(s.cy ?? 0)
      let r = CGFloat(s.r ?? 0)
      if r <= 1.05 {
        // Lucide small indicator dot circles (e.g., ellipsis r=1, circle-dot r=1):
        // stroked radius 1 + sw/2 ≈ 1.95 -> solid crisp dot of radius r + sw/2!
        let fr = r + strokeWidth * 0.45
        let rect = CGRect(x: cx - fr, y: cy - fr, width: fr * 2, height: fr * 2)
        pieces.append(CGPath(ellipseIn: rect, transform: nil))
      } else {
        let rect = CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)
        let circlePath = CGPath(ellipseIn: rect, transform: nil)
        let stroked = circlePath.copy(
          strokingWithWidth: strokeWidth,
          lineCap: .round,
          lineJoin: .round,
          miterLimit: 4.0
        )
        pieces.append(stroked)
      }
    case "ellipse":
      let cx = CGFloat(s.cx ?? 0)
      let cy = CGFloat(s.cy ?? 0)
      let rx = CGFloat(s.rx ?? 0)
      let ry = CGFloat(s.ry ?? 0)
      let rect = CGRect(x: cx - rx, y: cy - ry, width: rx * 2, height: ry * 2)
      let ellipsePath = CGPath(ellipseIn: rect, transform: nil)
      let stroked = ellipsePath.copy(
        strokingWithWidth: strokeWidth,
        lineCap: .round,
        lineJoin: .round,
        miterLimit: 4.0
      )
      pieces.append(stroked)
    case "rect":
      let x = CGFloat(s.x ?? 0)
      let y = CGFloat(s.y ?? 0)
      let w = CGFloat(s.w ?? 0)
      let h = CGFloat(s.h ?? 0)
      let rx = min(CGFloat(s.rx ?? 0), w / 2)
      let ry = min(CGFloat(s.ry ?? 0), h / 2)
      let rect = CGRect(x: x, y: y, width: w, height: h)
      let rp: CGPath = (rx > 0 || ry > 0)
        ? CGPath(roundedRect: rect, cornerWidth: rx, cornerHeight: ry, transform: nil)
        : CGPath(rect: rect, transform: nil)
      let stroked = rp.copy(
        strokingWithWidth: strokeWidth,
        lineCap: .round,
        lineJoin: .round,
        miterLimit: 4.0
      )
      pieces.append(stroked)
    case "line":
      let x1 = CGFloat(s.x1 ?? 0)
      let y1 = CGFloat(s.y1 ?? 0)
      let x2 = CGFloat(s.x2 ?? 0)
      let y2 = CGFloat(s.y2 ?? 0)
      if hypot(x2 - x1, y2 - y1) <= 0.05 {
        let dotRect = CGRect(x: x1 - dotRadius, y: y1 - dotRadius, width: dotRadius * 2, height: dotRadius * 2)
        pieces.append(CGPath(ellipseIn: dotRect, transform: nil))
      } else {
        let lp = CGMutablePath()
        lp.move(to: CGPoint(x: x1, y: y1))
        lp.addLine(to: CGPoint(x: x2, y: y2))
        let stroked = lp.copy(
          strokingWithWidth: strokeWidth,
          lineCap: .round,
          lineJoin: .round,
          miterLimit: 4.0
        )
        pieces.append(stroked)
      }
    case "polyline", "polygon":
      let pts = s.pts ?? []
      if pts.count >= 2 {
        let pp = CGMutablePath()
        pp.move(to: CGPoint(x: pts[0][0], y: pts[0][1]))
        for i in 1..<pts.count {
          pp.addLine(to: CGPoint(x: pts[i][0], y: pts[i][1]))
        }
        if s.kind == "polygon" {
          pp.closeSubpath()
        }
        let stroked = pp.copy(
          strokingWithWidth: strokeWidth,
          lineCap: .round,
          lineJoin: .round,
          miterLimit: 4.0
        )
        pieces.append(stroked)
      }
    default:
      break
    }
  }

  guard var combined = pieces.first else {
    return CGMutablePath()
  }
  combined = combined.normalized(using: .winding)
  for i in 1..<pieces.count {
    combined = combined.union(pieces[i].normalized(using: .winding), using: .winding)
  }
  return combined.normalized(using: .winding)
}

func renderContactSheet(items: [(String, CGPath)], outPath: String) {
  let cols = 10
  let rows = (items.count + cols - 1) / cols
  let cellW = 110
  let cellH = 92
  let width = cols * cellW
  let height = rows * cellH
  let cs = CGColorSpaceCreateDeviceRGB()
  guard let ctx = CGContext(
    data: nil,
    width: width,
    height: height,
    bitsPerComponent: 8,
    bytesPerRow: width * 4,
    space: cs,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
  ) else { return }

  ctx.setFillColor(red: 0.99, green: 0.99, blue: 1.0, alpha: 1.0)
  ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

  // Flip Y so SVG coords (top-left origin) render upright
  ctx.translateBy(x: 0, y: CGFloat(height))
  ctx.scaleBy(x: 1, y: -1)

  for (idx, item) in items.enumerated() {
    let col = idx % cols
    let row = idx / cols
    let ox = CGFloat(col * cellW)
    let oy = CGFloat(row * cellH)

    ctx.setStrokeColor(red: 0.88, green: 0.89, blue: 0.92, alpha: 1.0)
    ctx.setLineWidth(1)
    ctx.stroke(CGRect(x: ox + 4, y: oy + 4, width: CGFloat(cellW - 8), height: CGFloat(cellH - 8)))

    ctx.saveGState()
    let iconDrawSize: CGFloat = 44
    let tx = ox + (CGFloat(cellW) - iconDrawSize) / 2
    let ty = oy + 14
    ctx.translateBy(x: tx, y: ty)
    ctx.scaleBy(x: iconDrawSize / 24.0, y: iconDrawSize / 24.0)
    ctx.addPath(item.1)
    ctx.setFillColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1.0)
    ctx.fillPath(using: .winding)
    ctx.restoreGState()
  }

  if let img = ctx.makeImage(),
     let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: outPath) as CFURL, UTType.png.identifier as CFString, 1, nil) {
    CGImageDestinationAddImage(dest, img, nil)
    CGImageDestinationFinalize(dest)
  }
}

let args = CommandLine.arguments
let inputPath = args[1]
let outputPath = args[2]
let data = try Data(contentsOf: URL(fileURLWithPath: inputPath))
let spec = try JSONDecoder().decode(InputSpec.self, from: data)

var results: [OutputIcon] = []
var sheetItems: [(String, CGPath)] = []
let sw = CGFloat(spec.strokeWidth)

for icon in spec.icons {
  let path = expandIcon(icon, strokeWidth: sw)
  results.append(OutputIcon(key: icon.key, d: cgPathToSvgD(path)))
  sheetItems.append((icon.key, path))
}

if let sheetPath = spec.contactSheetPath, !sheetPath.isEmpty {
  renderContactSheet(items: sheetItems, outPath: sheetPath)
}

let outData = try JSONEncoder().encode(results)
try outData.write(to: URL(fileURLWithPath: outputPath))
`;

function main() {
  const args = process.argv.slice(2);
  let contactSheetPath = null;
  for (let i = 0; i < args.length; i++) {
    if (args[i] === '--contact-sheet' && args[i + 1]) {
      contactSheetPath = args[i + 1];
      i++;
    }
  }

  if (!fs.existsSync(LUCIDE_DIR)) {
    throw new Error(
      `lucide-react ESM icons not found at ${LUCIDE_DIR}. Canonical filled-outline SVGs are already checked into assets/icons/lucide; set ORBIT_LUCIDE_REACT_ICONS_DIR=/path/to/lucide-react/dist/esm/icons to regenerate.`
    );
  }

  const iconEntries = Object.entries(LUCIDE_ICON_MANIFEST)
    .sort(([a], [b]) => a.localeCompare(b))
    .map(([key, lucide]) => {
      const nodes = readLucideNodes(lucide);
      const shapes = lucideNodeToShapes(nodes);
      return { key, lucide, shapes };
    });

  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'orbit-lucide-gen-'));
  try {
    const swiftPath = path.join(tmpDir, 'expand.swift');
    const inJsonPath = path.join(tmpDir, 'in.json');
    const outJsonPath = path.join(tmpDir, 'out.json');
    fs.writeFileSync(swiftPath, SWIFT_STROKE_EXPAND_SOURCE, 'utf8');
    fs.writeFileSync(
      inJsonPath,
      JSON.stringify({
        strokeWidth: 1.9,
        icons: iconEntries,
        contactSheetPath
      }),
      'utf8'
    );

    execFileSync('swift', [swiftPath, inJsonPath, outJsonPath], {
      stdio: 'inherit'
    });

    const outputs = JSON.parse(fs.readFileSync(outJsonPath, 'utf8'));
    fs.mkdirSync(HARMONY_MEDIA_DIR, { recursive: true });

    let written = 0;
    for (const item of outputs) {
      if (!item.d || item.d.trim().length === 0) {
        throw new Error(`Empty expanded SVG path generated for ${item.key}`);
      }
      const svg =
        `<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none">\n` +
        `  <path d="${item.d}" fill="#14161D"/>\n` +
        `</svg>\n`;
      const outSvgPath = path.join(HARMONY_MEDIA_DIR, `ic_lucide_${item.key}.svg`);
      fs.writeFileSync(outSvgPath, svg, 'utf8');
      written++;
    }
    console.log(`Generated ${written} Lucide filled-outline SVG icons in ${HARMONY_MEDIA_DIR}`);
    if (contactSheetPath) {
      console.log(`Rendered visual contact sheet to ${contactSheetPath}`);
    }
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

main();
