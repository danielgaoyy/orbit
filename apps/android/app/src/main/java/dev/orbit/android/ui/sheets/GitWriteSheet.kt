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
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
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
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import uniffi.orbit_ffi_uniffi.FfiGitReview
import uniffi.orbit_ffi_uniffi.GitConflictFile
import uniffi.orbit_ffi_uniffi.GitConflictResolution
import uniffi.orbit_ffi_uniffi.GitPrStatus
import uniffi.orbit_ffi_uniffi.GitRebaseStatus
import uniffi.orbit_ffi_uniffi.GitStashEntry

@Immutable
private data class GitWriteScopedState(
    val hostId: String?,
    val activeCwd: String,
    val gitMutationBusy: Boolean,
    val gitReview: FfiGitReview?,
    val gitStagedMode: Boolean,
    val gitConflicts: List<GitConflictFile>,
    val gitStashes: List<GitStashEntry>,
    val gitPrStatus: GitPrStatus?,
    val generatedCommitMessage: String?,
)

private fun OrbitUiState.toGitWriteScopedState(): GitWriteScopedState =
    GitWriteScopedState(
        hostId = selectedHostId,
        activeCwd = activeCwd,
        gitMutationBusy = gitMutationBusy,
        gitReview = gitReview,
        gitStagedMode = gitStagedMode,
        gitConflicts = gitConflicts,
        gitStashes = gitStashes,
        gitPrStatus = gitPrStatus,
        generatedCommitMessage = generatedCommitMessage,
    )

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
    val haptics = rememberOrbitHaptics()
    val keyboardController = LocalSoftwareKeyboardController.current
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
                        .heightIn(min = 40.dp)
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
                            color = colors.fgTertiary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                    BasicTextField(
                        value = typedInput,
                        onValueChange = { typedInput = it },
                        singleLine = true,
                        enabled = !busy,
                        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                        keyboardActions = KeyboardActions(
                            onDone = { keyboardController?.hide() },
                        ),
                        textStyle = typography.code.copy(color = colors.fgPrimary),
                        cursorBrush = SolidColor(colors.dangerRemoved),
                        modifier = Modifier.fillMaxWidth(),
                    )
                }
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = OrbitSpacing.touchTarget)
                        .clip(RoundedCornerShape(8.dp))
                        .toggleable(
                            value = includeUntracked,
                            enabled = !busy,
                            role = Role.Switch,
                            onValueChange = { next ->
                                haptics.perform(OrbitHapticTier.SELECTION)
                                includeUntracked = next
                            },
                        )
                        .padding(vertical = OrbitSpacing.xs),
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
                        onCheckedChange = null,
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
                    color = if (canConfirm) colors.dangerRemoved else colors.fgTertiary,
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

@Composable
internal fun GitWriteSheet(
    ui: OrbitUiState,
    store: OrbitAndroidStore,
    onDiff: () -> Unit,
    onPush: (String) -> Unit,
    onClose: () -> Unit,
) {
    val initialScoped = remember(store) { ui.toGitWriteScopedState() }
    val scopedFlow = remember(store) {
        store.state
            .map { it.toGitWriteScopedState() }
            .distinctUntilChanged()
    }
    val scoped by scopedFlow.collectAsStateWithLifecycle(initialValue = initialScoped)
    val latestOnDiff by rememberUpdatedState(onDiff)
    val latestOnPush by rememberUpdatedState(onPush)
    val latestOnClose by rememberUpdatedState(onClose)
    val stableOnDiff = remember { { latestOnDiff() } }
    val stableOnPush = remember { { cmd: String -> latestOnPush(cmd) } }
    val stableOnClose = remember { { latestOnClose() } }

    GitWriteSheetBody(
        scoped = scoped,
        store = store,
        onDiff = stableOnDiff,
        onPush = stableOnPush,
        onClose = stableOnClose,
    )
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
private fun GitWriteSheetBody(
    scoped: GitWriteScopedState,
    store: OrbitAndroidStore,
    onDiff: () -> Unit,
    onPush: (String) -> Unit,
    onClose: () -> Unit,
) {
    val hostId = scoped.hostId
    val cwd = scoped.activeCwd
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val context = LocalContext.current
    val density = LocalDensity.current
    val configuration = LocalConfiguration.current
    val keyboardController = LocalSoftwareKeyboardController.current
    val scope = rememberCoroutineScope()
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)

    val isHighFontScale = density.fontScale >= 1.35f
    val isNarrowViewport = configuration.screenWidthDp <= 390
    val stackCompactControls = isNarrowViewport || isHighFontScale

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

        val ready = !scoped.gitMutationBusy && !localBusy && !pushing && hostId != null
        val storeReview = scoped.gitReview?.takeIf { it.hostId == hostId && it.cwd == cwd }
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

        val changed = review?.changedFiles.orEmpty()
        val hasUnstaged = remember(changed) { changed.any { !it.staged } }
        val hasStaged = remember(changed) { changed.any { it.staged } }
        val changedKeys = remember(changed) {
            buildStableUniqueKeys(changed.size) { "cf:${changed[it].staged}:${changed[it].path}" }
        }
        val conflicts = scoped.gitConflicts
        val conflictKeys = remember(conflicts) {
            buildStableUniqueKeys(conflicts.size) { "conflict:${conflicts[it].path}" }
        }
        val stashes = scoped.gitStashes
        val stashKeys = remember(stashes) {
            buildStableUniqueKeys(stashes.size) { "stash:${stashes[it].stashRef}:${stashes[it].oid.orEmpty()}" }
        }

        val copiedPrToast = stringResource(R.string.w2_tools_git_pr_copied)

        suspend fun refreshScopedReviewAndRebase() {
            val hid = hostId ?: return
            val reviewOutcome = store.fetchGitReviewForMode(
                hostId = hid,
                cwd = cwd,
                path = null,
                staged = scoped.gitStagedMode,
            )
            if (reviewOutcome is OrbitScopedOutcome.Success) {
                val fresh = reviewOutcome.value
                // Never overwrite verified snapshot with stale epoch snapshot
                val prevEpoch = scopedReview?.cwdIdentityEpoch ?: 0uL
                if (fresh.cwdIdentityEpoch >= prevEpoch) {
                    scopedReview = fresh
                }
            }
            // Pending centralized i18n key (`A22-12`): w2_tools_git_rebase_status_failed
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

        LaunchedEffect(scoped.generatedCommitMessage) {
            scoped.generatedCommitMessage?.let {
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
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.semantics { heading() },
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
                                color = colors.fgTertiary,
                                maxLines = 1,
                                overflow = TextOverflow.MiddleEllipsis,
                            )
                        }
                    }

                    GitPillButton(
                        label = stringResource(R.string.nav_diff_review),
                        iconRes = OrbitLucideIcons.FileDiff,
                        onClick = {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            onDiff()
                        },
                    )

                    FilledTonalIconButton(
                        onClick = {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            onClose()
                        },
                        shape = CircleShape,
                        colors = IconButtonDefaults.filledTonalIconButtonColors(
                            containerColor = colors.subtleFill,
                            contentColor = colors.fgSecondary,
                        ),
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.X,
                            contentDescription = stringResource(R.string.nav_close),
                            size = OrbitSpacing.iconSm,
                        )
                    }
                }

                HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

                val discardBg = colors.dangerRemoved.copy(alpha = if (colors.isDark) 0.16f else 0.10f)
                val activeRebase = rebaseStatus?.inProgress == true
                val hasConflictsSection = conflicts.isNotEmpty() || activeRebase
                val warnBg = colors.dangerRemoved.copy(alpha = if (colors.isDark) 0.14f else 0.08f)
                val warnBorder = colors.dangerRemoved.copy(alpha = 0.4f)

                LazyColumn(
                    modifier = Modifier
                        .weight(1f)
                        .fillMaxWidth(),
                    contentPadding = PaddingValues(OrbitSpacing.lg),
                ) {
                    // 1. Virtualized Conflicts / Active Rebase Banner (`A22-03`)
                    if (hasConflictsSection) {
                        val showRebaseFooter = activeRebase && hostId != null
                        item(key = "conflicts_header", contentType = "conflicts_header") {
                            Column(
                                modifier = Modifier.orbitGroupedCardRowSurface(
                                    isFirst = true,
                                    isLast = conflicts.isEmpty() && !showRebaseFooter,
                                    cornerRadius = 14.dp,
                                    backgroundColor = warnBg,
                                    borderColor = warnBorder,
                                ),
                            ) {
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .padding(
                                            start = OrbitSpacing.md,
                                            end = OrbitSpacing.md,
                                            top = OrbitSpacing.md,
                                            bottom = if (conflicts.isEmpty() && !showRebaseFooter) OrbitSpacing.md else OrbitSpacing.sm,
                                        ),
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
                                        text = if (conflicts.isNotEmpty()) {
                                            stringResource(R.string.git_conflicts_banner, conflicts.size)
                                        } else {
                                            stringResource(R.string.w2_tools_git_rebase_in_progress)
                                        },
                                        style = typography.subheadSemiBold.copy(fontFeatureSettings = "tnum"),
                                        color = colors.dangerRemoved,
                                        modifier = Modifier.weight(1f),
                                    )
                                }
                            }
                        }

                        if (conflicts.isNotEmpty()) {
                            val lastConflictIdx = conflicts.lastIndex
                            itemsIndexed(
                                items = conflicts,
                                key = { idx, _ -> conflictKeys[idx] },
                                contentType = { _, _ -> "conflict_row" },
                            ) { idx, conflict ->
                                val isCardLast = !showRebaseFooter && idx == lastConflictIdx
                                Column(
                                    modifier = Modifier.orbitGroupedCardRowSurface(
                                        isFirst = false,
                                        isLast = isCardLast,
                                        cornerRadius = 14.dp,
                                        backgroundColor = warnBg,
                                        borderColor = warnBorder,
                                    ),
                                ) {
                                    val oursAction: @Composable () -> Unit = {
                                        GitPillButton(
                                            label = stringResource(R.string.git_resolve_ours),
                                            enabled = ready && !conflict.isBinary,
                                            onClick = {
                                                haptics.perform(OrbitHapticTier.ACTION)
                                                store.gitResolveConflict(
                                                    conflict.path,
                                                    GitConflictResolution.Ours,
                                                    conflict.contentSha256,
                                                )
                                                refreshToken += 1L
                                            },
                                        )
                                    }
                                    val theirsAction: @Composable () -> Unit = {
                                        GitPillButton(
                                            label = stringResource(R.string.git_resolve_theirs),
                                            enabled = ready && !conflict.isBinary,
                                            onClick = {
                                                haptics.perform(OrbitHapticTier.ACTION)
                                                store.gitResolveConflict(
                                                    conflict.path,
                                                    GitConflictResolution.Theirs,
                                                    conflict.contentSha256,
                                                )
                                                refreshToken += 1L
                                            },
                                        )
                                    }
                                    if (stackCompactControls) {
                                        Column(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.xs),
                                            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                        ) {
                                            Text(
                                                text = conflict.path,
                                                style = typography.code,
                                                color = colors.fgPrimary,
                                                maxLines = 1,
                                                overflow = TextOverflow.MiddleEllipsis,
                                            )
                                            FlowRow(
                                                modifier = Modifier.fillMaxWidth(),
                                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm, Alignment.End),
                                                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                            ) {
                                                oursAction()
                                                theirsAction()
                                            }
                                        }
                                    } else {
                                        Row(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .heightIn(min = OrbitSpacing.touchTarget)
                                                .padding(horizontal = OrbitSpacing.md, vertical = 4.dp),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                        ) {
                                            Text(
                                                text = conflict.path,
                                                style = typography.code,
                                                color = colors.fgPrimary,
                                                maxLines = 1,
                                                overflow = TextOverflow.MiddleEllipsis,
                                                modifier = Modifier.weight(1f),
                                            )
                                            oursAction()
                                            theirsAction()
                                        }
                                    }
                                    if (!isCardLast) {
                                        HorizontalDivider(
                                            thickness = OrbitSpacing.hairline,
                                            color = warnBorder.copy(alpha = 0.5f),
                                            modifier = Modifier.padding(horizontal = OrbitSpacing.md),
                                        )
                                    } else {
                                        Spacer(modifier = Modifier.height(OrbitSpacing.xs))
                                    }
                                }
                            }
                        }

                        if (showRebaseFooter) {
                            item(key = "rebase_actions", contentType = "rebase_actions") {
                                Box(
                                    modifier = Modifier
                                        .orbitGroupedCardRowSurface(
                                            isFirst = false,
                                            isLast = true,
                                            cornerRadius = 14.dp,
                                            backgroundColor = warnBg,
                                            borderColor = warnBorder,
                                        )
                                        .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
                                ) {
                                    FlowRow(
                                        modifier = Modifier.fillMaxWidth(),
                                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                    ) {
                                        GitPillButton(
                                            label = stringResource(R.string.w2_tools_git_rebase_continue),
                                            primary = true,
                                            enabled = ready,
                                            onClick = {
                                                haptics.perform(OrbitHapticTier.ACTION)
                                                localBusy = true
                                                scope.launch {
                                                    try {
                                                        // Pending centralized i18n key (`A22-12`): w2_tools_git_rebase_continue_failed
                                                        val res = store.runScopedCoreRpc(
                                                            hostId = hostId,
                                                            fallbackError = "Failed to continue rebase",
                                                        ) { core, hid -> core.gitRebaseContinue(hid, cwd) }
                                                        if (res is OrbitScopedOutcome.Failure) {
                                                            haptics.perform(OrbitHapticTier.WARNING)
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
                                                haptics.perform(OrbitHapticTier.WARNING)
                                                localBusy = true
                                                scope.launch {
                                                    try {
                                                        // Pending centralized i18n key (`A22-12`): w2_tools_git_rebase_abort_failed
                                                        val res = store.runScopedCoreRpc(
                                                            hostId = hostId,
                                                            fallbackError = "Failed to abort rebase",
                                                        ) { core, hid -> core.gitRebaseAbort(hid, cwd) }
                                                        if (res is OrbitScopedOutcome.Failure) {
                                                            haptics.perform(OrbitHapticTier.WARNING)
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

                        item(key = "sp_conflicts", contentType = "section_spacer") {
                            Spacer(modifier = Modifier.height(OrbitSpacing.lg))
                        }
                    }

                    // 2. Virtualized Changed Files (`A22-03`: per-file Stage / Unstage / Typed-Filename Discard + Stage/Unstage All)
                    item(key = "changed_header", contentType = "section_header") {
                        val bulkActions: @Composable () -> Unit = {
                            FlowRow(
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                            ) {
                                if (hasUnstaged) {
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
                                if (hasStaged) {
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
                        Column(
                            modifier = Modifier.padding(bottom = OrbitSpacing.xs + 2.dp),
                            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                        ) {
                            val wrapBulkBelow = stackCompactControls && hasUnstaged && hasStaged
                            OrbitGroupedSectionHeader(
                                title = stringResource(R.string.w2_tools_git_changed_files_section, changed.size),
                                trailing = if (changed.isNotEmpty() && !wrapBulkBelow) {
                                    bulkActions
                                } else {
                                    null
                                },
                            )
                            if (wrapBulkBelow) {
                                bulkActions()
                            }
                        }
                    }

                    if (review != null && (review.statusReverifyPending || review.diffInFlight) && changed.isEmpty()) {
                        item(key = "changed_loading", contentType = "changed_status") {
                            OrbitGroupedInsetCard {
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
                            }
                        }
                    } else if (changed.isEmpty()) {
                        item(key = "changed_empty", contentType = "changed_status") {
                            OrbitGroupedInsetCard {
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
                            }
                        }
                    } else {
                        val lastChangedIdx = changed.lastIndex
                        itemsIndexed(
                            items = changed,
                            key = { idx, _ -> changedKeys[idx] },
                            contentType = { _, _ -> "changed_file_row" },
                        ) { idx, entry ->
                            val isFirst = idx == 0
                            val isLast = idx == lastChangedIdx
                            val statusGlyph = entry.status.trim().ifEmpty { if (entry.untracked) "?" else "M" }
                            val statusColor = when {
                                entry.staged -> colors.directAdded
                                entry.untracked -> colors.info
                                else -> colors.warning
                            }
                            Column(
                                modifier = Modifier.orbitGroupedCardRowSurface(
                                    isFirst = isFirst,
                                    isLast = isLast,
                                    cornerRadius = 14.dp,
                                    backgroundColor = colors.elevated,
                                    borderColor = colors.hairline,
                                ),
                            ) {
                                val rowActions: @Composable () -> Unit = {
                                    Row(
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                    ) {
                                        if (!entry.staged) {
                                            OrbitCompactIconAction(
                                                iconRes = OrbitLucideIcons.Trash2,
                                                contentDescription = stringResource(R.string.w2_tools_git_discard),
                                                tint = colors.dangerRemoved,
                                                containerColor = discardBg,
                                                iconSize = 14.dp,
                                                enabled = ready,
                                                onClick = {
                                                    haptics.perform(OrbitHapticTier.WARNING)
                                                    discardTarget = entry.path to entry.untracked
                                                },
                                            )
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
                                }
                                if (isHighFontScale) {
                                    Column(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
                                        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                    ) {
                                        Row(
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                        ) {
                                            Text(
                                                text = statusGlyph,
                                                style = typography.codeMedium,
                                                color = statusColor,
                                            )
                                            Text(
                                                text = entry.path,
                                                style = typography.code,
                                                color = colors.fgPrimary,
                                                maxLines = 1,
                                                overflow = TextOverflow.MiddleEllipsis,
                                                modifier = Modifier.weight(1f),
                                            )
                                        }
                                        Box(modifier = Modifier.fillMaxWidth(), contentAlignment = Alignment.CenterEnd) {
                                            rowActions()
                                        }
                                    }
                                } else {
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .heightIn(min = OrbitSpacing.touchTarget)
                                            .padding(horizontal = OrbitSpacing.md, vertical = 4.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                    ) {
                                        Text(
                                            text = statusGlyph,
                                            style = typography.codeMedium,
                                            color = statusColor,
                                        )
                                        Text(
                                            text = entry.path,
                                            style = typography.code,
                                            color = colors.fgPrimary,
                                            maxLines = 1,
                                            overflow = TextOverflow.MiddleEllipsis,
                                            modifier = Modifier.weight(1f),
                                        )
                                        rowActions()
                                    }
                                }
                                if (!isLast) {
                                    HorizontalDivider(
                                        thickness = OrbitSpacing.hairline,
                                        color = colors.hairline,
                                        modifier = Modifier.padding(horizontal = OrbitSpacing.md),
                                    )
                                }
                            }
                        }
                    }

                    item(key = "sp_changed", contentType = "section_spacer") {
                        Spacer(modifier = Modifier.height(OrbitSpacing.lg))
                    }

                    // 3. Commit Card (Message + Amend + Generate + Commit)
                    item(key = "commit_card", contentType = "commit_card") {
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
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .heightIn(min = OrbitSpacing.touchTarget)
                                            .clip(RoundedCornerShape(8.dp))
                                            .toggleable(
                                                value = amend,
                                                enabled = ready,
                                                role = Role.Switch,
                                                onValueChange = { next ->
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                    amend = next
                                                },
                                            )
                                            .padding(vertical = OrbitSpacing.xs),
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
                                            onCheckedChange = null,
                                            enabled = ready,
                                        )
                                    }
                                    val canCommit = ready && message.isNotBlank() && (amend || hasStaged)
                                    val generateBtn: @Composable (Modifier) -> Unit = { btnMod ->
                                        GitPillButton(
                                            label = stringResource(R.string.git_generate_commit),
                                            iconRes = OrbitLucideIcons.Sparkles,
                                            enabled = ready,
                                            onClick = {
                                                keyboardController?.hide()
                                                haptics.perform(OrbitHapticTier.ACTION)
                                                store.gitGenerateCommitMessage()
                                            },
                                            modifier = btnMod,
                                        )
                                    }
                                    val commitBtn: @Composable (Modifier) -> Unit = { btnMod ->
                                        GitPillButton(
                                            label = stringResource(R.string.git_commit),
                                            primary = true,
                                            enabled = canCommit,
                                            onClick = {
                                                keyboardController?.hide()
                                                haptics.perform(OrbitHapticTier.ACTION)
                                                store.gitCommit(message, amend) {
                                                    message = ""
                                                    amend = false
                                                    refreshToken += 1L
                                                }
                                            },
                                            modifier = btnMod,
                                        )
                                    }
                                    if (isHighFontScale) {
                                        Column(
                                            modifier = Modifier.fillMaxWidth(),
                                            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                        ) {
                                            generateBtn(Modifier.fillMaxWidth())
                                            commitBtn(Modifier.fillMaxWidth())
                                        }
                                    } else {
                                        Row(
                                            modifier = Modifier.fillMaxWidth(),
                                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                        ) {
                                            generateBtn(Modifier.weight(1f))
                                            commitBtn(Modifier.weight(1f))
                                        }
                                    }
                                }
                            }
                        }
                    }

                    item(key = "sp_commit", contentType = "section_spacer") {
                        Spacer(modifier = Modifier.height(OrbitSpacing.lg))
                    }

                    // 4. Native Direct Push Card (`store.gitPush` RPC — no forced terminal fallback!)
                    item(key = "push_card", contentType = "push_card") {
                        val pushFailedFallback = stringResource(R.string.w2_tools_git_push_failed)
                        val pushCommand = remember(cwd) { buildGitPushTerminalCommand(cwd) }
                        Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs + 2.dp)) {
                            OrbitGroupedSectionHeader(
                                title = stringResource(R.string.w2_tools_git_push_section),
                            )
                            OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                                Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                                    val remoteField: @Composable (Modifier) -> Unit = { fieldMod ->
                                        GitTextInputBox(
                                            value = pushRemote,
                                            onValueChange = { pushRemote = it },
                                            placeholder = stringResource(R.string.w2_tools_git_push_remote_placeholder),
                                            singleLine = true,
                                            monospace = true,
                                            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Next),
                                            modifier = fieldMod,
                                        )
                                    }
                                    val branchField: @Composable (Modifier) -> Unit = { fieldMod ->
                                        GitTextInputBox(
                                            value = pushBranch,
                                            onValueChange = { pushBranch = it },
                                            placeholder = review?.branch?.takeIf { it.isNotBlank() }
                                                ?: stringResource(R.string.w2_tools_git_push_branch_placeholder),
                                            singleLine = true,
                                            monospace = true,
                                            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                                            keyboardActions = KeyboardActions(
                                                onDone = { keyboardController?.hide() },
                                            ),
                                            modifier = fieldMod,
                                        )
                                    }
                                    if (stackCompactControls) {
                                        Column(
                                            modifier = Modifier.fillMaxWidth(),
                                            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                        ) {
                                            remoteField(Modifier.fillMaxWidth())
                                            branchField(Modifier.fillMaxWidth())
                                        }
                                    } else {
                                        Row(
                                            modifier = Modifier.fillMaxWidth(),
                                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                        ) {
                                            remoteField(Modifier.weight(1f))
                                            branchField(Modifier.weight(1f))
                                        }
                                    }
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .heightIn(min = OrbitSpacing.touchTarget)
                                            .clip(RoundedCornerShape(8.dp))
                                            .toggleable(
                                                value = pushSetUpstream,
                                                enabled = ready,
                                                role = Role.Switch,
                                                onValueChange = { next ->
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                    pushSetUpstream = next
                                                },
                                            )
                                            .padding(vertical = OrbitSpacing.xs),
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
                                            onCheckedChange = null,
                                            enabled = ready,
                                        )
                                    }
                                    val pushPrimaryBtn: @Composable (Modifier) -> Unit = { btnMod ->
                                        GitPillButton(
                                            label = stringResource(
                                                if (pushing) R.string.w2_tools_git_push_pushing
                                                else R.string.w2_tools_git_push,
                                            ),
                                            iconRes = OrbitLucideIcons.ArrowUpToLine,
                                            primary = true,
                                            enabled = ready && review?.isGitRepo != false,
                                            onClick = {
                                                keyboardController?.hide()
                                                if (hostId == null || pushing) return@GitPillButton
                                                haptics.perform(OrbitHapticTier.ACTION)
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
                                            modifier = btnMod,
                                        )
                                    }
                                    if (isHighFontScale && pushCommand != null) {
                                        Column(
                                            modifier = Modifier.fillMaxWidth(),
                                            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                        ) {
                                            pushPrimaryBtn(Modifier.fillMaxWidth())
                                            GitPillButton(
                                                label = stringResource(R.string.nav_terminal),
                                                iconRes = OrbitLucideIcons.Terminal,
                                                enabled = ready && review?.isGitRepo != false,
                                                onClick = {
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                    onPush(pushCommand)
                                                },
                                                modifier = Modifier.fillMaxWidth(),
                                            )
                                        }
                                    } else {
                                        Row(
                                            modifier = Modifier.fillMaxWidth(),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                        ) {
                                            pushPrimaryBtn(Modifier.weight(1f))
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
                    }

                    item(key = "sp_push", contentType = "section_spacer") {
                        Spacer(modifier = Modifier.height(OrbitSpacing.lg))
                    }

                    // 5. Virtualized Stashes Section (`A22-03`: Save + List with per-entry Apply & Pop)
                    item(key = "stashes_header", contentType = "section_header") {
                        OrbitGroupedSectionHeader(
                            title = stringResource(R.string.git_stashes_section),
                            modifier = Modifier.padding(bottom = OrbitSpacing.xs + 2.dp),
                            trailing = {
                                GitPillButton(
                                    label = stringResource(R.string.git_stash_save),
                                    enabled = ready && changed.isNotEmpty(),
                                    onClick = {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        showStashSaveConfirm = true
                                    },
                                )
                            },
                        )
                    }

                    if (stashes.isEmpty()) {
                        item(key = "stashes_empty", contentType = "stash_empty") {
                            OrbitGroupedInsetCard {
                                Box(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .padding(OrbitSpacing.md),
                                ) {
                                    Text(
                                        text = stringResource(R.string.w2_tools_git_stash_empty),
                                        style = typography.subhead,
                                        color = colors.fgSecondary,
                                    )
                                }
                            }
                        }
                    } else {
                        val lastStashIdx = stashes.lastIndex
                        itemsIndexed(
                            items = stashes,
                            key = { idx, _ -> stashKeys[idx] },
                            contentType = { _, _ -> "stash_row" },
                        ) { idx, stash ->
                            val isFirst = idx == 0
                            val isLast = idx == lastStashIdx
                            val appliedMsg = stringResource(R.string.w2_tools_git_stash_applied, stash.stashRef)
                            Column(
                                modifier = Modifier.orbitGroupedCardRowSurface(
                                    isFirst = isFirst,
                                    isLast = isLast,
                                    cornerRadius = 14.dp,
                                    backgroundColor = colors.elevated,
                                    borderColor = colors.hairline,
                                ),
                            ) {
                                val stashActions: @Composable () -> Unit = {
                                    FlowRow(
                                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm, Alignment.End),
                                        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                    ) {
                                        GitPillButton(
                                            label = stringResource(R.string.w2_tools_git_stash_apply),
                                            enabled = ready,
                                            onClick = {
                                                if (localBusy) return@GitPillButton
                                                haptics.perform(OrbitHapticTier.ACTION)
                                                localBusy = true
                                                scope.launch {
                                                    try {
                                                        // Pending centralized i18n key (`A22-12`): w2_tools_git_stash_apply_failed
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
                                }
                                if (stackCompactControls) {
                                    Column(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                                        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                    ) {
                                        Text(
                                            text = stash.stashRef,
                                            style = typography.codeMedium,
                                            color = colors.fgPrimary,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                        Text(
                                            text = stash.message.ifBlank { stash.branch.orEmpty() },
                                            style = typography.meta,
                                            color = colors.fgTertiary,
                                            maxLines = 2,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                        Box(modifier = Modifier.fillMaxWidth(), contentAlignment = Alignment.CenterEnd) {
                                            stashActions()
                                        }
                                    }
                                } else {
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .heightIn(min = OrbitSpacing.touchTarget)
                                            .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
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
                                                overflow = TextOverflow.Ellipsis,
                                            )
                                            Text(
                                                text = stash.message.ifBlank { stash.branch.orEmpty() },
                                                style = typography.meta,
                                                color = colors.fgTertiary,
                                                maxLines = 2,
                                                overflow = TextOverflow.Ellipsis,
                                            )
                                        }
                                        stashActions()
                                    }
                                }
                                if (!isLast) {
                                    HorizontalDivider(
                                        thickness = OrbitSpacing.hairline,
                                        color = colors.hairline,
                                        modifier = Modifier.padding(horizontal = OrbitSpacing.md),
                                    )
                                }
                            }
                        }
                    }

                    item(key = "sp_stashes", contentType = "section_spacer") {
                        Spacer(modifier = Modifier.height(OrbitSpacing.lg))
                    }

                    // 6. Pull Request Card
                    item(key = "pr_card", contentType = "pr_card") {
                        Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs + 2.dp)) {
                            OrbitGroupedSectionHeader(
                                title = stringResource(R.string.git_pr_section),
                            )
                            OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                                val pr = scoped.gitPrStatus
                                if (pr != null && pr.number != null) {
                                    val normalizedState = pr.state?.trim()?.uppercase().orEmpty()
                                    val (prAccent, prBadgeBg) = when {
                                        normalizedState == "MERGED" -> colors.info to colors.infoBg
                                        normalizedState == "CLOSED" -> colors.dangerRemoved to colors.dangerBg
                                        pr.isDraft || normalizedState == "DRAFT" -> colors.fgSecondary to colors.subtleFill
                                        else -> colors.directAdded to colors.successBg
                                    }
                                    val titleLineHeightDp = with(density) { typography.subheadSemiBold.lineHeight.toDp() }
                                    Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                                        Row(
                                            modifier = Modifier.fillMaxWidth(),
                                            verticalAlignment = Alignment.Top,
                                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                        ) {
                                            Box(
                                                modifier = Modifier.height(titleLineHeightDp),
                                                contentAlignment = Alignment.Center,
                                            ) {
                                                OrbitLucideIcon(
                                                    iconRes = OrbitLucideIcons.GitPullRequest,
                                                    contentDescription = null,
                                                    tint = prAccent,
                                                    size = 16.dp,
                                                )
                                            }
                                            Text(
                                                text = "#${pr.number} ${pr.title.orEmpty()}",
                                                style = typography.subheadSemiBold.copy(fontFeatureSettings = "tnum"),
                                                color = colors.fgPrimary,
                                                maxLines = 2,
                                                overflow = TextOverflow.Ellipsis,
                                                modifier = Modifier.weight(1f),
                                            )
                                            pr.state?.takeIf { it.isNotBlank() }?.let { state ->
                                                Box(
                                                    modifier = Modifier
                                                        .clip(CircleShape)
                                                        .background(prBadgeBg, CircleShape)
                                                        .padding(horizontal = 8.dp, vertical = 2.dp),
                                                ) {
                                                    Text(
                                                        text = state.uppercase(),
                                                        style = typography.metaSemiBold,
                                                        color = prAccent,
                                                        maxLines = 1,
                                                        softWrap = false,
                                                    )
                                                }
                                            }
                                        }

                                        val checksLabel = stringResource(
                                            R.string.w2_tools_git_pr_checks_summary,
                                            pr.passingChecks.toInt(),
                                            pr.failingChecks.toInt(),
                                        )
                                        val checksColor = if (pr.failingChecks > 0u) colors.dangerRemoved else colors.fgTertiary
                                        val prUrl = pr.url?.takeIf { it.isNotBlank() }
                                        val prLinkActions: (@Composable () -> Unit)? = prUrl?.let { url ->
                                            {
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

                                                FlowRow(
                                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm, Alignment.End),
                                                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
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

                                        if (stackCompactControls && prLinkActions != null) {
                                            Column(
                                                modifier = Modifier.fillMaxWidth(),
                                                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                            ) {
                                                Text(
                                                    text = checksLabel,
                                                    style = typography.meta,
                                                    color = checksColor,
                                                    maxLines = 1,
                                                    overflow = TextOverflow.Ellipsis,
                                                )
                                                Box(modifier = Modifier.fillMaxWidth(), contentAlignment = Alignment.CenterEnd) {
                                                    prLinkActions()
                                                }
                                            }
                                        } else {
                                            Row(
                                                modifier = Modifier.fillMaxWidth(),
                                                verticalAlignment = Alignment.CenterVertically,
                                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                            ) {
                                                Text(
                                                    text = checksLabel,
                                                    style = typography.meta,
                                                    color = checksColor,
                                                    maxLines = 1,
                                                    overflow = TextOverflow.Ellipsis,
                                                    modifier = Modifier.weight(1f),
                                                )
                                                prLinkActions?.invoke()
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
                                            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Next),
                                        )
                                        GitTextInputBox(
                                            value = prBody,
                                            onValueChange = { prBody = it },
                                            placeholder = stringResource(R.string.git_pr_body_placeholder),
                                            singleLine = false,
                                            minHeight = 64.dp,
                                        )
                                        Row(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .heightIn(min = OrbitSpacing.touchTarget)
                                                .clip(RoundedCornerShape(8.dp))
                                                .toggleable(
                                                    value = prDraft,
                                                    enabled = ready,
                                                    role = Role.Switch,
                                                    onValueChange = { next ->
                                                        haptics.perform(OrbitHapticTier.SELECTION)
                                                        prDraft = next
                                                    },
                                                )
                                                .padding(vertical = OrbitSpacing.xs),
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
                                                onCheckedChange = null,
                                                enabled = ready,
                                            )
                                        }
                                        GitPillButton(
                                            label = stringResource(R.string.git_create_pr),
                                            iconRes = OrbitLucideIcons.GitPullRequest,
                                            primary = true,
                                            enabled = ready && prTitle.isNotBlank(),
                                            onClick = {
                                                keyboardController?.hide()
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
    minHeight: Dp = 40.dp,
    keyboardOptions: KeyboardOptions = KeyboardOptions.Default,
    keyboardActions: KeyboardActions = KeyboardActions.Default,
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
                color = colors.fgTertiary,
                maxLines = if (singleLine) 1 else 2,
                overflow = TextOverflow.Ellipsis,
            )
        }
        BasicTextField(
            value = value,
            onValueChange = onValueChange,
            singleLine = singleLine,
            keyboardOptions = keyboardOptions,
            keyboardActions = keyboardActions,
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
        !enabled -> colors.fgTertiary
        primary -> colors.onPrimary
        destructive -> colors.dangerRemoved
        else -> colors.fgPrimary
    }
    Row(
        modifier = modifier
            .minimumInteractiveComponentSize()
            .heightIn(min = 36.dp)
            .clip(CircleShape)
            .background(bg, CircleShape)
            .then(
                if (!primary && !destructive) Modifier.border(OrbitSpacing.hairline, colors.hairline, CircleShape)
                else Modifier,
            )
            .semantics(mergeDescendants = true) {}
            .then(
                if (onLongClick != null) {
                    Modifier.combinedClickable(
                        enabled = enabled,
                        role = Role.Button,
                        onClick = onClick,
                        onLongClick = onLongClick,
                    )
                } else {
                    Modifier.clickable(
                        enabled = enabled,
                        role = Role.Button,
                        onClick = onClick,
                    )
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
