package dev.orbit.android.ui.shell

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.expandHorizontally
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkHorizontally
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.displayCutout
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.union
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DrawerValue
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.ModalDrawerSheet
import androidx.compose.material3.ModalNavigationDrawer
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberDrawerState
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.movableContentOf
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.Placeable
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.hideFromAccessibility
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.DpOffset
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import dev.orbit.android.R
import dev.orbit.android.notifications.PendingDeepLinkConfirmation
import dev.orbit.android.notifications.PendingDeepLinkKind
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitScopedOutcome
import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.store.archiveWorkspaceV2
import dev.orbit.android.store.compactAgentContextScoped
import dev.orbit.android.store.markAgentReadOnCore
import dev.orbit.android.store.renameWorkspaceConfirmed
import dev.orbit.android.store.runScopedCoreRpc
import dev.orbit.android.store.unarchiveWorkspace
import dev.orbit.android.store.updateAgentFull
import dev.orbit.android.ui.composer.ContextMentionSheet
import dev.orbit.android.ui.composer.ContextOccupancyDetailSheet
import dev.orbit.android.ui.composer.ModelSelectorSheet
import dev.orbit.android.ui.composer.OrbitContextOccupancyMenuRow
import dev.orbit.android.ui.sheets.ArchivedSessionEntry
import dev.orbit.android.ui.sheets.ArchivedSessionsPage
import dev.orbit.android.ui.sheets.AutomationsSheet
import dev.orbit.android.ui.sheets.CloudSyncSheet
import dev.orbit.android.ui.sheets.CreateWorkspaceV2Sheet
import dev.orbit.android.ui.sheets.DeviceLinkControls
import dev.orbit.android.ui.sheets.DeviceLinkScanner
import dev.orbit.android.ui.sheets.DirectoryBrowserSheet
import dev.orbit.android.ui.sheets.ExportSheet
import dev.orbit.android.ui.sheets.GitDiffBottomSheet
import dev.orbit.android.ui.sheets.GitDiffInspectorPane
import dev.orbit.android.ui.sheets.GitWriteSheet
import dev.orbit.android.ui.sheets.GlobalSearchSheet
import dev.orbit.android.ui.sheets.PairQrSheet
import dev.orbit.android.ui.sheets.PtyTerminalSheet
import dev.orbit.android.ui.sheets.RouterSheet
import dev.orbit.android.ui.sheets.SessionOverviewSheet
import dev.orbit.android.ui.sheets.SettingsDestination
import dev.orbit.android.ui.sheets.SettingsSheet
import dev.orbit.android.ui.sheets.SideQuestionSheet
import dev.orbit.android.ui.sheets.WorkspaceBoardSheet
import dev.orbit.android.ui.sheets.WorkspaceFileSheet
import dev.orbit.android.ui.sheets.WorkspaceScriptsSheet
import dev.orbit.android.ui.sheets.WorktreeHandoffSheet
import dev.orbit.android.ui.stage.LocalDiagramRenderer
import dev.orbit.android.ui.stage.LocalExternalLinkOpener
import dev.orbit.android.ui.stage.LocalStageLinkHandler
import dev.orbit.android.ui.stage.OrbitExternalLinkMode
import dev.orbit.android.ui.stage.OrbitExternalLinkOpener
import dev.orbit.android.ui.stage.PromptGalleryItem
import dev.orbit.android.ui.stage.PromptGalleryRequest
import dev.orbit.android.ui.stage.PromptImageGalleryDialog
import dev.orbit.android.ui.stage.StreamStageScreen
import dev.orbit.android.ui.stage.SubagentInspectorSheet
import dev.orbit.android.ui.stage.SubagentInspectorTarget
import dev.orbit.android.ui.stage.isDirectImagePreviewPath
import dev.orbit.android.ui.stage.openExternalLink
import dev.orbit.android.ui.stage.openStageLink
import dev.orbit.android.ui.stage.resolveSessionSubagents
import dev.orbit.android.ui.theme.LocalOrbitDrawerGestureLock
import dev.orbit.android.ui.theme.OrbitChromeTokens
import dev.orbit.android.ui.theme.OrbitColors
import dev.orbit.android.ui.theme.OrbitCompactDropdownMenu
import dev.orbit.android.ui.theme.OrbitDrawerGestureLockState
import dev.orbit.android.ui.theme.OrbitFloatingHeaderIconButton
import dev.orbit.android.ui.theme.OrbitGroupedInsetCard
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitHeaderFeatherVeil
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitMenuActionRow
import dev.orbit.android.ui.theme.OrbitMenuDivider
import dev.orbit.android.ui.theme.OrbitMenuSectionHeader
import dev.orbit.android.ui.theme.OrbitMenuTelemetryHeader
import dev.orbit.android.ui.theme.OrbitMotion
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitSubagentAvatar
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.ProvideOrbitLongPressConfiguration
import dev.orbit.android.ui.theme.assignOrbitSubagentAvatars
import dev.orbit.android.ui.theme.orbitSubagentAvatarForSlug
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import dev.orbit.android.ui.theme.rememberReducedMotionEnabled
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import uniffi.orbit_ffi_uniffi.FfiConditionalTimerState
import uniffi.orbit_ffi_uniffi.FfiConnectionState
import uniffi.orbit_ffi_uniffi.FfiContextOccupancyBreakdown
import uniffi.orbit_ffi_uniffi.FfiContextOccupancyLevel
import uniffi.orbit_ffi_uniffi.FfiGoalStatus
import uniffi.orbit_ffi_uniffi.FfiHostCard
import uniffi.orbit_ffi_uniffi.FfiSessionBackgroundTaskStatus
import uniffi.orbit_ffi_uniffi.FfiToolStatus
import uniffi.orbit_ffi_uniffi.FfiWorkspaceScriptStatus

private val DEFAULT_PERMANENT_DRAWER_WIDTH = 260.dp
private const val MIN_PERMANENT_DRAWER_WIDTH_DP = 240f
private const val MAX_PERMANENT_DRAWER_WIDTH_DP = 360f
private val INLINE_DIFF_PANE_WIDTH = 360.dp
private val WIDE_BRIEFING_RAIL_WIDTH = 304.dp
private val MIN_THREE_PANE_STAGE_WIDTH = 360.dp
private val DRAWER_SASH_TOUCH_WIDTH = 32.dp
private val COMPACT_DRAWER_MAX_WIDTH = 320.dp
private val COMPACT_DRAWER_MIN_WIDTH = 240.dp
private val COMPACT_DRAWER_SCRIM_MARGIN = 56.dp
private val TWO_PANE_BREAKPOINT = 700.dp
private val THREE_PANE_BREAKPOINT = 1024.dp
private val SIDE_BY_SIDE_DIFF_STAGE_THRESHOLD = 780.dp

private enum class ActiveModalSheet {
    NONE,
    FULL_DIFF,
    TERMINAL,
    MODEL_SELECTOR,
    CONTEXT_MENTION,
    CONTEXT_OCCUPANCY,
    PAIR_QR,
    DIRECTORY_BROWSER,
    SETTINGS,
    AUTOMATIONS,
    WORKSPACE_BOARD,
    SIDE_QUESTION,
    ARCHIVED_SESSIONS,
    CLOUD_SYNC,
    SEARCH,
    FILES,
    GIT_WRITE,
    ROUTER,
    EXPORT,
    LINK_SCAN,
    SUBAGENTS,
    SUBAGENT_INSPECTOR,
    SESSION_OVERVIEW,
    PERSONAL_BRIEFING,
    WORKTREE_HANDOFF,
    DEV_SCRIPTS,
    CREATE_WORKSPACE,
}

@Composable
fun OrbitAppShell(
    ui: OrbitUiState,
    store: OrbitAndroidStore,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val density = LocalDensity.current
    val focusManager = LocalFocusManager.current
    val keyboardController = LocalSoftwareKeyboardController.current
    val layoutDirection = LocalLayoutDirection.current
    val scope = rememberCoroutineScope()
    val haptics = rememberOrbitHaptics()
    val reducedMotion = rememberReducedMotionEnabled()
    val screenState = rememberSaveableStateHolder()
    val drawerState = rememberDrawerState(initialValue = DrawerValue.Closed)
    val drawerGestureLock = remember { OrbitDrawerGestureLockState() }

    // Serialized single-modal queue (`H-36`): never overlap two modals and guard late onDismiss with presentationId.
    var activeSheet by rememberSaveable { mutableStateOf(ActiveModalSheet.NONE) }
    var pendingSheet by remember { mutableStateOf<ActiveModalSheet?>(null) }
    var presentationCounter by remember { mutableLongStateOf(0L) }
    var activePresentationId by remember { mutableLongStateOf(0L) }
    var pendingFileLinkPath by remember { mutableStateOf<String?>(null) }
    var pendingFileLinkStartLine by remember { mutableStateOf<Int?>(null) }
    var pendingFileLinkEndLine by remember { mutableStateOf<Int?>(null) }
    var fileLinkOpenNonce by remember { mutableIntStateOf(0) }
    var createWorkspaceHostId by rememberSaveable { mutableStateOf<String?>(null) }
    var createWorkspaceSourceCwd by rememberSaveable { mutableStateOf("") }
    var createWorkspaceProjectTitle by rememberSaveable { mutableStateOf("") }
    var directoryBrowserHostId by rememberSaveable { mutableStateOf<String?>(null) }
    var settingsInitialDestination by remember { mutableStateOf<SettingsDestination?>(null) }
    var inspectedSubagentTarget by remember { mutableStateOf<SubagentInspectorTarget?>(null) }
    var topBarHeightPx by remember { mutableIntStateOf(0) }

    fun presentModal(target: ActiveModalSheet) {
        if (activeSheet == ActiveModalSheet.FULL_DIFF && target != ActiveModalSheet.FULL_DIFF) {
            store.closeDiffInspector()
        }
        if (target != ActiveModalSheet.SETTINGS) {
            settingsInitialDestination = null
        }
        if (target == ActiveModalSheet.NONE) {
            pendingSheet = null
            activeSheet = ActiveModalSheet.NONE
            return
        }
        if (activeSheet == ActiveModalSheet.NONE) {
            pendingSheet = null
            presentationCounter += 1L
            activePresentationId = presentationCounter
            activeSheet = target
        } else if (activeSheet == target) {
            pendingSheet = null
        } else {
            pendingSheet = target
            activeSheet = ActiveModalSheet.NONE
        }
    }

    fun openSubagentInspector(target: SubagentInspectorTarget) {
        inspectedSubagentTarget = target
        presentModal(ActiveModalSheet.SUBAGENT_INSPECTOR)
    }

    fun dismissModal(
        presentationId: Long,
        closeDiffInspector: Boolean = true,
    ) {
        if (presentationId == activePresentationId) {
            if (activeSheet == ActiveModalSheet.FULL_DIFF && closeDiffInspector) {
                store.closeDiffInspector()
            }
            if (activeSheet == ActiveModalSheet.SETTINGS) {
                settingsInitialDestination = null
            }
            if (activeSheet == ActiveModalSheet.SUBAGENT_INSPECTOR &&
                pendingSheet != ActiveModalSheet.SUBAGENT_INSPECTOR
            ) {
                inspectedSubagentTarget = null
            }
            activeSheet = ActiveModalSheet.NONE
        }
    }

    LaunchedEffect(activeSheet, pendingSheet, reducedMotion) {
        if (activeSheet == ActiveModalSheet.NONE && pendingSheet != null) {
            val next = pendingSheet
            pendingSheet = null
            if (next != null && next != ActiveModalSheet.NONE) {
                if (!reducedMotion) {
                    delay(64)
                }
                presentationCounter += 1L
                activePresentationId = presentationCounter
                activeSheet = next
            }
        }
    }

    var terminalDraft by remember { mutableStateOf("") }
    var showForkDialog by rememberSaveable { mutableStateOf(false) }
    var renameHostId by rememberSaveable { mutableStateOf<String?>(null) }
    var renameAgentId by rememberSaveable { mutableStateOf<String?>(null) }
    var renameTitleDraft by rememberSaveable { mutableStateOf("") }
    var showWideBriefingRail by rememberSaveable { mutableStateOf(true) }
    var permanentDrawerWidthDp by rememberSaveable {
        mutableFloatStateOf(DEFAULT_PERMANENT_DRAWER_WIDTH.value)
    }
    var lastToastText by remember { mutableStateOf("") }

    LaunchedEffect(ui.toastMessage) {
        val msg = ui.toastMessage
        if (msg != null) {
            lastToastText = msg
            delay(2400)
            store.clearToast()
        }
    }

    LaunchedEffect(ui.pendingSheetTriggerId, ui.pendingSheetTrigger) {
        when (ui.pendingSheetTrigger) {
            "search" -> presentModal(ActiveModalSheet.SEARCH)
            "router" -> presentModal(ActiveModalSheet.ROUTER)
            "btw" -> presentModal(ActiveModalSheet.SIDE_QUESTION)
            "automations" -> presentModal(ActiveModalSheet.AUTOMATIONS)
            "board" -> presentModal(ActiveModalSheet.WORKSPACE_BOARD)
            "archived" -> {
                store.refreshAllHostsCachedDetails()
                presentModal(ActiveModalSheet.ARCHIVED_SESSIONS)
            }
            "cloud_sync" -> presentModal(ActiveModalSheet.CLOUD_SYNC)
            else -> return@LaunchedEffect
        }
        store.consumePendingSheetTrigger()
    }

    val diagramRenderer = remember(store) { store::renderDiagram }
    val uriHandler = LocalUriHandler.current
    val toolbarColorArgb = colors.canvas.toArgb()
    val copiedLinkToast = stringResource(R.string.wave1_shell_link_copied_toast)

    val externalLinkOpener: OrbitExternalLinkOpener = remember(context, colors.isDark, toolbarColorArgb) {
        { url, mode ->
            openExternalLink(
                context = context,
                rawUrl = url,
                isDark = colors.isDark,
                toolbarColorArgb = toolbarColorArgb,
                mode = mode,
            )
        }
    }

    var rootImageGalleryRequest by remember { mutableStateOf<PromptGalleryRequest?>(null) }

    val rootStageLinkHandler: (String) -> Unit = remember(
        ui.selectedHostId,
        ui.activeCwd,
        ui.workspaceFiles,
        uriHandler,
        externalLinkOpener,
        context,
        store,
        copiedLinkToast,
    ) {
        { rawHref ->
            openStageLink(
                rawHref = rawHref,
                activeCwd = ui.activeCwd,
                workspaceFiles = ui.workspaceFiles,
                uriHandler = uriHandler,
                onOpenWorkspaceFile = { path, startLine, endLine ->
                    val targetHost = ui.selectedHostId.orEmpty()
                    if (startLine == null && targetHost.isNotBlank() && isDirectImagePreviewPath(path)) {
                        rootImageGalleryRequest = PromptGalleryRequest(
                            hostId = targetHost,
                            cwd = ui.activeCwd,
                            items = listOf(
                                PromptGalleryItem(
                                    path = path,
                                    label = OrbitFormatters.shortPath(path),
                                ),
                            ),
                            initialIndex = 0,
                        )
                    } else {
                        pendingFileLinkPath = path
                        pendingFileLinkStartLine = startLine
                        pendingFileLinkEndLine = endLine
                        fileLinkOpenNonce += 1
                        presentModal(ActiveModalSheet.FILES)
                    }
                },
                onCopyFallback = { fallback ->
                    val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                    cm?.setPrimaryClip(ClipData.newPlainText("orbit_link", fallback))
                    store.showToast(copiedLinkToast)
                },
                onOpenExternalUrl = { url ->
                    externalLinkOpener(url, OrbitExternalLinkMode.SMART)
                },
            )
        }
    }

    val copiedPathToast = stringResource(R.string.wave1_shell_toast_copied_path)
    val copiedTerminalToast = stringResource(R.string.wave1_shell_toast_copied_terminal)
    val copiedAnswerToast = stringResource(R.string.wave1_shell_toast_copied_answer)
    val compactedToast = stringResource(R.string.wave1_shell_toast_compacted)
    val compactFailedToast = stringResource(R.string.wave1_shell_toast_compact_failed)
    val wsArchivedToast = stringResource(R.string.wave1_shell_sidebar_ws_archived_toast)
    val wsRestoredToast = stringResource(R.string.wave1_shell_sidebar_ws_restored_toast)

    val compactHostLabels = remember(ui.hosts) {
        ui.hosts.associate { host -> host.hostId to formatCompactHostCardLabel(host, ui.hosts) }
    }

    // On-demand context occupancy telemetry state (ZERO polling timers; Parity-6).
    var isRefreshingContextOccupancy by remember { mutableStateOf(false) }
    var contextOccupancyRefreshNonce by remember { mutableIntStateOf(0) }
    var compactingContextScope by remember { mutableStateOf<Pair<String, String>?>(null) }

    fun triggerContextOccupancyRefresh(force: Boolean) {
        val cur = store.state.value
        val active = cur.activeAgent?.takeIf { !cur.isNewSessionMode && !it.isPersonalRouter } ?: return
        val hasMatchingCached = cur.contextOccupancy?.let {
            it.agentId == active.agentId && it.contextWindowTokens > 0uL
        } == true
        if (force || !hasMatchingCached) {
            isRefreshingContextOccupancy = true
            contextOccupancyRefreshNonce += 1
        }
        store.refreshContextOccupancy(force = force)
    }

    fun runCompactContext(
        hostId: String,
        agentId: String,
        closeSheetOnSuccess: Boolean,
    ) {
        val targetScope = hostId to agentId
        if (compactingContextScope == targetScope) return
        compactingContextScope = targetScope
        scope.launch {
            val outcome = try {
                store.compactAgentContextScoped(
                    hostId = hostId,
                    agentId = agentId,
                )
            } finally {
                if (compactingContextScope == targetScope) {
                    compactingContextScope = null
                }
            }
            when (outcome) {
                is OrbitScopedOutcome.Success -> {
                    haptics.perform(OrbitHapticTier.SUCCESS)
                    store.showToast(compactedToast)
                    if (closeSheetOnSuccess && activeSheet == ActiveModalSheet.CONTEXT_OCCUPANCY) {
                        presentModal(ActiveModalSheet.NONE)
                    }
                    delay(800L)
                    val latest = store.state.value
                    if (
                        latest.selectedHostId == hostId &&
                        latest.selectedAgentId == agentId &&
                        !latest.isNewSessionMode &&
                        latest.activeAgent?.isPersonalRouter != true
                    ) {
                        store.refreshContextOccupancy(force = true)
                    }
                }
                is OrbitScopedOutcome.Failure -> {
                    haptics.perform(OrbitHapticTier.WARNING)
                    store.showToast(outcome.message.ifBlank { compactFailedToast })
                }
                OrbitScopedOutcome.Stale -> {
                    if (closeSheetOnSuccess && activeSheet == ActiveModalSheet.CONTEXT_OCCUPANCY) {
                        presentModal(ActiveModalSheet.NONE)
                    }
                }
            }
        }
    }

    LaunchedEffect(ui.contextOccupancy, ui.selectedHostId, ui.selectedAgentId, ui.isNewSessionMode) {
        isRefreshingContextOccupancy = false
    }
    LaunchedEffect(contextOccupancyRefreshNonce) {
        if (contextOccupancyRefreshNonce > 0 && isRefreshingContextOccupancy) {
            delay(1_500L)
            isRefreshingContextOccupancy = false
        }
    }
    LaunchedEffect(ui.selectedHostId, ui.selectedAgentId, ui.isNewSessionMode, ui.activeAgent?.isPersonalRouter) {
        if (activeSheet == ActiveModalSheet.CONTEXT_OCCUPANCY) {
            val validTarget = !ui.isNewSessionMode &&
                ui.selectedHostId != null &&
                ui.activeAgent != null &&
                ui.activeAgent?.isPersonalRouter != true
            if (!validTarget) {
                activeSheet = ActiveModalSheet.NONE
            }
        }
    }

    // Dismiss active IME keyboard when modal sheets open (`A06-09`).
    LaunchedEffect(activeSheet) {
        if (activeSheet != ActiveModalSheet.NONE) {
            focusManager.clearFocus(force = false)
            keyboardController?.hide()
        }
    }
    var lastDrawerTargetValue by remember { mutableStateOf(drawerState.targetValue) }
    LaunchedEffect(drawerState.targetValue) {
        val next = drawerState.targetValue
        if (next != lastDrawerTargetValue) {
            lastDrawerTargetValue = next
            focusManager.clearFocus(force = false)
            keyboardController?.hide()
        }
    }

    // Provide unified 300ms long-press threshold across the entire shell root (`H-32`).
    ProvideOrbitLongPressConfiguration(OrbitMotion.LONG_PRESS_DURATION_MS) {
        CompositionLocalProvider(
            LocalDiagramRenderer provides diagramRenderer,
            LocalExternalLinkOpener provides externalLinkOpener,
            LocalStageLinkHandler provides rootStageLinkHandler,
            LocalOrbitDrawerGestureLock provides drawerGestureLock,
        ) {
            BoxWithConstraints(
                modifier = modifier
                    .fillMaxSize()
                    .background(colors.canvas),
            ) {
            val posture = rememberOrbitFoldablePosture(constraints.maxWidth, constraints.maxHeight)
            val book = posture as? OrbitFoldablePosture.BookDualPane
            val tabletop = posture as? OrbitFoldablePosture.TabletopSplit
            val hasPermanentDrawer = book != null || maxWidth >= TWO_PANE_BREAKPOINT
            val isWideScreen = book == null && maxWidth >= THREE_PANE_BREAKPOINT
            val rawClampedDrawerWidthDp = permanentDrawerWidthDp
                .coerceIn(MIN_PERMANENT_DRAWER_WIDTH_DP, MAX_PERMANENT_DRAWER_WIDTH_DP)
            val baseDrawerWidth = book?.masterWidthDp ?: if (hasPermanentDrawer && !ui.isPermanentDrawerCollapsed) {
                if (isWideScreen) rawClampedDrawerWidthDp.dp else DEFAULT_PERMANENT_DRAWER_WIDTH
            } else {
                0.dp
            }
            val supportsThreePane = book == null && (
                (maxWidth >= THREE_PANE_BREAKPOINT &&
                    (maxWidth - MIN_PERMANENT_DRAWER_WIDTH_DP.dp - INLINE_DIFF_PANE_WIDTH) >= MIN_THREE_PANE_STAGE_WIDTH) ||
                    (maxWidth - baseDrawerWidth) >= SIDE_BY_SIDE_DIFF_STAGE_THRESHOLD
                )
            val isInlineDiffVisible = supportsThreePane && ui.isDiffInspectorOpen

            // Persistent 304.dp Personal Agent Briefing Rail on wide screens (`>= 1024.dp`),
            // automatically yielding whenever a right side panel opens (`H-07`).
            val isBriefingRailVisible = isWideScreen &&
                ui.hosts.isNotEmpty() &&
                !ui.showGlobalOverview &&
                showWideBriefingRail &&
                !isInlineDiffVisible

            val activeTrailingPaneWidth = when {
                isInlineDiffVisible -> INLINE_DIFF_PANE_WIDTH
                isBriefingRailVisible -> WIDE_BRIEFING_RAIL_WIDTH
                else -> 0.dp
            }
            val maxAllowedDrawerWidthDp = if (isWideScreen && activeTrailingPaneWidth > 0.dp) {
                (maxWidth - activeTrailingPaneWidth - MIN_THREE_PANE_STAGE_WIDTH).value
                    .coerceIn(MIN_PERMANENT_DRAWER_WIDTH_DP, MAX_PERMANENT_DRAWER_WIDTH_DP)
            } else {
                MAX_PERMANENT_DRAWER_WIDTH_DP
            }
            // Keep expanded width stable during collapse so `shrinkHorizontally` clips smoothly instead of snapping to 0.dp.
            val expandedDrawerWidth = book?.masterWidthDp ?: if (isWideScreen) {
                rawClampedDrawerWidthDp.coerceAtMost(maxAllowedDrawerWidthDp).dp
            } else {
                DEFAULT_PERMANENT_DRAWER_WIDTH
            }
            val effectiveDrawerWidth = if (hasPermanentDrawer && (book != null || !ui.isPermanentDrawerCollapsed)) {
                expandedDrawerWidth
            } else {
                0.dp
            }
            val measuredTopBarHeightDp = if (topBarHeightPx > 0) {
                maxOf(OrbitChromeTokens.TopBarTotalHeight, with(density) { topBarHeightPx.toDp() })
            } else {
                OrbitChromeTokens.TopBarTotalHeight
            }
            val topSafeInsets = WindowInsets.statusBars
                .union(WindowInsets.displayCutout)
                .only(WindowInsetsSides.Top)
            val isFullScreenOverlayActive = activeSheet == ActiveModalSheet.SETTINGS ||
                activeSheet == ActiveModalSheet.AUTOMATIONS
            var isDraggingSash by remember { mutableStateOf(false) }

            // Defensively clear horizontal-scroll gesture locks across drawer/sheet/session transitions.
            LaunchedEffect(
                drawerState.isOpen,
                activeSheet,
                hasPermanentDrawer,
                ui.selectedHostId,
                ui.selectedAgentId,
            ) {
                drawerGestureLock.clearAllLocks()
            }

            // Route compact GitDiff requests through the serialized `activeSheet` modal router (`H-36`)
            // so `GitDiffBottomSheet` NEVER overlaps another active modal sheet.
            LaunchedEffect(supportsThreePane, ui.isDiffInspectorOpen) {
                if (!supportsThreePane && ui.isDiffInspectorOpen) {
                    if (activeSheet != ActiveModalSheet.FULL_DIFF) {
                        presentModal(ActiveModalSheet.FULL_DIFF)
                    }
                } else if (supportsThreePane && ui.isDiffInspectorOpen && activeSheet == ActiveModalSheet.FULL_DIFF) {
                    activeSheet = ActiveModalSheet.NONE
                }
            }

            LaunchedEffect(hasPermanentDrawer) {
                if (hasPermanentDrawer && drawerState.isOpen) {
                    drawerState.snapTo(DrawerValue.Closed)
                }
            }

            // Keep compact drawer scrim touch-blocking throughout closing glide (`H-05`)
            val isDrawerClosingNow by remember {
                derivedStateOf {
                    drawerState.isAnimationRunning && drawerState.targetValue == DrawerValue.Closed
                }
            }
            var drawerClosingGuard by remember { mutableStateOf(false) }
            LaunchedEffect(isDrawerClosingNow, hasPermanentDrawer, reducedMotion) {
                if (hasPermanentDrawer) {
                    drawerClosingGuard = false
                } else if (isDrawerClosingNow) {
                    drawerClosingGuard = true
                } else if (drawerClosingGuard) {
                    if (!reducedMotion) {
                        delay(48)
                    }
                    drawerClosingGuard = false
                }
            }

            // ADB Launch Harness Sheet / Drawer Trigger (~450ms after launch/intent)
            LaunchedEffect(ui.harnessRequestId, ui.harnessSheetTarget) {
                val target = ui.harnessSheetTarget ?: return@LaunchedEffect
                delay(450)
                when (target) {
                    "drawer" -> {
                        presentModal(ActiveModalSheet.NONE)
                        store.closeDiffInspector()
                        if (hasPermanentDrawer) {
                            store.setPermanentDrawerCollapsed(false)
                        } else {
                            drawerState.open()
                        }
                    }
                    "diff", "gitdiff", "git_diff" -> {
                        if (!hasPermanentDrawer && drawerState.isOpen) drawerState.close()
                        if (supportsThreePane) {
                            presentModal(ActiveModalSheet.NONE)
                            store.openDiffInspector(null)
                        } else {
                            store.openDiffInspector(null)
                            presentModal(ActiveModalSheet.FULL_DIFF)
                        }
                    }
                    "pty", "terminal" -> {
                        store.closeDiffInspector()
                        if (!hasPermanentDrawer && drawerState.isOpen) drawerState.close()
                        presentModal(ActiveModalSheet.TERMINAL)
                    }
                    "model", "models" -> {
                        store.closeDiffInspector()
                        if (!hasPermanentDrawer && drawerState.isOpen) drawerState.close()
                        presentModal(ActiveModalSheet.MODEL_SELECTOR)
                    }
                    "context", "mention" -> {
                        store.closeDiffInspector()
                        if (!hasPermanentDrawer && drawerState.isOpen) drawerState.close()
                        presentModal(ActiveModalSheet.CONTEXT_MENTION)
                    }
                    "pair", "qr" -> {
                        store.closeDiffInspector()
                        if (!hasPermanentDrawer && drawerState.isOpen) drawerState.close()
                        presentModal(ActiveModalSheet.PAIR_QR)
                    }
                    "settings", "quotas" -> {
                        store.closeDiffInspector()
                        if (!hasPermanentDrawer && drawerState.isOpen) drawerState.close()
                        settingsInitialDestination = null
                        presentModal(ActiveModalSheet.SETTINGS)
                    }
                    "automations", "schedules" -> {
                        store.closeDiffInspector()
                        if (!hasPermanentDrawer && drawerState.isOpen) drawerState.close()
                        presentModal(ActiveModalSheet.AUTOMATIONS)
                    }
                    "board", "peers" -> {
                        store.closeDiffInspector()
                        if (!hasPermanentDrawer && drawerState.isOpen) drawerState.close()
                        presentModal(ActiveModalSheet.WORKSPACE_BOARD)
                    }
                    "btw", "side_question" -> {
                        store.closeDiffInspector()
                        if (!hasPermanentDrawer && drawerState.isOpen) drawerState.close()
                        presentModal(ActiveModalSheet.SIDE_QUESTION)
                    }
                    "archived" -> {
                        store.closeDiffInspector()
                        store.refreshAllHostsCachedDetails()
                        if (!hasPermanentDrawer && drawerState.isOpen) drawerState.close()
                        presentModal(ActiveModalSheet.ARCHIVED_SESSIONS)
                    }
                    "cloud_sync", "sync" -> {
                        store.closeDiffInspector()
                        if (!hasPermanentDrawer && drawerState.isOpen) drawerState.close()
                        presentModal(ActiveModalSheet.CLOUD_SYNC)
                    }
                    "overview" -> store.openGlobalOverview()
                    "none", "stage" -> {
                        store.closeGlobalOverview()
                        presentModal(ActiveModalSheet.NONE)
                        store.closeDiffInspector()
                        if (!hasPermanentDrawer && drawerState.isOpen) drawerState.close()
                    }
                }
                store.consumeHarnessSheetTarget()
            }

            // ADB Launch Harness PTY Command Injection (~900ms after PTY sheet opens)
            LaunchedEffect(activeSheet, ui.pendingPtyCommand) {
                if (activeSheet == ActiveModalSheet.TERMINAL && ui.pendingPtyCommand != null) {
                    val cmd = store.consumePendingPtyCommand() ?: return@LaunchedEffect
                    store.ensureTerminalStarted(ui.activeCwd)
                    delay(900)
                    store.sendTerminalKeys("${cmd.trimEnd('\r', '\n')}\n")
                }
            }

            // Predictive Back: let `ModalDrawerSheet(drawerState)` handle compact drawer back gestures natively.
            val shouldInterceptBack = activeSheet != ActiveModalSheet.NONE ||
                ui.isDiffInspectorOpen ||
                (!ui.showGlobalOverview && book == null && (hasPermanentDrawer || !drawerState.isOpen))

            BackHandler(enabled = shouldInterceptBack) {
                when {
                    activeSheet != ActiveModalSheet.NONE -> {
                        if (activeSheet == ActiveModalSheet.FULL_DIFF && !supportsThreePane) {
                            store.closeDiffInspector()
                        }
                        presentModal(ActiveModalSheet.NONE)
                    }
                    ui.isDiffInspectorOpen -> store.closeDiffInspector()
                    else -> store.openGlobalOverview()
                }
            }

            val openDiffHandler: (String?) -> Unit = { pathFilter ->
                store.openDiffInspector(pathFilter)
            }

            val openPersonalAgentHandler: () -> Unit = {
                val routerHost = ui.routerHosts.firstOrNull { it.activeRouterAgentId != null && it.online }
                val routerAgentId = routerHost?.activeRouterAgentId
                val paAgent = ui.hostDetail?.agents?.firstOrNull { it.isPersonalRouter }
                when {
                    routerHost != null && routerAgentId != null -> {
                        store.markAgentReadOnCore(routerHost.hostId, routerAgentId)
                    }
                    paAgent != null && ui.selectedHostId != null -> {
                        store.markAgentReadOnCore(ui.selectedHostId, paAgent.agentId)
                    }
                }
                store.openGlobalOverview()
                if (!hasPermanentDrawer) scope.launch { drawerState.close() }
            }

            val drawerBody: @Composable () -> Unit = {
                FleetDrawerContent(
                    ui = ui,
                    onSearchQueryChange = { store.updateDrawerSearchQuery(it) },
                    onSetProjectSort = { store.setSidebarProjectSort(it) },
                    onSetThreadFilter = { store.setSidebarThreadFilter(it) },
                    onToggleProjectCollapsed = { store.toggleProjectCollapsed(it) },
                    onTogglePinThread = { hId, aId -> store.togglePinThread(hId, aId) },
                    onMarkAgentUnread = { hId, aId -> store.markAgentUnread(hId, aId) },
                    onConnectLocalDaemon = { store.discoverLocalDaemon() },
                    onSelectProjectDir = { targetHostId, dir ->
                        store.selectWorkspaceCwd(dir, hostId = targetHostId)
                        if (!hasPermanentDrawer) scope.launch { drawerState.close() }
                    },
                    onPinProject = { targetHostId, name, dir ->
                        store.pinProject(name, dir, hostId = targetHostId)
                    },
                    onUnpinProject = { projId -> store.removeProject(projId) },
                    onOpenDirectoryBrowserForHost = { targetHostId ->
                        directoryBrowserHostId = targetHostId
                        store.ensureHostDetailCached(targetHostId)
                        if (!hasPermanentDrawer) scope.launch { drawerState.close() }
                        presentModal(ActiveModalSheet.DIRECTORY_BROWSER)
                    },
                    onSelectAgent = { targetHostId, agentId ->
                        store.markAgentReadOnCore(targetHostId, agentId)
                        store.selectHostAndAgent(targetHostId, agentId)
                        if (!hasPermanentDrawer) scope.launch { drawerState.close() }
                    },
                    onArchiveAgent = { targetHostId, agentId ->
                        store.archiveAgent(agentId, hostId = targetHostId)
                    },
                    onNewSession = {
                        store.startNewSession()
                        if (!hasPermanentDrawer) scope.launch { drawerState.close() }
                    },
                    onNewSessionInWorkspace = { targetHostId, cwd, provider ->
                        store.startNewSessionInWorkspace(
                            cwd = cwd,
                            provider = provider,
                            hostId = targetHostId,
                        )
                        if (!hasPermanentDrawer) scope.launch { drawerState.close() }
                    },
                    onInspectGitDiffAtCwd = { targetHostId, cwd ->
                        if (!hasPermanentDrawer) scope.launch { drawerState.close() }
                        store.inspectGitDiffAtCwd(cwd, hostId = targetHostId)
                    },
                    onOpenTerminalAtCwd = { targetHostId, cwd ->
                        if (!hasPermanentDrawer) scope.launch { drawerState.close() }
                        store.openTerminalAtCwd(cwd, hostId = targetHostId)
                        presentModal(ActiveModalSheet.TERMINAL)
                    },
                    onCopiedPath = {
                        store.showToast(copiedPathToast)
                    },
                    onOpenPairHost = {
                        if (!hasPermanentDrawer) scope.launch { drawerState.close() }
                        presentModal(ActiveModalSheet.PAIR_QR)
                    },
                    onOpenSettings = {
                        settingsInitialDestination = null
                        if (!hasPermanentDrawer) scope.launch { drawerState.close() }
                        presentModal(ActiveModalSheet.SETTINGS)
                    },
                    onOpenHostsSettings = {
                        settingsInitialDestination = SettingsDestination.HOSTS
                        if (!hasPermanentDrawer) scope.launch { drawerState.close() }
                        presentModal(ActiveModalSheet.SETTINGS)
                    },
                    onReconnectHost = { targetHostId ->
                        store.reconnectHost(targetHostId)
                    },
                    onEnsureHostDetail = { targetHostId ->
                        store.ensureHostDetailCached(targetHostId)
                    },
                    onOpenAutomations = {
                        if (!hasPermanentDrawer) scope.launch { drawerState.close() }
                        presentModal(ActiveModalSheet.AUTOMATIONS)
                    },
                    onOpenWorkspaceBoard = {
                        if (!hasPermanentDrawer) scope.launch { drawerState.close() }
                        presentModal(ActiveModalSheet.WORKSPACE_BOARD)
                    },
                    onOpenArchived = {
                        store.refreshAllHostsCachedDetails()
                        if (!hasPermanentDrawer) scope.launch { drawerState.close() }
                        presentModal(ActiveModalSheet.ARCHIVED_SESSIONS)
                    },
                    onOpenPersonalAgent = openPersonalAgentHandler,
                    onMarkAgentRead = { hid, aid ->
                        store.markAgentReadOnCore(hid, aid)
                        store.ensureHostDetailCached(hid, forceRefresh = true)
                        store.reloadFleet()
                    },
                    onRenameProject = { group, newName ->
                        scope.launch {
                            val dirs = group.directories.ifEmpty { listOf(group.primaryCwd) }
                            val outcome = store.runScopedCoreRpc(
                                hostId = group.hostId,
                                fallbackError = "Failed to rename project",
                            ) { activeCore, hid ->
                                activeCore.upsertProject(
                                    projectId = group.pinnedProjectId,
                                    hostId = hid,
                                    name = newName,
                                    directories = dirs,
                                )
                            }
                            val matchedWsId = group.workspaceIds.firstOrNull()
                                ?: store.state.value.detailForHost(group.hostId)?.workspaces?.firstOrNull {
                                    OrbitFormatters.pathsEquivalent(it.cwd, group.primaryCwd)
                                }?.workspaceId
                            if (matchedWsId != null && group.workspaceIds.size == 1) {
                                store.renameWorkspaceConfirmed(
                                    hostId = group.hostId,
                                    workspaceId = matchedWsId,
                                    title = newName,
                                )
                            }
                            when (outcome) {
                                is OrbitScopedOutcome.Success -> {
                                    store.ensureHostDetailCached(group.hostId, forceRefresh = true)
                                    store.reloadFleet()
                                    store.showToast(
                                        context.getString(R.string.wave1_shell_sidebar_renamed_toast, newName),
                                    )
                                }
                                is OrbitScopedOutcome.Failure -> store.showToast(outcome.message)
                                OrbitScopedOutcome.Stale -> Unit
                            }
                        }
                    },
                    onRequestCreateWorkspace = { group ->
                        createWorkspaceHostId = group.hostId
                        createWorkspaceSourceCwd = group.primaryCwd
                        createWorkspaceProjectTitle = group.name
                        if (!hasPermanentDrawer) scope.launch { drawerState.close() }
                        presentModal(ActiveModalSheet.CREATE_WORKSPACE)
                    },
                    onArchiveWorkspace = { targetHostId, workspaceId ->
                        scope.launch {
                            val outcome = store.archiveWorkspaceV2(
                                hostId = targetHostId,
                                workspaceId = workspaceId,
                                keepAgentsUnclassified = true,
                            )
                            when (outcome) {
                                is OrbitScopedOutcome.Success -> {
                                    store.ensureHostDetailCached(targetHostId, forceRefresh = true)
                                    store.reloadFleet()
                                    store.showToast(wsArchivedToast)
                                }
                                is OrbitScopedOutcome.Failure -> store.showToast(outcome.message)
                                OrbitScopedOutcome.Stale -> Unit
                            }
                        }
                    },
                    onUnarchiveWorkspace = { targetHostId, workspaceId ->
                        scope.launch {
                            val outcome = store.unarchiveWorkspace(
                                hostId = targetHostId,
                                workspaceId = workspaceId,
                            )
                            when (outcome) {
                                is OrbitScopedOutcome.Success -> {
                                    store.ensureHostDetailCached(targetHostId, forceRefresh = true)
                                    store.reloadFleet()
                                    store.showToast(wsRestoredToast)
                                }
                                is OrbitScopedOutcome.Failure -> store.showToast(outcome.message)
                                OrbitScopedOutcome.Stale -> Unit
                            }
                        }
                    },
                    onRemoveProject = { group ->
                        // Archive associated workspaces for BOTH pinned and discovered projects (`H-03`)
                        // so removing a pinned project never leaves its workspaces orphaned.
                        val matchingWorkspaceIds = buildList {
                            addAll(group.workspaceIds)
                            store.state.value.detailForHost(group.hostId)
                                ?.workspaces
                                ?.filter { ws ->
                                    ws.archivedAtRfc3339.isNullOrBlank() &&
                                        OrbitFormatters.pathsEquivalent(ws.cwd, group.primaryCwd)
                                }
                                ?.forEach { add(it.workspaceId) }
                        }.distinct()
                        scope.launch {
                            var archivedAny = false
                            matchingWorkspaceIds.forEach { wsId ->
                                val outcome = store.archiveWorkspaceV2(
                                    hostId = group.hostId,
                                    workspaceId = wsId,
                                    keepAgentsUnclassified = true,
                                )
                                if (outcome is OrbitScopedOutcome.Success) {
                                    archivedAny = true
                                }
                            }
                            store.ensureHostDetailCached(group.hostId, forceRefresh = true)
                            store.reloadFleet()
                            if (archivedAny) {
                                store.showToast(wsArchivedToast)
                            }
                        }
                    },
                )
            }

            val overview: @Composable () -> Unit = {
                screenState.SaveableStateProvider("overview") {
                    OverviewScreen(
                        ui = ui,
                        store = store,
                        onSidebar = {
                            if (book != null) store.closeGlobalOverview()
                            else if (hasPermanentDrawer) store.togglePermanentDrawerCollapsed()
                            else scope.launch { drawerState.open() }
                        },
                        onSearch = { presentModal(ActiveModalSheet.SEARCH) },
                        onSettings = {
                            settingsInitialDestination = null
                            presentModal(ActiveModalSheet.SETTINGS)
                        },
                        onPair = { presentModal(ActiveModalSheet.PAIR_QR) },
                    )
                }
            }

            val mainStageColumn: @Composable (Modifier) -> Unit = { colModifier ->
                if (book == null && ui.showGlobalOverview) {
                    Box(colModifier.fillMaxHeight()) { overview() }
                } else {
                    val copiedTranscriptToast = stringResource(R.string.header_copied_transcript)
                    val detachedSubagentToast = stringResource(R.string.header_subagent_detached)
                    // Parity-1 & Parity-3: Full-height stage scrolls beneath floating M3 header & feather veil,
                    // sharing exact status-bar + display-cutout top inset with `FleetDrawerContent`.
                    Box(
                        modifier = colModifier
                            .fillMaxHeight()
                            .windowInsetsPadding(topSafeInsets),
                    ) {
                        key(ui.selectedHostId, ui.selectedAgentId) {
                            StreamStageScreen(
                                tabletop = tabletop,
                                inlineTerminalOpen = tabletop != null && activeSheet == ActiveModalSheet.TERMINAL,
                                isForegroundModalActive = activeSheet != ActiveModalSheet.NONE ||
                                    showForkDialog ||
                                    renameAgentId != null,
                                topBarClearanceDp = measuredTopBarHeightDp,
                                ui = ui,
                                store = store,
                                onOpenContextPicker = { presentModal(ActiveModalSheet.CONTEXT_MENTION) },
                                onOpenModelSelector = { presentModal(ActiveModalSheet.MODEL_SELECTOR) },
                                onOpenDiffForFile = openDiffHandler,
                                onOpenPairSheet = { presentModal(ActiveModalSheet.PAIR_QR) },
                                onOpenTerminal = { presentModal(ActiveModalSheet.TERMINAL) },
                                onOpenSettings = {
                                    settingsInitialDestination = null
                                    presentModal(ActiveModalSheet.SETTINGS)
                                },
                                onOpenSideQuestion = { presentModal(ActiveModalSheet.SIDE_QUESTION) },
                                onOpenAutomations = { presentModal(ActiveModalSheet.AUTOMATIONS) },
                                onOpenWorkspaceBoard = { presentModal(ActiveModalSheet.WORKSPACE_BOARD) },
                                onOpenArchived = {
                                    store.refreshAllHostsCachedDetails()
                                    presentModal(ActiveModalSheet.ARCHIVED_SESSIONS)
                                },
                                onOpenForkDialog = { showForkDialog = true },
                                onExportTranscript = { presentModal(ActiveModalSheet.EXPORT) },
                                onOpenWorkspaceFile = { path, startLine, endLine ->
                                    pendingFileLinkPath = path
                                    pendingFileLinkStartLine = startLine
                                    pendingFileLinkEndLine = endLine
                                    fileLinkOpenNonce += 1
                                    presentModal(ActiveModalSheet.FILES)
                                },
                                onInspectSubagent = ::openSubagentInspector,
                                modifier = Modifier.fillMaxSize(),
                            )
                        }
                        OrbitHeaderFeatherVeil(
                            height = measuredTopBarHeightDp + 14.dp,
                            modifier = Modifier.align(Alignment.TopCenter),
                        )
                        OrbitStageTopBar(
                            ui = ui,
                            compactHostLabels = compactHostLabels,
                            isWideViewport = hasPermanentDrawer,
                            isBookDualPane = book != null,
                            isWideScreen = isWideScreen,
                            isInlineDiffOpen = isInlineDiffVisible,
                            isBriefingRailVisible = isBriefingRailVisible,
                            isRefreshingContextOccupancy = isRefreshingContextOccupancy,
                            compactingContextScope = compactingContextScope,
                            onRefreshContextOccupancy = { triggerContextOccupancyRefresh(force = false) },
                            onOpenContextOccupancy = {
                                triggerContextOccupancyRefresh(force = false)
                                presentModal(ActiveModalSheet.CONTEXT_OCCUPANCY)
                            },
                            onTriggerOverviewOrBriefing = { isPersonalAgent ->
                                if (isPersonalAgent) {
                                    if (isWideScreen) {
                                        if (isInlineDiffVisible) {
                                            store.closeDiffInspector()
                                            showWideBriefingRail = true
                                        } else {
                                            showWideBriefingRail = !showWideBriefingRail
                                        }
                                    } else {
                                        presentModal(ActiveModalSheet.PERSONAL_BRIEFING)
                                    }
                                } else {
                                    presentModal(ActiveModalSheet.SESSION_OVERVIEW)
                                }
                            },
                            onNavigateToParent = { parentHostId, parentAgentId ->
                                store.selectHostAndAgent(parentHostId, parentAgentId)
                            },
                            onReconnectHost = { hostId ->
                                store.reconnectHost(hostId)
                            },
                            onFiles = {
                                pendingFileLinkPath = null
                                pendingFileLinkStartLine = null
                                pendingFileLinkEndLine = null
                                fileLinkOpenNonce += 1
                                presentModal(ActiveModalSheet.FILES)
                            },
                            onOpenDrawer = {
                                focusManager.clearFocus(force = false)
                                keyboardController?.hide()
                                scope.launch { drawerState.open() }
                            },
                            onTogglePermanentDrawer = {
                                if (book != null) store.openGlobalOverview()
                                else store.togglePermanentDrawerCollapsed()
                            },
                            onOpenDirectoryBrowser = {
                                directoryBrowserHostId = ui.selectedHostId
                                ui.selectedHostId?.let { store.ensureHostDetailCached(it) }
                                presentModal(ActiveModalSheet.DIRECTORY_BROWSER)
                            },
                            onCopyPath = { path ->
                                val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                                cm?.setPrimaryClip(ClipData.newPlainText("workspace_path", path))
                                store.showToast(copiedPathToast)
                            },
                            onOpenPairSheet = { presentModal(ActiveModalSheet.PAIR_QR) },
                            onToggleDiff = { store.toggleDiffInspector() },
                            onOpenFullDiff = {
                                store.loadGitReview()
                                presentModal(ActiveModalSheet.FULL_DIFF)
                            },
                            onOpenTerminal = { presentModal(ActiveModalSheet.TERMINAL) },
                            onOpenSideQuestion = { presentModal(ActiveModalSheet.SIDE_QUESTION) },
                            onOpenWorkspaceBoard = { presentModal(ActiveModalSheet.WORKSPACE_BOARD) },
                            onOpenSubagents = { presentModal(ActiveModalSheet.SUBAGENTS) },
                            onOpenWorktreeHandoff = { presentModal(ActiveModalSheet.WORKTREE_HANDOFF) },
                            onOpenDevScripts = { presentModal(ActiveModalSheet.DEV_SCRIPTS) },
                            onCompactContext = { hostId, agentId ->
                                runCompactContext(
                                    hostId = hostId,
                                    agentId = agentId,
                                    closeSheetOnSuccess = false,
                                )
                            },
                            onOpenForkDialog = { showForkDialog = true },
                            onOpenSearch = { presentModal(ActiveModalSheet.SEARCH) },
                            onOpenRenameDialog = { hostId, agentId, currentTitle ->
                                renameHostId = hostId
                                renameAgentId = agentId
                                renameTitleDraft = currentTitle
                            },
                            onToggleBriefingRail = {
                                if (isInlineDiffVisible) {
                                    store.toggleDiffInspector()
                                    showWideBriefingRail = true
                                } else {
                                    showWideBriefingRail = !showWideBriefingRail
                                }
                            },
                            onDetachSubagent = { hostId, agentId ->
                                store.detachAgent(
                                    agentId = agentId,
                                    hostId = hostId,
                                    successMessage = detachedSubagentToast,
                                )
                            },
                            onTogglePin = { hostId, agentId -> store.togglePinThread(hostId, agentId) },
                            onCopyTranscript = { store.copyActiveTranscriptToClipboard(copiedTranscriptToast) },
                            onExportTranscript = { presentModal(ActiveModalSheet.EXPORT) },
                            onArchiveSession = { hostId, agentId, parentHost, parentAgent ->
                                store.archiveAgent(agentId = agentId, hostId = hostId)
                                if (!parentHost.isNullOrBlank() && !parentAgent.isNullOrBlank()) {
                                    store.selectHostAndAgent(parentHost, parentAgent)
                                }
                            },
                            onOpenSettings = {
                                settingsInitialDestination = null
                                presentModal(ActiveModalSheet.SETTINGS)
                            },
                            modifier = Modifier
                                .align(Alignment.TopCenter)
                                .onSizeChanged { size ->
                                    if (size.height > 0 && size.height != topBarHeightPx) {
                                        topBarHeightPx = size.height
                                    }
                                },
                        )
                    }
                }
            }

            // Preserve Stage & Drawer subtrees across fold/unfold (`700.dp`) transitions (`A06-11`).
            val latestDrawerBody = rememberUpdatedState(drawerBody)
            val movableDrawerSlot = remember {
                movableContentOf {
                    latestDrawerBody.value()
                }
            }
            val latestMainStage = rememberUpdatedState(mainStageColumn)
            val movableMainStageSlot = remember {
                movableContentOf<Modifier> { mod ->
                    latestMainStage.value(mod)
                }
            }
            val latestMaxDrawerWidthDp = rememberUpdatedState(maxAllowedDrawerWidthDp)

            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .then(
                        if (isFullScreenOverlayActive) {
                            Modifier.clearAndSetSemantics { hideFromAccessibility() }
                        } else {
                            Modifier
                        },
                    ),
            ) {
                if (hasPermanentDrawer) {
                    Box(modifier = Modifier.fillMaxSize()) {
                        Row(modifier = Modifier.fillMaxSize()) {
                            AnimatedVisibility(
                                visible = book != null || !ui.isPermanentDrawerCollapsed,
                                enter = expandHorizontally(OrbitMotion.panelSpec(reducedMotion)) +
                                    fadeIn(OrbitMotion.uiSpec(reducedMotion)),
                                exit = shrinkHorizontally(OrbitMotion.panelSpec(reducedMotion)) +
                                    fadeOut(OrbitMotion.exitSpec(reducedMotion)),
                            ) {
                                Row(
                                    modifier = Modifier
                                        .width(expandedDrawerWidth)
                                        .fillMaxHeight()
                                        .background(colors.drawer),
                                ) {
                                    Box(modifier = Modifier.weight(1f)) {
                                        if (book != null && ui.showGlobalOverview) {
                                            overview()
                                        } else {
                                            movableDrawerSlot()
                                        }
                                    }
                                    Box(
                                        modifier = Modifier
                                            .width(OrbitSpacing.hairline)
                                            .fillMaxHeight()
                                            .background(if (isDraggingSash) colors.borderStrong else colors.hairline),
                                    )
                                }
                            }
                            if (book != null) Spacer(Modifier.width(book.hingeGapDp))
                            movableMainStageSlot(Modifier.weight(1f))
                            AnimatedVisibility(
                                visible = isInlineDiffVisible,
                                enter = expandHorizontally(OrbitMotion.panelSpec(reducedMotion)) +
                                    fadeIn(OrbitMotion.uiSpec(reducedMotion)),
                                exit = shrinkHorizontally(OrbitMotion.panelSpec(reducedMotion)) +
                                    fadeOut(OrbitMotion.exitSpec(reducedMotion)),
                            ) {
                                GitDiffInspectorPane(
                                    cwd = ui.activeCwd,
                                    gitReview = ui.gitReview,
                                    sessionTurnDiffs = ui.agentStage?.sessionTurnDiffs.orEmpty(),
                                    stagedMode = ui.gitStagedMode,
                                    selectedPath = ui.gitSelectedPath,
                                    isRefreshing = ui.isRefreshingGitDiff,
                                    onRefresh = { store.loadGitReview() },
                                    onPullRefresh = { store.refreshGitDiff() },
                                    onWrite = {
                                        store.closeDiffInspector()
                                        presentModal(ActiveModalSheet.GIT_WRITE)
                                    },
                                    onSetStagedMode = { store.setGitStagedMode(it) },
                                    onSelectPath = { store.selectGitFileFilter(it) },
                                    onQuoteLine = { path, lineLabel, content ->
                                        store.addQuotedDiffLine(path, lineLabel, content)
                                    },
                                    onClose = { store.closeDiffInspector() },
                                )
                            }
                            AnimatedVisibility(
                                visible = isBriefingRailVisible,
                                enter = expandHorizontally(OrbitMotion.panelSpec(reducedMotion)) +
                                    fadeIn(OrbitMotion.uiSpec(reducedMotion)),
                                exit = shrinkHorizontally(OrbitMotion.panelSpec(reducedMotion)) +
                                    fadeOut(OrbitMotion.exitSpec(reducedMotion)),
                            ) {
                                PersonalAgentBriefingRail(
                                    ui = ui,
                                    store = store,
                                    onClose = { showWideBriefingRail = false },
                                    modifier = Modifier.width(WIDE_BRIEFING_RAIL_WIDTH),
                                )
                            }
                        }

                        // RTL-aware 32.dp invisible resize sash overlaid below the top bar chrome (`A06-08`).
                        if (isWideScreen && !ui.isPermanentDrawerCollapsed) {
                            DisposableEffect(Unit) {
                                onDispose { isDraggingSash = false }
                            }
                            val rtlSign = if (layoutDirection == LayoutDirection.Rtl) -1f else 1f
                            Box(
                                modifier = Modifier
                                    .offset(x = expandedDrawerWidth - DRAWER_SASH_TOUCH_WIDTH / 2)
                                    .width(DRAWER_SASH_TOUCH_WIDTH)
                                    .fillMaxHeight()
                                    .windowInsetsPadding(topSafeInsets)
                                    .padding(top = measuredTopBarHeightDp)
                                    .pointerInput(density, rtlSign) {
                                        detectHorizontalDragGestures(
                                            onDragStart = {
                                                isDraggingSash = true
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                            },
                                            onDragEnd = { isDraggingSash = false },
                                            onDragCancel = { isDraggingSash = false },
                                        ) { _, dragAmount ->
                                            val deltaDp = with(density) { dragAmount.toDp().value } * rtlSign
                                            val upperBound = latestMaxDrawerWidthDp.value
                                            permanentDrawerWidthDp = (permanentDrawerWidthDp + deltaDp)
                                                .coerceIn(MIN_PERMANENT_DRAWER_WIDTH_DP, upperBound)
                                        }
                                    },
                                contentAlignment = Alignment.Center,
                            ) {
                                if (isDraggingSash) {
                                    Box(
                                        modifier = Modifier
                                            .width(3.dp)
                                            .height(32.dp)
                                            .clip(CircleShape)
                                            .background(colors.borderStrong, CircleShape),
                                    )
                                }
                            }
                        }
                    }
                } else {
                    val modalDrawerWidth = minOf(
                        COMPACT_DRAWER_MAX_WIDTH,
                        (this@BoxWithConstraints.maxWidth - COMPACT_DRAWER_SCRIM_MARGIN).coerceAtLeast(COMPACT_DRAWER_MIN_WIDTH),
                    )
                    val drawerGesturesEnabled = activeSheet == ActiveModalSheet.NONE &&
                        !showForkDialog &&
                        renameAgentId == null &&
                        ui.pendingDeepLinkConfirmation == null &&
                        !drawerGestureLock.isLockedByHorizontalScroll
                    ModalNavigationDrawer(
                        drawerState = drawerState,
                        gesturesEnabled = drawerGesturesEnabled,
                        scrimColor = MaterialTheme.colorScheme.scrim.copy(
                            alpha = if (colors.isDark) 0.56f else 0.32f,
                        ),
                        drawerContent = {
                            ModalDrawerSheet(
                                drawerState = drawerState,
                                modifier = Modifier.width(modalDrawerWidth),
                                drawerShape = RoundedCornerShape(topEnd = 16.dp, bottomEnd = 16.dp),
                                drawerContainerColor = colors.drawer,
                                drawerContentColor = colors.fgPrimary,
                            ) {
                                movableDrawerSlot()
                            }
                        },
                    ) {
                        Box(modifier = Modifier.fillMaxSize()) {
                            movableMainStageSlot(Modifier.fillMaxSize())
                            // Block touches throughout closing glide so taps never bleed through onto Stage (`H-05`)
                            if (isDrawerClosingNow || drawerClosingGuard) {
                                Box(
                                    modifier = Modifier
                                        .fillMaxSize()
                                        .pointerInput(Unit) {
                                            awaitPointerEventScope {
                                                while (true) {
                                                    val event = awaitPointerEvent(PointerEventPass.Initial)
                                                    event.changes.forEach { it.consume() }
                                                }
                                            }
                                        },
                                )
                            }
                        }
                    }
                }
            }

            // Serialized Single-Modal Router (`H-36`): compact GitDiff routes via `ActiveModalSheet.FULL_DIFF`
            // so two modal sheets can never overlap.
            val currentPresentationId = activePresentationId
            key(currentPresentationId, activeSheet) {
                when (activeSheet) {
                    ActiveModalSheet.NONE -> Unit

                    ActiveModalSheet.SEARCH -> GlobalSearchSheet(ui, store) {
                        dismissModal(currentPresentationId)
                    }

                    ActiveModalSheet.FILES -> WorkspaceFileSheet(
                        ui = ui,
                        store = store,
                        initialFilePath = pendingFileLinkPath,
                        initialStartLine = pendingFileLinkStartLine,
                        initialEndLine = pendingFileLinkEndLine,
                        openNonce = fileLinkOpenNonce,
                    ) {
                        pendingFileLinkPath = null
                        pendingFileLinkStartLine = null
                        pendingFileLinkEndLine = null
                        dismissModal(currentPresentationId)
                    }

                    ActiveModalSheet.GIT_WRITE -> GitWriteSheet(
                        ui = ui,
                        store = store,
                        onDiff = {
                            store.openDiffInspector(null)
                            if (supportsThreePane) {
                                dismissModal(currentPresentationId)
                            } else {
                                presentModal(ActiveModalSheet.FULL_DIFF)
                            }
                        },
                        onPush = { command ->
                            terminalDraft = command
                            presentModal(ActiveModalSheet.TERMINAL)
                        },
                        onClose = { dismissModal(currentPresentationId) },
                    )

                    ActiveModalSheet.ROUTER -> RouterSheet(ui, store) {
                        dismissModal(currentPresentationId)
                    }

                    ActiveModalSheet.EXPORT -> ExportSheet { format ->
                        dismissModal(currentPresentationId)
                        format?.let(store::exportActiveTranscript)
                    }

                    ActiveModalSheet.LINK_SCAN -> DeviceLinkScanner(
                        onLink = { uri ->
                            presentModal(ActiveModalSheet.CLOUD_SYNC)
                            store.importCloudSyncDeviceLinkUri(uri)
                        },
                        onClose = { presentModal(ActiveModalSheet.CLOUD_SYNC) },
                    )

                    ActiveModalSheet.FULL_DIFF -> {
                        GitDiffBottomSheet(
                            cwd = ui.activeCwd,
                            gitReview = ui.gitReview,
                            sessionTurnDiffs = ui.agentStage?.sessionTurnDiffs.orEmpty(),
                            stagedMode = ui.gitStagedMode,
                            selectedPath = ui.gitSelectedPath,
                            isRefreshing = ui.isRefreshingGitDiff,
                            onRefresh = { store.loadGitReview() },
                            onPullRefresh = { store.refreshGitDiff() },
                            onWrite = {
                                store.closeDiffInspector()
                                presentModal(ActiveModalSheet.GIT_WRITE)
                            },
                            onSetStagedMode = { store.setGitStagedMode(it) },
                            onSelectPath = { store.selectGitFileFilter(it) },
                            onQuoteLine = { path, lineLabel, content ->
                                store.addQuotedDiffLine(path, lineLabel, content)
                                store.closeDiffInspector()
                                dismissModal(currentPresentationId)
                            },
                            onDismiss = {
                                if (!supportsThreePane) {
                                    store.closeDiffInspector()
                                }
                                dismissModal(
                                    presentationId = currentPresentationId,
                                    closeDiffInspector = !supportsThreePane,
                                )
                            },
                        )
                    }

                    ActiveModalSheet.TERMINAL -> {
                        DisposableEffect(Unit) { onDispose { terminalDraft = "" } }
                        val terminal: @Composable () -> Unit = {
                            PtyTerminalSheet(
                                cwd = ui.activeCwd,
                                terminals = ui.hostDetail?.terminals.orEmpty(),
                                activeTerminalId = ui.hostDetail?.activeTerminalId,
                                screen = ui.terminalScreen,
                                onEnsureStarted = { store.ensureTerminalStarted(ui.activeCwd) },
                                onSpawnTerminal = { store.spawnNewTerminal(ui.activeCwd) },
                                onAttachTerminal = { store.attachTerminalSession(it) },
                                onKillTerminal = { store.killTerminalSession(it) },
                                onViewportMeasured = { c, r -> store.onTerminalViewportMeasured(c, r) },
                                onSendKeys = { store.sendTerminalBytes(it.toByteArray()) },
                                onSendBytes = { store.sendTerminalBytes(it) },
                                initialLine = terminalDraft,
                                inlineDeck = tabletop != null,
                                onCopiedOutput = { store.showToast(copiedTerminalToast) },
                                onQuoteTerminal = {
                                    store.quoteTerminalToComposer()
                                    dismissModal(currentPresentationId)
                                },
                                onDismiss = { dismissModal(currentPresentationId) },
                            )
                        }
                        if (tabletop == null) {
                            terminal()
                        } else {
                            Box(
                                Modifier
                                    .fillMaxSize()
                                    .padding(top = tabletop.upperStageHeightDp + tabletop.hingeGapDp),
                            ) {
                                Box(Modifier.fillMaxSize().background(colors.elevated)) { terminal() }
                            }
                        }
                    }

                    ActiveModalSheet.MODEL_SELECTOR -> {
                        ModelSelectorSheet(
                            currentProvider = ui.composer.provider,
                            currentModel = ui.composer.model,
                            currentEffort = ui.composer.effort,
                            hostDetail = ui.hostDetail,
                            isNewSession = ui.isNewSessionMode || ui.selectedAgentId == null,
                            onSwitchProvider = { store.switchDraftProvider(it) },
                            onSelectEffort = { store.selectEffort(it) },
                            onSelect = { prov, mod, eff ->
                                store.selectProviderModelAndEffort(prov, mod, eff)
                            },
                            onRefreshCatalogs = { store.refreshQuotasAndModels(forceModels = true) },
                            onDismiss = { dismissModal(currentPresentationId) },
                        )
                    }

                    ActiveModalSheet.CONTEXT_MENTION -> {
                        ContextMentionSheet(
                            workspaceFiles = ui.workspaceFiles,
                            mentionedFiles = ui.composer.mentionedFiles,
                            includeGitDiff = ui.composer.includeGitDiff,
                            includeStagedDiff = ui.composer.includeStagedDiff,
                            includeTerminal = ui.composer.includeTerminal,
                            activeSlashCommand = ui.composer.activeSlashCommand,
                            slashCommands = ui.slashCommands,
                            onRequestRefreshFiles = { store.refreshWorkspaceFiles() },
                            onAddFileMention = { store.addFileMention(it) },
                            onToggleGitDiff = { store.toggleGitDiffContext() },
                            onToggleStagedDiff = { store.toggleStagedDiffContext() },
                            onToggleTerminal = { store.toggleTerminalContext() },
                            onSelectSlash = { store.setSlashCommand(it) },
                            onDismiss = { dismissModal(currentPresentationId) },
                        )
                    }

                    ActiveModalSheet.CONTEXT_OCCUPANCY -> {
                        val active = ui.activeAgent?.takeIf { !ui.isNewSessionMode && !it.isPersonalRouter }
                        val currentHostId = ui.selectedHostId
                        val sheetOccupancy = ui.contextOccupancy?.takeIf {
                            active != null && it.agentId == active.agentId && it.contextWindowTokens > 0uL
                        }
                        val isCompactingCurrent = active != null &&
                            currentHostId != null &&
                            compactingContextScope == (currentHostId to active.agentId)
                        ContextOccupancyDetailSheet(
                            occupancy = sheetOccupancy,
                            agentId = active?.agentId,
                            isRefreshing = isRefreshingContextOccupancy,
                            isCompacting = isCompactingCurrent,
                            onRefresh = { triggerContextOccupancyRefresh(force = true) },
                            onCompact = {
                                if (currentHostId != null && active != null) {
                                    runCompactContext(
                                        hostId = currentHostId,
                                        agentId = active.agentId,
                                        closeSheetOnSuccess = true,
                                    )
                                }
                            },
                            onDismiss = { dismissModal(currentPresentationId) },
                        )
                    }

                    ActiveModalSheet.PAIR_QR -> {
                        PairQrSheet(
                            localDaemonAvailable = ui.localDaemonUri != null,
                            lastError = ui.lastError,
                            onPairUri = { uri ->
                                store.pairHost(uri) {
                                    dismissModal(currentPresentationId)
                                }
                            },
                            onDiscoverLocal = {
                                store.discoverLocalDaemon()
                                dismissModal(currentPresentationId)
                            },
                            onDismiss = { dismissModal(currentPresentationId) },
                        )
                    }

                    ActiveModalSheet.DIRECTORY_BROWSER -> {
                        val targetHostId = directoryBrowserHostId ?: ui.selectedHostId
                        val targetHost = ui.hosts.firstOrNull { it.hostId == targetHostId }
                        val targetDetail = ui.detailForHost(targetHostId)
                        val hostPinned = remember(ui.projects, targetHostId) {
                            ui.projects.filter { it.hostId == targetHostId }
                        }
                        val initialDirPath = remember(targetHostId) {
                            if (targetHostId == ui.selectedHostId) {
                                ui.activeCwd
                            } else {
                                targetDetail?.directoryListing?.currentPath
                                    ?: hostPinned.firstOrNull()?.directories?.firstOrNull()
                                    ?: "~"
                            }
                        }
                        key(targetHostId) {
                            DirectoryBrowserSheet(
                                initialPath = initialDirPath,
                                hostDisplayName = targetHost?.let {
                                    compactHostLabels[it.hostId] ?: formatCompactHostCardLabel(it, ui.hosts)
                                },
                                isMultiHost = ui.hosts.size > 1,
                                listing = targetDetail?.directoryListing,
                                pinnedProjects = hostPinned,
                                discoveredProjects = targetDetail?.discoveredProjects.orEmpty(),
                                onBrowsePath = { store.browseDirectory(it, hostId = targetHostId) },
                                onSelectDirectory = { store.selectWorkspaceCwd(it, hostId = targetHostId) },
                                onPinProject = { name, dir -> store.pinProject(name, dir, hostId = targetHostId) },
                                onUnpinProject = { projId -> store.removeProject(projId) },
                                onDismiss = { dismissModal(currentPresentationId) },
                            )
                        }
                    }

                    // Full-screen overlay host wrapper ready for Wave 2 full-screen Settings promotion
                    ActiveModalSheet.SETTINGS -> {
                        Box(modifier = Modifier.fillMaxSize()) {
                            SettingsSheet(
                                onRouter = { presentModal(ActiveModalSheet.ROUTER) },
                                appearanceMode = ui.appearanceMode,
                                stepDisplayMode = ui.stepDisplayMode,
                                hosts = ui.hosts,
                                selectedHostId = ui.selectedHostId,
                                quotas = ui.hostDetail?.quotas.orEmpty(),
                                cloudSyncStatus = ui.cloudSyncStatus,
                                pushRegistrationStatus = ui.pushRegistrationStatus,
                                onSelectAppearance = { store.setAppearanceMode(it) },
                                onSelectStepDisplayMode = { store.setStepDisplayMode(it) },
                                onSelectHost = { store.selectHost(it) },
                                onOpenPairHost = { presentModal(ActiveModalSheet.PAIR_QR) },
                                onOpenCloudSync = { presentModal(ActiveModalSheet.CLOUD_SYNC) },
                                onReconnectHost = { hostId -> store.reconnectHost(hostId) },
                                onSaveHostConfig = { hostId, customName, routeMode, directEp, relay ->
                                    val target = ui.hosts.firstOrNull { it.hostId == hostId }
                                    store.updateHostConfiguration(
                                        hostId = hostId,
                                        customName = customName,
                                        routeMode = routeMode,
                                        sshAlias = target?.sshAlias,
                                        remoteDaemonPort = target?.remoteDaemonPort,
                                        customDirectEndpoint = directEp,
                                        relayUrl = relay,
                                        reconnect = true,
                                    )
                                },
                                onRemoveHost = { store.removeHost(it) },
                                onRefreshQuotas = { store.refreshQuotasAndModels(forceModels = false) },
                                onShowToast = { store.showToast(it) },
                                onDismiss = { dismissModal(currentPresentationId) },
                                initialDestination = settingsInitialDestination,
                            )
                        }
                    }

                    // Full-screen overlay host wrapper ready for Wave 2 full-screen Automations promotion
                    ActiveModalSheet.AUTOMATIONS -> {
                        Box(modifier = Modifier.fillMaxSize()) {
                            AutomationsSheet(
                                ui = ui,
                                store = store,
                                scheduleRunsById = ui.scheduleRunsById,
                                activeCwd = ui.activeCwd,
                                defaultProvider = ui.composer.provider,
                                onRefreshAll = { targetHostId -> store.refreshAutomations(targetHostId) },
                                onCreateSchedule = { targetHostId, name, cron, prompt, cwd, prov, mode, worktree, archive ->
                                    store.createSchedule(
                                        name = name,
                                        cronExpr = cron,
                                        prompt = prompt,
                                        cwd = cwd,
                                        provider = prov,
                                        mode = mode,
                                        worktree = worktree,
                                        archiveOnFinish = archive,
                                        hostId = targetHostId,
                                    )
                                },
                                onPauseSchedule = { targetHostId, schedId ->
                                    store.pauseSchedule(schedId, hostId = targetHostId)
                                },
                                onResumeSchedule = { targetHostId, schedId ->
                                    store.resumeSchedule(schedId, hostId = targetHostId)
                                },
                                onRunScheduleOnce = { targetHostId, schedId ->
                                    store.runScheduleOnce(schedId, hostId = targetHostId)
                                },
                                onDeleteSchedule = { targetHostId, schedId ->
                                    store.deleteSchedule(schedId, hostId = targetHostId)
                                },
                                onFetchScheduleRuns = { targetHostId, schedId ->
                                    store.fetchScheduleRuns(schedId, hostId = targetHostId)
                                },
                                onCancelTimer = { targetHostId, timerId ->
                                    store.cancelConditionalTimer(timerId, hostId = targetHostId)
                                },
                                onFireTimerNow = { targetHostId, timerId ->
                                    store.fireConditionalTimerNow(timerId, hostId = targetHostId)
                                },
                                onControlGoal = { targetHostId, goalId, action ->
                                    store.controlGoalRun(goalId, action, hostId = targetHostId)
                                },
                                onStopMonitor = { targetHostId, monitorId ->
                                    store.stopMonitorWatch(monitorId, hostId = targetHostId)
                                },
                                onCancelWorkflow = { targetHostId, runId ->
                                    store.cancelWorkflowRun(runId, hostId = targetHostId)
                                },
                                onDismiss = { dismissModal(currentPresentationId) },
                            )
                        }
                    }

                    ActiveModalSheet.WORKSPACE_BOARD -> {
                        WorkspaceBoardSheet(
                            workspaces = ui.hostDetail?.workspaces.orEmpty(),
                            initialWorkspaceId = ui.activeWorkspaceId,
                            allAgents = ui.hostDetail?.agents.orEmpty(),
                            selectedAgentId = ui.selectedAgentId?.takeIf { !ui.isNewSessionMode },
                            boardsByWorkspaceId = ui.hostDetail?.workspaceBoards.orEmpty(),
                            eventsByWorkspaceId = ui.hostDetail?.workspaceEvents.orEmpty(),
                            onFetchBoardAndEvents = { store.fetchWorkspaceBoardAndEvents(it) },
                            onUpdateGoal = { wsId, goal -> store.updateWorkspaceGoal(wsId, goal) },
                            onUpdateBoard = { wsId, content -> store.updateWorkspaceBoard(wsId, content) },
                            onResolveConflict = { wsId, fp -> store.resolveWorkspaceConflict(wsId, fp) },
                            onSelectPeer = { store.selectAgent(it) },
                            onSpawnPeer = { wsId, handle, prompt, worktree ->
                                store.spawnWorkspacePeer(wsId, handle, prompt, worktree)
                            },
                            onDismiss = { dismissModal(currentPresentationId) },
                        )
                    }

                    ActiveModalSheet.SIDE_QUESTION -> {
                        SideQuestionSheet(
                            entries = ui.activeSideQuestions,
                            draft = ui.activeSideQuestionDraft,
                            onDraftChange = { store.setSideQuestionDraft(it) },
                            onAsk = { store.submitSideQuestion(it) },
                            onClear = { store.clearSideQuestions() },
                            onPromoteToComposer = { store.promoteSideQuestionToComposer(it) },
                            onCopiedAnswer = { store.showToast(copiedAnswerToast) },
                            onDismiss = { dismissModal(currentPresentationId) },
                            onCancel = { store.cancelSideQuestion() },
                            onPromoteToSession = { wt -> store.promoteSideQuestionToSession(wt) },
                            onOpen = { store.hydrateAndWarmSideQuestion() },
                        )
                    }

                    ActiveModalSheet.ARCHIVED_SESSIONS -> {
                        val hostsById = remember(ui.hosts) { ui.hosts.associateBy { it.hostId } }
                        val archivedEntries = remember(ui.hosts, compactHostLabels, ui.hostDetail, ui.hostDetailsByHostId) {
                            ui.allArchivedAgents.map { (targetHostId, agent) ->
                                ArchivedSessionEntry(
                                    hostId = targetHostId,
                                    hostName = hostsById[targetHostId]?.let {
                                        compactHostLabels[it.hostId] ?: formatCompactHostCardLabel(it, ui.hosts)
                                    } ?: targetHostId,
                                    agent = agent,
                                )
                            }
                        }
                        Box(modifier = Modifier.fillMaxSize()) {
                            ArchivedSessionsPage(
                                archivedEntries = archivedEntries,
                                hosts = ui.hosts,
                                onRestoreInPlace = { targetHostId, agentId ->
                                    store.unarchiveAgent(agentId, hostId = targetHostId, openAfterRestore = false)
                                },
                                onRestoreAndOpen = { targetHostId, agentId ->
                                    store.unarchiveAgent(agentId, hostId = targetHostId, openAfterRestore = true)
                                },
                                onDeletePermanently = { targetHostId, agentId ->
                                    store.deleteAgentPermanently(agentId, hostId = targetHostId)
                                },
                                onDeleteBatch = { targets ->
                                    store.deleteArchivedAgentsBatch(targets)
                                },
                                onRefresh = {
                                    store.refreshAllHostsForArchived()
                                },
                                onDismiss = { dismissModal(currentPresentationId) },
                            )
                        }
                    }

                    ActiveModalSheet.CLOUD_SYNC -> {
                        CloudSyncSheet(
                            deviceLinkControls = {
                                DeviceLinkControls(ui, store) { presentModal(ActiveModalSheet.LINK_SCAN) }
                            },
                            status = ui.cloudSyncStatus,
                            authFlow = ui.cloudSyncAuthFlow,
                            isBusy = ui.cloudSyncBusy,
                            errorMessage = ui.cloudSyncError,
                            onRefreshStatus = { store.refreshCloudSyncStatus() },
                            onStartAuthFlow = { provider, serverUrl, openBrowser ->
                                store.startCloudLogin(provider, serverUrl, openBrowser)
                            },
                            onCancelAuthFlow = { store.cancelCloudLogin() },
                            onGeneratePassphrase = { store.generateCloudSyncPassphrase() },
                            onUnlockWithPassphrase = { store.unlockCloudSyncWithPassphrase(it) },
                            onSyncNow = { store.syncCloudNow() },
                            onSetAutoSync = { store.setCloudAutoSync(it) },
                            onDisconnect = { store.logoutCloudSync(it) },
                            onShowToast = { store.showToast(it) },
                            onDismiss = { dismissModal(currentPresentationId) },
                        )
                    }

                    ActiveModalSheet.SUBAGENTS -> {
                        ShellSubagentsModalSheet(
                            ui = ui,
                            onInspectSubagent = ::openSubagentInspector,
                            onDismiss = { dismissModal(currentPresentationId) },
                        )
                    }

                    ActiveModalSheet.SUBAGENT_INSPECTOR -> {
                        val target = inspectedSubagentTarget
                        if (target == null) {
                            LaunchedEffect(currentPresentationId) {
                                dismissModal(currentPresentationId)
                            }
                        } else {
                            SubagentInspectorSheet(
                                target = target,
                                ui = ui,
                                store = store,
                                onFocusManagedChild = { targetHostId, targetAgentId ->
                                    dismissModal(currentPresentationId)
                                    store.selectHostAndAgent(targetHostId, targetAgentId)
                                },
                                onOpenDiffFile = { filePath ->
                                    dismissModal(currentPresentationId)
                                    openDiffHandler(filePath)
                                },
                                onDismiss = { dismissModal(currentPresentationId) },
                            )
                        }
                    }

                    ActiveModalSheet.SESSION_OVERVIEW -> {
                        SessionOverviewSheet(
                            ui = ui,
                            onInspectSubagent = ::openSubagentInspector,
                            onOpenDiffFile = { filePath ->
                                dismissModal(currentPresentationId)
                                openDiffHandler(filePath)
                            },
                            onOpenFiles = {
                                pendingFileLinkPath = null
                                pendingFileLinkStartLine = null
                                pendingFileLinkEndLine = null
                                fileLinkOpenNonce += 1
                                presentModal(ActiveModalSheet.FILES)
                            },
                            onOpenTerminal = { presentModal(ActiveModalSheet.TERMINAL) },
                            onOpenWorkspaceBoard = { presentModal(ActiveModalSheet.WORKSPACE_BOARD) },
                            onDismiss = { dismissModal(currentPresentationId) },
                        )
                    }

                    ActiveModalSheet.PERSONAL_BRIEFING -> {
                        PersonalAgentBriefingModalSheet(
                            ui = ui,
                            store = store,
                            onDismiss = { dismissModal(currentPresentationId) },
                        )
                    }

                    ActiveModalSheet.WORKTREE_HANDOFF -> {
                        val activeWs = ui.hostDetail?.workspaces?.firstOrNull {
                            it.workspaceId == ui.activeWorkspaceId
                        }
                        WorktreeHandoffSheet(
                            hostId = ui.selectedHostId,
                            workspaceId = ui.activeWorkspaceId,
                            sourceAgentId = ui.selectedAgentId?.takeIf { !ui.isNewSessionMode },
                            cwd = ui.activeCwd,
                            workspaceTitle = activeWs?.title.orEmpty(),
                            store = store,
                            onDismiss = { dismissModal(currentPresentationId) },
                        )
                    }

                    ActiveModalSheet.DEV_SCRIPTS -> {
                        val activeWs = ui.hostDetail?.workspaces?.firstOrNull {
                            it.workspaceId == ui.activeWorkspaceId
                        }
                        WorkspaceScriptsSheet(
                            hostId = ui.selectedHostId,
                            workspaceId = ui.activeWorkspaceId,
                            workspaceTitle = activeWs?.title.orEmpty(),
                            store = store,
                            onDismiss = { dismissModal(currentPresentationId) },
                        )
                    }

                    ActiveModalSheet.CREATE_WORKSPACE -> {
                        CreateWorkspaceV2Sheet(
                            hostId = createWorkspaceHostId ?: ui.selectedHostId,
                            sourceCwd = createWorkspaceSourceCwd.ifBlank { ui.activeCwd },
                            projectTitle = createWorkspaceProjectTitle,
                            store = store,
                            onDismiss = { dismissModal(currentPresentationId) },
                        )
                    }
                }
            }

            // Transient toast overlay rendered AFTER full-screen Settings/Automations overlays (`P1-3`)
            // so toasts triggered inside Settings/Automations remain cleanly visible on top.
            val targetStageStartInset = if (isFullScreenOverlayActive) {
                0.dp
            } else {
                effectiveDrawerWidth + (book?.hingeGapDp ?: 0.dp)
            }
            val targetStageEndInset = if (isFullScreenOverlayActive) {
                0.dp
            } else {
                when {
                    isInlineDiffVisible -> INLINE_DIFF_PANE_WIDTH
                    isBriefingRailVisible -> WIDE_BRIEFING_RAIL_WIDTH
                    else -> 0.dp
                }
            }
            val stageStartInset by animateDpAsState(
                targetValue = targetStageStartInset,
                animationSpec = OrbitMotion.panelSpec(reducedMotion),
                label = "toast_stage_start_inset",
            )
            val stageEndInset by animateDpAsState(
                targetValue = targetStageEndInset,
                animationSpec = OrbitMotion.panelSpec(reducedMotion),
                label = "toast_stage_end_inset",
            )
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(start = stageStartInset, end = stageEndInset)
                    .windowInsetsPadding(topSafeInsets)
                    .padding(
                        top = measuredTopBarHeightDp + OrbitSpacing.sm,
                        start = OrbitSpacing.lg,
                        end = OrbitSpacing.lg,
                    ),
                contentAlignment = Alignment.TopCenter,
            ) {
                AnimatedVisibility(
                    visible = ui.toastMessage != null,
                    enter = fadeIn(OrbitMotion.uiSpec(reducedMotion)) +
                        slideInVertically(OrbitMotion.overlaySpec(reducedMotion)) { -it / 2 },
                    exit = fadeOut(OrbitMotion.exitSpec(reducedMotion)) +
                        slideOutVertically(OrbitMotion.exitSpec(reducedMotion)) { -it / 2 },
                ) {
                    val toastShape = RoundedCornerShape(OrbitSpacing.md)
                    Row(
                        modifier = Modifier
                            .widthIn(max = 420.dp)
                            .clip(toastShape)
                            .background(colors.surfaceOverlay, toastShape)
                            .border(OrbitSpacing.hairline, colors.borderDefault, toastShape)
                            .semantics {
                                liveRegion = LiveRegionMode.Polite
                            }
                            .clickable(
                                role = Role.Button,
                                onClickLabel = stringResource(R.string.nav_close),
                            ) { store.clearToast() }
                            .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text(
                            text = ui.toastMessage ?: lastToastText,
                            style = typography.metaMedium,
                            color = colors.fgPrimary,
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
            }

            rootImageGalleryRequest?.let { req ->
                PromptImageGalleryDialog(
                    request = req,
                    store = store,
                    onDismiss = { rootImageGalleryRequest = null },
                )
            }

            val pendingRenameHostId = renameHostId
            val pendingRenameAgentId = renameAgentId
            if (pendingRenameHostId != null && pendingRenameAgentId != null) {
                val renamedToast = stringResource(R.string.header_session_renamed)
                AlertDialog(
                    onDismissRequest = {
                        renameHostId = null
                        renameAgentId = null
                    },
                    containerColor = colors.surfaceOverlay,
                    titleContentColor = colors.fgPrimary,
                    textContentColor = colors.fgSecondary,
                    title = {
                        Text(
                            text = stringResource(R.string.header_rename_session_title),
                            style = typography.title,
                        )
                    },
                    text = {
                        OutlinedTextField(
                            value = renameTitleDraft,
                            onValueChange = { renameTitleDraft = it },
                            singleLine = true,
                            textStyle = typography.subhead.copy(color = colors.fgPrimary),
                            placeholder = {
                                Text(
                                    text = stringResource(R.string.header_rename_session_placeholder),
                                    style = typography.subhead,
                                )
                            },
                            modifier = Modifier.fillMaxWidth(),
                        )
                    },
                    confirmButton = {
                        val clean = renameTitleDraft.trim()
                        TextButton(
                            enabled = clean.isNotEmpty(),
                            onClick = {
                                val targetHost = pendingRenameHostId
                                val targetAgent = pendingRenameAgentId
                                renameHostId = null
                                renameAgentId = null
                                scope.launch {
                                    when (
                                        val outcome = store.updateAgentFull(
                                            hostId = targetHost,
                                            agentId = targetAgent,
                                            title = clean,
                                        )
                                    ) {
                                        is OrbitScopedOutcome.Success -> {
                                            haptics.perform(OrbitHapticTier.SUCCESS)
                                            store.showToast(renamedToast)
                                        }
                                        is OrbitScopedOutcome.Failure -> {
                                            haptics.perform(OrbitHapticTier.WARNING)
                                            if (outcome.message.isNotBlank()) {
                                                store.showToast(outcome.message)
                                            }
                                        }
                                        OrbitScopedOutcome.Stale -> Unit
                                    }
                                }
                            },
                        ) {
                            Text(
                                text = stringResource(R.string.nav_save),
                                color = if (clean.isNotEmpty()) colors.primary else colors.fgMuted,
                                style = typography.subheadSemiBold,
                            )
                        }
                    },
                    dismissButton = {
                        TextButton(
                            onClick = {
                                renameHostId = null
                                renameAgentId = null
                            },
                        ) {
                            Text(
                                text = stringResource(R.string.nav_cancel),
                                color = colors.fgSecondary,
                                style = typography.subheadMedium,
                            )
                        }
                    },
                )
            }

            if (showForkDialog && ui.activeAgent != null) {
                ForkConversationDialog(
                    sourceTitle = ui.activeAgent?.title.orEmpty(),
                    onConfirm = { worktree, branch, title ->
                        showForkDialog = false
                        store.forkActiveAgent(
                            worktree = worktree,
                            branch = branch,
                            title = title,
                            initialPrompt = null,
                        )
                    },
                    onDismiss = { showForkDialog = false },
                )
            }

            ui.pendingDeepLinkConfirmation?.let { pending ->
                ExternalDeepLinkConfirmationDialog(
                    pending = pending,
                    onConfirm = { store.confirmPendingDeepLink() },
                    onDismiss = { store.dismissPendingDeepLink() },
                )
            }
        }
    }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun PersonalAgentBriefingModalSheet(
    ui: OrbitUiState,
    store: OrbitAndroidStore,
    onDismiss: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = colors.canvas,
        contentColor = colors.fgPrimary,
    ) {
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .fillMaxHeight(0.88f)
                .navigationBarsPadding(),
        ) {
            PersonalAgentBriefingRail(
                ui = ui,
                store = store,
                onClose = onDismiss,
                modifier = Modifier.fillMaxSize(),
                embeddedInSheet = true,
            )
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ShellSubagentsModalSheet(
    ui: OrbitUiState,
    onInspectSubagent: (SubagentInspectorTarget) -> Unit,
    onDismiss: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val subagents = remember(
        ui.selectedHostId,
        ui.selectedAgentId,
        ui.isNewSessionMode,
        ui.agentStage?.insights?.subagents,
        ui.hostDetail,
        ui.hostDetailsByHostId,
    ) {
        resolveSessionSubagents(ui)
    }
    val avatars = remember(subagents) {
        assignOrbitSubagentAvatars(subagents.map { it.childAgentId ?: it.providerSubagentId ?: it.id })
    }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = colors.groupedCanvas,
        contentColor = colors.fgPrimary,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .fillMaxHeight(0.90f)
                .navigationBarsPadding()
                .padding(horizontal = OrbitSpacing.lg),
            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = stringResource(R.string.wave1_shell_menu_subagents),
                    style = typography.title,
                    color = colors.fgPrimary,
                    modifier = Modifier.weight(1f),
                )
                OrbitFloatingHeaderIconButton(
                    onClick = onDismiss,
                    contentDescription = stringResource(R.string.nav_close),
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.X,
                        contentDescription = null,
                        tint = colors.fgSecondary,
                        size = 16.dp,
                    )
                }
            }
            if (subagents.isEmpty()) {
                OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.xl)) {
                    Text(
                        text = stringResource(R.string.wave1_shell_subagents_empty),
                        style = typography.subhead,
                        color = colors.fgMuted,
                    )
                }
            } else {
                LazyColumn(
                    modifier = Modifier.weight(1f),
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                    contentPadding = PaddingValues(bottom = OrbitSpacing.lg),
                ) {
                    itemsIndexed(
                        subagents,
                        key = { idx, sub -> "sub:${sub.hostId}:${sub.id}:$idx" },
                    ) { _, sub ->
                        val seed = sub.childAgentId ?: sub.providerSubagentId ?: sub.id
                        val dotColor = when {
                            sub.isAwaitingPermission -> colors.warning
                            sub.status == FfiToolStatus.RUNNING -> colors.directAdded
                            sub.status == FfiToolStatus.FAILED || sub.status == FfiToolStatus.DENIED -> colors.dangerRemoved
                            else -> colors.fgMuted
                        }
                        val canInspect = !sub.childAgentId.isNullOrBlank() || !sub.providerSubagentId.isNullOrBlank()
                        OrbitGroupedInsetCard(contentPadding = PaddingValues(0.dp)) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = OrbitSpacing.touchTarget)
                                    .clickable(
                                        enabled = canInspect && sub.hostId.isNotBlank(),
                                        role = Role.Button,
                                    ) {
                                        onInspectSubagent(
                                            SubagentInspectorTarget(
                                                hostId = sub.hostId,
                                                parentHostId = sub.parentHostId,
                                                parentAgentId = sub.parentAgentId,
                                                childAgentId = sub.childAgentId,
                                                providerSubagentId = sub.providerSubagentId,
                                                title = sub.role.ifBlank { seed },
                                                fallbackPrompt = sub.promptPreview.takeIf { it.isNotBlank() },
                                                avatarSlug = sub.avatarSlug,
                                            ),
                                        )
                                    }
                                    .padding(OrbitSpacing.md),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                            ) {
                                OrbitSubagentAvatar(
                                    seed = seed,
                                    size = 28.dp,
                                    assetOverride = orbitSubagentAvatarForSlug(sub.avatarSlug) ?: avatars[seed],
                                    statusDotColor = dotColor,
                                )
                                Column(
                                    modifier = Modifier.weight(1f),
                                    verticalArrangement = Arrangement.spacedBy(2.dp),
                                ) {
                                    Text(
                                        text = sub.role.ifBlank { seed },
                                        style = typography.subheadSemiBold,
                                        color = colors.fgPrimary,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                    if (sub.promptPreview.isNotBlank()) {
                                        Text(
                                            text = sub.promptPreview.trim(),
                                            style = typography.meta,
                                            color = colors.fgMuted,
                                            maxLines = 2,
                                            overflow = TextOverflow.Ellipsis,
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

@Composable
private fun ExternalDeepLinkConfirmationDialog(
    pending: PendingDeepLinkConfirmation,
    onConfirm: () -> Unit,
    onDismiss: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val isSyncTakeover = pending.kind == PendingDeepLinkKind.IMPORT_CLOUD_SYNC_DEVICE_LINK
    AlertDialog(
        onDismissRequest = onDismiss,
        containerColor = colors.surfaceOverlay,
        titleContentColor = colors.fgPrimary,
        textContentColor = colors.fgSecondary,
        title = {
            Text(
                text = stringResource(
                    if (isSyncTakeover) R.string.deeplink_confirm_sync_title
                    else R.string.deeplink_confirm_pair_title,
                ),
                style = typography.title,
            )
        },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                Text(
                    text = stringResource(
                        if (isSyncTakeover) R.string.deeplink_confirm_sync_body
                        else R.string.deeplink_confirm_pair_body,
                        pending.endpointSummary,
                    ),
                    style = typography.subhead,
                    color = colors.fgSecondary,
                )
                Text(
                    text = pending.endpointSummary,
                    style = typography.code,
                    color = colors.fgPrimary,
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(8.dp))
                        .background(colors.subtleFill, RoundedCornerShape(8.dp))
                        .padding(horizontal = OrbitSpacing.sm, vertical = OrbitSpacing.xs),
                )
            }
        },
        confirmButton = {
            TextButton(onClick = onConfirm) {
                Text(
                    text = stringResource(
                        if (isSyncTakeover) R.string.deeplink_confirm_sync_action
                        else R.string.nav_pair_host,
                    ),
                    color = if (isSyncTakeover) colors.dangerRemoved else colors.primary,
                    style = typography.subheadSemiBold,
                )
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text(
                    text = stringResource(R.string.nav_cancel),
                    color = colors.fgSecondary,
                    style = typography.subheadMedium,
                )
            }
        },
    )
}

@Composable
private fun ForkConversationDialog(
    sourceTitle: String,
    onConfirm: (worktree: Boolean, branch: String?, title: String?) -> Unit,
    onDismiss: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    var useWorktree by remember { mutableStateOf(false) }
    var branchDraft by remember { mutableStateOf("") }
    var titleDraft by remember {
        mutableStateOf(if (sourceTitle.isNotBlank()) "$sourceTitle (Fork)" else "")
    }

    AlertDialog(
        onDismissRequest = onDismiss,
        containerColor = colors.surfaceOverlay,
        titleContentColor = colors.fgPrimary,
        textContentColor = colors.fgSecondary,
        title = { Text(stringResource(R.string.nav_fork_conversation), style = typography.title) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md)) {
                Text(
                    text = "Branch this session to explore an alternative direction without losing current history.",
                    style = typography.subhead,
                    color = colors.fgSecondary,
                )
                OutlinedTextField(
                    value = titleDraft,
                    onValueChange = { titleDraft = it },
                    singleLine = true,
                    label = { Text(text = "Title (optional)", style = typography.metaMedium) },
                    textStyle = typography.subhead.copy(color = colors.fgPrimary),
                    modifier = Modifier.fillMaxWidth(),
                )
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = OrbitSpacing.touchTarget)
                        .clip(RoundedCornerShape(OrbitSpacing.sm))
                        .toggleable(
                            value = useWorktree,
                            role = Role.Switch,
                            onValueChange = { useWorktree = it },
                        )
                        .padding(horizontal = OrbitSpacing.xs, vertical = OrbitSpacing.xs),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                ) {
                    Text(
                        text = stringResource(R.string.wave1_shell_sidebar_create_ws_worktree),
                        style = typography.subhead,
                        color = colors.fgPrimary,
                        modifier = Modifier.weight(1f),
                    )
                    Switch(
                        checked = useWorktree,
                        onCheckedChange = null,
                        colors = SwitchDefaults.colors(
                            checkedThumbColor = colors.onPrimary,
                            checkedTrackColor = colors.directAdded,
                        ),
                    )
                }
                if (useWorktree) {
                    OutlinedTextField(
                        value = branchDraft,
                        onValueChange = { branchDraft = it },
                        singleLine = true,
                        label = {
                            Text(
                                text = stringResource(R.string.wave1_shell_sidebar_create_ws_branch_hint),
                                style = typography.metaMedium,
                            )
                        },
                        placeholder = {
                            Text(
                                text = "Auto-generated branch",
                                style = typography.code,
                                color = colors.fgTertiary,
                            )
                        },
                        textStyle = typography.code.copy(color = colors.fgPrimary),
                        modifier = Modifier.fillMaxWidth(),
                    )
                }
            }
        },
        confirmButton = {
            TextButton(
                onClick = {
                    onConfirm(
                        useWorktree,
                        branchDraft.trim().ifEmpty { null },
                        titleDraft.trim().ifEmpty { null },
                    )
                },
            ) {
                Text("Fork", color = colors.primary, style = typography.subheadSemiBold)
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text(stringResource(R.string.nav_cancel), color = colors.fgSecondary, style = typography.subheadMedium)
            }
        },
    )
}

private fun resolveHeaderGitBranch(
    gitReviewBranch: String?,
    discoveredProjects: List<uniffi.orbit_ffi_uniffi.FfiDiscoveredProject>?,
    workspaces: List<uniffi.orbit_ffi_uniffi.FfiWorkspaceSummary>?,
    activeCwd: String,
): String? {
    gitReviewBranch?.takeIf { it.isNotBlank() }?.let { return it.trim() }
    discoveredProjects
        ?.firstOrNull { OrbitFormatters.pathsEquivalent(it.path, activeCwd) }
        ?.gitBranch?.takeIf { it.isNotBlank() }
        ?.let { return it.trim() }
    workspaces
        ?.firstOrNull { OrbitFormatters.pathsEquivalent(it.cwd, activeCwd) }
        ?.gitBranch?.takeIf { it.isNotBlank() }
        ?.let { return it.trim() }
    return null
}

private fun headerHostStatusColor(
    state: FfiConnectionState,
    colors: OrbitColors,
): Color = when (state) {
    FfiConnectionState.ONLINE_DIRECT -> colors.directAdded
    FfiConnectionState.ONLINE_RELAY -> colors.relay
    FfiConnectionState.CONNECTING_DIRECT, FfiConnectionState.CONNECTING_RELAY -> colors.warning
    FfiConnectionState.DISCONNECTED -> colors.dangerRemoved
}

/**
 * Renders a two-segment subtitle (`host / project`, `host · branch`, `repo · branch`, or
 * `host · Select folder`) giving the trailing segment high shrink priority so `/ project`
 * and `· branch` stay legible on narrow widths while the leading segment uses `MiddleEllipsis`.
 */
@Composable
private fun OrbitSegmentedSubtitleText(
    leadingText: String,
    separator: String,
    trailingText: String,
    textColor: Color,
    separatorColor: Color,
    modifier: Modifier = Modifier,
) {
    val typography = OrbitTheme.typography
    Layout(
        modifier = modifier,
        content = {
            Text(
                text = leadingText,
                style = typography.meta,
                color = textColor,
                maxLines = 1,
                overflow = TextOverflow.MiddleEllipsis,
            )
            Text(
                text = " $separator ",
                style = typography.meta,
                color = separatorColor,
                maxLines = 1,
                modifier = Modifier.clearAndSetSemantics {},
            )
            Text(
                text = trailingText,
                style = typography.meta,
                color = textColor,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        },
    ) { measurables, constraints ->
        val leadingMeasurable = measurables.getOrNull(0)
        val separatorMeasurable = measurables.getOrNull(1)
        val trailingMeasurable = measurables.getOrNull(2)
        if (leadingMeasurable == null || separatorMeasurable == null || trailingMeasurable == null) {
            return@Layout layout(constraints.minWidth, constraints.minHeight) {}
        }
        val looseHeight = constraints.copy(minWidth = 0, minHeight = 0)
        val separatorPlaceable = separatorMeasurable.measure(looseHeight)
        val leadingPlaceable: Placeable
        val trailingPlaceable: Placeable

        if (!constraints.hasBoundedWidth) {
            leadingPlaceable = leadingMeasurable.measure(looseHeight)
            trailingPlaceable = trailingMeasurable.measure(looseHeight)
        } else {
            val available = (constraints.maxWidth - separatorPlaceable.width).coerceAtLeast(0)
            val intrinsicHeight = constraints.maxHeight
            val leadingNatural = leadingMeasurable.maxIntrinsicWidth(intrinsicHeight)
            val trailingNatural = trailingMeasurable.maxIntrinsicWidth(intrinsicHeight)
            val trailingPriorityBudget = (available * 0.65f).toInt()
            val leadingBudget = (available - trailingPriorityBudget).coerceAtLeast(0)

            when {
                leadingNatural + trailingNatural <= available -> {
                    trailingPlaceable = trailingMeasurable.measure(
                        looseHeight.copy(maxWidth = available),
                    )
                    leadingPlaceable = leadingMeasurable.measure(
                        looseHeight.copy(maxWidth = (available - trailingPlaceable.width).coerceAtLeast(0)),
                    )
                }
                trailingNatural <= trailingPriorityBudget -> {
                    trailingPlaceable = trailingMeasurable.measure(
                        looseHeight.copy(maxWidth = trailingPriorityBudget.coerceAtMost(available)),
                    )
                    leadingPlaceable = leadingMeasurable.measure(
                        looseHeight.copy(maxWidth = (available - trailingPlaceable.width).coerceAtLeast(0)),
                    )
                }
                leadingNatural <= leadingBudget -> {
                    leadingPlaceable = leadingMeasurable.measure(
                        looseHeight.copy(maxWidth = leadingBudget.coerceAtMost(available)),
                    )
                    trailingPlaceable = trailingMeasurable.measure(
                        looseHeight.copy(maxWidth = (available - leadingPlaceable.width).coerceAtLeast(0)),
                    )
                }
                else -> {
                    trailingPlaceable = trailingMeasurable.measure(
                        looseHeight.copy(maxWidth = trailingPriorityBudget.coerceAtMost(available)),
                    )
                    leadingPlaceable = leadingMeasurable.measure(
                        looseHeight.copy(maxWidth = (available - trailingPlaceable.width).coerceAtLeast(0)),
                    )
                }
            }
        }

        val totalWidth = (leadingPlaceable.width + separatorPlaceable.width + trailingPlaceable.width)
            .coerceIn(constraints.minWidth, constraints.maxWidth)
        val totalHeight = maxOf(leadingPlaceable.height, separatorPlaceable.height, trailingPlaceable.height)
            .coerceIn(constraints.minHeight, constraints.maxHeight)

        layout(totalWidth, totalHeight) {
            leadingPlaceable.placeRelative(
                x = 0,
                y = (totalHeight - leadingPlaceable.height) / 2,
            )
            separatorPlaceable.placeRelative(
                x = leadingPlaceable.width,
                y = (totalHeight - separatorPlaceable.height) / 2,
            )
            trailingPlaceable.placeRelative(
                x = leadingPlaceable.width + separatorPlaceable.width,
                y = (totalHeight - trailingPlaceable.height) / 2,
            )
        }
    }
}

@Composable
private fun WorkspaceEnvironmentMenuItems(
    host: FfiHostCard?,
    compactHostLabel: String,
    isConnectionHealthy: Boolean,
    activeCwd: String,
    isCwdUnset: Boolean,
    resolvedBranch: String,
    activeWorkspaceId: String?,
    isInlineDiffOpen: Boolean,
    ui: OrbitUiState,
    onDismissMenu: () -> Unit,
    onOpenDirectoryBrowser: () -> Unit,
    onCopyPath: (String) -> Unit,
    onFiles: () -> Unit,
    onToggleDiff: () -> Unit,
    onOpenFullDiff: () -> Unit,
    onOpenTerminal: () -> Unit,
    onOpenWorkspaceBoard: () -> Unit,
    onOpenDevScripts: () -> Unit,
    onOpenWorktreeHandoff: () -> Unit,
) {
    val colors = OrbitTheme.colors

    // Deferred menu-only telemetry & stats (computed strictly when dropdown is expanded; A04-08 / A05-09).
    if (host != null && compactHostLabel.isNotBlank()) {
        val routeLabel = when (host.connectionState) {
            FfiConnectionState.CONNECTING_DIRECT,
            FfiConnectionState.CONNECTING_RELAY -> stringResource(R.string.wave1_shell_sidebar_fleet_connecting)
            FfiConnectionState.DISCONNECTED -> stringResource(R.string.wave1_shell_sidebar_fleet_offline)
            else -> OrbitFormatters.topBarConnectionLabel(host.connectionState, host.viaSshTunnel)
        }
        val ping = host.lastPingMs
        val routeSummary = if (isConnectionHealthy && ping != null) {
            "$routeLabel · $ping ms"
        } else {
            routeLabel
        }
        val telemetrySubtitle = when {
            !isCwdUnset && resolvedBranch.isNotBlank() -> "$resolvedBranch · $activeCwd"
            !isCwdUnset -> activeCwd
            resolvedBranch.isNotBlank() -> resolvedBranch
            else -> null
        }
        OrbitMenuTelemetryHeader(
            title = compactHostLabel,
            subtitle = telemetrySubtitle,
            statusDotColor = headerHostStatusColor(host.connectionState, colors),
            trailingMeta = routeSummary,
        )
        OrbitMenuDivider()
    }

    val diffFiles = ui.gitReview?.diffFiles?.takeIf { it.isNotEmpty() }
        ?: ui.agentStage?.sessionTurnDiffs.orEmpty()
    val diffStats = remember(diffFiles) {
        Triple(
            diffFiles.size,
            diffFiles.sumOf { it.additions.toInt() },
            diffFiles.sumOf { it.deletions.toInt() },
        )
    }
    val (diffFileCount, diffAdd, diffDel) = diffStats
    val diffSubtitle = when {
        diffFileCount == 0 -> null
        diffAdd > 0 || diffDel > 0 -> {
            val base = if (diffFileCount == 1) {
                stringResource(R.string.wave1_shell_files_count_one)
            } else {
                stringResource(R.string.wave1_shell_files_count_many, diffFileCount)
            }
            "$base · +$diffAdd -$diffDel"
        }
        diffFileCount == 1 -> stringResource(R.string.wave1_shell_files_count_one)
        else -> stringResource(R.string.wave1_shell_files_count_many, diffFileCount)
    }
    val terminalCount = ui.hostDetail?.terminals?.size ?: 0
    val terminalSubtitle = if (terminalCount > 0) {
        stringResource(R.string.wave1_shell_active_count, terminalCount)
    } else {
        null
    }
    val runningScriptsCount = remember(ui.hostDetail?.workspaceScripts, activeWorkspaceId) {
        if (activeWorkspaceId == null) 0
        else ui.hostDetail?.workspaceScripts?.get(activeWorkspaceId)
            ?.count { it.status == FfiWorkspaceScriptStatus.RUNNING }
            ?: 0
    }
    val scriptsSubtitle = if (runningScriptsCount > 0) {
        stringResource(R.string.wave1_shell_active_count, runningScriptsCount)
    } else {
        null
    }

    OrbitMenuActionRow(
        title = stringResource(R.string.nav_open_folder),
        lucideIconRes = OrbitLucideIcons.FolderOpen,
        onClick = {
            onDismissMenu()
            onOpenDirectoryBrowser()
        },
    )
    if (!isCwdUnset) {
        OrbitMenuActionRow(
            title = stringResource(R.string.nav_copy_path),
            lucideIconRes = OrbitLucideIcons.Copy,
            onClick = {
                onDismissMenu()
                onCopyPath(activeCwd)
            },
        )
    }
    OrbitMenuDivider()
    OrbitMenuSectionHeader(title = stringResource(R.string.wave1_shell_menu_workspace_tools))
    OrbitMenuActionRow(
        title = stringResource(R.string.nav_files),
        lucideIconRes = OrbitLucideIcons.FolderTree,
        onClick = {
            onDismissMenu()
            onFiles()
        },
    )
    OrbitMenuActionRow(
        title = stringResource(
            if (isInlineDiffOpen) R.string.nav_hide_diff_review
            else R.string.nav_diff_review,
        ),
        lucideIconRes = OrbitLucideIcons.FileDiff,
        subtitle = diffSubtitle,
        onClick = {
            onDismissMenu()
            onToggleDiff()
        },
    )
    if (isInlineDiffOpen) {
        OrbitMenuActionRow(
            title = stringResource(R.string.nav_full_diff),
            lucideIconRes = OrbitLucideIcons.Maximize2,
            onClick = {
                onDismissMenu()
                onOpenFullDiff()
            },
        )
    }
    OrbitMenuActionRow(
        title = stringResource(R.string.nav_terminal),
        lucideIconRes = OrbitLucideIcons.SquareTerminal,
        subtitle = terminalSubtitle,
        onClick = {
            onDismissMenu()
            onOpenTerminal()
        },
    )
    if (activeWorkspaceId != null) {
        OrbitMenuActionRow(
            title = stringResource(R.string.nav_workspace_board),
            lucideIconRes = OrbitLucideIcons.Layers,
            onClick = {
                onDismissMenu()
                onOpenWorkspaceBoard()
            },
        )
        OrbitMenuActionRow(
            title = stringResource(R.string.wave1_shell_menu_dev_scripts),
            lucideIconRes = OrbitLucideIcons.Play,
            subtitle = scriptsSubtitle,
            onClick = {
                onDismissMenu()
                onOpenDevScripts()
            },
        )
        OrbitMenuActionRow(
            title = stringResource(R.string.wave1_shell_menu_worktree_handoff),
            lucideIconRes = OrbitLucideIcons.ArrowLeftRight,
            onClick = {
                onDismissMenu()
                onOpenWorktreeHandoff()
            },
        )
    }
}

@Composable
private fun OrbitStageTopBar(
    ui: OrbitUiState,
    compactHostLabels: Map<String, String>,
    isWideViewport: Boolean,
    isBookDualPane: Boolean,
    isWideScreen: Boolean,
    isInlineDiffOpen: Boolean,
    isBriefingRailVisible: Boolean,
    isRefreshingContextOccupancy: Boolean,
    compactingContextScope: Pair<String, String>?,
    onRefreshContextOccupancy: () -> Unit,
    onOpenContextOccupancy: () -> Unit,
    onTriggerOverviewOrBriefing: (isPersonalAgent: Boolean) -> Unit,
    onNavigateToParent: (hostId: String, agentId: String) -> Unit,
    onReconnectHost: (hostId: String) -> Unit,
    onOpenDrawer: () -> Unit,
    onTogglePermanentDrawer: () -> Unit,
    onOpenDirectoryBrowser: () -> Unit,
    onCopyPath: (String) -> Unit,
    onOpenPairSheet: () -> Unit,
    onToggleDiff: () -> Unit,
    onFiles: () -> Unit,
    onOpenFullDiff: () -> Unit,
    onOpenTerminal: () -> Unit,
    onOpenSideQuestion: () -> Unit,
    onOpenWorkspaceBoard: () -> Unit,
    onOpenSubagents: () -> Unit,
    onOpenWorktreeHandoff: () -> Unit,
    onOpenDevScripts: () -> Unit,
    onCompactContext: (hostId: String, agentId: String) -> Unit,
    onOpenForkDialog: () -> Unit,
    onOpenSearch: () -> Unit,
    onOpenRenameDialog: (hostId: String, agentId: String, currentTitle: String) -> Unit,
    onToggleBriefingRail: () -> Unit,
    onDetachSubagent: (hostId: String, agentId: String) -> Unit,
    onTogglePin: (hostId: String, agentId: String) -> Unit,
    onCopyTranscript: () -> Unit,
    onExportTranscript: () -> Unit,
    onArchiveSession: (hostId: String, agentId: String, parentHostId: String?, parentAgentId: String?) -> Unit,
    onOpenSettings: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val focusManager = LocalFocusManager.current
    val keyboardController = LocalSoftwareKeyboardController.current

    val hasHosts = ui.hosts.isNotEmpty()
    val host = if (hasHosts) ui.selectedHost else null
    val compactHostLabel = if (host != null) {
        compactHostLabels[host.hostId] ?: formatCompactHostCardLabel(host, ui.hosts)
    } else {
        ""
    }
    val activeAgent = if (host != null && !ui.isNewSessionMode) ui.activeAgent else null
    val activeWorkspaceId = ui.activeWorkspaceId
    val workspaces = ui.hostDetail?.workspaces
    val activeWorkspace = remember(workspaces, activeWorkspaceId) {
        workspaces?.firstOrNull { it.workspaceId == activeWorkspaceId }
    }
    val parentAgentId = activeAgent?.parentAgentId?.trim()?.takeIf { it.isNotEmpty() }
    val parentHostId = if (parentAgentId != null) {
        activeAgent?.parentHostId?.trim()?.takeIf { it.isNotEmpty() } ?: ui.selectedHostId
    } else {
        null
    }
    val parentAgents = if (parentAgentId != null) ui.detailForHost(parentHostId)?.agents else null
    val fallbackParentLabel = if (parentAgentId != null) stringResource(R.string.stage_lineage_parent) else ""
    val parentAgentTitle = remember(parentAgentId, parentAgents, fallbackParentLabel) {
        if (parentAgentId == null) null
        else parentAgents?.firstOrNull { it.agentId == parentAgentId }
            ?.title?.trim()?.takeIf { it.isNotEmpty() }
            ?: fallbackParentLabel
    }

    val isConnectionHealthy = host != null && (
        host.connectionState == FfiConnectionState.ONLINE_DIRECT ||
            host.connectionState == FfiConnectionState.ONLINE_RELAY
        )
    val isConnecting = host != null && (
        host.connectionState == FfiConnectionState.CONNECTING_DIRECT ||
            host.connectionState == FfiConnectionState.CONNECTING_RELAY
        )
    val isWorktree = activeAgent?.worktreeBranch?.isNotBlank() == true || activeWorkspace?.isWorktree == true
    val gitReviewBranch = ui.gitReview?.branch
    val discoveredProjects = ui.hostDetail?.discoveredProjects
    val resolvedBranch = remember(
        activeAgent?.worktreeBranch,
        activeWorkspace?.gitBranch,
        gitReviewBranch,
        discoveredProjects,
        workspaces,
        ui.activeCwd,
    ) {
        activeAgent?.worktreeBranch?.takeIf { it.isNotBlank() }
            ?: activeWorkspace?.gitBranch?.takeIf { it.isNotBlank() }
            ?: resolveHeaderGitBranch(
                gitReviewBranch = gitReviewBranch,
                discoveredProjects = discoveredProjects,
                workspaces = workspaces,
                activeCwd = ui.activeCwd,
            ).orEmpty()
    }

    val headerModel = remember(
        hasHosts,
        activeAgent?.agentId,
        activeAgent?.title,
        activeAgent?.isPersonalRouter,
        parentAgentTitle,
        ui.activeCwd,
        compactHostLabel,
        ui.hosts.size,
        isConnectionHealthy,
        isConnecting,
        ui.isNetworkOffline,
        resolvedBranch,
        isWorktree,
    ) {
        resolveOrbitHeaderDisplayModel(
            OrbitHeaderDisplayInput(
                hasPairedHosts = hasHosts,
                isShowingGlobalOverview = false,
                isShowingPaSetup = false,
                isPersonalAgentSession = activeAgent?.isPersonalRouter == true,
                isDraft = hasHosts && activeAgent == null,
                isNetworkOffline = ui.isNetworkOffline,
                agentTitle = activeAgent?.title.orEmpty(),
                parentAgentTitle = parentAgentTitle,
                activeCwd = ui.activeCwd,
                hostName = compactHostLabel,
                hostCount = ui.hosts.size,
                isConnectionHealthy = isConnectionHealthy,
                isConnecting = isConnecting,
                gitBranch = resolvedBranch,
                isWorktree = isWorktree,
            ),
        )
    }

    val subtitleParts = remember(headerModel) {
        resolveOrbitHeaderSubtitleParts(headerModel)
    }

    val primaryTitle = when (headerModel.titleKind) {
        OrbitHeaderTitleKind.ORBIT -> stringResource(R.string.app_name)
        OrbitHeaderTitleKind.OVERVIEW -> stringResource(R.string.nav_overview)
        OrbitHeaderTitleKind.PERSONAL_AGENT -> stringResource(R.string.header_personal_agent)
        OrbitHeaderTitleKind.NEW_CONVERSATION -> stringResource(R.string.nav_new_session)
        OrbitHeaderTitleKind.TEXT -> headerModel.titleText
    }

    val selectFolderLabel = stringResource(R.string.header_select_folder)
    val subtitleText = when (headerModel.subtitleKind) {
        OrbitHeaderSubtitleKind.NONE -> ""
        OrbitHeaderSubtitleKind.HOSTS_COUNT -> stringResource(R.string.header_hosts_count, ui.hosts.size)
        OrbitHeaderSubtitleKind.NETWORK_OFFLINE -> stringResource(R.string.header_no_internet)
        OrbitHeaderSubtitleKind.CONNECTING -> stringResource(R.string.header_reconnecting)
        OrbitHeaderSubtitleKind.OFFLINE -> stringResource(R.string.header_offline_tap_reconnect)
        OrbitHeaderSubtitleKind.SUBAGENT_PARENT -> stringResource(
            R.string.header_subagent_parent,
            headerModel.subtitlePrimary.ifBlank { stringResource(R.string.stage_lineage_parent) },
        )
        OrbitHeaderSubtitleKind.WORKTREE_BRANCH -> headerModel.subtitlePrimary
        OrbitHeaderSubtitleKind.HOST_WORKTREE -> "${headerModel.subtitlePrimary} · ${headerModel.subtitleSecondary}"
        OrbitHeaderSubtitleKind.HOST_REPO -> "${headerModel.subtitlePrimary} / ${headerModel.subtitleSecondary}"
        OrbitHeaderSubtitleKind.REPO_BRANCH -> "${headerModel.subtitlePrimary} · ${headerModel.subtitleSecondary}"
        OrbitHeaderSubtitleKind.REPO -> headerModel.subtitlePrimary
        OrbitHeaderSubtitleKind.HOST_SELECT_PROJECT -> "${headerModel.subtitlePrimary} · $selectFolderLabel"
        OrbitHeaderSubtitleKind.SELECT_PROJECT -> selectFolderLabel
    }

    val sessionSubagents = remember(
        headerModel.mode,
        ui.selectedHostId,
        ui.selectedAgentId,
        ui.isNewSessionMode,
        ui.agentStage?.insights?.subagents,
        ui.hostDetail,
        ui.hostDetailsByHostId,
    ) {
        if (headerModel.mode == OrbitHeaderMode.ACTIVE_SESSION) {
            resolveSessionSubagents(ui)
        } else {
            emptyList()
        }
    }

    val overviewDotColor = remember(
        headerModel.mode,
        ui.personalAgentNeedsYouCount,
        ui.personalAgentRunningCount,
        sessionSubagents,
        ui.agentStage?.insights?.backgroundTasks,
        ui.hostDetail?.conditionalTimers,
        ui.hostDetail?.goalRuns,
        activeAgent?.agentId,
        colors,
    ) {
        when (headerModel.mode) {
            OrbitHeaderMode.PERSONAL_AGENT -> {
                when {
                    ui.personalAgentNeedsYouCount > 0u -> colors.warning
                    ui.personalAgentRunningCount > 0u -> colors.directAdded
                    else -> null
                }
            }
            OrbitHeaderMode.ACTIVE_SESSION -> {
                val aid = activeAgent?.agentId.orEmpty()
                val hasSubApproval = sessionSubagents.any { it.isAwaitingPermission }
                val hasRunningSub = sessionSubagents.any { it.status == FfiToolStatus.RUNNING }
                val hasRunningBg = ui.agentStage?.insights?.backgroundTasks.orEmpty().any {
                    it.status == FfiSessionBackgroundTaskStatus.RUNNING
                }
                val hasArmedTimer = aid.isNotBlank() && ui.hostDetail?.conditionalTimers.orEmpty().any {
                    it.agentId == aid && it.state == FfiConditionalTimerState.ARMED
                }
                val hasActiveGoal = aid.isNotBlank() && ui.hostDetail?.goalRuns.orEmpty().any {
                    it.agentId == aid && (it.status == FfiGoalStatus.RUNNING || it.status == FfiGoalStatus.VERIFYING)
                }
                when {
                    hasSubApproval -> colors.warning
                    hasRunningSub || hasRunningBg -> colors.directAdded
                    hasArmedTimer || hasActiveGoal -> colors.info
                    else -> null
                }
            }
            else -> null
        }
    }

    var titleMenuExpanded by remember { mutableStateOf(false) }
    var moreMenuExpanded by remember { mutableStateOf(false) }
    LaunchedEffect(headerModel.titleAction) {
        if (headerModel.titleAction != OrbitHeaderTitleAction.WORKSPACE_MENU) {
            titleMenuExpanded = false
        }
    }
    // Never keep stale header popups open across host/session/draft scope switches (`A05-08`).
    LaunchedEffect(ui.selectedHostId, activeAgent?.agentId, ui.isNewSessionMode) {
        titleMenuExpanded = false
        moreMenuExpanded = false
    }
    // On-demand Context Occupancy refresh solely when the user opens the `•••` menu (`Parity-6`).
    val latestRefreshOccupancy = rememberUpdatedState(onRefreshContextOccupancy)
    LaunchedEffect(moreMenuExpanded, host?.hostId, activeAgent?.agentId, activeAgent?.isPersonalRouter) {
        if (moreMenuExpanded && host != null && activeAgent != null && !activeAgent.isPersonalRouter) {
            latestRefreshOccupancy.value()
        }
    }

    // Floating transparent header bar aligned 0dp with sidebar top search row (`48dp + 6dp*2 = 60dp`).
    Row(
        modifier = modifier
            .fillMaxWidth()
            .padding(
                horizontal = OrbitSpacing.sm,
                vertical = OrbitChromeTokens.TopBarVerticalPadding,
            )
            .heightIn(min = OrbitChromeTokens.TopBarHeight),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
    ) {
        // 1. Leading Slot: `<` Back to Parent (focused subagent) OR floating circular Sidebar toggle
        if (headerModel.showsLeadingBack && parentHostId != null && parentAgentId != null) {
            OrbitFloatingHeaderIconButton(
                onClick = {
                    haptics.perform(OrbitHapticTier.SELECTION)
                    onNavigateToParent(parentHostId, parentAgentId)
                },
                contentDescription = stringResource(R.string.header_back_to_parent),
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.ChevronLeft,
                    contentDescription = null,
                    tint = colors.fgPrimary,
                    size = 19.dp,
                )
            }
        } else {
            val showCollapsedTint = isWideViewport && !isBookDualPane && ui.isPermanentDrawerCollapsed
            val showApprovalDot = ui.totalPendingApprovals > 0u &&
                (!isWideViewport || (!isBookDualPane && ui.isPermanentDrawerCollapsed))
            val drawerButtonDescription = if (!isWideViewport) {
                stringResource(R.string.nav_open_drawer)
            } else if (ui.isPermanentDrawerCollapsed) {
                stringResource(R.string.wave1_shell_topbar_expand_sidebar)
            } else {
                stringResource(R.string.wave1_shell_topbar_collapse_sidebar)
            }
            OrbitFloatingHeaderIconButton(
                onClick = {
                    haptics.perform(OrbitHapticTier.SELECTION)
                    if (!isWideViewport) onOpenDrawer() else onTogglePermanentDrawer()
                },
                contentDescription = drawerButtonDescription,
                badgeColor = if (showApprovalDot) colors.warning else null,
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.PanelLeft,
                    contentDescription = null,
                    tint = if (showCollapsedTint) colors.fgSecondary else colors.fgPrimary,
                    size = 18.dp,
                )
            }
        }

        // 2. Center Title + Silent-When-Healthy Segmented Subtitle (blank in Draft mode)
        Box(modifier = Modifier.weight(1f)) {
            if (headerModel.mode == OrbitHeaderMode.DRAFT) {
                // Intentionally blank: Draft Launchpad canvas owns project/host/mode selection.
            } else if (headerModel.titleAction == OrbitHeaderTitleAction.PAIR_HOST) {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = OrbitChromeTokens.TopBarHeight)
                        .clip(RoundedCornerShape(OrbitSpacing.sm))
                        .semantics(mergeDescendants = true) {}
                        .clickable(
                            role = Role.Button,
                            onClickLabel = stringResource(R.string.nav_pair_host),
                        ) {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            onOpenPairSheet()
                        }
                        .padding(horizontal = OrbitSpacing.xs, vertical = 4.dp),
                    verticalArrangement = Arrangement.Center,
                ) {
                    Text(
                        text = primaryTitle,
                        style = typography.subheadSemiBold,
                        color = colors.fgPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            } else {
                val isInteractiveTitle = headerModel.titleAction == OrbitHeaderTitleAction.WORKSPACE_MENU ||
                    (headerModel.titleAction == OrbitHeaderTitleAction.RECONNECT && host != null)
                val titleClickLabel = when (headerModel.titleAction) {
                    OrbitHeaderTitleAction.WORKSPACE_MENU ->
                        stringResource(R.string.wave1_shell_menu_workspace_tools)
                    OrbitHeaderTitleAction.RECONNECT -> if (host != null) {
                        stringResource(
                            R.string.wave1_shell_sidebar_reconnect_host,
                            compactHostLabel.ifBlank { host.hostId },
                        )
                    } else {
                        null
                    }
                    else -> null
                }
                val mergedTitleDescription = if (subtitleText.isNotBlank()) {
                    "$primaryTitle, $subtitleText"
                } else {
                    primaryTitle
                }
                val subtitleColor = when (headerModel.degradedTone) {
                    OrbitHeaderDegradedTone.NONE -> colors.fgTertiary
                    OrbitHeaderDegradedTone.CONNECTING -> colors.fgSecondary
                    OrbitHeaderDegradedTone.WARNING -> colors.warning
                    OrbitHeaderDegradedTone.DANGER -> colors.dangerRemoved
                }

                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = OrbitChromeTokens.TopBarHeight)
                        .clip(RoundedCornerShape(OrbitSpacing.sm))
                        .semantics(mergeDescendants = true) {
                            contentDescription = mergedTitleDescription
                            if (!isInteractiveTitle) {
                                heading()
                            }
                        }
                        .then(
                            if (isInteractiveTitle) {
                                Modifier.clickable(
                                    role = Role.Button,
                                    onClickLabel = titleClickLabel,
                                ) {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    when (headerModel.titleAction) {
                                        OrbitHeaderTitleAction.WORKSPACE_MENU -> {
                                            focusManager.clearFocus(force = false)
                                            keyboardController?.hide()
                                            titleMenuExpanded = true
                                        }
                                        OrbitHeaderTitleAction.RECONNECT -> host?.let { onReconnectHost(it.hostId) }
                                        else -> Unit
                                    }
                                }
                            } else {
                                Modifier
                            },
                        )
                        .padding(horizontal = OrbitSpacing.xs, vertical = 2.dp),
                    verticalArrangement = Arrangement.Center,
                ) {
                    Text(
                        text = primaryTitle,
                        style = typography.subheadSemiBold,
                        color = colors.fgPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    if (subtitleText.isNotBlank()) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(4.dp),
                        ) {
                            when (headerModel.degradedTone) {
                                OrbitHeaderDegradedTone.NONE -> {
                                    if (
                                        headerModel.subtitleKind == OrbitHeaderSubtitleKind.WORKTREE_BRANCH ||
                                        headerModel.subtitleKind == OrbitHeaderSubtitleKind.HOST_WORKTREE
                                    ) {
                                        OrbitLucideIcon(
                                            iconRes = OrbitLucideIcons.GitBranch,
                                            contentDescription = null,
                                            tint = colors.fgTertiary,
                                            size = 10.dp,
                                        )
                                    }
                                }
                                OrbitHeaderDegradedTone.CONNECTING -> {
                                    CircularProgressIndicator(
                                        modifier = Modifier.size(10.dp),
                                        strokeWidth = 1.5.dp,
                                        color = colors.fgSecondary,
                                    )
                                }
                                OrbitHeaderDegradedTone.WARNING -> {
                                    Box(
                                        modifier = Modifier
                                            .size(6.dp)
                                            .background(colors.warning, CircleShape),
                                    )
                                }
                                OrbitHeaderDegradedTone.DANGER -> {
                                    Box(
                                        modifier = Modifier
                                            .size(6.dp)
                                            .background(colors.dangerRemoved, CircleShape),
                                    )
                                }
                            }
                            if (headerModel.degradedTone == OrbitHeaderDegradedTone.NONE && subtitleParts.isSplit) {
                                val trailingLabel = if (subtitleParts.trailingIsSelectProject) {
                                    selectFolderLabel
                                } else {
                                    subtitleParts.trailingText
                                }
                                OrbitSegmentedSubtitleText(
                                    leadingText = subtitleParts.leadingText,
                                    separator = subtitleParts.separator,
                                    trailingText = trailingLabel,
                                    textColor = subtitleColor,
                                    separatorColor = colors.fgFaint,
                                    modifier = Modifier.weight(1f, fill = false),
                                )
                            } else {
                                Text(
                                    text = subtitleText,
                                    style = typography.meta,
                                    color = subtitleColor,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                    modifier = Modifier.weight(1f, fill = false),
                                )
                            }
                            if (headerModel.showsTitleChevron) {
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.ChevronDown,
                                    contentDescription = null,
                                    tint = colors.fgTertiary,
                                    size = 11.dp,
                                )
                            }
                        }
                    }
                }

                if (headerModel.titleAction == OrbitHeaderTitleAction.WORKSPACE_MENU) {
                    OrbitCompactDropdownMenu(
                        expanded = titleMenuExpanded,
                        onDismissRequest = { titleMenuExpanded = false },
                        width = 264.dp,
                        offset = DpOffset(0.dp, 4.dp),
                        maxHeight = 400.dp,
                    ) {
                        WorkspaceEnvironmentMenuItems(
                            host = host,
                            compactHostLabel = compactHostLabel,
                            isConnectionHealthy = isConnectionHealthy,
                            activeCwd = ui.activeCwd,
                            isCwdUnset = headerModel.isCwdUnset,
                            resolvedBranch = resolvedBranch,
                            activeWorkspaceId = activeWorkspaceId,
                            isInlineDiffOpen = isInlineDiffOpen,
                            ui = ui,
                            onDismissMenu = { titleMenuExpanded = false },
                            onOpenDirectoryBrowser = onOpenDirectoryBrowser,
                            onCopyPath = onCopyPath,
                            onFiles = onFiles,
                            onToggleDiff = onToggleDiff,
                            onOpenFullDiff = onOpenFullDiff,
                            onOpenTerminal = onOpenTerminal,
                            onOpenWorkspaceBoard = onOpenWorkspaceBoard,
                            onOpenDevScripts = onOpenDevScripts,
                            onOpenWorktreeHandoff = onOpenWorktreeHandoff,
                        )
                    }
                }
            }
        }

        // 3. Trailing Controls (Strict <= 2 floating circular buttons: [Overview/Briefing] + [•••])
        // Adjacent 48dp hit targets yield a crisp 8dp visual gap between their centered 40dp circles.
        if (host != null) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(0.dp),
            ) {
                if (headerModel.showsOverviewButton) {
                    val isPa = headerModel.mode == OrbitHeaderMode.PERSONAL_AGENT
                    val isHighlighted = isPa && isWideScreen && isBriefingRailVisible
                    val overviewDescription = if (isPa) {
                        stringResource(
                            if (isWideScreen && isBriefingRailVisible) R.string.wave1_shell_topbar_hide_briefing
                            else R.string.wave1_shell_topbar_show_briefing,
                        )
                    } else {
                        stringResource(R.string.header_session_overview)
                    }
                    OrbitFloatingHeaderIconButton(
                        onClick = {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            onTriggerOverviewOrBriefing(isPa)
                        },
                        contentDescription = overviewDescription,
                        active = isHighlighted,
                        badgeColor = if (!isHighlighted) overviewDotColor else null,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.LayoutList,
                            contentDescription = null,
                            tint = if (isHighlighted) colors.primary else colors.fgPrimary,
                            size = 18.dp,
                        )
                    }
                }

                Box {
                    OrbitFloatingHeaderIconButton(
                        onClick = {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            focusManager.clearFocus(force = false)
                            keyboardController?.hide()
                            moreMenuExpanded = true
                        },
                        contentDescription = stringResource(R.string.nav_more_actions),
                        active = moreMenuExpanded,
                        badgeColor = null, // STRICTLY NO badge dot on ••• for context occupancy (Parity-6).
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.Ellipsis,
                            contentDescription = null,
                            tint = colors.fgPrimary,
                            size = 18.dp,
                        )
                    }

                    // Pure Conversation Actions (active) OR Workspace Tools (draft)
                    OrbitCompactDropdownMenu(
                        expanded = moreMenuExpanded,
                        onDismissRequest = { moreMenuExpanded = false },
                        width = 264.dp,
                        offset = DpOffset(0.dp, 4.dp),
                        maxHeight = 420.dp,
                    ) {
                        if (isWideScreen && activeAgent?.isPersonalRouter != true) {
                            OrbitMenuActionRow(
                                title = stringResource(
                                    if (isBriefingRailVisible) R.string.header_hide_briefing
                                    else R.string.header_show_briefing,
                                ),
                                lucideIconRes = OrbitLucideIcons.LayoutList,
                                onClick = {
                                    moreMenuExpanded = false
                                    onToggleBriefingRail()
                                },
                            )
                            OrbitMenuDivider()
                        }
                        if (activeAgent != null) {
                            val scopedHostId = host.hostId
                            val scopedOccupancy: FfiContextOccupancyBreakdown? = if (!activeAgent.isPersonalRouter) {
                                ui.contextOccupancy?.takeIf {
                                    it.agentId == activeAgent.agentId && it.contextWindowTokens > 0uL
                                }
                            } else {
                                null
                            }
                            if (!activeAgent.isPersonalRouter) {
                                OrbitMenuSectionHeader(
                                    title = stringResource(R.string.context_occupancy_sheet_title),
                                )
                                OrbitContextOccupancyMenuRow(
                                    occupancy = scopedOccupancy,
                                    isLoading = isRefreshingContextOccupancy && scopedOccupancy == null,
                                    onClick = {
                                        moreMenuExpanded = false
                                        onOpenContextOccupancy()
                                    },
                                )
                                OrbitMenuDivider()
                            }

                            val subagentCount = sessionSubagents.size
                            val subagentSubtitle = if (subagentCount > 0) subagentCount.toString() else null
                            val isPinned = remember(scopedHostId, activeAgent.agentId, ui.sidebarView) {
                                ui.isThreadPinned(scopedHostId, activeAgent.agentId)
                            }

                            OrbitMenuSectionHeader(
                                title = stringResource(R.string.wave1_shell_menu_conversation_actions),
                            )
                            OrbitMenuActionRow(
                                title = stringResource(R.string.header_find_in_chat),
                                lucideIconRes = OrbitLucideIcons.Search,
                                onClick = {
                                    moreMenuExpanded = false
                                    onOpenSearch()
                                },
                            )
                            if (!activeAgent.isPersonalRouter) {
                                OrbitMenuActionRow(
                                    title = stringResource(R.string.wave1_shell_menu_subagents),
                                    lucideIconRes = OrbitLucideIcons.Users,
                                    subtitle = subagentSubtitle,
                                    onClick = {
                                        moreMenuExpanded = false
                                        onOpenSubagents()
                                    },
                                )
                                OrbitMenuActionRow(
                                    title = stringResource(R.string.nav_side_question),
                                    lucideIconRes = OrbitLucideIcons.MessageCircleQuestion,
                                    onClick = {
                                        moreMenuExpanded = false
                                        onOpenSideQuestion()
                                    },
                                )
                                val isCompactingCurrent = compactingContextScope == (scopedHostId to activeAgent.agentId)
                                val occupancyLevel = scopedOccupancy?.level
                                val isCriticalOccupancy = occupancyLevel == FfiContextOccupancyLevel.CRITICAL
                                val isWarningOccupancy = occupancyLevel == FfiContextOccupancyLevel.WARNING
                                OrbitMenuActionRow(
                                    title = when {
                                        isCompactingCurrent -> stringResource(R.string.context_occupancy_compacting)
                                        isCriticalOccupancy -> stringResource(R.string.context_occupancy_compact_urgent_cta)
                                        else -> stringResource(R.string.wave1_shell_menu_compact_context)
                                    },
                                    lucideIconRes = OrbitLucideIcons.FoldVertical,
                                    isDestructive = isCriticalOccupancy && !isCompactingCurrent,
                                    enabled = !isCompactingCurrent,
                                    trailingBadge = when {
                                        isCompactingCurrent -> {
                                            {
                                                CircularProgressIndicator(
                                                    modifier = Modifier.size(13.dp),
                                                    strokeWidth = 1.6.dp,
                                                    color = colors.fgSecondary,
                                                )
                                            }
                                        }
                                        isWarningOccupancy -> {
                                            {
                                                OrbitLucideIcon(
                                                    iconRes = OrbitLucideIcons.TriangleAlert,
                                                    contentDescription = null,
                                                    tint = colors.warning,
                                                    size = 13.dp,
                                                )
                                            }
                                        }
                                        else -> null
                                    },
                                    onClick = {
                                        moreMenuExpanded = false
                                        onCompactContext(scopedHostId, activeAgent.agentId)
                                    },
                                )
                                OrbitMenuDivider()
                                OrbitMenuActionRow(
                                    title = stringResource(R.string.nav_fork_conversation),
                                    lucideIconRes = OrbitLucideIcons.GitFork,
                                    onClick = {
                                        moreMenuExpanded = false
                                        onOpenForkDialog()
                                    },
                                )
                            }
                            OrbitMenuActionRow(
                                title = stringResource(
                                    if (isPinned) R.string.wave1_shell_sidebar_unpin_conv
                                    else R.string.wave1_shell_sidebar_pin_conv,
                                ),
                                lucideIconRes = if (isPinned) OrbitLucideIcons.PinOff else OrbitLucideIcons.Pin,
                                onClick = {
                                    moreMenuExpanded = false
                                    onTogglePin(scopedHostId, activeAgent.agentId)
                                },
                            )
                            if (!activeAgent.isPersonalRouter) {
                                OrbitMenuActionRow(
                                    title = stringResource(R.string.header_rename_session),
                                    lucideIconRes = OrbitLucideIcons.Pencil,
                                    onClick = {
                                        moreMenuExpanded = false
                                        onOpenRenameDialog(scopedHostId, activeAgent.agentId, activeAgent.title)
                                    },
                                )
                            }
                            OrbitMenuDivider()
                            OrbitMenuActionRow(
                                title = stringResource(R.string.header_copy_transcript),
                                lucideIconRes = OrbitLucideIcons.Copy,
                                onClick = {
                                    moreMenuExpanded = false
                                    onCopyTranscript()
                                },
                            )
                            OrbitMenuActionRow(
                                title = stringResource(R.string.nav_export_transcript),
                                lucideIconRes = OrbitLucideIcons.Download,
                                onClick = {
                                    moreMenuExpanded = false
                                    onExportTranscript()
                                },
                            )
                            OrbitMenuDivider()
                            if (parentAgentId != null) {
                                OrbitMenuActionRow(
                                    title = stringResource(R.string.header_detach_subagent),
                                    lucideIconRes = OrbitLucideIcons.ArrowUpRight,
                                    onClick = {
                                        moreMenuExpanded = false
                                        onDetachSubagent(scopedHostId, activeAgent.agentId)
                                    },
                                )
                            }
                            OrbitMenuActionRow(
                                title = stringResource(R.string.nav_archive),
                                lucideIconRes = OrbitLucideIcons.Archive,
                                isDestructive = true,
                                onClick = {
                                    moreMenuExpanded = false
                                    onArchiveSession(scopedHostId, activeAgent.agentId, parentHostId, parentAgentId)
                                },
                            )
                        } else {
                            WorkspaceEnvironmentMenuItems(
                                host = host,
                                compactHostLabel = compactHostLabel,
                                isConnectionHealthy = isConnectionHealthy,
                                activeCwd = ui.activeCwd,
                                isCwdUnset = headerModel.isCwdUnset,
                                resolvedBranch = resolvedBranch,
                                activeWorkspaceId = activeWorkspaceId,
                                isInlineDiffOpen = isInlineDiffOpen,
                                ui = ui,
                                onDismissMenu = { moreMenuExpanded = false },
                                onOpenDirectoryBrowser = onOpenDirectoryBrowser,
                                onCopyPath = onCopyPath,
                                onFiles = onFiles,
                                onToggleDiff = onToggleDiff,
                                onOpenFullDiff = onOpenFullDiff,
                                onOpenTerminal = onOpenTerminal,
                                onOpenWorkspaceBoard = onOpenWorkspaceBoard,
                                onOpenDevScripts = onOpenDevScripts,
                                onOpenWorktreeHandoff = onOpenWorktreeHandoff,
                            )
                        }
                    }
                }
            }
        } else if (!isWideViewport || (!isBookDualPane && ui.isPermanentDrawerCollapsed)) {
            OrbitFloatingHeaderIconButton(
                onClick = {
                    haptics.perform(OrbitHapticTier.SELECTION)
                    onOpenSettings()
                },
                contentDescription = stringResource(R.string.nav_settings),
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.Settings,
                    contentDescription = null,
                    tint = colors.fgPrimary,
                    size = 18.dp,
                )
            }
        }
    }
}
