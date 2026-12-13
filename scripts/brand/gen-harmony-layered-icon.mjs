#!/usr/bin/env node
/**
 * Generate HarmonyOS 1024x1024 Layered App Icon (`icon_background.png`, `icon_foreground.png`,
 * and `layered_image.json`) matching `docs/assets/brand/orbit-app-icon-fullbleed.svg`.
 *
 * Uses true alpha-cutout seam on the ring under the foreground orbit arc so HarmonyOS 6/7
 * dynamic 3D launcher parallax & squircle masking show zero solid-color seam artifacts.
 *
 * Usage:
 *   node scripts/brand/gen-harmony-layered-icon.mjs
 *   node scripts/brand/gen-harmony-layered-icon.mjs --check
 */
import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';
import { fileURLToPath } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, '../..');
const MEDIA_DIR = path.join(REPO_ROOT, 'apps/harmony/AppScope/resources/base/media');
const BG_PATH = path.join(MEDIA_DIR, 'icon_background.png');
const FG_PATH = path.join(MEDIA_DIR, 'icon_foreground.png');
const JSON_PATH = path.join(MEDIA_DIR, 'layered_image.json');

const SIZE = 1024;
const FG_SCALE = 0.96;

function u32(v) { const b = Buffer.alloc(4); b.writeUInt32BE(v >>> 0, 0); return b; }
function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) {
    c ^= buf[i];
    for (let k = 0; k < 8; k++) c = (c >>> 1) ^ (0xedb88320 & -(c & 1));
  }
  return (c ^ 0xffffffff) >>> 0;
}
function pngChunk(type, data) {
  const t = Buffer.from(type, 'ascii');
  return Buffer.concat([u32(data.length), t, data, u32(crc32(Buffer.concat([t, data])))]);
}
function encodePng(width, height, rgba) {
  const ihdr = Buffer.concat([u32(width), u32(height), Buffer.from([8, 6, 0, 0, 0])]);
  const stride = width * 4;
  const raw = Buffer.alloc((stride + 1) * height);
  for (let y = 0; y < height; y++) {
    raw[y * (stride + 1)] = 0;
    rgba.copy(raw, y * (stride + 1) + 1, y * stride, (y + 1) * stride);
  }
  const idat = zlib.deflateSync(raw, { level: 9 });
  return Buffer.concat([
    Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]),
    pngChunk('IHDR', ihdr),
    pngChunk('IDAT', idat),
    pngChunk('IEND', Buffer.alloc(0))
  ]);
}

function clamp01(v) { return v < 0 ? 0 : v > 1 ? 1 : v; }
function smoothstep(e0, e1, x) {
  const t = clamp01((x - e0) / (e1 - e0));
  return t * t * (3 - 2 * t);
}
function blendOver(dst, off, sr, sg, sb, sa) {
  if (sa <= 0) return;
  const inv = 1 - sa;
  dst[off] = sr * sa + dst[off] * inv;
  dst[off + 1] = sg * sa + dst[off + 1] * inv;
  dst[off + 2] = sb * sa + dst[off + 2] * inv;
  dst[off + 3] = sa + dst[off + 3] * inv;
}

const ANGLE = (-28 * Math.PI) / 180;
const COS_A = Math.cos(ANGLE);
const SIN_A = Math.sin(ANGLE);
const RX = 372;
const RY = 98;

function buildEllipseArc(tStart, tEnd, steps) {
  const pts = [];
  for (let i = 0; i <= steps; i++) {
    const t = tStart + ((tEnd - tStart) * i) / steps;
    const lx = RX * Math.cos(t);
    const ly = RY * Math.sin(t);
    pts.push([512 + lx * COS_A - ly * SIN_A, 512 + lx * SIN_A + ly * COS_A]);
  }
  return pts;
}
const BACK_ARC = buildEllipseArc(Math.PI, Math.PI * 2, 180);
const FRONT_ARC = buildEllipseArc(0, Math.PI, 180);

function distToPolyline(x, y, pts) {
  let bestSq = 1e18;
  for (let i = 0; i < pts.length - 1; i++) {
    const [ax, ay] = pts[i];
    const [bx, by] = pts[i + 1];
    const abx = bx - ax, aby = by - ay;
    const lenSq = abx * abx + aby * aby;
    let t = lenSq > 1e-6 ? ((x - ax) * abx + (y - ay) * aby) / lenSq : 0;
    if (t < 0) t = 0; else if (t > 1) t = 1;
    const dx = x - (ax + abx * t);
    const dy = y - (ay + aby * t);
    const dSq = dx * dx + dy * dy;
    if (dSq < bestSq) bestSq = dSq;
  }
  return Math.sqrt(bestSq);
}

function buildBackgroundPng() {
  const rgba = Buffer.alloc(SIZE * SIZE * 4);
  for (let y = 0; y < SIZE; y++) {
    const t = clamp01((y - 100) / (924 - 100));
    const r = Math.round(39 + (18 - 39) * t);
    const g = Math.round(42 + (19 - 42) * t);
    const b = Math.round(53 + (24 - 53) * t);
    for (let x = 0; x < SIZE; x++) {
      const o = (y * SIZE + x) * 4;
      rgba[o] = r; rgba[o + 1] = g; rgba[o + 2] = b; rgba[o + 3] = 255;
    }
  }
  return encodePng(SIZE, SIZE, rgba);
}

function buildForegroundPng() {
  const fbuf = new Float32Array(SIZE * SIZE * 4);
  const gx0 = 320, gy0 = 300, gdx = 380, gdy = 430;
  const gLenSq = gdx * gdx + gdy * gdy;

  for (let py = 0; py < SIZE; py++) {
    const sy = 512 + (py + 0.5 - 512) / FG_SCALE;
    for (let px = 0; px < SIZE; px++) {
      const sx = 512 + (px + 0.5 - 512) / FG_SCALE;
      const off = (py * SIZE + px) * 4;
      if (sx < 80 || sx > 944 || sy < 80 || sy > 944) continue;

      const distCenter = Math.hypot(sx - 512, sy - 512);
      const distBack = distToPolyline(sx, sy, BACK_ARC);
      const distFront = distToPolyline(sx, sy, FRONT_ARC);

      if (distBack < 9) {
        const cov = 1 - smoothstep(5.3, 6.7, distBack);
        if (cov > 0) blendOver(fbuf, off, 241, 242, 247, 0.35 * cov);
      }

      const dShadow = Math.abs(Math.hypot(sx - 512, sy - 530) - 205);
      if (dShadow < 110) {
        const shadowAlpha = 0.35 * 0.5 * (
          Math.tanh((40 - dShadow) / 26) - Math.tanh((-40 - dShadow) / 26)
        );
        if (shadowAlpha > 0.002) blendOver(fbuf, off, 0, 0, 0, clamp01(shadowAlpha));
      }

      const dRing = Math.abs(distCenter - 205);
      if (dRing < 42) {
        const cov = 1 - smoothstep(39.3, 40.7, dRing);
        if (cov > 0) {
          const gt = clamp01(((sx - gx0) * gdx + (sy - gy0) * gdy) / gLenSq);
          blendOver(fbuf, off, 255 + (139 - 255) * gt, 255 + (145 - 255) * gt, 255 + (165 - 255) * gt, cov);
        }
      }

      // True alpha cutout seam on the ring under the foreground orbit arc
      if (distCenter < 247 && distFront < 22) {
        const clipCov = 1 - smoothstep(245.2, 246.8, distCenter);
        const seamCov = (1 - smoothstep(19.2, 20.8, distFront)) * clipCov;
        if (seamCov > 0) {
          const keep = 1 - seamCov;
          fbuf[off] *= keep;
          fbuf[off + 1] *= keep;
          fbuf[off + 2] *= keep;
          fbuf[off + 3] *= keep;
        }
      }

      if (distFront < 9) {
        const cov = 1 - smoothstep(5.3, 6.7, distFront);
        if (cov > 0) blendOver(fbuf, off, 241, 242, 247, cov);
      }

      const dSat = Math.hypot(sx - 830.86, sy - 327.01);
      if (dSat < 120) {
        const glowA = 0.5 * Math.exp(-(Math.max(0, dSat - 24) ** 2) / (2 * 28 * 28));
        if (glowA > 0.002) blendOver(fbuf, off, 62, 213, 152, glowA);
      }
      if (dSat < 32) {
        const cov = 1 - smoothstep(29.3, 30.7, dSat);
        if (cov > 0) blendOver(fbuf, off, 62, 213, 152, cov);
      }
    }
  }

  const rgba = Buffer.alloc(SIZE * SIZE * 4);
  for (let i = 0; i < SIZE * SIZE; i++) {
    const o = i * 4;
    const a = clamp01(fbuf[o + 3]);
    if (a > 0.001) {
      rgba[o] = Math.min(255, Math.round(fbuf[o] / a));
      rgba[o + 1] = Math.min(255, Math.round(fbuf[o + 1] / a));
      rgba[o + 2] = Math.min(255, Math.round(fbuf[o + 2] / a));
      rgba[o + 3] = Math.min(255, Math.round(a * 255));
    }
  }
  return encodePng(SIZE, SIZE, rgba);
}

const LAYERED_JSON = JSON.stringify(
  {
    'layered-image': {
      background: '$media:icon_background',
      foreground: '$media:icon_foreground'
    }
  },
  null,
  2
) + '\n';

function main() {
  const checkMode = process.argv.includes('--check');
  const bgPng = buildBackgroundPng();
  const fgPng = buildForegroundPng();

  if (checkMode) {
    const errs = [];
    if (!fs.existsSync(BG_PATH) || !fs.readFileSync(BG_PATH).equals(bgPng)) errs.push(`Out-of-sync ${BG_PATH}`);
    if (!fs.existsSync(FG_PATH) || !fs.readFileSync(FG_PATH).equals(fgPng)) errs.push(`Out-of-sync ${FG_PATH}`);
    if (!fs.existsSync(JSON_PATH) || fs.readFileSync(JSON_PATH, 'utf8') !== LAYERED_JSON) errs.push(`Out-of-sync ${JSON_PATH}`);
    if (errs.length > 0) {
      console.error('gen-harmony-layered-icon --check failed:', errs.join('; '));
      process.exit(1);
    }
    console.log('Verified HarmonyOS 1024x1024 layered app icon (background + foreground + layered_image.json).');
    return;
  }

  fs.mkdirSync(MEDIA_DIR, { recursive: true });
  fs.writeFileSync(BG_PATH, bgPng);
  fs.writeFileSync(FG_PATH, fgPng);
  fs.writeFileSync(JSON_PATH, LAYERED_JSON, 'utf8');
  console.log(`Generated HarmonyOS layered icon in ${MEDIA_DIR} (bg ${bgPng.length}B, fg ${fgPng.length}B).`);
}

main();
