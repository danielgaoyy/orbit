package dev.orbit.android.ui.sheets

import android.content.Context
import android.graphics.Rect
import android.text.InputType
import android.view.KeyEvent
import android.view.View
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputMethodManager
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Modifier
import androidx.compose.ui.viewinterop.AndroidView

/**
 * Pure VT100 / ANSI control-sequence encoder for Orbit Android raw PTY sessions.
 * Decoupled from Android views so every key chord can be verified in JVM unit tests.
 */
object OrbitVt100Encoder {
    private const val ESC_BYTE: Byte = 0x1B
    private const val BS_BYTE: Byte = 0x08
    private const val DEL_BYTE: Byte = 0x7F
    internal const val MAX_IME_DELETE_LENGTH: Int = 256
    internal const val FORWARD_DEL_SEQUENCE: String = "\u001B[3~"

    fun controlByteFor(ch: Char): Byte? {
        val upper = ch.uppercaseChar()
        if (upper in 'A'..'Z') {
            return (upper.code - 64).toByte()
        }
        return when (ch) {
            ' ', '@' -> 0x00
            '[' -> 0x1B
            '\\' -> 0x1C
            ']' -> 0x1D
            '^' -> 0x1E
            '_', '/' -> 0x1F
            '?' -> DEL_BYTE
            else -> null
        }
    }

    private fun encodeCsiArrow(finalChar: Char, ctrlActive: Boolean, altActive: Boolean): ByteArray {
        val mod = 1 + (if (altActive) 2 else 0) + (if (ctrlActive) 4 else 0)
        val seq = if (mod > 1) "\u001B[1;${mod}$finalChar" else "\u001B[$finalChar"
        return seq.toByteArray(Charsets.UTF_8)
    }

    private fun encodeCsiTilde(code: Int, ctrlActive: Boolean, altActive: Boolean): ByteArray {
        val mod = 1 + (if (altActive) 2 else 0) + (if (ctrlActive) 4 else 0)
        val seq = if (mod > 1) "\u001B[$code;${mod}~" else "\u001B[$code~"
        return seq.toByteArray(Charsets.UTF_8)
    }

    internal fun encodeBackspace(
        ctrlActive: Boolean = false,
        altActive: Boolean = false,
    ): ByteArray {
        val base = if (ctrlActive) BS_BYTE else DEL_BYTE
        return if (altActive) byteArrayOf(ESC_BYTE, base) else byteArrayOf(base)
    }

    fun encodeDeveloperKey(
        sequence: String,
        ctrlLatched: Boolean = false,
        altLatched: Boolean = false,
    ): ByteArray {
        if (sequence.isEmpty()) return ByteArray(0)
        if (!ctrlLatched && !altLatched) return sequence.toByteArray(Charsets.UTF_8)

        // xterm CSI arrow sequences (\u001B[A..D)
        if (sequence.length == 3 && sequence[0] == '\u001B' && sequence[1] == '[' && sequence[2] in 'A'..'D') {
            return encodeCsiArrow(sequence[2], ctrlLatched, altLatched)
        }

        if (sequence.length == 1) {
            val ch = sequence[0]
            if (ch.code == DEL_BYTE.toInt()) {
                return encodeBackspace(ctrlActive = ctrlLatched, altActive = altLatched)
            }
            if (ch.code < 0x20) {
                // Control character (ESC, TAB, ^C, ^D, ^L, ^Z): Alt prefixes ESC except on ESC itself
                return if (altLatched && ch != '\u001B') {
                    byteArrayOf(ESC_BYTE, ch.code.toByte())
                } else {
                    byteArrayOf(ch.code.toByte())
                }
            }
            return encodeCommittedText(sequence, ctrlLatched = ctrlLatched, altLatched = altLatched)
        }

        return if (altLatched && !sequence.startsWith("\u001B")) {
            byteArrayOf(ESC_BYTE) + sequence.toByteArray(Charsets.UTF_8)
        } else {
            sequence.toByteArray(Charsets.UTF_8)
        }
    }

    fun encodeCommittedText(
        input: CharSequence,
        ctrlLatched: Boolean = false,
        altLatched: Boolean = false,
    ): ByteArray {
        if (input.isEmpty()) return ByteArray(0)
        if (input.length == 1 && (ctrlLatched || altLatched)) {
            val single = if (input[0] == '\n') '\r' else input[0]
            if (ctrlLatched) {
                controlByteFor(single)?.let { ctrl ->
                    return if (altLatched) byteArrayOf(ESC_BYTE, ctrl) else byteArrayOf(ctrl)
                }
            }
            if (altLatched) {
                val utf8 = single.toString().toByteArray(Charsets.UTF_8)
                return byteArrayOf(ESC_BYTE) + utf8
            }
        }
        val normalized = input.toString().replace("\r\n", "\r").replace("\n", "\r")
        return normalized.toByteArray(Charsets.UTF_8)
    }

    fun encodeHardwareKey(
        keyCode: Int,
        unicodeCodePoint: Int = 0,
        ctrlActive: Boolean = false,
        altActive: Boolean = false,
    ): ByteArray? = when (keyCode) {
        KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_NUMPAD_ENTER -> {
            if (altActive) byteArrayOf(ESC_BYTE, '\r'.code.toByte()) else byteArrayOf('\r'.code.toByte())
        }
        KeyEvent.KEYCODE_DEL -> encodeBackspace(ctrlActive = ctrlActive, altActive = altActive)
        KeyEvent.KEYCODE_FORWARD_DEL -> encodeCsiTilde(3, ctrlActive, altActive)
        KeyEvent.KEYCODE_TAB -> {
            if (altActive) byteArrayOf(ESC_BYTE, '\t'.code.toByte()) else byteArrayOf('\t'.code.toByte())
        }
        KeyEvent.KEYCODE_ESCAPE -> byteArrayOf(ESC_BYTE)
        KeyEvent.KEYCODE_DPAD_UP -> encodeCsiArrow('A', ctrlActive, altActive)
        KeyEvent.KEYCODE_DPAD_DOWN -> encodeCsiArrow('B', ctrlActive, altActive)
        KeyEvent.KEYCODE_DPAD_RIGHT -> encodeCsiArrow('C', ctrlActive, altActive)
        KeyEvent.KEYCODE_DPAD_LEFT -> encodeCsiArrow('D', ctrlActive, altActive)
        KeyEvent.KEYCODE_MOVE_HOME -> encodeCsiArrow('H', ctrlActive, altActive)
        KeyEvent.KEYCODE_MOVE_END -> encodeCsiArrow('F', ctrlActive, altActive)
        KeyEvent.KEYCODE_PAGE_UP -> encodeCsiTilde(5, ctrlActive, altActive)
        KeyEvent.KEYCODE_PAGE_DOWN -> encodeCsiTilde(6, ctrlActive, altActive)
        else -> encodePrintableOrChord(keyCode, unicodeCodePoint, ctrlActive, altActive)
    }

    private fun encodePrintableOrChord(
        keyCode: Int,
        unicodeCodePoint: Int,
        ctrlActive: Boolean,
        altActive: Boolean,
    ): ByteArray? {
        if (ctrlActive) {
            val baseChar = if (unicodeCodePoint in 32..126) {
                unicodeCodePoint.toChar()
            } else {
                keyCodeToAsciiChar(keyCode)
            }
            val ctrl = baseChar?.let(::controlByteFor) ?: return null
            return if (altActive) byteArrayOf(ESC_BYTE, ctrl) else byteArrayOf(ctrl)
        }
        if (unicodeCodePoint > 0) {
            val text = String(Character.toChars(unicodeCodePoint))
            return encodeCommittedText(text, ctrlLatched = false, altLatched = altActive)
        }
        return null
    }

    private fun keyCodeToAsciiChar(keyCode: Int): Char? {
        if (keyCode in KeyEvent.KEYCODE_A..KeyEvent.KEYCODE_Z) {
            return ('A'.code + (keyCode - KeyEvent.KEYCODE_A)).toChar()
        }
        return when (keyCode) {
            KeyEvent.KEYCODE_SPACE -> ' '
            KeyEvent.KEYCODE_LEFT_BRACKET -> '['
            KeyEvent.KEYCODE_BACKSLASH -> '\\'
            KeyEvent.KEYCODE_RIGHT_BRACKET -> ']'
            else -> null
        }
    }
}

/**
 * Custom Android [View] bridging IME text commits and physical key events directly to Orbit's
 * remote shim PTY (`sendTerminalBytes`) with zero line buffering.
 */
class OrbitRawTerminalView(context: Context) : View(context) {
    var ctrlLatched: Boolean = false
    var altLatched: Boolean = false
    var onBytesReady: ((ByteArray) -> Unit)? = null
    var onClearLatchedModifiers: (() -> Unit)? = null

    private var pendingShowImeRunnable: Runnable? = null
    private var activeFlushComposing: ((applyLatchedModifiers: Boolean) -> Unit)? = null

    init {
        isFocusable = true
        isFocusableInTouchMode = true
        isClickable = true
    }

    override fun onCheckIsTextEditor(): Boolean = true

    override fun onCreateInputConnection(outAttrs: EditorInfo): InputConnection {
        outAttrs.inputType = InputType.TYPE_CLASS_TEXT or
            InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
        outAttrs.imeOptions = EditorInfo.IME_FLAG_NO_FULLSCREEN or
            EditorInfo.IME_FLAG_NO_EXTRACT_UI or
            EditorInfo.IME_ACTION_NONE

        activeFlushComposing?.invoke(true)
        return object : BaseInputConnection(this, false) {
            private var composingBuffer: String = ""
            private val flusher: (Boolean) -> Unit = { applyLatched ->
                flushComposing(applyLatched)
            }

            private fun flushComposing(applyLatchedModifiers: Boolean) {
                val pending = composingBuffer
                if (pending.isEmpty()) return
                composingBuffer = ""
                if (applyLatchedModifiers) {
                    emitBytes(
                        OrbitVt100Encoder.encodeCommittedText(
                            input = pending,
                            ctrlLatched = ctrlLatched,
                            altLatched = altLatched,
                        ),
                    )
                } else {
                    val bytes = OrbitVt100Encoder.encodeCommittedText(
                        input = pending,
                        ctrlLatched = false,
                        altLatched = false,
                    )
                    if (bytes.isNotEmpty()) {
                        onBytesReady?.invoke(bytes)
                    }
                }
            }

            init {
                activeFlushComposing = flusher
            }

            override fun setComposingText(text: CharSequence?, newCursorPosition: Int): Boolean {
                composingBuffer = text?.toString().orEmpty()
                return true
            }

            override fun finishComposingText(): Boolean {
                flushComposing(applyLatchedModifiers = true)
                return true
            }

            override fun commitText(text: CharSequence?, newCursorPosition: Int): Boolean {
                composingBuffer = ""
                val content = text ?: return true
                if (content.isNotEmpty()) {
                    emitBytes(
                        OrbitVt100Encoder.encodeCommittedText(
                            input = content,
                            ctrlLatched = ctrlLatched,
                            altLatched = altLatched,
                        ),
                    )
                }
                return true
            }

            override fun deleteSurroundingText(beforeLength: Int, afterLength: Int): Boolean {
                val before = beforeLength.coerceIn(0, OrbitVt100Encoder.MAX_IME_DELETE_LENGTH)
                val after = afterLength.coerceIn(0, OrbitVt100Encoder.MAX_IME_DELETE_LENGTH)
                if (before > 0) {
                    flushComposing(applyLatchedModifiers = false)
                    val first = OrbitVt100Encoder.encodeBackspace(
                        ctrlActive = ctrlLatched,
                        altActive = altLatched,
                    )
                    val payload = if (before == 1) {
                        first
                    } else {
                        first + ByteArray(before - 1) { 0x7F }
                    }
                    emitBytes(payload)
                }
                if (after > 0) {
                    flushComposing(applyLatchedModifiers = false)
                    val first = OrbitVt100Encoder.encodeHardwareKey(
                        keyCode = KeyEvent.KEYCODE_FORWARD_DEL,
                        ctrlActive = ctrlLatched,
                        altActive = altLatched,
                    ) ?: OrbitVt100Encoder.FORWARD_DEL_SEQUENCE.toByteArray(Charsets.UTF_8)
                    val payload = if (after == 1) {
                        first
                    } else {
                        first + OrbitVt100Encoder.FORWARD_DEL_SEQUENCE
                            .repeat(after - 1)
                            .toByteArray(Charsets.UTF_8)
                    }
                    emitBytes(payload)
                }
                return true
            }

            override fun deleteSurroundingTextInCodePoints(beforeLength: Int, afterLength: Int): Boolean =
                deleteSurroundingText(beforeLength, afterLength)

            override fun sendKeyEvent(event: KeyEvent): Boolean {
                if (event.action == KeyEvent.ACTION_DOWN) {
                    return dispatchKeyDown(event)
                }
                return super.sendKeyEvent(event)
            }

            override fun closeConnection() {
                flushComposing(applyLatchedModifiers = true)
                if (activeFlushComposing === flusher) {
                    activeFlushComposing = null
                }
                super.closeConnection()
            }
        }
    }

    override fun onKeyDown(keyCode: Int, event: KeyEvent): Boolean {
        if (dispatchKeyDown(event)) return true
        return super.onKeyDown(keyCode, event)
    }

    override fun onFocusChanged(gainFocus: Boolean, direction: Int, previouslyFocusedRect: Rect?) {
        super.onFocusChanged(gainFocus, direction, previouslyFocusedRect)
        if (!gainFocus) {
            clearPendingFocus()
            activeFlushComposing?.invoke(true)
        }
    }

    override fun onDetachedFromWindow() {
        clearPendingFocus()
        activeFlushComposing = null
        super.onDetachedFromWindow()
    }

    private fun dispatchKeyDown(event: KeyEvent): Boolean {
        val encoded = OrbitVt100Encoder.encodeHardwareKey(
            keyCode = event.keyCode,
            unicodeCodePoint = event.unicodeChar,
            ctrlActive = event.isCtrlPressed || ctrlLatched,
            altActive = event.isAltPressed || altLatched,
        ) ?: return false
        activeFlushComposing?.invoke(false)
        emitBytes(encoded)
        return true
    }

    private fun emitBytes(bytes: ByteArray) {
        if (bytes.isEmpty()) return
        onBytesReady?.invoke(bytes)
        if (ctrlLatched || altLatched) {
            ctrlLatched = false
            altLatched = false
            onClearLatchedModifiers?.invoke()
        }
    }

    fun focusAndShowIme() {
        requestFocus()
        clearPendingFocus()
        val runnable = Runnable {
            pendingShowImeRunnable = null
            if (isAttachedToWindow && hasFocus()) {
                val imm = context.getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
                imm?.showSoftInput(this, InputMethodManager.SHOW_IMPLICIT)
            }
        }
        pendingShowImeRunnable = runnable
        post(runnable)
    }

    fun clearPendingFocus() {
        pendingShowImeRunnable?.let(::removeCallbacks)
        pendingShowImeRunnable = null
    }
}

@Composable
fun RawTerminalInputBridge(
    focusTrigger: Int,
    ctrlLatched: Boolean,
    altLatched: Boolean,
    onSendBytes: (ByteArray) -> Unit,
    onModifiersCleared: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val viewRef = remember { arrayOfNulls<OrbitRawTerminalView>(1) }
    val latestOnSendBytes by rememberUpdatedState(onSendBytes)
    val latestOnModifiersCleared by rememberUpdatedState(onModifiersCleared)
    val stableSendBytes = remember { { bytes: ByteArray -> latestOnSendBytes(bytes) } }
    val stableModifiersCleared = remember { { latestOnModifiersCleared() } }

    LaunchedEffect(focusTrigger) {
        if (focusTrigger > 0) {
            viewRef[0]?.focusAndShowIme()
        }
    }

    DisposableEffect(Unit) {
        onDispose {
            viewRef[0]?.let { view ->
                view.clearPendingFocus()
                view.onBytesReady = null
                view.onClearLatchedModifiers = null
            }
            viewRef[0] = null
        }
    }

    AndroidView(
        modifier = modifier,
        factory = { ctx ->
            OrbitRawTerminalView(ctx).apply {
                this.ctrlLatched = ctrlLatched
                this.altLatched = altLatched
                this.onBytesReady = stableSendBytes
                this.onClearLatchedModifiers = stableModifiersCleared
                viewRef[0] = this
            }
        },
        update = { view ->
            view.ctrlLatched = ctrlLatched
            view.altLatched = altLatched
            view.onBytesReady = stableSendBytes
            view.onClearLatchedModifiers = stableModifiersCleared
            viewRef[0] = view
        },
        onRelease = { view ->
            view.clearPendingFocus()
            view.onBytesReady = null
            view.onClearLatchedModifiers = null
            if (viewRef[0] === view) {
                viewRef[0] = null
            }
        },
    )
}
