package dev.orbit.android.ffi

import dalvik.annotation.optimization.FastNative
import java.io.Closeable
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.charset.StandardCharsets
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.locks.ReentrantReadWriteLock
import kotlin.concurrent.read
import kotlin.concurrent.write

/**
 * Orbit Native v3 Android `@FastNative` JNI Hot-Path Bridge (`liborbit_ffi_jni.so`, `minSdk 29`).
 *
 * Enforces:
 * 1. Exclusively `@FastNative` registered via `JNI_OnLoad` + `RegisterNatives` (never `@CriticalNative`).
 * 2. Stationary thread-bound `ByteBuffer.allocateDirect(...)` exchange slot so Rust never creates
 *    dangling `NewDirectByteBuffer` views over recycled `OrbitBatchPage*` slab memory.
 * 3. Zero-WebView `OVDL` v1 vector display list compilation for SVG/Mermaid/Graphviz and 2D TeX Math.
 */
object OrbitFastJniBridge {
    const val ORBIT_PAGE_MAGIC_LE: Int = 0x3342524F // "ORB3"
    const val ORBIT_ABI_MAJOR: Int = 3
    const val ORBIT_PAGE_HEADER_BYTES: Int = 32
    const val ORBIT_RECORD_STRIDE_BYTES: Int = 64
    const val MAX_INLINE_JUMBO_BYTES: Int = 4 * 1024 * 1024
    const val MAX_EXCHANGE_BUFFER_BYTES: Int = MAX_INLINE_JUMBO_BYTES + 64 * 1024

    const val OVDL_MAGIC_LE: Int = 0x4C44564F // "OVDL"
    const val OVDL_VERSION: Int = 1
    const val OVDL_HEADER_BYTES: Int = 32
    const val OVDL_CMD_STRIDE_BYTES: Int = 36
    const val OVDL_SEG_STRIDE_BYTES: Int = 28

    const val SYNTAX_TOKEN_STRIDE_BYTES: Int = 20
    const val MARKDOWN_SPAN_STRIDE_BYTES: Int = 28

    private const val DEFAULT_EXCHANGE_BYTES: Int = 64 * 1024

    // 0 = uninitialized, 1 = loaded, -1 = unavailable (e.g. host JVM JUnit tests)
    private val loadState = AtomicInteger(0)

    /** Non-blocking check safe to read on the UI thread without triggering `System.loadLibrary` disk I/O. */
    val isAlreadyLoaded: Boolean
        get() = loadState.get() == 1

    /** Loads `liborbit_ffi_jni.so` lazily (intended to be called from `Dispatchers.Default` / worker threads). */
    fun ensureLoaded(): Boolean {
        val cur = loadState.get()
        if (cur != 0) return cur == 1
        return synchronized(this) {
            val recheck = loadState.get()
            if (recheck != 0) {
                recheck == 1
            } else {
                val ok = runCatching {
                    System.loadLibrary("orbit_ffi_jni")
                    nativeAbiVersion() ushr 16 == ORBIT_ABI_MAJOR
                }.getOrDefault(false)
                loadState.set(if (ok) 1 else -1)
                ok
            }
        }
    }

    private val threadExchangeSlot = object : ThreadLocal<ByteBuffer>() {
        override fun initialValue(): ByteBuffer =
            ByteBuffer.allocateDirect(DEFAULT_EXCHANGE_BYTES).order(ByteOrder.LITTLE_ENDIAN)
    }

    private fun obtainExchangeBuffer(minCapacity: Int = DEFAULT_EXCHANGE_BYTES): ByteBuffer {
        val targetCap = minCapacity.coerceIn(DEFAULT_EXCHANGE_BYTES, MAX_EXCHANGE_BUFFER_BYTES)
        var current = threadExchangeSlot.get()
        if (current == null || current.capacity() < targetCap) {
            val nextCap = Integer.highestOneBit(targetCap - 1)
                .let { if (it <= 0) targetCap else (it shl 1).coerceAtLeast(targetCap) }
                .coerceAtMost(MAX_EXCHANGE_BUFFER_BYTES)
            current = ByteBuffer.allocateDirect(nextCap).order(ByteOrder.LITTLE_ENDIAN)
            threadExchangeSlot.set(current)
        }
        current.clear()
        current.order(ByteOrder.LITTLE_ENDIAN)
        return current
    }

    /**
     * Lock-free instantaneous ABI check — strictly safe under `@FastNative` (`kRunnable` on ART 14+).
     * Methods below that acquire Rust mutexes, parse multi-MB inputs, or allocate `jbyteArray`s
     * intentionally use standard `RegisterNatives` `kNative` transition so ART Concurrent Copying GC
     * checkpoints are never delayed.
     */
    @JvmStatic
    @FastNative
    external fun nativeAbiVersion(): Int

    @JvmStatic
    external fun nativeCreateChannel(): Long

    @JvmStatic
    external fun nativeDestroyChannel(handle: Long)

    @JvmStatic
    external fun nativeDrainNextPageInto(handle: Long, exchangeBuf: ByteBuffer): Int

    @JvmStatic
    external fun nativeReadExternalBlob(handle: Long, blobId: Long, isAux: Boolean): ByteArray?

    @JvmStatic
    external fun nativeHighlightUtf8Into(
        langCode: Int,
        initialLexState: Int,
        utf8Bytes: ByteArray,
        outBuf: ByteBuffer,
    ): Long

    @JvmStatic
    external fun nativeScanMarkdownUtf8Into(
        utf8Bytes: ByteArray,
        isStreamingTail: Boolean,
        outBuf: ByteBuffer,
    ): Int

    @JvmStatic
    external fun nativeCompileSvgOvdl(svgUtf8: ByteArray, darkMode: Boolean): ByteArray?

    @JvmStatic
    external fun nativeCompileMathOvdl(
        latexUtf8: ByteArray,
        displayMode: Boolean,
        baseFontSizePt: Float,
        rgba: Int,
    ): ByteArray?

    /**
     * Compile an SVG string (including pure-Rust Mermaid or Graphviz SVG output) into a decoded
     * `OVDL` v1 vector display list ready for direct `android.graphics.Canvas` replay.
     */
    fun compileSvgToOvdl(svg: String, isDark: Boolean): OrbitDecodedOvdl? {
        if (svg.isBlank() || !ensureLoaded()) return null
        val utf8 = svg.toByteArray(StandardCharsets.UTF_8)
        val raw = nativeCompileSvgOvdl(utf8, isDark) ?: return null
        return OrbitOvdlDecoder.decode(raw)
    }

    /**
     * Compile 2D TeX / LaTeX Math (`\frac`, `\sqrt`, `\sum`, matrices, sub/superscripts) into a
     * decoded `OVDL` v1 vector display list. Converts Android `0xAARRGGBB` ARGB int into `OVDL`'s
     * canonical `0xRRGGBBAA` packed color.
     */
    fun compileMathToOvdl(
        latex: String,
        displayMode: Boolean,
        baseFontPt: Float,
        argbColor: Int,
    ): OrbitDecodedOvdl? {
        if (latex.isBlank() || !ensureLoaded()) return null
        val utf8 = latex.toByteArray(StandardCharsets.UTF_8)
        val rgba = argbToOvdlRgba(argbColor)
        val raw = nativeCompileMathOvdl(utf8, displayMode, baseFontPt, rgba) ?: return null
        return OrbitOvdlDecoder.decode(raw)
    }

    fun argbToOvdlRgba(argb: Int): Int {
        val a = (argb ushr 24) and 0xFF
        val rgb = argb and 0x00FF_FFFF
        return (rgb shl 8) or a
    }

    fun ovdlRgbaToArgb(rgba: Int): Int {
        val a = rgba and 0xFF
        val rgb = (rgba ushr 8) and 0x00FF_FFFF
        return (a shl 24) or rgb
    }

    /**
     * Drain one binary `OrbitBatchPage` using the thread-local stationary `DirectByteBuffer`,
     * growing automatically (up to `4 MiB + 64 KiB`) if a Jumbo page requires larger capacity.
     */
    fun <T> drainNextPageScoped(handle: Long, consume: (ByteBuffer, Int) -> T): T? {
        if (handle == 0L || !ensureLoaded()) return null
        var buf = obtainExchangeBuffer()
        var written = nativeDrainNextPageInto(handle, buf)
        if (written < 0) {
            val needed = (-written).coerceAtMost(MAX_EXCHANGE_BUFFER_BYTES)
            buf = obtainExchangeBuffer(needed)
            written = nativeDrainNextPageInto(handle, buf)
        }
        if (written <= 0) return null
        buf.position(0)
        buf.limit(written)
        return consume(buf, written)
    }
}

/**
 * Thread-safe RAII wrapper over `OrbitFastJniBridge.nativeCreateChannel()`.
 * Uses a `ReentrantReadWriteLock` so `close()` blocks until all in-flight JNI drains / blob reads
 * finish before freeing the native `JniChannelHandle` (eliminating close-vs-drain UAF).
 */
class OrbitFastJniChannel private constructor(initialHandle: Long) : Closeable {
    private val rwLock = ReentrantReadWriteLock()
    private var rawHandle: Long = initialHandle

    fun drainNextDecodedPage(): OrbitDecodedBinaryPage? = rwLock.read {
        val h = rawHandle
        if (h == 0L) return null
        OrbitFastJniBridge.drainNextPageScoped(h) { buf, len ->
            OrbitBinaryPageDecoder.decode(buf, len)
        }
    }

    fun readExternalBlob(blobId: Long, isAux: Boolean): ByteArray? = rwLock.read {
        val h = rawHandle
        if (h == 0L || blobId <= 0L || !OrbitFastJniBridge.ensureLoaded()) return null
        OrbitFastJniBridge.nativeReadExternalBlob(h, blobId, isAux)
    }

    override fun close() {
        val h = rwLock.write {
            val prev = rawHandle
            rawHandle = 0L
            prev
        }
        if (h != 0L && OrbitFastJniBridge.isAlreadyLoaded) {
            OrbitFastJniBridge.nativeDestroyChannel(h)
        }
    }

    companion object {
        fun openOrNull(): OrbitFastJniChannel? {
            if (!OrbitFastJniBridge.ensureLoaded()) return null
            val h = OrbitFastJniBridge.nativeCreateChannel()
            return if (h != 0L) OrbitFastJniChannel(h) else null
        }
    }
}

data class OrbitDecodedBinaryRecord(
    val seq: Long,
    val timestampMs: Long,
    val epoch: Int,
    val contentRev: Int,
    val hostSlot: Int,
    val hostGen: Int,
    val agentHandle: Int,
    val turnSlot: Int,
    val recordKind: Int,
    val auxCodec: Int,
    val flags: Int,
    val metricA: Int,
    val primaryBytes: ByteArray,
    val auxBytes: ByteArray,
)

data class OrbitDecodedBinaryPage(
    val abiMajor: Int,
    val abiMinor: Int,
    val streamKind: Int,
    val pageFlags: Int,
    val pageGen: Int,
    val records: List<OrbitDecodedBinaryRecord>,
)

object OrbitBinaryPageDecoder {
    fun decode(bytes: ByteArray): OrbitDecodedBinaryPage? {
        val buf = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
        return decode(buf, bytes.size)
    }

    fun decode(buf: ByteBuffer, byteLen: Int): OrbitDecodedBinaryPage? {
        if (byteLen < OrbitFastJniBridge.ORBIT_PAGE_HEADER_BYTES || buf.remaining() < byteLen) {
            return null
        }
        buf.order(ByteOrder.LITTLE_ENDIAN)
        val base = buf.position()
        val magic = buf.getInt(base)
        if (magic != OrbitFastJniBridge.ORBIT_PAGE_MAGIC_LE) return null

        val abiMajor = buf.getShort(base + 4).toInt() and 0xFFFF
        val abiMinor = buf.getShort(base + 6).toInt() and 0xFFFF
        if (abiMajor != OrbitFastJniBridge.ORBIT_ABI_MAJOR) return null

        val recordStride = buf.getShort(base + 8).toInt() and 0xFFFF
        val streamKind = buf.get(base + 10).toInt() and 0xFF
        val pageFlags = buf.get(base + 11).toInt() and 0xFF
        val pageByteLen = buf.getInt(base + 12)
        val recordCount = buf.getInt(base + 16)
        val recordsOffset = buf.getInt(base + 20)
        val payloadOffset = buf.getInt(base + 24)
        val pageGen = buf.getInt(base + 28)

        if (recordStride < OrbitFastJniBridge.ORBIT_RECORD_STRIDE_BYTES ||
            recordCount < 0 ||
            recordsOffset < OrbitFastJniBridge.ORBIT_PAGE_HEADER_BYTES ||
            pageByteLen > byteLen ||
            pageByteLen < OrbitFastJniBridge.ORBIT_PAGE_HEADER_BYTES
        ) {
            return null
        }
        val tableBytes = recordCount.toLong() * recordStride.toLong()
        val tableEnd = recordsOffset.toLong() + tableBytes
        if (tableEnd > payloadOffset.toLong() || payloadOffset > pageByteLen) {
            return null
        }

        val records = ArrayList<OrbitDecodedBinaryRecord>(recordCount)
        for (i in 0 until recordCount) {
            val recOff = base + recordsOffset + i * recordStride
            val seq = buf.getLong(recOff)
            val timestampMs = buf.getLong(recOff + 8)
            val epoch = buf.getInt(recOff + 16)
            val contentRev = buf.getInt(recOff + 20)
            val hostSlot = buf.getShort(recOff + 24).toInt() and 0xFFFF
            val hostGen = buf.getShort(recOff + 26).toInt() and 0xFFFF
            val agentHandle = buf.getInt(recOff + 28)
            val turnSlot = buf.getInt(recOff + 32)
            val recordKind = buf.getShort(recOff + 36).toInt() and 0xFFFF
            val auxCodec = buf.getShort(recOff + 38).toInt() and 0xFFFF
            val flags = buf.getInt(recOff + 40)
            val metricA = buf.getInt(recOff + 44)
            val pOff = buf.getInt(recOff + 48)
            val pLen = buf.getInt(recOff + 52)
            val aOff = buf.getInt(recOff + 56)
            val aLen = buf.getInt(recOff + 60)

            val primary = slicePageRelative(buf, base, payloadOffset, pageByteLen, pOff, pLen) ?: return null
            val aux = slicePageRelative(buf, base, payloadOffset, pageByteLen, aOff, aLen) ?: return null

            records.add(
                OrbitDecodedBinaryRecord(
                    seq = seq,
                    timestampMs = timestampMs,
                    epoch = epoch,
                    contentRev = contentRev,
                    hostSlot = hostSlot,
                    hostGen = hostGen,
                    agentHandle = agentHandle,
                    turnSlot = turnSlot,
                    recordKind = recordKind,
                    auxCodec = auxCodec,
                    flags = flags,
                    metricA = metricA,
                    primaryBytes = primary,
                    auxBytes = aux,
                ),
            )
        }

        return OrbitDecodedBinaryPage(
            abiMajor = abiMajor,
            abiMinor = abiMinor,
            streamKind = streamKind,
            pageFlags = pageFlags,
            pageGen = pageGen,
            records = records,
        )
    }

    private fun slicePageRelative(
        buf: ByteBuffer,
        base: Int,
        payloadOffset: Int,
        pageByteLen: Int,
        pageOffset: Int,
        len: Int,
    ): ByteArray? {
        if (len == 0) return ByteArray(0)
        if (pageOffset < payloadOffset || len < 0) return null
        val end = pageOffset.toLong() + len.toLong()
        if (end > pageByteLen.toLong()) return null
        val out = ByteArray(len)
        val dup = buf.duplicate()
        dup.position(base + pageOffset)
        dup.get(out, 0, len)
        return out
    }
}

enum class OrbitOvdlOp(val code: Int) {
    FILL_RECT(1),
    STROKE_RECT(2),
    DRAW_LINE(3),
    FILL_PATH(4),
    STROKE_PATH(5),
    DRAW_TEXT_RUN(6),
    PUSH_CLIP_RECT(7),
    POP_CLIP(8),
    ;

    companion object {
        fun fromCode(code: Int): OrbitOvdlOp? = when (code) {
            1 -> FILL_RECT
            2 -> STROKE_RECT
            3 -> DRAW_LINE
            4 -> FILL_PATH
            5 -> STROKE_PATH
            6 -> DRAW_TEXT_RUN
            7 -> PUSH_CLIP_RECT
            8 -> POP_CLIP
            else -> null
        }
    }
}

enum class OrbitOvdlPathSegOp(val code: Int) {
    MOVE_TO(1),
    LINE_TO(2),
    QUAD_TO(3),
    CUBIC_TO(4),
    CLOSE(5),
    ;

    companion object {
        fun fromCode(code: Int): OrbitOvdlPathSegOp? = when (code) {
            1 -> MOVE_TO
            2 -> LINE_TO
            3 -> QUAD_TO
            4 -> CUBIC_TO
            5 -> CLOSE
            else -> null
        }
    }
}

data class OrbitOvdlCmd(
    val op: OrbitOvdlOp,
    val flags: Int,
    val rgba: Int,
    val x: Float,
    val y: Float,
    val w: Float,
    val h: Float,
    val paramA: Float,
    val auxOffset: Int,
    val auxCount: Int,
)

data class OrbitOvdlPathSeg(
    val op: OrbitOvdlPathSegOp,
    val p0: Float,
    val p1: Float,
    val p2: Float,
    val p3: Float,
    val p4: Float,
    val p5: Float,
)

data class OrbitDecodedOvdl(
    val widthPt: Float,
    val heightPt: Float,
    val baselinePt: Float,
    val commands: List<OrbitOvdlCmd>,
    val segments: List<OrbitOvdlPathSeg>,
    val utf8Pool: ByteArray,
) {
    fun textFor(cmd: OrbitOvdlCmd): String? {
        if (cmd.auxCount <= 0 || cmd.auxOffset < 0) return null
        val end = cmd.auxOffset.toLong() + cmd.auxCount.toLong()
        if (end > utf8Pool.size.toLong()) return null
        return String(utf8Pool, cmd.auxOffset, cmd.auxCount, StandardCharsets.UTF_8)
    }
}

object OrbitOvdlDecoder {
    private const val MAX_COMMANDS = 65_536
    private const val MAX_SEGMENTS = 262_144

    fun decode(bytes: ByteArray): OrbitDecodedOvdl? {
        if (bytes.size < OrbitFastJniBridge.OVDL_HEADER_BYTES) return null
        val buf = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
        if (buf.getInt(0) != OrbitFastJniBridge.OVDL_MAGIC_LE) return null
        if (buf.getInt(4) != OrbitFastJniBridge.OVDL_VERSION) return null

        val widthPt = buf.getFloat(8)
        val heightPt = buf.getFloat(12)
        val baselinePt = buf.getFloat(16)
        if (!widthPt.isFinite() || !heightPt.isFinite() || widthPt <= 0f || heightPt <= 0f) {
            return null
        }

        val cmdCount = buf.getInt(20)
        val segCount = buf.getInt(24)
        val utf8Len = buf.getInt(28)
        if (cmdCount < 0 || cmdCount > MAX_COMMANDS ||
            segCount < 0 || segCount > MAX_SEGMENTS ||
            utf8Len < 0
        ) {
            return null
        }

        val cmdBytes = cmdCount.toLong() * OrbitFastJniBridge.OVDL_CMD_STRIDE_BYTES.toLong()
        val segBytes = segCount.toLong() * OrbitFastJniBridge.OVDL_SEG_STRIDE_BYTES.toLong()
        val expectedTotal = OrbitFastJniBridge.OVDL_HEADER_BYTES.toLong() + cmdBytes + segBytes + utf8Len.toLong()
        if (expectedTotal != bytes.size.toLong()) return null

        val commands = ArrayList<OrbitOvdlCmd>(cmdCount)
        var cursor = OrbitFastJniBridge.OVDL_HEADER_BYTES
        for (i in 0 until cmdCount) {
            val opCode = buf.getShort(cursor).toInt() and 0xFFFF
            val flags = buf.getShort(cursor + 2).toInt() and 0xFFFF
            val rgba = buf.getInt(cursor + 4)
            val x = buf.getFloat(cursor + 8)
            val y = buf.getFloat(cursor + 12)
            val w = buf.getFloat(cursor + 16)
            val h = buf.getFloat(cursor + 20)
            val paramA = buf.getFloat(cursor + 24)
            val auxOffset = buf.getInt(cursor + 28)
            val auxCount = buf.getInt(cursor + 32)
            val op = OrbitOvdlOp.fromCode(opCode) ?: return null
            commands.add(
                OrbitOvdlCmd(
                    op = op,
                    flags = flags,
                    rgba = rgba,
                    x = x,
                    y = y,
                    w = w,
                    h = h,
                    paramA = paramA,
                    auxOffset = auxOffset,
                    auxCount = auxCount,
                ),
            )
            cursor += OrbitFastJniBridge.OVDL_CMD_STRIDE_BYTES
        }

        val segments = ArrayList<OrbitOvdlPathSeg>(segCount)
        for (i in 0 until segCount) {
            val segCode = buf.getInt(cursor)
            val segOp = OrbitOvdlPathSegOp.fromCode(segCode) ?: return null
            segments.add(
                OrbitOvdlPathSeg(
                    op = segOp,
                    p0 = buf.getFloat(cursor + 4),
                    p1 = buf.getFloat(cursor + 8),
                    p2 = buf.getFloat(cursor + 12),
                    p3 = buf.getFloat(cursor + 16),
                    p4 = buf.getFloat(cursor + 20),
                    p5 = buf.getFloat(cursor + 24),
                ),
            )
            cursor += OrbitFastJniBridge.OVDL_SEG_STRIDE_BYTES
        }

        val utf8Pool = bytes.copyOfRange(cursor, cursor + utf8Len)
        return OrbitDecodedOvdl(
            widthPt = widthPt,
            heightPt = heightPt,
            baselinePt = if (baselinePt.isFinite()) baselinePt else 0f,
            commands = commands,
            segments = segments,
            utf8Pool = utf8Pool,
        )
    }
}

data class OrbitDecodedSyntaxToken(
    val utf8Start: Int,
    val utf8End: Int,
    val utf16Start: Int,
    val utf16End: Int,
    val tokenKind: Int,
    val flags: Int,
)

object OrbitSyntaxBinaryDecoder {
    fun decodeTokens(buf: ByteBuffer, count: Int): List<OrbitDecodedSyntaxToken> {
        if (count <= 0) return emptyList()
        buf.order(ByteOrder.LITTLE_ENDIAN)
        val base = buf.position()
        val safeCount = count.coerceAtMost(buf.remaining() / OrbitFastJniBridge.SYNTAX_TOKEN_STRIDE_BYTES)
        val out = ArrayList<OrbitDecodedSyntaxToken>(safeCount)
        for (i in 0 until safeCount) {
            val off = base + i * OrbitFastJniBridge.SYNTAX_TOKEN_STRIDE_BYTES
            out.add(
                OrbitDecodedSyntaxToken(
                    utf8Start = buf.getInt(off),
                    utf8End = buf.getInt(off + 4),
                    utf16Start = buf.getInt(off + 8),
                    utf16End = buf.getInt(off + 12),
                    tokenKind = buf.getShort(off + 16).toInt() and 0xFFFF,
                    flags = buf.getShort(off + 18).toInt() and 0xFFFF,
                ),
            )
        }
        return out
    }
}
