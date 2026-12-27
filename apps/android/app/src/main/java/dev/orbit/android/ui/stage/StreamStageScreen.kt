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
import androidx.compose.foundation.indication
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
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
import androidx.compose.material3.IconButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.material3.pulltorefresh.PullToRefreshDefaults
import androidx.compose.material3.pulltorefresh.rememberPullToRefreshState
import androidx.compose.material3.ripple
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.State
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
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
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.collapse
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.expand
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.Velocity
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitScopedOutcome
import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.store.PlanApprovalReducer
import dev.orbit.android.store.StageDeltaReducer
import dev.orbit.android.store.StagePrependOutcome
import dev.orbit.android.store.highlightWorkspaceCode
import dev.orbit.android.store.isSessionInFlight
import dev.orbit.android.store.loadOlderStagePrependParity
import dev.orbit.android.store.readWorkspaceFileChunk
import dev.orbit.android.ui.composer.OmniComposer
import dev.orbit.android.ui.sheets.orbitSyncedHorizontalPanContainer
import dev.orbit.android.ui.sheets.orbitSyncedHorizontalPanViewport
import dev.orbit.android.ui.sheets.rememberOrbitSyncedHorizontalPanState
import dev.orbit.android.ui.shell.OrbitFoldablePosture
import dev.orbit.android.ui.shell.formatCompactHostCardLabel
import dev.orbit.android.ui.shell.isOrbitWorkspaceCwdUnset
import dev.orbit.android.ui.theme.OrbitCompactDropdownMenu
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitMenuOptionRow
import dev.orbit.android.ui.theme.OrbitMenuScrollContainer
import dev.orbit.android.ui.theme.OrbitMenuSectionHeader
import dev.orbit.android.ui.theme.OrbitMotion
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitSubagentAvatar
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.orbitHorizontalScrollDrawerArbitration
import dev.orbit.android.ui.theme.rememberAmbientMotionActive
import dev.orbit.android.ui.theme.rememberReducedMotion
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.launch
import uniffi.orbit_ffi_uniffi.FfiConditionalTimerState
import uniffi.orbit_ffi_uniffi.FfiConnectionState
import uniffi.orbit_ffi_uniffi.FfiGoalStatus
import uniffi.orbit_ffi_uniffi.FfiHighlightedCode
import uniffi.orbit_ffi_uniffi.FfiHighlightedLine
import uniffi.orbit_ffi_uniffi.FfiProviderSubagentStatus
import uniffi.orbit_ffi_uniffi.FfiSessionBackgroundTaskStatus
import uniffi.orbit_ffi_uniffi.FfiStepDisplayMode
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

/**
 * Non-snapshot holder for scroll auto-follow, prior layout heights, and once-per-drag IME
 * dismissal so streaming updates and drags never trigger superfluous composition passes.
 */
private class StageScrollFollowState {
    var anchoredAtBottom: Boolean = true
    var pendingInitialBottomScroll: Boolean = true
    var prevViewportHeightPx: Int = 0
    var prevBottomDeckHeightPx: Int = 0
    var lastAutoScrolledSeq: ULong = 0uL
    var dismissedImeInCurrentDrag: Boolean = false
}

private val StagePillRipple = ripple(bounded = true)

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
    topBarClearanceDp: Dp = 0.dp,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val view = LocalView.current
    val haptics = LocalHapticFeedback.current
    val uriHandler = LocalUriHandler.current
    val externalLinkOpener = LocalExternalLinkOpener.current
    val scope = rememberCoroutineScope()
    val pullRefreshState = rememberPullToRefreshState()
    val focusManager = LocalFocusManager.current
    val keyboardController = LocalSoftwareKeyboardController.current
    val density = LocalDensity.current
    val effectiveTopClearance = topBarClearanceDp.coerceAtLeast(0.dp)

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
    val activeParentAgentId = ui.activeAgent?.parentAgentId?.trim()?.takeIf { it.isNotEmpty() }
    val (activeParentHostId, activeParentCard) = remember(
        activeParentAgentId,
        ui.activeAgent?.parentHostId,
        currentHostId,
        ui.hostDetail,
        ui.hostDetailsByHostId,
    ) {
        resolveParentAgentCard(
            ui = ui,
            parentHostId = ui.activeAgent?.parentHostId?.trim()?.takeIf { it.isNotEmpty() } ?: currentHostId,
            parentAgentId = activeParentAgentId,
        )
    }
    val activeParentTitle = activeParentCard?.title?.trim()?.takeIf { it.isNotEmpty() }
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
    val runningProviderSubagentsCount = remember(ui.hostDetail?.providerSubagents, currentAgentId) {
        if (currentAgentId.isBlank()) 0
        else ui.hostDetail?.providerSubagents?.get(currentAgentId).orEmpty().count {
            it.status == FfiProviderSubagentStatus.RUNNING
        }
    }
    val runningBackgroundTasksCount = remember(stage?.insights?.backgroundTasks) {
        stage?.insights?.backgroundTasks.orEmpty().count {
            it.status == FfiSessionBackgroundTaskStatus.RUNNING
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
    val totalRunningSubagentsCount = runningSubagents.size + runningProviderSubagentsCount
    val showBackgroundActivityWave = awaitingSubagents.isNotEmpty() || (
        !isActiveAgentRunning &&
            (totalRunningSubagentsCount > 0 || runningBackgroundTasksCount > 0 || armedTimersCount > 0 || activeGoalRunning)
        )

    val listState = rememberLazyListState()

    // Modal state for Image Gallery (`H-16`), Native Video/Audio/PDF Player, Rewind (`H-15`), Math Lightbox (`H-18`), File Link Fallback (`H-14`)
    var galleryRequest by remember { mutableStateOf<PromptGalleryRequest?>(null) }
    var nativeMediaRequest by remember { mutableStateOf<OrbitNativeMediaRequest?>(null) }
    var rewindRequest by remember { mutableStateOf<RewindDialogRequest?>(null) }
    var mathLightbox by remember { mutableStateOf<MathLightboxRequest?>(null) }
    var inlineFilePreview by remember { mutableStateOf<StageFilePreviewRequest?>(null) }

    val openWorkspaceFileEffective: (String, Int?, Int?) -> Unit = remember(
        onOpenWorkspaceFile,
        currentHostId,
        ui.selectedAgentId,
        ui.activeCwd,
        store,
    ) {
        { path, startLine, endLine ->
            val mediaKind = if (startLine == null && endLine == null) {
                OrbitNativeMediaKind.inferFromPath(path)
            } else {
                null
            }
            if (
                startLine == null &&
                currentHostId.isNotBlank() &&
                (mediaKind == OrbitNativeMediaKind.IMAGE || isDirectImagePreviewPath(path))
            ) {
                galleryRequest = PromptGalleryRequest(
                    hostId = currentHostId,
                    cwd = ui.activeCwd,
                    items = listOf(PromptGalleryItem(label = OrbitFormatters.shortPath(path), path = path)),
                    initialIndex = 0,
                )
            } else if (mediaKind != null && currentHostId.isNotBlank()) {
                val capturedHostId = currentHostId
                val capturedAgentId = ui.selectedAgentId
                val activeCwd = ui.activeCwd
                store.resolveMediaUrlAsync(capturedHostId, activeCwd, path) { rawStreamUrl ->
                    val latest = store.state.value
                    if (latest.selectedHostId != capturedHostId || latest.selectedAgentId != capturedAgentId) {
                        return@resolveMediaUrlAsync
                    }
                    val streamUrl = if (rawStreamUrl != null && mediaKind == OrbitNativeMediaKind.VIDEO) {
                        OrbitPromptImageCache.appendLoopbackMediaVariantQuery(rawStreamUrl, "stream=preview")
                    } else {
                        rawStreamUrl
                    }
                    if (!streamUrl.isNullOrBlank()) {
                        nativeMediaRequest = OrbitNativeMediaRequest(
                            kind = mediaKind,
                            hostId = capturedHostId,
                            cwd = activeCwd,
                            path = path,
                            title = OrbitFormatters.shortPath(path),
                            streamUrl = streamUrl,
                        )
                    } else if (onOpenWorkspaceFile != null) {
                        onOpenWorkspaceFile(path, startLine, endLine)
                    } else {
                        inlineFilePreview = StageFilePreviewRequest(
                            hostId = capturedHostId,
                            cwd = activeCwd,
                            path = path,
                            startLine = startLine,
                            endLine = endLine,
                        )
                    }
                }
            } else if (onOpenWorkspaceFile != null) {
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
    val latestActiveCwd by rememberUpdatedState(ui.activeCwd)
    val latestWorkspaceFiles by rememberUpdatedState(ui.workspaceFiles)
    val latestOpenWorkspaceFile by rememberUpdatedState(openWorkspaceFileEffective)
    val stageLinkHandler: (String) -> Unit = remember(
        uriHandler,
        externalLinkOpener,
        context,
        colors.isDark,
        toolbarArgb,
        store,
    ) {
        { rawHref ->
            openStageLink(
                rawHref = rawHref,
                activeCwd = latestActiveCwd,
                workspaceFiles = latestWorkspaceFiles,
                uriHandler = uriHandler,
                onOpenWorkspaceFile = latestOpenWorkspaceFile,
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
    val mathLightboxHandler: (String, String) -> Unit = remember {
        { tex, mathMl ->
            mathLightbox = MathLightboxRequest(tex = tex, mathMl = mathMl)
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
    val latestIsLoadingOlderTurns by rememberUpdatedState(ui.isLoadingOlderTurns)
    val latestAuxRev by rememberUpdatedState(prependedOverlay?.auxRevision ?: ui.stageAuxRevision)
    val latestSelectedHostId by rememberUpdatedState(ui.selectedHostId)
    val latestSelectedAgentId by rememberUpdatedState(ui.selectedAgentId)
    val latestOldestLoadedSeq by rememberUpdatedState(ui.stageOldestLoadedSeq)
    val latestIsForegroundModalActive by rememberUpdatedState(isForegroundModalActive)

    val scrollFollow = remember(ui.selectedHostId, ui.selectedAgentId) {
        StageScrollFollowState()
    }

    val stageNestedScrollConnection = remember(
        view,
        focusManager,
        keyboardController,
        listState,
        scrollFollow,
        ui.selectedHostId,
        ui.selectedAgentId,
    ) {
        object : NestedScrollConnection {
            override fun onPreScroll(available: Offset, source: NestedScrollSource): Offset {
                if (source == NestedScrollSource.UserInput) {
                    // ONLY dismiss keyboard on genuine user-initiated scroll (`H-61`), latched
                    // once per drag and gated on IME visibility to avoid 60-120 Hz binder IPC.
                    if (abs(available.y) > 2f && !scrollFollow.dismissedImeInCurrentDrag) {
                        scrollFollow.dismissedImeInCurrentDrag = true
                        val imeVisible = ViewCompat.getRootWindowInsets(view)
                            ?.isVisible(WindowInsetsCompat.Type.ime())
                            ?: true
                        if (imeVisible) {
                            focusManager.clearFocus()
                            keyboardController?.hide()
                        }
                    }
                    if (available.y > 0f) {
                        // User dragging downward (scrolling upward toward older turns):
                        // unpin auto-follow ONLY on genuine user upward scroll when scrollable.
                        if (listState.canScrollBackward) {
                            scrollFollow.anchoredAtBottom = false
                            scrollFollow.pendingInitialBottomScroll = false
                        }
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

            override fun onPostScroll(
                consumed: Offset,
                available: Offset,
                source: NestedScrollSource,
            ): Offset {
                if (source == NestedScrollSource.UserInput &&
                    (consumed.y < 0f || available.y < 0f) &&
                    !listState.canScrollForward
                ) {
                    scrollFollow.anchoredAtBottom = true
                }
                return Offset.Zero
            }

            override suspend fun onPostFling(consumed: Velocity, available: Velocity): Velocity {
                scrollFollow.dismissedImeInCurrentDrag = false
                return Velocity.Zero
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
        if (isLoadingOlderLocal || latestIsLoadingOlderTurns || pendingFallbackAnchor != null || !latestHasOlder) return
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
            val idx = info.index
            idx in rowsBefore.indices && rowsBefore[idx].stableKey == info.key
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
                    limitEvents = 200u,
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
                            store.loadOlderTimeline(limitEvents = 200u)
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
    val shouldTriggerAutoPrefetch by remember(listState) {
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
    val latestLastListIndex by rememberUpdatedState(lastListIndex)

    val canScrollForward by remember(listState) {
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
    var bottomDeckHeightPx by remember { mutableIntStateOf(0) }
    var lineageHeightPx by remember(ui.selectedHostId, ui.selectedAgentId) { mutableIntStateOf(0) }

    // Observe scroll quiescence off-composition via snapshotFlow so `listState.isScrollInProgress`
    // never invalidates StreamStageScreen composition during streaming or programmatic scroll.
    LaunchedEffect(listState, scrollFollow) {
        snapshotFlow { listState.isScrollInProgress to listState.canScrollForward }
            .distinctUntilChanged()
            .collect { (inProgress, canForward) ->
                if (!inProgress) {
                    scrollFollow.dismissedImeInCurrentDrag = false
                    if (!latestIsForegroundModalActive && !canForward) {
                        scrollFollow.anchoredAtBottom = true
                    }
                }
            }
    }

    LaunchedEffect(stageViewportHeightPx, activeDecisionCount, bottomDeckHeightPx, isForegroundModalActive) {
        if (isForegroundModalActive) {
            // Freeze Stage keyboard avoidance while in-window full-screen overlays own the IME (`H-61`).
            scrollFollow.prevViewportHeightPx = stageViewportHeightPx
            scrollFollow.prevBottomDeckHeightPx = bottomDeckHeightPx
            return@LaunchedEffect
        }
        val viewportShrank = scrollFollow.prevViewportHeightPx > 0 &&
            stageViewportHeightPx in 1 until scrollFollow.prevViewportHeightPx
        val deckGrew = scrollFollow.prevBottomDeckHeightPx > 0 &&
            bottomDeckHeightPx > scrollFollow.prevBottomDeckHeightPx
        scrollFollow.prevViewportHeightPx = stageViewportHeightPx
        scrollFollow.prevBottomDeckHeightPx = bottomDeckHeightPx
        if (latestStageRows.isNotEmpty() &&
            scrollFollow.anchoredAtBottom &&
            (viewportShrank || deckGrew || activeDecisionCount > 0)
        ) {
            listState.scrollToItem(latestLastListIndex, scrollOffset = 100_000)
        }
    }

    // Smart auto-scroll to bottom on initial session open/hydration and ONLY when stageSeq advances
    // (never when prepending older history). Tracking `hasStageRows` ensures remote sessions whose
    // `latestSeq` is pre-populated from `card.latestSeq` while `turns` are still empty still jump
    // cleanly to the bottom the instant initial rows arrive.
    val stageSeq = stage?.latestSeq ?: 0uL
    val hasStageRows = stageRows.isNotEmpty()
    LaunchedEffect(ui.selectedHostId, ui.selectedAgentId) {
        scrollFollow.anchoredAtBottom = true
        scrollFollow.pendingInitialBottomScroll = true
        scrollFollow.lastAutoScrolledSeq = 0uL
        scrollFollow.dismissedImeInCurrentDrag = false
        userArmedOlderPrefetch = false
        disarmedAtTopAfterRestore = false
    }
    LaunchedEffect(ui.selectedHostId, ui.selectedAgentId, hasStageRows) {
        val expectedHostId = ui.selectedHostId
        val expectedAgentId = ui.selectedAgentId
        if (!hasStageRows || !scrollFollow.pendingInitialBottomScroll) return@LaunchedEffect
        scrollFollow.pendingInitialBottomScroll = false
        scrollFollow.lastAutoScrolledSeq = stageSeq
        if (!isLoadingOlderLocal &&
            !latestIsLoadingOlderTurns &&
            pendingFallbackAnchor == null &&
            latestSelectedHostId == expectedHostId &&
            latestSelectedAgentId == expectedAgentId &&
            scrollFollow.anchoredAtBottom
        ) {
            listState.scrollToItem(latestLastListIndex, scrollOffset = 100_000)
            withFrameNanos { }
            if (scrollFollow.anchoredAtBottom &&
                !listState.isScrollInProgress &&
                listState.canScrollForward &&
                latestStageRows.isNotEmpty() &&
                latestSelectedHostId == expectedHostId &&
                latestSelectedAgentId == expectedAgentId
            ) {
                listState.scrollToItem(latestLastListIndex, scrollOffset = 100_000)
            }
        }
    }
    LaunchedEffect(ui.selectedHostId, ui.selectedAgentId, stageSeq) {
        val expectedHostId = ui.selectedHostId
        val expectedAgentId = ui.selectedAgentId
        val prevSeq = scrollFollow.lastAutoScrolledSeq
        if (latestStageRows.isEmpty() || scrollFollow.pendingInitialBottomScroll) return@LaunchedEffect
        if (stageSeq > prevSeq) {
            scrollFollow.lastAutoScrolledSeq = stageSeq
            if (!isLoadingOlderLocal &&
                !latestIsLoadingOlderTurns &&
                pendingFallbackAnchor == null &&
                latestSelectedHostId == expectedHostId &&
                latestSelectedAgentId == expectedAgentId &&
                scrollFollow.anchoredAtBottom
            ) {
                if (prevSeq == 0uL) {
                    listState.scrollToItem(latestLastListIndex, scrollOffset = 100_000)
                } else {
                    listState.animateScrollToItem(latestLastListIndex, scrollOffset = 100_000)
                }
            }
        }
    }

    val showBottomControls = ui.hosts.isNotEmpty() ||
        activeDecisionCount > 0 ||
        awaitingSubagents.isNotEmpty() ||
        ui.composer.text.isNotEmpty() ||
        ui.composer.hasContextAttachments

    val plans = remember(mergedPermissions) {
        mergedPermissions.filterIsInstance<FfiTimelineItem.PermissionRequest>()
            .mapNotNull(PlanApprovalReducer::detectPlanApproval)
    }
    val normalPermissions = remember(mergedPermissions, plans) {
        if (plans.isEmpty()) {
            mergedPermissions
        } else {
            val planIds = plans.mapTo(HashSet(plans.size)) { it.requestId }
            mergedPermissions.filterNot { item ->
                item is FfiTimelineItem.PermissionRequest && item.requestId in planIds
            }
        }
    }

    val bottomDeckContent: @Composable () -> Unit = {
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
    val lineageHeightDp = with(density) { lineageHeightPx.toDp() }
    val overlayTopClearance = effectiveTopClearance + lineageHeightDp
    val scrollUnderEnabled = tabletop == null && showBottomControls && !inlineTerminalOpen

    // Dismiss keyboard ONLY on unconsumed taps inside the Stage message canvas (`P0-1`, `H-61`),
    // NEVER on the outer Box that wraps floating `OmniComposer` / `StickyDecisionBar`!
    val dismissKeyboardOnCanvasTap = Modifier.pointerInput(view, focusManager, keyboardController, scrollFollow) {
        awaitEachGesture {
            val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Final)
            if (down.isConsumed) return@awaitEachGesture
            val up = waitForUpOrCancellation(pass = PointerEventPass.Final)
            scrollFollow.dismissedImeInCurrentDrag = false
            if (up != null && !up.isConsumed) {
                focusManager.clearFocus()
                val imeVisible = ViewCompat.getRootWindowInsets(view)
                    ?.isVisible(WindowInsetsCompat.Type.ime())
                    ?: true
                if (imeVisible) {
                    keyboardController?.hide()
                }
            }
        }
    }

    val rowOpenImageGallery = remember(currentHostId, ui.activeCwd) {
        { items: List<PromptGalleryItem>, idx: Int ->
            if (currentHostId.isNotBlank()) {
                galleryRequest = PromptGalleryRequest(
                    hostId = currentHostId,
                    cwd = ui.activeCwd,
                    items = items,
                    initialIndex = idx,
                )
            }
        }
    }
    val rowOpenFileBadge = remember(stageLinkHandler) { { path: String -> stageLinkHandler(path) } }
    val rowCopyPrompt = remember(context, store) {
        { text: String ->
            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
            cm?.setPrimaryClip(ClipData.newPlainText("user_prompt", text))
            store.showToast(context.getString(R.string.stage_w1_copied_prompt))
        }
    }
    val rowCopyReply = remember(context, store) {
        { replyText: String ->
            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
            cm?.setPrimaryClip(ClipData.newPlainText("assistant_reply", replyText))
            store.showToast(context.getString(R.string.stage_w1_copied_reply))
        }
    }
    val rowRequestRewind = remember(currentHostId, currentAgentId) {
        { seq: ULong, promptText: String ->
            if (currentHostId.isNotBlank() && currentAgentId.isNotBlank()) {
                rewindRequest = RewindDialogRequest(
                    hostId = currentHostId,
                    agentId = currentAgentId,
                    toSeq = seq,
                    promptText = promptText,
                )
            }
        }
    }
    val rowOpenDiffFile = remember(onOpenDiffForFile, currentHostId, ui.activeCwd) {
        { filePath: String ->
            if (currentHostId.isNotBlank() && isDirectImagePreviewPath(filePath)) {
                galleryRequest = PromptGalleryRequest(
                    hostId = currentHostId,
                    cwd = ui.activeCwd,
                    items = listOf(
                        PromptGalleryItem(
                            path = filePath,
                            label = OrbitFormatters.shortPath(filePath),
                        ),
                    ),
                    initialIndex = 0,
                )
            } else {
                onOpenDiffForFile(filePath)
            }
        }
    }
    val rowQuoteDiffLine = remember(store) {
        { path: String, lineLabel: String, content: String ->
            store.addQuotedDiffLine(path, lineLabel, content)
        }
    }
    val rowInterruptDeliver = remember(store) { { store.interruptAgentAndContinue() } }
    val rowOpenSourceAgent = remember(store) {
        { hId: String, aId: String -> store.selectHostAndAgent(hId, aId) }
    }

    val stageStreamContent: @Composable (Modifier) -> Unit = { boxModifier ->
        Box(
            modifier = boxModifier
                .fillMaxWidth()
                .onSizeChanged { size ->
                    if (stageViewportHeightPx != size.height) {
                        stageViewportHeightPx = size.height
                    }
                },
        ) {
            if (ui.hosts.isEmpty()) {
                Box(
                    modifier = Modifier
                        .fillMaxSize()
                        .verticalScroll(rememberScrollState())
                        .padding(
                            top = effectiveTopClearance + OrbitSpacing.lg,
                            bottom = OrbitSpacing.lg,
                        ),
                    contentAlignment = Alignment.Center,
                ) {
                    UnpairedWelcomeHero(
                        localDaemonAvailable = ui.localDaemonUri != null,
                        onOpenPairSheet = onOpenPairSheet,
                        onConnectLocal = { store.discoverLocalDaemon() },
                    )
                }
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
                            modifier = Modifier
                                .align(Alignment.TopCenter)
                                .padding(top = overlayTopClearance),
                        )
                    },
                ) {
                    if (stageRows.isEmpty()) {
                        Box(
                            modifier = Modifier
                                .fillMaxSize()
                                .then(dismissKeyboardOnCanvasTap)
                                .verticalScroll(rememberScrollState())
                                .padding(
                                    top = overlayTopClearance,
                                    bottom = if (scrollUnderEnabled) bottomDeckHeightDp else 0.dp,
                                ),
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
                                top = overlayTopClearance + OrbitSpacing.md,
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
                                        stepDisplayMode = ui.stepDisplayMode,
                                        isProviderSubagent = false,
                                        parentHostId = activeParentHostId,
                                        parentAgentId = activeParentAgentId,
                                        parentAgentTitle = activeParentTitle,
                                        onOpenImageGallery = rowOpenImageGallery,
                                        onOpenFileBadge = rowOpenFileBadge,
                                        onCopyPrompt = rowCopyPrompt,
                                        onCopyReply = rowCopyReply,
                                        onRequestRewind = rowRequestRewind,
                                        onOpenDiffFile = rowOpenDiffFile,
                                        onQuoteDiffLine = rowQuoteDiffLine,
                                        onInterruptDeliver = rowInterruptDeliver,
                                        onOpenSourceAgent = rowOpenSourceAgent,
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
                                        awaitingSubagents = awaitingSubagents,
                                        runningSubagents = runningSubagents,
                                        totalRunningSubagentsCount = totalRunningSubagentsCount,
                                        runningBackgroundTasksCount = runningBackgroundTasksCount,
                                        armedTimersCount = armedTimersCount,
                                        activeGoalRunning = activeGoalRunning,
                                        isForegroundRunning = isActiveAgentRunning,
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
                                        modifier = Modifier.padding(top = OrbitSpacing.xs),
                                    )
                                }
                            }

                            // Trailing scroll-under clearance so last row & ActivityWave clear BOTH
                            // the bottom feather veil (34dp) AND the 48dp Jump-to-Bottom FAB (`H-19`).
                            if (hasTrailingClearance) {
                                item(
                                    key = "stage_composer_clearance",
                                    contentType = "clearance",
                                ) {
                                    val clearanceDp = if (scrollUnderEnabled) {
                                        (bottomDeckHeightDp + 56.dp).coerceAtLeast(124.dp)
                                    } else {
                                        48.dp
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
                    enter = fadeIn(OrbitMotion.uiSpecCurrent<Float>()),
                    exit = fadeOut(OrbitMotion.exitSpecCurrent<Float>()),
                    modifier = Modifier
                        .align(Alignment.TopCenter)
                        .padding(top = overlayTopClearance + OrbitSpacing.sm),
                ) {
                    val pillShape = CircleShape
                    Row(
                        modifier = Modifier
                            .clip(pillShape)
                            .background(colors.elevated.copy(alpha = 0.94f), pillShape)
                            .border(OrbitSpacing.hairline, colors.borderDefault, pillShape)
                            .padding(horizontal = OrbitSpacing.md, vertical = 6.dp)
                            .semantics(mergeDescendants = true) {
                                liveRegion = LiveRegionMode.Polite
                            },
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

            // Token-backed scroll-under canvas feather gradient veil (`H-19`)
            if (scrollUnderEnabled) {
                val canvasColor = colors.canvas
                val bottomVeilBrush = remember(canvasColor) {
                    Brush.verticalGradient(
                        0.00f to canvasColor.copy(alpha = 0.00f),
                        0.35f to canvasColor.copy(alpha = 0.45f),
                        0.72f to canvasColor.copy(alpha = 0.88f),
                        1.00f to canvasColor,
                    )
                }
                Box(
                    modifier = Modifier
                        .align(Alignment.BottomCenter)
                        .fillMaxWidth()
                        .height((bottomDeckHeightDp + 34.dp).coerceAtLeast(56.dp))
                        .background(bottomVeilBrush),
                )
            }

            // Exact Desktop/Harmony Jump-to-Bottom Button (`H-11`):
            // 48dp touch target -> 32dp circle + 16dp Lucide ArrowDown + concentric 28dp rotating arc spinner
            AnimatedVisibility(
                visible = stageRows.isNotEmpty() && canScrollForward,
                enter = fadeIn(OrbitMotion.uiSpecCurrent<Float>()),
                exit = fadeOut(OrbitMotion.exitSpecCurrent<Float>()),
                modifier = Modifier
                    .align(Alignment.BottomCenter)
                    .padding(
                        bottom = if (scrollUnderEnabled) {
                            bottomDeckHeightDp + OrbitSpacing.xs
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
                        scrollFollow.anchoredAtBottom = true
                        scope.launch {
                            if (latestStageRows.isNotEmpty() &&
                                latestSelectedHostId == expectedHostId &&
                                latestSelectedAgentId == expectedAgentId
                            ) {
                                listState.animateScrollToItem(latestLastListIndex, scrollOffset = 100_000)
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
                            if (bottomDeckHeightPx != size.height) {
                                bottomDeckHeightPx = size.height
                            }
                        },
                ) {
                    bottomDeckContent()
                }
            }
        }
    }

    var windowTop by remember { mutableStateOf(0.dp) }
    val inlineMediaContext = remember(store, currentHostId, ui.activeCwd) {
        if (currentHostId.isBlank()) {
            null
        } else {
            OrbitInlineMediaContext(
                store = store,
                hostId = currentHostId,
                cwd = ui.activeCwd,
                onOpenImage = { req -> galleryRequest = req },
                onOpenMedia = { req -> nativeMediaRequest = req },
            )
        }
    }
    CompositionLocalProvider(
        LocalStageLinkHandler provides stageLinkHandler,
        LocalMathLightboxHandler provides mathLightboxHandler,
        LocalInlineMediaContext provides inlineMediaContext,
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
            Box(
                modifier = if (tabletop == null) {
                    Modifier.weight(1f).fillMaxWidth()
                } else {
                    Modifier
                        .height((tabletop.upperStageHeightDp - windowTop).coerceAtLeast(0.dp))
                        .fillMaxWidth()
                },
            ) {
                stageStreamContent(Modifier.fillMaxSize())

                // Token-backed feather backing when multi-peer lineage strip is mounted below floating top bar
                if (lineageHeightPx > 0) {
                    val canvasColor = colors.canvas
                    val lineageVeilBrush = remember(canvasColor) {
                        Brush.verticalGradient(
                            0.00f to canvasColor.copy(alpha = 0.96f),
                            0.78f to canvasColor.copy(alpha = 0.90f),
                            1.00f to canvasColor.copy(alpha = 0.00f),
                        )
                    }
                    Box(
                        modifier = Modifier
                            .align(Alignment.TopCenter)
                            .fillMaxWidth()
                            .padding(top = effectiveTopClearance)
                            .height(lineageHeightDp + 10.dp)
                            .background(lineageVeilBrush),
                    )
                }

                Box(
                    modifier = Modifier
                        .align(Alignment.TopCenter)
                        .fillMaxWidth()
                        .padding(top = effectiveTopClearance)
                        .onSizeChanged { size ->
                            if (lineageHeightPx != size.height) {
                                lineageHeightPx = size.height
                            }
                        },
                ) {
                    StageLineage(
                        ui = ui,
                        store = store,
                        onOpenDiffFile = onOpenDiffForFile,
                        onInspectSubagent = onInspectSubagent,
                    )
                }

                // Floating error overlay (zero layout jump / zero scroll shift)
                ui.lastError?.let { err ->
                    val errorShape = RoundedCornerShape(OrbitSpacing.sm)
                    Row(
                        modifier = Modifier
                            .align(Alignment.TopCenter)
                            .fillMaxWidth()
                            .padding(
                                start = OrbitSpacing.lg,
                                end = OrbitSpacing.lg,
                                top = overlayTopClearance + OrbitSpacing.xs,
                                bottom = OrbitSpacing.xs,
                            )
                            .clip(errorShape)
                            .background(colors.dangerBg, errorShape)
                            .border(
                                OrbitSpacing.hairline,
                                colors.dangerRemoved.copy(alpha = 0.45f),
                                errorShape,
                            )
                            .padding(start = OrbitSpacing.md)
                            .semantics {
                                liveRegion = LiveRegionMode.Polite
                            },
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
                        IconButton(
                            onClick = { store.dismissError() },
                            modifier = Modifier.size(OrbitSpacing.touchTarget),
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

    // Fullscreen Native Video / Audio / PDF Player (HTTP 206 Range streaming)
    nativeMediaRequest?.let { req ->
        OrbitNativeMediaDialog(
            request = req,
            onDismiss = { nativeMediaRequest = null },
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
    stepDisplayMode: FfiStepDisplayMode = FfiStepDisplayMode.EXPAND_ACTIVE,
    isProviderSubagent: Boolean = false,
    parentHostId: String? = null,
    parentAgentId: String? = null,
    parentAgentTitle: String? = null,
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
            if (shouldRenderUserPromptAsDelegatedDirective(
                    isProviderSubagent = isProviderSubagent,
                    turnIndex = row.turnIndex,
                    hasBadges = row.prompt.badges.isNotEmpty(),
                    parentAgentId = parentAgentId,
                )
            ) {
                DelegatedUserPromptRow(
                    prompt = row.prompt,
                    hostId = hostId,
                    activeCwd = activeCwd,
                    store = store,
                    sourceTitle = parentAgentTitle,
                    sourceAgentId = parentAgentId,
                    sourceHostId = parentHostId ?: hostId.takeIf { it.isNotBlank() },
                    currentAgentId = agentId,
                    onOpenImageGallery = onOpenImageGallery,
                    onOpenFileBadge = onOpenFileBadge,
                    onCopyPrompt = onCopyPrompt,
                    onOpenSourceAgent = onOpenSourceAgent,
                )
            } else {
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
        }

        is StageDisplayRow.AgentMessage -> {
            AgentMessageBody(
                message = row.message,
                onInterruptDeliver = onInterruptDeliver,
                onOpenSourceAgent = onOpenSourceAgent,
                currentHostId = hostId,
                currentAgentId = agentId,
                onCopyPrompt = onCopyPrompt,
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
                onOpenFilePath = onOpenFileBadge,
                stepDisplayMode = stepDisplayMode,
                onInterruptDeliver = onInterruptDeliver,
                currentHostId = hostId,
                currentAgentId = agentId,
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
                onOpenFilePath = onOpenFileBadge,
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
            StageCompactionDividerRow(label = row.label, isLive = row.isLive)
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
    val animateSpinner = rememberAmbientMotionActive(isVisible = isRunning)
    val a11yDesc = if (isRunning) {
        stringResource(R.string.stage_w1_scroll_latest_streaming)
    } else {
        stringResource(R.string.stage_scroll_bottom)
    }

    // Keep animation as State<Float> and read strictly inside graphicsLayer (compositor phase)
    // so active streaming never triggers 60-120 Hz recompositions.
    val rotationState: State<Float>? = if (animateSpinner) {
        val transition = rememberInfiniteTransition(label = "orbit_jump_spinner")
        transition.animateFloat(
            initialValue = 0f,
            targetValue = 360f,
            animationSpec = infiniteRepeatable(
                animation = tween(durationMillis = 1050, easing = LinearEasing),
                repeatMode = RepeatMode.Restart,
            ),
            label = "orbit_jump_arc_deg",
        )
    } else {
        null
    }

    val interactionSource = remember { MutableInteractionSource() }
    Box(
        modifier = modifier
            .size(OrbitSpacing.touchTarget)
            .clip(CircleShape)
            .semantics(mergeDescendants = true) {
                contentDescription = a11yDesc
            }
            .clickable(
                interactionSource = interactionSource,
                indication = null,
                role = Role.Button,
                onClick = onClick,
            ),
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
                modifier = Modifier
                    .fillMaxSize()
                    .indication(interactionSource, StagePillRipple),
                contentAlignment = Alignment.Center,
            ) {
                if (isRunning) {
                    val primaryCol = colors.primary
                    val trackCol = colors.borderDefault.copy(alpha = 0.28f)
                    Canvas(
                        modifier = Modifier
                            .size(28.dp)
                            .graphicsLayer {
                                rotationZ = rotationState?.value ?: 0f
                            },
                    ) {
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
                            startAngle = -90f,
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
    awaitingSubagents: List<ScopedChildSubagent>,
    runningSubagents: List<ScopedChildSubagent>,
    totalRunningSubagentsCount: Int,
    runningBackgroundTasksCount: Int,
    armedTimersCount: Int,
    activeGoalRunning: Boolean,
    isForegroundRunning: Boolean,
    onOpenSubagent: (ScopedChildSubagent) -> Unit,
    onOpenAutomations: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val waveScrollState = rememberScrollState()

    Row(
        modifier = modifier
            .fillMaxWidth()
            .orbitHorizontalScrollDrawerArbitration(waveScrollState)
            .horizontalScroll(waveScrollState),
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (awaitingSubagents.isNotEmpty()) {
            val first = awaitingSubagents.first()
            ActivityWavePill(onClick = { onOpenSubagent(first) }) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.TriangleAlert,
                    contentDescription = null,
                    tint = colors.warning,
                    size = 13.dp,
                )
                Text(
                    text = stringResource(R.string.stage_w1_activity_awaiting_subagents, awaitingSubagents.size),
                    style = typography.metaMedium.copy(fontFeatureSettings = "tnum"),
                    color = colors.warning,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }

        if (!isForegroundRunning && totalRunningSubagentsCount > 0) {
            val first = runningSubagents.firstOrNull()
            ActivityWavePill(onClick = { if (first != null) onOpenSubagent(first) else onOpenAutomations() }) {
                if (first != null) {
                    OrbitSubagentAvatar(
                        seed = first.agent.agentId,
                        size = 16.dp,
                        statusDotColor = colors.primary,
                    )
                } else {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.Layers,
                        contentDescription = null,
                        tint = colors.primary,
                        size = 13.dp,
                    )
                }
                Text(
                    text = stringResource(R.string.stage_w1_activity_running_subagents, totalRunningSubagentsCount),
                    style = typography.metaMedium.copy(fontFeatureSettings = "tnum"),
                    color = colors.fgSecondary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }

        if (!isForegroundRunning && runningBackgroundTasksCount > 0) {
            ActivityWavePill(onClick = onOpenAutomations) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.Terminal,
                    contentDescription = null,
                    tint = colors.fgSecondary,
                    size = 13.dp,
                )
                Text(
                    text = stringResource(R.string.stage_w1_activity_background_tasks, runningBackgroundTasksCount),
                    style = typography.metaMedium.copy(fontFeatureSettings = "tnum"),
                    color = colors.fgSecondary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }

        if (!isForegroundRunning && armedTimersCount > 0) {
            ActivityWavePill(onClick = onOpenAutomations) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.Timer,
                    contentDescription = null,
                    tint = colors.fgSecondary,
                    size = 13.dp,
                )
                Text(
                    text = stringResource(R.string.stage_w1_activity_timers, armedTimersCount),
                    style = typography.metaMedium.copy(fontFeatureSettings = "tnum"),
                    color = colors.fgSecondary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }

        if (!isForegroundRunning && activeGoalRunning) {
            ActivityWavePill(onClick = onOpenAutomations) {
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
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}

@Composable
private fun ActivityWavePill(
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    content: @Composable RowScope.() -> Unit,
) {
    val colors = OrbitTheme.colors
    val interactionSource = remember { MutableInteractionSource() }
    val pillShape = CircleShape
    Box(
        modifier = modifier
            .heightIn(min = OrbitSpacing.touchTarget)
            .widthIn(min = OrbitSpacing.touchTarget)
            .semantics(mergeDescendants = true) {}
            .clickable(
                interactionSource = interactionSource,
                indication = null,
                role = Role.Button,
                onClick = onClick,
            ),
        contentAlignment = Alignment.Center,
    ) {
        Row(
            modifier = Modifier
                .heightIn(min = 32.dp)
                .clip(pillShape)
                .background(colors.subtleFill, pillShape)
                .border(OrbitSpacing.hairline, colors.hairline, pillShape)
                .indication(interactionSource, StagePillRipple)
                .padding(horizontal = OrbitSpacing.md, vertical = 6.dp),
            horizontalArrangement = Arrangement.spacedBy(6.dp),
            verticalAlignment = Alignment.CenterVertically,
            content = content,
        )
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

    val defaultCodeFg = colors.fgPrimary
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
                            overflow = TextOverflow.MiddleEllipsis,
                            modifier = Modifier.weight(1f, fill = false),
                        )
                        if (lineBadge != null) {
                            Text(
                                text = lineBadge,
                                style = typography.codeMedium.copy(fontFeatureSettings = "tnum"),
                                color = colors.primary,
                                maxLines = 1,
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
                        overflow = TextOverflow.MiddleEllipsis,
                    )
                }

                val copyDesc = if (copied) {
                    stringResource(R.string.nav_copied)
                } else {
                    stringResource(R.string.nav_copy_path)
                }
                IconButton(
                    onClick = {
                        haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                        val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                        cm?.setPrimaryClip(ClipData.newPlainText("file_path", request.path))
                        copied = true
                    },
                    modifier = Modifier.size(OrbitSpacing.touchTarget),
                ) {
                    OrbitLucideIcon(
                        iconRes = if (copied) OrbitLucideIcons.Check else OrbitLucideIcons.Copy,
                        contentDescription = copyDesc,
                        tint = if (copied) colors.directAdded else colors.fgSecondary,
                        size = 16.dp,
                    )
                }

                IconButton(
                    onClick = onDismiss,
                    modifier = Modifier.size(OrbitSpacing.touchTarget),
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
                        val loadingDesc = stringResource(R.string.files_loading)
                        CircularProgressIndicator(
                            modifier = Modifier
                                .size(24.dp)
                                .align(Alignment.Center)
                                .semantics { contentDescription = loadingDesc },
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
                                .padding(OrbitSpacing.xl)
                                .semantics { liveRegion = LiveRegionMode.Polite },
                        )
                    }
                    fileState != null -> {
                        val file = fileState ?: return@Box
                        if (file.contentKind.equals("image", ignoreCase = true)) {
                            var imgEntry by remember(request.hostId, request.cwd, request.path) {
                                mutableStateOf(
                                    OrbitPromptImageCache.getCached(request.hostId, request.path, request.cwd, thumbnail = false),
                                )
                            }
                            LaunchedEffect(request.hostId, request.cwd, request.path) {
                                if (imgEntry?.status == PromptImageStatus.READY && imgEntry?.bitmap != null) return@LaunchedEffect
                                imgEntry = OrbitPromptImageCache.load(
                                    store = store,
                                    hostId = request.hostId,
                                    cwd = request.cwd,
                                    path = request.path,
                                    thumbnail = false,
                                )
                            }
                            val readyBmp = imgEntry?.bitmap
                            if (readyBmp != null) {
                                androidx.compose.foundation.Image(
                                    bitmap = readyBmp,
                                    contentDescription = OrbitFormatters.shortPath(request.path),
                                    contentScale = androidx.compose.ui.layout.ContentScale.Fit,
                                    modifier = Modifier
                                        .fillMaxSize()
                                        .padding(OrbitSpacing.lg)
                                        .clip(RoundedCornerShape(10.dp)),
                                )
                            } else {
                                CircularProgressIndicator(
                                    modifier = Modifier
                                        .size(24.dp)
                                        .align(Alignment.Center),
                                    strokeWidth = 2.dp,
                                    color = colors.primary,
                                )
                            }
                        } else if (
                            file.contentKind.equals("video", ignoreCase = true) ||
                            file.contentKind.equals("audio", ignoreCase = true) ||
                            file.contentKind.equals("pdf", ignoreCase = true)
                        ) {
                            var previewMediaReq by remember { mutableStateOf<OrbitNativeMediaRequest?>(null) }
                            val mediaKind = when {
                                file.contentKind.equals("video", ignoreCase = true) -> OrbitNativeMediaKind.VIDEO
                                file.contentKind.equals("audio", ignoreCase = true) -> OrbitNativeMediaKind.AUDIO
                                else -> OrbitNativeMediaKind.PDF
                            }
                            Column(
                                modifier = Modifier
                                    .align(Alignment.Center)
                                    .padding(OrbitSpacing.xl),
                                horizontalAlignment = Alignment.CenterHorizontally,
                                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                            ) {
                                OrbitLucideIcon(
                                    iconRes = when (mediaKind) {
                                        OrbitNativeMediaKind.VIDEO -> OrbitLucideIcons.Film
                                        OrbitNativeMediaKind.AUDIO -> OrbitLucideIcons.Music
                                        else -> OrbitLucideIcons.FileText
                                    },
                                    contentDescription = null,
                                    tint = colors.primary,
                                    size = 32.dp,
                                )
                                Text(
                                    text = OrbitFormatters.shortPath(request.path),
                                    style = typography.subheadSemiBold,
                                    color = colors.fgPrimary,
                                    maxLines = 2,
                                    overflow = TextOverflow.MiddleEllipsis,
                                )
                                androidx.compose.material3.FilledTonalButton(
                                    onClick = {
                                        store.resolveMediaUrlAsync(request.hostId, request.cwd, request.path) { rawStreamUrl ->
                                            val streamUrl = if (rawStreamUrl != null && mediaKind == OrbitNativeMediaKind.VIDEO) {
                                                OrbitPromptImageCache.appendLoopbackMediaVariantQuery(rawStreamUrl, "stream=preview")
                                            } else {
                                                rawStreamUrl
                                            }
                                            if (!streamUrl.isNullOrBlank()) {
                                                previewMediaReq = OrbitNativeMediaRequest(
                                                    kind = mediaKind,
                                                    hostId = request.hostId,
                                                    cwd = request.cwd,
                                                    path = request.path,
                                                    title = OrbitFormatters.shortPath(request.path),
                                                    streamUrl = streamUrl,
                                                )
                                            }
                                        }
                                    },
                                ) {
                                    Text(
                                        text = stringResource(
                                            if (mediaKind == OrbitNativeMediaKind.PDF) {
                                                R.string.stage_media_open_pdf
                                            } else {
                                                R.string.stage_media_play
                                            },
                                        ),
                                        style = typography.subheadMedium,
                                    )
                                }
                            }
                            previewMediaReq?.let { mediaReq ->
                                OrbitNativeMediaDialog(
                                    request = mediaReq,
                                    onDismiss = { previewMediaReq = null },
                                )
                            }
                        } else if (!file.contentKind.equals("text", ignoreCase = true)) {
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
                            val gutterDigits = remember(totalCount) {
                                maxOf(4, totalCount.toString().length)
                            }
                            val fontScale = LocalDensity.current.fontScale.coerceAtLeast(1f)
                            val gutterMinWidthDp = remember(gutterDigits, fontScale) {
                                ((gutterDigits * 8.5f + 12f) * fontScale).dp.coerceAtLeast(42.dp)
                            }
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
                                                text = lineNumber.toString(),
                                                style = typography.code.copy(fontFeatureSettings = "tnum"),
                                                color = if (isTargeted) colors.primary else colors.fgMuted,
                                                textAlign = TextAlign.End,
                                                softWrap = false,
                                                maxLines = 1,
                                                modifier = Modifier
                                                    .widthIn(min = gutterMinWidthDp)
                                                    .padding(end = OrbitSpacing.sm),
                                            )
                                            Box(
                                                modifier = Modifier
                                                    .weight(1f)
                                                    .orbitSyncedHorizontalPanViewport(codePanState),
                                            ) {
                                                if (idx < highlightedLines.size) {
                                                    val highlightedLine = highlightedLines[idx]
                                                    val annotatedLine = remember(highlightedLine, colors.isDark, defaultCodeFg) {
                                                        buildStagePreviewHighlightedLine(
                                                            line = highlightedLine,
                                                            isDark = colors.isDark,
                                                            fallbackFg = defaultCodeFg,
                                                        )
                                                    }
                                                    Text(
                                                        text = annotatedLine,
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
        val packed = if (!isDark && tok.lightFgRgb != 0u) tok.lightFgRgb else tok.fgRgb
        val tokenColor = if (packed != 0u) {
            packedRgbToComposeColor(packed)
        } else {
            val lightHex = tok.lightFgHex
            val rawHex = if (!isDark && !lightHex.isNullOrBlank()) {
                lightHex
            } else {
                tok.fgHex
            }
            parseStageHighlightHex(rawHex, fallbackFg)
        }
        pushStyle(
            SpanStyle(
                color = tokenColor,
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
            text = stringResource(R.string.stage_unpaired_title),
            style = typography.title,
            color = colors.fgPrimary,
            textAlign = TextAlign.Center,
            modifier = Modifier.semantics { heading() },
        )
        Text(
            text = stringResource(R.string.stage_unpaired_subtitle),
            style = typography.body,
            color = colors.fgSecondary,
            textAlign = TextAlign.Center,
        )
        Spacer(modifier = Modifier.height(OrbitSpacing.xs))
        Row(
            modifier = Modifier
                .heightIn(min = OrbitSpacing.touchTarget)
                .clip(btnShape)
                .background(colors.primary, btnShape)
                .semantics(mergeDescendants = true) {}
                .clickable(role = Role.Button, onClick = onOpenPairSheet)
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
                text = stringResource(R.string.nav_pair_host),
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
                    .semantics(mergeDescendants = true) {}
                    .clickable(role = Role.Button, onClick = onConnectLocal)
                    .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.sm),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = stringResource(R.string.stage_connect_local),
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
    val selectFolderLabel = stringResource(R.string.header_select_folder)
    val projectsSectionLabel = stringResource(R.string.wave1_shell_sidebar_projects)
    val noProjectsLabel = stringResource(R.string.wave1_shell_sidebar_no_projects)
    val hostsSectionLabel = stringResource(R.string.wave1_shell_sidebar_hosts)
    val switchHostA11y = stringResource(R.string.wave1_shell_sidebar_switch_host_a11y)

    val projects = remember(ui.selectedHostId, ui.sidebarView) {
        ui.launchpadProjects
    }
    val isCwdUnset = remember(ui.activeCwd) { isOrbitWorkspaceCwdUnset(ui.activeCwd) }
    val activeProjectLabel = remember(projects, ui.activeCwd, isCwdUnset, selectFolderLabel) {
        if (isCwdUnset) {
            selectFolderLabel
        } else {
            projects.firstOrNull { OrbitFormatters.pathsEquivalent(it.path, ui.activeCwd) }?.name
                ?.trim()
                ?.takeIf { it.isNotEmpty() }
                ?: OrbitFormatters.shortPath(ui.activeCwd)
        }
    }
    val compactHostLabels = remember(ui.hosts) {
        ui.hosts.associate { host ->
            host.hostId to formatCompactHostCardLabel(host, ui.hosts)
        }
    }
    val activeHost = ui.selectedHost
    val activeHostLabel = activeHost?.let { host ->
        compactHostLabels[host.hostId] ?: formatCompactHostCardLabel(host, ui.hosts)
    }.orEmpty()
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
            .padding(bottom = OrbitSpacing.xl),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text(
            text = stringResource(R.string.stage_hero_prompt),
            style = typography.hero.copy(fontWeight = FontWeight.Medium),
            color = colors.fgPrimary,
            textAlign = TextAlign.Center,
            maxLines = 3,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.semantics { heading() },
        )

        Spacer(modifier = Modifier.height(OrbitSpacing.sm))

        // Compact Contextual Readiness Pills: [Project ▾] [Host ▾] [Local / Worktree ▾]
        FlowRow(
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm, Alignment.CenterHorizontally),
            verticalArrangement = Arrangement.spacedBy(0.dp),
        ) {
            // 1. Project Picker Pill
            Box {
                LaunchpadPillTrigger(
                    onClick = {
                        haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                        projectMenuExpanded = true
                    },
                    contentDescription = "$projectsSectionLabel: $activeProjectLabel",
                    expanded = projectMenuExpanded,
                    onDismiss = { projectMenuExpanded = false },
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
                        color = if (isCwdUnset) colors.fgSecondary else colors.fgPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.MiddleEllipsis,
                        modifier = Modifier
                            .weight(1f, fill = false)
                            .widthIn(max = 200.dp),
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
                    maxHeight = 280.dp,
                ) {
                    OrbitMenuSectionHeader(title = projectsSectionLabel)
                    OrbitMenuScrollContainer(maxHeight = 240.dp) {
                        if (projects.isEmpty()) {
                            Text(
                                text = noProjectsLabel,
                                style = typography.meta,
                                color = colors.fgMuted,
                                modifier = Modifier.padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.md),
                            )
                        } else {
                            projects.forEach { proj ->
                                val isSelected = !isCwdUnset && OrbitFormatters.pathsEquivalent(proj.path, ui.activeCwd)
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
                        contentDescription = "$switchHostA11y: $activeHostLabel",
                        expanded = hostMenuExpanded,
                        onDismiss = { hostMenuExpanded = false },
                    ) {
                        Box(
                            modifier = Modifier
                                .size(6.dp)
                                .clip(CircleShape)
                                .background(connectionDotColor(activeHost.connectionState)),
                        )
                        Text(
                            text = activeHostLabel,
                            style = typography.subheadMedium,
                            color = colors.fgPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.MiddleEllipsis,
                            modifier = Modifier
                                .weight(1f, fill = false)
                                .widthIn(max = 180.dp),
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
                        maxHeight = 264.dp,
                    ) {
                        OrbitMenuSectionHeader(title = hostsSectionLabel)
                        OrbitMenuScrollContainer(maxHeight = 220.dp) {
                            ui.hosts.forEach { host ->
                                val isSelected = host.hostId == ui.selectedHostId
                                val hostLabel = compactHostLabels[host.hostId]
                                    ?: formatCompactHostCardLabel(host, ui.hosts)
                                val hostSub = buildString {
                                    append(OrbitFormatters.topBarConnectionLabel(host.connectionState, host.viaSshTunnel))
                                    host.lastPingMs?.let { append(" · ${it}ms") }
                                }
                                OrbitMenuOptionRow(
                                    title = hostLabel,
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
                                                    style = typography.metaSemiBold.copy(fontFeatureSettings = "tnum"),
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
                val envLabel = if (ui.draftUseWorktree) "Worktree" else "Local"
                Box {
                    LaunchpadPillTrigger(
                        onClick = {
                            haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            environmentMenuExpanded = true
                        },
                        contentDescription = "Execution: $envLabel",
                        expanded = environmentMenuExpanded,
                        onDismiss = { environmentMenuExpanded = false },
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
                            text = envLabel,
                            style = typography.subheadMedium,
                            color = colors.fgPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.weight(1f, fill = false),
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
            Spacer(modifier = Modifier.height(OrbitSpacing.xs))
            Row(
                modifier = Modifier.semantics(mergeDescendants = true) {
                    liveRegion = LiveRegionMode.Polite
                },
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Box(
                    modifier = Modifier
                        .size(6.dp)
                        .clip(CircleShape)
                        .background(connectionDotColor(activeHost.connectionState)),
                )
                Text(
                    text = "${OrbitFormatters.topBarConnectionLabel(activeHost.connectionState, activeHost.viaSshTunnel)} · $activeHostLabel",
                    style = typography.meta,
                    color = colors.fgMuted,
                    maxLines = 1,
                    overflow = TextOverflow.MiddleEllipsis,
                )
            }
        } else if (!activeBranch.isNullOrBlank()) {
            Spacer(modifier = Modifier.height(OrbitSpacing.xs))
            Row(
                modifier = Modifier.semantics(mergeDescendants = true) {},
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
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
                    overflow = TextOverflow.MiddleEllipsis,
                )
            }
        }
    }
}

@Composable
private fun LaunchpadPillTrigger(
    onClick: () -> Unit,
    contentDescription: String,
    expanded: Boolean,
    onDismiss: () -> Unit,
    modifier: Modifier = Modifier,
    content: @Composable RowScope.() -> Unit,
) {
    val colors = OrbitTheme.colors
    val interactionSource = remember { MutableInteractionSource() }
    val pillShape = CircleShape
    Box(
        modifier = modifier
            .heightIn(min = OrbitSpacing.touchTarget)
            .widthIn(min = OrbitSpacing.touchTarget)
            .semantics(mergeDescendants = true) {
                this.contentDescription = contentDescription
                if (expanded) {
                    collapse {
                        onDismiss()
                        true
                    }
                } else {
                    expand {
                        onClick()
                        true
                    }
                }
            }
            .clickable(
                interactionSource = interactionSource,
                indication = null,
                role = Role.DropdownList,
                onClick = onClick,
            ),
        contentAlignment = Alignment.Center,
    ) {
        Surface(
            shape = pillShape,
            color = colors.subtleFill,
            border = BorderStroke(OrbitSpacing.hairline, colors.hairline),
            tonalElevation = 0.dp,
            shadowElevation = 0.dp,
            modifier = Modifier.heightIn(min = 36.dp),
        ) {
            Row(
                modifier = Modifier
                    .indication(interactionSource, StagePillRipple)
                    .padding(horizontal = OrbitSpacing.md, vertical = 6.dp),
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                verticalAlignment = Alignment.CenterVertically,
                content = content,
            )
        }
    }
}
