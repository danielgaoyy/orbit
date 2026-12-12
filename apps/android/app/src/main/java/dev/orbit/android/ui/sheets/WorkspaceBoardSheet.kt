package dev.orbit.android.ui.sheets

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import androidx.annotation.DrawableRes
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.FilterChip
import androidx.compose.material3.FilterChipDefaults
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitScopedOutcome
import dev.orbit.android.store.isAsyncWorkRunning
import dev.orbit.android.store.isForegroundRunning
import dev.orbit.android.store.isTimerWaiting
import dev.orbit.android.store.updateWorkspaceBoardCas
import dev.orbit.android.ui.stage.MarkdownBlocks
import dev.orbit.android.ui.theme.OrbitGroupedInsetCard
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitProviderIcon
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitSubagentAvatar
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.assignOrbitSubagentAvatars
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import uniffi.orbit_ffi_uniffi.FfiAgentCard
import uniffi.orbit_ffi_uniffi.FfiRichBlock
import uniffi.orbit_ffi_uniffi.FfiWorkspaceBoardSnapshot
import uniffi.orbit_ffi_uniffi.FfiWorkspaceEvent
import uniffi.orbit_ffi_uniffi.FfiWorkspaceEventKind
import uniffi.orbit_ffi_uniffi.FfiWorkspaceSummary
import uniffi.orbit_ffi_uniffi.parseMarkdownPreview
import java.util.concurrent.ConcurrentHashMap

private const val DRAFT_PERSIST_DEBOUNCE_MS = 300L

@Immutable
private data class BoardStoreProjection(
    val selectedHostId: String,
    val boardCasSupported: Boolean,
)

internal data class WorkspaceBoardCasDraft(
    val content: String,
    val baseRevision: ULong,
)

/**
 * Process-scoped draft cache surviving sheet dismissal & reopen, keyed strictly by `(hostId, workspaceId)` (`H-43`).
 * Preserves the original `baseRevision` so remote updates made while closed still trigger CAS conflict detection.
 */
internal object WorkspaceBoardDraftStore {
    private val drafts = ConcurrentHashMap<String, WorkspaceBoardCasDraft>()

    private fun key(hostId: String, workspaceId: String): String = "$hostId::$workspaceId"

    fun get(hostId: String, workspaceId: String): WorkspaceBoardCasDraft? =
        drafts[key(hostId, workspaceId)]

    fun put(hostId: String, workspaceId: String, content: String, baseRevision: ULong) {
        drafts[key(hostId, workspaceId)] = WorkspaceBoardCasDraft(content, baseRevision)
    }

    fun clear(hostId: String, workspaceId: String) {
        drafts.remove(key(hostId, workspaceId))
    }
}

private fun mergeBoardCasDraft(remoteContent: String, localDraft: String): String {
    if (remoteContent == localDraft) return remoteContent
    return "<<<<<<< Local Draft\n$localDraft\n=======\n$remoteContent\n>>>>>>> Remote BOARD.md"
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun WorkspaceBoardSheet(
    workspaces: List<FfiWorkspaceSummary>,
    initialWorkspaceId: String?,
    allAgents: List<FfiAgentCard>,
    selectedAgentId: String?,
    boardsByWorkspaceId: Map<String, FfiWorkspaceBoardSnapshot>,
    eventsByWorkspaceId: Map<String, List<FfiWorkspaceEvent>>,
    onFetchBoardAndEvents: (workspaceId: String) -> Unit,
    onUpdateGoal: (workspaceId: String, goal: String) -> Unit,
    onUpdateBoard: (workspaceId: String, content: String) -> Unit,
    onResolveConflict: (workspaceId: String, filePath: String?) -> Unit = { _, _ -> },
    onSelectPeer: (agentId: String) -> Unit,
    onSpawnPeer: (workspaceId: String, handle: String, prompt: String, worktree: Boolean) -> Unit,
    onDismiss: () -> Unit,
    store: OrbitAndroidStore? = null,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val context = LocalContext.current
    val keyboardController = LocalSoftwareKeyboardController.current
    val scope = rememberCoroutineScope()
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val resolvedStore = rememberAmbientOrbitStore(store)

    // Narrow projection so unrelated agent streaming updates never recompose the sheet (`A23-10`)
    val initialProjection = remember(resolvedStore) {
        val snap = resolvedStore?.state?.value
        BoardStoreProjection(
            selectedHostId = snap?.selectedHostId.orEmpty(),
            boardCasSupported = snap?.selectedHost?.boardCasSupported == true,
        )
    }
    val storeProjection by remember(resolvedStore) {
        resolvedStore?.state
            ?.map { ui ->
                BoardStoreProjection(
                    selectedHostId = ui.selectedHostId.orEmpty(),
                    boardCasSupported = ui.selectedHost?.boardCasSupported == true,
                )
            }
            ?.distinctUntilChanged()
            ?: flowOf(BoardStoreProjection("", false))
    }.collectAsStateWithLifecycle(initialValue = initialProjection)
    val activeHostId = storeProjection.selectedHostId
    val boardCasSupported = storeProjection.boardCasSupported

    var selectedWorkspaceId by remember(initialWorkspaceId) {
        mutableStateOf(
            initialWorkspaceId?.takeIf { id -> workspaces.any { it.workspaceId == id } }
                ?: workspaces.firstOrNull()?.workspaceId,
        )
    }

    LaunchedEffect(workspaces) {
        val current = selectedWorkspaceId
        if (current == null || workspaces.none { it.workspaceId == current }) {
            selectedWorkspaceId = initialWorkspaceId?.takeIf { id -> workspaces.any { it.workspaceId == id } }
                ?: workspaces.firstOrNull()?.workspaceId
        }
    }

    val workspace = remember(workspaces, selectedWorkspaceId) {
        workspaces.firstOrNull { it.workspaceId == selectedWorkspaceId }
    }
    val board = remember(boardsByWorkspaceId, selectedWorkspaceId) {
        selectedWorkspaceId?.let { boardsByWorkspaceId[it] }
    }
    val events = remember(eventsByWorkspaceId, selectedWorkspaceId) {
        selectedWorkspaceId?.let { eventsByWorkspaceId[it] }.orEmpty()
    }
    val peers = remember(allAgents, selectedWorkspaceId) {
        if (selectedWorkspaceId == null) {
            emptyList()
        } else {
            allAgents.filter { ag ->
                ag.workspaceId == selectedWorkspaceId &&
                    ag.archivedAtRfc3339 == null &&
                    ag.parentAgentId == null &&
                    ag.labels["orbit.session_tier"] != "subagent" &&
                    !ag.isPersonalRouter
            }
        }
    }
    val allPeersIdle = remember(peers) {
        peers.all { ag -> !ag.isRunning && !ag.isAwaitingPermission && !ag.hasPendingAsyncWork }
    }
    val conflictEvents = remember(events, allPeersIdle) {
        activeWorkspaceConflicts(
            events = events,
            allPeersIdle = allPeersIdle,
            nowMs = System.currentTimeMillis(),
        )
    }
    val recentConflictEvents = remember(conflictEvents) {
        conflictEvents.take(5)
    }
    val recentTimelineEvents = remember(events) {
        events.asReversed().take(25)
    }

    var isEditingGoal by remember(activeHostId, selectedWorkspaceId) { mutableStateOf(false) }
    var goalDraft by remember(activeHostId, selectedWorkspaceId) {
        mutableStateOf(workspace?.missionGoal.orEmpty())
    }

    // CAS Editing & Draft Survival State (`H-43`, `P1-4`)
    val isEditingBoardState = remember(activeHostId, selectedWorkspaceId) { mutableStateOf(false) }
    var isEditingBoard by isEditingBoardState
    val boardDraftState = remember(activeHostId, selectedWorkspaceId) {
        val saved = selectedWorkspaceId?.let { WorkspaceBoardDraftStore.get(activeHostId, it) }
        mutableStateOf(saved?.content ?: board?.content.orEmpty())
    }
    var boardDraft by boardDraftState
    val editBaseRevisionState = remember(activeHostId, selectedWorkspaceId) {
        val saved = selectedWorkspaceId?.let { WorkspaceBoardDraftStore.get(activeHostId, it) }
        mutableStateOf(saved?.baseRevision ?: board?.revision ?: workspace?.boardRevision ?: 0uL)
    }
    var editBaseRevision by editBaseRevisionState
    var isSavingBoard by remember(activeHostId, selectedWorkspaceId) { mutableStateOf(false) }
    var boardSaveSeq by remember(activeHostId, selectedWorkspaceId) { mutableLongStateOf(0L) }
    var boardSaveError by remember(activeHostId, selectedWorkspaceId) { mutableStateOf<String?>(null) }
    var casConflictRevision by remember(activeHostId, selectedWorkspaceId) { mutableStateOf<ULong?>(null) }
    var casConflictRemoteContent by remember(activeHostId, selectedWorkspaceId) { mutableStateOf("") }
    var draftIndicatorTick by remember(activeHostId, selectedWorkspaceId) { mutableLongStateOf(0L) }
    var showDiscardBoardDialog by remember(activeHostId, selectedWorkspaceId) { mutableStateOf(false) }

    var isTimelineExpanded by remember { mutableStateOf(false) }
    var showAddPeerForm by remember(selectedWorkspaceId) { mutableStateOf(false) }
    var peerHandleDraft by remember { mutableStateOf("") }
    var peerPromptDraft by remember { mutableStateOf("") }
    var peerWorktree by remember { mutableStateOf(false) }

    val savedToastText = stringResource(R.string.w2_tools_board_saved_toast)
    val copiedBoardToast = stringResource(R.string.nav_copied)

    val hasSurvivingDraft = remember(activeHostId, selectedWorkspaceId, draftIndicatorTick, board?.content) {
        val wsId = selectedWorkspaceId ?: return@remember false
        val saved = WorkspaceBoardDraftStore.get(activeHostId, wsId)
        saved != null && saved.content != board?.content.orEmpty()
    }

    // Off-main-thread UniFFI Markdown preview parsing, preserving prior blocks across same-workspace updates (`A23-10`)
    val rawBoardPreview = remember(board?.content) { board?.content?.trim().orEmpty() }
    val lastParsedWorkspaceId = remember { mutableStateOf(selectedWorkspaceId) }
    val parsedBoardBlocks by produceState(
        initialValue = emptyList<FfiRichBlock>(),
        key1 = selectedWorkspaceId,
        key2 = rawBoardPreview,
        key3 = isEditingBoard,
    ) {
        if (lastParsedWorkspaceId.value != selectedWorkspaceId) {
            lastParsedWorkspaceId.value = selectedWorkspaceId
            value = emptyList()
        }
        if (isEditingBoard) return@produceState
        if (rawBoardPreview.isEmpty()) {
            value = emptyList()
            return@produceState
        }
        value = withContext(Dispatchers.Default) {
            runCatching { parseMarkdownPreview(rawBoardPreview, false) }.getOrDefault(emptyList())
        }
    }

    LaunchedEffect(selectedWorkspaceId) {
        selectedWorkspaceId?.let { onFetchBoardAndEvents(it) }
    }

    LaunchedEffect(workspace?.missionGoal, isEditingGoal) {
        if (!isEditingGoal) {
            goalDraft = workspace?.missionGoal.orEmpty()
        }
    }

    LaunchedEffect(board?.revision, board?.content, isEditingBoard) {
        if (!isEditingBoard && !hasSurvivingDraft) {
            boardDraft = board?.content.orEmpty()
            editBaseRevision = board?.revision ?: workspace?.boardRevision ?: 0uL
        }
    }

    // Debounced draft persistence during active editing (no per-keystroke full-board diff or indicator churn, `A23-10`)
    LaunchedEffect(isEditingBoard, activeHostId, selectedWorkspaceId, boardDraft, editBaseRevision) {
        val wsId = selectedWorkspaceId ?: return@LaunchedEffect
        if (!isEditingBoard) return@LaunchedEffect
        delay(DRAFT_PERSIST_DEBOUNCE_MS)
        WorkspaceBoardDraftStore.put(activeHostId, wsId, boardDraft, editBaseRevision)
    }

    // Persist unfinished draft (content + original baseRevision) immediately on actual sheet dispose or
    // workspace/host switch, reading the LIVE editing state so Save/Cancel clears are never resurrected (`H-43`, `P1-4`).
    DisposableEffect(activeHostId, selectedWorkspaceId) {
        onDispose {
            val wsId = selectedWorkspaceId
            if (isEditingBoardState.value && wsId != null) {
                WorkspaceBoardDraftStore.put(
                    activeHostId,
                    wsId,
                    boardDraftState.value,
                    editBaseRevisionState.value,
                )
            }
        }
    }

    fun beginBoardEdit(wsId: String) {
        val saved = WorkspaceBoardDraftStore.get(activeHostId, wsId)
        if (saved != null) {
            boardDraft = saved.content
            editBaseRevision = saved.baseRevision
        } else {
            boardDraft = board?.content.orEmpty()
            editBaseRevision = board?.revision ?: workspace?.boardRevision ?: 0uL
        }
        boardSaveError = null
        casConflictRevision = null
        casConflictRemoteContent = ""
        showDiscardBoardDialog = false
        isEditingBoard = true
        draftIndicatorTick += 1L
        haptics.perform(OrbitHapticTier.SELECTION)
    }

    fun confirmCancelBoardEdit(wsId: String) {
        keyboardController?.hide()
        showDiscardBoardDialog = false
        WorkspaceBoardDraftStore.clear(activeHostId, wsId)
        draftIndicatorTick += 1L
        isEditingBoard = false
        casConflictRevision = null
        casConflictRemoteContent = ""
        boardSaveError = null
        boardDraft = board?.content.orEmpty()
        editBaseRevision = board?.revision ?: workspace?.boardRevision ?: 0uL
    }

    fun submitBoardSave(wsId: String, forceOverwrite: Boolean) {
        if (isSavingBoard) return
        keyboardController?.hide()
        val activeStore = resolvedStore
        val originHostId = activeHostId
        val draftToSave = boardDraft
        val baseRev = editBaseRevision

        if (activeStore == null || originHostId.isEmpty()) {
            onUpdateBoard(wsId, draftToSave)
            WorkspaceBoardDraftStore.clear(originHostId, wsId)
            draftIndicatorTick += 1L
            isEditingBoard = false
            return
        }

        if (!forceOverwrite && !boardCasSupported) {
            boardSaveError = context.getString(R.string.w2_tools_board_cas_unsupported)
            haptics.perform(OrbitHapticTier.WARNING)
            return
        }

        boardSaveSeq += 1L
        val mySeq = boardSaveSeq
        isSavingBoard = true
        boardSaveError = null

        scope.launch {
            try {
                val outcome = activeStore.updateWorkspaceBoardCas(
                    hostId = originHostId,
                    workspaceId = wsId,
                    content = draftToSave,
                    section = null,
                    expectedRevision = if (forceOverwrite) null else baseRev,
                    updatedBy = "user",
                )
                if (mySeq != boardSaveSeq) return@launch
                when (outcome) {
                    is OrbitScopedOutcome.Stale -> Unit
                    is OrbitScopedOutcome.Failure -> {
                        boardSaveError = outcome.message
                        haptics.perform(OrbitHapticTier.WARNING)
                        activeStore.showToast(outcome.message)
                    }
                    is OrbitScopedOutcome.Success -> {
                        val res = outcome.value
                        if (res.conflict) {
                            casConflictRevision = res.board.revision
                            casConflictRemoteContent = res.board.content
                            haptics.perform(OrbitHapticTier.WARNING)
                        } else if (res.ok) {
                            WorkspaceBoardDraftStore.clear(originHostId, wsId)
                            draftIndicatorTick += 1L
                            casConflictRevision = null
                            casConflictRemoteContent = ""
                            boardSaveError = null
                            isEditingBoard = false
                            haptics.perform(OrbitHapticTier.SUCCESS)
                            activeStore.showToast(savedToastText)
                            onFetchBoardAndEvents(wsId)
                        } else {
                            val err = context.getString(R.string.w2_tools_board_cas_unsupported)
                            boardSaveError = err
                            haptics.perform(OrbitHapticTier.WARNING)
                        }
                    }
                }
            } finally {
                // Guarantee `isSavingBoard` ALWAYS resets even on cancellation/exception/transient flicker (`H-43`)
                if (mySeq == boardSaveSeq) {
                    isSavingBoard = false
                }
            }
        }
    }

    // Discard confirmation dialog when cancelling modified BOARD.md draft (`A23-08`)
    if (showDiscardBoardDialog && workspace != null) {
        val targetWorkspaceId = workspace.workspaceId
        AlertDialog(
            onDismissRequest = { showDiscardBoardDialog = false },
            containerColor = colors.surfaceOverlay,
            title = {
                Text(
                    text = stringResource(R.string.w2_tools_git_discard_title),
                    style = typography.bodySemiBold,
                    color = colors.fgPrimary,
                )
            },
            text = {
                Text(
                    text = stringResource(R.string.w2_tools_board_unsaved_draft),
                    style = typography.subhead,
                    color = colors.fgSecondary,
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        haptics.perform(OrbitHapticTier.WARNING)
                        confirmCancelBoardEdit(targetWorkspaceId)
                    },
                ) {
                    Text(
                        text = stringResource(R.string.w2_tools_git_discard),
                        style = typography.subheadSemiBold,
                        color = colors.dangerRemoved,
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { showDiscardBoardDialog = false }) {
                    Text(
                        text = stringResource(R.string.nav_cancel),
                        style = typography.subheadMedium,
                        color = colors.fgSecondary,
                    )
                }
            },
        )
    }

    val headerIconColors = IconButtonDefaults.filledTonalIconButtonColors(
        containerColor = colors.tonalContainer,
        contentColor = colors.fgSecondary,
    )

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = colors.groupedCanvas,
        contentColor = colors.fgPrimary,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .fillMaxHeight(0.92f)
                .imePadding()
                .navigationBarsPadding(),
        ) {
            // Clean Single-Bar Header with native Material 3 48dp touch targets (`A23-08`)
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = OrbitSpacing.lg)
                    .padding(bottom = OrbitSpacing.xs),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.Layers,
                    contentDescription = null,
                    tint = colors.relay,
                    size = 18.dp,
                )
                Text(
                    text = stringResource(R.string.w2_tools_board_title),
                    style = typography.title,
                    color = colors.fgPrimary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                Row(verticalAlignment = Alignment.CenterVertically) {
                    if (selectedWorkspaceId != null) {
                        FilledTonalIconButton(
                            onClick = {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                selectedWorkspaceId?.let { onFetchBoardAndEvents(it) }
                            },
                            shape = CircleShape,
                            colors = headerIconColors,
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.RefreshCw,
                                contentDescription = stringResource(R.string.nav_refresh),
                                tint = colors.fgSecondary,
                                size = 16.dp,
                            )
                        }
                    }
                    FilledTonalIconButton(
                        onClick = {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            onDismiss()
                        },
                        shape = CircleShape,
                        colors = headerIconColors,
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

            // Optional Workspace selector strip using native M3 FilterChip (`A23-08`)
            if (workspaces.size > 1) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .horizontalScroll(rememberScrollState())
                        .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.xs),
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    workspaces.forEach { ws ->
                        val active = ws.workspaceId == selectedWorkspaceId
                        FilterChip(
                            selected = active,
                            onClick = {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                selectedWorkspaceId = ws.workspaceId
                            },
                            shape = CircleShape,
                            label = {
                                Text(
                                    text = ws.title.ifBlank { OrbitFormatters.shortPath(ws.cwd) },
                                    style = typography.metaSemiBold,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                    modifier = Modifier.widthIn(max = 200.dp),
                                )
                            },
                            colors = FilterChipDefaults.filterChipColors(
                                containerColor = colors.elevated,
                                labelColor = colors.fgSecondary,
                                selectedContainerColor = colors.primary,
                                selectedLabelColor = colors.onPrimary,
                            ),
                            border = FilterChipDefaults.filterChipBorder(
                                enabled = true,
                                selected = active,
                                borderColor = colors.hairline,
                                selectedBorderColor = colors.primary,
                                borderWidth = OrbitSpacing.hairline,
                                selectedBorderWidth = OrbitSpacing.hairline,
                            ),
                        )
                    }
                }
            }

            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

            if (workspace == null) {
                Box(
                    modifier = Modifier
                        .weight(1f)
                        .fillMaxWidth()
                        .padding(OrbitSpacing.xl),
                    contentAlignment = Alignment.Center,
                ) {
                    Column(
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.Layers,
                            contentDescription = null,
                            tint = colors.fgMuted,
                            size = 28.dp,
                        )
                        Text(
                            text = stringResource(R.string.w2_tools_board_no_workspace_title),
                            style = typography.bodySemiBold,
                            color = colors.fgPrimary,
                            textAlign = TextAlign.Center,
                        )
                        Text(
                            text = stringResource(R.string.w2_tools_board_no_workspace_body),
                            style = typography.subhead,
                            color = colors.fgSecondary,
                            textAlign = TextAlign.Center,
                        )
                    }
                }
            } else {
                val liveBoardRevision = board?.revision ?: workspace.boardRevision
                LazyColumn(
                    modifier = Modifier
                        .weight(1f)
                        .fillMaxWidth(),
                    contentPadding = PaddingValues(OrbitSpacing.lg),
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                ) {
                    // 1. Workspace Header Card
                    item(key = "ws_header", contentType = "ws_header") {
                        OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                                Text(
                                    text = workspace.title.ifBlank { OrbitFormatters.shortPath(workspace.cwd) },
                                    style = typography.bodySemiBold,
                                    color = colors.fgPrimary,
                                    maxLines = 2,
                                    overflow = TextOverflow.Ellipsis,
                                )
                                Row(
                                    modifier = Modifier.horizontalScroll(rememberScrollState()),
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                ) {
                                    BoardStatChip(
                                        iconRes = OrbitLucideIcons.Users,
                                        label = "${peers.size}",
                                    )
                                    BoardStatChip(
                                        iconRes = OrbitLucideIcons.FileText,
                                        label = "v$liveBoardRevision",
                                    )
                                    workspace.gitBranch?.takeIf { it.isNotBlank() }?.let { branch ->
                                        BoardStatChip(
                                            iconRes = OrbitLucideIcons.GitBranch,
                                            label = branch,
                                        )
                                    }
                                }
                            }
                        }
                    }

                    // 2. Editable Mission Goal Card
                    item(key = "mission_goal", contentType = "mission_goal") {
                        OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.Target,
                                        contentDescription = null,
                                        tint = colors.fgMuted,
                                        size = 14.dp,
                                    )
                                    Text(
                                        text = stringResource(R.string.w2_tools_board_goal_section),
                                        style = typography.metaSemiBold,
                                        color = colors.fgMuted,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                        modifier = Modifier.weight(1f),
                                    )
                                    BoardSectionActionButton(
                                        label = stringResource(
                                            if (isEditingGoal) R.string.nav_save else R.string.w2_tools_board_edit,
                                        ),
                                        contentColor = colors.primary,
                                        onClick = {
                                            haptics.perform(OrbitHapticTier.ACTION)
                                            if (isEditingGoal) {
                                                keyboardController?.hide()
                                                onUpdateGoal(workspace.workspaceId, goalDraft.trim())
                                                isEditingGoal = false
                                            } else {
                                                goalDraft = workspace.missionGoal.orEmpty()
                                                isEditingGoal = true
                                            }
                                        },
                                    )
                                }

                                if (isEditingGoal) {
                                    val goalShape = RoundedCornerShape(10.dp)
                                    BasicTextField(
                                        value = goalDraft,
                                        onValueChange = { goalDraft = it },
                                        textStyle = typography.subhead.copy(color = colors.fgPrimary),
                                        cursorBrush = SolidColor(colors.primary),
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .heightIn(min = 64.dp)
                                            .clip(goalShape)
                                            .background(colors.code, goalShape)
                                            .border(OrbitSpacing.hairline, colors.borderDefault, goalShape)
                                            .padding(10.dp),
                                        decorationBox = { inner ->
                                            Box(modifier = Modifier.fillMaxWidth()) {
                                                if (goalDraft.isEmpty()) {
                                                    Text(
                                                        text = stringResource(R.string.w2_tools_board_goal_placeholder),
                                                        style = typography.subhead,
                                                        color = colors.fgMuted,
                                                    )
                                                }
                                                inner()
                                            }
                                        },
                                    )
                                } else {
                                    val goalText = workspace.missionGoal?.trim().orEmpty()
                                    Text(
                                        text = goalText.ifEmpty { stringResource(R.string.w2_tools_board_goal_empty) },
                                        style = typography.subhead,
                                        color = if (goalText.isEmpty()) colors.fgMuted else colors.fgPrimary,
                                    )
                                }
                            }
                        }
                    }

                    // 3. File Conflict Radar (conditional)
                    if (recentConflictEvents.isNotEmpty()) {
                        item(key = "conflict_radar", contentType = "conflict_radar") {
                            val warnShape = RoundedCornerShape(14.dp)
                            Column(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(warnShape)
                                    .background(colors.warningBg, warnShape)
                                    .border(OrbitSpacing.hairline, colors.warning.copy(alpha = 0.4f), warnShape)
                                    .padding(OrbitSpacing.md),
                                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                            ) {
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.TriangleAlert,
                                        contentDescription = null,
                                        tint = colors.warning,
                                        size = 15.dp,
                                    )
                                    Text(
                                        text = stringResource(R.string.w2_tools_board_conflict_radar, conflictEvents.size),
                                        style = typography.subheadSemiBold.copy(fontFeatureSettings = "tnum"),
                                        color = colors.warning,
                                        modifier = Modifier.weight(1f),
                                    )
                                    TextButton(
                                        onClick = {
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            onResolveConflict(workspace.workspaceId, null)
                                        },
                                        contentPadding = PaddingValues(horizontal = 8.dp, vertical = 2.dp),
                                        modifier = Modifier.heightIn(min = 32.dp),
                                    ) {
                                        Text(
                                            text = stringResource(
                                                if (conflictEvents.size > 1) {
                                                    R.string.w2_tools_board_resolve_all_conflicts
                                                } else {
                                                    R.string.w2_tools_board_resolve_conflict
                                                },
                                            ),
                                            style = typography.metaSemiBold,
                                            color = colors.warning,
                                        )
                                    }
                                }
                                recentConflictEvents.forEach { ev ->
                                    Row(
                                        modifier = Modifier.fillMaxWidth(),
                                        verticalAlignment = Alignment.Top,
                                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                                    ) {
                                        Column(
                                            modifier = Modifier.weight(1f),
                                            verticalArrangement = Arrangement.spacedBy(2.dp),
                                        ) {
                                            Text(
                                                text = ev.summary,
                                                style = typography.meta,
                                                color = colors.fgPrimary,
                                            )
                                            val fp = ev.filePath?.takeIf { it.isNotBlank() }
                                            if (fp != null) {
                                                Text(
                                                    text = OrbitFormatters.shortFileLabel(fp, workspace.cwd),
                                                    style = typography.code,
                                                    color = colors.fgMuted,
                                                )
                                            }
                                        }
                                        IconButton(
                                            onClick = {
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                onResolveConflict(workspace.workspaceId, ev.filePath)
                                            },
                                            modifier = Modifier.size(32.dp),
                                        ) {
                                            OrbitLucideIcon(
                                                iconRes = OrbitLucideIcons.Check,
                                                contentDescription = stringResource(R.string.w2_tools_board_resolve_conflict),
                                                tint = colors.warning,
                                                size = 15.dp,
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // 4. Shared Blackboard (`BOARD.md`) Optimistic CAS Viewer + Editor (`H-43`)
                    item(key = "shared_board_cas", contentType = "shared_board_cas") {
                        OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.FileText,
                                        contentDescription = null,
                                        tint = colors.fgMuted,
                                        size = 14.dp,
                                    )
                                    Text(
                                        text = stringResource(R.string.w2_tools_board_shared_title),
                                        style = typography.metaSemiBold,
                                        color = colors.fgMuted,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                        modifier = Modifier.weight(1f),
                                    )
                                    if (isEditingBoard) {
                                        Row(
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                        ) {
                                            BoardSectionActionButton(
                                                label = stringResource(R.string.nav_cancel),
                                                contentColor = colors.fgSecondary,
                                                enabled = !isSavingBoard,
                                                onClick = {
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                    if (boardDraft != board?.content.orEmpty()) {
                                                        showDiscardBoardDialog = true
                                                    } else {
                                                        confirmCancelBoardEdit(workspace.workspaceId)
                                                    }
                                                },
                                            )
                                            val canCasSave = !isSavingBoard && (resolvedStore == null || boardCasSupported)
                                            BoardSectionActionButton(
                                                label = stringResource(
                                                    if (isSavingBoard) R.string.w2_tools_board_saving else R.string.nav_save,
                                                ),
                                                contentColor = colors.primary,
                                                enabled = canCasSave,
                                                onClick = {
                                                    submitBoardSave(workspace.workspaceId, forceOverwrite = false)
                                                },
                                            )
                                        }
                                    } else {
                                        Row(
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                        ) {
                                            val rawBoardText = board?.content.orEmpty()
                                            if (rawBoardText.isNotEmpty()) {
                                                FilledTonalIconButton(
                                                    onClick = {
                                                        val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                                                        cm?.setPrimaryClip(ClipData.newPlainText("board_md", rawBoardText))
                                                        haptics.perform(OrbitHapticTier.SELECTION)
                                                        resolvedStore?.showToast(copiedBoardToast)
                                                    },
                                                    shape = CircleShape,
                                                    colors = IconButtonDefaults.filledTonalIconButtonColors(
                                                        containerColor = colors.subtleFill,
                                                        contentColor = colors.fgSecondary,
                                                    ),
                                                ) {
                                                    OrbitLucideIcon(
                                                        iconRes = OrbitLucideIcons.Copy,
                                                        contentDescription = stringResource(R.string.nav_copy),
                                                        tint = colors.fgSecondary,
                                                        size = 15.dp,
                                                    )
                                                }
                                            }
                                            BoardSectionActionButton(
                                                label = stringResource(R.string.w2_tools_board_edit),
                                                contentColor = colors.primary,
                                                onClick = { beginBoardEdit(workspace.workspaceId) },
                                            )
                                        }
                                    }
                                }

                                // Live CAS revision & remote staleness row during editing, or surviving-draft badge when viewing (`A23-11`)
                                if (isEditingBoard) {
                                    val isBaseRevisionStale = liveBoardRevision > editBaseRevision
                                    FlowRow(
                                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                    ) {
                                        Box(
                                            modifier = Modifier
                                                .clip(CircleShape)
                                                .background(colors.subtleFill, CircleShape)
                                                .padding(horizontal = 8.dp, vertical = 3.dp),
                                        ) {
                                            Text(
                                                text = "v$editBaseRevision",
                                                style = typography.metaMedium.copy(fontFeatureSettings = "tnum"),
                                                color = colors.fgSecondary,
                                                maxLines = 1,
                                            )
                                        }
                                        if (isBaseRevisionStale && casConflictRevision == null) {
                                            Row(
                                                modifier = Modifier
                                                    .clip(CircleShape)
                                                    .background(colors.warningBg, CircleShape)
                                                    .border(
                                                        OrbitSpacing.hairline,
                                                        colors.warning.copy(alpha = 0.4f),
                                                        CircleShape,
                                                    )
                                                    .padding(horizontal = 8.dp, vertical = 3.dp),
                                                verticalAlignment = Alignment.CenterVertically,
                                                horizontalArrangement = Arrangement.spacedBy(4.dp),
                                            ) {
                                                OrbitLucideIcon(
                                                    iconRes = OrbitLucideIcons.TriangleAlert,
                                                    contentDescription = null,
                                                    tint = colors.warning,
                                                    size = 12.dp,
                                                )
                                                Text(
                                                    text = "${stringResource(R.string.w2_tools_board_cas_conflict_title)} · v$liveBoardRevision",
                                                    style = typography.metaMedium.copy(fontFeatureSettings = "tnum"),
                                                    color = colors.warning,
                                                    maxLines = 1,
                                                    overflow = TextOverflow.Ellipsis,
                                                )
                                            }
                                        }
                                    }
                                } else if (hasSurvivingDraft) {
                                    Box(
                                        modifier = Modifier
                                            .clip(CircleShape)
                                            .background(colors.warningBg, CircleShape)
                                            .border(
                                                OrbitSpacing.hairline,
                                                colors.warning.copy(alpha = 0.35f),
                                                CircleShape,
                                            )
                                            .padding(horizontal = 8.dp, vertical = 3.dp),
                                    ) {
                                        Text(
                                            text = stringResource(R.string.w2_tools_board_unsaved_draft),
                                            style = typography.metaMedium,
                                            color = colors.warning,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                    }
                                }

                                // Legacy daemon warning when `boardCasSupported == false` (`H-43`)
                                if (isEditingBoard && resolvedStore != null && !boardCasSupported) {
                                    val bannerShape = RoundedCornerShape(10.dp)
                                    Column(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .clip(bannerShape)
                                            .background(colors.warningBg, bannerShape)
                                            .border(OrbitSpacing.hairline, colors.warning.copy(alpha = 0.4f), bannerShape)
                                            .padding(OrbitSpacing.sm),
                                        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                    ) {
                                        Text(
                                            text = stringResource(R.string.w2_tools_board_cas_unsupported),
                                            style = typography.metaMedium,
                                            color = colors.warning,
                                        )
                                        GitPillButton(
                                            label = stringResource(R.string.w2_tools_board_cas_force_overwrite),
                                            destructive = true,
                                            enabled = !isSavingBoard,
                                            onClick = { submitBoardSave(workspace.workspaceId, forceOverwrite = true) },
                                            modifier = Modifier.minimumInteractiveComponentSize(),
                                        )
                                    }
                                }

                                // Optimistic CAS Conflict Resolution Card (`Reload & Merge` / `Force Overwrite`) (`H-43`, `A23-11`)
                                casConflictRevision?.let { remoteRev ->
                                    val conflictShape = RoundedCornerShape(10.dp)
                                    Column(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .clip(conflictShape)
                                            .background(colors.dangerBg, conflictShape)
                                            .border(OrbitSpacing.hairline, colors.dangerRemoved.copy(alpha = 0.45f), conflictShape)
                                            .padding(OrbitSpacing.sm),
                                        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                    ) {
                                        Text(
                                            text = stringResource(R.string.w2_tools_board_cas_conflict_title),
                                            style = typography.subheadSemiBold,
                                            color = colors.dangerRemoved,
                                        )
                                        Text(
                                            text = stringResource(
                                                R.string.w2_tools_board_cas_conflict_body,
                                                remoteRev.toLong(),
                                                editBaseRevision.toLong(),
                                            ),
                                            style = typography.meta.copy(fontFeatureSettings = "tnum"),
                                            color = colors.fgPrimary,
                                        )
                                        FlowRow(
                                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                        ) {
                                            GitPillButton(
                                                label = stringResource(R.string.w2_tools_board_cas_reload_merge),
                                                enabled = !isSavingBoard,
                                                onClick = {
                                                    val merged = mergeBoardCasDraft(casConflictRemoteContent, boardDraft)
                                                    boardDraft = merged
                                                    editBaseRevision = remoteRev
                                                    WorkspaceBoardDraftStore.put(
                                                        activeHostId,
                                                        workspace.workspaceId,
                                                        merged,
                                                        remoteRev,
                                                    )
                                                    draftIndicatorTick += 1L
                                                    casConflictRevision = null
                                                    casConflictRemoteContent = ""
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                },
                                                modifier = Modifier.minimumInteractiveComponentSize(),
                                            )
                                            GitPillButton(
                                                label = stringResource(R.string.w2_tools_board_cas_force_overwrite),
                                                destructive = true,
                                                enabled = !isSavingBoard,
                                                onClick = { submitBoardSave(workspace.workspaceId, forceOverwrite = true) },
                                                modifier = Modifier.minimumInteractiveComponentSize(),
                                            )
                                        }
                                    }
                                }

                                boardSaveError?.let { err ->
                                    Text(
                                        text = err,
                                        style = typography.meta,
                                        color = colors.dangerRemoved,
                                    )
                                }

                                if (isEditingBoard) {
                                    // Full-area tappable BasicTextField (zero dead tap area below text, `A23-11`)
                                    val editorShape = RoundedCornerShape(10.dp)
                                    BasicTextField(
                                        value = boardDraft,
                                        onValueChange = { next -> boardDraft = next },
                                        enabled = !isSavingBoard,
                                        textStyle = typography.code.copy(color = colors.fgPrimary),
                                        cursorBrush = SolidColor(colors.primary),
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .heightIn(min = 180.dp)
                                            .clip(editorShape)
                                            .background(colors.code, editorShape)
                                            .border(OrbitSpacing.hairline, colors.borderDefault, editorShape)
                                            .padding(10.dp),
                                        decorationBox = { inner ->
                                            Box(modifier = Modifier.fillMaxWidth()) {
                                                if (boardDraft.isEmpty()) {
                                                    Text(
                                                        text = stringResource(R.string.w2_tools_board_empty),
                                                        style = typography.code,
                                                        color = colors.fgMuted,
                                                    )
                                                }
                                                inner()
                                            }
                                        },
                                    )
                                } else {
                                    if (rawBoardPreview.isEmpty()) {
                                        Text(
                                            text = stringResource(R.string.w2_tools_board_empty),
                                            style = typography.subhead,
                                            color = colors.fgMuted,
                                        )
                                    } else {
                                        MarkdownBlocks(
                                            blocks = parsedBoardBlocks,
                                            fallbackText = rawBoardPreview,
                                        )
                                    }
                                }
                            }
                        }
                    }

                    // 5. Sibling Peers Roster Card
                    item(key = "peers_roster", contentType = "peers_roster") {
                        OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                ) {
                                    Text(
                                        text = stringResource(R.string.w2_tools_board_peers_section, peers.size),
                                        style = typography.metaSemiBold.copy(fontFeatureSettings = "tnum"),
                                        color = colors.fgMuted,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                        modifier = Modifier.weight(1f),
                                    )
                                    BoardSectionActionButton(
                                        label = stringResource(
                                            if (showAddPeerForm) R.string.nav_cancel else R.string.w2_tools_board_add_peer,
                                        ),
                                        iconRes = if (showAddPeerForm) OrbitLucideIcons.X else OrbitLucideIcons.Plus,
                                        contentColor = if (showAddPeerForm) colors.fgSecondary else colors.primary,
                                        onClick = {
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            showAddPeerForm = !showAddPeerForm
                                        },
                                    )
                                }

                                AnimatedVisibility(visible = showAddPeerForm) {
                                    Column(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .clip(RoundedCornerShape(10.dp))
                                            .background(colors.code)
                                            .border(OrbitSpacing.hairline, colors.borderDefault, RoundedCornerShape(10.dp))
                                            .padding(OrbitSpacing.md),
                                        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                    ) {
                                        BasicTextField(
                                            value = peerHandleDraft,
                                            onValueChange = { peerHandleDraft = it },
                                            singleLine = true,
                                            textStyle = typography.code.copy(color = colors.fgPrimary),
                                            cursorBrush = SolidColor(colors.primary),
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .heightIn(min = 36.dp),
                                            decorationBox = { inner ->
                                                Box(
                                                    modifier = Modifier.fillMaxWidth(),
                                                    contentAlignment = Alignment.CenterStart,
                                                ) {
                                                    if (peerHandleDraft.isEmpty()) {
                                                        Text(
                                                            text = stringResource(R.string.w2_tools_board_peer_handle_hint),
                                                            style = typography.code,
                                                            color = colors.fgMuted,
                                                            maxLines = 1,
                                                            overflow = TextOverflow.Ellipsis,
                                                        )
                                                    }
                                                    inner()
                                                }
                                            },
                                        )
                                        HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)
                                        BasicTextField(
                                            value = peerPromptDraft,
                                            onValueChange = { peerPromptDraft = it },
                                            textStyle = typography.subhead.copy(color = colors.fgPrimary),
                                            cursorBrush = SolidColor(colors.primary),
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .heightIn(min = 64.dp),
                                            decorationBox = { inner ->
                                                Box(modifier = Modifier.fillMaxWidth()) {
                                                    if (peerPromptDraft.isEmpty()) {
                                                        Text(
                                                            text = stringResource(R.string.w2_tools_board_peer_prompt_hint),
                                                            style = typography.subhead,
                                                            color = colors.fgMuted,
                                                        )
                                                    }
                                                    inner()
                                                }
                                            },
                                        )
                                        Row(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .heightIn(min = 48.dp)
                                                .padding(vertical = 4.dp),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                        ) {
                                            Text(
                                                text = stringResource(R.string.w2_tools_board_peer_worktree),
                                                style = typography.meta,
                                                color = colors.fgSecondary,
                                                modifier = Modifier.weight(1f),
                                            )
                                            Switch(
                                                checked = peerWorktree,
                                                onCheckedChange = {
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                    peerWorktree = it
                                                },
                                                colors = SwitchDefaults.colors(
                                                    checkedThumbColor = colors.onPrimary,
                                                    checkedTrackColor = colors.primary,
                                                    checkedBorderColor = colors.primary,
                                                    uncheckedThumbColor = colors.fgSecondary,
                                                    uncheckedTrackColor = colors.tonalContainer,
                                                    uncheckedBorderColor = colors.borderDefault,
                                                ),
                                            )
                                        }
                                        val canSpawn = peerPromptDraft.isNotBlank()
                                        Button(
                                            onClick = {
                                                haptics.perform(OrbitHapticTier.ACTION)
                                                keyboardController?.hide()
                                                onSpawnPeer(
                                                    workspace.workspaceId,
                                                    peerHandleDraft.trim().removePrefix("@"),
                                                    peerPromptDraft.trim(),
                                                    peerWorktree,
                                                )
                                                peerHandleDraft = ""
                                                peerPromptDraft = ""
                                                showAddPeerForm = false
                                            },
                                            enabled = canSpawn,
                                            shape = CircleShape,
                                            colors = ButtonDefaults.buttonColors(
                                                containerColor = colors.primary,
                                                contentColor = colors.onPrimary,
                                                disabledContainerColor = colors.subtleFill,
                                                disabledContentColor = colors.fgTertiary,
                                            ),
                                            contentPadding = PaddingValues(
                                                horizontal = OrbitSpacing.lg,
                                                vertical = 12.dp,
                                            ),
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .heightIn(min = 48.dp),
                                        ) {
                                            Text(
                                                text = stringResource(R.string.w2_tools_board_spawn_peer),
                                                style = typography.subheadSemiBold,
                                                textAlign = TextAlign.Center,
                                            )
                                        }
                                    }
                                }

                                if (peers.isEmpty()) {
                                    Text(
                                        text = stringResource(R.string.w2_tools_board_peers_empty),
                                        style = typography.subhead,
                                        color = colors.fgMuted,
                                    )
                                } else {
                                    val peerAvatars = remember(peers) {
                                        assignOrbitSubagentAvatars(peers.map { it.agentId })
                                    }
                                    peers.forEachIndexed { idx, peer ->
                                        if (idx > 0) {
                                            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)
                                        }
                                        val isCurrent = peer.agentId == selectedAgentId
                                        val statusDot = when {
                                            peer.isAwaitingPermission -> colors.warning
                                            peer.isForegroundRunning() || peer.isAsyncWorkRunning() -> colors.directAdded
                                            else -> colors.fgMuted
                                        }
                                        Row(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .heightIn(min = 48.dp)
                                                .clip(RoundedCornerShape(10.dp))
                                                .clickable(role = Role.Button) {
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                    onSelectPeer(peer.agentId)
                                                    onDismiss()
                                                }
                                                .padding(horizontal = 4.dp, vertical = 10.dp),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(10.dp),
                                        ) {
                                            OrbitSubagentAvatar(
                                                seed = peer.agentId,
                                                size = 28.dp,
                                                assetOverride = peerAvatars[peer.agentId],
                                                statusDotColor = statusDot,
                                            )
                                            Column(
                                                modifier = Modifier.weight(1f),
                                                verticalArrangement = Arrangement.spacedBy(1.dp),
                                            ) {
                                                Row(
                                                    verticalAlignment = Alignment.CenterVertically,
                                                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                                                ) {
                                                    val displayName = peer.title.trim().takeIf { it.isNotBlank() }
                                                        ?: peer.handle?.trim()?.trimStart('@')?.takeIf { it.isNotBlank() }?.let { "@$it" }
                                                        ?: OrbitFormatters.providerLabel(peer.provider)
                                                    Text(
                                                        text = displayName,
                                                        style = typography.subheadSemiBold,
                                                        color = colors.fgPrimary,
                                                        maxLines = 1,
                                                        overflow = TextOverflow.Ellipsis,
                                                        modifier = Modifier.weight(1f, fill = false),
                                                    )
                                                    if (isCurrent) {
                                                        Box(
                                                            modifier = Modifier
                                                                .clip(CircleShape)
                                                                .background(colors.infoBg, CircleShape)
                                                                .padding(horizontal = 6.dp, vertical = 2.dp),
                                                        ) {
                                                            Text(
                                                                text = stringResource(R.string.w2_tools_board_peer_current),
                                                                style = typography.metaSemiBold,
                                                                color = colors.relay,
                                                                maxLines = 1,
                                                            )
                                                        }
                                                    }
                                                }
                                                Row(
                                                    verticalAlignment = Alignment.CenterVertically,
                                                    horizontalArrangement = Arrangement.spacedBy(5.dp),
                                                ) {
                                                    OrbitProviderIcon(provider = peer.provider, size = 12.dp)
                                                    Text(
                                                        text = peer.taskSummary?.takeIf { it.isNotBlank() } ?: peer.statusLabel,
                                                        style = typography.meta,
                                                        color = colors.fgMuted,
                                                        maxLines = 1,
                                                        overflow = TextOverflow.Ellipsis,
                                                        modifier = Modifier.weight(1f, fill = false),
                                                    )
                                                }
                                            }
                                            when {
                                                peer.isForegroundRunning() || peer.isAsyncWorkRunning() -> CircularProgressIndicator(
                                                    modifier = Modifier.size(12.dp),
                                                    strokeWidth = 1.6.dp,
                                                    color = colors.primary,
                                                )
                                                peer.isTimerWaiting() -> OrbitLucideIcon(
                                                    iconRes = OrbitLucideIcons.Clock,
                                                    contentDescription = null,
                                                    tint = colors.fgMuted,
                                                    size = 13.dp,
                                                )
                                            }
                                            OrbitLucideIcon(
                                                iconRes = OrbitLucideIcons.ChevronRight,
                                                contentDescription = null,
                                                tint = colors.fgMuted,
                                                size = 14.dp,
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // 6. Collapsible Activity Timeline (`A23-08`, `A23-10`)
                    item(key = "activity_timeline", contentType = "activity_timeline") {
                        OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .heightIn(min = 48.dp)
                                        .clip(RoundedCornerShape(10.dp))
                                        .clickable(role = Role.Button) {
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            isTimelineExpanded = !isTimelineExpanded
                                        }
                                        .padding(horizontal = 4.dp, vertical = 10.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                ) {
                                    Text(
                                        text = stringResource(R.string.w2_tools_board_timeline_section, events.size),
                                        style = typography.metaSemiBold.copy(fontFeatureSettings = "tnum"),
                                        color = colors.fgMuted,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                        modifier = Modifier.weight(1f),
                                    )
                                    Text(
                                        text = stringResource(
                                            if (isTimelineExpanded) R.string.w2_tools_board_hide
                                            else R.string.w2_tools_board_show,
                                        ),
                                        style = typography.metaMedium,
                                        color = colors.fgSecondary,
                                        maxLines = 1,
                                    )
                                    OrbitLucideIcon(
                                        iconRes = if (isTimelineExpanded) {
                                            OrbitLucideIcons.ChevronUp
                                        } else {
                                            OrbitLucideIcons.ChevronDown
                                        },
                                        contentDescription = null,
                                        tint = colors.fgSecondary,
                                        size = 14.dp,
                                    )
                                }

                                AnimatedVisibility(visible = isTimelineExpanded) {
                                    if (recentTimelineEvents.isEmpty()) {
                                        Text(
                                            text = stringResource(R.string.w2_tools_board_timeline_empty),
                                            style = typography.meta,
                                            color = colors.fgMuted,
                                        )
                                    } else {
                                        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                            recentTimelineEvents.forEach { ev ->
                                                Row(
                                                    verticalAlignment = Alignment.Top,
                                                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                                                ) {
                                                    OrbitLucideIcon(
                                                        iconRes = workspaceEventLucideIcon(ev.kind),
                                                        contentDescription = null,
                                                        tint = when (ev.kind) {
                                                            FfiWorkspaceEventKind.CONFLICT_WARNING -> colors.warning
                                                            FfiWorkspaceEventKind.CONFLICT_RESOLVED -> colors.directAdded
                                                            else -> colors.fgMuted
                                                        },
                                                        size = 14.dp,
                                                        modifier = Modifier.padding(top = 2.dp),
                                                    )
                                                    Column(modifier = Modifier.weight(1f)) {
                                                        Text(
                                                            text = ev.summary,
                                                            style = typography.meta,
                                                            color = colors.fgPrimary,
                                                        )
                                                        Text(
                                                            text = OrbitFormatters.compactRelativeTime(ev.createdAtRfc3339),
                                                            style = typography.meta.copy(fontFeatureSettings = "tnum"),
                                                            color = colors.fgMuted,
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
}

@Composable
private fun BoardSectionActionButton(
    label: String,
    contentColor: Color,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    @DrawableRes iconRes: Int? = null,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    TextButton(
        onClick = onClick,
        enabled = enabled,
        shape = RoundedCornerShape(10.dp),
        colors = ButtonDefaults.textButtonColors(
            contentColor = contentColor,
            disabledContentColor = colors.fgTertiary,
        ),
        contentPadding = PaddingValues(horizontal = 10.dp, vertical = 8.dp),
        modifier = modifier
            .minimumInteractiveComponentSize()
            .heightIn(min = 36.dp),
    ) {
        if (iconRes != null) {
            OrbitLucideIcon(
                iconRes = iconRes,
                contentDescription = null,
                tint = if (enabled) contentColor else colors.fgTertiary,
                size = 14.dp,
            )
            Spacer(modifier = Modifier.size(4.dp))
        }
        Text(
            text = label,
            style = typography.metaSemiBold,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

@Composable
private fun BoardStatChip(@DrawableRes iconRes: Int, label: String) {
    val colors = OrbitTheme.colors
    Row(
        modifier = Modifier
            .clip(CircleShape)
            .background(colors.subtleFill, CircleShape)
            .padding(horizontal = 8.dp, vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        OrbitLucideIcon(
            iconRes = iconRes,
            contentDescription = null,
            tint = colors.fgSecondary,
            size = 12.dp,
        )
        Text(
            text = label,
            style = OrbitTheme.typography.metaMedium.copy(fontFeatureSettings = "tnum"),
            color = colors.fgSecondary,
            maxLines = 1,
        )
    }
}

@DrawableRes
private fun workspaceEventLucideIcon(kind: FfiWorkspaceEventKind): Int = when (kind) {
    FfiWorkspaceEventKind.PEER_JOINED -> OrbitLucideIcons.User
    FfiWorkspaceEventKind.PEER_FINISHED -> OrbitLucideIcons.CircleCheck
    FfiWorkspaceEventKind.BOARD_UPDATED -> OrbitLucideIcons.FileText
    FfiWorkspaceEventKind.PEER_MESSAGE -> OrbitLucideIcons.MessageSquareText
    FfiWorkspaceEventKind.FILE_EDITED -> OrbitLucideIcons.FilePenLine
    FfiWorkspaceEventKind.CONFLICT_WARNING -> OrbitLucideIcons.TriangleAlert
    FfiWorkspaceEventKind.CONFLICT_RESOLVED -> OrbitLucideIcons.CircleCheck
    FfiWorkspaceEventKind.WORKSPACE_MERGED -> OrbitLucideIcons.GitCompareArrows
}

private const val WORKSPACE_CONFLICT_IDLE_DECAY_MS: Long = 30L * 60L * 1000L

internal fun activeWorkspaceConflicts(
    events: List<FfiWorkspaceEvent>,
    boardResetSeq: ULong = 0uL,
    nowMs: Long? = null,
    allPeersIdle: Boolean = false,
): List<FfiWorkspaceEvent> {
    if (events.isEmpty()) return emptyList()
    var effectiveResetSeq = boardResetSeq
    var globalResolvedSeq = 0uL
    val resolvedByPath = HashMap<String, ULong>()

    for (ev in events) {
        if (ev.kind == FfiWorkspaceEventKind.BOARD_UPDATED &&
            ev.summary.startsWith("Reset Shared Board") &&
            ev.seq > effectiveResetSeq
        ) {
            effectiveResetSeq = ev.seq
        }
    }

    for (ev in events) {
        if (ev.seq <= effectiveResetSeq || ev.kind != FfiWorkspaceEventKind.CONFLICT_RESOLVED) continue
        val pathKey = ev.filePath?.let { OrbitFormatters.conflictFilePathKey(it) }?.takeIf { it.isNotEmpty() }
        if (pathKey == null) {
            if (ev.seq > globalResolvedSeq) globalResolvedSeq = ev.seq
        } else {
            val prev = resolvedByPath[pathKey] ?: 0uL
            if (ev.seq > prev) resolvedByPath[pathKey] = ev.seq
        }
    }

    val cutoffSeq = if (effectiveResetSeq >= globalResolvedSeq) effectiveResetSeq else globalResolvedSeq
    val idleCutoffMs = if (allPeersIdle && nowMs != null) maxOf(0L, nowMs - WORKSPACE_CONFLICT_IDLE_DECAY_MS) else null

    val latestByKey = LinkedHashMap<String, FfiWorkspaceEvent>()
    for (ev in events) {
        if (ev.kind != FfiWorkspaceEventKind.CONFLICT_WARNING || ev.seq <= cutoffSeq) continue
        if (idleCutoffMs != null) {
            val evMs = runCatching { java.time.Instant.parse(ev.createdAtRfc3339.trim()).toEpochMilli() }.getOrNull()
                ?: runCatching { java.time.OffsetDateTime.parse(ev.createdAtRfc3339.trim()).toInstant().toEpochMilli() }.getOrNull()
            if (evMs != null && evMs < idleCutoffMs) continue
        }
        val pathKey = ev.filePath?.let { OrbitFormatters.conflictFilePathKey(it) }?.takeIf { it.isNotEmpty() }
        if (pathKey != null) {
            val resolvedSeq = resolvedByPath[pathKey]
            if (resolvedSeq != null && resolvedSeq > ev.seq) continue
        }
        val dedupKey = pathKey ?: "__seq_${ev.seq}"
        val existing = latestByKey[dedupKey]
        if (existing == null || ev.seq > existing.seq) {
            latestByKey[dedupKey] = ev
        }
    }

    return latestByKey.values.sortedByDescending { it.seq }
}
