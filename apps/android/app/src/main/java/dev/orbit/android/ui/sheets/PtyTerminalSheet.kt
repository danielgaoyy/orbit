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
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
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
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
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
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitScopedOutcome
import dev.orbit.android.store.fetchTerminalScreenDelta
import dev.orbit.android.store.runScopedCoreRpc
import dev.orbit.android.store.startTerminalInSlot
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.parseHexColor
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import uniffi.orbit_ffi_uniffi.FfiTerminalRow
import uniffi.orbit_ffi_uniffi.FfiTerminalScreen
import uniffi.orbit_ffi_uniffi.FfiTerminalScreenDelta
import uniffi.orbit_ffi_uniffi.FfiTerminalSummary

private val TERMINAL_SLOTS: List<UByte> = listOf(1u, 2u, 3u, 4u)

private data class DevKeySpec(
    val label: String,
    val sequence: String? = null,
    val isStickyCtrl: Boolean = false,
    val isStickyAlt: Boolean = false,
)

private val DeveloperKeys = listOf(
    DevKeySpec("ESC", "\u001B"),
    DevKeySpec("TAB", "\t"),
    DevKeySpec("CTRL", isStickyCtrl = true),
    DevKeySpec("ALT", isStickyAlt = true),
    DevKeySpec("^C", "\u0003"),
    DevKeySpec("^D", "\u0004"),
    DevKeySpec("^Z", "\u001A"),
    DevKeySpec("^L", "\u000C"),
    DevKeySpec("⌫", "\u007F"),
    DevKeySpec("↑", "\u001B[A"),
    DevKeySpec("↓", "\u001B[B"),
    DevKeySpec("←", "\u001B[D"),
    DevKeySpec("→", "\u001B[C"),
    DevKeySpec("|", "|"),
    DevKeySpec("/", "/"),
    DevKeySpec("-", "-"),
    DevKeySpec("~", "~"),
)

private data class TerminalSlotViewState(
    val screen: FfiTerminalScreen? = null,
    val revision: ULong = 0uL,
    val attachedTerminalId: String? = null,
    val lineDraft: String = "",
    val rawMode: Boolean = true,
    val stickyCtrl: Boolean = false,
    val stickyAlt: Boolean = false,
)

private data class TerminalDeltaApplyResult(
    val screen: FfiTerminalScreen,
    val revision: ULong,
    val changed: Boolean,
)

/**
 * Applies a dirty-row `FfiTerminalScreenDelta` onto the previous `FfiTerminalScreen` (`H-42`):
 * - Full reset on `delta.reset` or dimension mismatch.
 * - Incremental patch cloning row slots and replacing ONLY `delta.changedRows` by `rowIndex`.
 * - Preserves or updates real `scrollbackLines`.
 */
private fun applyTerminalScreenDelta(
    prev: FfiTerminalScreen?,
    prevRevision: ULong,
    delta: FfiTerminalScreenDelta,
): TerminalDeltaApplyResult {
    val rowCount = delta.rows.toInt().coerceAtLeast(0)
    val dimsMatch = prev != null &&
        prev.cols == delta.cols &&
        prev.rows == delta.rows &&
        prev.rowsData.size == rowCount

    if (delta.reset || !dimsMatch) {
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
            revision = delta.revision,
            changed = true,
        )
    }

    if (delta.revision == prevRevision && delta.changedRows.isEmpty()) {
        val cursorSame = prev.cursorRow == delta.cursorRow && prev.cursorCol == delta.cursorCol
        val scrollbackSame = delta.scrollbackLines == null
        if (cursorSame && scrollbackSame) {
            return TerminalDeltaApplyResult(screen = prev, revision = prevRevision, changed = false)
        }
        val updated = prev.copy(
            cursorRow = delta.cursorRow,
            cursorCol = delta.cursorCol,
            scrollbackLines = delta.scrollbackLines ?: prev.scrollbackLines,
        )
        return TerminalDeltaApplyResult(screen = updated, revision = delta.revision, changed = true)
    }

    val patchedRows = prev.rowsData.toMutableList()
    var updatedCount = 0
    for (ch in delta.changedRows) {
        val idx = ch.rowIndex.toInt()
        if (idx in 0 until patchedRows.size) {
            patchedRows[idx] = ch
            updatedCount += 1
        }
    }
    val cursorMoved = prev.cursorRow != delta.cursorRow || prev.cursorCol != delta.cursorCol
    val nextScreen = FfiTerminalScreen(
        cols = delta.cols,
        rows = delta.rows,
        cursorRow = delta.cursorRow,
        cursorCol = delta.cursorCol,
        rowsData = patchedRows,
        scrollbackLines = delta.scrollbackLines ?: prev.scrollbackLines,
    )
    return TerminalDeltaApplyResult(
        screen = nextScreen,
        revision = delta.revision,
        changed = updatedCount > 0 || cursorMoved || delta.scrollbackLines != null,
    )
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
    val haptics = rememberOrbitHaptics()
    val density = LocalDensity.current
    val textMeasurer = rememberTextMeasurer()
    val scope = rememberCoroutineScope()
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val resolvedStore = rememberAmbientOrbitStore(store)
    val storeUi = resolvedStore?.state?.collectAsStateWithLifecycle()?.value
    val activeHostId = storeUi?.selectedHostId

    val isCompactLandscape = configuration.orientation == Configuration.ORIENTATION_LANDSCAPE ||
        configuration.screenHeightDp < 480

    // Multi-slot state (`1..4`, matching Rust core 1-based slot clamping) (`H-42`)
    var activeSlot by remember { mutableStateOf<UByte>(1u) }
    val slotStates = remember(activeHostId) {
        mutableStateMapOf<UByte, TerminalSlotViewState>(
            1u.toUByte() to TerminalSlotViewState(
                screen = screen,
                revision = 0uL,
                attachedTerminalId = activeTerminalId,
                lineDraft = initialLine,
                rawMode = initialLine.isBlank(),
            ),
        )
    }

    var stickyCtrl by remember { mutableStateOf(false) }
    var stickyAlt by remember { mutableStateOf(false) }
    // Preserves line-mode draft across Raw <-> Line toggles and slot switches (`H-42`)
    var savedLineDraft by remember { mutableStateOf(initialLine) }
    var inputLine by remember { mutableStateOf(initialLine) }
    var raw by remember { mutableStateOf(initialLine.isBlank()) }
    var focusRequest by remember { mutableIntStateOf(0) }
    var measuredCols by remember { mutableIntStateOf(80) }
    var measuredRows by remember { mutableIntStateOf(24) }
    var copiedFeedback by remember { mutableStateOf(false) }
    var killConfirmTarget by remember { mutableStateOf<Pair<FfiTerminalSummary, String>?>(null) }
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

    // Dirty-row incremental delta loop (`fetchTerminalScreenDelta` for active slot `1..4`) (`H-42`)
    LaunchedEffect(resolvedStore, activeHostId, activeSlot) {
        val activeStore = resolvedStore ?: return@LaunchedEffect
        val hid = activeHostId ?: return@LaunchedEffect
        while (isActive) {
            val curSlotState = slotStates[activeSlot] ?: TerminalSlotViewState()
            val outcome = activeStore.fetchTerminalScreenDelta(
                hostId = hid,
                slot = activeSlot,
                sinceRevision = curSlotState.revision,
            )
            if (outcome is OrbitScopedOutcome.Success) {
                val delta = outcome.value
                if (delta != null) {
                    val latestState = slotStates[activeSlot] ?: TerminalSlotViewState()
                    val applied = applyTerminalScreenDelta(
                        prev = latestState.screen,
                        prevRevision = latestState.revision,
                        delta = delta,
                    )
                    if (applied.changed || latestState.screen == null) {
                        slotStates[activeSlot] = latestState.copy(
                            screen = applied.screen,
                            revision = applied.revision,
                        )
                    }
                }
            } else if (outcome is OrbitScopedOutcome.Stale) {
                break
            }
            delay(120L)
        }
    }

    // Effective screen for active slot (falls back cleanly to `screen` prop on slot 1)
    val effectiveScreen: FfiTerminalScreen? = slotStates[activeSlot]?.screen
        ?: if (activeSlot == 1u.toUByte()) screen else null

    val scrollbackLines = effectiveScreen?.scrollbackLines.orEmpty()
    val viewportRows = effectiveScreen?.rowsData.orEmpty()
    val totalRowCount = scrollbackLines.size + viewportRows.size

    val isScrolledUp by remember {
        derivedStateOf {
            val layout = listState.layoutInfo
            val total = layout.totalItemsCount
            val lastVisible = layout.visibleItemsInfo.lastOrNull()?.index ?: 0
            total > 0 && lastVisible < total - 3
        }
    }

    // Auto-scroll to bottom on new output unless user scrolled up into scrollback
    val activeRevision = slotStates[activeSlot]?.revision ?: 0uL
    LaunchedEffect(activeSlot, totalRowCount, activeRevision) {
        if (totalRowCount > 0 && !isScrolledUp) {
            listState.scrollToItem(totalRowCount - 1)
        }
    }

    val visibleSnapshotText = remember(effectiveScreen) {
        if (effectiveScreen == null) {
            ""
        } else {
            val sbLines = effectiveScreen.scrollbackLines
            val activeLines = effectiveScreen.rowsData
                .map { row -> row.spans.joinToString("") { it.text }.trimEnd() }
                .dropLastWhile { it.isBlank() }
            (sbLines + activeLines).joinToString("\n")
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
                revision = 0uL,
                attachedTerminalId = null,
            )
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
                if (outcome is OrbitScopedOutcome.Success && targetSlot == 1u.toUByte()) {
                    activeStore.refreshSelectedHost()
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

    val terminalContent: @Composable () -> Unit = {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .fillMaxHeight(if (inlineDeck) 1f else 0.92f)
                .imePadding()
                .navigationBarsPadding(),
        ) {
            // Top Bar: Slot Selector (S1..S4) + Spawn + Copy + Quote + Close (merges PTY pills in compact landscape)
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
                    // Multi-slot pills S1..S4
                    TERMINAL_SLOTS.forEach { slot ->
                        val selected = activeSlot == slot
                        Box(
                            modifier = Modifier
                                .heightIn(min = if (isCompactLandscape) 32.dp else 36.dp)
                                .clip(CircleShape)
                                .background(
                                    if (selected) colors.primary else colors.elevated,
                                    CircleShape,
                                )
                                .border(OrbitSpacing.hairline, colors.hairline, CircleShape)
                                .clickable { switchToSlot(slot) }
                                .padding(horizontal = 10.dp, vertical = 4.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text(
                                text = stringResource(R.string.w2_tools_term_slot_label, slot.toInt()),
                                style = typography.codeMedium,
                                color = if (selected) colors.onPrimary else colors.fgSecondary,
                                maxLines = 1,
                            )
                        }
                    }

                    // Spawn new shell in active slot
                    Box(
                        modifier = Modifier
                            .size(if (isCompactLandscape) 32.dp else 36.dp)
                            .clip(CircleShape)
                            .background(colors.elevated, CircleShape)
                            .border(OrbitSpacing.hairline, colors.hairline, CircleShape)
                            .clickable { spawnInActiveSlot() },
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.Plus,
                            contentDescription = stringResource(R.string.w2_tools_term_new_shell_a11y),
                            tint = colors.fgPrimary,
                            size = 15.dp,
                        )
                    }

                    // In compact landscape, keep PTY tabs inline in the single header row to maximize rows
                    if (isCompactLandscape && terminals.isNotEmpty()) {
                        terminals.forEachIndexed { idx, term ->
                            val isActive = term.terminalId == resolvedAttachedTerminalId ||
                                (resolvedAttachedTerminalId == null && idx == 0)
                            val chipLabel = formatPtyChipLabel(term, idx)
                            TerminalSessionChip(
                                label = chipLabel,
                                isActive = isActive,
                                compact = true,
                                onSelect = { attachInActiveSlot(term.terminalId) },
                                onRequestKill = { killConfirmTarget = term to chipLabel },
                            )
                        }
                    }

                    if (effectiveScreen != null) {
                        Text(
                            text = "${effectiveScreen.cols}×${effectiveScreen.rows}",
                            style = typography.meta,
                            color = colors.fgMuted,
                            modifier = Modifier.padding(start = OrbitSpacing.xs),
                        )
                    }
                }

                // Copy Buffer
                Row(
                    modifier = Modifier
                        .heightIn(min = if (isCompactLandscape) 32.dp else 36.dp)
                        .clip(CircleShape)
                        .background(colors.elevated, CircleShape)
                        .border(OrbitSpacing.hairline, colors.hairline, CircleShape)
                        .clickable {
                            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                            cm?.setPrimaryClip(ClipData.newPlainText("terminal_output", visibleSnapshotText))
                            haptics.perform(OrbitHapticTier.SELECTION)
                            copiedFeedback = true
                            onCopiedOutput()
                            scope.launch {
                                delay(1400L)
                                copiedFeedback = false
                            }
                        }
                        .padding(horizontal = 10.dp, vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    OrbitLucideIcon(
                        iconRes = if (copiedFeedback) OrbitLucideIcons.Check else OrbitLucideIcons.Copy,
                        contentDescription = stringResource(R.string.w2_tools_term_copy),
                        tint = if (copiedFeedback) colors.directAdded else colors.fgSecondary,
                        size = 14.dp,
                    )
                    if (!isCompactLandscape) {
                        Text(
                            text = stringResource(
                                if (copiedFeedback) R.string.w2_tools_term_copied else R.string.w2_tools_term_copy,
                            ),
                            style = typography.metaMedium,
                            color = if (copiedFeedback) colors.directAdded else colors.fgPrimary,
                            maxLines = 1,
                        )
                    }
                }

                // Quote into Composer
                Row(
                    modifier = Modifier
                        .heightIn(min = if (isCompactLandscape) 32.dp else 36.dp)
                        .clip(CircleShape)
                        .background(colors.elevated, CircleShape)
                        .border(OrbitSpacing.hairline, colors.warning.copy(alpha = 0.55f), CircleShape)
                        .clickable {
                            haptics.perform(OrbitHapticTier.ACTION)
                            onQuoteTerminal()
                        }
                        .padding(horizontal = 10.dp, vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.Quote,
                        contentDescription = stringResource(R.string.w2_tools_term_quote),
                        tint = colors.warning,
                        size = 14.dp,
                    )
                    if (!isCompactLandscape) {
                        Text(
                            text = stringResource(R.string.w2_tools_term_quote),
                            style = typography.metaSemiBold,
                            color = colors.warning,
                            maxLines = 1,
                        )
                    }
                }

                Box(
                    modifier = Modifier
                        .size(if (isCompactLandscape) 32.dp else 36.dp)
                        .clip(CircleShape)
                        .background(colors.subtleFill, CircleShape)
                        .clickable {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            onDismiss()
                        },
                    contentAlignment = Alignment.Center,
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.X,
                        contentDescription = stringResource(R.string.nav_close),
                        tint = colors.fgSecondary,
                        size = 15.dp,
                    )
                }
            }

            // Portrait PTY Session Tabs Row (distinct titles + confirm-before-kill)
            if (!isCompactLandscape && terminals.isNotEmpty()) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .horizontalScroll(rememberScrollState())
                        .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.xs),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                ) {
                    terminals.forEachIndexed { idx, term ->
                        val isActive = term.terminalId == resolvedAttachedTerminalId ||
                            (resolvedAttachedTerminalId == null && idx == 0)
                        val chipLabel = formatPtyChipLabel(term, idx)
                        TerminalSessionChip(
                            label = chipLabel,
                            isActive = isActive,
                            compact = false,
                            onSelect = { attachInActiveSlot(term.terminalId) },
                            onRequestKill = { killConfirmTarget = term to chipLabel },
                        )
                    }
                }
            }

            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

            // Dynamic Pixel-Measured ANSI PTY Canvas with Real Scrollback + Sheet-Safe Nested Scroll (`H-35`, `H-42`)
            val termBg = if (colors.isDark) colors.code else Color(0xFF0E1015)
            val defaultTermFg = Color(0xFFE6E8EE)
            val padPx = with(density) { (OrbitSpacing.md * 2).toPx() }

            Box(
                modifier = Modifier
                    .weight(1f)
                    .fillMaxWidth()
                    .padding(
                        horizontal = OrbitSpacing.lg,
                        vertical = if (isCompactLandscape) 4.dp else OrbitSpacing.sm,
                    )
                    .clip(RoundedCornerShape(OrbitSpacing.md))
                    .clickable(enabled = raw) { focusRequest++ }
                    .background(termBg, RoundedCornerShape(OrbitSpacing.md))
                    .border(OrbitSpacing.hairline, colors.hairline, RoundedCornerShape(OrbitSpacing.md))
                    .onSizeChanged { size ->
                        val usableW = (size.width - padPx).coerceAtLeast(120f)
                        val usableH = (size.height - padPx).coerceAtLeast(80f)
                        val (charW, rowH) = cellMetrics
                        val cols = (usableW / charW).toInt().coerceIn(24, 240)
                        val rows = (usableH / rowH).toInt().coerceIn(6, 120)
                        if (cols != measuredCols || rows != measuredRows) {
                            measuredCols = cols
                            measuredRows = rows
                            val activeStore = resolvedStore
                            val hid = activeHostId
                            if (activeStore != null && hid != null && activeSlot != 1u.toUByte()) {
                                scope.launch {
                                    activeStore.runScopedCoreRpc(hostId = hid) { core, resolvedHid ->
                                        core.resizeTerminalSlot(resolvedHid, activeSlot, cols.toUShort(), rows.toUShort())
                                    }
                                }
                            } else {
                                onViewportMeasured(cols, rows)
                            }
                        }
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
                            tint = Color(0xFF8E929E),
                            size = 24.dp,
                        )
                        Text(
                            text = stringResource(R.string.w2_tools_term_empty, activeSlot.toInt()),
                            style = typography.code,
                            color = Color(0xFF8E929E),
                        )
                        Box(
                            modifier = Modifier
                                .heightIn(min = 36.dp)
                                .clip(CircleShape)
                                .background(colors.primary, CircleShape)
                                .clickable { spawnInActiveSlot() }
                                .padding(horizontal = OrbitSpacing.lg, vertical = 6.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text(
                                text = stringResource(R.string.w2_tools_term_spawn_shell),
                                style = typography.metaSemiBold,
                                color = colors.onPrimary,
                            )
                        }
                    }
                } else {
                    // Sheet-safe direct vertical LazyColumn with synchronized horizontal pan (`H-35`, `P0-3`)
                    LazyColumn(
                        state = listState,
                        modifier = Modifier
                            .fillMaxSize()
                            .orbitSyncedHorizontalPanContainer(terminalPanState),
                    ) {
                        // 1. Prepend Real Scrollback History Lines above Active ANSI Viewport (`H-42`)
                        if (scrollbackLines.isNotEmpty()) {
                            itemsIndexed(
                                items = scrollbackLines,
                                key = { idx, _ -> "sb:$idx" },
                                contentType = { _, _ -> "term_scrollback" },
                            ) { _, sbLine ->
                                TerminalScrollbackRow(
                                    text = sbLine.ifEmpty { " " },
                                    fgColor = defaultTermFg.copy(alpha = 0.84f),
                                    horizontalPanState = terminalPanState,
                                )
                            }
                        }

                        // 2. Active ANSI Viewport Rows with index-disambiguated keys (`P1-9`)
                        itemsIndexed(
                            items = viewportRows,
                            key = { idx, row -> "vr:${row.rowIndex}:$idx" },
                            contentType = { _, _ -> "term_active_row" },
                        ) { _, row ->
                            val isCursorRow = effectiveScreen != null && row.rowIndex == effectiveScreen.cursorRow
                            val cursorCol = if (isCursorRow) effectiveScreen?.cursorCol?.toInt() ?: -1 else -1
                            TerminalActiveRow(
                                row = row,
                                defaultFg = defaultTermFg,
                                defaultBg = termBg,
                                cursorCol = cursorCol,
                                cursorAccent = colors.primary,
                                cursorText = colors.onPrimary,
                                horizontalPanState = terminalPanState,
                            )
                        }
                    }

                    // Jump-to-bottom pill when scrolled up into scrollback
                    if (isScrolledUp) {
                        Row(
                            modifier = Modifier
                                .align(Alignment.BottomEnd)
                                .padding(4.dp)
                                .heightIn(min = 32.dp)
                                .clip(CircleShape)
                                .background(colors.primary, CircleShape)
                                .clickable {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    scope.launch {
                                        if (totalRowCount > 0) {
                                            listState.animateScrollToItem(totalRowCount - 1)
                                        }
                                    }
                                }
                                .padding(horizontal = 10.dp, vertical = 4.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(4.dp),
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.ArrowDown,
                                contentDescription = null,
                                tint = colors.onPrimary,
                                size = 13.dp,
                            )
                            Text(
                                text = stringResource(R.string.w2_tools_term_jump_bottom),
                                style = typography.metaSemiBold,
                                color = colors.onPrimary,
                            )
                        }
                    }
                }
            }

            // Compact VT100 Accessory Keybar (single compact row in landscape!) + Draft-Preserving Raw/Line Toggle
            val keyHeight = if (isCompactLandscape) 34.dp else 40.dp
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
                    modifier = Modifier
                        .heightIn(min = keyHeight)
                        .clip(CircleShape)
                        .background(if (raw) colors.primary else colors.elevated, CircleShape)
                        .border(OrbitSpacing.hairline, colors.hairline, CircleShape)
                        .clickable {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            if (!raw) {
                                // Entering Raw mode: preserve pending line-mode draft (`H-42`)
                                savedLineDraft = inputLine
                                raw = true
                                inputLine = ""
                            } else {
                                // Returning to Line mode: restore saved line draft verbatim (`H-42`)
                                raw = false
                                inputLine = savedLineDraft
                            }
                            stickyCtrl = false
                            stickyAlt = false
                            saveCurrentSlotState()
                        }
                        .padding(horizontal = 12.dp, vertical = 4.dp),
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
                    val keyShape = RoundedCornerShape(OrbitSpacing.sm)
                    Box(
                        modifier = Modifier
                            .heightIn(min = keyHeight)
                            .clip(keyShape)
                            .background(
                                if (latched) colors.primary else colors.elevated,
                                keyShape,
                            )
                            .border(OrbitSpacing.hairline, colors.hairline, keyShape)
                            .clickable {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                when {
                                    key.isStickyCtrl -> stickyCtrl = !stickyCtrl
                                    key.isStickyAlt -> stickyAlt = !stickyAlt
                                    key.sequence != null -> {
                                        dispatchSlotBytes(
                                            OrbitVt100Encoder.encodeDeveloperKey(
                                                sequence = key.sequence,
                                                ctrlLatched = stickyCtrl,
                                                altLatched = stickyAlt,
                                            ),
                                        )
                                        stickyCtrl = false
                                        stickyAlt = false
                                    }
                                }
                            }
                            .padding(
                                horizontal = if (isCompactLandscape) 9.dp else OrbitSpacing.md,
                                vertical = 4.dp,
                            ),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            text = key.label,
                            style = typography.codeMedium,
                            color = if (latched) colors.onPrimary else colors.fgPrimary,
                        )
                    }
                }
            }

            if (raw) {
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = if (isCompactLandscape) 36.dp else 44.dp)
                        .clickable { focusRequest++ }
                        .padding(horizontal = OrbitSpacing.lg, vertical = 4.dp),
                    contentAlignment = Alignment.CenterStart,
                ) {
                    RawTerminalInputBridge(
                        focusTrigger = focusRequest,
                        ctrlLatched = stickyCtrl,
                        altLatched = stickyAlt,
                        onSendBytes = { dispatchSlotBytes(it) },
                        onModifiersCleared = {
                            stickyCtrl = false
                            stickyAlt = false
                        },
                        modifier = Modifier.size(1.dp),
                    )
                    Text(
                        text = stringResource(R.string.terminal_raw_hint),
                        style = typography.meta,
                        color = colors.fgMuted,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            } else {
                // Direct Shell Line Input Row (draft preserved across Raw/Line toggles)
                val inputShape = RoundedCornerShape(OrbitSpacing.md)
                val inputRowHeight = if (isCompactLandscape) 38.dp else 44.dp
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
                    Box(
                        modifier = Modifier
                            .weight(1f)
                            .heightIn(min = inputRowHeight)
                            .clip(inputShape)
                            .background(colors.elevated, inputShape)
                            .border(OrbitSpacing.hairline, colors.hairline, inputShape)
                            .padding(horizontal = OrbitSpacing.md, vertical = 8.dp),
                        contentAlignment = Alignment.CenterStart,
                    ) {
                        if (inputLine.isEmpty()) {
                            val hint = when {
                                stickyCtrl && stickyAlt -> stringResource(R.string.w2_tools_term_ctrl_alt_hint)
                                stickyCtrl -> stringResource(R.string.w2_tools_term_ctrl_hint)
                                stickyAlt -> stringResource(R.string.w2_tools_term_alt_hint)
                                else -> stringResource(R.string.w2_tools_term_cmd_hint)
                            }
                            Text(
                                text = hint,
                                style = typography.code,
                                color = if (stickyCtrl || stickyAlt) colors.primary else colors.fgMuted,
                                maxLines = 1,
                            )
                        }
                        BasicTextField(
                            value = inputLine,
                            onValueChange = { next ->
                                if ((stickyCtrl || stickyAlt) && next.length == 1 && inputLine.isEmpty()) {
                                    val encoded = OrbitVt100Encoder.encodeCommittedText(
                                        input = next,
                                        ctrlLatched = stickyCtrl,
                                        altLatched = stickyAlt,
                                    )
                                    dispatchSlotBytes(encoded)
                                    stickyCtrl = false
                                    stickyAlt = false
                                    inputLine = ""
                                    savedLineDraft = ""
                                } else {
                                    inputLine = next
                                    savedLineDraft = next
                                }
                            },
                            textStyle = typography.code.copy(color = colors.fgPrimary),
                            cursorBrush = SolidColor(colors.primary),
                            singleLine = true,
                            keyboardOptions = KeyboardOptions(
                                capitalization = KeyboardCapitalization.None,
                                autoCorrectEnabled = false,
                                keyboardType = KeyboardType.Ascii,
                                imeAction = ImeAction.Send,
                            ),
                            keyboardActions = KeyboardActions(
                                onSend = {
                                    dispatchSlotKeys("$inputLine\r")
                                    inputLine = ""
                                    savedLineDraft = ""
                                    saveCurrentSlotState()
                                },
                            ),
                            modifier = Modifier.fillMaxWidth(),
                        )
                    }

                    Box(
                        modifier = Modifier
                            .size(inputRowHeight)
                            .clip(inputShape)
                            .background(colors.primary, inputShape)
                            .clickable {
                                haptics.perform(OrbitHapticTier.ACTION)
                                dispatchSlotKeys("$inputLine\r")
                                inputLine = ""
                                savedLineDraft = ""
                                saveCurrentSlotState()
                            },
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
    val minH = if (compact) 32.dp else 36.dp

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
                .clickable(onClick = onSelect)
                .padding(start = 10.dp, end = 4.dp),
            contentAlignment = Alignment.Center,
        ) {
            Text(
                text = label,
                style = typography.codeMedium,
                color = if (isActive) colors.fgPrimary else colors.fgSecondary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.widthIn(max = 156.dp),
            )
        }
        Box(
            modifier = Modifier
                .size(minH)
                .clickable(onClick = onRequestKill),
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
    row: FfiTerminalRow,
    defaultFg: Color,
    defaultBg: Color,
    cursorCol: Int,
    cursorAccent: Color,
    cursorText: Color,
    horizontalPanState: OrbitSyncedHorizontalPanState,
) {
    val styled = remember(row, defaultFg, defaultBg, cursorCol, cursorAccent, cursorText) {
        buildTerminalRowString(
            row = row,
            defaultFg = defaultFg,
            defaultBg = defaultBg,
            cursorCol = cursorCol,
            cursorAccent = cursorAccent,
            cursorText = cursorText,
        )
    }
    Box(
        modifier = Modifier
            .fillMaxWidth()
            .orbitSyncedHorizontalPanViewport(horizontalPanState),
    ) {
        Text(
            text = styled,
            style = OrbitTheme.typography.code,
            maxLines = 1,
            softWrap = false,
        )
    }
}

private fun buildTerminalRowString(
    row: FfiTerminalRow,
    defaultFg: Color,
    defaultBg: Color,
    cursorCol: Int,
    cursorAccent: Color,
    cursorText: Color,
): AnnotatedString = buildAnnotatedString {
    var colOffset = 0
    row.spans.forEach { sp ->
        val rawFg = parseHexColor(sp.fgHex, defaultFg)
        val rawBg = sp.bgHex?.let { parseHexColor(it, defaultBg) } ?: Color.Transparent
        val fg = if (sp.inverse) (if (rawBg == Color.Transparent) defaultBg else rawBg) else rawFg
        val bg = if (sp.inverse) rawFg else rawBg
        val baseStyle = SpanStyle(
            color = fg,
            background = bg,
            fontWeight = if (sp.bold) FontWeight.Bold else FontWeight.Normal,
            textDecoration = if (sp.underline) TextDecoration.Underline else TextDecoration.None,
        )

        val endCol = colOffset + sp.text.length
        if (cursorCol in colOffset until endCol && sp.text.isNotEmpty()) {
            val localIdx = cursorCol - colOffset
            if (localIdx > 0) {
                pushStyle(baseStyle)
                append(sp.text.substring(0, localIdx))
                pop()
            }
            pushStyle(
                baseStyle.copy(
                    color = cursorText,
                    background = cursorAccent,
                ),
            )
            append(sp.text[localIdx])
            pop()
            if (localIdx + 1 < sp.text.length) {
                pushStyle(baseStyle)
                append(sp.text.substring(localIdx + 1))
                pop()
            }
        } else {
            pushStyle(baseStyle)
            append(sp.text)
            pop()
        }
        colOffset = endCol
    }
    if (cursorCol >= colOffset && cursorCol >= 0) {
        pushStyle(SpanStyle(color = cursorText, background = cursorAccent))
        append(" ")
        pop()
    }
}
