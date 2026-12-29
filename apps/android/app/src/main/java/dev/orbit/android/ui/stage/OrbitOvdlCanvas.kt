package dev.orbit.android.ui.stage

import android.graphics.Canvas as AndroidCanvas
import android.graphics.DashPathEffect
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.graphics.Typeface
import android.util.LruCache
import androidx.compose.foundation.Canvas
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import dev.orbit.android.ffi.OrbitDecodedOvdl
import dev.orbit.android.ffi.OrbitFastJniBridge
import dev.orbit.android.ffi.OrbitOvdlCmd
import dev.orbit.android.ffi.OrbitOvdlOp
import dev.orbit.android.ffi.OrbitOvdlPathSeg
import dev.orbit.android.ffi.OrbitOvdlPathSegOp
import kotlin.math.max
import kotlin.math.min

/**
 *Bounded in-memory cache of decoded `OVDL` v1 vector display lists for Mermaid, Graphviz, SVG,
 * and 2D TeX/LaTeX Math blocks (`0` offscreen `WebView` instances, `0` temporary PNG disk writes).
 */
internal object OrbitOvdlDisplayCache {
    private val cache = object : LruCache<String, OrbitDecodedOvdl>(128) {}

    fun get(key: String): OrbitDecodedOvdl? = synchronized(cache) { cache.get(key) }

    fun put(key: String, value: OrbitDecodedOvdl) {
        synchronized(cache) { cache.put(key, value) }
    }

    fun clear() {
        synchronized(cache) { cache.evictAll() }
    }
}

/**
 * Pure native `android.graphics.Canvas` hardware-accelerated vector renderer for `OVDL` v1.
 *
 * Replays `OrbitDecodedOvdl` directly on Android's RenderThread/Skia pipeline at native display
 * density with crisp scalable typography and vector paths.
 */
object OrbitOvdlAndroidRenderer {
    private const val ALIGN_MASK = 0x0003
    private const val ALIGN_CENTER = 1
    private const val ALIGN_END = 2
    private const val FLAG_BOLD = 1 shl 4
    private const val FLAG_ITALIC = 1 shl 5
    private const val FLAG_MONOSPACE = 1 shl 6
    private const val FLAG_MATH_SERIF = 1 shl 7
    private const val FLAG_DASHED = 1 shl 8

    fun draw(
        displayList: OrbitDecodedOvdl,
        canvas: AndroidCanvas,
        viewportWidthPx: Float,
        viewportHeightPx: Float,
    ) {
        val natW = displayList.widthPt
        val natH = displayList.heightPt
        if (natW <= 0f || natH <= 0f || viewportWidthPx <= 0f || viewportHeightPx <= 0f) return

        val scale = min(viewportWidthPx / natW, viewportHeightPx / natH)
        val dx = (viewportWidthPx - natW * scale) * 0.5f
        val dy = (viewportHeightPx - natH * scale) * 0.5f

        val rootSave = canvas.save()
        canvas.translate(dx, dy)
        canvas.scale(scale, scale)

        val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
        val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeCap = Paint.Cap.ROUND
            strokeJoin = Paint.Join.ROUND
        }
        val textPaint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.SUBPIXEL_TEXT_FLAG).apply {
            style = Paint.Style.FILL
        }
        val scratchRect = RectF()
        val scratchPath = Path()
        val clipSaves = IntArray(64)
        var clipDepth = 0

        for (cmd in displayList.commands) {
            when (cmd.op) {
                OrbitOvdlOp.FILL_RECT -> {
                    if (cmd.w <= 0f || cmd.h <= 0f) continue
                    fillPaint.color = OrbitFastJniBridge.ovdlRgbaToArgb(cmd.rgba)
                    scratchRect.set(cmd.x, cmd.y, cmd.x + cmd.w, cmd.y + cmd.h)
                    val radius = min(max(0f, cmd.paramA), min(cmd.w, cmd.h) * 0.5f)
                    if (radius > 0.25f) {
                        canvas.drawRoundRect(scratchRect, radius, radius, fillPaint)
                    } else {
                        canvas.drawRect(scratchRect, fillPaint)
                    }
                }

                OrbitOvdlOp.STROKE_RECT -> {
                    if (cmd.w <= 0f || cmd.h <= 0f) continue
                    val lineWidth = max(0.5f, cmd.paramA)
                    strokePaint.color = OrbitFastJniBridge.ovdlRgbaToArgb(cmd.rgba)
                    strokePaint.strokeWidth = lineWidth
                    applyDashEffect(strokePaint, cmd.flags, lineWidth)
                    scratchRect.set(cmd.x, cmd.y, cmd.x + cmd.w, cmd.y + cmd.h)
                    val radius = (cmd.auxOffset.toFloat() * 0.01f).coerceAtMost(min(cmd.w, cmd.h) * 0.5f)
                    if (radius > 0.25f) {
                        canvas.drawRoundRect(scratchRect, radius, radius, strokePaint)
                    } else {
                        canvas.drawRect(scratchRect, strokePaint)
                    }
                }

                OrbitOvdlOp.DRAW_LINE -> {
                    val lineWidth = max(0.5f, cmd.paramA)
                    strokePaint.color = OrbitFastJniBridge.ovdlRgbaToArgb(cmd.rgba)
                    strokePaint.strokeWidth = lineWidth
                    applyDashEffect(strokePaint, cmd.flags, lineWidth)
                    canvas.drawLine(cmd.x, cmd.y, cmd.w, cmd.h, strokePaint)
                }

                OrbitOvdlOp.FILL_PATH -> {
                    if (!populatePath(scratchPath, cmd, displayList.segments)) continue
                    fillPaint.color = OrbitFastJniBridge.ovdlRgbaToArgb(cmd.rgba)
                    canvas.drawPath(scratchPath, fillPaint)
                }

                OrbitOvdlOp.STROKE_PATH -> {
                    if (!populatePath(scratchPath, cmd, displayList.segments)) continue
                    val lineWidth = max(0.5f, cmd.paramA)
                    strokePaint.color = OrbitFastJniBridge.ovdlRgbaToArgb(cmd.rgba)
                    strokePaint.strokeWidth = lineWidth
                    applyDashEffect(strokePaint, cmd.flags, lineWidth)
                    canvas.drawPath(scratchPath, strokePaint)
                }

                OrbitOvdlOp.DRAW_TEXT_RUN -> {
                    val text = displayList.textFor(cmd)
                    if (text.isNullOrEmpty()) continue
                    textPaint.color = OrbitFastJniBridge.ovdlRgbaToArgb(cmd.rgba)
                    textPaint.textSize = max(6f, cmd.paramA)
                    textPaint.typeface = resolveTypeface(cmd.flags)
                    textPaint.textAlign = when (cmd.flags and ALIGN_MASK) {
                        ALIGN_CENTER -> Paint.Align.CENTER
                        ALIGN_END -> Paint.Align.RIGHT
                        else -> Paint.Align.LEFT
                    }
                    canvas.drawText(text, cmd.x, cmd.y, textPaint)
                }

                OrbitOvdlOp.PUSH_CLIP_RECT -> {
                    if (clipDepth < clipSaves.size) {
                        clipSaves[clipDepth] = canvas.save()
                        clipDepth += 1
                        if (cmd.w > 0f && cmd.h > 0f) {
                            canvas.clipRect(cmd.x, cmd.y, cmd.x + cmd.w, cmd.y + cmd.h)
                        }
                    }
                }

                OrbitOvdlOp.POP_CLIP -> {
                    if (clipDepth > 0) {
                        clipDepth -= 1
                        canvas.restoreToCount(clipSaves[clipDepth])
                    }
                }
            }
        }

        canvas.restoreToCount(rootSave)
    }

    private fun applyDashEffect(paint: Paint, flags: Int, lineWidth: Float) {
        if ((flags and FLAG_DASHED) != 0) {
            val dash = max(3f, lineWidth * 3f)
            val gap = max(2.5f, lineWidth * 2.2f)
            paint.pathEffect = DashPathEffect(floatArrayOf(dash, gap), 0f)
        } else {
            paint.pathEffect = null
        }
    }

    private fun resolveTypeface(flags: Int): Typeface {
        val style = when {
            (flags and FLAG_BOLD) != 0 && (flags and FLAG_ITALIC) != 0 -> Typeface.BOLD_ITALIC
            (flags and FLAG_BOLD) != 0 -> Typeface.BOLD
            (flags and FLAG_ITALIC) != 0 -> Typeface.ITALIC
            else -> Typeface.NORMAL
        }
        val family = when {
            (flags and FLAG_MATH_SERIF) != 0 -> Typeface.SERIF
            (flags and FLAG_MONOSPACE) != 0 -> Typeface.MONOSPACE
            else -> Typeface.SANS_SERIF
        }
        return Typeface.create(family, style)
    }

    private fun populatePath(
        outPath: Path,
        cmd: OrbitOvdlCmd,
        segments: List<OrbitOvdlPathSeg>,
    ): Boolean {
        val start = cmd.auxOffset
        val count = cmd.auxCount
        if (count <= 0 || start < 0 || start > segments.size - count) return false
        outPath.reset()
        for (i in start until (start + count)) {
            val seg = segments[i]
            when (seg.op) {
                OrbitOvdlPathSegOp.MOVE_TO -> outPath.moveTo(seg.p0, seg.p1)
                OrbitOvdlPathSegOp.LINE_TO -> outPath.lineTo(seg.p0, seg.p1)
                OrbitOvdlPathSegOp.QUAD_TO -> outPath.quadTo(seg.p0, seg.p1, seg.p2, seg.p3)
                OrbitOvdlPathSegOp.CUBIC_TO -> outPath.cubicTo(seg.p0, seg.p1, seg.p2, seg.p3, seg.p4, seg.p5)
                OrbitOvdlPathSegOp.CLOSE -> outPath.close()
            }
        }
        return true
    }
}

@Composable
internal fun OrbitOvdlComposeCanvas(
    displayList: OrbitDecodedOvdl,
    contentDescriptionText: String,
    modifier: Modifier = Modifier,
) {
    Canvas(
        modifier = modifier.semantics {
            contentDescription = contentDescriptionText
        },
    ) {
        OrbitOvdlAndroidRenderer.draw(
            displayList = displayList,
            canvas = drawContext.canvas.nativeCanvas,
            viewportWidthPx = size.width,
            viewportHeightPx = size.height,
        )
    }
}
