package dev.orbit.android.ui.sheets

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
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
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitScopedOutcome
import dev.orbit.android.store.runScopedCoreRpc
import dev.orbit.android.ui.theme.OrbitGroupedInsetCard
import dev.orbit.android.ui.theme.OrbitGroupedSectionHeader
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.rememberOrbitHaptics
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
    val scope = rememberCoroutineScope()
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)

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

    val guard = remember(preview, direction, allowThreeWay, loadingPreview, executing) {
        evaluateWorktreeHandoffGuards(
            preview = preview,
            direction = direction,
            allowThreeWay = allowThreeWay,
            loadingPreview = loadingPreview,
            executing = executing,
        )
    }

    val copiedBackupToast = stringResource(R.string.w2_tools_handoff_backup_copied)

    // Scoped dry-run preview (`previewWorktreeHandoff`)
    LaunchedEffect(hostId, workspaceId, sourceAgentId, direction, includeCommitted, refreshTrigger) {
        val cleanHost = hostId?.trim().orEmpty()
        val cleanWs = workspaceId?.trim().orEmpty()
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
        val cleanHost = hostId?.trim().orEmpty()
        val cleanWs = workspaceId?.trim().orEmpty()
        if (!guard.canExecute || cleanHost.isEmpty() || cleanWs.isEmpty()) return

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
        onDismissRequest = { if (!executing) onDismiss() },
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
            // Single-Bar Header
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = OrbitSpacing.lg)
                    .padding(bottom = OrbitSpacing.sm),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                Column(
                    modifier = Modifier.weight(1f),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    Text(
                        text = stringResource(R.string.w2_tools_handoff_title),
                        style = typography.title,
                        color = colors.fgPrimary,
                        maxLines = 1,
                    )
                    val subtitle = workspaceTitle.ifBlank { OrbitFormatters.shortPath(cwd) }
                    if (subtitle.isNotBlank()) {
                        Text(
                            text = subtitle,
                            style = typography.code,
                            color = colors.fgMuted,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
                Box(
                    modifier = Modifier
                        .size(36.dp)
                        .clip(CircleShape)
                        .background(colors.subtleFill, CircleShape)
                        .clickable(enabled = !executing && !loadingPreview) {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            refreshTrigger += 1L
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
                Box(
                    modifier = Modifier
                        .size(36.dp)
                        .clip(CircleShape)
                        .background(colors.subtleFill, CircleShape)
                        .clickable(enabled = !executing) {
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

            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

            if (hostId.isNullOrBlank() || workspaceId.isNullOrBlank()) {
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
                    contentPadding = PaddingValues(OrbitSpacing.lg),
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                ) {
                    // 1. Direction & Mode Controls
                    item(key = "controls") {
                        Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                            HandoffSegmentedRow(
                                options = listOf(
                                    FfiWorktreeHandoffDirection.WORKTREE_TO_LOCAL to
                                        stringResource(R.string.w2_tools_handoff_dir_to_local),
                                    FfiWorktreeHandoffDirection.LOCAL_TO_WORKTREE to
                                        stringResource(R.string.w2_tools_handoff_dir_to_worktree),
                                ),
                                selected = direction,
                                enabled = !executing,
                                onSelect = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    direction = it
                                },
                            )
                            HandoffSegmentedRow(
                                options = listOf(
                                    FfiWorktreeHandoffMode.APPLY to
                                        stringResource(R.string.w2_tools_handoff_mode_apply),
                                    FfiWorktreeHandoffMode.MOVE to
                                        stringResource(R.string.w2_tools_handoff_mode_move),
                                ),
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
                    item(key = "options") {
                        OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    Text(
                                        text = stringResource(R.string.w2_tools_handoff_include_committed),
                                        style = typography.subhead,
                                        color = colors.fgPrimary,
                                        modifier = Modifier.weight(1f),
                                    )
                                    Switch(
                                        checked = includeCommitted,
                                        onCheckedChange = { includeCommitted = it },
                                        enabled = !executing,
                                    )
                                }
                                if (direction == FfiWorktreeHandoffDirection.LOCAL_TO_WORKTREE) {
                                    val fieldShape = RoundedCornerShape(10.dp)
                                    Box(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .heightIn(min = 40.dp)
                                            .clip(fieldShape)
                                            .background(colors.code, fieldShape)
                                            .border(OrbitSpacing.hairline, colors.hairline, fieldShape)
                                            .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                                        contentAlignment = Alignment.CenterStart,
                                    ) {
                                        if (branchInput.isEmpty()) {
                                            Text(
                                                text = stringResource(R.string.w2_tools_handoff_branch_placeholder),
                                                style = typography.code,
                                                color = colors.fgMuted,
                                                maxLines = 1,
                                            )
                                        }
                                        BasicTextField(
                                            value = branchInput,
                                            onValueChange = { branchInput = it },
                                            singleLine = true,
                                            enabled = !executing,
                                            textStyle = typography.code.copy(color = colors.fgPrimary),
                                            cursorBrush = SolidColor(colors.primary),
                                            modifier = Modifier.fillMaxWidth(),
                                        )
                                    }
                                }
                            }
                        }
                    }

                    // 3. Dry-Run Preview / Loading / Error Card
                    item(key = "preview_status") {
                        val currentPreview = preview
                        when {
                            loadingPreview -> OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.lg)) {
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
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clip(errShape)
                                        .background(colors.dangerRemoved.copy(alpha = if (colors.isDark) 0.16f else 0.10f), errShape)
                                        .border(OrbitSpacing.hairline, colors.dangerRemoved.copy(alpha = 0.45f), errShape)
                                        .padding(OrbitSpacing.md),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.TriangleAlert,
                                        contentDescription = null,
                                        tint = colors.dangerRemoved,
                                        size = 16.dp,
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
                                OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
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
                                                overflow = TextOverflow.Ellipsis,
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
                                            style = typography.code,
                                            color = colors.fgMuted,
                                        )

                                        // Guard status / Conflict warnings / --3way opt-in
                                        when {
                                            guard.hasHardBlocker -> HandoffStatusBanner(
                                                text = stringResource(R.string.w2_tools_handoff_hard_blocker),
                                                tint = colors.dangerRemoved,
                                            )
                                            guard.hasUntrackedConflict -> HandoffStatusBanner(
                                                text = stringResource(R.string.w2_tools_handoff_conflicts_warning, p.conflicts.size) +
                                                    "\n" + stringResource(R.string.w2_tools_handoff_untracked_conflict),
                                                tint = colors.dangerRemoved,
                                            )
                                            guard.hasConflicts -> {
                                                val warnShape = RoundedCornerShape(10.dp)
                                                Column(
                                                    modifier = Modifier
                                                        .fillMaxWidth()
                                                        .clip(warnShape)
                                                        .background(
                                                            colors.dangerRemoved.copy(alpha = if (colors.isDark) 0.16f else 0.10f),
                                                            warnShape,
                                                        )
                                                        .padding(OrbitSpacing.sm),
                                                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                                ) {
                                                    Text(
                                                        text = stringResource(
                                                            R.string.w2_tools_handoff_conflicts_warning,
                                                            p.conflicts.size,
                                                        ),
                                                        style = typography.subheadSemiBold,
                                                        color = colors.dangerRemoved,
                                                    )
                                                    if (guard.canOfferThreeWay) {
                                                        Row(
                                                            modifier = Modifier.fillMaxWidth(),
                                                            verticalAlignment = Alignment.CenterVertically,
                                                        ) {
                                                            Text(
                                                                text = stringResource(R.string.w2_tools_handoff_allow_three_way),
                                                                style = typography.meta,
                                                                color = colors.fgPrimary,
                                                                modifier = Modifier.weight(1f),
                                                            )
                                                            Switch(
                                                                checked = allowThreeWay,
                                                                onCheckedChange = { allowThreeWay = it },
                                                                enabled = !executing,
                                                                colors = SwitchDefaults.colors(
                                                                    checkedTrackColor = colors.dangerRemoved,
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

                    // 4. Changed Files List
                    val previewFiles = preview?.files.orEmpty()
                    if (!loadingPreview && previewFiles.isNotEmpty()) {
                        item(key = "changed_files_section") {
                            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs + 2.dp)) {
                                OrbitGroupedSectionHeader(
                                    title = stringResource(R.string.w2_tools_handoff_files_section, previewFiles.size),
                                )
                                OrbitGroupedInsetCard {
                                    previewFiles.forEachIndexed { idx, file ->
                                        Row(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .padding(horizontal = OrbitSpacing.md, vertical = 9.dp),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                        ) {
                                            Text(
                                                text = file.status,
                                                style = typography.codeMedium,
                                                color = if (file.hasConflict) colors.dangerRemoved else colors.primary,
                                                modifier = Modifier.width(22.dp),
                                            )
                                            Text(
                                                text = file.path,
                                                style = typography.code,
                                                color = colors.fgPrimary,
                                                maxLines = 1,
                                                overflow = TextOverflow.Ellipsis,
                                                modifier = Modifier.weight(1f),
                                            )
                                            if (file.insertions > 0u) {
                                                Text(
                                                    text = "+${file.insertions}",
                                                    style = typography.metaMedium,
                                                    color = colors.directAdded,
                                                )
                                            }
                                            if (file.deletions > 0u) {
                                                Text(
                                                    text = "-${file.deletions}",
                                                    style = typography.metaMedium,
                                                    color = colors.dangerRemoved,
                                                )
                                            }
                                        }
                                        if (idx < previewFiles.lastIndex) {
                                            HorizontalDivider(
                                                thickness = OrbitSpacing.hairline,
                                                color = colors.hairline,
                                                modifier = Modifier.padding(horizontal = OrbitSpacing.md),
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // 5. Execution Result + Backup Ref Card
                    outcome?.let { done ->
                        item(key = "handoff_outcome") {
                            val okShape = RoundedCornerShape(14.dp)
                            Column(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(okShape)
                                    .background(colors.directAdded.copy(alpha = if (colors.isDark) 0.16f else 0.10f), okShape)
                                    .border(OrbitSpacing.hairline, colors.directAdded.copy(alpha = 0.4f), okShape)
                                    .padding(OrbitSpacing.md),
                                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                            ) {
                                Row(
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.CircleCheck,
                                        contentDescription = null,
                                        tint = colors.directAdded,
                                        size = 16.dp,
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
                                        style = typography.subheadSemiBold,
                                        color = colors.directAdded,
                                    )
                                }
                                done.backupRef?.takeIf { it.isNotBlank() }?.let { backupRef ->
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .clip(RoundedCornerShape(8.dp))
                                            .clickable {
                                                val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                                                cm?.setPrimaryClip(ClipData.newPlainText("backup_ref", backupRef))
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                store.showToast(copiedBackupToast)
                                            }
                                            .padding(vertical = 2.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                                    ) {
                                        Text(
                                            text = stringResource(R.string.w2_tools_handoff_backup_ref, backupRef),
                                            style = typography.code,
                                            color = colors.fgSecondary,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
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
                ) {
                    Box(
                        modifier = Modifier
                            .weight(1f)
                            .height(OrbitSpacing.touchTarget)
                            .clip(CircleShape)
                            .background(colors.elevated, CircleShape)
                            .border(OrbitSpacing.hairline, colors.hairline, CircleShape)
                            .clickable(enabled = !executing) {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                onDismiss()
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            text = stringResource(R.string.nav_cancel),
                            style = typography.subheadMedium,
                            color = colors.fgSecondary,
                        )
                    }

                    Box(
                        modifier = Modifier
                            .weight(2f)
                            .height(OrbitSpacing.touchTarget)
                            .clip(CircleShape)
                            .background(
                                if (guard.canExecute) colors.primary else colors.subtleFill,
                                CircleShape,
                            )
                            .clickable(enabled = guard.canExecute) {
                                haptics.perform(OrbitHapticTier.ACTION)
                                executeHandoff()
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            text = stringResource(
                                when {
                                    executing -> R.string.w2_tools_handoff_executing
                                    mode == FfiWorktreeHandoffMode.MOVE -> R.string.w2_tools_handoff_execute_move
                                    else -> R.string.w2_tools_handoff_execute_apply
                                },
                            ),
                            style = typography.subheadSemiBold,
                            color = if (guard.canExecute) colors.onPrimary else colors.fgMuted,
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun <T> HandoffSegmentedRow(
    options: List<Pair<T, String>>,
    selected: T,
    enabled: Boolean,
    onSelect: (T) -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val trackShape = RoundedCornerShape(10.dp)
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(trackShape)
            .background(colors.code, trackShape)
            .border(OrbitSpacing.hairline, colors.hairline, trackShape)
            .padding(2.dp),
        horizontalArrangement = Arrangement.spacedBy(2.dp),
    ) {
        options.forEach { (value, label) ->
            val active = value == selected
            val segShape = RoundedCornerShape(8.dp)
            Box(
                modifier = Modifier
                    .weight(1f)
                    .heightIn(min = 36.dp)
                    .clip(segShape)
                    .background(if (active) colors.elevated else Color.Transparent, segShape)
                    .then(
                        if (active) Modifier.border(OrbitSpacing.hairline, colors.hairline, segShape)
                        else Modifier,
                    )
                    .clickable(enabled = enabled) { onSelect(value) }
                    .padding(horizontal = 8.dp, vertical = 6.dp),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = label,
                    style = typography.metaSemiBold,
                    color = if (active) colors.fgPrimary else colors.fgSecondary,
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
) {
    val colors = OrbitTheme.colors
    val shape = RoundedCornerShape(10.dp)
    Box(
        modifier = Modifier
            .fillMaxWidth()
            .clip(shape)
            .background(tint.copy(alpha = if (colors.isDark) 0.16f else 0.10f), shape)
            .padding(OrbitSpacing.sm),
    ) {
        Text(
            text = text,
            style = OrbitTheme.typography.metaMedium,
            color = tint,
        )
    }
}
