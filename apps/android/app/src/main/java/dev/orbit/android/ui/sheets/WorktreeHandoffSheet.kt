package dev.orbit.android.ui.sheets

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.ModalBottomSheetProperties
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SheetValue
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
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
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitScopedOutcome
import dev.orbit.android.store.runScopedCoreRpc
import dev.orbit.android.ui.shell.formatCompactHostCardLabel
import dev.orbit.android.ui.theme.OrbitGroupedInsetCard
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import uniffi.orbit_ffi_uniffi.FfiExecuteWorktreeHandoffRequest
import uniffi.orbit_ffi_uniffi.FfiPreviewWorktreeHandoffRequest
import uniffi.orbit_ffi_uniffi.FfiWorktreeHandoffDirection
import uniffi.orbit_ffi_uniffi.FfiWorktreeHandoffMode
import uniffi.orbit_ffi_uniffi.FfiWorktreeHandoffOutcome
import uniffi.orbit_ffi_uniffi.FfiWorktreeHandoffPreview

private data class WorktreeHandoffGuardState(
    val hasConflicts: Boolean,
    val hasHardBlocker: Boolean,
    val hasUntrackedConflict: Boolean,
    val canOfferThreeWay: Boolean,
    val canExecute: Boolean,
)

/**
 * Exact parity with HarmonyOS `evaluateWorktreeHandoffGuards` & Desktop `worktree-handoff-modal.tsx`:
 * - Hard blocker (`!canApplyCleanly && conflicts.isEmpty()`) always blocks execution.
 * - Untracked file conflict (`files.any { it.isUntracked && it.hasConflict }`) cannot be resolved by `--3way`.
 * - Only tracked conflicts with no hard blocker can opt into `allowThreeWay`.
 */
private fun evaluateWorktreeHandoffGuards(
    preview: FfiWorktreeHandoffPreview?,
    direction: FfiWorktreeHandoffDirection,
    allowThreeWay: Boolean,
    loadingPreview: Boolean,
    executing: Boolean,
): WorktreeHandoffGuardState {
    if (preview == null) {
        return WorktreeHandoffGuardState(
            hasConflicts = false,
            hasHardBlocker = false,
            hasUntrackedConflict = false,
            canOfferThreeWay = false,
            canExecute = false,
        )
    }
    val hasConflicts = preview.conflicts.isNotEmpty()
    val hasHardBlocker = !preview.canApplyCleanly && preview.conflicts.isEmpty()
    val hasUntrackedConflict = preview.files.any { it.isUntracked && it.hasConflict }
    val canOfferThreeWay = hasConflicts && !hasUntrackedConflict && !hasHardBlocker
    val creatingNewWorktree = direction == FfiWorktreeHandoffDirection.LOCAL_TO_WORKTREE
    val hasTransferableWork = preview.files.isNotEmpty() || creatingNewWorktree
    val canExecute = !loadingPreview &&
        !executing &&
        !hasHardBlocker &&
        !hasUntrackedConflict &&
        hasTransferableWork &&
        (!hasConflicts || (canOfferThreeWay && allowThreeWay))
    return WorktreeHandoffGuardState(
        hasConflicts = hasConflicts,
        hasHardBlocker = hasHardBlocker,
        hasUntrackedConflict = hasUntrackedConflict,
        canOfferThreeWay = canOfferThreeWay,
        canExecute = canExecute,
    )
}

/**
 * Bidirectional Git Worktree <-> Local Handoff Sheet (`H-34`, `H-44`, `H-47`, `H-59`).
 * Strictly scoped to `(hostId, workspaceId, sourceAgentId)` via `OrbitHostRequestScope` and
 * monotonic request sequence counters so host/workspace switches never leak stale previews.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun WorktreeHandoffSheet(
    hostId: String?,
    workspaceId: String?,
    sourceAgentId: String? = null,
    cwd: String = "",
    workspaceTitle: String = "",
    store: OrbitAndroidStore,
    onCompleted: ((FfiWorktreeHandoffOutcome) -> Unit)? = null,
    onDismiss: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val context = LocalContext.current
    val keyboardController = LocalSoftwareKeyboardController.current
    val scope = rememberCoroutineScope()

    val cleanHost = hostId?.trim().orEmpty()
    val cleanWs = workspaceId?.trim().orEmpty()

    var direction by remember(hostId, workspaceId) {
        mutableStateOf(FfiWorktreeHandoffDirection.WORKTREE_TO_LOCAL)
    }
    var mode by remember(hostId, workspaceId) { mutableStateOf(FfiWorktreeHandoffMode.APPLY) }
    var includeCommitted by remember(hostId, workspaceId) { mutableStateOf(true) }
    var allowThreeWay by remember(hostId, workspaceId) { mutableStateOf(false) }
    var branchInput by remember(hostId, workspaceId) { mutableStateOf("") }

    var preview by remember(hostId, workspaceId) { mutableStateOf<FfiWorktreeHandoffPreview?>(null) }
    var outcome by remember(hostId, workspaceId) { mutableStateOf<FfiWorktreeHandoffOutcome?>(null) }
    var loadingPreview by remember(hostId, workspaceId) { mutableStateOf(false) }
    var executing by remember(hostId, workspaceId) { mutableStateOf(false) }
    var errorMessage by remember(hostId, workspaceId) { mutableStateOf<String?>(null) }
    var previewSeq by remember(hostId, workspaceId) { mutableLongStateOf(0L) }
    var executeSeq by remember(hostId, workspaceId) { mutableLongStateOf(0L) }
    var refreshTrigger by remember(hostId, workspaceId) { mutableLongStateOf(0L) }

    // Guard drag-down & scrim-tap dismissal while a handoff RPC is executing so Material 3
    // never animates `sheetState` to `Hidden` behind a stuck scrim (P0 A21-01).
    val isExecuting by rememberUpdatedState(executing)
    val sheetState = rememberModalBottomSheetState(
        skipPartiallyExpanded = true,
        confirmValueChange = { target ->
            !isExecuting || target != SheetValue.Hidden
        },
    )
    var hasBeenVisible by remember { mutableStateOf(false) }
    LaunchedEffect(sheetState.isVisible) {
        if (sheetState.isVisible) {
            hasBeenVisible = true
        }
    }
    LaunchedEffect(hasBeenVisible, executing, sheetState.currentValue) {
        if (hasBeenVisible && executing && sheetState.currentValue == SheetValue.Hidden) {
            runCatching { sheetState.show() }
        }
    }

    val compactHostLabelFlow = remember(store, cleanHost) {
        store.state
            .map { snap ->
                if (cleanHost.isEmpty() || snap.hosts.size <= 1) {
                    null
                } else {
                    snap.hosts.firstOrNull { it.hostId == cleanHost }
                        ?.let { formatCompactHostCardLabel(it, snap.hosts) }
                        ?.takeIf { it.isNotBlank() }
                }
            }
            .distinctUntilChanged()
    }
    val compactHostLabel by compactHostLabelFlow.collectAsStateWithLifecycle(initialValue = null)

    val baseSubtitle = remember(workspaceTitle, cwd) {
        workspaceTitle.trim().ifBlank { OrbitFormatters.shortPath(cwd) }
    }
    val headerSubtitle = remember(compactHostLabel, baseSubtitle) {
        when {
            !compactHostLabel.isNullOrBlank() && baseSubtitle.isNotBlank() -> "$compactHostLabel · $baseSubtitle"
            baseSubtitle.isNotBlank() -> baseSubtitle
            else -> compactHostLabel
        }
    }

    val guard = remember(preview, direction, allowThreeWay, loadingPreview, executing) {
        evaluateWorktreeHandoffGuards(
            preview = preview,
            direction = direction,
            allowThreeWay = allowThreeWay,
            loadingPreview = loadingPreview,
            executing = executing,
        )
    }

    val dirToLocalLabel = stringResource(R.string.w2_tools_handoff_dir_to_local)
    val dirToWorktreeLabel = stringResource(R.string.w2_tools_handoff_dir_to_worktree)
    val directionOptions = remember(dirToLocalLabel, dirToWorktreeLabel) {
        listOf(
            FfiWorktreeHandoffDirection.WORKTREE_TO_LOCAL to dirToLocalLabel,
            FfiWorktreeHandoffDirection.LOCAL_TO_WORKTREE to dirToWorktreeLabel,
        )
    }
    val modeApplyLabel = stringResource(R.string.w2_tools_handoff_mode_apply)
    val modeMoveLabel = stringResource(R.string.w2_tools_handoff_mode_move)
    val modeOptions = remember(modeApplyLabel, modeMoveLabel) {
        listOf(
            FfiWorktreeHandoffMode.APPLY to modeApplyLabel,
            FfiWorktreeHandoffMode.MOVE to modeMoveLabel,
        )
    }
    val previewFiles = preview?.files.orEmpty()
    val previewFileKeys = remember(previewFiles) {
        assignStableUniqueKeys(previewFiles) { file -> "handoff_file:${file.path}" }
    }
    val copiedBackupToast = stringResource(R.string.w2_tools_handoff_backup_copied)

    fun dismissIfIdle() {
        if (!isExecuting) {
            keyboardController?.hide()
            onDismiss()
        }
    }

    // Scoped dry-run preview (`previewWorktreeHandoff`)
    LaunchedEffect(hostId, workspaceId, sourceAgentId, direction, includeCommitted, refreshTrigger) {
        if (cleanHost.isEmpty() || cleanWs.isEmpty()) {
            preview = null
            loadingPreview = false
            return@LaunchedEffect
        }
        if (executing) return@LaunchedEffect

        previewSeq += 1L
        val mySeq = previewSeq
        loadingPreview = true
        errorMessage = null
        outcome = null
        allowThreeWay = false

        try {
            val res = store.runScopedCoreRpc(
                hostId = cleanHost,
                fallbackError = "Failed to preview worktree handoff",
            ) { activeCore, resolvedHostId ->
                activeCore.previewWorktreeHandoff(
                    FfiPreviewWorktreeHandoffRequest(
                        hostId = resolvedHostId,
                        workspaceId = cleanWs,
                        sourceAgentId = sourceAgentId?.trim()?.ifEmpty { null },
                        direction = direction,
                        targetWorkspaceId = null,
                        includeCommitted = includeCommitted,
                    ),
                )
            }
            if (mySeq != previewSeq || executing) return@LaunchedEffect
            when (res) {
                is OrbitScopedOutcome.Success -> preview = res.value
                is OrbitScopedOutcome.Failure -> {
                    preview = null
                    errorMessage = res.message
                }
                OrbitScopedOutcome.Stale -> Unit
            }
        } finally {
            if (mySeq == previewSeq) {
                loadingPreview = false
            }
        }
    }

    fun executeHandoff() {
        if (!guard.canExecute || cleanHost.isEmpty() || cleanWs.isEmpty()) return

        keyboardController?.hide()

        // Invalidate any in-flight preview and freeze execution parameters
        previewSeq += 1L
        loadingPreview = false
        executeSeq += 1L
        val myExecSeq = executeSeq
        executing = true
        errorMessage = null

        val frozenDirection = direction
        val frozenMode = mode
        val frozenIncludeCommitted = includeCommitted
        val frozenBranch = branchInput.trim().ifEmpty { null }
        val frozenAllowThreeWay = guard.canOfferThreeWay && allowThreeWay

        scope.launch {
            try {
                val res = store.runScopedCoreRpc(
                    hostId = cleanHost,
                    fallbackError = "Worktree handoff failed",
                ) { activeCore, resolvedHostId ->
                    activeCore.executeWorktreeHandoff(
                        FfiExecuteWorktreeHandoffRequest(
                            hostId = resolvedHostId,
                            workspaceId = cleanWs,
                            sourceAgentId = sourceAgentId?.trim()?.ifEmpty { null },
                            direction = frozenDirection,
                            mode = frozenMode,
                            targetWorkspaceId = null,
                            includeCommitted = frozenIncludeCommitted,
                            branch = frozenBranch,
                            allowThreeWayConflicts = frozenAllowThreeWay,
                        ),
                    )
                }
                if (myExecSeq != executeSeq) return@launch
                when (res) {
                    is OrbitScopedOutcome.Success -> {
                        val result = res.value
                        outcome = result
                        haptics.perform(OrbitHapticTier.SUCCESS)
                        val toast = result.summary.ifBlank {
                            context.getString(
                                if (result.mode == FfiWorktreeHandoffMode.MOVE) {
                                    R.string.w2_tools_handoff_success_move
                                } else {
                                    R.string.w2_tools_handoff_success_apply
                                },
                                result.appliedFiles.toInt(),
                            )
                        }
                        store.showToast(toast)
                        store.refreshSelectedHost()
                        onCompleted?.invoke(result)
                    }
                    is OrbitScopedOutcome.Failure -> {
                        haptics.perform(OrbitHapticTier.WARNING)
                        errorMessage = res.message
                        store.showToast(res.message)
                    }
                    OrbitScopedOutcome.Stale -> Unit
                }
            } finally {
                if (myExecSeq == executeSeq) {
                    executing = false
                }
            }
        }
    }

    ModalBottomSheet(
        onDismissRequest = { dismissIfIdle() },
        sheetState = sheetState,
        containerColor = colors.groupedCanvas,
        contentColor = colors.fgPrimary,
        contentWindowInsets = { WindowInsets(0, 0, 0, 0) },
        properties = ModalBottomSheetProperties(
            securePolicy = SecureFlagPolicy.Inherit,
            shouldDismissOnBackPress = !executing,
        ),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .navigationBarsPadding()
                .imePadding()
                .fillMaxHeight(ORBIT_TOOL_SHEET_HEIGHT_FRACTION),
        ) {
            OrbitToolSheetHeader(
                title = stringResource(R.string.w2_tools_handoff_title),
                subtitle = headerSubtitle,
                subtitleIsCode = true,
                subtitleOverflow = TextOverflow.MiddleEllipsis,
                closeEnabled = !executing,
                onClose = { dismissIfIdle() },
                actions = {
                    OrbitToolSheetIconButton(
                        iconRes = OrbitLucideIcons.RefreshCw,
                        contentDescription = stringResource(R.string.nav_refresh),
                        enabled = !executing && !loadingPreview,
                        iconSize = 15.dp,
                        onClick = {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            keyboardController?.hide()
                            refreshTrigger += 1L
                        },
                    )
                },
            )

            if (cleanHost.isEmpty() || cleanWs.isEmpty()) {
                Box(
                    modifier = Modifier
                        .weight(1f)
                        .fillMaxWidth()
                        .padding(OrbitSpacing.xl),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text = stringResource(R.string.w2_tools_handoff_no_workspace),
                        style = typography.subhead,
                        color = colors.fgMuted,
                    )
                }
            } else {
                LazyColumn(
                    modifier = Modifier
                        .weight(1f)
                        .fillMaxWidth(),
                    contentPadding = PaddingValues(
                        start = OrbitSpacing.lg,
                        end = OrbitSpacing.lg,
                        top = OrbitSpacing.md,
                        bottom = OrbitSpacing.lg,
                    ),
                    verticalArrangement = Arrangement.Top,
                ) {
                    // 1. Direction & Mode Controls
                    item(key = "controls", contentType = "controls") {
                        Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                            HandoffSegmentedRow(
                                options = directionOptions,
                                selected = direction,
                                enabled = !executing,
                                onSelect = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    direction = it
                                },
                            )
                            HandoffSegmentedRow(
                                options = modeOptions,
                                selected = mode,
                                enabled = !executing,
                                onSelect = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    mode = it
                                },
                            )
                        }
                    }

                    // 2. Options Card (Include Committed + Optional New Branch for Local -> Worktree)
                    item(key = "options", contentType = "options") {
                        OrbitGroupedInsetCard(
                            modifier = Modifier.padding(top = OrbitSpacing.md),
                            contentPadding = PaddingValues(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
                        ) {
                            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .heightIn(min = OrbitSpacing.touchTarget)
                                        .clip(RoundedCornerShape(8.dp))
                                        .toggleable(
                                            value = includeCommitted,
                                            enabled = !executing,
                                            role = Role.Switch,
                                            onValueChange = {
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                includeCommitted = it
                                            },
                                        )
                                        .padding(vertical = 4.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                ) {
                                    Text(
                                        text = stringResource(R.string.w2_tools_handoff_include_committed),
                                        style = typography.subhead,
                                        color = colors.fgPrimary,
                                        modifier = Modifier.weight(1f),
                                    )
                                    Switch(
                                        checked = includeCommitted,
                                        onCheckedChange = null,
                                        enabled = !executing,
                                    )
                                }
                                if (direction == FfiWorktreeHandoffDirection.LOCAL_TO_WORKTREE) {
                                    val fieldShape = RoundedCornerShape(10.dp)
                                    val branchPlaceholder = stringResource(R.string.w2_tools_handoff_branch_placeholder)
                                    Box(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .padding(bottom = OrbitSpacing.xs)
                                            .heightIn(min = 44.dp)
                                            .clip(fieldShape)
                                            .background(colors.code, fieldShape)
                                            .border(OrbitSpacing.hairline, colors.hairline, fieldShape)
                                            .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                                        contentAlignment = Alignment.CenterStart,
                                    ) {
                                        if (branchInput.isEmpty()) {
                                            Text(
                                                text = branchPlaceholder,
                                                style = typography.code,
                                                color = colors.fgMuted,
                                                maxLines = 1,
                                                overflow = TextOverflow.Ellipsis,
                                            )
                                        }
                                        BasicTextField(
                                            value = branchInput,
                                            onValueChange = { branchInput = it },
                                            singleLine = true,
                                            enabled = !executing,
                                            textStyle = typography.code.copy(color = colors.fgPrimary),
                                            cursorBrush = SolidColor(colors.primary),
                                            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                                            keyboardActions = KeyboardActions(
                                                onDone = { keyboardController?.hide() },
                                            ),
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .semantics {
                                                    contentDescription = branchPlaceholder
                                                },
                                        )
                                    }
                                }
                            }
                        }
                    }

                    // 3. Dry-Run Preview / Loading / Error Card
                    item(key = "preview_status", contentType = "preview_status") {
                        val currentPreview = preview
                        val topSpacerModifier = Modifier.padding(top = OrbitSpacing.md)
                        when {
                            loadingPreview -> OrbitGroupedInsetCard(
                                modifier = topSpacerModifier,
                                contentPadding = PaddingValues(OrbitSpacing.lg),
                            ) {
                                Row(
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                ) {
                                    CircularProgressIndicator(
                                        modifier = Modifier.size(16.dp),
                                        strokeWidth = 2.dp,
                                        color = colors.fgSecondary,
                                    )
                                    Text(
                                        text = stringResource(R.string.w2_tools_handoff_preview_loading),
                                        style = typography.subhead,
                                        color = colors.fgSecondary,
                                    )
                                }
                            }
                            errorMessage != null -> {
                                val errShape = RoundedCornerShape(14.dp)
                                Row(
                                    modifier = topSpacerModifier
                                        .fillMaxWidth()
                                        .clip(errShape)
                                        .background(colors.dangerBg, errShape)
                                        .border(OrbitSpacing.hairline, colors.dangerRemoved.copy(alpha = 0.45f), errShape)
                                        .padding(OrbitSpacing.md),
                                    verticalAlignment = Alignment.Top,
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.TriangleAlert,
                                        contentDescription = null,
                                        tint = colors.dangerRemoved,
                                        size = 16.dp,
                                        modifier = Modifier.padding(top = 2.dp),
                                    )
                                    Text(
                                        text = errorMessage.orEmpty(),
                                        style = typography.subhead,
                                        color = colors.dangerRemoved,
                                        modifier = Modifier.weight(1f),
                                    )
                                }
                            }
                            currentPreview != null -> {
                                val p = currentPreview
                                OrbitGroupedInsetCard(
                                    modifier = topSpacerModifier,
                                    contentPadding = PaddingValues(OrbitSpacing.md),
                                ) {
                                    Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                                        Row(
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                                        ) {
                                            OrbitLucideIcon(
                                                iconRes = OrbitLucideIcons.ArrowLeftRight,
                                                contentDescription = null,
                                                tint = colors.fgSecondary,
                                                size = 14.dp,
                                            )
                                            Text(
                                                text = "${OrbitFormatters.shortPath(p.sourceCwd)} → ${OrbitFormatters.shortPath(p.targetCwd)}",
                                                style = typography.subheadSemiBold,
                                                color = colors.fgPrimary,
                                                maxLines = 1,
                                                overflow = TextOverflow.MiddleEllipsis,
                                                modifier = Modifier.weight(1f),
                                            )
                                        }
                                        Text(
                                            text = stringResource(
                                                R.string.w2_tools_handoff_commits_stat,
                                                p.commitCount.toInt(),
                                                p.totalInsertions.toInt(),
                                                p.totalDeletions.toInt(),
                                            ),
                                            style = typography.code.copy(fontFeatureSettings = "tnum"),
                                            color = colors.fgMuted,
                                        )

                                        // Guard status / Conflict warnings / --3way opt-in
                                        when {
                                            guard.hasHardBlocker -> HandoffStatusBanner(
                                                text = stringResource(R.string.w2_tools_handoff_hard_blocker),
                                                tint = colors.dangerRemoved,
                                                containerColor = colors.dangerBg,
                                            )
                                            guard.hasUntrackedConflict -> HandoffStatusBanner(
                                                text = stringResource(R.string.w2_tools_handoff_conflicts_warning, p.conflicts.size) +
                                                    "\n" + stringResource(R.string.w2_tools_handoff_untracked_conflict),
                                                tint = colors.dangerRemoved,
                                                containerColor = colors.dangerBg,
                                            )
                                            guard.hasConflicts -> {
                                                val warnShape = RoundedCornerShape(10.dp)
                                                Column(
                                                    modifier = Modifier
                                                        .fillMaxWidth()
                                                        .clip(warnShape)
                                                        .background(colors.dangerBg, warnShape)
                                                        .padding(OrbitSpacing.sm),
                                                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                                ) {
                                                    Text(
                                                        text = stringResource(
                                                            R.string.w2_tools_handoff_conflicts_warning,
                                                            p.conflicts.size,
                                                        ),
                                                        style = typography.subheadSemiBold.copy(fontFeatureSettings = "tnum"),
                                                        color = colors.dangerRemoved,
                                                    )
                                                    if (guard.canOfferThreeWay) {
                                                        Row(
                                                            modifier = Modifier
                                                                .fillMaxWidth()
                                                                .heightIn(min = OrbitSpacing.touchTarget)
                                                                .clip(RoundedCornerShape(8.dp))
                                                                .toggleable(
                                                                    value = allowThreeWay,
                                                                    enabled = !executing,
                                                                    role = Role.Switch,
                                                                    onValueChange = {
                                                                        haptics.perform(OrbitHapticTier.SELECTION)
                                                                        allowThreeWay = it
                                                                    },
                                                                )
                                                                .padding(vertical = 4.dp),
                                                            verticalAlignment = Alignment.CenterVertically,
                                                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                                        ) {
                                                            Text(
                                                                text = stringResource(R.string.w2_tools_handoff_allow_three_way),
                                                                style = typography.meta,
                                                                color = colors.fgPrimary,
                                                                modifier = Modifier.weight(1f),
                                                            )
                                                            Switch(
                                                                checked = allowThreeWay,
                                                                onCheckedChange = null,
                                                                enabled = !executing,
                                                                colors = SwitchDefaults.colors(
                                                                    checkedTrackColor = colors.dangerRemoved,
                                                                    checkedThumbColor = MaterialTheme.colorScheme.onError,
                                                                ),
                                                            )
                                                        }
                                                    }
                                                }
                                            }
                                            p.canApplyCleanly && (p.files.isNotEmpty() || direction == FfiWorktreeHandoffDirection.LOCAL_TO_WORKTREE) -> {
                                                HandoffStatusBanner(
                                                    text = stringResource(R.string.w2_tools_handoff_clean_preview, p.files.size),
                                                    tint = colors.directAdded,
                                                    containerColor = colors.successBg,
                                                )
                                            }
                                            else -> {
                                                Text(
                                                    text = stringResource(R.string.w2_tools_handoff_empty_preview),
                                                    style = typography.meta,
                                                    color = colors.fgMuted,
                                                )
                                            }
                                        }

                                        if (p.targetDirty) {
                                            Text(
                                                text = stringResource(R.string.w2_tools_handoff_target_dirty),
                                                style = typography.meta,
                                                color = colors.warning,
                                            )
                                        }

                                        p.warning?.takeIf { it.isNotBlank() }?.let { warn ->
                                            Text(
                                                text = warn,
                                                style = typography.meta,
                                                color = colors.warning,
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // 4. Virtualized Changed Files List
                    if (!loadingPreview && previewFiles.isNotEmpty()) {
                        item(key = "changed_files_header", contentType = "section_header") {
                            OrbitToolSheetSectionHeader(
                                title = stringResource(R.string.w2_tools_handoff_files_section, previewFiles.size),
                                modifier = Modifier.padding(top = OrbitSpacing.md, bottom = 6.dp),
                            )
                        }
                        itemsIndexed(
                            items = previewFiles,
                            key = { idx, _ -> previewFileKeys[idx] },
                            contentType = { _, _ -> "handoff_file_row" },
                        ) { idx, file ->
                            OrbitToolSheetGroupedSlice(
                                index = idx,
                                count = previewFiles.size,
                                dividerStartInset = OrbitSpacing.md,
                            ) {
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .heightIn(min = 40.dp)
                                        .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                ) {
                                    Text(
                                        text = file.status,
                                        style = typography.codeMedium,
                                        color = if (file.hasConflict) colors.dangerRemoved else colors.primary,
                                        maxLines = 1,
                                        modifier = Modifier.widthIn(min = 24.dp),
                                    )
                                    Text(
                                        text = file.path,
                                        style = typography.code,
                                        color = colors.fgPrimary,
                                        maxLines = 1,
                                        overflow = TextOverflow.MiddleEllipsis,
                                        modifier = Modifier.weight(1f),
                                    )
                                    if (file.insertions > 0u) {
                                        Text(
                                            text = "+${file.insertions}",
                                            style = typography.metaMedium.copy(fontFeatureSettings = "tnum"),
                                            color = colors.directAdded,
                                            maxLines = 1,
                                        )
                                    }
                                    if (file.deletions > 0u) {
                                        Text(
                                            text = "-${file.deletions}",
                                            style = typography.metaMedium.copy(fontFeatureSettings = "tnum"),
                                            color = colors.dangerRemoved,
                                            maxLines = 1,
                                        )
                                    }
                                }
                            }
                        }
                    }

                    // 5. Execution Result + Backup Ref Card
                    outcome?.let { done ->
                        item(key = "handoff_outcome", contentType = "outcome") {
                            val okShape = RoundedCornerShape(14.dp)
                            Column(
                                modifier = Modifier
                                    .padding(top = OrbitSpacing.md)
                                    .fillMaxWidth()
                                    .clip(okShape)
                                    .background(colors.successBg, okShape)
                                    .border(OrbitSpacing.hairline, colors.directAdded.copy(alpha = 0.4f), okShape)
                                    .padding(OrbitSpacing.md),
                                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                            ) {
                                Row(
                                    verticalAlignment = Alignment.Top,
                                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.CircleCheck,
                                        contentDescription = null,
                                        tint = colors.directAdded,
                                        size = 16.dp,
                                        modifier = Modifier.padding(top = 2.dp),
                                    )
                                    Text(
                                        text = done.summary.ifBlank {
                                            stringResource(
                                                if (done.mode == FfiWorktreeHandoffMode.MOVE) {
                                                    R.string.w2_tools_handoff_success_move
                                                } else {
                                                    R.string.w2_tools_handoff_success_apply
                                                },
                                                done.appliedFiles.toInt(),
                                            )
                                        },
                                        style = typography.subheadSemiBold.copy(fontFeatureSettings = "tnum"),
                                        color = colors.directAdded,
                                        modifier = Modifier.weight(1f),
                                    )
                                }
                                done.backupRef?.takeIf { it.isNotBlank() }?.let { backupRef ->
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .minimumInteractiveComponentSize()
                                            .clip(RoundedCornerShape(8.dp))
                                            .clickable(role = Role.Button) {
                                                val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                                                cm?.setPrimaryClip(ClipData.newPlainText("backup_ref", backupRef))
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                store.showToast(copiedBackupToast)
                                            }
                                            .padding(horizontal = 6.dp, vertical = 6.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                                    ) {
                                        Text(
                                            text = stringResource(R.string.w2_tools_handoff_backup_ref, backupRef),
                                            style = typography.code,
                                            color = colors.fgSecondary,
                                            maxLines = 1,
                                            overflow = TextOverflow.MiddleEllipsis,
                                            modifier = Modifier.weight(1f),
                                        )
                                        OrbitLucideIcon(
                                            iconRes = OrbitLucideIcons.Copy,
                                            contentDescription = stringResource(R.string.nav_copy),
                                            tint = colors.fgMuted,
                                            size = 13.dp,
                                        )
                                    }
                                }
                            }
                        }
                    }
                }

                // Sticky Bottom Action Bar
                HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .background(colors.groupedCanvas)
                        .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.md),
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    OutlinedButton(
                        onClick = {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            dismissIfIdle()
                        },
                        enabled = !executing,
                        shape = CircleShape,
                        border = BorderStroke(OrbitSpacing.hairline, colors.borderDefault),
                        colors = ButtonDefaults.outlinedButtonColors(
                            containerColor = colors.elevated,
                            contentColor = colors.fgSecondary,
                            disabledContainerColor = colors.elevated.copy(alpha = 0.6f),
                            disabledContentColor = colors.fgMuted.copy(alpha = 0.5f),
                        ),
                        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 10.dp),
                        modifier = Modifier
                            .weight(1f)
                            .heightIn(min = OrbitSpacing.touchTarget),
                    ) {
                        Text(
                            text = stringResource(R.string.nav_cancel),
                            style = typography.subheadMedium,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }

                    Button(
                        onClick = {
                            haptics.perform(OrbitHapticTier.ACTION)
                            executeHandoff()
                        },
                        enabled = guard.canExecute,
                        shape = CircleShape,
                        colors = ButtonDefaults.buttonColors(
                            containerColor = colors.primary,
                            contentColor = colors.onPrimary,
                            disabledContainerColor = colors.subtleFill,
                            disabledContentColor = colors.fgMuted,
                        ),
                        contentPadding = PaddingValues(horizontal = 16.dp, vertical = 10.dp),
                        modifier = Modifier
                            .weight(1.65f)
                            .heightIn(min = OrbitSpacing.touchTarget),
                    ) {
                        if (executing) {
                            CircularProgressIndicator(
                                modifier = Modifier.size(14.dp),
                                strokeWidth = 1.8.dp,
                                color = colors.fgMuted,
                            )
                            Spacer(modifier = Modifier.width(8.dp))
                        }
                        Text(
                            text = stringResource(
                                when {
                                    executing -> R.string.w2_tools_handoff_executing
                                    mode == FfiWorktreeHandoffMode.MOVE -> R.string.w2_tools_handoff_execute_move
                                    else -> R.string.w2_tools_handoff_execute_apply
                                },
                            ),
                            style = typography.subheadSemiBold,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun <T> HandoffSegmentedRow(
    options: List<Pair<T, String>>,
    selected: T,
    enabled: Boolean,
    onSelect: (T) -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val activeContainer = if (colors.isDark) colors.tonalContainerHigh else colors.elevated
    val segColors = SegmentedButtonDefaults.colors(
        activeContainerColor = activeContainer,
        activeContentColor = colors.fgPrimary,
        activeBorderColor = colors.borderStrong,
        inactiveContainerColor = colors.surfaceRecessed,
        inactiveContentColor = colors.fgSecondary,
        inactiveBorderColor = colors.hairline,
        disabledActiveContainerColor = activeContainer.copy(alpha = 0.6f),
        disabledActiveContentColor = colors.fgMuted,
        disabledActiveBorderColor = colors.hairline,
        disabledInactiveContainerColor = colors.surfaceRecessed.copy(alpha = 0.6f),
        disabledInactiveContentColor = colors.fgMuted.copy(alpha = 0.6f),
        disabledInactiveBorderColor = colors.hairline,
    )

    SingleChoiceSegmentedButtonRow(
        modifier = Modifier.fillMaxWidth(),
    ) {
        options.forEachIndexed { index, (value, label) ->
            val active = value == selected
            SegmentedButton(
                selected = active,
                onClick = { onSelect(value) },
                enabled = enabled,
                shape = SegmentedButtonDefaults.itemShape(index = index, count = options.size),
                colors = segColors,
                icon = {},
                modifier = Modifier.heightIn(min = OrbitSpacing.touchTarget),
            ) {
                Text(
                    text = label,
                    style = if (active) typography.metaSemiBold else typography.metaMedium,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}

@Composable
private fun HandoffStatusBanner(
    text: String,
    tint: Color,
    containerColor: Color,
) {
    val shape = RoundedCornerShape(10.dp)
    Box(
        modifier = Modifier
            .fillMaxWidth()
            .clip(shape)
            .background(containerColor, shape)
            .padding(OrbitSpacing.sm),
    ) {
        Text(
            text = text,
            style = OrbitTheme.typography.metaMedium.copy(fontFeatureSettings = "tnum"),
            color = tint,
        )
    }
}
