package dev.orbit.android.ui.shell

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedVisibility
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
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DrawerValue
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.ModalDrawerSheet
import androidx.compose.material3.ModalNavigationDrawer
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
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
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
import dev.orbit.android.ui.composer.ContextMentionSheet
import dev.orbit.android.ui.composer.ModelSelectorSheet
import dev.orbit.android.ui.sheets.ArchivedSessionEntry
import dev.orbit.android.ui.sheets.ArchivedSessionsSheet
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
import dev.orbit.android.ui.stage.StreamStageScreen
import dev.orbit.android.ui.stage.openExternalLink
import dev.orbit.android.ui.stage.openStageLink
import dev.orbit.android.ui.theme.OrbitCompactDropdownMenu
import dev.orbit.android.ui.theme.OrbitGroupedInsetCard
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitMenuActionRow
import dev.orbit.android.ui.theme.OrbitMenuDivider
import dev.orbit.android.ui.theme.OrbitMenuScrollContainer
import dev.orbit.android.ui.theme.OrbitMenuSectionHeader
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
import uniffi.orbit_ffi_uniffi.FfiConnectionState
import uniffi.orbit_ffi_uniffi.FfiToolStatus
import uniffi.orbit_ffi_uniffi.FfiWorkspaceScriptStatus

private val DEFAULT_PERMANENT_DRAWER_WIDTH = 260.dp
private const val MIN_PERMANENT_DRAWER_WIDTH_DP = 240f
private const val MAX_PERMANENT_DRAWER_WIDTH_DP = 360f
private val INLINE_DIFF_PANE_WIDTH = 360.dp
private val WIDE_BRIEFING_RAIL_WIDTH = 304.dp
private val TWO_PANE_BREAKPOINT = 700.dp
private val THREE_PANE_BREAKPOINT = 1024.dp
private val SIDE_BY_SIDE_DIFF_STAGE_THRESHOLD = 780.dp

private enum class ActiveModalSheet {
    NONE,
    FULL_DIFF,
    TERMINAL,
    MODEL_SELECTOR,
    CONTEXT_MENTION,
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
    val scope = rememberCoroutineScope()
    val haptics = rememberOrbitHaptics()
    val reducedMotion = rememberReducedMotionEnabled()
    val screenState = rememberSaveableStateHolder()
    val drawerState = rememberDrawerState(initialValue = DrawerValue.Closed)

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

    fun dismissModal(presentationId: Long) {
        if (presentationId == activePresentationId) {
            if (activeSheet == ActiveModalSheet.FULL_DIFF) {
                store.closeDiffInspector()
            }
            if (activeSheet == ActiveModalSheet.SETTINGS) {
                settingsInitialDestination = null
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

    val rootStageLinkHandler: (String) -> Unit = remember(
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
                    pendingFileLinkPath = path
                    pendingFileLinkStartLine = startLine
                    pendingFileLinkEndLine = endLine
                    fileLinkOpenNonce += 1
                    presentModal(ActiveModalSheet.FILES)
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

    // Provide unified 300ms long-press threshold across the entire shell root (`H-32`).
    ProvideOrbitLongPressConfiguration(OrbitMotion.LONG_PRESS_DURATION_MS) {
        CompositionLocalProvider(
            LocalDiagramRenderer provides diagramRenderer,
            LocalExternalLinkOpener provides externalLinkOpener,
            LocalStageLinkHandler provides rootStageLinkHandler,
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
            val clampedDrawerWidth = permanentDrawerWidthDp
                .coerceIn(MIN_PERMANENT_DRAWER_WIDTH_DP, MAX_PERMANENT_DRAWER_WIDTH_DP)
                .dp
            val effectiveDrawerWidth = book?.masterWidthDp ?: if (hasPermanentDrawer && !ui.isPermanentDrawerCollapsed) {
                if (isWideScreen) clampedDrawerWidth else DEFAULT_PERMANENT_DRAWER_WIDTH
            } else {
                0.dp
            }
            val supportsThreePane = book == null && (maxWidth >= THREE_PANE_BREAKPOINT ||
                (maxWidth - effectiveDrawerWidth) >= SIDE_BY_SIDE_DIFF_STAGE_THRESHOLD)
            val isInlineDiffVisible = supportsThreePane && ui.isDiffInspectorOpen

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

            // Persistent 304.dp Personal Agent Briefing Rail on wide screens (`>= 1024.dp`),
            // automatically yielding whenever a right side panel opens (`H-07`).
            val isBriefingRailVisible = isWideScreen &&
                ui.hosts.isNotEmpty() &&
                !ui.showGlobalOverview &&
                showWideBriefingRail &&
                !isInlineDiffVisible

            LaunchedEffect(hasPermanentDrawer) {
                if (hasPermanentDrawer && drawerState.isOpen) {
                    drawerState.close()
                }
            }

            // Keep compact drawer scrim touch-blocking throughout closing glide (`H-05`)
            val isDrawerClosingNow by remember {
                derivedStateOf {
                    drawerState.isAnimationRunning && drawerState.targetValue == DrawerValue.Closed
                }
            }
            var drawerClosingGuard by remember { mutableStateOf(false) }
            LaunchedEffect(isDrawerClosingNow) {
                if (isDrawerClosingNow) {
                    drawerClosingGuard = true
                } else if (drawerClosingGuard) {
                    delay(80)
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

            // Predictive Back / BackHandler closes active sheets, diff inspector, or compact drawer smoothly
            val shouldInterceptBack = activeSheet != ActiveModalSheet.NONE ||
                ui.isDiffInspectorOpen ||
                (!hasPermanentDrawer && drawerState.isOpen) ||
                (!ui.showGlobalOverview && book == null)

            BackHandler(enabled = shouldInterceptBack) {
                when {
                    activeSheet != ActiveModalSheet.NONE -> {
                        if (activeSheet == ActiveModalSheet.FULL_DIFF) {
                            store.closeDiffInspector()
                        }
                        presentModal(ActiveModalSheet.NONE)
                    }
                    ui.isDiffInspectorOpen -> store.closeDiffInspector()
                    !hasPermanentDrawer && drawerState.isOpen -> scope.launch { drawerState.close() }
                    else -> store.openGlobalOverview()
                }
            }

            val openDiffHandler: (String?) -> Unit = { pathFilter ->
                store.openDiffInspector(pathFilter)
            }

            val openPersonalAgentHandler: () -> Unit = {
                val routerHost = ui.routerHosts.firstOrNull { it.activeRouterAgentId != null && it.online }
                val paAgent = ui.hostDetail?.agents?.firstOrNull { it.isPersonalRouter }
                when {
                    routerHost != null && routerHost.activeRouterAgentId != null -> {
                        store.markAgentReadOnCore(routerHost.hostId, routerHost.activeRouterAgentId!!)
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
                                ?: ui.detailForHost(group.hostId)?.workspaces?.firstOrNull {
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
                            ui.detailForHost(group.hostId)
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
                    Column(modifier = colModifier.fillMaxHeight()) {
                        OrbitStageTopBar(
                            ui = ui,
                            isWideViewport = hasPermanentDrawer,
                            isWideScreen = isWideScreen,
                            isInlineDiffOpen = isInlineDiffVisible,
                            isBriefingRailVisible = isBriefingRailVisible,
                            onToggleBriefingRail = {
                                if (isWideScreen) {
                                    if (isInlineDiffVisible) {
                                        store.closeDiffInspector()
                                        showWideBriefingRail = true
                                    } else {
                                        showWideBriefingRail = !showWideBriefingRail
                                    }
                                } else {
                                    openPersonalAgentHandler()
                                }
                            },
                            onFiles = {
                                pendingFileLinkPath = null
                                pendingFileLinkStartLine = null
                                pendingFileLinkEndLine = null
                                fileLinkOpenNonce += 1
                                presentModal(ActiveModalSheet.FILES)
                            },
                            onOpenDrawer = { scope.launch { drawerState.open() } },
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
                            onCompactContext = { agentId ->
                                scope.launch {
                                    when (
                                        val outcome = store.compactAgentContextScoped(
                                            hostId = ui.selectedHostId,
                                            agentId = agentId,
                                        )
                                    ) {
                                        is OrbitScopedOutcome.Success -> {
                                            haptics.perform(OrbitHapticTier.SUCCESS)
                                            store.showToast(compactedToast)
                                        }
                                        is OrbitScopedOutcome.Failure -> {
                                            haptics.perform(OrbitHapticTier.WARNING)
                                            store.showToast(outcome.message.ifBlank { compactFailedToast })
                                        }
                                        OrbitScopedOutcome.Stale -> Unit
                                    }
                                }
                            },
                            onOpenForkDialog = { showForkDialog = true },
                            onExportTranscript = { presentModal(ActiveModalSheet.EXPORT) },
                            onNewSession = { store.startNewSession() },
                            onArchiveSession = { agentId -> store.archiveAgent(agentId) },
                            onOpenSettings = {
                                settingsInitialDestination = null
                                presentModal(ActiveModalSheet.SETTINGS)
                            },
                        )
                        val showTopBarDivider = ui.hosts.isEmpty() || (!ui.isNewSessionMode && ui.activeAgent != null)
                        if (showTopBarDivider) {
                            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)
                        }
                        HostConnectionBanner(ui, store)
                        key(ui.selectedHostId, ui.selectedAgentId) {
                            StreamStageScreen(
                                tabletop = tabletop,
                                inlineTerminalOpen = tabletop != null && activeSheet == ActiveModalSheet.TERMINAL,
                                isForegroundModalActive = activeSheet != ActiveModalSheet.NONE || showForkDialog,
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
                                modifier = Modifier.weight(1f),
                            )
                        }
                    }
                }
            }

            if (hasPermanentDrawer) {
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
                                .width(effectiveDrawerWidth)
                                .fillMaxHeight()
                                .background(colors.drawer),
                        ) {
                            Box(modifier = Modifier.weight(1f)) {
                                if (book != null && ui.showGlobalOverview) overview() else drawerBody()
                            }
                            if (isWideScreen) {
                                // Draggable sidebar width sash (240..360.dp) matching Desktop/Harmony (`H-07`)
                                Box(
                                    modifier = Modifier
                                        .width(6.dp)
                                        .fillMaxHeight()
                                        .pointerInput(density) {
                                            detectHorizontalDragGestures { _, dragAmount ->
                                                val deltaDp = with(density) { dragAmount.toDp().value }
                                                permanentDrawerWidthDp = (permanentDrawerWidthDp + deltaDp)
                                                    .coerceIn(
                                                        MIN_PERMANENT_DRAWER_WIDTH_DP,
                                                        MAX_PERMANENT_DRAWER_WIDTH_DP,
                                                    )
                                            }
                                        },
                                    contentAlignment = Alignment.CenterEnd,
                                ) {
                                    Box(
                                        modifier = Modifier
                                            .width(OrbitSpacing.hairline)
                                            .fillMaxHeight()
                                            .background(colors.hairline),
                                    )
                                }
                            } else {
                                Box(
                                    modifier = Modifier
                                        .width(OrbitSpacing.hairline)
                                        .fillMaxHeight()
                                        .background(colors.hairline),
                                )
                            }
                        }
                    }
                    if (book != null) Spacer(Modifier.width(book.hingeGapDp))
                    mainStageColumn(Modifier.weight(1f))
                    if (isInlineDiffVisible) {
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
                    } else {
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
                }
            } else {
                ModalNavigationDrawer(
                    drawerState = drawerState,
                    gesturesEnabled = activeSheet == ActiveModalSheet.NONE,
                    scrimColor = colors.fgPrimary.copy(alpha = if (colors.isDark) 0.42f else 0.28f),
                    drawerContent = {
                        ModalDrawerSheet(
                            modifier = Modifier.width(320.dp),
                            drawerShape = RoundedCornerShape(topEnd = 16.dp, bottomEnd = 16.dp),
                            drawerContainerColor = colors.drawer,
                            drawerContentColor = colors.fgPrimary,
                        ) {
                            drawerBody()
                        }
                    },
                ) {
                    Box(modifier = Modifier.fillMaxSize()) {
                        mainStageColumn(Modifier.fillMaxSize())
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
                            presentModal(ActiveModalSheet.FULL_DIFF)
                            store.loadGitReview()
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
                                store.closeDiffInspector()
                                dismissModal(currentPresentationId)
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
                                hostDisplayName = targetHost?.displayName,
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
                                hosts = ui.hosts,
                                selectedHostId = ui.selectedHostId,
                                quotas = ui.hostDetail?.quotas.orEmpty(),
                                cloudSyncStatus = ui.cloudSyncStatus,
                                pushRegistrationStatus = ui.pushRegistrationStatus,
                                onSelectAppearance = { store.setAppearanceMode(it) },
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
                        val archivedEntries = remember(ui.hosts, ui.hostDetail, ui.hostDetailsByHostId) {
                            ui.allArchivedAgents.map { (targetHostId, agent) ->
                                ArchivedSessionEntry(
                                    hostId = targetHostId,
                                    hostName = hostsById[targetHostId]?.displayName ?: targetHostId,
                                    agent = agent,
                                )
                            }
                        }
                        ArchivedSessionsSheet(
                            archivedEntries = archivedEntries,
                            showHostBadge = ui.hosts.size > 1,
                            onUnarchive = { targetHostId, agentId ->
                                store.unarchiveAgent(agentId, hostId = targetHostId)
                            },
                            onDeletePermanently = { targetHostId, agentId ->
                                store.deleteAgentPermanently(agentId, hostId = targetHostId)
                            },
                            onDismiss = { dismissModal(currentPresentationId) },
                        )
                    }

                    ActiveModalSheet.CLOUD_SYNC -> {
                        CloudSyncSheet(
                            deviceLinkControls = {
                                DeviceLinkControls(ui, store) { presentModal(ActiveModalSheet.LINK_SCAN) }
                            },
                            status = ui.cloudSyncStatus,
                            deviceFlow = ui.cloudSyncDeviceFlow,
                            isBusy = ui.cloudSyncBusy,
                            errorMessage = ui.cloudSyncError,
                            onRefreshStatus = { store.refreshCloudSyncStatus() },
                            onStartDeviceFlow = { store.startGithubCloudLogin(it) },
                            onCancelDeviceFlow = { store.cancelGithubCloudLogin() },
                            onLoginWithToken = { store.loginCloudSyncWithToken(it) },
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
                            onSelectChild = { childId ->
                                dismissModal(currentPresentationId)
                                store.selectAgent(childId)
                            },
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
            val isFullScreenOverlayActive = activeSheet == ActiveModalSheet.SETTINGS ||
                activeSheet == ActiveModalSheet.AUTOMATIONS
            val stageStartInset = if (isFullScreenOverlayActive) {
                0.dp
            } else {
                effectiveDrawerWidth + (book?.hingeGapDp ?: 0.dp)
            }
            val stageEndInset = if (isFullScreenOverlayActive) {
                0.dp
            } else {
                when {
                    isInlineDiffVisible -> INLINE_DIFF_PANE_WIDTH
                    isBriefingRailVisible -> WIDE_BRIEFING_RAIL_WIDTH
                    else -> 0.dp
                }
            }
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(start = stageStartInset, end = stageEndInset)
                    .statusBarsPadding()
                    .padding(top = 56.dp, start = OrbitSpacing.lg, end = OrbitSpacing.lg),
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
                            .clickable { store.clearToast() }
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
private fun ShellSubagentsModalSheet(
    ui: OrbitUiState,
    onSelectChild: (String) -> Unit,
    onDismiss: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val subagents = ui.agentStage?.insights?.subagents.orEmpty()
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
                Box(
                    modifier = Modifier
                        .size(36.dp)
                        .clip(CircleShape)
                        .background(colors.subtleFill, CircleShape)
                        .clickable(onClick = onDismiss),
                    contentAlignment = Alignment.Center,
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.X,
                        contentDescription = stringResource(R.string.nav_close),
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
                    itemsIndexed(subagents, key = { idx, sub -> "sub:${sub.id}:$idx" }) { _, sub ->
                        val seed = sub.childAgentId ?: sub.providerSubagentId ?: sub.id
                        val dotColor = when (sub.status) {
                            FfiToolStatus.RUNNING -> colors.directAdded
                            FfiToolStatus.FAILED, FfiToolStatus.DENIED -> colors.dangerRemoved
                            FfiToolStatus.COMPLETED -> colors.fgMuted
                        }
                        OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clickable(enabled = !sub.childAgentId.isNullOrBlank()) {
                                        sub.childAgentId?.let(onSelectChild)
                                    },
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
                Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text(text = "Title (optional)", style = typography.metaMedium, color = colors.fgMuted)
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(10.dp))
                            .background(colors.subtleFill)
                            .padding(horizontal = 10.dp, vertical = 8.dp),
                    ) {
                        BasicTextField(
                            value = titleDraft,
                            onValueChange = { titleDraft = it },
                            singleLine = true,
                            textStyle = typography.subhead.copy(color = colors.fgPrimary),
                            cursorBrush = SolidColor(colors.primary),
                            modifier = Modifier.fillMaxWidth(),
                        )
                    }
                }
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(
                        text = stringResource(R.string.wave1_shell_sidebar_create_ws_worktree),
                        style = typography.subhead,
                        color = colors.fgPrimary,
                        modifier = Modifier.weight(1f),
                    )
                    Switch(
                        checked = useWorktree,
                        onCheckedChange = { useWorktree = it },
                        colors = SwitchDefaults.colors(checkedTrackColor = colors.directAdded),
                    )
                }
                if (useWorktree) {
                    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        Text(
                            text = stringResource(R.string.wave1_shell_sidebar_create_ws_branch_hint),
                            style = typography.metaMedium,
                            color = colors.fgMuted,
                        )
                        Box(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(10.dp))
                                .background(colors.subtleFill)
                                .padding(horizontal = 10.dp, vertical = 8.dp),
                        ) {
                            if (branchDraft.isEmpty()) {
                                Text("Auto-generated branch", style = typography.code, color = colors.fgMuted)
                            }
                            BasicTextField(
                                value = branchDraft,
                                onValueChange = { branchDraft = it },
                                singleLine = true,
                                textStyle = typography.code.copy(color = colors.fgPrimary),
                                cursorBrush = SolidColor(colors.primary),
                                modifier = Modifier.fillMaxWidth(),
                            )
                        }
                    }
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

private fun resolveHeaderGitBranch(ui: OrbitUiState): String? {
    ui.gitReview?.branch?.takeIf { it.isNotBlank() }?.let { return it.trim() }
    val detail = ui.hostDetail ?: return null
    detail.discoveredProjects
        .firstOrNull { OrbitFormatters.pathsEquivalent(it.path, ui.activeCwd) }
        ?.gitBranch?.takeIf { it.isNotBlank() }
        ?.let { return it.trim() }
    detail.workspaces
        .firstOrNull { OrbitFormatters.pathsEquivalent(it.cwd, ui.activeCwd) }
        ?.gitBranch?.takeIf { it.isNotBlank() }
        ?.let { return it.trim() }
    return null
}

@Composable
private fun OrbitStageTopBar(
    ui: OrbitUiState,
    isWideViewport: Boolean,
    isWideScreen: Boolean,
    isInlineDiffOpen: Boolean,
    isBriefingRailVisible: Boolean,
    onToggleBriefingRail: () -> Unit,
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
    onCompactContext: (String) -> Unit,
    onOpenForkDialog: () -> Unit,
    onExportTranscript: () -> Unit,
    onNewSession: () -> Unit,
    onArchiveSession: (String) -> Unit,
    onOpenSettings: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()

    val hasHosts = ui.hosts.isNotEmpty()
    val host = if (hasHosts) ui.selectedHost else null
    val activeAgent = if (host != null && !ui.isNewSessionMode) ui.activeAgent else null
    val isDraftTitle = host != null && activeAgent == null
    val isMultiHost = ui.hosts.size > 1

    val statusDotColor = when (host?.connectionState) {
        FfiConnectionState.ONLINE_DIRECT -> colors.directAdded
        FfiConnectionState.ONLINE_RELAY -> colors.relay
        FfiConnectionState.CONNECTING_DIRECT, FfiConnectionState.CONNECTING_RELAY -> colors.warning
        else -> colors.fgMuted
    }

    val primaryTitle = when {
        host == null -> stringResource(R.string.app_name)
        activeAgent != null && activeAgent.title.isNotBlank() -> activeAgent.title.trim()
        else -> stringResource(R.string.nav_new_session)
    }

    val subtitleText: String? = if (host == null) {
        null
    } else {
        val repo = OrbitFormatters.shortPath(ui.activeCwd)
        val hostName = host.displayName.trim().ifEmpty { host.hostId }
        val branch = resolveHeaderGitBranch(ui)
        val isConnectionHealthy = host.connectionState == FfiConnectionState.ONLINE_DIRECT ||
            host.connectionState == FfiConnectionState.ONLINE_RELAY
        when {
            !isConnectionHealthy -> {
                val status = OrbitFormatters.topBarConnectionLabel(host.connectionState, host.viaSshTunnel)
                val target = if (isMultiHost) hostName else repo
                "$status · $target"
            }
            isMultiHost -> "$hostName / $repo"
            !branch.isNullOrBlank() -> "$repo · $branch"
            else -> repo
        }
    }

    val diffFiles = ui.gitReview?.diffFiles?.takeIf { it.isNotEmpty() }
        ?: ui.agentStage?.sessionTurnDiffs.orEmpty()
    val diffFileCount = diffFiles.size
    val diffSubtitle = when {
        diffFileCount == 1 -> stringResource(R.string.wave1_shell_files_count_one)
        diffFileCount > 1 -> stringResource(R.string.wave1_shell_files_count_many, diffFileCount)
        else -> null
    }
    val terminalCount = ui.hostDetail?.terminals?.size ?: 0
    val terminalSubtitle = if (terminalCount > 0) {
        stringResource(R.string.wave1_shell_active_count, terminalCount)
    } else {
        null
    }
    val subagentCount = ui.agentStage?.insights?.subagents?.size ?: 0
    val subagentSubtitle = if (subagentCount > 0) subagentCount.toString() else null
    val activeWorkspaceId = ui.activeWorkspaceId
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

    var titleMenuExpanded by remember { mutableStateOf(false) }
    var moreMenuExpanded by remember { mutableStateOf(false) }

    // Solid non-flickering canvas header (`H-06`)
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .background(colors.canvas)
            .statusBarsPadding()
            .height(OrbitSpacing.topBarHeight)
            .padding(horizontal = OrbitSpacing.lg),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
    ) {
        // 1. Leading Sidebar Toggle Circle (`OrbitLucideIcons.PanelLeft`)
        Box(
            modifier = Modifier
                .size(40.dp)
                .clip(CircleShape)
                .background(colors.subtleFill, CircleShape)
                .border(OrbitSpacing.hairline, colors.hairline, CircleShape)
                .clickable {
                    haptics.perform(OrbitHapticTier.SELECTION)
                    if (!isWideViewport) onOpenDrawer() else onTogglePermanentDrawer()
                },
            contentAlignment = Alignment.Center,
        ) {
            val showCollapsedTint = isWideViewport && ui.isPermanentDrawerCollapsed
            OrbitLucideIcon(
                iconRes = OrbitLucideIcons.PanelLeft,
                contentDescription = if (!isWideViewport) {
                    stringResource(R.string.nav_open_drawer)
                } else if (ui.isPermanentDrawerCollapsed) {
                    stringResource(R.string.wave1_shell_topbar_expand_sidebar)
                } else {
                    stringResource(R.string.wave1_shell_topbar_collapse_sidebar)
                },
                tint = if (showCollapsedTint) colors.fgSecondary else colors.fgPrimary,
                size = OrbitSpacing.iconMd,
            )
            val showApprovalBadge = ui.totalPendingApprovals > 0u &&
                (!isWideViewport || ui.isPermanentDrawerCollapsed)
            if (showApprovalBadge) {
                Box(
                    modifier = Modifier
                        .align(Alignment.TopEnd)
                        .padding(top = 8.dp, end = 8.dp)
                        .size(6.dp)
                        .background(colors.warning, CircleShape),
                )
            }
        }

        // 2. Center Title + Smart Subtitle
        Box(modifier = Modifier.weight(1f)) {
            if (host != null && !isDraftTitle) {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(OrbitSpacing.sm))
                        .clickable {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            titleMenuExpanded = true
                        }
                        .padding(horizontal = OrbitSpacing.xs, vertical = 2.dp),
                    verticalArrangement = Arrangement.Center,
                ) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(3.dp),
                    ) {
                        Text(
                            text = primaryTitle,
                            style = typography.subheadSemiBold,
                            color = colors.fgPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.weight(1f, fill = false),
                        )
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.ChevronDown,
                            contentDescription = null,
                            tint = colors.fgMuted,
                            size = 13.dp,
                        )
                    }
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                    ) {
                        Box(
                            modifier = Modifier
                                .size(6.dp)
                                .background(statusDotColor, CircleShape),
                        )
                        Text(
                            text = subtitleText.orEmpty(),
                            style = typography.meta,
                            color = colors.fgSecondary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }

                OrbitCompactDropdownMenu(
                    expanded = titleMenuExpanded,
                    onDismissRequest = { titleMenuExpanded = false },
                    width = 220.dp,
                ) {
                    OrbitMenuActionRow(
                        title = stringResource(R.string.nav_open_folder),
                        lucideIconRes = OrbitLucideIcons.FolderOpen,
                        onClick = {
                            titleMenuExpanded = false
                            onOpenDirectoryBrowser()
                        },
                    )
                    OrbitMenuActionRow(
                        title = stringResource(R.string.nav_copy_path),
                        lucideIconRes = OrbitLucideIcons.Copy,
                        onClick = {
                            titleMenuExpanded = false
                            onCopyPath(ui.activeCwd)
                        },
                    )
                }
            } else if (host == null) {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(OrbitSpacing.sm))
                        .clickable {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            onOpenPairSheet()
                        }
                        .padding(horizontal = OrbitSpacing.xs, vertical = 2.dp),
                    verticalArrangement = Arrangement.Center,
                ) {
                    Text(
                        text = stringResource(R.string.app_name),
                        style = typography.subheadSemiBold,
                        color = colors.fgPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    Text(
                        text = stringResource(R.string.wave1_shell_topbar_no_host_paired),
                        style = typography.meta,
                        color = colors.fgMuted,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
        }

        // 3. Trailing Controls: optional Briefing Rail toggle (wide) + [ •••   ✎ ]
        if (host != null) {
            if (isWideScreen) {
                Box(
                    modifier = Modifier
                        .size(40.dp)
                        .clip(CircleShape)
                        .background(
                            if (isBriefingRailVisible) colors.primary.copy(alpha = 0.12f) else colors.subtleFill,
                            CircleShape,
                        )
                        .border(OrbitSpacing.hairline, colors.hairline, CircleShape)
                        .clickable {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            onToggleBriefingRail()
                        },
                    contentAlignment = Alignment.Center,
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.LayoutList,
                        contentDescription = stringResource(
                            if (isBriefingRailVisible) R.string.wave1_shell_topbar_hide_briefing
                            else R.string.wave1_shell_topbar_show_briefing,
                        ),
                        tint = if (isBriefingRailVisible) colors.primary else colors.fgPrimary,
                        size = OrbitSpacing.iconMd,
                    )
                    if (ui.totalPendingApprovals > 0u && !isBriefingRailVisible) {
                        Box(
                            modifier = Modifier
                                .align(Alignment.TopEnd)
                                .padding(top = 8.dp, end = 8.dp)
                                .size(6.dp)
                                .background(colors.warning, CircleShape),
                        )
                    }
                }
            }

            val capsuleShape = RoundedCornerShape(20.dp)
            Row(
                modifier = Modifier
                    .height(40.dp)
                    .clip(capsuleShape)
                    .background(colors.subtleFill, capsuleShape)
                    .border(OrbitSpacing.hairline, colors.hairline, capsuleShape),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Box {
                    Box(
                        modifier = Modifier
                            .width(40.dp)
                            .fillMaxHeight()
                            .clickable {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                moreMenuExpanded = true
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.Ellipsis,
                            contentDescription = stringResource(R.string.nav_more_actions),
                            tint = colors.fgPrimary,
                            size = OrbitSpacing.iconMd,
                        )
                    }

                    // Clean 2-group overflow menu with Lucide icons (`H-06`, `H-33`, `H-60`)
                    OrbitCompactDropdownMenu(
                        expanded = moreMenuExpanded,
                        onDismissRequest = { moreMenuExpanded = false },
                        width = 264.dp,
                    ) {
                        OrbitMenuScrollContainer(maxHeight = 420.dp) {
                            // Group 1: Active Workspace Tools
                            OrbitMenuSectionHeader(
                                title = stringResource(R.string.wave1_shell_menu_workspace_tools),
                            )
                            OrbitMenuActionRow(
                                title = stringResource(R.string.nav_files),
                                lucideIconRes = OrbitLucideIcons.FolderTree,
                                onClick = {
                                    moreMenuExpanded = false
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
                                    moreMenuExpanded = false
                                    onToggleDiff()
                                },
                            )
                            if (isInlineDiffOpen) {
                                OrbitMenuActionRow(
                                    title = stringResource(R.string.nav_full_diff),
                                    lucideIconRes = OrbitLucideIcons.Maximize2,
                                    onClick = {
                                        moreMenuExpanded = false
                                        onOpenFullDiff()
                                    },
                                )
                            }
                            OrbitMenuActionRow(
                                title = stringResource(R.string.nav_terminal),
                                lucideIconRes = OrbitLucideIcons.SquareTerminal,
                                subtitle = terminalSubtitle,
                                onClick = {
                                    moreMenuExpanded = false
                                    onOpenTerminal()
                                },
                            )
                            OrbitMenuActionRow(
                                title = stringResource(R.string.nav_workspace_board),
                                lucideIconRes = OrbitLucideIcons.Layers,
                                onClick = {
                                    moreMenuExpanded = false
                                    onOpenWorkspaceBoard()
                                },
                            )
                            OrbitMenuActionRow(
                                title = stringResource(R.string.wave1_shell_menu_subagents),
                                lucideIconRes = OrbitLucideIcons.Users,
                                subtitle = subagentSubtitle,
                                onClick = {
                                    moreMenuExpanded = false
                                    onOpenSubagents()
                                },
                            )
                            if (activeWorkspaceId != null) {
                                OrbitMenuActionRow(
                                    title = stringResource(R.string.wave1_shell_menu_worktree_handoff),
                                    lucideIconRes = OrbitLucideIcons.ArrowLeftRight,
                                    onClick = {
                                        moreMenuExpanded = false
                                        onOpenWorktreeHandoff()
                                    },
                                )
                                OrbitMenuActionRow(
                                    title = stringResource(R.string.wave1_shell_menu_dev_scripts),
                                    lucideIconRes = OrbitLucideIcons.Play,
                                    subtitle = scriptsSubtitle,
                                    onClick = {
                                        moreMenuExpanded = false
                                        onOpenDevScripts()
                                    },
                                )
                            }

                            // Group 2: Conversation Actions
                            OrbitMenuDivider()
                            OrbitMenuSectionHeader(
                                title = stringResource(R.string.wave1_shell_menu_conversation_actions),
                            )
                            if (activeAgent != null) {
                                OrbitMenuActionRow(
                                    title = stringResource(R.string.nav_fork_conversation),
                                    lucideIconRes = OrbitLucideIcons.GitFork,
                                    onClick = {
                                        moreMenuExpanded = false
                                        onOpenForkDialog()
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
                            }
                            OrbitMenuActionRow(
                                title = stringResource(R.string.nav_side_question),
                                lucideIconRes = OrbitLucideIcons.MessageCircleQuestion,
                                onClick = {
                                    moreMenuExpanded = false
                                    onOpenSideQuestion()
                                },
                            )
                            if (activeAgent != null) {
                                OrbitMenuActionRow(
                                    title = stringResource(R.string.wave1_shell_menu_compact_context),
                                    lucideIconRes = OrbitLucideIcons.FoldVertical,
                                    onClick = {
                                        moreMenuExpanded = false
                                        onCompactContext(activeAgent.agentId)
                                    },
                                )
                                OrbitMenuDivider()
                                OrbitMenuActionRow(
                                    title = stringResource(R.string.nav_archive),
                                    lucideIconRes = OrbitLucideIcons.Archive,
                                    isDestructive = true,
                                    onClick = {
                                        moreMenuExpanded = false
                                        onArchiveSession(activeAgent.agentId)
                                    },
                                )
                            }
                        }
                    }
                }

                if (activeAgent != null) {
                    Box(
                        modifier = Modifier
                            .width(40.dp)
                            .fillMaxHeight()
                            .clickable {
                                haptics.perform(OrbitHapticTier.ACTION)
                                onNewSession()
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.SquarePen,
                            contentDescription = stringResource(R.string.nav_new_session),
                            tint = colors.fgPrimary,
                            size = OrbitSpacing.iconMd,
                        )
                    }
                }
            }
        } else {
            Box(
                modifier = Modifier
                    .size(40.dp)
                    .clip(CircleShape)
                    .background(colors.subtleFill, CircleShape)
                    .border(OrbitSpacing.hairline, colors.hairline, CircleShape)
                    .clickable {
                        haptics.perform(OrbitHapticTier.SELECTION)
                        onOpenSettings()
                    },
                contentAlignment = Alignment.Center,
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.Settings,
                    contentDescription = stringResource(R.string.nav_settings),
                    tint = colors.fgPrimary,
                    size = OrbitSpacing.iconMd,
                )
            }
        }
    }
}
