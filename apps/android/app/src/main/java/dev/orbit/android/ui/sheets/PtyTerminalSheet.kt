package dev.orbit.android.ui.sheets

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.res.Configuration
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitScopedOutcome
import dev.orbit.android.store.fetchTerminalScreenDelta
import dev.orbit.android.store.runScopedCoreRpc
import dev.orbit.android.store.startTerminalInSlot
import dev.orbit.android.ui.theme.GraphiteDarkOrbitColors
import dev.orbit.android.ui.theme.OrbitColors
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.parseHexColor
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import uniffi.orbit_ffi_uniffi.FfiTerminalRow
import uniffi.orbit_ffi_uniffi.FfiTerminalScreen
import uniffi.orbit_ffi_uniffi.FfiTerminalScreenDelta
import uniffi.orbit_ffi_uniffi.FfiTerminalSummary

private val TERMINAL_SLOTS: List<UByte> = listOf(1u, 2u, 3u, 4u)
private val EMPTY_TERMINAL_ROW_TEXT = AnnotatedString("")
private const val MAX_CURSOR_PAD_COLS = 240
private const val RESIZE_DEBOUNCE_MS = 150L
private const val ACTIVE_DELTA_WAIT_MS = 250L
private const val INITIAL_IDLE_DELTA_WAIT_MS = 300L
private const val MAX_IDLE_DELTA_WAIT_MS = 2000L
private const val INITIAL_ERROR_BACKOFF_MS = 500L
private const val MAX_ERROR_BACKOFF_MS = 4000L

@Immutable
private data class DevKeySpec(
    val label: String,
    val sequence: String? = null,
    val isStickyCtrl: Boolean = false,
    val isStickyAlt: Boolean = false,
    val accessibilityLabel: String? = null,
)

private val DeveloperKeys = listOf(
    DevKeySpec("ESC", "\u001B", accessibilityLabel = "Escape"),
    DevKeySpec("TAB", "\t", accessibilityLabel = "Tab"),
    DevKeySpec("CTRL", isStickyCtrl = true, accessibilityLabel = "Control modifier"),
    DevKeySpec("ALT", isStickyAlt = true, accessibilityLabel = "Alt modifier"),
    DevKeySpec("^C", "\u0003", accessibilityLabel = "Control C"),
    DevKeySpec("^D", "\u0004", accessibilityLabel = "Control D"),
    DevKeySpec("^Z", "\u001A", accessibilityLabel = "Control Z"),
    DevKeySpec("^L", "\u000C", accessibilityLabel = "Control L"),
    DevKeySpec("⌫", "\u007F", accessibilityLabel = "Backspace"),
    DevKeySpec("↑", "\u001B[A", accessibilityLabel = "Up arrow"),
    DevKeySpec("↓", "\u001B[B", accessibilityLabel = "Down arrow"),
    DevKeySpec("←", "\u001B[D", accessibilityLabel = "Left arrow"),
    DevKeySpec("→", "\u001B[C", accessibilityLabel = "Right arrow"),
    DevKeySpec("|", "|", accessibilityLabel = "Pipe"),
    DevKeySpec("/", "/", accessibilityLabel = "Slash"),
    DevKeySpec("-", "-", accessibilityLabel = "Hyphen"),
    DevKeySpec("~", "~", accessibilityLabel = "Tilde"),
)

/**
 * Semantic always-dark terminal canvas palette derived strictly from [OrbitColors] and
 * [GraphiteDarkOrbitColors] (zero raw hex literals) so cursor and in-canvas pills retain
 * high contrast in both Light and Dark app themes (`A23-01`).
 */
@Immutable
private data class TerminalCanvasPalette(
    val bg: Color,
    val fg: Color,
    val scrollbackFg: Color,
    val muted: Color,
    val cursorBg: Color,
    val cursorFg: Color,
    val overlayBg: Color,
    val overlayFg: Color,
    val border: Color,
) {
    fun matchesRenderColors(other: TerminalCanvasPalette?): Boolean =
        other != null &&
            bg == other.bg &&
            fg == other.fg &&
            cursorBg == other.cursorBg &&
            cursorFg == other.cursorFg
}

private fun resolveTerminalCanvasPalette(colors: OrbitColors): TerminalCanvasPalette {
    val darkTokens = if (colors.isDark) colors else GraphiteDarkOrbitColors
    return TerminalCanvasPalette(
        bg = darkTokens.code,
        fg = darkTokens.fgPrimary,
        scrollbackFg = darkTokens.fgSecondary,
        muted = darkTokens.fgMuted,
        cursorBg = darkTokens.primary,
        cursorFg = darkTokens.onPrimary,
        overlayBg = darkTokens.primary,
        overlayFg = darkTokens.onPrimary,
        border = if (colors.isDark) colors.hairline else colors.borderDefault,
    )
}

@Immutable
private data class CachedTerminalRow(
    val rowIndex: Int,
    val text: AnnotatedString,
)

@Immutable
private data class TerminalChipDisplay(
    val terminalId: String,
    val label: String,
    val index: Int,
)

private object AnsiHexColorCache {
    private const val MAX_ENTRIES = 256
    private val cache = object : LinkedHashMap<String, Color>(64, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Color>?): Boolean =
            size > MAX_ENTRIES
    }

    @Synchronized
    fun resolve(hex: String?, fallback: Color): Color {
        if (hex.isNullOrBlank()) return fallback
        val cached = cache[hex]
        if (cached != null) {
            return if (cached == Color.Unspecified) fallback else cached
        }
        val parsed = parseHexColor(hex, Color.Unspecified)
        cache[hex] = parsed
        return if (parsed == Color.Unspecified) fallback else parsed
    }
}

private data class TerminalSlotViewState(
    val screen: FfiTerminalScreen? = null,
    val renderedRows: List<CachedTerminalRow> = emptyList(),
    val renderedPalette: TerminalCanvasPalette? = null,
    val revision: ULong = 0uL,
    val attachedTerminalId: String? = null,
    val lineDraft: String = "",
    val rawMode: Boolean = true,
    val stickyCtrl: Boolean = false,
    val stickyAlt: Boolean = false,
)

private data class TerminalDeltaApplyResult(
    val screen: FfiTerminalScreen,
    val renderedRows: List<CachedTerminalRow>,
    val revision: ULong,
    val changed: Boolean,
)

private fun renderAllTerminalRows(
    screen: FfiTerminalScreen,
    palette: TerminalCanvasPalette,
): List<CachedTerminalRow> {
    val cursorRow = screen.cursorRow
    val cursorColVal = screen.cursorCol.toInt()
    return List(screen.rowsData.size) { idx ->
        val row = screen.rowsData[idx]
        val rowCursorCol = if (row.rowIndex == cursorRow) cursorColVal else -1
        CachedTerminalRow(
            rowIndex = row.rowIndex.toInt(),
            text = buildTerminalRowString(row = row, palette = palette, cursorCol = rowCursorCol),
        )
    }
}

/**
 * Applies a dirty-row `FfiTerminalScreenDelta` onto the previous `FfiTerminalScreen` (`H-42`)
 * and incrementally rebuilds `@Immutable` [CachedTerminalRow] `AnnotatedString`s strictly for
 * changed or cursor-affected rows (`A23-03`). Safe to call off the main thread.
 */
private fun applyTerminalScreenDeltaAndRender(
    prev: FfiTerminalScreen?,
    prevRevision: ULong,
    prevRendered: List<CachedTerminalRow>,
    prevPalette: TerminalCanvasPalette?,
    delta: FfiTerminalScreenDelta,
    palette: TerminalCanvasPalette,
): TerminalDeltaApplyResult {
    val rowCount = delta.rows.toInt().coerceAtLeast(0)
    val dimsMatch = prev != null &&
        prev.cols == delta.cols &&
        prev.rows == delta.rows &&
        prev.rowsData.size == rowCount
    val canReuseRendered = dimsMatch &&
        prevRendered.size == rowCount &&
        palette.matchesRenderColors(prevPalette)

    if (delta.reset || prev == null || !dimsMatch) {
        val nextRows = MutableList(rowCount) { idx ->
            FfiTerminalRow(rowIndex = idx.toUShort(), spans = emptyList())
        }
        for (ch in delta.changedRows) {
            val idx = ch.rowIndex.toInt()
            if (idx in 0 until nextRows.size) {
                nextRows[idx] = ch
            }
        }
        val nextScreen = FfiTerminalScreen(
            cols = delta.cols,
            rows = delta.rows,
            cursorRow = delta.cursorRow,
            cursorCol = delta.cursorCol,
            rowsData = nextRows,
            scrollbackLines = delta.scrollbackLines ?: emptyList(),
        )
        return TerminalDeltaApplyResult(
            screen = nextScreen,
            renderedRows = renderAllTerminalRows(nextScreen, palette),
            revision = delta.revision,
            changed = true,
        )
    }

    val prevNonNull = prev
    val cursorMoved = prevNonNull.cursorRow != delta.cursorRow || prevNonNull.cursorCol != delta.cursorCol
    val scrollbackUpdated = delta.scrollbackLines != null

    if (delta.changedRows.isEmpty()) {
        if (delta.revision == prevRevision && !cursorMoved && !scrollbackUpdated && canReuseRendered) {
            return TerminalDeltaApplyResult(
                screen = prevNonNull,
                renderedRows = prevRendered,
                revision = prevRevision,
                changed = false,
            )
        }
        val updatedScreen = if (!cursorMoved && !scrollbackUpdated) {
            prevNonNull
        } else {
            prevNonNull.copy(
                cursorRow = delta.cursorRow,
                cursorCol = delta.cursorCol,
                scrollbackLines = delta.scrollbackLines ?: prevNonNull.scrollbackLines,
            )
        }
        val nextRendered = if (!canReuseRendered) {
            renderAllTerminalRows(updatedScreen, palette)
        } else if (!cursorMoved) {
            prevRendered
        } else {
            val patchedRendered = prevRendered.toMutableList()
            val oldCursorIdx = prevNonNull.cursorRow.toInt()
            val newCursorIdx = delta.cursorRow.toInt()
            if (oldCursorIdx in 0 until updatedScreen.rowsData.size) {
                val r = updatedScreen.rowsData[oldCursorIdx]
                patchedRendered[oldCursorIdx] = CachedTerminalRow(
                    rowIndex = r.rowIndex.toInt(),
                    text = buildTerminalRowString(
                        row = r,
                        palette = palette,
                        cursorCol = if (r.rowIndex == delta.cursorRow) delta.cursorCol.toInt() else -1,
                    ),
                )
            }
            if (newCursorIdx != oldCursorIdx && newCursorIdx in 0 until updatedScreen.rowsData.size) {
                val r = updatedScreen.rowsData[newCursorIdx]
                patchedRendered[newCursorIdx] = CachedTerminalRow(
                    rowIndex = r.rowIndex.toInt(),
                    text = buildTerminalRowString(
                        row = r,
                        palette = palette,
                        cursorCol = delta.cursorCol.toInt(),
                    ),
                )
            }
            patchedRendered
        }
        return TerminalDeltaApplyResult(
            screen = updatedScreen,
            renderedRows = nextRendered,
            revision = delta.revision,
            changed = cursorMoved || scrollbackUpdated || !canReuseRendered,
        )
    }

    val patchedRows = prevNonNull.rowsData.toMutableList()
    var updatedCount = 0
    for (ch in delta.changedRows) {
        val idx = ch.rowIndex.toInt()
        if (idx in 0 until patchedRows.size) {
            patchedRows[idx] = ch
            updatedCount += 1
        }
    }
    val nextScreen = FfiTerminalScreen(
        cols = delta.cols,
        rows = delta.rows,
        cursorRow = delta.cursorRow,
        cursorCol = delta.cursorCol,
        rowsData = patchedRows,
        scrollbackLines = delta.scrollbackLines ?: prevNonNull.scrollbackLines,
    )
    val nextRendered = if (!canReuseRendered) {
        renderAllTerminalRows(nextScreen, palette)
    } else {
        val patchedRendered = prevRendered.toMutableList()
        val dirtyIndices = HashSet<Int>(delta.changedRows.size + 2)
        for (ch in delta.changedRows) {
            val idx = ch.rowIndex.toInt()
            if (idx in 0 until patchedRows.size) dirtyIndices.add(idx)
        }
        if (cursorMoved) {
            val oldCursorIdx = prevNonNull.cursorRow.toInt()
            val newCursorIdx = delta.cursorRow.toInt()
            if (oldCursorIdx in 0 until patchedRows.size) dirtyIndices.add(oldCursorIdx)
            if (newCursorIdx in 0 until patchedRows.size) dirtyIndices.add(newCursorIdx)
        }
        val cursorRowUShort = delta.cursorRow
        val cursorColInt = delta.cursorCol.toInt()
        for (idx in dirtyIndices) {
            val row = patchedRows[idx]
            patchedRendered[idx] = CachedTerminalRow(
                rowIndex = row.rowIndex.toInt(),
                text = buildTerminalRowString(
                    row = row,
                    palette = palette,
                    cursorCol = if (row.rowIndex == cursorRowUShort) cursorColInt else -1,
                ),
            )
        }
        patchedRendered
    }
    return TerminalDeltaApplyResult(
        screen = nextScreen,
        renderedRows = nextRendered,
        revision = delta.revision,
        changed = updatedCount > 0 || cursorMoved || scrollbackUpdated || !canReuseRendered,
    )
}

private fun buildTerminalSnapshotText(screen: FfiTerminalScreen?): String {
    if (screen == null) return ""
    val sbLines = screen.scrollbackLines
    val activeLines = screen.rowsData
        .map { row -> row.spans.joinToString("") { it.text }.trimEnd() }
        .dropLastWhile { it.isBlank() }
    return (sbLines + activeLines).joinToString("\n")
}

private fun formatPtyChipLabel(term: FfiTerminalSummary, index: Int): String {
    val cleanTitle = term.title.trim()
    val dirName = OrbitFormatters.shortPath(term.cwd)
    return if (cleanTitle.isNotEmpty() && !cleanTitle.equals("orbit pty", ignoreCase = true)) {
        "#${index + 1} · $cleanTitle"
    } else if (dirName.isNotEmpty()) {
        "#${index + 1} · $dirName"
    } else {
        "PTY #${index + 1}"
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun PtyTerminalSheet(
    cwd: String,
    terminals: List<FfiTerminalSummary>,
    activeTerminalId: String?,
    screen: FfiTerminalScreen?,
    onEnsureStarted: () -> Unit,
    onSpawnTerminal: () -> Unit,
    onAttachTerminal: (String) -> Unit,
    onKillTerminal: (String) -> Unit,
    onViewportMeasured: (cols: Int, rows: Int) -> Unit,
    onSendKeys: (String) -> Unit,
    onSendBytes: (ByteArray) -> Unit,
    initialLine: String,
    inlineDeck: Boolean,
    onCopiedOutput: () -> Unit,
    onQuoteTerminal: () -> Unit,
    onDismiss: () -> Unit,
    store: OrbitAndroidStore? = null,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val configuration = LocalConfiguration.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val haptics = rememberOrbitHaptics()
    val density = LocalDensity.current
    val textMeasurer = rememberTextMeasurer()
    val scope = rememberCoroutineScope()
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val resolvedStore = rememberAmbientOrbitStore(store)

    // Collect ONLY selectedHostId so unrelated timeline streaming updates never recompose the sheet (`A23-02`).
    val initialSelectedHostId = remember(resolvedStore) { resolvedStore?.state?.value?.selectedHostId }
    val activeHostId by remember(resolvedStore) {
        resolvedStore?.state?.map { it.selectedHostId }?.distinctUntilChanged()
            ?: flowOf(null)
    }.collectAsStateWithLifecycle(initialValue = initialSelectedHostId)

    val initialHostId = remember { activeHostId }
    val seededInitialLine = if (activeHostId == initialHostId) initialLine else ""

    val isCompactLandscape = configuration.orientation == Configuration.ORIENTATION_LANDSCAPE ||
        configuration.screenHeightDp < 480
    val useIconOnlyToolbarActions = isCompactLandscape ||
        configuration.screenWidthDp < 420 ||
        density.fontScale >= 1.3f

    val canvasPalette = remember(colors) { resolveTerminalCanvasPalette(colors) }
    val latestCanvasPalette by rememberUpdatedState(canvasPalette)
    val latestOnViewportMeasured by rememberUpdatedState(onViewportMeasured)

    // Host-scoped multi-slot state (`1..4`, matching Rust core 1-based slot clamping) (`H-42`, `A23-07`)
    var activeSlot by remember(activeHostId) { mutableStateOf<UByte>(1u) }
    val slotStates = remember(activeHostId) {
        mutableStateMapOf<UByte, TerminalSlotViewState>(
            1u.toUByte() to TerminalSlotViewState(
                screen = screen,
                renderedRows = screen?.let { renderAllTerminalRows(it, canvasPalette) }.orEmpty(),
                renderedPalette = screen?.let { canvasPalette },
                revision = 0uL,
                attachedTerminalId = activeTerminalId,
                lineDraft = seededInitialLine,
                rawMode = seededInitialLine.isBlank(),
            ),
        )
    }

    var stickyCtrl by remember(activeHostId) { mutableStateOf(false) }
    var stickyAlt by remember(activeHostId) { mutableStateOf(false) }
    // Preserves line-mode draft across Raw <-> Line toggles and slot switches, isolated per host (`H-42`, `A23-07`)
    var savedLineDraft by remember(activeHostId) { mutableStateOf(seededInitialLine) }
    var inputLine by remember(activeHostId) { mutableStateOf(seededInitialLine) }
    var raw by remember(activeHostId) { mutableStateOf(seededInitialLine.isBlank()) }
    var focusRequest by remember(activeHostId) { mutableIntStateOf(0) }
    var measuredCols by remember { mutableIntStateOf(80) }
    var measuredRows by remember { mutableIntStateOf(24) }
    var hasMeasuredViewport by remember { mutableStateOf(false) }
    var copiedFeedback by remember(activeHostId) { mutableStateOf(false) }
    var killConfirmTarget by remember(activeHostId) { mutableStateOf<Pair<FfiTerminalSummary, String>?>(null) }
    var panResetEpoch by remember(activeHostId) { mutableIntStateOf(0) }

    val activeSlotState = slotStates[activeSlot] ?: TerminalSlotViewState()
    val resolvedAttachedTerminalId = activeSlotState.attachedTerminalId
        ?: if (activeSlot == 1u.toUByte()) activeTerminalId else null

    val listState = rememberLazyListState()
    val terminalPanState = rememberOrbitSyncedHorizontalPanState(
        activeHostId,
        activeSlot,
        resolvedAttachedTerminalId,
        panResetEpoch,
    )

    val chipDisplays = remember(terminals) {
        terminals.mapIndexed { idx, term ->
            TerminalChipDisplay(
                terminalId = term.terminalId,
                label = formatPtyChipLabel(term, idx),
                index = idx,
            )
        }
    }

    // Host-scoped wakeup channel driven by store terminalScreen changes & local input/slot actions (`A23-02`)
    val deltaWakeSignal = remember(resolvedStore, activeHostId) {
        Channel<Unit>(Channel.CONFLATED)
    }

    LaunchedEffect(copiedFeedback) {
        if (copiedFeedback) {
            delay(1400L)
            copiedFeedback = false
        }
    }

    // Host-scoped sequential input queue across all slots 1..4 (preserves strict keystroke order & epoch safety)
    val scopedInputChannel = remember(resolvedStore, activeHostId) {
        Channel<Pair<UByte, ByteArray>>(Channel.UNLIMITED)
    }
    LaunchedEffect(resolvedStore, activeHostId, scopedInputChannel) {
        val activeStore = resolvedStore ?: return@LaunchedEffect
        val hid = activeHostId ?: return@LaunchedEffect
        try {
            for ((slot, payload) in scopedInputChannel) {
                val outcome = activeStore.runScopedCoreRpc(hostId = hid) { core, resolvedHid ->
                    core.sendTerminalBytes(resolvedHid, slot, payload)
                }
                if (outcome is OrbitScopedOutcome.Stale) break
                if (outcome is OrbitScopedOutcome.Success && slot == activeSlot) {
                    deltaWakeSignal.trySend(Unit)
                }
            }
        } finally {
            scopedInputChannel.close()
        }
    }

    fun saveCurrentSlotState() {
        val current = slotStates[activeSlot] ?: TerminalSlotViewState()
        slotStates[activeSlot] = current.copy(
            lineDraft = if (raw) savedLineDraft else inputLine,
            rawMode = raw,
            stickyCtrl = stickyCtrl,
            stickyAlt = stickyAlt,
        )
    }

    fun clearStickyModifiers() {
        if (stickyCtrl || stickyAlt) {
            stickyCtrl = false
            stickyAlt = false
            saveCurrentSlotState()
        }
    }

    fun switchToSlot(nextSlot: UByte) {
        if (nextSlot == activeSlot) return
        saveCurrentSlotState()
        activeSlot = nextSlot
        val restored = slotStates[nextSlot] ?: TerminalSlotViewState(rawMode = true)
        savedLineDraft = restored.lineDraft
        inputLine = if (restored.rawMode) "" else restored.lineDraft
        raw = restored.rawMode
        stickyCtrl = restored.stickyCtrl
        stickyAlt = restored.stickyAlt
        haptics.perform(OrbitHapticTier.SELECTION)
    }

    // Ensure initial terminal started on slot 1
    LaunchedEffect(cwd) {
        onEnsureStarted()
    }

    // Debounced viewport resize RPC: prevents SIGWINCH storms during IME animations and syncs slot switches (`A23-04`)
    LaunchedEffect(resolvedStore, activeHostId, activeSlot, hasMeasuredViewport, measuredCols, measuredRows) {
        if (!hasMeasuredViewport) return@LaunchedEffect
        delay(RESIZE_DEBOUNCE_MS)
        val cols = measuredCols.coerceIn(24, 240)
        val rows = measuredRows.coerceIn(6, 120)
        val activeStore = resolvedStore
        val hid = activeHostId
        if (activeStore != null && hid != null && activeSlot != 1u.toUByte()) {
            val outcome = activeStore.runScopedCoreRpc(hostId = hid) { core, resolvedHid ->
                core.resizeTerminalSlot(resolvedHid, activeSlot, cols.toUShort(), rows.toUShort())
            }
            if (outcome is OrbitScopedOutcome.Success) {
                deltaWakeSignal.trySend(Unit)
            }
        } else {
            latestOnViewportMeasured(cols, rows)
            deltaWakeSignal.trySend(Unit)
        }
    }

    // Lifecycle-gated dirty-row incremental delta loop with push wakeups & adaptive backoff (`H-42`, `A23-02`, `A23-03`)
    LaunchedEffect(resolvedStore, activeHostId, activeSlot, lifecycleOwner, deltaWakeSignal) {
        val activeStore = resolvedStore ?: return@LaunchedEffect
        val hid = activeHostId ?: return@LaunchedEffect
        lifecycleOwner.repeatOnLifecycle(Lifecycle.State.STARTED) {
            while (deltaWakeSignal.tryReceive().isSuccess) {
                // Drain stale wake tokens from a prior slot before running the immediate fetch.
            }
            val pushWatcher = launch {
                activeStore.state
                    .map { it.terminalScreen }
                    .distinctUntilChanged()
                    .drop(1)
                    .collect {
                        deltaWakeSignal.trySend(Unit)
                    }
            }
            try {
                var idleWaitMs = INITIAL_IDLE_DELTA_WAIT_MS
                var errorBackoffMs = INITIAL_ERROR_BACKOFF_MS
                while (isActive) {
                    val curSlotState = slotStates[activeSlot] ?: TerminalSlotViewState()
                    val outcome = activeStore.fetchTerminalScreenDelta(
                        hostId = hid,
                        slot = activeSlot,
                        sinceRevision = curSlotState.revision,
                    )
                    val waitMs = when (outcome) {
                        is OrbitScopedOutcome.Stale -> break
                        is OrbitScopedOutcome.Failure -> {
                            val delayNow = errorBackoffMs
                            errorBackoffMs = (errorBackoffMs * 2L).coerceAtMost(MAX_ERROR_BACKOFF_MS)
                            delayNow
                        }
                        is OrbitScopedOutcome.Success -> {
                            errorBackoffMs = INITIAL_ERROR_BACKOFF_MS
                            val delta = outcome.value
                            if (delta != null) {
                                val baseState = slotStates[activeSlot] ?: TerminalSlotViewState()
                                val palette = latestCanvasPalette
                                val applied = withContext(Dispatchers.Default) {
                                    applyTerminalScreenDeltaAndRender(
                                        prev = baseState.screen,
                                        prevRevision = baseState.revision,
                                        prevRendered = baseState.renderedRows,
                                        prevPalette = baseState.renderedPalette,
                                        delta = delta,
                                        palette = palette,
                                    )
                                }
                                val latestState = slotStates[activeSlot] ?: TerminalSlotViewState()
                                val slotResetDuringRender = latestState.revision != baseState.revision ||
                                    latestState.attachedTerminalId != baseState.attachedTerminalId
                                if (slotResetDuringRender) {
                                    idleWaitMs = INITIAL_IDLE_DELTA_WAIT_MS
                                    deltaWakeSignal.trySend(Unit)
                                    ACTIVE_DELTA_WAIT_MS
                                } else if (applied.changed || latestState.screen == null) {
                                    slotStates[activeSlot] = latestState.copy(
                                        screen = applied.screen,
                                        renderedRows = applied.renderedRows,
                                        renderedPalette = palette,
                                        revision = applied.revision,
                                    )
                                    idleWaitMs = INITIAL_IDLE_DELTA_WAIT_MS
                                    ACTIVE_DELTA_WAIT_MS
                                } else {
                                    val delayNow = idleWaitMs
                                    idleWaitMs = (idleWaitMs * 2L).coerceAtMost(MAX_IDLE_DELTA_WAIT_MS)
                                    delayNow
                                }
                            } else {
                                val delayNow = idleWaitMs
                                idleWaitMs = (idleWaitMs * 2L).coerceAtMost(MAX_IDLE_DELTA_WAIT_MS)
                                delayNow
                            }
                        }
                    }
                    withTimeoutOrNull(waitMs) {
                        deltaWakeSignal.receive()
                    }
                }
            } finally {
                pushWatcher.cancel()
            }
        }
    }

    // Effective screen & cached immutable rows for active slot (falls back cleanly to `screen` prop on slot 1)
    val slotScreen = activeSlotState.screen
    val fallbackScreen = if (slotScreen == null && activeSlot == 1u.toUByte()) screen else null
    val effectiveScreen: FfiTerminalScreen? = slotScreen ?: fallbackScreen

    val fallbackRenderedRows = remember(fallbackScreen, canvasPalette) {
        fallbackScreen?.let { renderAllTerminalRows(it, canvasPalette) }.orEmpty()
    }
    val renderedViewportRows = remember(
        slotScreen,
        activeSlotState.renderedRows,
        activeSlotState.renderedPalette,
        fallbackRenderedRows,
        canvasPalette,
    ) {
        if (slotScreen != null) {
            if (activeSlotState.renderedRows.size == slotScreen.rowsData.size &&
                canvasPalette.matchesRenderColors(activeSlotState.renderedPalette)
            ) {
                activeSlotState.renderedRows
            } else {
                renderAllTerminalRows(slotScreen, canvasPalette)
            }
        } else {
            fallbackRenderedRows
        }
    }

    val scrollbackLines = effectiveScreen?.scrollbackLines.orEmpty()
    val totalRowCount = scrollbackLines.size + renderedViewportRows.size

    val isScrolledUp by remember {
        derivedStateOf {
            val layout = listState.layoutInfo
            val total = layout.totalItemsCount
            val lastVisible = layout.visibleItemsInfo.lastOrNull()?.index ?: 0
            total > 0 && lastVisible < total - 3
        }
    }

    // Auto-scroll to bottom on new output unless user scrolled up into scrollback
    val activeRevision = activeSlotState.revision
    LaunchedEffect(activeSlot, totalRowCount, activeRevision) {
        if (totalRowCount > 0 && !isScrolledUp) {
            listState.scrollToItem(totalRowCount - 1)
        }
    }

    fun dispatchSlotBytes(bytes: ByteArray) {
        if (bytes.isEmpty()) return
        val activeStore = resolvedStore
        val hid = activeHostId
        if (activeStore != null && hid != null) {
            scopedInputChannel.trySend(activeSlot to bytes)
        } else {
            onSendBytes(bytes)
        }
    }

    fun dispatchSlotKeys(keys: String) {
        if (keys.isEmpty()) return
        if (resolvedStore != null && activeHostId != null) {
            dispatchSlotBytes(keys.toByteArray(Charsets.UTF_8))
        } else {
            onSendKeys(keys)
        }
    }

    fun spawnInActiveSlot() {
        haptics.perform(OrbitHapticTier.ACTION)
        panResetEpoch += 1
        val activeStore = resolvedStore
        val hid = activeHostId
        if (activeStore != null && hid != null) {
            val cols = measuredCols.coerceIn(24, 240).toUShort()
            val rows = measuredRows.coerceIn(6, 120).toUShort()
            activeStore.startTerminalInSlot(
                hostId = hid,
                cwd = cwd.ifBlank { "~" },
                cols = cols,
                rows = rows,
                slot = activeSlot,
            )
            slotStates[activeSlot] = (slotStates[activeSlot] ?: TerminalSlotViewState()).copy(
                screen = null,
                renderedRows = emptyList(),
                renderedPalette = null,
                revision = 0uL,
                attachedTerminalId = null,
            )
            deltaWakeSignal.trySend(Unit)
        } else {
            onSpawnTerminal()
        }
    }

    fun attachInActiveSlot(terminalId: String) {
        haptics.perform(OrbitHapticTier.SELECTION)
        panResetEpoch += 1
        val targetSlot = activeSlot
        slotStates[targetSlot] = (slotStates[targetSlot] ?: TerminalSlotViewState()).copy(
            attachedTerminalId = terminalId,
            revision = 0uL,
        )
        val activeStore = resolvedStore
        val hid = activeHostId
        if (activeStore != null && hid != null) {
            scope.launch {
                val outcome = activeStore.runScopedCoreRpc(hostId = hid) { core, resolvedHid ->
                    core.attachTerminal(resolvedHid, terminalId, targetSlot)
                }
                if (outcome is OrbitScopedOutcome.Success) {
                    if (targetSlot == 1u.toUByte()) {
                        activeStore.refreshSelectedHost()
                    }
                    deltaWakeSignal.trySend(Unit)
                }
            }
        } else {
            onAttachTerminal(terminalId)
        }
    }

    val codeStyle = typography.code
    val cellMetrics = remember(codeStyle, density) {
        val res = textMeasurer.measure(
            text = AnnotatedString("MMMMMMMMMM"),
            style = codeStyle,
        )
        val charW = (res.size.width / 10f).coerceAtLeast(6f)
        val rowH = res.size.height.toFloat().coerceAtLeast(12f)
        charW to rowH
    }

    // Confirm-Before-Kill Terminal Dialog (`H-42`)
    killConfirmTarget?.let { (term, label) ->
        AlertDialog(
            onDismissRequest = { killConfirmTarget = null },
            containerColor = colors.surfaceOverlay,
            title = {
                Text(
                    text = stringResource(R.string.w2_tools_term_kill_title),
                    style = typography.bodySemiBold,
                    color = colors.dangerRemoved,
                )
            },
            text = {
                Text(
                    text = stringResource(R.string.w2_tools_term_kill_body, label),
                    style = typography.subhead,
                    color = colors.fgSecondary,
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        haptics.perform(OrbitHapticTier.WARNING)
                        killConfirmTarget = null
                        val activeStore = resolvedStore
                        val hid = activeHostId
                        if (activeStore != null && hid != null) {
                            scope.launch {
                                val outcome = activeStore.runScopedCoreRpc(hostId = hid) { core, resolvedHid ->
                                    core.killTerminal(resolvedHid, term.terminalId)
                                }
                                if (outcome is OrbitScopedOutcome.Success) {
                                    activeStore.refreshSelectedHost()
                                    deltaWakeSignal.trySend(Unit)
                                }
                            }
                        } else {
                            onKillTerminal(term.terminalId)
                        }
                    },
                ) {
                    Text(
                        text = stringResource(R.string.w2_tools_term_kill_confirm),
                        style = typography.subheadSemiBold,
                        color = colors.dangerRemoved,
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { killConfirmTarget = null }) {
                    Text(
                        text = stringResource(R.string.nav_cancel),
                        style = typography.subheadMedium,
                        color = colors.fgSecondary,
                    )
                }
            },
        )
    }

    val dimensionsLabel = effectiveScreen?.let { "${it.cols}×${it.rows}" }
    val onCopySnapshot: () -> Unit = {
        val currentScreen = slotStates[activeSlot]?.screen
            ?: if (activeSlot == 1u.toUByte()) screen else null
        val snapshotText = buildTerminalSnapshotText(currentScreen)
        val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
        cm?.setPrimaryClip(ClipData.newPlainText("terminal_output", snapshotText))
        haptics.perform(OrbitHapticTier.SELECTION)
        copiedFeedback = true
        onCopiedOutput()
    }
    val onRequestKillChip: (TerminalChipDisplay) -> Unit = { chip ->
        terminals.getOrNull(chip.index)?.let { term ->
            killConfirmTarget = term to chip.label
        }
    }

    val terminalContent: @Composable () -> Unit = {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .fillMaxHeight(if (inlineDeck) 1f else 0.92f)
                .imePadding()
                .navigationBarsPadding(),
        ) {
            TerminalTopBar(
                activeSlot = activeSlot,
                isCompactLandscape = isCompactLandscape,
                useIconOnlyActions = useIconOnlyToolbarActions,
                chipDisplays = chipDisplays,
                resolvedAttachedTerminalId = resolvedAttachedTerminalId,
                dimensionsLabel = dimensionsLabel,
                copiedFeedback = copiedFeedback,
                onSelectSlot = { switchToSlot(it) },
                onSpawn = { spawnInActiveSlot() },
                onAttach = { attachInActiveSlot(it) },
                onRequestKill = onRequestKillChip,
                onCopy = onCopySnapshot,
                onQuote = {
                    haptics.perform(OrbitHapticTier.ACTION)
                    onQuoteTerminal()
                },
                onDismiss = {
                    haptics.perform(OrbitHapticTier.SELECTION)
                    onDismiss()
                },
            )

            if (!isCompactLandscape && chipDisplays.isNotEmpty()) {
                TerminalSessionTabsRow(
                    chipDisplays = chipDisplays,
                    resolvedAttachedTerminalId = resolvedAttachedTerminalId,
                    onAttach = { attachInActiveSlot(it) },
                    onRequestKill = onRequestKillChip,
                )
            }

            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

            TerminalCanvas(
                palette = canvasPalette,
                isCompactLandscape = isCompactLandscape,
                rawMode = raw,
                activeSlot = activeSlot,
                scrollbackLines = scrollbackLines,
                renderedViewportRows = renderedViewportRows,
                totalRowCount = totalRowCount,
                isScrolledUp = isScrolledUp,
                listState = listState,
                horizontalPanState = terminalPanState,
                cellMetrics = cellMetrics,
                onFocusRaw = { focusRequest++ },
                onMeasured = { cols, rows ->
                    hasMeasuredViewport = true
                    if (cols != measuredCols || rows != measuredRows) {
                        measuredCols = cols
                        measuredRows = rows
                    }
                },
                onSpawn = { spawnInActiveSlot() },
                onJumpToBottom = {
                    haptics.perform(OrbitHapticTier.SELECTION)
                    scope.launch {
                        if (totalRowCount > 0) {
                            listState.animateScrollToItem(totalRowCount - 1)
                        }
                    }
                },
                modifier = Modifier
                    .weight(1f)
                    .fillMaxWidth(),
            )

            TerminalAccessoryKeybar(
                raw = raw,
                stickyCtrl = stickyCtrl,
                stickyAlt = stickyAlt,
                isCompactLandscape = isCompactLandscape,
                onToggleRawMode = {
                    haptics.perform(OrbitHapticTier.SELECTION)
                    if (!raw) {
                        savedLineDraft = inputLine
                        raw = true
                        inputLine = ""
                    } else {
                        raw = false
                        inputLine = savedLineDraft
                    }
                    stickyCtrl = false
                    stickyAlt = false
                    saveCurrentSlotState()
                },
                onPressKey = { key ->
                    haptics.perform(OrbitHapticTier.SELECTION)
                    when {
                        key.isStickyCtrl -> {
                            stickyCtrl = !stickyCtrl
                            saveCurrentSlotState()
                        }
                        key.isStickyAlt -> {
                            stickyAlt = !stickyAlt
                            saveCurrentSlotState()
                        }
                        key.sequence != null -> {
                            dispatchSlotBytes(
                                OrbitVt100Encoder.encodeDeveloperKey(
                                    sequence = key.sequence,
                                    ctrlLatched = stickyCtrl,
                                    altLatched = stickyAlt,
                                ),
                            )
                            clearStickyModifiers()
                        }
                    }
                },
            )

            TerminalInputFooter(
                raw = raw,
                isCompactLandscape = isCompactLandscape,
                focusRequest = focusRequest,
                stickyCtrl = stickyCtrl,
                stickyAlt = stickyAlt,
                inputLine = inputLine,
                onFocusRaw = { focusRequest++ },
                onSendBytes = { dispatchSlotBytes(it) },
                onModifiersCleared = { clearStickyModifiers() },
                onInputLineChange = { next ->
                    if (stickyCtrl || stickyAlt) {
                        if (next.length == 1 && inputLine.isEmpty()) {
                            dispatchSlotBytes(
                                OrbitVt100Encoder.encodeCommittedText(
                                    input = next,
                                    ctrlLatched = stickyCtrl,
                                    altLatched = stickyAlt,
                                ),
                            )
                            inputLine = ""
                            savedLineDraft = ""
                            clearStickyModifiers()
                        } else if (next.length == inputLine.length + 1 && next.startsWith(inputLine)) {
                            dispatchSlotBytes(
                                OrbitVt100Encoder.encodeCommittedText(
                                    input = next.substring(inputLine.length),
                                    ctrlLatched = stickyCtrl,
                                    altLatched = stickyAlt,
                                ),
                            )
                            clearStickyModifiers()
                        } else {
                            inputLine = next
                            savedLineDraft = next
                            clearStickyModifiers()
                        }
                    } else {
                        inputLine = next
                        savedLineDraft = next
                    }
                },
                onSendLine = {
                    haptics.perform(OrbitHapticTier.ACTION)
                    dispatchSlotKeys("$inputLine\r")
                    inputLine = ""
                    savedLineDraft = ""
                    stickyCtrl = false
                    stickyAlt = false
                    saveCurrentSlotState()
                },
            )
        }
    }

    if (inlineDeck) {
        terminalContent()
    } else {
        ModalBottomSheet(
            onDismissRequest = onDismiss,
            sheetState = sheetState,
            containerColor = colors.groupedCanvas,
            contentColor = colors.fgPrimary,
        ) {
            terminalContent()
        }
    }
}

@Composable
private fun TerminalTopBar(
    activeSlot: UByte,
    isCompactLandscape: Boolean,
    useIconOnlyActions: Boolean,
    chipDisplays: List<TerminalChipDisplay>,
    resolvedAttachedTerminalId: String?,
    dimensionsLabel: String?,
    copiedFeedback: Boolean,
    onSelectSlot: (UByte) -> Unit,
    onSpawn: () -> Unit,
    onAttach: (String) -> Unit,
    onRequestKill: (TerminalChipDisplay) -> Unit,
    onCopy: () -> Unit,
    onQuote: () -> Unit,
    onDismiss: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val slotVisualHeight = if (isCompactLandscape) 36.dp else 40.dp
    val slotMinWidth = if (isCompactLandscape) 38.dp else 42.dp
    val tonalColors = IconButtonDefaults.filledTonalIconButtonColors(
        containerColor = colors.tonalContainer,
        contentColor = colors.fgSecondary,
    )

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(
                horizontal = OrbitSpacing.lg,
                vertical = if (isCompactLandscape) 2.dp else OrbitSpacing.xs,
            ),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
    ) {
        Row(
            modifier = Modifier
                .weight(1f)
                .horizontalScroll(rememberScrollState()),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
        ) {
            TERMINAL_SLOTS.forEach { slot ->
                val isSelected = activeSlot == slot
                val slotLabel = stringResource(R.string.w2_tools_term_slot_label, slot.toInt())
                Box(
                    modifier = Modifier
                        .minimumInteractiveComponentSize()
                        .widthIn(min = slotMinWidth)
                        .heightIn(min = slotVisualHeight)
                        .clip(CircleShape)
                        .background(
                            if (isSelected) colors.primary else colors.elevated,
                            CircleShape,
                        )
                        .border(
                            OrbitSpacing.hairline,
                            if (isSelected) colors.primary else colors.hairline,
                            CircleShape,
                        )
                        .semantics { selected = isSelected }
                        .clickable(role = Role.Tab) { onSelectSlot(slot) }
                        .padding(horizontal = 10.dp, vertical = 6.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text = slotLabel,
                        style = typography.codeMedium.copy(fontFeatureSettings = "tnum"),
                        color = if (isSelected) colors.onPrimary else colors.fgSecondary,
                        maxLines = 1,
                    )
                }
            }

            // Spawn new shell in active slot (true M3 circle with 48dp hit target)
            FilledTonalIconButton(
                onClick = onSpawn,
                shape = CircleShape,
                colors = IconButtonDefaults.filledTonalIconButtonColors(
                    containerColor = colors.elevated,
                    contentColor = colors.fgPrimary,
                ),
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.Plus,
                    contentDescription = stringResource(R.string.w2_tools_term_new_shell_a11y),
                    tint = colors.fgPrimary,
                    size = 16.dp,
                )
            }

            // In compact landscape, keep PTY tabs inline in the single header row to maximize rows
            if (isCompactLandscape && chipDisplays.isNotEmpty()) {
                chipDisplays.forEach { chip ->
                    val isActive = chip.terminalId == resolvedAttachedTerminalId ||
                        (resolvedAttachedTerminalId == null && chip.index == 0)
                    TerminalSessionChip(
                        label = chip.label,
                        isActive = isActive,
                        compact = true,
                        onSelect = { onAttach(chip.terminalId) },
                        onRequestKill = { onRequestKill(chip) },
                    )
                }
            }

            if (dimensionsLabel != null) {
                Text(
                    text = dimensionsLabel,
                    style = typography.meta.copy(fontFeatureSettings = "tnum"),
                    color = colors.fgMuted,
                    maxLines = 1,
                    modifier = Modifier.padding(start = OrbitSpacing.xs),
                )
            }
        }

        // Trailing action cluster (icon-only circular M3 buttons on compact/narrow/scaled-font viewports)
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(if (useIconOnlyActions) 0.dp else OrbitSpacing.xs),
        ) {
            val copyLabel = stringResource(
                if (copiedFeedback) R.string.w2_tools_term_copied else R.string.w2_tools_term_copy,
            )
            val copyTint = if (copiedFeedback) colors.directAdded else colors.fgSecondary
            if (useIconOnlyActions) {
                FilledTonalIconButton(
                    onClick = onCopy,
                    shape = CircleShape,
                    colors = tonalColors,
                ) {
                    OrbitLucideIcon(
                        iconRes = if (copiedFeedback) OrbitLucideIcons.Check else OrbitLucideIcons.Copy,
                        contentDescription = copyLabel,
                        tint = copyTint,
                        size = 16.dp,
                    )
                }
            } else {
                Row(
                    modifier = Modifier
                        .minimumInteractiveComponentSize()
                        .heightIn(min = 40.dp)
                        .clip(CircleShape)
                        .background(colors.elevated, CircleShape)
                        .border(OrbitSpacing.hairline, colors.hairline, CircleShape)
                        .clickable(role = Role.Button, onClick = onCopy)
                        .padding(horizontal = 12.dp, vertical = 6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    OrbitLucideIcon(
                        iconRes = if (copiedFeedback) OrbitLucideIcons.Check else OrbitLucideIcons.Copy,
                        contentDescription = null,
                        tint = copyTint,
                        size = 14.dp,
                    )
                    Text(
                        text = copyLabel,
                        style = typography.metaMedium,
                        color = if (copiedFeedback) colors.directAdded else colors.fgPrimary,
                        maxLines = 1,
                    )
                }
            }

            // Quote into Composer — restrained monochrome neutral tokens (not warning amber, `A23-01`)
            val quoteLabel = stringResource(R.string.w2_tools_term_quote)
            if (useIconOnlyActions) {
                FilledTonalIconButton(
                    onClick = onQuote,
                    shape = CircleShape,
                    colors = tonalColors,
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.Quote,
                        contentDescription = quoteLabel,
                        tint = colors.fgPrimary,
                        size = 16.dp,
                    )
                }
            } else {
                Row(
                    modifier = Modifier
                        .minimumInteractiveComponentSize()
                        .heightIn(min = 40.dp)
                        .clip(CircleShape)
                        .background(colors.tonalContainer, CircleShape)
                        .border(OrbitSpacing.hairline, colors.borderDefault, CircleShape)
                        .clickable(role = Role.Button, onClick = onQuote)
                        .padding(horizontal = 12.dp, vertical = 6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.Quote,
                        contentDescription = null,
                        tint = colors.fgPrimary,
                        size = 14.dp,
                    )
                    Text(
                        text = quoteLabel,
                        style = typography.metaSemiBold,
                        color = colors.fgPrimary,
                        maxLines = 1,
                    )
                }
            }

            FilledTonalIconButton(
                onClick = onDismiss,
                shape = CircleShape,
                colors = tonalColors,
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.X,
                    contentDescription = stringResource(R.string.nav_close),
                    tint = colors.fgSecondary,
                    size = 16.dp,
                )
            }
        }
    }
}

@Composable
private fun TerminalSessionTabsRow(
    chipDisplays: List<TerminalChipDisplay>,
    resolvedAttachedTerminalId: String?,
    onAttach: (String) -> Unit,
    onRequestKill: (TerminalChipDisplay) -> Unit,
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .horizontalScroll(rememberScrollState())
            .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.xs),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
    ) {
        chipDisplays.forEach { chip ->
            val isActive = chip.terminalId == resolvedAttachedTerminalId ||
                (resolvedAttachedTerminalId == null && chip.index == 0)
            TerminalSessionChip(
                label = chip.label,
                isActive = isActive,
                compact = false,
                onSelect = { onAttach(chip.terminalId) },
                onRequestKill = { onRequestKill(chip) },
            )
        }
    }
}

@Composable
private fun TerminalCanvas(
    palette: TerminalCanvasPalette,
    isCompactLandscape: Boolean,
    rawMode: Boolean,
    activeSlot: UByte,
    scrollbackLines: List<String>,
    renderedViewportRows: List<CachedTerminalRow>,
    totalRowCount: Int,
    isScrolledUp: Boolean,
    listState: LazyListState,
    horizontalPanState: OrbitSyncedHorizontalPanState,
    cellMetrics: Pair<Float, Float>,
    onFocusRaw: () -> Unit,
    onMeasured: (cols: Int, rows: Int) -> Unit,
    onSpawn: () -> Unit,
    onJumpToBottom: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val typography = OrbitTheme.typography
    val density = LocalDensity.current
    val padPx = with(density) { (OrbitSpacing.md * 2).toPx() }
    val shape = RoundedCornerShape(OrbitSpacing.md)

    Box(
        modifier = modifier
            .padding(
                horizontal = OrbitSpacing.lg,
                vertical = if (isCompactLandscape) 4.dp else OrbitSpacing.sm,
            )
            .clip(shape)
            .clickable(enabled = rawMode, onClick = onFocusRaw)
            .background(palette.bg, shape)
            .border(OrbitSpacing.hairline, palette.border, shape)
            .onSizeChanged { size ->
                val usableW = (size.width - padPx).coerceAtLeast(120f)
                val usableH = (size.height - padPx).coerceAtLeast(80f)
                val (charW, rowH) = cellMetrics
                val cols = (usableW / charW).toInt().coerceIn(24, 240)
                val rows = (usableH / rowH).toInt().coerceIn(6, 120)
                onMeasured(cols, rows)
            }
            .padding(OrbitSpacing.md),
    ) {
        if (totalRowCount == 0) {
            Column(
                modifier = Modifier.fillMaxSize(),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm, Alignment.CenterVertically),
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.Terminal,
                    contentDescription = null,
                    tint = palette.muted,
                    size = 24.dp,
                )
                Text(
                    text = stringResource(R.string.w2_tools_term_empty, activeSlot.toInt()),
                    style = typography.code.copy(fontFeatureSettings = "tnum"),
                    color = palette.muted,
                )
                Box(
                    modifier = Modifier
                        .minimumInteractiveComponentSize()
                        .heightIn(min = 40.dp)
                        .clip(CircleShape)
                        .background(palette.overlayBg, CircleShape)
                        .clickable(role = Role.Button, onClick = onSpawn)
                        .padding(horizontal = OrbitSpacing.lg, vertical = 8.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text = stringResource(R.string.w2_tools_term_spawn_shell),
                        style = typography.metaSemiBold,
                        color = palette.overlayFg,
                    )
                }
            }
        } else {
            LazyColumn(
                state = listState,
                modifier = Modifier
                    .fillMaxSize()
                    .orbitSyncedHorizontalPanContainer(horizontalPanState),
            ) {
                if (scrollbackLines.isNotEmpty()) {
                    itemsIndexed(
                        items = scrollbackLines,
                        key = { idx, _ -> "sb:$idx" },
                        contentType = { _, _ -> "term_scrollback" },
                    ) { _, sbLine ->
                        TerminalScrollbackRow(
                            text = sbLine.ifEmpty { " " },
                            fgColor = palette.scrollbackFg,
                            horizontalPanState = horizontalPanState,
                        )
                    }
                }

                itemsIndexed(
                    items = renderedViewportRows,
                    key = { idx, row -> "vr:${row.rowIndex}:$idx" },
                    contentType = { _, _ -> "term_active_row" },
                ) { _, row ->
                    TerminalActiveRow(
                        row = row,
                        defaultFg = palette.fg,
                        horizontalPanState = horizontalPanState,
                    )
                }
            }

            if (isScrolledUp) {
                Row(
                    modifier = Modifier
                        .align(Alignment.BottomEnd)
                        .minimumInteractiveComponentSize()
                        .padding(4.dp)
                        .heightIn(min = 36.dp)
                        .clip(CircleShape)
                        .background(palette.overlayBg, CircleShape)
                        .clickable(role = Role.Button, onClick = onJumpToBottom)
                        .padding(horizontal = 12.dp, vertical = 6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.ArrowDown,
                        contentDescription = null,
                        tint = palette.overlayFg,
                        size = 13.dp,
                    )
                    Text(
                        text = stringResource(R.string.w2_tools_term_jump_bottom),
                        style = typography.metaSemiBold,
                        color = palette.overlayFg,
                    )
                }
            }
        }
    }
}

@Composable
private fun TerminalAccessoryKeybar(
    raw: Boolean,
    stickyCtrl: Boolean,
    stickyAlt: Boolean,
    isCompactLandscape: Boolean,
    onToggleRawMode: () -> Unit,
    onPressKey: (DevKeySpec) -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val keyHeight = if (isCompactLandscape) 36.dp else 40.dp
    val keyMinWidth = if (isCompactLandscape) 38.dp else 44.dp
    val keyShape = RoundedCornerShape(OrbitSpacing.sm)
    val touchTargetModifier = if (isCompactLandscape) Modifier else Modifier.minimumInteractiveComponentSize()

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .horizontalScroll(rememberScrollState())
            .padding(
                horizontal = OrbitSpacing.lg,
                vertical = if (isCompactLandscape) 2.dp else OrbitSpacing.xs,
            ),
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(
            modifier = touchTargetModifier
                .widthIn(min = keyMinWidth)
                .heightIn(min = keyHeight)
                .clip(CircleShape)
                .background(if (raw) colors.primary else colors.elevated, CircleShape)
                .border(
                    OrbitSpacing.hairline,
                    if (raw) colors.primary else colors.hairline,
                    CircleShape,
                )
                .semantics { selected = raw }
                .clickable(role = Role.Button, onClick = onToggleRawMode)
                .padding(horizontal = 12.dp, vertical = 6.dp),
            contentAlignment = Alignment.Center,
        ) {
            Text(
                text = stringResource(
                    if (raw) R.string.terminal_mode_raw else R.string.terminal_mode_line,
                ),
                style = typography.metaSemiBold,
                color = if (raw) colors.onPrimary else colors.fgPrimary,
                maxLines = 1,
            )
        }

        DeveloperKeys.forEach { key ->
            val latched = (key.isStickyCtrl && stickyCtrl) || (key.isStickyAlt && stickyAlt)
            val isToggle = key.isStickyCtrl || key.isStickyAlt
            Box(
                modifier = touchTargetModifier
                    .widthIn(min = keyMinWidth)
                    .heightIn(min = keyHeight)
                    .clip(keyShape)
                    .background(
                        if (latched) colors.primary else colors.elevated,
                        keyShape,
                    )
                    .border(
                        OrbitSpacing.hairline,
                        if (latched) colors.primary else colors.hairline,
                        keyShape,
                    )
                    .semantics {
                        key.accessibilityLabel?.let { contentDescription = it }
                        if (isToggle) selected = latched
                    }
                    .clickable(role = Role.Button) { onPressKey(key) }
                    .padding(
                        horizontal = if (isCompactLandscape) 9.dp else OrbitSpacing.md,
                        vertical = 6.dp,
                    ),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = key.label,
                    style = typography.codeMedium,
                    color = if (latched) colors.onPrimary else colors.fgPrimary,
                    maxLines = 1,
                )
            }
        }
    }
}

@Composable
private fun TerminalInputFooter(
    raw: Boolean,
    isCompactLandscape: Boolean,
    focusRequest: Int,
    stickyCtrl: Boolean,
    stickyAlt: Boolean,
    inputLine: String,
    onFocusRaw: () -> Unit,
    onSendBytes: (ByteArray) -> Unit,
    onModifiersCleared: () -> Unit,
    onInputLineChange: (String) -> Unit,
    onSendLine: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val hasStickyModifier = stickyCtrl || stickyAlt
    val modifierHint = when {
        stickyCtrl && stickyAlt -> stringResource(R.string.w2_tools_term_ctrl_alt_hint)
        stickyCtrl -> stringResource(R.string.w2_tools_term_ctrl_hint)
        stickyAlt -> stringResource(R.string.w2_tools_term_alt_hint)
        else -> null
    }

    if (raw) {
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = if (isCompactLandscape) 40.dp else 48.dp)
                .clickable(onClick = onFocusRaw)
                .padding(horizontal = OrbitSpacing.lg, vertical = 8.dp),
            contentAlignment = Alignment.CenterStart,
        ) {
            RawTerminalInputBridge(
                focusTrigger = focusRequest,
                ctrlLatched = stickyCtrl,
                altLatched = stickyAlt,
                onSendBytes = onSendBytes,
                onModifiersCleared = onModifiersCleared,
                modifier = Modifier.size(1.dp),
            )
            Text(
                text = modifierHint ?: stringResource(R.string.terminal_raw_hint),
                style = if (hasStickyModifier) typography.codeMedium else typography.meta,
                color = if (hasStickyModifier) colors.primary else colors.fgMuted,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
    } else {
        val inputShape = RoundedCornerShape(OrbitSpacing.md)
        val inputRowHeight = if (isCompactLandscape) 40.dp else 44.dp
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(
                    start = OrbitSpacing.lg,
                    end = OrbitSpacing.lg,
                    top = 2.dp,
                    bottom = if (isCompactLandscape) 4.dp else OrbitSpacing.sm,
                ),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        ) {
            Row(
                modifier = Modifier
                    .weight(1f)
                    .heightIn(min = inputRowHeight)
                    .clip(inputShape)
                    .background(colors.elevated, inputShape)
                    .border(
                        OrbitSpacing.hairline,
                        if (hasStickyModifier) colors.primary else colors.hairline,
                        inputShape,
                    )
                    .padding(horizontal = OrbitSpacing.md, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
            ) {
                BasicTextField(
                    value = inputLine,
                    onValueChange = onInputLineChange,
                    textStyle = typography.code.copy(color = colors.fgPrimary),
                    cursorBrush = SolidColor(colors.primary),
                    singleLine = true,
                    keyboardOptions = KeyboardOptions(
                        capitalization = KeyboardCapitalization.None,
                        autoCorrectEnabled = false,
                        keyboardType = KeyboardType.Ascii,
                        imeAction = ImeAction.Send,
                    ),
                    keyboardActions = KeyboardActions(onSend = { onSendLine() }),
                    modifier = Modifier.weight(1f),
                    decorationBox = { inner ->
                        if (inputLine.isEmpty()) {
                            Text(
                                text = modifierHint ?: stringResource(R.string.w2_tools_term_cmd_hint),
                                style = typography.code,
                                color = if (hasStickyModifier) colors.primary else colors.fgMuted,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        inner()
                    },
                )
                if (inputLine.isNotEmpty() && hasStickyModifier) {
                    val badgeLabel = when {
                        stickyCtrl && stickyAlt -> "CTRL+ALT"
                        stickyCtrl -> "CTRL"
                        else -> "ALT"
                    }
                    Box(
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(colors.primary, CircleShape)
                            .padding(horizontal = 6.dp, vertical = 2.dp),
                    ) {
                        Text(
                            text = badgeLabel,
                            style = typography.metaSemiBold,
                            color = colors.onPrimary,
                            maxLines = 1,
                        )
                    }
                }
            }

            Box(
                modifier = Modifier
                    .minimumInteractiveComponentSize()
                    .size(inputRowHeight)
                    .clip(inputShape)
                    .background(colors.primary, inputShape)
                    .clickable(role = Role.Button, onClick = onSendLine),
                contentAlignment = Alignment.Center,
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.CornerDownRight,
                    contentDescription = stringResource(R.string.w2_tools_term_send_a11y),
                    tint = colors.onPrimary,
                    size = OrbitSpacing.iconMd,
                )
            }
        }
    }
}

@Composable
private fun TerminalSessionChip(
    label: String,
    isActive: Boolean,
    compact: Boolean,
    onSelect: () -> Unit,
    onRequestKill: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val shape = RoundedCornerShape(OrbitSpacing.sm)
    val minH = if (compact) 36.dp else 40.dp
    val killTargetModifier = if (compact) {
        Modifier.size(minH)
    } else {
        Modifier
            .minimumInteractiveComponentSize()
            .size(minH)
    }

    Row(
        modifier = Modifier
            .heightIn(min = minH)
            .clip(shape)
            .background(if (isActive) colors.elevated else colors.subtleFill, shape)
            .border(
                OrbitSpacing.hairline,
                if (isActive) colors.primary else colors.hairline,
                shape,
            ),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(
            modifier = Modifier
                .heightIn(min = minH)
                .semantics { selected = isActive }
                .clickable(role = Role.Tab, onClick = onSelect)
                .padding(start = 10.dp, end = 8.dp, top = 4.dp, bottom = 4.dp),
            contentAlignment = Alignment.Center,
        ) {
            Text(
                text = label,
                style = typography.codeMedium.copy(fontFeatureSettings = "tnum"),
                color = if (isActive) colors.fgPrimary else colors.fgSecondary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.widthIn(max = 156.dp),
            )
        }
        Box(
            modifier = Modifier
                .width(OrbitSpacing.hairline)
                .height(18.dp)
                .background(colors.hairline),
        )
        Box(
            modifier = killTargetModifier.clickable(role = Role.Button, onClick = onRequestKill),
            contentAlignment = Alignment.Center,
        ) {
            OrbitLucideIcon(
                iconRes = OrbitLucideIcons.X,
                contentDescription = stringResource(R.string.w2_tools_term_kill_title),
                tint = colors.fgMuted,
                size = 13.dp,
            )
        }
    }
}

@Composable
private fun TerminalScrollbackRow(
    text: String,
    fgColor: Color,
    horizontalPanState: OrbitSyncedHorizontalPanState,
) {
    Box(
        modifier = Modifier
            .fillMaxWidth()
            .orbitSyncedHorizontalPanViewport(horizontalPanState),
    ) {
        Text(
            text = text,
            style = OrbitTheme.typography.code,
            color = fgColor,
            maxLines = 1,
            softWrap = false,
        )
    }
}

@Composable
private fun TerminalActiveRow(
    row: CachedTerminalRow,
    defaultFg: Color,
    horizontalPanState: OrbitSyncedHorizontalPanState,
) {
    Box(
        modifier = Modifier
            .fillMaxWidth()
            .orbitSyncedHorizontalPanViewport(horizontalPanState),
    ) {
        Text(
            text = row.text,
            style = OrbitTheme.typography.code,
            color = defaultFg,
            maxLines = 1,
            softWrap = false,
        )
    }
}

private fun buildTerminalRowString(
    row: FfiTerminalRow,
    palette: TerminalCanvasPalette,
    cursorCol: Int,
): AnnotatedString {
    val spans = row.spans
    if (spans.isEmpty() && cursorCol < 0) return EMPTY_TERMINAL_ROW_TEXT

    val defaultFg = palette.fg
    val defaultBg = palette.bg
    val cursorBg = palette.cursorBg
    val cursorFg = palette.cursorFg
    var cursorStyleCache: SpanStyle? = null
    fun defaultCursorStyle(): SpanStyle =
        cursorStyleCache ?: SpanStyle(color = cursorFg, background = cursorBg).also {
            cursorStyleCache = it
        }

    return buildAnnotatedString {
        var colOffset = 0
        for (i in spans.indices) {
            val sp = spans[i]
            val text = sp.text
            if (text.isEmpty()) continue

            val rawFg = AnsiHexColorCache.resolve(sp.fgHex, defaultFg)
            val rawBg = sp.bgHex?.let { AnsiHexColorCache.resolve(it, defaultBg) } ?: Color.Transparent
            val fg = if (sp.inverse) (if (rawBg == Color.Transparent) defaultBg else rawBg) else rawFg
            val bg = if (sp.inverse) rawFg else rawBg
            val isDefaultStyle = fg == defaultFg &&
                bg == Color.Transparent &&
                !sp.bold &&
                !sp.underline

            val endCol = colOffset + text.length
            if (cursorCol in colOffset until endCol) {
                val localIdx = cursorCol - colOffset
                if (isDefaultStyle) {
                    if (localIdx > 0) append(text, 0, localIdx)
                    pushStyle(defaultCursorStyle())
                    append(text[localIdx])
                    pop()
                    if (localIdx + 1 < text.length) append(text, localIdx + 1, text.length)
                } else {
                    val baseStyle = SpanStyle(
                        color = fg,
                        background = bg,
                        fontWeight = if (sp.bold) FontWeight.Bold else FontWeight.Normal,
                        textDecoration = if (sp.underline) TextDecoration.Underline else TextDecoration.None,
                    )
                    if (localIdx > 0) {
                        pushStyle(baseStyle)
                        append(text, 0, localIdx)
                        pop()
                    }
                    pushStyle(baseStyle.copy(color = cursorFg, background = cursorBg))
                    append(text[localIdx])
                    pop()
                    if (localIdx + 1 < text.length) {
                        pushStyle(baseStyle)
                        append(text, localIdx + 1, text.length)
                        pop()
                    }
                }
            } else if (isDefaultStyle) {
                append(text)
            } else {
                pushStyle(
                    SpanStyle(
                        color = fg,
                        background = bg,
                        fontWeight = if (sp.bold) FontWeight.Bold else FontWeight.Normal,
                        textDecoration = if (sp.underline) TextDecoration.Underline else TextDecoration.None,
                    ),
                )
                append(text)
                pop()
            }
            colOffset = endCol
        }

        if (cursorCol >= colOffset && cursorCol >= 0) {
            val padSpaces = (cursorCol - colOffset).coerceAtMost(MAX_CURSOR_PAD_COLS)
            repeat(padSpaces) { append(' ') }
            pushStyle(defaultCursorStyle())
            append(' ')
            pop()
        }
    }
}
