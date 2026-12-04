package dev.orbit.android.ui.sheets

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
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
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitScopedOutcome
import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.store.fetchGitReviewForMode
import dev.orbit.android.store.gitDiscardFiles
import dev.orbit.android.store.gitPush
import dev.orbit.android.store.runScopedCoreRpc
import dev.orbit.android.ui.stage.LocalExternalLinkOpener
import dev.orbit.android.ui.stage.OrbitExternalLinkMode
import dev.orbit.android.ui.stage.openExternalLink
import dev.orbit.android.ui.theme.OrbitCompactDropdownMenu
import dev.orbit.android.ui.theme.OrbitGroupedInsetCard
import dev.orbit.android.ui.theme.OrbitGroupedSectionHeader
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitMenuActionRow
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import kotlinx.coroutines.launch
import uniffi.orbit_ffi_uniffi.FfiGitReview
import uniffi.orbit_ffi_uniffi.GitConflictResolution
import uniffi.orbit_ffi_uniffi.GitRebaseStatus

internal fun buildGitPushTerminalCommand(cwd: String): String? {
    val trimmed = cwd.trim()
    if (trimmed.isEmpty() || trimmed.any { it.isISOControl() }) return null
    return when {
        trimmed == "~" -> "git -C ~ push"
        trimmed.startsWith("~/") -> {
            val suffix = trimmed.removePrefix("~/").replace("'", "'\\''")
            "git -C ~/'$suffix' push"
        }
        trimmed.startsWith("/") -> {
            val escaped = trimmed.replace("'", "'\\''")
            "git -C '$escaped' push"
        }
        else -> null
    }
}

/**
 * Strict confirmation gate for destructive `git discard` actions (`H-41`):
 * requires typing either the exact target path or its exact basename, strictly preserving
 * literal trailing spaces (never trims `userInput`).
 */
internal fun matchesGitDiscardConfirmation(targetPath: String, userInput: String): Boolean {
    if (targetPath.isEmpty() || userInput.isEmpty() || targetPath.trim().isEmpty()) {
        return false
    }
    if (userInput == targetPath) return true
    val base = targetPath.substringAfterLast('/')
    return base.isNotEmpty() && userInput == base
}

@Composable
internal fun GitDiscardConfirmDialog(
    targetPath: String,
    initialIncludeUntracked: Boolean,
    busy: Boolean,
    onConfirm: (includeUntracked: Boolean) -> Unit,
    onDismiss: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    var typedInput by remember(targetPath) { mutableStateOf("") }
    var includeUntracked by remember(targetPath, initialIncludeUntracked) {
        mutableStateOf(initialIncludeUntracked)
    }
    val canConfirm = !busy && matchesGitDiscardConfirmation(targetPath, typedInput)

    AlertDialog(
        onDismissRequest = { if (!busy) onDismiss() },
        containerColor = colors.surfaceOverlay,
        titleContentColor = colors.dangerRemoved,
        textContentColor = colors.fgPrimary,
        title = {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.TriangleAlert,
                    contentDescription = null,
                    tint = colors.dangerRemoved,
                    size = 18.dp,
                )
                Text(
                    text = stringResource(R.string.w2_tools_git_discard_title),
                    style = typography.bodySemiBold,
                    color = colors.dangerRemoved,
                )
            }
        },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md)) {
                Text(
                    text = stringResource(R.string.w2_tools_git_discard_warning, targetPath),
                    style = typography.subhead,
                    color = colors.fgSecondary,
                )
                val inputShape = RoundedCornerShape(10.dp)
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = 42.dp)
                        .clip(inputShape)
                        .background(colors.code, inputShape)
                        .border(OrbitSpacing.hairline, colors.borderDefault, inputShape)
                        .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                    contentAlignment = Alignment.CenterStart,
                ) {
                    if (typedInput.isEmpty()) {
                        Text(
                            text = stringResource(R.string.w2_tools_git_discard_input_placeholder),
                            style = typography.code,
                            color = colors.fgMuted,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                    BasicTextField(
                        value = typedInput,
                        onValueChange = { typedInput = it },
                        singleLine = true,
                        enabled = !busy,
                        textStyle = typography.code.copy(color = colors.fgPrimary),
                        cursorBrush = SolidColor(colors.dangerRemoved),
                        modifier = Modifier.fillMaxWidth(),
                    )
                }
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Text(
                        text = stringResource(R.string.w2_tools_git_discard_include_untracked),
                        style = typography.subhead,
                        color = colors.fgSecondary,
                        modifier = Modifier.weight(1f),
                    )
                    Switch(
                        checked = includeUntracked,
                        onCheckedChange = { includeUntracked = it },
                        enabled = !busy,
                        colors = SwitchDefaults.colors(checkedTrackColor = colors.dangerRemoved),
                    )
                }
            }
        },
        confirmButton = {
            TextButton(
                enabled = canConfirm,
                onClick = { onConfirm(includeUntracked) },
            ) {
                Text(
                    text = stringResource(R.string.w2_tools_git_discard_confirm),
                    style = typography.subheadSemiBold,
                    color = if (canConfirm) colors.dangerRemoved else colors.fgMuted,
                )
            }
        },
        dismissButton = {
            TextButton(
                enabled = !busy,
                onClick = onDismiss,
            ) {
                Text(
                    text = stringResource(R.string.nav_cancel),
                    style = typography.subheadMedium,
                    color = colors.fgSecondary,
                )
            }
        },
    )
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun GitWriteSheet(
    ui: OrbitUiState,
    store: OrbitAndroidStore,
    onDiff: () -> Unit,
    onPush: (String) -> Unit,
    onClose: () -> Unit,
) {
    val hostId = ui.selectedHostId
    val cwd = ui.activeCwd
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)

    key(hostId, cwd) {
        var message by rememberSaveable { mutableStateOf("") }
        var amend by rememberSaveable { mutableStateOf(false) }
        var pushRemote by rememberSaveable { mutableStateOf("") }
        var pushBranch by rememberSaveable { mutableStateOf("") }
        var pushSetUpstream by rememberSaveable { mutableStateOf(false) }
        var prTitle by rememberSaveable { mutableStateOf("") }
        var prBody by rememberSaveable { mutableStateOf("") }
        var prDraft by rememberSaveable { mutableStateOf(true) }

        var localBusy by remember { mutableStateOf(false) }
        var pushing by remember { mutableStateOf(false) }
        var scopedReview by remember { mutableStateOf<FfiGitReview?>(null) }
        var rebaseStatus by remember { mutableStateOf<GitRebaseStatus?>(null) }
        var discardTarget by remember { mutableStateOf<Pair<String, Boolean>?>(null) }
        var showStashSaveConfirm by remember { mutableStateOf(false) }
        var refreshToken by remember { mutableLongStateOf(0L) }

        val ready = !ui.gitMutationBusy && !localBusy && !pushing && hostId != null
        val storeReview = ui.gitReview?.takeIf { it.hostId == hostId && it.cwd == cwd }
        val review = remember(scopedReview, storeReview) {
            val localScoped = scopedReview
            when {
                localScoped != null && storeReview != null ->
                    if (localScoped.cwdIdentityEpoch >= storeReview.cwdIdentityEpoch &&
                        localScoped.statusRevision >= storeReview.statusRevision
                    ) {
                        localScoped
                    } else {
                        storeReview
                    }
                localScoped != null -> localScoped
                else -> storeReview
            }
        }

        val copiedPrToast = stringResource(R.string.w2_tools_git_pr_copied)

        suspend fun refreshScopedReviewAndRebase() {
            val hid = hostId ?: return
            val reviewOutcome = store.fetchGitReviewForMode(
                hostId = hid,
                cwd = cwd,
                path = null,
                staged = ui.gitStagedMode,
            )
            if (reviewOutcome is OrbitScopedOutcome.Success) {
                val fresh = reviewOutcome.value
                // Never overwrite verified snapshot with stale epoch snapshot
                val prevEpoch = scopedReview?.cwdIdentityEpoch ?: 0uL
                if (fresh.cwdIdentityEpoch >= prevEpoch) {
                    scopedReview = fresh
                }
            }
            val rebaseOutcome = store.runScopedCoreRpc(
                hostId = hid,
                fallbackError = "Failed to check rebase status",
            ) { activeCore, resolvedHostId ->
                activeCore.gitRebaseStatus(resolvedHostId, cwd)
            }
            if (rebaseOutcome is OrbitScopedOutcome.Success) {
                rebaseStatus = rebaseOutcome.value
            }
        }

        LaunchedEffect(hostId, cwd, refreshToken) {
            store.loadGitReview(cwd = cwd)
            store.refreshGitExtras()
            refreshScopedReviewAndRebase()
        }

        LaunchedEffect(ui.generatedCommitMessage) {
            ui.generatedCommitMessage?.let {
                message = it
                store.consumeGeneratedCommitMessage()
            }
        }

        discardTarget?.let { (targetPath, isUntracked) ->
            val discardSuccessTemplate = stringResource(R.string.w2_tools_git_discard_success, OrbitFormatters.shortPath(targetPath))
            GitDiscardConfirmDialog(
                targetPath = targetPath,
                initialIncludeUntracked = isUntracked,
                busy = localBusy,
                onConfirm = { includeUntracked ->
                    if (hostId == null || localBusy) return@GitDiscardConfirmDialog
                    localBusy = true
                    scope.launch {
                        try {
                            val outcome = store.gitDiscardFiles(
                                hostId = hostId,
                                cwd = cwd,
                                paths = listOf(targetPath),
                                includeUntracked = includeUntracked,
                            )
                            when (outcome) {
                                is OrbitScopedOutcome.Success -> {
                                    haptics.perform(OrbitHapticTier.WARNING)
                                    discardTarget = null
                                    store.showToast(discardSuccessTemplate)
                                    store.loadGitReview(cwd = cwd)
                                    store.refreshGitExtras()
                                    refreshScopedReviewAndRebase()
                                }
                                is OrbitScopedOutcome.Failure -> {
                                    haptics.perform(OrbitHapticTier.WARNING)
                                    store.showToast(outcome.message)
                                }
                                OrbitScopedOutcome.Stale -> Unit
                            }
                        } finally {
                            localBusy = false
                        }
                    }
                },
                onDismiss = { discardTarget = null },
            )
        }

        if (showStashSaveConfirm) {
            AlertDialog(
                onDismissRequest = { showStashSaveConfirm = false },
                containerColor = colors.surfaceOverlay,
                title = {
                    Text(
                        text = stringResource(R.string.w2_tools_git_stash_confirm_title),
                        style = typography.bodySemiBold,
                        color = colors.fgPrimary,
                    )
                },
                text = {
                    Text(
                        text = stringResource(R.string.w2_tools_git_stash_confirm_body),
                        style = typography.subhead,
                        color = colors.fgSecondary,
                    )
                },
                confirmButton = {
                    TextButton(
                        onClick = {
                            showStashSaveConfirm = false
                            haptics.perform(OrbitHapticTier.ACTION)
                            store.gitStashSave()
                            refreshToken += 1L
                        },
                    ) {
                        Text(
                            text = stringResource(R.string.git_stash_save),
                            style = typography.subheadSemiBold,
                            color = colors.primary,
                        )
                    }
                },
                dismissButton = {
                    TextButton(onClick = { showStashSaveConfirm = false }) {
                        Text(
                            text = stringResource(R.string.nav_cancel),
                            style = typography.subheadMedium,
                            color = colors.fgSecondary,
                        )
                    }
                },
            )
        }

        ModalBottomSheet(
            onDismissRequest = onClose,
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
                // Single-bar Header: Title + Branch subtitle + Diff pill + Close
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
                            text = stringResource(R.string.git_changes),
                            style = typography.title,
                            color = colors.fgPrimary,
                            maxLines = 1,
                        )
                        val branchSub = buildString {
                            review?.branch?.takeIf { it.isNotBlank() }?.let { append(it) }
                            if (review != null && (review.ahead > 0u || review.behind > 0u)) {
                                if (isNotEmpty()) append(" ")
                                append("↑${review.ahead} ↓${review.behind}")
                            }
                            val shortCwd = OrbitFormatters.shortPath(cwd)
                            if (shortCwd.isNotBlank()) {
                                if (isNotEmpty()) append(" · ")
                                append(shortCwd)
                            }
                        }
                        if (branchSub.isNotEmpty()) {
                            Text(
                                text = branchSub,
                                style = typography.code,
                                color = colors.fgMuted,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }

                    Row(
                        modifier = Modifier
                            .height(34.dp)
                            .clip(CircleShape)
                            .background(colors.elevated, CircleShape)
                            .border(OrbitSpacing.hairline, colors.hairline, CircleShape)
                            .clickable {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                onDiff()
                            }
                            .padding(horizontal = 12.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(5.dp),
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.FileDiff,
                            contentDescription = null,
                            tint = colors.fgPrimary,
                            size = 14.dp,
                        )
                        Text(
                            text = stringResource(R.string.nav_diff_review),
                            style = typography.metaSemiBold,
                            color = colors.fgPrimary,
                            maxLines = 1,
                        )
                    }

                    Box(
                        modifier = Modifier
                            .size(36.dp)
                            .clip(CircleShape)
                            .background(colors.subtleFill, CircleShape)
                            .clickable {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                onClose()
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

                LazyColumn(
                    modifier = Modifier
                        .weight(1f)
                        .fillMaxWidth(),
                    contentPadding = PaddingValues(OrbitSpacing.lg),
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.lg),
                ) {
                    // 1. Conflicts / Active Rebase Banner
                    val activeRebase = rebaseStatus?.inProgress == true
                    if (ui.gitConflicts.isNotEmpty() || activeRebase) {
                        item(key = "conflicts_rebase") {
                            val warnBg = colors.dangerRemoved.copy(alpha = if (colors.isDark) 0.14f else 0.08f)
                            val cardShape = RoundedCornerShape(14.dp)
                            Column(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(cardShape)
                                    .background(warnBg, cardShape)
                                    .border(OrbitSpacing.hairline, colors.dangerRemoved.copy(alpha = 0.4f), cardShape)
                                    .padding(OrbitSpacing.md),
                                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                            ) {
                                Row(
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.TriangleAlert,
                                        contentDescription = null,
                                        tint = colors.dangerRemoved,
                                        size = 15.dp,
                                    )
                                    Text(
                                        text = if (ui.gitConflicts.isNotEmpty()) {
                                            stringResource(R.string.git_conflicts_banner, ui.gitConflicts.size)
                                        } else {
                                            stringResource(R.string.w2_tools_git_rebase_in_progress)
                                        },
                                        style = typography.subheadSemiBold,
                                        color = colors.dangerRemoved,
                                    )
                                }

                                ui.gitConflicts.forEach { conflict ->
                                    Row(
                                        modifier = Modifier.fillMaxWidth(),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                    ) {
                                        Text(
                                            text = conflict.path,
                                            style = typography.code,
                                            color = colors.fgPrimary,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                            modifier = Modifier.weight(1f),
                                        )
                                        GitPillButton(
                                            label = stringResource(R.string.git_resolve_ours),
                                            enabled = ready && !conflict.isBinary,
                                            onClick = {
                                                store.gitResolveConflict(
                                                    conflict.path,
                                                    GitConflictResolution.Ours,
                                                    conflict.contentSha256,
                                                )
                                                refreshToken += 1L
                                            },
                                        )
                                        GitPillButton(
                                            label = stringResource(R.string.git_resolve_theirs),
                                            enabled = ready && !conflict.isBinary,
                                            onClick = {
                                                store.gitResolveConflict(
                                                    conflict.path,
                                                    GitConflictResolution.Theirs,
                                                    conflict.contentSha256,
                                                )
                                                refreshToken += 1L
                                            },
                                        )
                                    }
                                }

                                if (activeRebase && hostId != null) {
                                    Row(horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                                        GitPillButton(
                                            label = stringResource(R.string.w2_tools_git_rebase_continue),
                                            primary = true,
                                            enabled = ready,
                                            onClick = {
                                                localBusy = true
                                                scope.launch {
                                                    try {
                                                        val res = store.runScopedCoreRpc(
                                                            hostId = hostId,
                                                            fallbackError = "Failed to continue rebase",
                                                        ) { core, hid -> core.gitRebaseContinue(hid, cwd) }
                                                        if (res is OrbitScopedOutcome.Failure) {
                                                            store.showToast(res.message)
                                                        } else if (res is OrbitScopedOutcome.Success) {
                                                            haptics.perform(OrbitHapticTier.SUCCESS)
                                                            store.loadGitReview(cwd = cwd)
                                                            store.refreshGitExtras()
                                                            refreshScopedReviewAndRebase()
                                                        }
                                                    } finally {
                                                        localBusy = false
                                                    }
                                                }
                                            },
                                        )
                                        GitPillButton(
                                            label = stringResource(R.string.w2_tools_git_rebase_abort),
                                            destructive = true,
                                            enabled = ready,
                                            onClick = {
                                                localBusy = true
                                                scope.launch {
                                                    try {
                                                        val res = store.runScopedCoreRpc(
                                                            hostId = hostId,
                                                            fallbackError = "Failed to abort rebase",
                                                        ) { core, hid -> core.gitRebaseAbort(hid, cwd) }
                                                        if (res is OrbitScopedOutcome.Failure) {
                                                            store.showToast(res.message)
                                                        } else if (res is OrbitScopedOutcome.Success) {
                                                            haptics.perform(OrbitHapticTier.WARNING)
                                                            store.loadGitReview(cwd = cwd)
                                                            store.refreshGitExtras()
                                                            refreshScopedReviewAndRebase()
                                                        }
                                                    } finally {
                                                        localBusy = false
                                                    }
                                                }
                                            },
                                        )
                                    }
                                }
                            }
                        }
                    }

                    // 2. Changed Files (Per-File Stage / Unstage / Typed-Filename Discard + Stage/Unstage All)
                    item(key = "changed_files") {
                        val changed = review?.changedFiles.orEmpty()
                        Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs + 2.dp)) {
                            OrbitGroupedSectionHeader(
                                title = stringResource(R.string.w2_tools_git_changed_files_section, changed.size),
                                trailing = if (changed.isNotEmpty()) {
                                    {
                                        Row(horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs)) {
                                            if (changed.any { !it.staged }) {
                                                GitPillButton(
                                                    label = stringResource(R.string.git_stage_all),
                                                    enabled = ready,
                                                    onClick = {
                                                        haptics.perform(OrbitHapticTier.ACTION)
                                                        store.gitStagePaths(emptyList(), true)
                                                        refreshToken += 1L
                                                    },
                                                )
                                            }
                                            if (changed.any { it.staged }) {
                                                GitPillButton(
                                                    label = stringResource(R.string.git_unstage_all),
                                                    enabled = ready,
                                                    onClick = {
                                                        haptics.perform(OrbitHapticTier.ACTION)
                                                        store.gitUnstagePaths(emptyList(), true)
                                                        refreshToken += 1L
                                                    },
                                                )
                                            }
                                        }
                                    }
                                } else {
                                    null
                                },
                            )

                            OrbitGroupedInsetCard {
                                if (review != null && (review.statusReverifyPending || review.diffInFlight) && changed.isEmpty()) {
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .padding(OrbitSpacing.md),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                    ) {
                                        CircularProgressIndicator(
                                            modifier = Modifier.size(15.dp),
                                            strokeWidth = 2.dp,
                                            color = colors.fgSecondary,
                                        )
                                        Text(
                                            text = stringResource(R.string.w2_tools_git_loading_unstaged),
                                            style = typography.subhead,
                                            color = colors.fgSecondary,
                                        )
                                    }
                                } else if (changed.isEmpty()) {
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .padding(OrbitSpacing.md),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                    ) {
                                        OrbitLucideIcon(
                                            iconRes = OrbitLucideIcons.CircleCheck,
                                            contentDescription = null,
                                            tint = colors.directAdded,
                                            size = 16.dp,
                                        )
                                        Text(
                                            text = stringResource(R.string.w2_tools_git_working_tree_clean),
                                            style = typography.subhead,
                                            color = colors.fgSecondary,
                                        )
                                    }
                                } else {
                                    changed.forEachIndexed { idx, entry ->
                                        Row(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .heightIn(min = OrbitSpacing.touchTarget)
                                                .padding(horizontal = OrbitSpacing.md, vertical = 8.dp),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                        ) {
                                            Text(
                                                text = entry.status.trim().ifEmpty { if (entry.untracked) "?" else "M" },
                                                style = typography.codeMedium,
                                                color = when {
                                                    entry.staged -> colors.directAdded
                                                    entry.untracked -> colors.info
                                                    else -> colors.warning
                                                },
                                            )
                                            Text(
                                                text = entry.path,
                                                style = typography.code,
                                                color = colors.fgPrimary,
                                                maxLines = 1,
                                                overflow = TextOverflow.Ellipsis,
                                                modifier = Modifier.weight(1f),
                                            )
                                            if (!entry.staged) {
                                                Box(
                                                    modifier = Modifier
                                                        .size(32.dp)
                                                        .clip(CircleShape)
                                                        .background(
                                                            colors.dangerRemoved.copy(alpha = if (colors.isDark) 0.16f else 0.10f),
                                                            CircleShape,
                                                        )
                                                        .clickable(enabled = ready) {
                                                            haptics.perform(OrbitHapticTier.WARNING)
                                                            discardTarget = entry.path to entry.untracked
                                                        },
                                                    contentAlignment = Alignment.Center,
                                                ) {
                                                    OrbitLucideIcon(
                                                        iconRes = OrbitLucideIcons.Trash2,
                                                        contentDescription = stringResource(R.string.w2_tools_git_discard),
                                                        tint = colors.dangerRemoved,
                                                        size = 14.dp,
                                                    )
                                                }
                                            }
                                            GitPillButton(
                                                label = stringResource(
                                                    if (entry.staged) R.string.git_unstage_file else R.string.git_stage_file,
                                                ),
                                                enabled = ready,
                                                onClick = {
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                    if (entry.staged) {
                                                        store.gitUnstagePaths(listOf(entry.path), false)
                                                    } else {
                                                        store.gitStagePaths(listOf(entry.path), false)
                                                    }
                                                    refreshToken += 1L
                                                },
                                            )
                                        }
                                        if (idx < changed.lastIndex) {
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

                    // 3. Commit Card (Message + Amend + Generate + Commit)
                    item(key = "commit_card") {
                        Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs + 2.dp)) {
                            OrbitGroupedSectionHeader(
                                title = stringResource(R.string.w2_tools_git_commit_section),
                            )
                            OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                                Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                                    GitTextInputBox(
                                        value = message,
                                        onValueChange = { message = it },
                                        placeholder = stringResource(R.string.git_commit_placeholder),
                                        singleLine = false,
                                        minHeight = 76.dp,
                                    )
                                    Row(
                                        modifier = Modifier.fillMaxWidth(),
                                        verticalAlignment = Alignment.CenterVertically,
                                    ) {
                                        Text(
                                            text = stringResource(R.string.git_amend),
                                            style = typography.subhead,
                                            color = colors.fgSecondary,
                                            modifier = Modifier.weight(1f),
                                        )
                                        Switch(
                                            checked = amend,
                                            onCheckedChange = { amend = it },
                                            enabled = ready,
                                        )
                                    }
                                    val canCommit = ready &&
                                        message.isNotBlank() &&
                                        (amend || review?.changedFiles.orEmpty().any { it.staged })
                                    Row(
                                        modifier = Modifier.fillMaxWidth(),
                                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                    ) {
                                        GitPillButton(
                                            label = stringResource(R.string.git_generate_commit),
                                            iconRes = OrbitLucideIcons.Sparkles,
                                            enabled = ready,
                                            onClick = {
                                                haptics.perform(OrbitHapticTier.ACTION)
                                                store.gitGenerateCommitMessage()
                                            },
                                            modifier = Modifier.weight(1f),
                                        )
                                        GitPillButton(
                                            label = stringResource(R.string.git_commit),
                                            primary = true,
                                            enabled = canCommit,
                                            onClick = {
                                                haptics.perform(OrbitHapticTier.ACTION)
                                                store.gitCommit(message, amend) {
                                                    message = ""
                                                    amend = false
                                                    refreshToken += 1L
                                                }
                                            },
                                            modifier = Modifier.weight(1f),
                                        )
                                    }
                                }
                            }
                        }
                    }

                    // 4. Native Direct Push Card (`store.gitPush` RPC — no forced terminal fallback!)
                    item(key = "push_card") {
                        val pushFailedFallback = stringResource(R.string.w2_tools_git_push_failed)
                        val pushCommand = remember(cwd) { buildGitPushTerminalCommand(cwd) }
                        Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs + 2.dp)) {
                            OrbitGroupedSectionHeader(
                                title = stringResource(R.string.w2_tools_git_push_section),
                            )
                            OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                                Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                                    Row(
                                        modifier = Modifier.fillMaxWidth(),
                                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                    ) {
                                        GitTextInputBox(
                                            value = pushRemote,
                                            onValueChange = { pushRemote = it },
                                            placeholder = stringResource(R.string.w2_tools_git_push_remote_placeholder),
                                            singleLine = true,
                                            monospace = true,
                                            modifier = Modifier.weight(1f),
                                        )
                                        GitTextInputBox(
                                            value = pushBranch,
                                            onValueChange = { pushBranch = it },
                                            placeholder = review?.branch?.takeIf { it.isNotBlank() }
                                                ?: stringResource(R.string.w2_tools_git_push_branch_placeholder),
                                            singleLine = true,
                                            monospace = true,
                                            modifier = Modifier.weight(1f),
                                        )
                                    }
                                    Row(
                                        modifier = Modifier.fillMaxWidth(),
                                        verticalAlignment = Alignment.CenterVertically,
                                    ) {
                                        Text(
                                            text = stringResource(R.string.w2_tools_git_push_set_upstream),
                                            style = typography.subhead,
                                            color = colors.fgSecondary,
                                            modifier = Modifier.weight(1f),
                                        )
                                        Switch(
                                            checked = pushSetUpstream,
                                            onCheckedChange = { pushSetUpstream = it },
                                            enabled = ready,
                                        )
                                    }
                                    Row(
                                        modifier = Modifier.fillMaxWidth(),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                    ) {
                                        GitPillButton(
                                            label = stringResource(
                                                if (pushing) R.string.w2_tools_git_push_pushing
                                                else R.string.w2_tools_git_push,
                                            ),
                                            iconRes = OrbitLucideIcons.ArrowUpToLine,
                                            primary = true,
                                            enabled = ready && review?.isGitRepo != false,
                                            onClick = {
                                                if (hostId == null || pushing) return@GitPillButton
                                                pushing = true
                                                val targetRemote = pushRemote.trim().ifEmpty { null }
                                                val targetBranch = pushBranch.trim().ifEmpty { null }
                                                val upstreamFlag = pushSetUpstream
                                                scope.launch {
                                                    try {
                                                        val outcome = store.gitPush(
                                                            hostId = hostId,
                                                            cwd = cwd,
                                                            remote = targetRemote,
                                                            branch = targetBranch,
                                                            setUpstream = upstreamFlag,
                                                        )
                                                        when (outcome) {
                                                            is OrbitScopedOutcome.Success -> {
                                                                haptics.perform(OrbitHapticTier.SUCCESS)
                                                                val res = outcome.value
                                                                store.showToast(
                                                                    context.getString(
                                                                        R.string.w2_tools_git_push_success,
                                                                        res.branch,
                                                                        res.remote,
                                                                    ),
                                                                )
                                                                store.loadGitReview(cwd = cwd)
                                                                store.refreshGitExtras()
                                                                refreshScopedReviewAndRebase()
                                                            }
                                                            is OrbitScopedOutcome.Failure -> {
                                                                haptics.perform(OrbitHapticTier.WARNING)
                                                                store.showToast(outcome.message.ifBlank { pushFailedFallback })
                                                            }
                                                            OrbitScopedOutcome.Stale -> Unit
                                                        }
                                                    } finally {
                                                        pushing = false
                                                    }
                                                }
                                            },
                                            modifier = Modifier.weight(1f),
                                        )
                                        if (pushCommand != null) {
                                            GitPillButton(
                                                label = stringResource(R.string.nav_terminal),
                                                iconRes = OrbitLucideIcons.Terminal,
                                                enabled = ready && review?.isGitRepo != false,
                                                onClick = {
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                    onPush(pushCommand)
                                                },
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // 5. Stashes Card (Save + List with per-entry Apply & Pop)
                    item(key = "stashes_card") {
                        Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs + 2.dp)) {
                            OrbitGroupedSectionHeader(
                                title = stringResource(R.string.git_stashes_section),
                                trailing = {
                                    GitPillButton(
                                        label = stringResource(R.string.git_stash_save),
                                        enabled = ready && review?.changedFiles.orEmpty().isNotEmpty(),
                                        onClick = { showStashSaveConfirm = true },
                                    )
                                },
                            )
                            OrbitGroupedInsetCard {
                                if (ui.gitStashes.isEmpty()) {
                                    Box(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .padding(OrbitSpacing.md),
                                    ) {
                                        Text(
                                            text = stringResource(R.string.w2_tools_git_stash_empty),
                                            style = typography.subhead,
                                            color = colors.fgMuted,
                                        )
                                    }
                                } else {
                                    ui.gitStashes.forEachIndexed { idx, stash ->
                                        val appliedMsg = stringResource(R.string.w2_tools_git_stash_applied, stash.stashRef)
                                        Row(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                        ) {
                                            Column(
                                                modifier = Modifier.weight(1f),
                                                verticalArrangement = Arrangement.spacedBy(1.dp),
                                            ) {
                                                Text(
                                                    text = stash.stashRef,
                                                    style = typography.codeMedium,
                                                    color = colors.fgPrimary,
                                                    maxLines = 1,
                                                )
                                                Text(
                                                    text = stash.message.ifBlank { stash.branch.orEmpty() },
                                                    style = typography.meta,
                                                    color = colors.fgMuted,
                                                    maxLines = 2,
                                                    overflow = TextOverflow.Ellipsis,
                                                )
                                            }
                                            GitPillButton(
                                                label = stringResource(R.string.w2_tools_git_stash_apply),
                                                enabled = ready,
                                                onClick = {
                                                    if (localBusy) return@GitPillButton
                                                    localBusy = true
                                                    scope.launch {
                                                        try {
                                                            val res = store.runScopedCoreRpc(
                                                                hostId = hostId,
                                                                fallbackError = "Failed to apply stash",
                                                            ) { core, hid ->
                                                                core.gitStashApply(hid, cwd, stash.stashRef, stash.oid)
                                                            }
                                                            when (res) {
                                                                is OrbitScopedOutcome.Success -> {
                                                                    haptics.perform(OrbitHapticTier.SUCCESS)
                                                                    store.showToast(appliedMsg)
                                                                    store.loadGitReview(cwd = cwd)
                                                                    store.refreshGitExtras()
                                                                    refreshScopedReviewAndRebase()
                                                                }
                                                                is OrbitScopedOutcome.Failure -> {
                                                                    haptics.perform(OrbitHapticTier.WARNING)
                                                                    store.showToast(res.message)
                                                                }
                                                                OrbitScopedOutcome.Stale -> Unit
                                                            }
                                                        } finally {
                                                            localBusy = false
                                                        }
                                                    }
                                                },
                                            )
                                            GitPillButton(
                                                label = stringResource(R.string.git_stash_pop),
                                                enabled = ready,
                                                onClick = {
                                                    haptics.perform(OrbitHapticTier.ACTION)
                                                    store.gitStashPop(stash.stashRef, stash.oid)
                                                    refreshToken += 1L
                                                },
                                            )
                                        }
                                        if (idx < ui.gitStashes.lastIndex) {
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

                    // 6. Pull Request Card
                    item(key = "pr_card") {
                        Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs + 2.dp)) {
                            OrbitGroupedSectionHeader(
                                title = stringResource(R.string.git_pr_section),
                            )
                            OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                                val pr = ui.gitPrStatus
                                if (pr != null && pr.number != null) {
                                    Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                                        Row(
                                            modifier = Modifier.fillMaxWidth(),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                        ) {
                                            OrbitLucideIcon(
                                                iconRes = OrbitLucideIcons.GitPullRequest,
                                                contentDescription = null,
                                                tint = colors.directAdded,
                                                size = 16.dp,
                                            )
                                            Text(
                                                text = "#${pr.number} ${pr.title.orEmpty()}",
                                                style = typography.subheadSemiBold,
                                                color = colors.fgPrimary,
                                                maxLines = 2,
                                                overflow = TextOverflow.Ellipsis,
                                                modifier = Modifier.weight(1f),
                                            )
                                            pr.state?.takeIf { it.isNotBlank() }?.let { state ->
                                                Box(
                                                    modifier = Modifier
                                                        .clip(CircleShape)
                                                        .background(colors.directAdded.copy(alpha = 0.14f), CircleShape)
                                                        .padding(horizontal = 8.dp, vertical = 2.dp),
                                                ) {
                                                    Text(
                                                        text = state.uppercase(),
                                                        style = typography.metaSemiBold,
                                                        color = colors.directAdded,
                                                    )
                                                }
                                            }
                                        }
                                        Row(
                                            modifier = Modifier.fillMaxWidth(),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.SpaceBetween,
                                        ) {
                                            Text(
                                                text = stringResource(
                                                    R.string.w2_tools_git_pr_checks_summary,
                                                    pr.passingChecks.toInt(),
                                                    pr.failingChecks.toInt(),
                                                ),
                                                style = typography.meta,
                                                color = colors.fgMuted,
                                            )
                                            pr.url?.takeIf { it.isNotBlank() }?.let { url ->
                                                val externalOpener = LocalExternalLinkOpener.current
                                                val composeHaptics = LocalHapticFeedback.current
                                                val toolbarArgb = colors.canvas.toArgb()
                                                var prLinkMenuExpanded by remember(url) { mutableStateOf(false) }

                                                fun copyPrUrl() {
                                                    val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                                                    cm?.setPrimaryClip(ClipData.newPlainText("pr_url", url))
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                    store.showToast(copiedPrToast)
                                                }

                                                fun openPrUrl(mode: OrbitExternalLinkMode) {
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                    val opened = externalOpener?.invoke(url, mode)
                                                        ?: openExternalLink(
                                                            context = context,
                                                            rawUrl = url,
                                                            isDark = colors.isDark,
                                                            toolbarColorArgb = toolbarArgb,
                                                            mode = mode,
                                                        )
                                                    if (!opened) copyPrUrl()
                                                }

                                                Row(
                                                    verticalAlignment = Alignment.CenterVertically,
                                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                                ) {
                                                    Box {
                                                        GitPillButton(
                                                            label = stringResource(R.string.wave1_shell_link_open),
                                                            iconRes = OrbitLucideIcons.Globe,
                                                            onClick = { openPrUrl(OrbitExternalLinkMode.SMART) },
                                                            onLongClick = {
                                                                composeHaptics.performHapticFeedback(HapticFeedbackType.LongPress)
                                                                prLinkMenuExpanded = true
                                                            },
                                                        )
                                                        OrbitCompactDropdownMenu(
                                                            expanded = prLinkMenuExpanded,
                                                            onDismissRequest = { prLinkMenuExpanded = false },
                                                            width = 212.dp,
                                                        ) {
                                                            OrbitMenuActionRow(
                                                                title = stringResource(R.string.wave1_shell_link_open_in_browser),
                                                                lucideIconRes = OrbitLucideIcons.Globe,
                                                                onClick = {
                                                                    prLinkMenuExpanded = false
                                                                    openPrUrl(OrbitExternalLinkMode.EXTERNAL_BROWSER)
                                                                },
                                                            )
                                                            OrbitMenuActionRow(
                                                                title = stringResource(R.string.wave1_shell_link_copy),
                                                                lucideIconRes = OrbitLucideIcons.Copy,
                                                                onClick = {
                                                                    prLinkMenuExpanded = false
                                                                    copyPrUrl()
                                                                },
                                                            )
                                                        }
                                                    }
                                                    GitPillButton(
                                                        label = stringResource(R.string.nav_copy),
                                                        iconRes = OrbitLucideIcons.Copy,
                                                        onClick = { copyPrUrl() },
                                                    )
                                                }
                                            }
                                        }
                                    }
                                } else {
                                    Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                                        GitTextInputBox(
                                            value = prTitle,
                                            onValueChange = { prTitle = it },
                                            placeholder = stringResource(R.string.git_pr_title_placeholder),
                                            singleLine = true,
                                        )
                                        GitTextInputBox(
                                            value = prBody,
                                            onValueChange = { prBody = it },
                                            placeholder = stringResource(R.string.git_pr_body_placeholder),
                                            singleLine = false,
                                            minHeight = 64.dp,
                                        )
                                        Row(
                                            modifier = Modifier.fillMaxWidth(),
                                            verticalAlignment = Alignment.CenterVertically,
                                        ) {
                                            Text(
                                                text = stringResource(R.string.git_pr_draft),
                                                style = typography.subhead,
                                                color = colors.fgSecondary,
                                                modifier = Modifier.weight(1f),
                                            )
                                            Switch(
                                                checked = prDraft,
                                                onCheckedChange = { prDraft = it },
                                                enabled = ready,
                                            )
                                        }
                                        GitPillButton(
                                            label = stringResource(R.string.git_create_pr),
                                            iconRes = OrbitLucideIcons.GitPullRequest,
                                            primary = true,
                                            enabled = ready && prTitle.isNotBlank(),
                                            onClick = {
                                                haptics.perform(OrbitHapticTier.ACTION)
                                                store.gitCreatePr(prTitle, prBody, null, prDraft) {
                                                    prTitle = ""
                                                    prBody = ""
                                                }
                                            },
                                            modifier = Modifier.fillMaxWidth(),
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
private fun GitTextInputBox(
    value: String,
    onValueChange: (String) -> Unit,
    placeholder: String,
    singleLine: Boolean,
    monospace: Boolean = false,
    minHeight: androidx.compose.ui.unit.Dp = 40.dp,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val textStyle = if (monospace) typography.code else typography.subhead
    val shape = RoundedCornerShape(10.dp)
    Box(
        modifier = modifier
            .fillMaxWidth()
            .heightIn(min = minHeight)
            .clip(shape)
            .background(colors.code, shape)
            .border(OrbitSpacing.hairline, colors.hairline, shape)
            .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
        contentAlignment = if (singleLine) Alignment.CenterStart else Alignment.TopStart,
    ) {
        if (value.isEmpty()) {
            Text(
                text = placeholder,
                style = textStyle,
                color = colors.fgMuted,
                maxLines = if (singleLine) 1 else 2,
                overflow = TextOverflow.Ellipsis,
            )
        }
        BasicTextField(
            value = value,
            onValueChange = onValueChange,
            singleLine = singleLine,
            textStyle = textStyle.copy(color = colors.fgPrimary),
            cursorBrush = SolidColor(colors.primary),
            modifier = Modifier.fillMaxWidth(),
        )
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun GitPillButton(
    label: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    primary: Boolean = false,
    destructive: Boolean = false,
    iconRes: Int? = null,
    onLongClick: (() -> Unit)? = null,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val bg = when {
        !enabled -> colors.subtleFill
        primary -> colors.primary
        destructive -> colors.dangerRemoved.copy(alpha = if (colors.isDark) 0.18f else 0.10f)
        else -> colors.subtleFill
    }
    val fg = when {
        !enabled -> colors.fgMuted
        primary -> colors.onPrimary
        destructive -> colors.dangerRemoved
        else -> colors.fgPrimary
    }
    Row(
        modifier = modifier
            .heightIn(min = 34.dp)
            .clip(CircleShape)
            .background(bg, CircleShape)
            .then(
                if (!primary && !destructive) Modifier.border(OrbitSpacing.hairline, colors.hairline, CircleShape)
                else Modifier,
            )
            .then(
                if (onLongClick != null) {
                    Modifier.combinedClickable(
                        enabled = enabled,
                        onClick = onClick,
                        onLongClick = onLongClick,
                    )
                } else {
                    Modifier.clickable(enabled = enabled, onClick = onClick)
                },
            )
            .padding(horizontal = 12.dp, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(5.dp, Alignment.CenterHorizontally),
    ) {
        if (iconRes != null) {
            OrbitLucideIcon(
                iconRes = iconRes,
                contentDescription = null,
                tint = fg,
                size = 13.dp,
            )
        }
        Text(
            text = label,
            style = typography.metaSemiBold,
            color = fg,
            maxLines = 1,
            softWrap = false,
            overflow = TextOverflow.Ellipsis,
        )
    }
}
