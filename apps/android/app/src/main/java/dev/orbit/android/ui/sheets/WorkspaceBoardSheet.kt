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
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitScopedOutcome
import dev.orbit.android.store.isAsyncWorkRunning
import dev.orbit.android.store.isBackgroundWaiting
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
import kotlinx.coroutines.launch
import uniffi.orbit_ffi_uniffi.FfiAgentCard
import uniffi.orbit_ffi_uniffi.FfiWorkspaceBoardSnapshot
import uniffi.orbit_ffi_uniffi.FfiWorkspaceEvent
import uniffi.orbit_ffi_uniffi.FfiWorkspaceEventKind
import uniffi.orbit_ffi_uniffi.FfiWorkspaceSummary
import uniffi.orbit_ffi_uniffi.parseMarkdownPreview
import java.util.concurrent.ConcurrentHashMap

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
    onSelectPeer: (agentId: String) -> Unit,
    onSpawnPeer: (workspaceId: String, handle: String, prompt: String, worktree: Boolean) -> Unit,
    onDismiss: () -> Unit,
    store: OrbitAndroidStore? = null,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val resolvedStore = rememberAmbientOrbitStore(store)
    val storeUi = resolvedStore?.state?.collectAsStateWithLifecycle()?.value
    val activeHostId = storeUi?.selectedHostId.orEmpty()
    val boardCasSupported = storeUi?.selectedHost?.boardCasSupported == true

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
    val conflictEvents = remember(events) {
        events.filter { it.kind == FfiWorkspaceEventKind.CONFLICT_WARNING }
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

    // Persist unfinished draft (content + original baseRevision) ONLY on actual sheet dispose or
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
        isEditingBoard = true
        haptics.perform(OrbitHapticTier.SELECTION)
    }

    fun submitBoardSave(wsId: String, forceOverwrite: Boolean) {
        if (isSavingBoard) return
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
            // Clean Single-Bar Header
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = OrbitSpacing.lg)
                    .padding(bottom = OrbitSpacing.sm),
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
                if (selectedWorkspaceId != null) {
                    Box(
                        modifier = Modifier
                            .size(36.dp)
                            .clip(CircleShape)
                            .background(colors.subtleFill, CircleShape)
                            .clickable {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                selectedWorkspaceId?.let { onFetchBoardAndEvents(it) }
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.RefreshCw,
                            contentDescription = stringResource(R.string.nav_refresh),
                            tint = colors.fgSecondary,
                            size = 15.dp,
                        )
                    }
                }
                Box(
                    modifier = Modifier
                        .size(36.dp)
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
                        size = 16.dp,
                    )
                }
            }

            // Optional Workspace selector strip when >1 workspace exists
            if (workspaces.size > 1) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .horizontalScroll(rememberScrollState())
                        .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.xs),
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                ) {
                    workspaces.forEach { ws ->
                        val active = ws.workspaceId == selectedWorkspaceId
                        Box(
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(if (active) colors.primary else colors.elevated, CircleShape)
                                .border(OrbitSpacing.hairline, colors.hairline, CircleShape)
                                .clickable {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    selectedWorkspaceId = ws.workspaceId
                                }
                                .padding(horizontal = 12.dp, vertical = 6.dp),
                        ) {
                            Text(
                                text = ws.title.ifBlank { OrbitFormatters.shortPath(ws.cwd) },
                                style = typography.metaSemiBold,
                                color = if (active) colors.onPrimary else colors.fgSecondary,
                                maxLines = 1,
                            )
                        }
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
                LazyColumn(
                    modifier = Modifier
                        .weight(1f)
                        .fillMaxWidth(),
                    contentPadding = PaddingValues(OrbitSpacing.lg),
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                ) {
                    // 1. Workspace Header Card
                    item(key = "ws_header") {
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
                                        label = "v${board?.revision ?: workspace.boardRevision}",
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
                    item(key = "mission_goal") {
                        OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.Target,
                                        contentDescription = null,
                                        tint = colors.fgMuted,
                                        size = 14.dp,
                                    )
                                    Spacer(modifier = Modifier.size(6.dp))
                                    Text(
                                        text = stringResource(R.string.w2_tools_board_goal_section),
                                        style = typography.metaSemiBold,
                                        color = colors.fgMuted,
                                        modifier = Modifier.weight(1f),
                                    )
                                    Text(
                                        text = stringResource(
                                            if (isEditingGoal) R.string.nav_save else R.string.w2_tools_board_edit,
                                        ),
                                        style = typography.metaSemiBold,
                                        color = colors.primary,
                                        modifier = Modifier
                                            .clip(RoundedCornerShape(8.dp))
                                            .clickable {
                                                haptics.perform(OrbitHapticTier.ACTION)
                                                if (isEditingGoal) {
                                                    onUpdateGoal(workspace.workspaceId, goalDraft.trim())
                                                    isEditingGoal = false
                                                } else {
                                                    goalDraft = workspace.missionGoal.orEmpty()
                                                    isEditingGoal = true
                                                }
                                            }
                                            .padding(horizontal = 6.dp, vertical = 2.dp),
                                    )
                                }

                                if (isEditingGoal) {
                                    Box(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .clip(RoundedCornerShape(10.dp))
                                            .background(colors.code)
                                            .border(OrbitSpacing.hairline, colors.hairline, RoundedCornerShape(10.dp))
                                            .padding(10.dp),
                                    ) {
                                        if (goalDraft.isEmpty()) {
                                            Text(
                                                text = stringResource(R.string.w2_tools_board_goal_placeholder),
                                                style = typography.subhead,
                                                color = colors.fgMuted,
                                            )
                                        }
                                        BasicTextField(
                                            value = goalDraft,
                                            onValueChange = { goalDraft = it },
                                            textStyle = typography.subhead.copy(color = colors.fgPrimary),
                                            cursorBrush = SolidColor(colors.primary),
                                            modifier = Modifier.fillMaxWidth(),
                                        )
                                    }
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
                    if (conflictEvents.isNotEmpty()) {
                        item(key = "conflict_radar") {
                            val warnShape = RoundedCornerShape(14.dp)
                            Column(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(warnShape)
                                    .background(colors.warning.copy(alpha = if (colors.isDark) 0.14f else 0.08f), warnShape)
                                    .border(OrbitSpacing.hairline, colors.warning.copy(alpha = 0.4f), warnShape)
                                    .padding(OrbitSpacing.md),
                                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                            ) {
                                Row(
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
                                        style = typography.subheadSemiBold,
                                        color = colors.warning,
                                    )
                                }
                                conflictEvents.takeLast(5).forEach { ev ->
                                    Text(
                                        text = ev.summary,
                                        style = typography.meta,
                                        color = colors.fgPrimary,
                                    )
                                }
                            }
                        }
                    }

                    // 4. Shared Blackboard (`BOARD.md`) Optimistic CAS Viewer + Editor (`H-43`)
                    item(key = "shared_board_cas") {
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
                                    if (!isEditingBoard && hasSurvivingDraft) {
                                        Box(
                                            modifier = Modifier
                                                .clip(CircleShape)
                                                .background(colors.warning.copy(alpha = 0.16f), CircleShape)
                                                .padding(horizontal = 7.dp, vertical = 2.dp),
                                        ) {
                                            Text(
                                                text = stringResource(R.string.w2_tools_board_unsaved_draft),
                                                style = typography.metaMedium,
                                                color = colors.warning,
                                            )
                                        }
                                    }
                                    if (isEditingBoard) {
                                        Text(
                                            text = stringResource(R.string.nav_cancel),
                                            style = typography.metaMedium,
                                            color = colors.fgMuted,
                                            modifier = Modifier
                                                .clip(RoundedCornerShape(8.dp))
                                                .clickable(enabled = !isSavingBoard) {
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                    WorkspaceBoardDraftStore.clear(activeHostId, workspace.workspaceId)
                                                    draftIndicatorTick += 1L
                                                    isEditingBoard = false
                                                    casConflictRevision = null
                                                    casConflictRemoteContent = ""
                                                    boardSaveError = null
                                                    boardDraft = board?.content.orEmpty()
                                                }
                                                .padding(horizontal = 6.dp, vertical = 2.dp),
                                        )
                                        val canCasSave = !isSavingBoard && (resolvedStore == null || boardCasSupported)
                                        Text(
                                            text = stringResource(
                                                if (isSavingBoard) R.string.w2_tools_board_saving else R.string.nav_save,
                                            ),
                                            style = typography.metaSemiBold,
                                            color = if (canCasSave) colors.primary else colors.fgMuted,
                                            modifier = Modifier
                                                .clip(RoundedCornerShape(8.dp))
                                                .clickable(enabled = canCasSave) {
                                                    submitBoardSave(workspace.workspaceId, forceOverwrite = false)
                                                }
                                                .padding(horizontal = 6.dp, vertical = 2.dp),
                                        )
                                    } else {
                                        val rawBoardText = board?.content.orEmpty()
                                        if (rawBoardText.isNotEmpty()) {
                                            Box(
                                                modifier = Modifier
                                                    .size(28.dp)
                                                    .clip(CircleShape)
                                                    .clickable {
                                                        val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                                                        cm?.setPrimaryClip(ClipData.newPlainText("board_md", rawBoardText))
                                                        haptics.perform(OrbitHapticTier.SELECTION)
                                                        resolvedStore?.showToast(copiedBoardToast)
                                                    },
                                                contentAlignment = Alignment.Center,
                                            ) {
                                                OrbitLucideIcon(
                                                    iconRes = OrbitLucideIcons.Copy,
                                                    contentDescription = stringResource(R.string.nav_copy),
                                                    tint = colors.fgSecondary,
                                                    size = 14.dp,
                                                )
                                            }
                                        }
                                        Text(
                                            text = stringResource(R.string.w2_tools_board_edit),
                                            style = typography.metaSemiBold,
                                            color = colors.primary,
                                            modifier = Modifier
                                                .clip(RoundedCornerShape(8.dp))
                                                .clickable { beginBoardEdit(workspace.workspaceId) }
                                                .padding(horizontal = 6.dp, vertical = 2.dp),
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
                                            .background(colors.warning.copy(alpha = if (colors.isDark) 0.16f else 0.10f), bannerShape)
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
                                        )
                                    }
                                }

                                // Optimistic CAS Conflict Resolution Card (`Reload & Merge` / `Force Overwrite`) (`H-43`)
                                casConflictRevision?.let { remoteRev ->
                                    val conflictShape = RoundedCornerShape(10.dp)
                                    Column(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .clip(conflictShape)
                                            .background(
                                                colors.dangerRemoved.copy(alpha = if (colors.isDark) 0.16f else 0.10f),
                                                conflictShape,
                                            )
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
                                            style = typography.meta,
                                            color = colors.fgPrimary,
                                        )
                                        Row(horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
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
                                            )
                                            GitPillButton(
                                                label = stringResource(R.string.w2_tools_board_cas_force_overwrite),
                                                destructive = true,
                                                enabled = !isSavingBoard,
                                                onClick = { submitBoardSave(workspace.workspaceId, forceOverwrite = true) },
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
                                    Box(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .heightIn(min = 200.dp)
                                            .clip(RoundedCornerShape(10.dp))
                                            .background(colors.code)
                                            .border(OrbitSpacing.hairline, colors.hairline, RoundedCornerShape(10.dp))
                                            .padding(10.dp),
                                    ) {
                                        BasicTextField(
                                            value = boardDraft,
                                            onValueChange = { next ->
                                                boardDraft = next
                                                WorkspaceBoardDraftStore.put(
                                                    activeHostId,
                                                    workspace.workspaceId,
                                                    next,
                                                    editBaseRevision,
                                                )
                                                draftIndicatorTick += 1L
                                            },
                                            enabled = !isSavingBoard,
                                            textStyle = typography.code.copy(color = colors.fgPrimary),
                                            cursorBrush = SolidColor(colors.primary),
                                            modifier = Modifier.fillMaxWidth(),
                                        )
                                    }
                                } else {
                                    val raw = board?.content?.trim().orEmpty()
                                    if (raw.isEmpty()) {
                                        Text(
                                            text = stringResource(R.string.w2_tools_board_empty),
                                            style = typography.subhead,
                                            color = colors.fgMuted,
                                        )
                                    } else {
                                        val blocks = remember(raw) {
                                            runCatching { parseMarkdownPreview(raw, false) }.getOrDefault(emptyList())
                                        }
                                        MarkdownBlocks(blocks = blocks, fallbackText = raw)
                                    }
                                }
                            }
                        }
                    }

                    // 5. Sibling Peers Roster Card
                    item(key = "peers_roster") {
                        OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    Text(
                                        text = stringResource(R.string.w2_tools_board_peers_section, peers.size),
                                        style = typography.metaSemiBold,
                                        color = colors.fgMuted,
                                        modifier = Modifier.weight(1f),
                                    )
                                    Row(
                                        modifier = Modifier
                                            .clip(RoundedCornerShape(8.dp))
                                            .clickable {
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                showAddPeerForm = !showAddPeerForm
                                            }
                                            .padding(horizontal = 6.dp, vertical = 2.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(3.dp),
                                    ) {
                                        OrbitLucideIcon(
                                            iconRes = if (showAddPeerForm) OrbitLucideIcons.X else OrbitLucideIcons.Plus,
                                            contentDescription = null,
                                            tint = colors.primary,
                                            size = 14.dp,
                                        )
                                        Text(
                                            text = stringResource(
                                                if (showAddPeerForm) R.string.nav_cancel else R.string.w2_tools_board_add_peer,
                                            ),
                                            style = typography.metaSemiBold,
                                            color = colors.primary,
                                        )
                                    }
                                }

                                AnimatedVisibility(visible = showAddPeerForm) {
                                    Column(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .clip(RoundedCornerShape(10.dp))
                                            .background(colors.code)
                                            .border(OrbitSpacing.hairline, colors.hairline, RoundedCornerShape(10.dp))
                                            .padding(OrbitSpacing.sm),
                                        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                    ) {
                                        BasicTextField(
                                            value = peerHandleDraft,
                                            onValueChange = { peerHandleDraft = it },
                                            singleLine = true,
                                            textStyle = typography.code.copy(color = colors.fgPrimary),
                                            cursorBrush = SolidColor(colors.primary),
                                            modifier = Modifier.fillMaxWidth(),
                                            decorationBox = { inner ->
                                                if (peerHandleDraft.isEmpty()) {
                                                    Text(
                                                        text = stringResource(R.string.w2_tools_board_peer_handle_hint),
                                                        style = typography.code,
                                                        color = colors.fgMuted,
                                                    )
                                                }
                                                inner()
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
                                                .heightIn(min = 56.dp),
                                            decorationBox = { inner ->
                                                if (peerPromptDraft.isEmpty()) {
                                                    Text(
                                                        text = stringResource(R.string.w2_tools_board_peer_prompt_hint),
                                                        style = typography.subhead,
                                                        color = colors.fgMuted,
                                                    )
                                                }
                                                inner()
                                            },
                                        )
                                        Row(
                                            modifier = Modifier.fillMaxWidth(),
                                            verticalAlignment = Alignment.CenterVertically,
                                        ) {
                                            Text(
                                                text = stringResource(R.string.w2_tools_board_peer_worktree),
                                                style = typography.meta,
                                                color = colors.fgSecondary,
                                                modifier = Modifier.weight(1f),
                                            )
                                            Switch(
                                                checked = peerWorktree,
                                                onCheckedChange = { peerWorktree = it },
                                                colors = SwitchDefaults.colors(checkedTrackColor = colors.directAdded),
                                            )
                                        }
                                        val canSpawn = peerPromptDraft.isNotBlank()
                                        Box(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .heightIn(min = 38.dp)
                                                .clip(CircleShape)
                                                .background(if (canSpawn) colors.primary else colors.fgMuted.copy(alpha = 0.25f))
                                                .clickable(enabled = canSpawn) {
                                                    haptics.perform(OrbitHapticTier.ACTION)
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
                                            contentAlignment = Alignment.Center,
                                        ) {
                                            Text(
                                                text = stringResource(R.string.w2_tools_board_spawn_peer),
                                                style = typography.metaSemiBold,
                                                color = colors.onPrimary,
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
                                                .clip(RoundedCornerShape(10.dp))
                                                .clickable {
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                    onSelectPeer(peer.agentId)
                                                    onDismiss()
                                                }
                                                .padding(vertical = 8.dp),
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
                                                    val displayName = peer.handle?.takeIf { it.isNotBlank() }?.let { "@$it" }
                                                        ?: peer.title.ifBlank { OrbitFormatters.providerLabel(peer.provider) }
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
                                                                .background(colors.relay.copy(alpha = 0.16f), CircleShape)
                                                                .padding(horizontal = 6.dp, vertical = 1.dp),
                                                        ) {
                                                            Text(
                                                                text = stringResource(R.string.w2_tools_board_peer_current),
                                                                style = typography.metaSemiBold,
                                                                color = colors.relay,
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

                    // 6. Collapsible Activity Timeline
                    item(key = "activity_timeline") {
                        OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clickable {
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            isTimelineExpanded = !isTimelineExpanded
                                        },
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    Text(
                                        text = stringResource(R.string.w2_tools_board_timeline_section, events.size),
                                        style = typography.metaSemiBold,
                                        color = colors.fgMuted,
                                        modifier = Modifier.weight(1f),
                                    )
                                    Text(
                                        text = stringResource(
                                            if (isTimelineExpanded) R.string.w2_tools_board_hide
                                            else R.string.w2_tools_board_show,
                                        ),
                                        style = typography.metaMedium,
                                        color = colors.fgSecondary,
                                    )
                                }

                                AnimatedVisibility(visible = isTimelineExpanded) {
                                    if (events.isEmpty()) {
                                        Text(
                                            text = stringResource(R.string.w2_tools_board_timeline_empty),
                                            style = typography.meta,
                                            color = colors.fgMuted,
                                        )
                                    } else {
                                        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                            events.asReversed().take(25).forEach { ev ->
                                                Row(
                                                    verticalAlignment = Alignment.Top,
                                                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                                                ) {
                                                    OrbitLucideIcon(
                                                        iconRes = workspaceEventLucideIcon(ev.kind),
                                                        contentDescription = null,
                                                        tint = if (ev.kind == FfiWorkspaceEventKind.CONFLICT_WARNING) {
                                                            colors.warning
                                                        } else {
                                                            colors.fgMuted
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
                                                            style = typography.meta,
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
            style = OrbitTheme.typography.metaMedium,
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
    FfiWorkspaceEventKind.WORKSPACE_MERGED -> OrbitLucideIcons.GitCompareArrows
}
