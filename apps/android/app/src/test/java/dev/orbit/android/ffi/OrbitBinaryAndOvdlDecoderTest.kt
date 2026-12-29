package dev.orbit.android.ffi

import dev.orbit.android.ui.stage.OrbitStagePaginationAnchor
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.charset.StandardCharsets

class OrbitBinaryAndOvdlDecoderTest {

    @Test
    fun decodes64ByteStridedBinaryPageWithPrimaryAndAuxPayloads() {
        val primary = "hello native v3 🚀".toByteArray(StandardCharsets.UTF_8)
        val aux = byteArrayOf(1, 2, 3, 4)
        val payloadOffset = 32 + 64
        val totalLen = payloadOffset + primary.size + aux.size

        val buf = ByteBuffer.allocate(totalLen).order(ByteOrder.LITTLE_ENDIAN)
        // 32B OrbitPageHeaderC matching `crates/orbit-ffi-c/src/abi.rs` 1:1
        buf.putInt(0, OrbitFastJniBridge.ORBIT_PAGE_MAGIC_LE)
        buf.putShort(4, 3)
        buf.putShort(6, 0)
        buf.putShort(8, 64)
        buf.put(10, 0) // stream_kind
        buf.put(11, 0) // page_flags
        buf.putInt(12, totalLen) // page_byte_len
        buf.putInt(16, 1) // record_count
        buf.putInt(20, 32) // records_offset
        buf.putInt(24, payloadOffset) // payload_offset
        buf.putInt(28, 99) // page_gen

        // 64B OrbitRecordHeaderC at offset 32
        val rec = 32
        buf.putLong(rec + 0, 42L) // seq
        buf.putLong(rec + 8, 1_700_000_000_000L) // timestamp_ms
        buf.putInt(rec + 16, 2) // epoch
        buf.putInt(rec + 20, 9) // content_rev
        buf.putShort(rec + 24, 7) // host_slot
        buf.putShort(rec + 26, 1) // host_gen
        buf.putInt(rec + 28, 11) // agent_handle
        buf.putInt(rec + 32, 5) // turn_slot
        buf.putShort(rec + 36, 3) // record_kind
        buf.putShort(rec + 38, 1) // aux_codec
        buf.putInt(rec + 40, 0) // flags
        buf.putInt(rec + 44, 250) // metric_a
        buf.putInt(rec + 48, payloadOffset) // primary_span.offset (page-relative)
        buf.putInt(rec + 52, primary.size) // primary_span.len
        buf.putInt(rec + 56, payloadOffset + primary.size) // aux_span.offset (page-relative)
        buf.putInt(rec + 60, aux.size) // aux_span.len

        buf.position(payloadOffset)
        buf.put(primary)
        buf.put(aux)
        buf.position(0)

        val decoded = OrbitBinaryPageDecoder.decode(buf, totalLen)
        assertNotNull(decoded)
        assertEquals(99, decoded!!.pageGen)
        assertEquals(1, decoded.records.size)
        val r = decoded.records[0]
        assertEquals(42L, r.seq)
        assertEquals(7, r.hostSlot)
        assertEquals(1, r.hostGen)
        assertEquals(11, r.agentHandle)
        assertArrayEquals(primary, r.primaryBytes)
        assertArrayEquals(aux, r.auxBytes)
    }

    @Test
    fun decodesOvdlVectorDisplayListAndRejectsTruncatedBinary() {
        val label = "x² + 1".toByteArray(StandardCharsets.UTF_8)
        val total = 32 + 2 * 36 + 2 * 28 + label.size
        val buf = ByteBuffer.allocate(total).order(ByteOrder.LITTLE_ENDIAN)

        // 32B OrbitVectorHeaderC
        buf.putInt(OrbitFastJniBridge.OVDL_MAGIC_LE)
        buf.putInt(OrbitFastJniBridge.OVDL_VERSION)
        buf.putFloat(180f)
        buf.putFloat(64f)
        buf.putFloat(42f)
        buf.putInt(2) // cmdCount
        buf.putInt(2) // segCount
        buf.putInt(label.size)

        // Cmd 0: StrokePath (2 segments)
        buf.putShort(OrbitOvdlOp.STROKE_PATH.code.toShort())
        buf.putShort(0)
        buf.putInt(0x38BDF8FF.toInt())
        buf.putFloat(0f)
        buf.putFloat(0f)
        buf.putFloat(0f)
        buf.putFloat(0f)
        buf.putFloat(1.5f)
        buf.putInt(0)
        buf.putInt(2)

        // Cmd 1: DrawTextRun
        buf.putShort(OrbitOvdlOp.DRAW_TEXT_RUN.code.toShort())
        buf.putShort((1 shl 7).toShort()) // VEC_TEXT_FLAG_MATH_SERIF
        buf.putInt(0xE2E8F0FF.toInt())
        buf.putFloat(24f)
        buf.putFloat(42f)
        buf.putFloat(0f)
        buf.putFloat(0f)
        buf.putFloat(16f)
        buf.putInt(0)
        buf.putInt(label.size)

        // Seg 0: MoveTo(4, 32)
        buf.putInt(OrbitOvdlPathSegOp.MOVE_TO.code)
        buf.putFloat(4f)
        buf.putFloat(32f)
        buf.putFloat(0f)
        buf.putFloat(0f)
        buf.putFloat(0f)
        buf.putFloat(0f)

        // Seg 1: LineTo(176, 32)
        buf.putInt(OrbitOvdlPathSegOp.LINE_TO.code)
        buf.putFloat(176f)
        buf.putFloat(32f)
        buf.putFloat(0f)
        buf.putFloat(0f)
        buf.putFloat(0f)
        buf.putFloat(0f)

        buf.put(label)

        val raw = buf.array()
        val ovdl = OrbitOvdlDecoder.decode(raw)
        assertNotNull(ovdl)
        assertEquals(180f, ovdl!!.widthPt, 0.001f)
        assertEquals(2, ovdl.commands.size)
        assertEquals(2, ovdl.segments.size)
        assertEquals("x² + 1", ovdl.textFor(ovdl.commands[1]))

        // Truncated buffer must fail closed cleanly with null.
        assertNull(OrbitOvdlDecoder.decode(raw.copyOf(raw.size - 1)))
    }

    @Test
    fun colorPackingAndPaginationAnchorPreserveExactInvariants() {
        val argb = 0xCC1E293B.toInt()
        val rgba = OrbitFastJniBridge.argbToOvdlRgba(argb)
        assertEquals(0x1E293BCC, rgba)
        assertEquals(argb, OrbitFastJniBridge.ovdlRgbaToArgb(rgba))

        assertEquals(54, OrbitStagePaginationAnchor.computeAdjustedAnchorIndex(4, 50))
        assertEquals(0, OrbitStagePaginationAnchor.computeAdjustedAnchorIndex(-1, 50))
    }
}
