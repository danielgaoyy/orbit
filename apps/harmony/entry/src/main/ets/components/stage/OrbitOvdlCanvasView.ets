import {
  OVDL_OP_DRAW_LINE,
  OVDL_OP_DRAW_TEXT_RUN,
  OVDL_OP_FILL_PATH,
  OVDL_OP_FILL_RECT,
  OVDL_OP_POP_CLIP,
  OVDL_OP_PUSH_CLIP_RECT,
  OVDL_OP_STROKE_PATH,
  OVDL_OP_STROKE_RECT,
  OVDL_SEG_CLOSE,
  OVDL_SEG_CUBIC_TO,
  OVDL_SEG_LINE_TO,
  OVDL_SEG_MOVE_TO,
  OVDL_SEG_QUAD_TO,
  OrbitDecodedOvdl,
  OrbitOvdlCmd,
  OrbitOvdlPathSeg
} from '../../model/OrbitBinaryStageDecoder';

const ALIGN_MASK: number = 0x0003;
const ALIGN_CENTER: number = 1;
const ALIGN_END: number = 2;
const FLAG_BOLD: number = 1 << 4;
const FLAG_ITALIC: number = 1 << 5;
const FLAG_MONOSPACE: number = 1 << 6;
const FLAG_MATH_SERIF: number = 1 << 7;
const FLAG_DASHED: number = 1 << 8;

function ovdlRgbaToCss(rgba: number): string {
  const r = (rgba >>> 24) & 0xff;
  const g = (rgba >>> 16) & 0xff;
  const b = (rgba >>> 8) & 0xff;
  const a = (rgba & 0xff) / 255.0;
  if (a >= 0.999) {
    return `rgb(${r},${g},${b})`;
  }
  return `rgba(${r},${g},${b},${a.toFixed(3)})`;
}

function buildFontSpec(fontSizeVp: number, flags: number): string {
  const safeSize = Math.max(6, fontSizeVp);
  const style = (flags & FLAG_ITALIC) !== 0 ? 'italic ' : '';
  const weight = (flags & FLAG_BOLD) !== 0 ? '600 ' : '400 ';
  let family = 'sans-serif';
  if ((flags & FLAG_MATH_SERIF) !== 0) {
    family = 'serif';
  } else if ((flags & FLAG_MONOSPACE) !== 0) {
    family = 'monospace';
  }
  return `${style}${weight}${safeSize.toFixed(1)}vp ${family}`;
}

function traceRoundedRect(
  ctx: CanvasRenderingContext2D,
  x: number,
  y: number,
  w: number,
  h: number,
  radius: number
): void {
  const r = Math.min(Math.max(0, radius), Math.min(w, h) * 0.5);
  ctx.beginPath();
  if (r <= 0.25) {
    ctx.rect(x, y, w, h);
    return;
  }
  ctx.moveTo(x + r, y);
  ctx.lineTo(x + w - r, y);
  ctx.quadraticCurveTo(x + w, y, x + w, y + r);
  ctx.lineTo(x + w, y + h - r);
  ctx.quadraticCurveTo(x + w, y + h, x + w - r, y + h);
  ctx.lineTo(x + r, y + h);
  ctx.quadraticCurveTo(x, y + h, x, y + h - r);
  ctx.lineTo(x, y + r);
  ctx.quadraticCurveTo(x, y, x + r, y);
  ctx.closePath();
}

function traceSegments(
  ctx: CanvasRenderingContext2D,
  cmd: OrbitOvdlCmd,
  segments: OrbitOvdlPathSeg[]
): boolean {
  const start = cmd.auxOffset;
  const count = cmd.auxCount;
  if (count <= 0 || start < 0 || start + count > segments.length) {
    return false;
  }
  ctx.beginPath();
  for (let i = start; i < start + count; i++) {
    const seg = segments[i];
    if (seg.segOp === OVDL_SEG_MOVE_TO) {
      ctx.moveTo(seg.p0, seg.p1);
    } else if (seg.segOp === OVDL_SEG_LINE_TO) {
      ctx.lineTo(seg.p0, seg.p1);
    } else if (seg.segOp === OVDL_SEG_QUAD_TO) {
      ctx.quadraticCurveTo(seg.p0, seg.p1, seg.p2, seg.p3);
    } else if (seg.segOp === OVDL_SEG_CUBIC_TO) {
      ctx.bezierCurveTo(seg.p0, seg.p1, seg.p2, seg.p3, seg.p4, seg.p5);
    } else if (seg.segOp === OVDL_SEG_CLOSE) {
      ctx.closePath();
    }
  }
  return true;
}

export function drawOrbitOvdlToCanvas2D(
  ctx: CanvasRenderingContext2D,
  displayList: OrbitDecodedOvdl,
  viewportW: number,
  viewportH: number
): void {
  const natW = displayList.widthPt;
  const natH = displayList.heightPt;
  if (natW <= 0 || natH <= 0 || viewportW <= 0 || viewportH <= 0) {
    return;
  }
  ctx.clearRect(0, 0, viewportW, viewportH);
  const scale = Math.min(viewportW / natW, viewportH / natH);
  const dx = (viewportW - natW * scale) * 0.5;
  const dy = (viewportH - natH * scale) * 0.5;

  ctx.save();
  ctx.translate(dx, dy);
  ctx.scale(scale, scale);
  ctx.lineCap = 'round';
  ctx.lineJoin = 'round';
  ctx.textBaseline = 'alphabetic';

  let clipDepth = 0;
  for (let i = 0; i < displayList.commands.length; i++) {
    const cmd = displayList.commands[i];
    if (cmd.op === OVDL_OP_FILL_RECT) {
      if (cmd.w <= 0 || cmd.h <= 0) {
        continue;
      }
      ctx.fillStyle = ovdlRgbaToCss(cmd.rgba);
      traceRoundedRect(ctx, cmd.x, cmd.y, cmd.w, cmd.h, cmd.paramA);
      ctx.fill();
    } else if (cmd.op === OVDL_OP_STROKE_RECT) {
      if (cmd.w <= 0 || cmd.h <= 0) {
        continue;
      }
      const lw = Math.max(0.5, cmd.paramA);
      ctx.save();
      ctx.strokeStyle = ovdlRgbaToCss(cmd.rgba);
      ctx.lineWidth = lw;
      if ((cmd.flags & FLAG_DASHED) !== 0) {
        ctx.setLineDash([Math.max(3, lw * 3), Math.max(2.5, lw * 2.2)]);
      }
      traceRoundedRect(ctx, cmd.x, cmd.y, cmd.w, cmd.h, cmd.auxOffset * 0.01);
      ctx.stroke();
      ctx.restore();
    } else if (cmd.op === OVDL_OP_DRAW_LINE) {
      const lw = Math.max(0.5, cmd.paramA);
      ctx.save();
      ctx.strokeStyle = ovdlRgbaToCss(cmd.rgba);
      ctx.lineWidth = lw;
      if ((cmd.flags & FLAG_DASHED) !== 0) {
        ctx.setLineDash([Math.max(3, lw * 3), Math.max(2.5, lw * 2.2)]);
      }
      ctx.beginPath();
      ctx.moveTo(cmd.x, cmd.y);
      ctx.lineTo(cmd.w, cmd.h);
      ctx.stroke();
      ctx.restore();
    } else if (cmd.op === OVDL_OP_FILL_PATH) {
      if (!traceSegments(ctx, cmd, displayList.segments)) {
        continue;
      }
      ctx.fillStyle = ovdlRgbaToCss(cmd.rgba);
      ctx.fill();
    } else if (cmd.op === OVDL_OP_STROKE_PATH) {
      if (!traceSegments(ctx, cmd, displayList.segments)) {
        continue;
      }
      const lw = Math.max(0.5, cmd.paramA);
      ctx.save();
      ctx.strokeStyle = ovdlRgbaToCss(cmd.rgba);
      ctx.lineWidth = lw;
      if ((cmd.flags & FLAG_DASHED) !== 0) {
        ctx.setLineDash([Math.max(3, lw * 3), Math.max(2.5, lw * 2.2)]);
      }
      ctx.stroke();
      ctx.restore();
    } else if (cmd.op === OVDL_OP_DRAW_TEXT_RUN) {
      const text = displayList.textFor(cmd);
      if (text.length === 0) {
        continue;
      }
      ctx.fillStyle = ovdlRgbaToCss(cmd.rgba);
      ctx.font = buildFontSpec(cmd.paramA, cmd.flags);
      const alignBits = cmd.flags & ALIGN_MASK;
      if (alignBits === ALIGN_CENTER) {
        ctx.textAlign = 'center';
      } else if (alignBits === ALIGN_END) {
        ctx.textAlign = 'right';
      } else {
        ctx.textAlign = 'left';
      }
      ctx.fillText(text, cmd.x, cmd.y);
    } else if (cmd.op === OVDL_OP_PUSH_CLIP_RECT) {
      ctx.save();
      clipDepth += 1;
      if (cmd.w > 0 && cmd.h > 0) {
        ctx.beginPath();
        ctx.rect(cmd.x, cmd.y, cmd.w, cmd.h);
        ctx.clip();
      }
    } else if (cmd.op === OVDL_OP_POP_CLIP) {
      if (clipDepth > 0) {
        ctx.restore();
        clipDepth -= 1;
      }
    }
  }

  while (clipDepth > 0) {
    ctx.restore();
    clipDepth -= 1;
  }
  ctx.restore();
}

/**
 * Zero-WebView, zero-disk-IO HarmonyOS native Canvas 2D vector renderer for `OVDL` v1
 * (Mermaid, Graphviz DOT, inline SVG, and 2D TeX/LaTeX Math).
 */
@ComponentV2
export struct OrbitOvdlCanvasView {
  @Param @Require displayList: OrbitDecodedOvdl;

  private readonly settings: RenderingContextSettings = new RenderingContextSettings(true);
  private readonly ctx: CanvasRenderingContext2D = new CanvasRenderingContext2D(this.settings);
  private canvasReady: boolean = false;
  private lastW: number = 0;
  private lastH: number = 0;

  @Monitor('displayList')
  onDisplayListChanged(_mon: IMonitor): void {
    this.redraw();
  }

  private redraw(): void {
    if (!this.canvasReady) {
      return;
    }
    const w = this.ctx.width > 0 ? this.ctx.width : this.lastW;
    const h = this.ctx.height > 0 ? this.ctx.height : this.lastH;
    if (w > 0 && h > 0) {
      drawOrbitOvdlToCanvas2D(this.ctx, this.displayList, w, h);
    }
  }

  build() {
    Canvas(this.ctx)
      .width('100%')
      .height('100%')
      .onReady((): void => {
        this.canvasReady = true;
        this.lastW = this.ctx.width;
        this.lastH = this.ctx.height;
        this.redraw();
      })
      .onAreaChange((_oldArea: Area, newArea: Area): void => {
        if (typeof newArea.width === 'number' && typeof newArea.height === 'number') {
          if (newArea.width > 0 && newArea.height > 0) {
            this.lastW = newArea.width;
            this.lastH = newArea.height;
            this.redraw();
          }
        }
      })
  }
}
