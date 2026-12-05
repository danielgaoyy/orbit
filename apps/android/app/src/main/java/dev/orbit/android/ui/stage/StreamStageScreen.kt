package dev.orbit.android.ui.stage

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.graphics.Color as AndroidColor
import android.os.SystemClock
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.material3.pulltorefresh.PullToRefreshDefaults
import androidx.compose.material3.pulltorefresh.rememberPullToRefreshState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.layout.positionInWindow
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitScopedOutcome
import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.store.PlanApprovalReducer
import dev.orbit.android.store.StageDeltaReducer
import dev.orbit.android.store.StagePrependOutcome
import dev.orbit.android.store.highlightWorkspaceCode
import dev.orbit.android.store.isForegroundRunning
import dev.orbit.android.store.isSessionInFlight
import dev.orbit.android.store.loadOlderStagePrependParity
import dev.orbit.android.store.readWorkspaceFileChunk
import dev.orbit.android.ui.composer.OmniComposer
import dev.orbit.android.ui.sheets.orbitSyncedHorizontalPanContainer
import dev.orbit.android.ui.sheets.orbitSyncedHorizontalPanViewport
import dev.orbit.android.ui.sheets.rememberOrbitSyncedHorizontalPanState
import dev.orbit.android.ui.shell.OrbitFoldablePosture
import dev.orbit.android.ui.theme.OrbitCompactDropdownMenu
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitMenuOptionRow
import dev.orbit.android.ui.theme.OrbitMenuScrollContainer
import dev.orbit.android.ui.theme.OrbitMenuSectionHeader
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitSubagentAvatar
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.rememberReducedMotion
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import uniffi.orbit_ffi_uniffi.FfiAgentCard
import uniffi.orbit_ffi_uniffi.FfiConditionalTimerState
import uniffi.orbit_ffi_uniffi.FfiConnectionState
import uniffi.orbit_ffi_uniffi.FfiGoalStatus
import uniffi.orbit_ffi_uniffi.FfiHighlightedCode
import uniffi.orbit_ffi_uniffi.FfiHighlightedLine
import uniffi.orbit_ffi_uniffi.FfiTimelineItem
import uniffi.orbit_ffi_uniffi.FfiWorkspaceFile
import kotlin.math.abs

@Immutable
private data class RewindDialogRequest(
    val hostId: String,
    val agentId: String,
    val toSeq: ULong,
    val promptText: String,
)

@Immutable
internal data class MathLightboxRequest(
    val tex: String,
    val mathMl: String,
)

@Immutable
internal data class StageFilePreviewRequest(
    val hostId: String,
    val cwd: String,
    val path: String,
    val startLine: Int?,
    val endLine: Int?,
)

@Immutable
private data class PendingOlderAnchor(
    val hostId: String,
    val agentId: String,
    val anchorKey: String,
    val scrollOffset: Int,
    val initialFirstRowKey: String?,
    val initialTurnCount: Int,
    val initialOldestSeq: ULong,
    val isAwaitingRemote: Boolean,
)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun StreamStageScreen(
    ui: OrbitUiState,
    store: OrbitAndroidStore,
    tabletop: OrbitFoldablePosture.TabletopSplit?,
    inlineTerminalOpen: Boolean,
    onOpenContextPicker: () -> Unit,
    onOpenModelSelector: () -> Unit,
    onOpenDiffForFile: (String?) -> Unit,
    onOpenPairSheet: () -> Unit,
    onOpenTerminal: () -> Unit = {},
    onOpenSettings: () -> Unit = {},
    onOpenSideQuestion: () -> Unit = {},
    onOpenAutomations: () -> Unit = {},
    onOpenWorkspaceBoard: () -> Unit = {},
    onOpenArchived: () -> Unit = {},
    onOpenForkDialog: () -> Unit = {},
    onExportTranscript: () -> Unit = {},
    modifier: Modifier = Modifier,
    onOpenWorkspaceFile: ((String, Int?, Int?) -> Unit)? = null,
    onInspectSubagent: ((SubagentInspectorTarget) -> Unit)? = null,
    onScrolledFromTopChanged: ((Boolean) -> Unit)? = null,
    isForegroundModalActive: Boolean = false,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val haptics = LocalHapticFeedback.current
    val uriHandler = LocalUriHandler.current
    val externalLinkOpener = LocalExternalLinkOpener.current
    val scope = rememberCoroutineScope()
    val pullRefreshState = rememberPullToRefreshState()
    val focusManager = LocalFocusManager.current
    val keyboardController = LocalSoftwareKeyboardController.current
    val density = LocalDensity.current

    // Local prepend overlay keeps fast `loadOlderStagePrependParity` results mounted immediately
    // until `ui.agentStage` catches up to or advances past the overlay revision/turn count.
    var prependedOverlay by remember(ui.selectedHostId, ui.selectedAgentId) {
        mutableStateOf<StagePrependOutcome?>(null)
    }
    LaunchedEffect(ui.agentStage?.revision, ui.agentStage?.turns?.size, prependedOverlay?.stage?.revision) {
        val overlay = prependedOverlay ?: return@LaunchedEffect
        val storeStage = ui.agentStage ?: return@LaunchedEffect
        if (storeStage.revision > overlay.stage.revision ||
            (storeStage.revision == overlay.stage.revision && storeStage.turns.size >= overlay.stage.turns.size)
        ) {
            prependedOverlay = null
        }
    }

    val stage = if (ui.isNewSessionMode) {
        null
    } else {
        val overlay = prependedOverlay
        val storeStage = ui.agentStage
        if (overlay != null &&
            (storeStage == null ||
                (overlay.stage.revision >= storeStage.revision &&
                    overlay.stage.turns.size >= storeStage.turns.size))
        ) {
            overlay.stage
        } else {
            storeStage
        }
    }

    val effectiveHasOlderHistory = remember(
        ui.stageHasOlderTurns,
        ui.stageOldestLoadedSeq,
        prependedOverlay,
        stage,
    ) {
        val overlay = prependedOverlay
        val baseHasOlder = if (overlay != null) {
            StageDeltaReducer.hasOlderHistory(overlay.hasOlderTurns, overlay.hasOlderHistory)
        } else {
            ui.stageHasOlderTurns
        }
        val oldestSeq = overlay?.oldestLoadedSeq ?: ui.stageOldestLoadedSeq
        StageDeltaReducer.hasOlderHistory(
            hasOlderTurns = baseHasOlder,
            hasOlderHistory = baseHasOlder,
            outlineProvesOlder = StageDeltaReducer.outlineProvesOlder(stage, oldestSeq),
        )
    }

    val turns = stage?.turns.orEmpty()
    val isActiveAgentRunning = ui.isActiveAgentRunning

    val mergedPermissions = remember(stage?.pendingPermissions, ui.demoPermissions) {
        stage?.pendingPermissions.orEmpty() + ui.demoPermissions
    }
    val mergedQuestions = remember(stage?.pendingQuestions, ui.demoQuestions) {
        stage?.pendingQuestions.orEmpty() + ui.demoQuestions
    }
    val activeDecisionCount = mergedPermissions.size + mergedQuestions.size

    val activeTurnKey = remember(
        turns,
        ui.activeAgent,
        mergedPermissions.size,
        mergedQuestions.size,
        prependedOverlay?.activeTurnKey,
    ) {
        resolveActiveTurnKey(
            turns = turns,
            activeAgent = ui.activeAgent,
            hasPendingPermissions = mergedPermissions.isNotEmpty(),
            hasPendingQuestions = mergedQuestions.isNotEmpty(),
            serverActiveTurnKey = prependedOverlay?.activeTurnKey,
        )
    }

    // Row-flattened virtualized stage (`H-09`)
    val stageRows = remember(turns, activeTurnKey, isActiveAgentRunning) {
        projectTurnsToStageRows(
            turns = turns,
            activeTurnKey = activeTurnKey,
            isAgentBusy = isActiveAgentRunning,
        )
    }

    // Background lineage / timers / goals for Foreground Suppression (`H-20`)
    val currentHostId = ui.selectedHostId.orEmpty()
    val currentAgentId = ui.selectedAgentId.orEmpty()
    val childSubagents = remember(ui.hostDetail, ui.hostDetailsByHostId, currentAgentId, currentHostId) {
        resolveManagedChildSubagents(ui, currentHostId, currentAgentId)
    }
    val awaitingSubagents = remember(childSubagents) {
        childSubagents.filter { it.agent.isAwaitingPermission && it.agent.archivedAtRfc3339 == null }
    }
    val runningSubagents = remember(childSubagents) {
        childSubagents.filter {
            it.agent.archivedAtRfc3339 == null &&
                it.agent.isSessionInFlight() &&
                !it.agent.isAwaitingPermission
        }
    }
    val armedTimersCount = remember(ui.hostDetail?.conditionalTimers, currentAgentId) {
        if (currentAgentId.isBlank()) 0
        else ui.hostDetail?.conditionalTimers.orEmpty().count {
            it.agentId == currentAgentId && it.state == FfiConditionalTimerState.ARMED
        }
    }
    val activeGoalRunning = remember(ui.hostDetail?.goalRuns, currentAgentId) {
        if (currentAgentId.isBlank()) false
        else ui.hostDetail?.goalRuns.orEmpty().any {
            it.agentId == currentAgentId &&
                (it.status == FfiGoalStatus.RUNNING || it.status == FfiGoalStatus.VERIFYING)
        }
    }
    val showBackgroundActivityWave = !isActiveAgentRunning &&
        (runningSubagents.isNotEmpty() || armedTimersCount > 0 || activeGoalRunning)

    val listState = rememberLazyListState()

    // Modal state for Image Gallery (`H-16`), Rewind (`H-15`), Math Lightbox (`H-18`), File Link Fallback (`H-14`)
    var galleryRequest by remember { mutableStateOf<PromptGalleryRequest?>(null) }
    var rewindRequest by remember { mutableStateOf<RewindDialogRequest?>(null) }
    var mathLightbox by remember { mutableStateOf<MathLightboxRequest?>(null) }
    var inlineFilePreview by remember { mutableStateOf<StageFilePreviewRequest?>(null) }

    val openWorkspaceFileEffective: (String, Int?, Int?) -> Unit = remember(
        onOpenWorkspaceFile,
        currentHostId,
        ui.activeCwd,
    ) {
        { path, startLine, endLine ->
            if (onOpenWorkspaceFile != null) {
                onOpenWorkspaceFile(path, startLine, endLine)
            } else if (currentHostId.isNotBlank()) {
                inlineFilePreview = StageFilePreviewRequest(
                    hostId = currentHostId,
                    cwd = ui.activeCwd,
                    path = path,
                    startLine = startLine,
                    endLine = endLine,
                )
            }
        }
    }

    val toolbarArgb = colors.canvas.toArgb()
    val stageLinkHandler: (String) -> Unit = remember(
        ui.activeCwd,
        ui.workspaceFiles,
        uriHandler,
        externalLinkOpener,
        openWorkspaceFileEffective,
        context,
        colors.isDark,
        toolbarArgb,
        store,
    ) {
        { rawHref ->
            openStageLink(
                rawHref = rawHref,
                activeCwd = ui.activeCwd,
                workspaceFiles = ui.workspaceFiles,
                uriHandler = uriHandler,
                onOpenWorkspaceFile = openWorkspaceFileEffective,
                onCopyFallback = { fallback ->
                    val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                    cm?.setPrimaryClip(ClipData.newPlainText("orbit_link", fallback))
                    store.showToast(context.getString(R.string.stage_w1_copied_link))
                },
                onOpenExternalUrl = { url ->
                    externalLinkOpener?.invoke(url, OrbitExternalLinkMode.SMART)
                        ?: openExternalLink(
                            context = context,
                            rawUrl = url,
                            isDark = colors.isDark,
                            toolbarColorArgb = toolbarArgb,
                            mode = OrbitExternalLinkMode.SMART,
                        )
                },
            )
        }
    }

    // -------------------------------------------------------------------------
    // 1-Screen Auto-Prefetch, Pixel-Locked Anchor Stability & User-Drag IME Guard (`H-10`, `H-61`)
    // -------------------------------------------------------------------------
    var isLoadingOlderLocal by remember(ui.selectedHostId, ui.selectedAgentId) { mutableStateOf(false) }
    val isLoadingOlder = isLoadingOlderLocal || ui.isLoadingOlderTurns
    var userArmedOlderPrefetch by remember(ui.selectedHostId, ui.selectedAgentId) { mutableStateOf(false) }
    var disarmedAtTopAfterRestore by remember(ui.selectedHostId, ui.selectedAgentId) { mutableStateOf(false) }
    var pendingFallbackAnchor by remember(ui.selectedHostId, ui.selectedAgentId) {
        mutableStateOf<PendingOlderAnchor?>(null)
    }
    var lastNoProgressOldestSeq by remember(ui.selectedHostId, ui.selectedAgentId) {
        mutableStateOf<ULong?>(null)
    }
    var lastNoProgressFirstTurnKey by remember(ui.selectedHostId, ui.selectedAgentId) {
        mutableStateOf<String?>(null)
    }
    var nextPrefetchAllowedAtMs by remember(ui.selectedHostId, ui.selectedAgentId) {
        mutableLongStateOf(0L)
    }
    var consecutiveNoProgressCount by remember(ui.selectedHostId, ui.selectedAgentId) {
        mutableIntStateOf(0)
    }
    var autoLoadsInCurrentArm by remember(ui.selectedHostId, ui.selectedAgentId) {
        mutableIntStateOf(0)
    }
    var activeOlderLoadToken by remember(ui.selectedHostId, ui.selectedAgentId) {
        mutableLongStateOf(0L)
    }

    val latestStageRows by rememberUpdatedState(stageRows)
    val latestStage by rememberUpdatedState(stage)
    val latestHasOlder by rememberUpdatedState(effectiveHasOlderHistory)
    val latestAuxRev by rememberUpdatedState(prependedOverlay?.auxRevision ?: ui.stageAuxRevision)
    val latestSelectedHostId by rememberUpdatedState(ui.selectedHostId)
    val latestSelectedAgentId by rememberUpdatedState(ui.selectedAgentId)
    val latestOldestLoadedSeq by rememberUpdatedState(ui.stageOldestLoadedSeq)

    val stageNestedScrollConnection = remember(
        focusManager,
        keyboardController,
        ui.selectedHostId,
        ui.selectedAgentId,
    ) {
        object : NestedScrollConnection {
            override fun onPreScroll(available: Offset, source: NestedScrollSource): Offset {
                if (source == NestedScrollSource.UserInput) {
                    // ONLY dismiss keyboard on genuine user-initiated scroll (`H-61`) — NEVER
                    // during programmatic scrollToItem / animateScrollToItem auto-follow!
                    if (abs(available.y) > 2f) {
                        focusManager.clearFocus()
                        keyboardController?.hide()
                    }
                    if (available.y > 0f) {
                        // User dragging downward (scrolling upward toward older turns)
                        val nowMs = SystemClock.elapsedRealtime()
                        if (nowMs >= nextPrefetchAllowedAtMs) {
                            if (!userArmedOlderPrefetch) {
                                autoLoadsInCurrentArm = 0
                            }
                            userArmedOlderPrefetch = true
                        }
                        disarmedAtTopAfterRestore = false
                    } else if (available.y < -4f) {
                        disarmedAtTopAfterRestore = false
                    }
                }
                return Offset.Zero
            }
        }
    }

    fun recordNoProgressBackoff(oldestSeq: ULong, firstTurnKey: String?) {
        userArmedOlderPrefetch = false
        consecutiveNoProgressCount += 1
        val cooldownMs = (2_000L shl (consecutiveNoProgressCount - 1).coerceAtMost(2))
            .coerceAtMost(8_000L)
        lastNoProgressOldestSeq = oldestSeq
        lastNoProgressFirstTurnKey = firstTurnKey
        nextPrefetchAllowedAtMs = SystemClock.elapsedRealtime() + cooldownMs
    }

    fun clearNoProgressBackoff() {
        consecutiveNoProgressCount = 0
        lastNoProgressOldestSeq = null
        lastNoProgressFirstTurnKey = null
        nextPrefetchAllowedAtMs = 0L
    }

    fun triggerLoadOlder(autoContinuationCount: Int = 0) {
        val activeStage = latestStage ?: return
        val expectedHostId = latestSelectedHostId ?: return
        val expectedAgentId = latestSelectedAgentId ?: return
        if (isLoadingOlderLocal || ui.isLoadingOlderTurns || pendingFallbackAnchor != null || !latestHasOlder) return
        val rowsBefore = latestStageRows
        if (rowsBefore.isEmpty()) return

        val preRowCount = rowsBefore.size
        val preTurnCount = activeStage.turns.size
        val preFirstTurnKey = activeStage.turns.firstOrNull()?.key
        val preFirstRowKey = rowsBefore.firstOrNull()?.stableKey
        val preOldestSeq = latestOldestLoadedSeq
        val nowMs = SystemClock.elapsedRealtime()
        if (autoContinuationCount == 0 &&
            preOldestSeq == lastNoProgressOldestSeq &&
            preFirstTurnKey == lastNoProgressFirstTurnKey &&
            nowMs < nextPrefetchAllowedAtMs
        ) {
            userArmedOlderPrefetch = false
            return
        }

        val visibleItems = listState.layoutInfo.visibleItemsInfo
        val firstRowInfo = visibleItems.firstOrNull { info ->
            rowsBefore.any { it.stableKey == info.key }
        }
        val anchorKey = (firstRowInfo?.key as? String)
            ?: rowsBefore.getOrNull(listState.firstVisibleItemIndex.coerceIn(0, rowsBefore.lastIndex))?.stableKey
            ?: return
        val anchorViewportOffset = firstRowInfo?.offset ?: -listState.firstVisibleItemScrollOffset
        val anchorScrollOffset = listState.firstVisibleItemScrollOffset

        val loadToken = activeOlderLoadToken + 1L
        activeOlderLoadToken = loadToken
        isLoadingOlderLocal = true
        scope.launch {
            var shouldContinueNext = false
            try {
                val result = store.loadOlderStagePrependParity(
                    hostId = expectedHostId,
                    agentId = expectedAgentId,
                    currentStage = activeStage,
                    sinceAuxRevision = latestAuxRev,
                    limitEvents = 48u,
                )
                // Never mutate state or scroll if user switched sessions while suspended (`P0-2`)
                if (latestSelectedHostId != expectedHostId || latestSelectedAgentId != expectedAgentId) {
                    return@launch
                }

                val outcome = result.outcome
                when {
                    outcome != null && outcome.madeHeadProgress -> {
                        prependedOverlay = outcome
                        // Wait one frame for LazyColumn layout to settle with prepended rows
                        withFrameNanos { }
                        if (latestSelectedHostId != expectedHostId || latestSelectedAgentId != expectedAgentId) {
                            return@launch
                        }
                        val updatedRows = latestStageRows
                        val newIndex = updatedRows.indexOfFirst { it.stableKey == anchorKey }
                        if (newIndex >= 0) {
                            val currentVisible = listState.layoutInfo.visibleItemsInfo
                                .firstOrNull { it.key == anchorKey }
                            if (currentVisible != null) {
                                val pixelDrift = currentVisible.offset - anchorViewportOffset
                                if (abs(pixelDrift) > 1) {
                                    listState.scrollBy(pixelDrift.toFloat())
                                }
                            } else {
                                listState.scrollToItem(newIndex, anchorScrollOffset)
                            }
                        }

                        if (listState.firstVisibleItemIndex == 0 && listState.firstVisibleItemScrollOffset == 0) {
                            disarmedAtTopAfterRestore = true
                            userArmedOlderPrefetch = false
                        }

                        val mergedCompletelyIntoTurn0 = updatedRows.size == preRowCount &&
                            outcome.stage.turns.firstOrNull()?.key == preFirstTurnKey
                        if (!mergedCompletelyIntoTurn0) {
                            clearNoProgressBackoff()
                            autoLoadsInCurrentArm += 1
                            if (autoLoadsInCurrentArm >= 2) {
                                userArmedOlderPrefetch = false
                            }
                        } else if (outcome.hasOlderHistory && autoContinuationCount < 2) {
                            shouldContinueNext = true
                        } else {
                            recordNoProgressBackoff(preOldestSeq, preFirstTurnKey)
                        }
                    }

                    // Async remote fetch already dispatched by `loadOlderStagePrependParity` (`P0-2`, `H-10`):
                    // do NOT recurse, spin, or charge no-progress backoff immediately; park the anchor and
                    // clear any cooldown as soon as the host delivers updated timeline items.
                    result.isAwaitingRemoteTimeline -> {
                        userArmedOlderPrefetch = false
                        pendingFallbackAnchor = PendingOlderAnchor(
                            hostId = expectedHostId,
                            agentId = expectedAgentId,
                            anchorKey = anchorKey,
                            scrollOffset = anchorScrollOffset,
                            initialFirstRowKey = preFirstRowKey,
                            initialTurnCount = preTurnCount,
                            initialOldestSeq = preOldestSeq,
                            isAwaitingRemote = true,
                        )
                    }

                    // Full fallback requested without an already-in-flight remote load
                    outcome == null && result.usedFallbackFull -> {
                        userArmedOlderPrefetch = false
                        pendingFallbackAnchor = PendingOlderAnchor(
                            hostId = expectedHostId,
                            agentId = expectedAgentId,
                            anchorKey = anchorKey,
                            scrollOffset = anchorScrollOffset,
                            initialFirstRowKey = preFirstRowKey,
                            initialTurnCount = preTurnCount,
                            initialOldestSeq = preOldestSeq,
                            isAwaitingRemote = false,
                        )
                        if (latestSelectedHostId == expectedHostId && latestSelectedAgentId == expectedAgentId) {
                            store.loadOlderTimeline(limitEvents = 48u)
                        }
                    }

                    // Zero progress and no remote fetch (e.g., reached origin or transient no-op)
                    else -> {
                        if (outcome != null && !outcome.hasOlderHistory) {
                            prependedOverlay = outcome
                        }
                        recordNoProgressBackoff(preOldestSeq, preFirstTurnKey)
                    }
                }
            } catch (ce: CancellationException) {
                throw ce
            } catch (_: Throwable) {
                if (latestSelectedHostId == expectedHostId && latestSelectedAgentId == expectedAgentId) {
                    recordNoProgressBackoff(preOldestSeq, preFirstTurnKey)
                }
            } finally {
                if (activeOlderLoadToken == loadToken &&
                    latestSelectedHostId == expectedHostId &&
                    latestSelectedAgentId == expectedAgentId
                ) {
                    isLoadingOlderLocal = false
                }
            }

            if (shouldContinueNext &&
                latestSelectedHostId == expectedHostId &&
                latestSelectedAgentId == expectedAgentId
            ) {
                triggerLoadOlder(autoContinuationCount = autoContinuationCount + 1)
            }
        }
    }

    // Do NOT gate on `listState.canScrollForward` (`H-10`) so short initial tails still auto-prefetch
    // when `effectiveHasOlderHistory == true` and the user explicitly drags down at the top (`userArmedOlderPrefetch`).
    val shouldTriggerAutoPrefetch by remember {
        derivedStateOf {
            val visibleCount = listState.layoutInfo.visibleItemsInfo.size
            val threshold = computeOlderPrefetchThresholdRows(visibleCount)
            listState.firstVisibleItemIndex <= threshold
        }
    }

    LaunchedEffect(
        shouldTriggerAutoPrefetch,
        userArmedOlderPrefetch,
        disarmedAtTopAfterRestore,
        effectiveHasOlderHistory,
        isLoadingOlder,
        pendingFallbackAnchor,
    ) {
        if (shouldTriggerAutoPrefetch &&
            userArmedOlderPrefetch &&
            !disarmedAtTopAfterRestore &&
            effectiveHasOlderHistory &&
            !isLoadingOlder &&
            pendingFallbackAnchor == null &&
            stageRows.isNotEmpty()
        ) {
            triggerLoadOlder(autoContinuationCount = 0)
        }
    }

    // Fallback anchor restore when remote `TimelineChanged` or `store.loadOlderTimeline` completes
    LaunchedEffect(pendingFallbackAnchor) {
        val anchor = pendingFallbackAnchor ?: return@LaunchedEffect
        delay(8_000L)
        if (pendingFallbackAnchor == anchor) {
            store.clearAwaitingRemoteOlderPrepend(anchor.hostId, anchor.agentId)
            pendingFallbackAnchor = null
            if (latestSelectedHostId == anchor.hostId && latestSelectedAgentId == anchor.agentId) {
                recordNoProgressBackoff(
                    oldestSeq = latestOldestLoadedSeq,
                    firstTurnKey = latestStage?.turns?.firstOrNull()?.key,
                )
            }
        }
    }
    val firstStageRowKey = stageRows.firstOrNull()?.stableKey
    val currentStageTurnCount = stage?.turns?.size ?: 0
    val currentStageRevision = stage?.revision ?: 0uL
    LaunchedEffect(
        ui.isLoadingOlderTurns,
        firstStageRowKey,
        ui.stageOldestLoadedSeq,
        currentStageTurnCount,
        currentStageRevision,
        effectiveHasOlderHistory,
    ) {
        val saved = pendingFallbackAnchor ?: return@LaunchedEffect
        if (saved.hostId != latestSelectedHostId || saved.agentId != latestSelectedAgentId) {
            pendingFallbackAnchor = null
            return@LaunchedEffect
        }
        val headChanged = firstStageRowKey != null && firstStageRowKey != saved.initialFirstRowKey
        val oldestMovedEarlier = ui.stageOldestLoadedSeq > 0uL &&
            (saved.initialOldestSeq == 0uL || ui.stageOldestLoadedSeq < saved.initialOldestSeq)
        val turnCountGrew = currentStageTurnCount > saved.initialTurnCount
        val timelineDelivered = headChanged || oldestMovedEarlier || turnCountGrew
        if (timelineDelivered) {
            // Immediately clear any no-progress cooldown as soon as the host delivers updated timeline items (`H-10`).
            clearNoProgressBackoff()
            store.clearAwaitingRemoteOlderPrepend(saved.hostId, saved.agentId)
        }
        val readyToFinish = (saved.isAwaitingRemote && (timelineDelivered || !effectiveHasOlderHistory)) ||
            (!ui.isLoadingOlderTurns && (timelineDelivered || !effectiveHasOlderHistory || saved.initialFirstRowKey == null))
        if (readyToFinish) {
            if (headChanged || turnCountGrew) {
                val newIndex = stageRows.indexOfFirst { it.stableKey == saved.anchorKey }
                if (newIndex >= 0 &&
                    latestSelectedHostId == saved.hostId &&
                    latestSelectedAgentId == saved.agentId
                ) {
                    listState.scrollToItem(newIndex, saved.scrollOffset)
                }
            }
            if (listState.firstVisibleItemIndex == 0 && listState.firstVisibleItemScrollOffset == 0) {
                disarmedAtTopAfterRestore = true
                userArmedOlderPrefetch = false
            }
            pendingFallbackAnchor = null
        }
    }

    // Trailing clearance item sits at the bottom of the list; last content index is stageRows.lastIndex
    val hasTrailingClearance = tabletop == null
    val lastListIndex = (stageRows.size + (if (showBackgroundActivityWave) 1 else 0) + (if (hasTrailingClearance) 1 else 0) - 1)
        .coerceAtLeast(0)

    val canScrollForward by remember {
        derivedStateOf { listState.canScrollForward }
    }
    val latestHasStageRows by rememberUpdatedState(stageRows.isNotEmpty())
    val isScrolledFromTop by remember(listState) {
        derivedStateOf {
            latestHasStageRows &&
                listState.layoutInfo.totalItemsCount > 0 &&
                (listState.firstVisibleItemIndex > 0 || listState.firstVisibleItemScrollOffset > 4)
        }
    }
    LaunchedEffect(isScrolledFromTop) {
        onScrolledFromTopChanged?.invoke(isScrolledFromTop)
    }
    DisposableEffect(Unit) {
        onDispose { onScrolledFromTopChanged?.invoke(false) }
    }

    var stageViewportHeightPx by remember { mutableIntStateOf(0) }
    var prevStageViewportHeightPx by remember { mutableIntStateOf(0) }
    var bottomDeckHeightPx by remember { mutableIntStateOf(0) }
    var prevBottomDeckHeightPx by remember { mutableIntStateOf(0) }
    var anchoredAtBottom by remember { mutableStateOf(true) }

    LaunchedEffect(canScrollForward, listState.isScrollInProgress, isForegroundModalActive) {
        if (isForegroundModalActive) return@LaunchedEffect
        if (listState.isScrollInProgress ||
            (stageViewportHeightPx == prevStageViewportHeightPx &&
                bottomDeckHeightPx == prevBottomDeckHeightPx)
        ) {
            anchoredAtBottom = !canScrollForward
        }
    }

    LaunchedEffect(stageViewportHeightPx, activeDecisionCount, bottomDeckHeightPx, isForegroundModalActive) {
        if (isForegroundModalActive) {
            // Freeze Stage keyboard avoidance while in-window full-screen overlays own the IME (`H-61`).
            prevStageViewportHeightPx = stageViewportHeightPx
            prevBottomDeckHeightPx = bottomDeckHeightPx
            return@LaunchedEffect
        }
        val viewportShrank = prevStageViewportHeightPx > 0 &&
            stageViewportHeightPx in 1 until prevStageViewportHeightPx
        val deckGrew = prevBottomDeckHeightPx > 0 &&
            bottomDeckHeightPx > prevBottomDeckHeightPx
        prevStageViewportHeightPx = stageViewportHeightPx
        prevBottomDeckHeightPx = bottomDeckHeightPx
        if (stageRows.isNotEmpty() && anchoredAtBottom && (viewportShrank || deckGrew || activeDecisionCount > 0)) {
            listState.scrollToItem(lastListIndex, scrollOffset = 100_000)
        }
    }

    // Smart auto-scroll to bottom ONLY when stageSeq advances (never when prepending older history)
    val stageSeq = stage?.latestSeq ?: 0uL
    var lastAutoScrolledSeq by remember(ui.selectedHostId, ui.selectedAgentId) {
        mutableStateOf(0uL)
    }
    LaunchedEffect(ui.selectedHostId, ui.selectedAgentId) {
        anchoredAtBottom = true
        lastAutoScrolledSeq = stageSeq
        userArmedOlderPrefetch = false
        disarmedAtTopAfterRestore = false
        if (stageRows.isNotEmpty()) {
            listState.scrollToItem(lastListIndex, scrollOffset = 100_000)
        }
    }
    LaunchedEffect(ui.selectedHostId, ui.selectedAgentId, stageSeq) {
        val expectedHostId = ui.selectedHostId
        val expectedAgentId = ui.selectedAgentId
        val prevSeq = lastAutoScrolledSeq
        if (stageSeq > prevSeq) {
            lastAutoScrolledSeq = stageSeq
            if (stageRows.isNotEmpty() &&
                !isLoadingOlder &&
                pendingFallbackAnchor == null &&
                latestSelectedHostId == expectedHostId &&
                latestSelectedAgentId == expectedAgentId
            ) {
                if (prevSeq == 0uL && anchoredAtBottom) {
                    listState.scrollToItem(lastListIndex, scrollOffset = 100_000)
                } else if (!canScrollForward || anchoredAtBottom) {
                    listState.animateScrollToItem(lastListIndex, scrollOffset = 100_000)
                }
            }
        }
    }

    val showBottomControls = ui.hosts.isNotEmpty() ||
        activeDecisionCount > 0 ||
        awaitingSubagents.isNotEmpty() ||
        ui.composer.text.isNotEmpty() ||
        ui.composer.hasContextAttachments

    val bottomDeckContent: @Composable () -> Unit = {
        val plans = mergedPermissions.filterIsInstance<FfiTimelineItem.PermissionRequest>()
            .mapNotNull(PlanApprovalReducer::detectPlanApproval)
        val normalPermissions = mergedPermissions.filterNot { item ->
            item is FfiTimelineItem.PermissionRequest && plans.any { it.requestId == item.requestId }
        }
        plans.firstOrNull()?.let { PlanReview(it, store) }
        if (normalPermissions.isNotEmpty() || mergedQuestions.isNotEmpty() || awaitingSubagents.isNotEmpty()) {
            StickyDecisionBar(
                pendingPermissions = normalPermissions,
                pendingQuestions = mergedQuestions,
                onResolvePermission = { reqId, decision -> store.resolvePermission(reqId, decision) },
                onAnswerQuestion = { reqId, answers -> store.answerQuestion(reqId, answers) },
                awaitingSubagents = awaitingSubagents,
                onOpenSubagent = { child ->
                    if (onInspectSubagent != null) {
                        onInspectSubagent(
                            SubagentInspectorTarget(
                                hostId = child.hostId,
                                parentHostId = child.agent.parentHostId ?: currentHostId,
                                parentAgentId = currentAgentId,
                                childAgentId = child.agent.agentId,
                                title = child.agent.title.ifBlank { child.agent.providerLabel },
                            )
                        )
                    } else {
                        store.selectHostAndAgent(child.hostId, child.agent.agentId)
                    }
                },
                isForegroundRunning = isActiveAgentRunning,
            )
        }

        OmniComposer(
            draft = ui.composer,
            workspaceFiles = ui.workspaceFiles,
            queuedPrompts = ui.activeQueuedPrompts,
            hostDetail = ui.hostDetail,
            activeCwd = ui.activeCwd,
            isNewSession = ui.isNewSessionMode || ui.selectedAgentId == null,
            isAgentRunning = isActiveAgentRunning,
            hasHost = ui.selectedHostId != null || ui.composer.text.isNotEmpty(),
            onTextChange = { store.updateComposerText(it) },
            onVoiceNavigate = {
                when (it) {
                    dev.orbit.android.ui.composer.VoiceNavigation.OVERVIEW -> store.openGlobalOverview()
                    dev.orbit.android.ui.composer.VoiceNavigation.SEARCH -> store.requestSheet("search")
                }
            },
            onSend = { store.submitComposerPrompt() },
            onQueue = { store.enqueueComposerPrompt() },
            onInterrupt = { store.interruptActiveAgent() },
            onOpenContextPicker = onOpenContextPicker,
            onOpenModelSelector = onOpenModelSelector,
            onSelectMode = { store.selectSessionMode(it) },
            onToggleFastMode = { store.toggleFastMode() },
            onRequestRefreshFiles = { store.refreshWorkspaceFiles() },
            onAddFileMention = { store.addFileMention(it) },
            onRemoveFileMention = { store.removeFileMention(it) },
            onAttachGitDiff = { store.attachGitDiffContext() },
            onToggleGitDiff = { store.toggleGitDiffContext() },
            onAttachStagedDiff = { store.attachStagedDiffContext() },
            onToggleStagedDiff = { store.toggleStagedDiffContext() },
            onAttachTerminal = { store.attachTerminalContext() },
            onToggleTerminal = { store.toggleTerminalContext() },
            onSelectSlash = { store.setSlashCommand(it) },
            onClearSlash = { store.setSlashCommand(null) },
            onRemoveQuotedSnippet = { store.removeQuotedSnippet(it) },
            onEditQueuedPrompt = { store.editQueuedPrompt(it) },
            onSendQueuedPromptNow = { store.sendQueuedPromptNow(it) },
            onRemoveQueuedPrompt = { store.removeQueuedPrompt(it) },
            onAttachImageBytes = { name, mime, bytes -> store.attachImageBytes(name, mime, bytes) },
            onAttachFileBytes = { name, mime, bytes -> store.attachFileBytes(name, mime, bytes) },
            onRemoveStagedAttachment = { store.removeStagedAttachment(it) },
            onRegisterInlineMention = { token, kind, path, staged, label ->
                store.registerInlineMention(token, kind, path, staged, label)
            },
            slashCommands = ui.slashCommands,
            onFilterSlashCommands = { store.filterSlashCommands(it) },
            onRankMentions = { store.rankMentionCandidates(it) },
            onExecuteSlashCommand = { cmd ->
                store.executeSlashCommand(
                    cmd = cmd,
                    onOpenTerminal = onOpenTerminal,
                    onOpenSettings = onOpenSettings,
                    onOpenSideQuestion = onOpenSideQuestion,
                    onOpenAutomations = onOpenAutomations,
                    onOpenWorkspaceBoard = onOpenWorkspaceBoard,
                    onOpenArchived = onOpenArchived,
                    onOpenFork = onOpenForkDialog,
                    onExportTranscript = onExportTranscript,
                )
            },
            isForegroundModalActive = isForegroundModalActive,
        )
    }

    val bottomDeckHeightDp = with(density) { bottomDeckHeightPx.toDp() }
    val scrollUnderEnabled = tabletop == null && showBottomControls && !inlineTerminalOpen

    // Dismiss keyboard ONLY on unconsumed taps inside the Stage message canvas (`P0-1`, `H-61`),
    // NEVER on the outer Box that wraps floating `OmniComposer` / `StickyDecisionBar`!
    val dismissKeyboardOnCanvasTap = Modifier.pointerInput(focusManager, keyboardController) {
        awaitEachGesture {
            val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Final)
            if (down.isConsumed) return@awaitEachGesture
            val up = waitForUpOrCancellation(pass = PointerEventPass.Final)
            if (up != null && !up.isConsumed) {
                focusManager.clearFocus()
                keyboardController?.hide()
            }
        }
    }

    val stageStreamContent: @Composable (Modifier) -> Unit = { boxModifier ->
        Box(
            modifier = boxModifier
                .fillMaxWidth()
                .onSizeChanged { size ->
                    stageViewportHeightPx = size.height
                },
        ) {
            if (ui.hosts.isEmpty()) {
                UnpairedWelcomeHero(
                    localDaemonAvailable = ui.localDaemonUri != null,
                    onOpenPairSheet = onOpenPairSheet,
                    onConnectLocal = { store.discoverLocalDaemon() },
                    modifier = Modifier.align(Alignment.Center),
                )
            } else {
                PullToRefreshBox(
                    isRefreshing = ui.isRefreshingStage,
                    onRefresh = { store.refreshStageAndHost() },
                    state = pullRefreshState,
                    modifier = Modifier.fillMaxSize(),
                    indicator = {
                        PullToRefreshDefaults.Indicator(
                            state = pullRefreshState,
                            isRefreshing = ui.isRefreshingStage,
                            containerColor = colors.elevated,
                            color = colors.primary,
                            modifier = Modifier.align(Alignment.TopCenter),
                        )
                    },
                ) {
                    if (stageRows.isEmpty()) {
                        Box(
                            modifier = Modifier
                                .fillMaxSize()
                                .then(dismissKeyboardOnCanvasTap)
                                .verticalScroll(rememberScrollState())
                                .padding(bottom = if (scrollUnderEnabled) bottomDeckHeightDp else 0.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            NewSessionZenCanvas(
                                ui = ui,
                                onSelectProject = { path -> store.selectWorkspaceCwd(path) },
                                onSelectHost = { hostId -> store.selectHost(hostId) },
                                onSetDraftUseWorktree = { useWt -> store.setDraftUseWorktree(useWt) },
                            )
                        }
                    } else {
                        LazyColumn(
                            state = listState,
                            modifier = Modifier
                                .fillMaxSize()
                                .then(dismissKeyboardOnCanvasTap)
                                .nestedScroll(stageNestedScrollConnection),
                            contentPadding = PaddingValues(
                                start = OrbitSpacing.lg,
                                end = OrbitSpacing.lg,
                                top = OrbitSpacing.md,
                                bottom = OrbitSpacing.md,
                            ),
                            verticalArrangement = Arrangement.Top,
                        ) {
                            items(
                                items = stageRows,
                                key = { it.stableKey },
                                contentType = { it.contentType },
                            ) { row ->
                                Box(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .padding(top = row.topSpacingDp),
                                ) {
                                    StageDisplayRowItem(
                                        row = row,
                                        hostId = currentHostId,
                                        agentId = currentAgentId,
                                        activeCwd = ui.activeCwd,
                                        store = store,
                                        allowRewind = true,
                                        onOpenImageGallery = { items, idx ->
                                            if (currentHostId.isNotBlank()) {
                                                galleryRequest = PromptGalleryRequest(
                                                    hostId = currentHostId,
                                                    cwd = ui.activeCwd,
                                                    items = items,
                                                    initialIndex = idx,
                                                )
                                            }
                                        },
                                        onOpenFileBadge = { path -> stageLinkHandler(path) },
                                        onCopyPrompt = { text ->
                                            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                                            cm?.setPrimaryClip(ClipData.newPlainText("user_prompt", text))
                                            store.showToast(context.getString(R.string.stage_w1_copied_prompt))
                                        },
                                        onCopyReply = { replyText ->
                                            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                                            cm?.setPrimaryClip(ClipData.newPlainText("assistant_reply", replyText))
                                            store.showToast(context.getString(R.string.stage_w1_copied_reply))
                                        },
                                        onRequestRewind = { seq, promptText ->
                                            if (currentHostId.isNotBlank() && currentAgentId.isNotBlank()) {
                                                rewindRequest = RewindDialogRequest(
                                                    hostId = currentHostId,
                                                    agentId = currentAgentId,
                                                    toSeq = seq,
                                                    promptText = promptText,
                                                )
                                            }
                                        },
                                        onOpenDiffFile = { filePath -> onOpenDiffForFile(filePath) },
                                        onQuoteDiffLine = { path, lineLabel, content ->
                                            store.addQuotedDiffLine(path, lineLabel, content)
                                        },
                                        onInterruptDeliver = { store.interruptAgentAndContinue() },
                                        onOpenSourceAgent = { hId, aId ->
                                            store.selectHostAndAgent(hId, aId)
                                        },
                                    )
                                }
                            }

                            // Calm background activity wave (`H-20` — suppressed while foreground running)
                            if (showBackgroundActivityWave) {
                                item(
                                    key = "stage_background_activity_wave",
                                    contentType = "activity_wave",
                                ) {
                                    StageActivityWaveRow(
                                        runningSubagents = runningSubagents,
                                        armedTimersCount = armedTimersCount,
                                        activeGoalRunning = activeGoalRunning,
                                        onOpenSubagent = { child ->
                                            if (onInspectSubagent != null) {
                                                onInspectSubagent(
                                                    SubagentInspectorTarget(
                                                        hostId = child.hostId,
                                                        parentHostId = child.agent.parentHostId ?: currentHostId,
                                                        parentAgentId = currentAgentId,
                                                        childAgentId = child.agent.agentId,
                                                        title = child.agent.title.ifBlank { child.agent.providerLabel },
                                                    )
                                                )
                                            } else {
                                                store.selectHostAndAgent(child.hostId, child.agent.agentId)
                                            }
                                        },
                                        onOpenAutomations = onOpenAutomations,
                                        modifier = Modifier.padding(top = OrbitSpacing.md),
                                    )
                                }
                            }

                            // Trailing scroll-under clearance so last row clears the floating composer (`H-19`)
                            if (hasTrailingClearance) {
                                item(
                                    key = "stage_composer_clearance",
                                    contentType = "clearance",
                                ) {
                                    val clearanceDp = if (scrollUnderEnabled) {
                                        (bottomDeckHeightDp + OrbitSpacing.xl).coerceAtLeast(112.dp)
                                    } else {
                                        OrbitSpacing.lg
                                    }
                                    Spacer(modifier = Modifier.height(clearanceDp))
                                }
                            }
                        }
                    }
                }

                // Subtle top older-history loading pill (overlaid — zero index-0 layout shift!)
                AnimatedVisibility(
                    visible = isLoadingOlder && stageRows.isNotEmpty(),
                    enter = fadeIn(tween(140)),
                    exit = fadeOut(tween(140)),
                    modifier = Modifier
                        .align(Alignment.TopCenter)
                        .padding(top = OrbitSpacing.sm),
                ) {
                    val pillShape = CircleShape
                    Row(
                        modifier = Modifier
                            .clip(pillShape)
                            .background(colors.elevated.copy(alpha = 0.94f), pillShape)
                            .border(OrbitSpacing.hairline, colors.borderDefault, pillShape)
                            .padding(horizontal = 12.dp, vertical = 6.dp),
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        CircularProgressIndicator(
                            modifier = Modifier.size(12.dp),
                            strokeWidth = 1.6.dp,
                            color = colors.primary,
                        )
                        Text(
                            text = stringResource(R.string.stage_loading_older),
                            style = typography.metaMedium,
                            color = colors.fgSecondary,
                        )
                    }
                }
            }

            // Scroll-under exact canvas-RGB feather gradient veil (`H-19`)
            if (scrollUnderEnabled) {
                val veilColors = remember(colors.isDark) {
                    if (colors.isDark) {
                        listOf(
                            Color(0x0017181E),
                            Color(0x7317181E),
                            Color(0xE017181E),
                            Color(0xFF17181E),
                        )
                    } else {
                        listOf(
                            Color(0x00FCFCFE),
                            Color(0x73FCFCFE),
                            Color(0xE0FCFCFE),
                            Color(0xFFFCFCFE),
                        )
                    }
                }
                Box(
                    modifier = Modifier
                        .align(Alignment.BottomCenter)
                        .fillMaxWidth()
                        .height((bottomDeckHeightDp + 34.dp).coerceAtLeast(56.dp))
                        .background(Brush.verticalGradient(veilColors)),
                )
            }

            // Exact Desktop/Harmony Jump-to-Bottom Button (`H-11`):
            // 48dp touch target -> 32dp circle + 16dp Lucide ArrowDown + concentric 28dp rotating arc spinner
            AnimatedVisibility(
                visible = stageRows.isNotEmpty() && canScrollForward,
                enter = fadeIn(tween(140)),
                exit = fadeOut(tween(140)),
                modifier = Modifier
                    .align(Alignment.BottomCenter)
                    .padding(
                        bottom = if (scrollUnderEnabled) {
                            bottomDeckHeightDp + 4.dp
                        } else {
                            OrbitSpacing.xs
                        }
                    ),
            ) {
                OrbitJumpToBottomButton(
                    isRunning = isActiveAgentRunning,
                    onClick = {
                        haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                        val expectedHostId = latestSelectedHostId
                        val expectedAgentId = latestSelectedAgentId
                        anchoredAtBottom = true
                        scope.launch {
                            if (stageRows.isNotEmpty() &&
                                latestSelectedHostId == expectedHostId &&
                                latestSelectedAgentId == expectedAgentId
                            ) {
                                listState.animateScrollToItem(lastListIndex, scrollOffset = 100_000)
                            }
                        }
                    },
                )
            }

            // Floating Composer + Decision Dock layered above the scroll-under canvas (`H-19`)
            if (scrollUnderEnabled) {
                Column(
                    modifier = Modifier
                        .align(Alignment.BottomCenter)
                        .fillMaxWidth()
                        .onSizeChanged { size ->
                            bottomDeckHeightPx = size.height
                        },
                ) {
                    bottomDeckContent()
                }
            }
        }
    }

    var windowTop by remember { mutableStateOf(0.dp) }
    CompositionLocalProvider(
        LocalStageLinkHandler provides stageLinkHandler,
        LocalMathLightboxHandler provides { tex, mathMl ->
            mathLightbox = MathLightboxRequest(tex = tex, mathMl = mathMl)
        },
    ) {
        Column(
            modifier = modifier
                .then(
                    if (tabletop != null) {
                        Modifier.onGloballyPositioned { coords ->
                            val nextTop = with(density) { coords.positionInWindow().y.toDp() }
                            if (windowTop != nextTop) windowTop = nextTop
                        }
                    } else {
                        Modifier
                    }
                )
                .fillMaxSize()
                .background(colors.canvas),
        ) {
            Column(
                if (tabletop == null) {
                    Modifier.weight(1f)
                } else {
                    Modifier.height((tabletop.upperStageHeightDp - windowTop).coerceAtLeast(0.dp))
                }
            ) {
                StageLineage(
                    ui = ui,
                    store = store,
                    onOpenDiffFile = onOpenDiffForFile,
                    onInspectSubagent = onInspectSubagent,
                )

                Box(modifier = Modifier.weight(1f).fillMaxWidth()) {
                    stageStreamContent(Modifier.fillMaxSize())

                    // Floating error overlay (zero layout jump / zero scroll shift)
                    ui.lastError?.let { err ->
                        Row(
                            modifier = Modifier
                                .align(Alignment.TopCenter)
                                .fillMaxWidth()
                                .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.xs)
                                .clip(RoundedCornerShape(OrbitSpacing.sm))
                                .background(colors.diffRemovedBg, RoundedCornerShape(OrbitSpacing.sm))
                                .border(
                                    OrbitSpacing.hairline,
                                    colors.dangerRemoved.copy(alpha = 0.45f),
                                    RoundedCornerShape(OrbitSpacing.sm),
                                )
                                .padding(start = OrbitSpacing.md),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.SpaceBetween,
                        ) {
                            Text(
                                text = err,
                                style = typography.subhead,
                                color = colors.dangerRemoved,
                                modifier = Modifier
                                    .weight(1f)
                                    .padding(vertical = OrbitSpacing.sm),
                            )
                            Box(
                                modifier = Modifier
                                    .size(44.dp)
                                    .clickable { store.dismissError() },
                                contentAlignment = Alignment.Center,
                            ) {
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.X,
                                    contentDescription = stringResource(R.string.stage_dismiss_error),
                                    tint = colors.dangerRemoved,
                                    size = OrbitSpacing.iconMd,
                                )
                            }
                        }
                    }
                }
            }

            if (tabletop != null) {
                Spacer(Modifier.height(tabletop.hingeGapDp))
                if (showBottomControls && !inlineTerminalOpen) {
                    Column(
                        modifier = Modifier
                            .weight(1f)
                            .fillMaxWidth()
                            .verticalScroll(rememberScrollState()),
                        verticalArrangement = Arrangement.Bottom,
                    ) {
                        bottomDeckContent()
                    }
                }
            }
        }
    }

    // Fullscreen Prompt Image Gallery Lightbox (`H-16`)
    galleryRequest?.let { req ->
        PromptImageGalleryDialog(
            request = req,
            store = store,
            onDismiss = { galleryRequest = null },
        )
    }

    // Prompt Undo / Rewind Confirmation Dialog (`H-15`)
    rewindRequest?.let { req ->
        RewindConfirmationDialog(
            hostId = req.hostId,
            agentId = req.agentId,
            toSeq = req.toSeq,
            promptText = req.promptText,
            activeCwd = ui.activeCwd,
            store = store,
            onDismiss = { rewindRequest = null },
            onRewound = { restoredPrompt, restoredFiles ->
                rewindRequest = null
                prependedOverlay = null
                if (restoredPrompt.isNotBlank()) {
                    store.updateComposerText(restoredPrompt)
                }
                val toastMsg = if (restoredFiles > 0u) {
                    context.getString(R.string.stage_w1_rewind_done_files, restoredFiles.toInt())
                } else {
                    context.getString(R.string.stage_w1_rewind_done)
                }
                store.showToast(toastMsg)
                store.refreshStageAndHost()
            },
        )
    }

    // Unified Fullscreen Media Lightbox for Math (`H-18`)
    mathLightbox?.let { req ->
        OrbitMediaLightboxDialog(
            content = OrbitMediaLightboxContent.Math(
                title = stringResource(R.string.stage_w1_math_label),
                tex = req.tex,
                mathMl = req.mathMl,
            ),
            onDismiss = { mathLightbox = null },
        )
    }

    // Built-in Read-Only Workspace File Link Preview Dialog with `#L12-L40` line jump (`H-14`)
    inlineFilePreview?.let { req ->
        StageFileLinkPreviewDialog(
            request = req,
            store = store,
            onDismiss = { inlineFilePreview = null },
        )
    }
}

/**
 * Single canonical row renderer shared by the main `StreamStageScreen` and secondary conversation
 * viewports (`SubagentInspectorSheet`), guaranteeing 100% visual & interaction parity with main chat.
 */
@Composable
internal fun StageDisplayRowItem(
    row: StageDisplayRow,
    hostId: String,
    agentId: String,
    activeCwd: String,
    store: OrbitAndroidStore,
    allowRewind: Boolean,
    onOpenImageGallery: (List<PromptGalleryItem>, Int) -> Unit,
    onOpenFileBadge: (String) -> Unit,
    onCopyPrompt: (String) -> Unit,
    onCopyReply: (String) -> Unit,
    onRequestRewind: (ULong, String) -> Unit,
    onOpenDiffFile: (String) -> Unit,
    onQuoteDiffLine: (String, String, String) -> Unit,
    onInterruptDeliver: (() -> Unit)? = null,
    onOpenSourceAgent: (String, String) -> Unit,
) {
    when (row) {
        is StageDisplayRow.Prompt -> {
            StagePromptBubbleRow(
                prompt = row.prompt,
                anchorSeq = row.anchorSeq,
                hostId = hostId,
                activeCwd = activeCwd,
                store = store,
                showRewindAction = allowRewind &&
                    row.showRewindAction &&
                    hostId.isNotBlank() &&
                    agentId.isNotBlank(),
                onOpenImageGallery = onOpenImageGallery,
                onOpenFileBadge = onOpenFileBadge,
                onCopyPrompt = onCopyPrompt,
                onRequestRewind = onRequestRewind,
            )
        }

        is StageDisplayRow.AgentMessage -> {
            AgentMessageBody(
                message = row.message,
                onInterruptDeliver = onInterruptDeliver,
                onOpenSourceAgent = onOpenSourceAgent,
                currentHostId = hostId,
            )
        }

        is StageDisplayRow.Thinking -> {
            StageThinkingRow(row = row)
        }

        is StageDisplayRow.StepGroup -> {
            StageStepGroupRow(
                row = row,
                activeCwd = activeCwd,
                describeStep = { store.describeStep(it, activeCwd) },
                onOpenDiffFile = onOpenDiffFile,
                onQuoteDiffLine = onQuoteDiffLine,
                onInterruptDeliver = onInterruptDeliver,
                currentHostId = hostId,
                onOpenSourceAgent = onOpenSourceAgent,
            )
        }

        is StageDisplayRow.Tool -> {
            StageToolStepRow(
                item = row.item,
                stableKey = row.stableKey,
                activeCwd = activeCwd,
                autoExpandForError = row.autoExpandForError,
                isTurnActive = row.isTurnActive,
                describeStep = { store.describeStep(it, activeCwd) },
                onOpenDiffFile = onOpenDiffFile,
                onQuoteDiffLine = onQuoteDiffLine,
            )
        }

        is StageDisplayRow.MarkdownBlock -> {
            MarkdownSingleBlockRow(row = row)
        }

        is StageDisplayRow.Diagram -> {
            DiagramBlockSurface(
                kind = row.kind,
                block = row.block,
            )
        }

        is StageDisplayRow.ChangesBar -> {
            StageChangesBarRow(
                diffs = row.diffs,
                activeCwd = activeCwd,
                onOpenDiffFile = onOpenDiffFile,
            )
        }

        is StageDisplayRow.TurnFooter -> {
            StageTurnFooterRow(
                row = row,
                onCopy = onCopyReply,
            )
        }

        is StageDisplayRow.Compaction -> {
            StageCompactionDividerRow(label = row.label)
        }

        is StageDisplayRow.Wakeup -> {
            StageWakeupDividerRow(label = row.label)
        }

        is StageDisplayRow.Notice -> {
            StageNoticeBannerRow(notice = row.notice)
        }

        is StageDisplayRow.Working -> {
            StageWorkingRow(label = row.label)
        }
    }
}

/**
 * Exact Desktop/Harmony Jump-to-Bottom Button (`H-11`):
 * - Visual circle: `32.dp` `Surface` (`colors.elevated`, `1.dp` `colors.borderDefault`, subtle shadow)
 * - Centered `16.dp` `OrbitLucideIcon(OrbitLucideIcons.ArrowDown)`
 * - While running: concentric `28.dp` `Canvas` rotating arc spinner tightly inset inside the `32.dp`
 *   circle (respecting `rememberReducedMotion()`).
 * - Outer touch target: `48.dp` `Box`.
 */
@Composable
internal fun OrbitJumpToBottomButton(
    isRunning: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val reducedMotion = rememberReducedMotion()
    val a11yDesc = if (isRunning) {
        stringResource(R.string.stage_w1_scroll_latest_streaming)
    } else {
        "Scroll to bottom"
    }

    val sweepStartDeg = if (isRunning && !reducedMotion) {
        val transition = rememberInfiniteTransition(label = "orbit_jump_spinner")
        val deg by transition.animateFloat(
            initialValue = 0f,
            targetValue = 360f,
            animationSpec = infiniteRepeatable(
                animation = tween(durationMillis = 1050, easing = LinearEasing),
                repeatMode = RepeatMode.Restart,
            ),
            label = "orbit_jump_arc_deg",
        )
        deg
    } else {
        -90f
    }

    Box(
        modifier = modifier
            .size(OrbitSpacing.touchTarget)
            .clip(CircleShape)
            .semantics {
                contentDescription = a11yDesc
            }
            .clickable(onClick = onClick),
        contentAlignment = Alignment.Center,
    ) {
        Surface(
            shape = CircleShape,
            color = colors.elevated,
            border = BorderStroke(1.dp, colors.borderDefault),
            tonalElevation = 0.dp,
            shadowElevation = 2.dp,
            modifier = Modifier.size(32.dp),
        ) {
            Box(
                modifier = Modifier.fillMaxSize(),
                contentAlignment = Alignment.Center,
            ) {
                if (isRunning) {
                    val primaryCol = colors.primary
                    val trackCol = colors.borderDefault.copy(alpha = 0.28f)
                    Canvas(modifier = Modifier.size(28.dp)) {
                        val strokePx = 1.6.dp.toPx()
                        val stroke = Stroke(width = strokePx, cap = StrokeCap.Round)
                        drawArc(
                            color = trackCol,
                            startAngle = 0f,
                            sweepAngle = 360f,
                            useCenter = false,
                            style = stroke,
                        )
                        drawArc(
                            color = primaryCol,
                            startAngle = sweepStartDeg,
                            sweepAngle = if (reducedMotion) 360f else 95f,
                            useCenter = false,
                            style = stroke,
                        )
                    }
                }
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.ArrowDown,
                    contentDescription = null,
                    tint = colors.fgPrimary,
                    size = 16.dp,
                )
            }
        }
    }
}

@Composable
private fun StageActivityWaveRow(
    runningSubagents: List<ScopedChildSubagent>,
    armedTimersCount: Int,
    activeGoalRunning: Boolean,
    onOpenSubagent: (ScopedChildSubagent) -> Unit,
    onOpenAutomations: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val pillShape = CircleShape

    Row(
        modifier = modifier
            .fillMaxWidth()
            .horizontalScroll(rememberScrollState()),
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (runningSubagents.isNotEmpty()) {
            val first = runningSubagents.first()
            Row(
                modifier = Modifier
                    .clip(pillShape)
                    .background(colors.subtleFill, pillShape)
                    .border(OrbitSpacing.hairline, colors.hairline, pillShape)
                    .clickable { onOpenSubagent(first) }
                    .padding(horizontal = 9.dp, vertical = 5.dp),
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                OrbitSubagentAvatar(
                    seed = first.agent.agentId,
                    size = 16.dp,
                    statusDotColor = colors.primary,
                )
                Text(
                    text = stringResource(R.string.stage_w1_activity_running_subagents, runningSubagents.size),
                    style = typography.metaMedium,
                    color = colors.fgSecondary,
                )
            }
        }

        if (armedTimersCount > 0) {
            Row(
                modifier = Modifier
                    .clip(pillShape)
                    .background(colors.subtleFill, pillShape)
                    .border(OrbitSpacing.hairline, colors.hairline, pillShape)
                    .clickable(onClick = onOpenAutomations)
                    .padding(horizontal = 9.dp, vertical = 5.dp),
                horizontalArrangement = Arrangement.spacedBy(5.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.Timer,
                    contentDescription = null,
                    tint = colors.fgSecondary,
                    size = 13.dp,
                )
                Text(
                    text = stringResource(R.string.stage_w1_activity_timers, armedTimersCount),
                    style = typography.metaMedium,
                    color = colors.fgSecondary,
                )
            }
        }

        if (activeGoalRunning) {
            Row(
                modifier = Modifier
                    .clip(pillShape)
                    .background(colors.subtleFill, pillShape)
                    .border(OrbitSpacing.hairline, colors.hairline, pillShape)
                    .clickable(onClick = onOpenAutomations)
                    .padding(horizontal = 9.dp, vertical = 5.dp),
                horizontalArrangement = Arrangement.spacedBy(5.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.Target,
                    contentDescription = null,
                    tint = colors.primary,
                    size = 13.dp,
                )
                Text(
                    text = stringResource(R.string.stage_w1_activity_goal),
                    style = typography.metaMedium,
                    color = colors.fgSecondary,
                )
            }
        }
    }
}

/**
 * Fallback read-only Workspace File Preview dialog with `#L12-L40` auto-scroll & line highlight
 * (`H-14`) when `StreamStageScreen` is invoked without a custom `onOpenWorkspaceFile` handler.
 */
@Composable
internal fun StageFileLinkPreviewDialog(
    request: StageFilePreviewRequest,
    store: OrbitAndroidStore,
    onDismiss: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val haptics = LocalHapticFeedback.current
    val previewListState = rememberLazyListState()

    var fileState by remember(request) { mutableStateOf<FfiWorkspaceFile?>(null) }
    var highlightedState by remember(request) { mutableStateOf<FfiHighlightedCode?>(null) }
    var loading by remember(request) { mutableStateOf(true) }
    var errorMsg by remember(request) { mutableStateOf<String?>(null) }
    var copied by remember(request) { mutableStateOf(false) }

    LaunchedEffect(copied) {
        if (copied) {
            delay(1500L)
            copied = false
        }
    }

    LaunchedEffect(request) {
        loading = true
        errorMsg = null
        fileState = null
        highlightedState = null
        when (
            val outcome = store.readWorkspaceFileChunk(
                hostId = request.hostId,
                cwd = request.cwd,
                path = request.path,
            )
        ) {
            is OrbitScopedOutcome.Success -> {
                val file = outcome.value
                fileState = file
                if (file.contentKind.equals("text", ignoreCase = true) && file.content.isNotEmpty()) {
                    highlightedState = store.highlightWorkspaceCode(
                        language = file.language.ifBlank { "text" },
                        code = file.content,
                        maxLines = 4000u,
                    )
                }
                loading = false
            }
            is OrbitScopedOutcome.Failure -> {
                errorMsg = outcome.message
                loading = false
            }
            OrbitScopedOutcome.Stale -> {
                loading = false
                onDismiss()
            }
        }
    }

    val startLine = request.startLine
    val endLine = request.endLine ?: startLine

    LaunchedEffect(loading, fileState, startLine) {
        if (!loading && fileState != null && startLine != null && startLine > 0) {
            val targetIdx = (startLine - 3).coerceAtLeast(0)
            previewListState.scrollToItem(targetIdx)
        }
    }

    val defaultCodeFg = if (colors.isDark) Color(0xFFE6E8EE) else colors.fgPrimary
    val lineBadge = when {
        startLine != null && endLine != null && endLine > startLine ->
            stringResource(R.string.stage_w1_file_preview_line_range, startLine, endLine)
        startLine != null ->
            stringResource(R.string.stage_w1_file_preview_line_single, startLine)
        else -> null
    }

    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(
            usePlatformDefaultWidth = false,
            decorFitsSystemWindows = false,
        ),
    ) {
        Column(
            modifier = Modifier
                .fillMaxSize()
                .background(colors.canvas),
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .statusBarsPadding()
                    .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.xs),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
            ) {
                OrbitLucideIcon(
                    iconRes = semanticLucideFileIcon(request.path),
                    contentDescription = null,
                    tint = colors.fgSecondary,
                    size = 16.dp,
                )
                Column(modifier = Modifier.weight(1f)) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Text(
                            text = OrbitFormatters.shortPath(request.path),
                            style = typography.subheadSemiBold,
                            color = colors.fgPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.weight(1f, fill = false),
                        )
                        if (lineBadge != null) {
                            Text(
                                text = lineBadge,
                                style = typography.codeMedium,
                                color = colors.primary,
                                modifier = Modifier
                                    .clip(RoundedCornerShape(5.dp))
                                    .background(colors.subtleFill)
                                    .padding(horizontal = 5.dp, vertical = 1.dp),
                            )
                        }
                    }
                    Text(
                        text = OrbitFormatters.stripWorkspacePrefix(
                            fileState?.resolvedPath?.ifBlank { request.path } ?: request.path,
                            request.cwd,
                        ),
                        style = typography.meta,
                        color = colors.fgMuted,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }

                Box(
                    modifier = Modifier
                        .size(OrbitSpacing.touchTarget)
                        .clip(CircleShape)
                        .clickable {
                            haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                            cm?.setPrimaryClip(ClipData.newPlainText("file_path", request.path))
                            copied = true
                        },
                    contentAlignment = Alignment.Center,
                ) {
                    OrbitLucideIcon(
                        iconRes = if (copied) OrbitLucideIcons.Check else OrbitLucideIcons.Copy,
                        contentDescription = stringResource(R.string.nav_copy_path),
                        tint = if (copied) colors.directAdded else colors.fgSecondary,
                        size = 16.dp,
                    )
                }

                Box(
                    modifier = Modifier
                        .size(OrbitSpacing.touchTarget)
                        .clip(CircleShape)
                        .clickable(onClick = onDismiss),
                    contentAlignment = Alignment.Center,
                ) {
                    Box(
                        modifier = Modifier
                            .size(34.dp)
                            .clip(CircleShape)
                            .background(colors.subtleFill),
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.X,
                            contentDescription = stringResource(R.string.nav_close),
                            tint = colors.fgPrimary,
                            size = 18.dp,
                        )
                    }
                }
            }
            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .weight(1f)
                    .navigationBarsPadding(),
            ) {
                when {
                    loading -> {
                        CircularProgressIndicator(
                            modifier = Modifier
                                .size(24.dp)
                                .align(Alignment.Center),
                            strokeWidth = 2.dp,
                            color = colors.primary,
                        )
                    }
                    errorMsg != null -> {
                        Text(
                            text = errorMsg.orEmpty(),
                            style = typography.subhead,
                            color = colors.dangerRemoved,
                            modifier = Modifier
                                .align(Alignment.Center)
                                .padding(OrbitSpacing.xl),
                        )
                    }
                    fileState != null -> {
                        val file = fileState ?: return@Box
                        if (!file.contentKind.equals("text", ignoreCase = true)) {
                            Text(
                                text = stringResource(
                                    R.string.stage_w1_file_preview_binary,
                                    file.mimeType ?: file.contentKind,
                                ),
                                style = typography.subhead,
                                color = colors.fgSecondary,
                                modifier = Modifier
                                    .align(Alignment.Center)
                                    .padding(OrbitSpacing.xl),
                            )
                        } else {
                            val highlightedLines = highlightedState?.lines.orEmpty()
                            val rawLines = remember(file.content) { file.content.split('\n') }
                            val totalCount = if (highlightedLines.isNotEmpty()) highlightedLines.size else rawLines.size
                            val highlightBg = colors.primary.copy(alpha = if (colors.isDark) 0.20f else 0.12f)
                            val codePanState = rememberOrbitSyncedHorizontalPanState(request)

                            // Shared synchronized horizontal panner (`R2-P1-1`, `P0-3`) matching WorkspaceFileSheet,
                            // GitDiffBottomSheet, and PtyTerminalSheet with zero frame-1 overflow reset bugs.
                            SelectionContainer {
                                LazyColumn(
                                    state = previewListState,
                                    modifier = Modifier
                                        .fillMaxSize()
                                        .background(colors.code)
                                        .orbitSyncedHorizontalPanContainer(codePanState),
                                    contentPadding = PaddingValues(vertical = OrbitSpacing.sm),
                                ) {
                                    items(count = totalCount, key = { it }) { idx ->
                                        val lineNumber = idx + 1
                                        val isTargeted = startLine != null &&
                                            endLine != null &&
                                            lineNumber in startLine..endLine
                                        Row(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .background(if (isTargeted) highlightBg else Color.Transparent)
                                                .padding(horizontal = OrbitSpacing.md, vertical = 1.dp),
                                            verticalAlignment = Alignment.Top,
                                        ) {
                                            Text(
                                                text = lineNumber.toString().padStart(4),
                                                style = typography.code,
                                                color = if (isTargeted) colors.primary else colors.fgMuted,
                                                modifier = Modifier.width(42.dp),
                                            )
                                            Box(
                                                modifier = Modifier
                                                    .weight(1f)
                                                    .orbitSyncedHorizontalPanViewport(codePanState),
                                            ) {
                                                if (idx < highlightedLines.size) {
                                                    Text(
                                                        text = buildStagePreviewHighlightedLine(
                                                            line = highlightedLines[idx],
                                                            isDark = colors.isDark,
                                                            fallbackFg = defaultCodeFg,
                                                        ),
                                                        style = typography.code,
                                                        softWrap = false,
                                                        maxLines = 1,
                                                    )
                                                } else {
                                                    Text(
                                                        text = rawLines.getOrNull(idx).orEmpty(),
                                                        style = typography.code,
                                                        color = defaultCodeFg,
                                                        softWrap = false,
                                                        maxLines = 1,
                                                    )
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

private fun parseStageHighlightHex(hex: String, fallback: Color): Color =
    runCatching { Color(AndroidColor.parseColor(hex.trim())) }.getOrDefault(fallback)

private fun buildStagePreviewHighlightedLine(
    line: FfiHighlightedLine,
    isDark: Boolean,
    fallbackFg: Color,
): AnnotatedString = buildAnnotatedString {
    line.tokens.forEach { tok ->
        val rawHex = if (!isDark && !tok.lightFgHex.isNullOrBlank()) {
            tok.lightFgHex!!
        } else {
            tok.fgHex
        }
        pushStyle(
            SpanStyle(
                color = parseStageHighlightHex(rawHex, fallbackFg),
                fontWeight = if (tok.bold) FontWeight.SemiBold else FontWeight.Normal,
                fontStyle = if (tok.italic) FontStyle.Italic else FontStyle.Normal,
            ),
        )
        append(tok.text)
        pop()
    }
}

@Composable
private fun UnpairedWelcomeHero(
    localDaemonAvailable: Boolean,
    onOpenPairSheet: () -> Unit,
    onConnectLocal: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val btnShape = RoundedCornerShape(OrbitSpacing.md)

    Column(
        modifier = modifier
            .fillMaxWidth()
            .navigationBarsPadding()
            .padding(horizontal = OrbitSpacing.xl),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
    ) {
        Text(
            text = "Orbit Fleet",
            style = typography.title,
            color = colors.fgPrimary,
        )
        Text(
            text = "End-to-end encrypted multi-host control plane for Claude Code, Codex, and Antigravity.",
            style = typography.body,
            color = colors.fgSecondary,
        )
        Spacer(modifier = Modifier.height(OrbitSpacing.xs))
        Row(
            modifier = Modifier
                .heightIn(min = OrbitSpacing.touchTarget)
                .clip(btnShape)
                .background(colors.primary, btnShape)
                .clickable { onOpenPairSheet() }
                .padding(horizontal = OrbitSpacing.xl, vertical = OrbitSpacing.md),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        ) {
            OrbitLucideIcon(
                iconRes = OrbitLucideIcons.QrCode,
                contentDescription = null,
                tint = colors.onPrimary,
                size = OrbitSpacing.iconMd,
            )
            Text(
                text = "Pair Host",
                style = typography.bodySemiBold,
                color = colors.onPrimary,
            )
        }
        if (localDaemonAvailable) {
            Box(
                modifier = Modifier
                    .heightIn(min = OrbitSpacing.touchTarget)
                    .clip(btnShape)
                    .background(colors.subtleFill, btnShape)
                    .border(OrbitSpacing.hairline, colors.hairline, btnShape)
                    .clickable { onConnectLocal() }
                    .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.sm),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = "Connect Local Daemon",
                    style = typography.subheadMedium,
                    color = colors.fgPrimary,
                )
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun NewSessionZenCanvas(
    ui: OrbitUiState,
    onSelectProject: (String) -> Unit,
    onSelectHost: (String) -> Unit,
    onSetDraftUseWorktree: (Boolean) -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = LocalHapticFeedback.current

    val projects = remember(ui.selectedHostId, ui.sidebarView) {
        ui.launchpadProjects
    }
    val activeProjectLabel = remember(projects, ui.activeCwd) {
        projects.firstOrNull { OrbitFormatters.pathsEquivalent(it.path, ui.activeCwd) }?.name
            ?: OrbitFormatters.shortPath(ui.activeCwd)
    }
    val activeHost = ui.selectedHost
    val isHostOnline = activeHost?.connectionState == FfiConnectionState.ONLINE_DIRECT ||
        activeHost?.connectionState == FfiConnectionState.ONLINE_RELAY
    val activeBranch = ui.activeGitBranch
    val isDraftSession = ui.isNewSessionMode || ui.selectedAgentId == null

    var projectMenuExpanded by remember { mutableStateOf(false) }
    var hostMenuExpanded by remember { mutableStateOf(false) }
    var environmentMenuExpanded by remember { mutableStateOf(false) }

    fun connectionDotColor(state: FfiConnectionState): Color = when (state) {
        FfiConnectionState.ONLINE_DIRECT -> colors.directAdded
        FfiConnectionState.ONLINE_RELAY -> colors.relay
        FfiConnectionState.CONNECTING_DIRECT, FfiConnectionState.CONNECTING_RELAY -> colors.warning
        FfiConnectionState.DISCONNECTED -> colors.dangerRemoved
    }

    Column(
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = OrbitSpacing.lg)
            .padding(bottom = 24.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text(
            text = "What would you like to build?",
            style = typography.title.copy(
                fontSize = 23.sp,
                fontWeight = FontWeight.Medium,
                letterSpacing = (-0.35).sp,
            ),
            color = colors.fgPrimary,
            textAlign = TextAlign.Center,
            maxLines = 2,
        )

        Spacer(modifier = Modifier.height(14.dp))

        // Compact Contextual Readiness Pills: [Project ▾] [Host ▾] [Local / Worktree ▾]
        FlowRow(
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm, Alignment.CenterHorizontally),
            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        ) {
            // 1. Project Picker Pill
            Box {
                LaunchpadPillTrigger(
                    onClick = {
                        haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                        projectMenuExpanded = true
                    },
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.Folder,
                        contentDescription = null,
                        tint = colors.fgSecondary,
                        size = 14.dp,
                    )
                    Text(
                        text = activeProjectLabel,
                        style = typography.subheadMedium,
                        color = colors.fgPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.widthIn(max = 160.dp),
                    )
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.ChevronDown,
                        contentDescription = null,
                        tint = colors.fgMuted,
                        size = 14.dp,
                    )
                }

                OrbitCompactDropdownMenu(
                    expanded = projectMenuExpanded,
                    onDismissRequest = { projectMenuExpanded = false },
                    width = 252.dp,
                ) {
                    OrbitMenuSectionHeader(title = "Projects")
                    OrbitMenuScrollContainer(maxHeight = 240.dp) {
                        if (projects.isEmpty()) {
                            Text(
                                text = "No projects",
                                style = typography.meta,
                                color = colors.fgMuted,
                                modifier = Modifier.padding(horizontal = 16.dp, vertical = 12.dp),
                            )
                        } else {
                            projects.forEach { proj ->
                                val isSelected = OrbitFormatters.pathsEquivalent(proj.path, ui.activeCwd)
                                OrbitMenuOptionRow(
                                    title = proj.name,
                                    lucideIconRes = OrbitLucideIcons.Folder,
                                    selected = isSelected,
                                    onClick = {
                                        projectMenuExpanded = false
                                        onSelectProject(proj.path)
                                    },
                                )
                            }
                        }
                    }
                }
            }

            // 2. Host Picker Pill (multi-host only)
            if (ui.hosts.size > 1 && activeHost != null) {
                Box {
                    LaunchpadPillTrigger(
                        onClick = {
                            haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            hostMenuExpanded = true
                        },
                    ) {
                        Box(
                            modifier = Modifier
                                .size(6.dp)
                                .clip(CircleShape)
                                .background(connectionDotColor(activeHost.connectionState)),
                        )
                        Text(
                            text = activeHost.displayName,
                            style = typography.subheadMedium,
                            color = colors.fgPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.widthIn(max = 140.dp),
                        )
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.ChevronDown,
                            contentDescription = null,
                            tint = colors.fgMuted,
                            size = 14.dp,
                        )
                    }

                    OrbitCompactDropdownMenu(
                        expanded = hostMenuExpanded,
                        onDismissRequest = { hostMenuExpanded = false },
                        width = 264.dp,
                    ) {
                        OrbitMenuSectionHeader(title = "Hosts")
                        OrbitMenuScrollContainer(maxHeight = 220.dp) {
                            ui.hosts.forEach { host ->
                                val isSelected = host.hostId == ui.selectedHostId
                                val hostSub = buildString {
                                    append(OrbitFormatters.topBarConnectionLabel(host.connectionState, host.viaSshTunnel))
                                    host.lastPingMs?.let { append(" · ${it}ms") }
                                }
                                OrbitMenuOptionRow(
                                    title = host.displayName,
                                    subtitle = hostSub,
                                    selected = isSelected,
                                    leading = {
                                        Box(
                                            modifier = Modifier
                                                .size(7.dp)
                                                .clip(CircleShape)
                                                .background(connectionDotColor(host.connectionState)),
                                        )
                                    },
                                    trailingBadge = if (host.pendingApprovalCount > 0u) {
                                        {
                                            Box(
                                                modifier = Modifier
                                                    .clip(CircleShape)
                                                    .background(colors.warning.copy(alpha = 0.16f))
                                                    .padding(horizontal = 6.dp, vertical = 1.dp),
                                            ) {
                                                Text(
                                                    text = host.pendingApprovalCount.toString(),
                                                    style = typography.metaSemiBold,
                                                    color = colors.warning,
                                                )
                                            }
                                        }
                                    } else {
                                        null
                                    },
                                    onClick = {
                                        hostMenuExpanded = false
                                        onSelectHost(host.hostId)
                                    },
                                )
                            }
                        }
                    }
                }
            }

            // 3. Execution Environment Pill (Local / Worktree)
            if (isDraftSession) {
                Box {
                    LaunchpadPillTrigger(
                        onClick = {
                            haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            environmentMenuExpanded = true
                        },
                    ) {
                        OrbitLucideIcon(
                            iconRes = if (ui.draftUseWorktree) {
                                OrbitLucideIcons.GitBranch
                            } else {
                                OrbitLucideIcons.Laptop
                            },
                            contentDescription = null,
                            tint = colors.fgSecondary,
                            size = 14.dp,
                        )
                        Text(
                            text = if (ui.draftUseWorktree) "Worktree" else "Local",
                            style = typography.subheadMedium,
                            color = colors.fgPrimary,
                            maxLines = 1,
                        )
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.ChevronDown,
                            contentDescription = null,
                            tint = colors.fgMuted,
                            size = 14.dp,
                        )
                    }

                    OrbitCompactDropdownMenu(
                        expanded = environmentMenuExpanded,
                        onDismissRequest = { environmentMenuExpanded = false },
                        width = 288.dp,
                    ) {
                        OrbitMenuSectionHeader(
                            title = "Execution",
                            trailing = activeBranch,
                        )
                        OrbitMenuOptionRow(
                            title = "Local",
                            subtitle = "Work directly in project folder",
                            lucideIconRes = OrbitLucideIcons.Laptop,
                            selected = !ui.draftUseWorktree,
                            onClick = {
                                environmentMenuExpanded = false
                                onSetDraftUseWorktree(false)
                            },
                        )
                        OrbitMenuOptionRow(
                            title = "Worktree",
                            subtitle = "Isolated Git worktree for parallel tasks",
                            lucideIconRes = OrbitLucideIcons.GitBranch,
                            selected = ui.draftUseWorktree,
                            onClick = {
                                environmentMenuExpanded = false
                                onSetDraftUseWorktree(true)
                            },
                        )
                    }
                }
            }
        }

        // Quiet single-line Git branch or host connection caption
        if (activeHost != null && !isHostOnline) {
            Spacer(modifier = Modifier.height(10.dp))
            Row(
                horizontalArrangement = Arrangement.spacedBy(5.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Box(
                    modifier = Modifier
                        .size(6.dp)
                        .clip(CircleShape)
                        .background(connectionDotColor(activeHost.connectionState)),
                )
                Text(
                    text = "${OrbitFormatters.topBarConnectionLabel(activeHost.connectionState, activeHost.viaSshTunnel)} · ${activeHost.displayName}",
                    style = typography.meta,
                    color = colors.fgMuted,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        } else if (!activeBranch.isNullOrBlank()) {
            Spacer(modifier = Modifier.height(10.dp))
            Row(
                horizontalArrangement = Arrangement.spacedBy(4.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.GitBranch,
                    contentDescription = null,
                    tint = colors.fgMuted,
                    size = 12.dp,
                )
                Text(
                    text = if (ui.draftUseWorktree) "Worktree from $activeBranch" else activeBranch,
                    style = typography.meta,
                    color = colors.fgMuted,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}

@Composable
private fun LaunchpadPillTrigger(
    onClick: () -> Unit,
    content: @Composable () -> Unit,
) {
    val colors = OrbitTheme.colors
    Row(
        modifier = Modifier
            .height(34.dp)
            .clip(CircleShape)
            .background(colors.subtleFill, CircleShape)
            .clickable(onClick = onClick)
            .padding(horizontal = 12.dp),
        horizontalArrangement = Arrangement.spacedBy(5.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        content()
    }
}
