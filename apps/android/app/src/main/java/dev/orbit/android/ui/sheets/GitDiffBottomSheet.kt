package dev.orbit.android.ui.sheets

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
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.material3.pulltorefresh.PullToRefreshDefaults
import androidx.compose.material3.pulltorefresh.rememberPullToRefreshState
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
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
import dev.orbit.android.store.fetchGitReviewForMode
import dev.orbit.android.store.gitDiscardFiles
import dev.orbit.android.store.gitPush
import dev.orbit.android.store.runScopedCoreRpc
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import kotlinx.coroutines.launch
import uniffi.orbit_ffi_uniffi.FfiDiffFile
import uniffi.orbit_ffi_uniffi.FfiDiffLine
import uniffi.orbit_ffi_uniffi.FfiDiffLineKind
import uniffi.orbit_ffi_uniffi.FfiGitReview

private const val INITIAL_DIFF_LINE_LIMIT = 120

private val AutoCollapsedLockfileNames = setOf(
    "cargo.lock",
    "package-lock.json",
    "pnpm-lock.yaml",
    "yarn.lock",
    "podfile.lock",
    "gemfile.lock",
    "composer.lock",
    "poetry.lock",
    "bun.lock",
    "bun.lockb",
)

/**
 * Auto-collapses lockfiles and generated bindings by default while keeping
 * handwritten source files expanded for instant review.
 */
internal fun shouldAutoCollapseDiffFile(path: String): Boolean {
    val normalized = path.replace('\\', '/').trim().lowercase()
    val basename = normalized.substringAfterLast('/')
    if (basename in AutoCollapsedLockfileNames || basename.endsWith(".lock")) return true
    if (normalized.contains("uniffi")) return true
    if (normalized.startsWith("generated/") || normalized.contains("/generated/")) return true
    if (normalized.endsWith(".pbxproj")) return true
    return false
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun GitDiffBottomSheet(
    cwd: String,
    gitReview: FfiGitReview?,
    sessionTurnDiffs: List<FfiDiffFile>,
    stagedMode: Boolean,
    selectedPath: String?,
    isRefreshing: Boolean,
    onRefresh: () -> Unit,
    onPullRefresh: () -> Unit,
    onWrite: () -> Unit,
    onSetStagedMode: (Boolean) -> Unit,
    onSelectPath: (String?) -> Unit,
    onQuoteLine: (path: String, lineLabel: String, content: String) -> Unit,
    onDismiss: () -> Unit,
    store: OrbitAndroidStore? = null,
) {
    val colors = OrbitTheme.colors
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val resolvedStore = rememberAmbientOrbitStore(store)

    LaunchedEffect(cwd, stagedMode, selectedPath) {
        onRefresh()
    }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = colors.groupedCanvas,
        contentColor = colors.fgPrimary,
    ) {
        DiffInspectorBody(
            cwd = cwd,
            gitReview = gitReview,
            sessionTurnDiffs = sessionTurnDiffs,
            stagedMode = stagedMode,
            selectedPath = selectedPath,
            isRefreshing = isRefreshing,
            onPullRefresh = onPullRefresh,
            onWrite = onWrite,
            onSetStagedMode = onSetStagedMode,
            onSelectPath = onSelectPath,
            onQuoteLine = onQuoteLine,
            onClose = onDismiss,
            store = resolvedStore,
            modifier = Modifier
                .fillMaxWidth()
                .fillMaxHeight(0.92f)
                .navigationBarsPadding(),
        )
    }
}

/**
 * Inline right-hand 360.dp Diff Inspector Pane used on Large Landscape Tablets
 * (>= 1024.dp): PermanentDrawer 260dp + Stage weight(1f) + GitDiffInspector 360dp.
 */
@Composable
fun GitDiffInspectorPane(
    cwd: String,
    gitReview: FfiGitReview?,
    sessionTurnDiffs: List<FfiDiffFile>,
    stagedMode: Boolean,
    selectedPath: String?,
    isRefreshing: Boolean,
    onRefresh: () -> Unit,
    onPullRefresh: () -> Unit,
    onWrite: () -> Unit,
    onSetStagedMode: (Boolean) -> Unit,
    onSelectPath: (String?) -> Unit,
    onQuoteLine: (path: String, lineLabel: String, content: String) -> Unit,
    onClose: () -> Unit,
    modifier: Modifier = Modifier,
    store: OrbitAndroidStore? = null,
) {
    val colors = OrbitTheme.colors
    val resolvedStore = rememberAmbientOrbitStore(store)

    LaunchedEffect(cwd, stagedMode, selectedPath) {
        onRefresh()
    }

    Row(modifier = modifier.fillMaxHeight()) {
        Box(
            modifier = Modifier
                .width(OrbitSpacing.hairline)
                .fillMaxHeight()
                .background(colors.hairline),
        )
        DiffInspectorBody(
            cwd = cwd,
            gitReview = gitReview,
            sessionTurnDiffs = sessionTurnDiffs,
            stagedMode = stagedMode,
            selectedPath = selectedPath,
            isRefreshing = isRefreshing,
            onPullRefresh = onPullRefresh,
            onWrite = onWrite,
            onSetStagedMode = onSetStagedMode,
            onSelectPath = onSelectPath,
            onQuoteLine = onQuoteLine,
            onClose = onClose,
            store = resolvedStore,
            modifier = Modifier
                .width(360.dp)
                .fillMaxHeight()
                .background(colors.groupedCanvas)
                .statusBarsPadding()
                .navigationBarsPadding(),
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun DiffInspectorBody(
    cwd: String,
    gitReview: FfiGitReview?,
    sessionTurnDiffs: List<FfiDiffFile>,
    stagedMode: Boolean,
    selectedPath: String?,
    isRefreshing: Boolean,
    onPullRefresh: () -> Unit,
    onWrite: () -> Unit,
    onSetStagedMode: (Boolean) -> Unit,
    onSelectPath: (String?) -> Unit,
    onQuoteLine: (path: String, lineLabel: String, content: String) -> Unit,
    onClose: (() -> Unit)?,
    store: OrbitAndroidStore?,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val pullRefreshState = rememberPullToRefreshState()

    val storeState = store?.state?.collectAsStateWithLifecycle()?.value
    val activeHostId = storeState?.selectedHostId ?: gitReview?.hostId

    var fileSearchQuery by rememberSaveable(cwd, stagedMode) { mutableStateOf("") }
    val normalizedFileQuery = remember(fileSearchQuery) { fileSearchQuery.trim().lowercase() }

    // Mode-isolated scoped diff snapshot guarded by OrbitHostRequestScope + cwdIdentityEpoch (`H-41`, `H-47`)
    var scopedReview by remember(activeHostId, cwd, stagedMode) { mutableStateOf<FfiGitReview?>(null) }
    var scopedFetchSeq by remember(activeHostId, cwd, stagedMode) { mutableLongStateOf(0L) }
    var localMutationBusy by remember(activeHostId, cwd) { mutableStateOf(false) }
    var discardTarget by remember(activeHostId, cwd) { mutableStateOf<Pair<String, Boolean>?>(null) }
    var showPushDialog by remember(activeHostId, cwd) { mutableStateOf(false) }
    var pushing by remember(activeHostId, cwd) { mutableStateOf(false) }

    suspend fun reloadScopedModeReview() {
        val activeStore = store ?: return
        val hid = activeHostId ?: return
        val outcome = activeStore.fetchGitReviewForMode(
            hostId = hid,
            cwd = cwd,
            path = selectedPath,
            staged = stagedMode,
        )
        if (outcome is OrbitScopedOutcome.Success) {
            val fresh = outcome.value
            val prev = scopedReview
            // Never revert to a stale cwdIdentityEpoch or stale diffRevision after a mutation
            val epochOk = prev == null || fresh.cwdIdentityEpoch >= prev.cwdIdentityEpoch
            val revOk = prev == null || fresh.cwdIdentityEpoch > prev.cwdIdentityEpoch || fresh.diffRevision >= prev.diffRevision
            if (epochOk && revOk) {
                scopedReview = fresh
            }
        }
    }

    LaunchedEffect(activeHostId, cwd, stagedMode, selectedPath, gitReview?.revision, scopedFetchSeq) {
        reloadScopedModeReview()
    }

    val effectiveReview: FfiGitReview? = remember(scopedReview, gitReview, activeHostId, cwd, stagedMode) {
        val matchingProp = gitReview?.takeIf {
            (activeHostId == null || it.hostId == activeHostId) && it.cwd == cwd
        }
        val matchingScoped = scopedReview?.takeIf {
            (activeHostId == null || it.hostId == activeHostId) && it.cwd == cwd && it.staged == stagedMode
        }
        when {
            matchingScoped != null && matchingProp != null && matchingProp.staged == stagedMode -> {
                if (matchingScoped.cwdIdentityEpoch > matchingProp.cwdIdentityEpoch ||
                    (matchingScoped.cwdIdentityEpoch == matchingProp.cwdIdentityEpoch &&
                        matchingScoped.diffRevision >= matchingProp.diffRevision)
                ) {
                    matchingScoped
                } else {
                    matchingProp
                }
            }
            matchingScoped != null -> matchingScoped
            matchingProp != null && matchingProp.staged == stagedMode -> matchingProp
            else -> matchingProp
        }
    }

    val isModeMismatchPending = effectiveReview != null && effectiveReview.staged != stagedMode
    val isDiffLoading = isModeMismatchPending ||
        (effectiveReview != null && (effectiveReview.diffInFlight || effectiveReview.statusReverifyPending))
    val isDiffUnverified = effectiveReview != null &&
        !isDiffLoading &&
        effectiveReview.lastDiffErrorRevision > 0uL &&
        effectiveReview.lastDiffErrorRevision >= effectiveReview.diffRevision

    val repoDiffFiles = if (isModeMismatchPending) emptyList() else effectiveReview?.diffFiles.orEmpty()
    val effectiveFiles = when {
        repoDiffFiles.isNotEmpty() -> repoDiffFiles
        !isDiffLoading && !stagedMode && effectiveReview?.isGitRepo != true -> sessionTurnDiffs
        !isDiffLoading && effectiveReview == null -> sessionTurnDiffs
        else -> emptyList()
    }
    val queryMatchedFiles = remember(effectiveFiles, normalizedFileQuery) {
        if (normalizedFileQuery.isEmpty()) {
            effectiveFiles
        } else {
            effectiveFiles.filter { it.path.lowercase().contains(normalizedFileQuery) }
        }
    }
    val visibleFiles = remember(queryMatchedFiles, selectedPath) {
        if (selectedPath != null) {
            queryMatchedFiles.filter { it.path == selectedPath }
        } else {
            queryMatchedFiles
        }
    }

    // Per-file manual collapse overrides (defaults to shouldAutoCollapseDiffFile)
    val collapsedOverrides = remember(cwd, stagedMode) { mutableStateMapOf<String, Boolean>() }
    // Per-file "Show all N lines" expansion state beyond INITIAL_DIFF_LINE_LIMIT (120)
    val showAllLinesMap = remember(cwd, stagedMode) { mutableStateMapOf<String, Boolean>() }
    val codePanState = rememberOrbitSyncedHorizontalPanState(
        activeHostId,
        cwd,
        stagedMode,
        selectedPath,
        scopedFetchSeq,
        effectiveReview?.diffRevision,
        normalizedFileQuery,
    )

    fun runScopedStageToggle(paths: List<String>, all: Boolean) {
        val activeStore = store ?: return
        val hid = activeHostId ?: return
        if (localMutationBusy) return
        localMutationBusy = true
        val unstage = stagedMode
        scope.launch {
            try {
                val outcome = activeStore.runScopedCoreRpc(
                    hostId = hid,
                    fallbackError = if (unstage) "Failed to unstage files" else "Failed to stage files",
                ) { core, resolvedHid ->
                    if (unstage) {
                        core.gitUnstagePaths(resolvedHid, cwd, paths, all)
                    } else {
                        core.gitStagePaths(resolvedHid, cwd, paths, all)
                    }
                }
                when (outcome) {
                    is OrbitScopedOutcome.Success -> {
                        val toastMsg = when {
                            unstage && all -> "Unstaged all changes"
                            unstage -> "Unstaged ${paths.size} file(s)"
                            all -> "Staged all changes"
                            else -> "Staged ${paths.size} file(s)"
                        }
                        activeStore.showToast(toastMsg)
                        onPullRefresh()
                        scopedFetchSeq += 1L
                    }
                    is OrbitScopedOutcome.Failure -> {
                        haptics.perform(OrbitHapticTier.WARNING)
                        activeStore.showToast(outcome.message)
                    }
                    OrbitScopedOutcome.Stale -> Unit
                }
            } finally {
                localMutationBusy = false
            }
        }
    }

    val anyVisibleExpanded = visibleFiles.any { f ->
        !(collapsedOverrides[f.path] ?: shouldAutoCollapseDiffFile(f.path))
    }

    val canMutate = store != null &&
        activeHostId != null &&
        effectiveReview?.isGitRepo == true &&
        !localMutationBusy &&
        storeState?.gitMutationBusy != true

    // Typed-filename destructive discard confirmation dialog (`H-41`)
    discardTarget?.let { (targetPath, isUntracked) ->
        val discardSuccessMsg = stringResource(R.string.w2_tools_git_discard_success, OrbitFormatters.shortPath(targetPath))
        GitDiscardConfirmDialog(
            targetPath = targetPath,
            initialIncludeUntracked = isUntracked,
            busy = localMutationBusy,
            onConfirm = { includeUntracked ->
                val activeStore = store ?: return@GitDiscardConfirmDialog
                val hid = activeHostId ?: return@GitDiscardConfirmDialog
                if (localMutationBusy) return@GitDiscardConfirmDialog
                localMutationBusy = true
                scope.launch {
                    try {
                        val outcome = activeStore.gitDiscardFiles(
                            hostId = hid,
                            cwd = cwd,
                            paths = listOf(targetPath),
                            includeUntracked = includeUntracked,
                        )
                        when (outcome) {
                            is OrbitScopedOutcome.Success -> {
                                haptics.perform(OrbitHapticTier.WARNING)
                                discardTarget = null
                                activeStore.showToast(discardSuccessMsg)
                                onPullRefresh()
                                scopedFetchSeq += 1L
                            }
                            is OrbitScopedOutcome.Failure -> {
                                haptics.perform(OrbitHapticTier.WARNING)
                                activeStore.showToast(outcome.message)
                            }
                            OrbitScopedOutcome.Stale -> Unit
                        }
                    } finally {
                        localMutationBusy = false
                    }
                }
            },
            onDismiss = { discardTarget = null },
        )
    }

    // Native direct Push modal dialog (`H-41`)
    if (showPushDialog && store != null && activeHostId != null) {
        var remoteDraft by remember { mutableStateOf("") }
        var branchDraft by remember { mutableStateOf("") }
        var setUpstream by remember { mutableStateOf(false) }
        val pushFailedFallback = stringResource(R.string.w2_tools_git_push_failed)

        AlertDialog(
            onDismissRequest = { if (!pushing) showPushDialog = false },
            containerColor = colors.surfaceOverlay,
            title = {
                Text(
                    text = stringResource(R.string.w2_tools_git_push_section),
                    style = typography.bodySemiBold,
                    color = colors.fgPrimary,
                )
            },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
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
                        if (remoteDraft.isEmpty()) {
                            Text(
                                text = stringResource(R.string.w2_tools_git_push_remote_placeholder),
                                style = typography.code,
                                color = colors.fgMuted,
                                maxLines = 1,
                            )
                        }
                        BasicTextField(
                            value = remoteDraft,
                            onValueChange = { remoteDraft = it },
                            singleLine = true,
                            enabled = !pushing,
                            textStyle = typography.code.copy(color = colors.fgPrimary),
                            cursorBrush = SolidColor(colors.primary),
                            modifier = Modifier.fillMaxWidth(),
                        )
                    }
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
                        if (branchDraft.isEmpty()) {
                            Text(
                                text = effectiveReview?.branch?.takeIf { it.isNotBlank() }
                                    ?: stringResource(R.string.w2_tools_git_push_branch_placeholder),
                                style = typography.code,
                                color = colors.fgMuted,
                                maxLines = 1,
                            )
                        }
                        BasicTextField(
                            value = branchDraft,
                            onValueChange = { branchDraft = it },
                            singleLine = true,
                            enabled = !pushing,
                            textStyle = typography.code.copy(color = colors.fgPrimary),
                            cursorBrush = SolidColor(colors.primary),
                            modifier = Modifier.fillMaxWidth(),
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
                            checked = setUpstream,
                            onCheckedChange = { setUpstream = it },
                            enabled = !pushing,
                        )
                    }
                }
            },
            confirmButton = {
                TextButton(
                    enabled = !pushing,
                    onClick = {
                        pushing = true
                        val rem = remoteDraft.trim().ifEmpty { null }
                        val br = branchDraft.trim().ifEmpty { null }
                        val up = setUpstream
                        scope.launch {
                            try {
                                val outcome = store.gitPush(
                                    hostId = activeHostId,
                                    cwd = cwd,
                                    remote = rem,
                                    branch = br,
                                    setUpstream = up,
                                )
                                when (outcome) {
                                    is OrbitScopedOutcome.Success -> {
                                        haptics.perform(OrbitHapticTier.SUCCESS)
                                        showPushDialog = false
                                        store.showToast(
                                            context.getString(
                                                R.string.w2_tools_git_push_success,
                                                outcome.value.branch,
                                                outcome.value.remote,
                                            ),
                                        )
                                        onPullRefresh()
                                        scopedFetchSeq += 1L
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
                ) {
                    Text(
                        text = stringResource(
                            if (pushing) R.string.w2_tools_git_push_pushing else R.string.w2_tools_git_push,
                        ),
                        style = typography.subheadSemiBold,
                        color = colors.primary,
                    )
                }
            },
            dismissButton = {
                TextButton(enabled = !pushing, onClick = { showPushDialog = false }) {
                    Text(
                        text = stringResource(R.string.nav_cancel),
                        style = typography.subheadMedium,
                        color = colors.fgSecondary,
                    )
                }
            },
        )
    }

    Column(modifier = modifier) {
        // Header Row: Branch + Ahead/Behind + Close
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.xs),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        ) {
            Column(modifier = Modifier.weight(1f)) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.GitBranch,
                        contentDescription = null,
                        tint = colors.fgSecondary,
                        size = 16.dp,
                    )
                    Text(
                        text = effectiveReview?.branch ?: OrbitFormatters.shortPath(cwd),
                        style = typography.title,
                        color = colors.fgPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f, fill = false),
                    )
                    if (effectiveReview != null && (effectiveReview.ahead > 0u || effectiveReview.behind > 0u)) {
                        Text(
                            text = "↑${effectiveReview.ahead} ↓${effectiveReview.behind}",
                            style = typography.metaMedium,
                            color = colors.fgSecondary,
                            maxLines = 1,
                            softWrap = false,
                        )
                    }
                }
                Text(
                    text = stringResource(R.string.w2_tools_git_quote_hint),
                    style = typography.meta,
                    color = colors.fgMuted,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }

            if (onClose != null) {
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
        }

        // Unstaged / Staged Segmented Track
        val trackShape = RoundedCornerShape(OrbitSpacing.md)
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.xs)
                .background(colors.code, trackShape)
                .border(OrbitSpacing.hairline, colors.hairline, trackShape)
                .padding(OrbitSpacing.xs / 2),
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
        ) {
            listOf(
                false to stringResource(R.string.git_unstaged),
                true to stringResource(R.string.git_staged),
            ).forEach { (isStaged, label) ->
                val selected = stagedMode == isStaged
                val segShape = RoundedCornerShape(OrbitSpacing.sm)
                Box(
                    modifier = Modifier
                        .weight(1f)
                        .heightIn(min = 36.dp)
                        .clip(segShape)
                        .background(if (selected) colors.elevated else Color.Transparent, segShape)
                        .then(
                            if (selected) Modifier.border(OrbitSpacing.hairline, colors.hairline, segShape)
                            else Modifier,
                        )
                        .clickable {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            onSetStagedMode(isStaged)
                        }
                        .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.xs),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text = label,
                        style = typography.subheadSemiBold,
                        color = if (selected) colors.fgPrimary else colors.fgSecondary,
                        maxLines = 1,
                        softWrap = false,
                    )
                }
            }
        }

        // Compact Git Action Strip (Stage/Unstage All · Changes/Commit · Direct Push)
        if (effectiveReview?.isGitRepo == true) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .horizontalScroll(rememberScrollState())
                    .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.xs),
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                GitPillButton(
                    label = stringResource(R.string.git_changes),
                    iconRes = OrbitLucideIcons.FilePenLine,
                    primary = true,
                    onClick = {
                        haptics.perform(OrbitHapticTier.SELECTION)
                        onWrite()
                    },
                )
                if (store != null && activeHostId != null) {
                    GitPillButton(
                        label = stringResource(
                            if (stagedMode) R.string.git_unstage_all else R.string.git_stage_all,
                        ),
                        enabled = canMutate && effectiveReview.changedFiles.isNotEmpty(),
                        onClick = {
                            haptics.perform(OrbitHapticTier.ACTION)
                            runScopedStageToggle(emptyList(), true)
                        },
                    )
                    GitPillButton(
                        label = stringResource(R.string.w2_tools_git_push),
                        iconRes = OrbitLucideIcons.ArrowUpToLine,
                        enabled = canMutate,
                        onClick = {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            showPushDialog = true
                        },
                    )
                }
            }
        }

        // Instant File Filter Search + Collapse All / Expand Code Action + Horizontal File Jump Chips
        if (effectiveFiles.isNotEmpty()) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.xs),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                val filterShape = RoundedCornerShape(10.dp)
                Row(
                    modifier = Modifier
                        .weight(1f)
                        .heightIn(min = 40.dp)
                        .clip(filterShape)
                        .background(colors.elevated, filterShape)
                        .border(OrbitSpacing.hairline, colors.hairline, filterShape)
                        .padding(start = OrbitSpacing.sm),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.Search,
                        contentDescription = null,
                        tint = colors.fgMuted,
                        size = 15.dp,
                    )
                    Box(modifier = Modifier.weight(1f)) {
                        if (fileSearchQuery.isEmpty()) {
                            Text(
                                text = stringResource(R.string.w2_tools_git_filter_placeholder),
                                style = typography.subhead,
                                color = colors.fgMuted,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        BasicTextField(
                            value = fileSearchQuery,
                            onValueChange = { fileSearchQuery = it },
                            singleLine = true,
                            textStyle = typography.subhead.copy(color = colors.fgPrimary),
                            cursorBrush = SolidColor(colors.primary),
                            modifier = Modifier.fillMaxWidth(),
                        )
                    }
                    if (fileSearchQuery.isNotEmpty()) {
                        Box(
                            modifier = Modifier
                                .size(36.dp)
                                .clip(CircleShape)
                                .clickable {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    fileSearchQuery = ""
                                },
                            contentAlignment = Alignment.Center,
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.X,
                                contentDescription = stringResource(R.string.w2_tools_files_clear_search_a11y),
                                tint = colors.fgMuted,
                                size = 14.dp,
                            )
                        }
                    } else {
                        Spacer(modifier = Modifier.width(OrbitSpacing.sm))
                    }
                }

                val toggleActionShape = RoundedCornerShape(10.dp)
                Box(
                    modifier = Modifier
                        .heightIn(min = 40.dp)
                        .clip(toggleActionShape)
                        .background(colors.elevated, toggleActionShape)
                        .border(OrbitSpacing.hairline, colors.hairline, toggleActionShape)
                        .clickable {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            if (anyVisibleExpanded) {
                                visibleFiles.forEach { f -> collapsedOverrides[f.path] = true }
                            } else {
                                val allAutoCollapsed = visibleFiles.all { shouldAutoCollapseDiffFile(it.path) }
                                visibleFiles.forEach { f ->
                                    collapsedOverrides[f.path] = if (allAutoCollapsed) {
                                        false
                                    } else {
                                        shouldAutoCollapseDiffFile(f.path)
                                    }
                                }
                            }
                        }
                        .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.xs),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text = stringResource(
                            if (anyVisibleExpanded) R.string.w2_tools_git_collapse_all
                            else R.string.w2_tools_git_expand_code,
                        ),
                        style = typography.metaSemiBold,
                        color = colors.fgSecondary,
                        maxLines = 1,
                        softWrap = false,
                    )
                }
            }

            if (queryMatchedFiles.isNotEmpty()) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .horizontalScroll(rememberScrollState())
                        .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.xs),
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                ) {
                    FileFilterChip(
                        label = stringResource(R.string.w2_tools_git_all_files, queryMatchedFiles.size),
                        additions = 0u,
                        deletions = 0u,
                        selected = selectedPath == null,
                        onClick = { onSelectPath(null) },
                    )
                    queryMatchedFiles.forEach { df ->
                        FileFilterChip(
                            label = OrbitFormatters.shortPath(df.path),
                            additions = df.additions,
                            deletions = df.deletions,
                            selected = selectedPath == df.path,
                            onClick = {
                                val nextPath = if (selectedPath == df.path) null else df.path
                                if (nextPath != null) {
                                    collapsedOverrides[nextPath] = false
                                }
                                onSelectPath(nextPath)
                            },
                        )
                    }
                }
            }
        }

        HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

        // Native Pull-to-Refresh + Flattened Virtualized Diff Hunk List (Sheet-Safe Nested Scroll `H-35`)
        PullToRefreshBox(
            isRefreshing = isRefreshing,
            onRefresh = {
                onPullRefresh()
                scopedFetchSeq += 1L
            },
            state = pullRefreshState,
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth(),
            indicator = {
                PullToRefreshDefaults.Indicator(
                    state = pullRefreshState,
                    isRefreshing = isRefreshing,
                    containerColor = colors.elevated,
                    color = colors.primary,
                    modifier = Modifier.align(Alignment.TopCenter),
                )
            },
        ) {
            if (visibleFiles.isEmpty()) {
                Box(
                    modifier = Modifier
                        .fillMaxSize()
                        .verticalScroll(rememberScrollState())
                        .padding(OrbitSpacing.xl),
                    contentAlignment = Alignment.Center,
                ) {
                    Column(
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                    ) {
                        when {
                            isDiffLoading -> {
                                CircularProgressIndicator(
                                    modifier = Modifier.size(20.dp),
                                    strokeWidth = 2.dp,
                                    color = colors.fgSecondary,
                                )
                                Text(
                                    text = stringResource(
                                        if (stagedMode) R.string.w2_tools_git_loading_staged
                                        else R.string.w2_tools_git_loading_unstaged,
                                    ),
                                    style = typography.subhead,
                                    color = colors.fgSecondary,
                                )
                            }
                            isDiffUnverified -> {
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.TriangleAlert,
                                    contentDescription = null,
                                    tint = colors.warning,
                                    size = 24.dp,
                                )
                                Text(
                                    text = stringResource(R.string.w2_tools_git_diff_unverified),
                                    style = typography.subhead,
                                    color = colors.fgPrimary,
                                    textAlign = TextAlign.Center,
                                )
                                GitPillButton(
                                    label = stringResource(R.string.w2_tools_git_retry),
                                    primary = true,
                                    onClick = {
                                        onPullRefresh()
                                        scopedFetchSeq += 1L
                                    },
                                )
                            }
                            effectiveFiles.isNotEmpty() -> {
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.Search,
                                    contentDescription = null,
                                    tint = colors.fgMuted,
                                    size = 24.dp,
                                )
                                Text(
                                    text = stringResource(R.string.w2_tools_git_no_matching_files),
                                    style = typography.subhead,
                                    color = colors.fgMuted,
                                )
                            }
                            else -> {
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.CircleCheck,
                                    contentDescription = null,
                                    tint = colors.fgMuted,
                                    size = 24.dp,
                                )
                                Text(
                                    text = stringResource(R.string.w2_tools_git_working_tree_clean),
                                    style = typography.subhead,
                                    color = colors.fgMuted,
                                )
                            }
                        }
                    }
                }
            } else {
                LazyColumn(
                    modifier = Modifier
                        .fillMaxSize()
                        .orbitSyncedHorizontalPanContainer(codePanState),
                    contentPadding = PaddingValues(OrbitSpacing.lg),
                ) {
                    visibleFiles.forEachIndexed { fileIdx, file ->
                        val autoCollapsed = shouldAutoCollapseDiffFile(file.path)
                        val isCollapsed = collapsedOverrides[file.path] ?: autoCollapsed
                        val showAll = showAllLinesMap[file.path] == true
                        val totalLines = file.lines.size
                        val displayedLines = if (isCollapsed) {
                            emptyList()
                        } else if (showAll || totalLines <= INITIAL_DIFF_LINE_LIMIT) {
                            file.lines
                        } else {
                            file.lines.subList(0, INITIAL_DIFF_LINE_LIMIT)
                        }
                        val hasShowAllRow = !isCollapsed && !showAll && totalLines > INITIAL_DIFF_LINE_LIMIT
                        val isUntracked = effectiveReview?.changedFiles?.firstOrNull {
                            it.path == file.path
                        }?.untracked == true

                        // 1. Flattened File Header Item (sibling clickable areas, zero nested button-in-button)
                        item(
                            key = "hdr:$fileIdx:${file.path}",
                            contentType = "diff_header",
                        ) {
                            DiffFileHeaderRow(
                                file = file,
                                isCollapsed = isCollapsed,
                                isAutoGenerated = autoCollapsed,
                                hasBodyBelow = displayedLines.isNotEmpty() || hasShowAllRow,
                                stagedMode = stagedMode,
                                showQuickActions = canMutate,
                                onToggleCollapse = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    collapsedOverrides[file.path] = !isCollapsed
                                },
                                onToggleStage = {
                                    haptics.perform(OrbitHapticTier.ACTION)
                                    runScopedStageToggle(listOf(file.path), false)
                                },
                                onRequestDiscard = {
                                    haptics.perform(OrbitHapticTier.WARNING)
                                    discardTarget = file.path to isUntracked
                                },
                            )
                        }

                        // 2. Flattened Virtualized Diff Line Items
                        if (displayedLines.isNotEmpty()) {
                            itemsIndexed(
                                items = displayedLines,
                                key = { idx, _ -> "ln:$fileIdx:${file.path}:$idx" },
                                contentType = { _, _ -> "diff_line" },
                            ) { idx, ln ->
                                val isLastItemInCard = !hasShowAllRow && idx == displayedLines.lastIndex
                                VirtualizedDiffLineRow(
                                    line = ln,
                                    horizontalPanState = codePanState,
                                    isBottomRounded = isLastItemInCard,
                                    onTapQuote = {
                                        haptics.perform(OrbitHapticTier.ACTION)
                                        val lineNum = ln.newLine ?: ln.oldLine
                                        val lineLabel = lineNum?.let { "L$it" } ?: "hunk"
                                        onQuoteLine(file.path, lineLabel, ln.content)
                                    },
                                )
                            }
                        }

                        // 3. Per-File 120-Line Expansion Row
                        if (hasShowAllRow) {
                            item(
                                key = "more:$fileIdx:${file.path}",
                                contentType = "diff_show_all",
                            ) {
                                ShowAllDiffLinesRow(
                                    totalLines = totalLines,
                                    onExpandAll = {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        showAllLinesMap[file.path] = true
                                    },
                                )
                            }
                        }

                        // 4. Inter-File Spacer
                        item(
                            key = "sp:$fileIdx:${file.path}",
                            contentType = "diff_spacer",
                        ) {
                            Spacer(modifier = Modifier.height(OrbitSpacing.lg))
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun FileFilterChip(
    label: String,
    additions: UInt,
    deletions: UInt,
    selected: Boolean,
    onClick: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val shape = CircleShape

    Row(
        modifier = Modifier
            .heightIn(min = 34.dp)
            .clip(shape)
            .background(if (selected) colors.elevated else Color.Transparent, shape)
            .border(
                OrbitSpacing.hairline,
                if (selected) colors.primary else colors.hairline,
                shape,
            )
            .clickable { onClick() }
            .padding(horizontal = 10.dp, vertical = OrbitSpacing.xs),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
    ) {
        Text(
            text = label,
            style = typography.codeMedium,
            color = if (selected) colors.fgPrimary else colors.fgSecondary,
            maxLines = 1,
            softWrap = false,
        )
        if (additions > 0u) {
            Text("+$additions", style = typography.metaMedium, color = colors.directAdded, maxLines = 1)
        }
        if (deletions > 0u) {
            Text("-$deletions", style = typography.metaMedium, color = colors.dangerRemoved, maxLines = 1)
        }
    }
}

@Composable
private fun DiffFileHeaderRow(
    file: FfiDiffFile,
    isCollapsed: Boolean,
    isAutoGenerated: Boolean,
    hasBodyBelow: Boolean,
    stagedMode: Boolean,
    showQuickActions: Boolean,
    onToggleCollapse: () -> Unit,
    onToggleStage: () -> Unit,
    onRequestDiscard: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val shape = if (hasBodyBelow) {
        RoundedCornerShape(topStart = OrbitSpacing.md, topEnd = OrbitSpacing.md)
    } else {
        RoundedCornerShape(OrbitSpacing.md)
    }

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(shape)
            .background(colors.elevated, shape)
            .border(OrbitSpacing.hairline, colors.hairline, shape),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = OrbitSpacing.touchTarget)
                .padding(horizontal = OrbitSpacing.sm, vertical = 6.dp),
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            // Sibling clickable header collapse area (zero nested click targets!)
            Row(
                modifier = Modifier
                    .weight(1f)
                    .clip(RoundedCornerShape(8.dp))
                    .clickable { onToggleCollapse() }
                    .padding(horizontal = OrbitSpacing.xs, vertical = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
            ) {
                OrbitLucideIcon(
                    iconRes = if (isCollapsed) OrbitLucideIcons.ChevronRight else OrbitLucideIcons.ChevronDown,
                    contentDescription = null,
                    tint = colors.fgMuted,
                    size = 14.dp,
                )
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = file.path,
                        style = typography.codeMedium,
                        color = colors.fgPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    if (isCollapsed) {
                        val collapsedHint = if (isAutoGenerated) {
                            stringResource(R.string.w2_tools_git_collapsed_generated, file.lines.size)
                        } else {
                            stringResource(R.string.w2_tools_git_collapsed_lines, file.lines.size)
                        }
                        Text(
                            text = collapsedHint,
                            style = typography.meta,
                            color = colors.fgMuted,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
                if (file.additions > 0u) {
                    Text(
                        text = "+${file.additions}",
                        style = typography.metaMedium,
                        color = colors.directAdded,
                        maxLines = 1,
                        softWrap = false,
                    )
                }
                if (file.deletions > 0u) {
                    Text(
                        text = "-${file.deletions}",
                        style = typography.metaMedium,
                        color = colors.dangerRemoved,
                        maxLines = 1,
                        softWrap = false,
                    )
                }
            }

            if (showQuickActions) {
                if (!stagedMode) {
                    Box(
                        modifier = Modifier
                            .size(30.dp)
                            .clip(CircleShape)
                            .background(
                                colors.dangerRemoved.copy(alpha = if (colors.isDark) 0.16f else 0.10f),
                                CircleShape,
                            )
                            .clickable { onRequestDiscard() },
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.Trash2,
                            contentDescription = stringResource(R.string.w2_tools_git_discard),
                            tint = colors.dangerRemoved,
                            size = 13.dp,
                        )
                    }
                }
                Box(
                    modifier = Modifier
                        .heightIn(min = 30.dp)
                        .clip(CircleShape)
                        .background(colors.subtleFill, CircleShape)
                        .border(OrbitSpacing.hairline, colors.hairline, CircleShape)
                        .clickable { onToggleStage() }
                        .padding(horizontal = 10.dp, vertical = 4.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text = stringResource(
                            if (stagedMode) R.string.git_unstage_file else R.string.git_stage_file,
                        ),
                        style = typography.metaSemiBold,
                        color = colors.fgPrimary,
                        maxLines = 1,
                    )
                }
            }
        }
        if (hasBodyBelow) {
            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)
        }
    }
}

@Composable
private fun VirtualizedDiffLineRow(
    line: FfiDiffLine,
    horizontalPanState: OrbitSyncedHorizontalPanState,
    isBottomRounded: Boolean,
    onTapQuote: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography

    val tintBg = when (line.kind) {
        FfiDiffLineKind.ADDED -> colors.diffAddedBg
        FfiDiffLineKind.REMOVED -> colors.diffRemovedBg
        FfiDiffLineKind.HUNK_HEADER -> colors.diffHunkBg
        else -> Color.Transparent
    }
    val fg = when (line.kind) {
        FfiDiffLineKind.ADDED -> colors.directAdded
        FfiDiffLineKind.REMOVED -> colors.dangerRemoved
        FfiDiffLineKind.HUNK_HEADER -> colors.info
        FfiDiffLineKind.META -> colors.fgMuted
        FfiDiffLineKind.CONTEXT -> colors.fgPrimary
    }

    val shape = if (isBottomRounded) {
        RoundedCornerShape(bottomStart = OrbitSpacing.md, bottomEnd = OrbitSpacing.md)
    } else {
        RoundedCornerShape(0.dp)
    }

    val oldNumStr = line.oldLine?.toString()?.padStart(4, ' ') ?: "    "
    val newNumStr = line.newLine?.toString()?.padStart(4, ' ') ?: "    "
    val gutterSign = when (line.kind) {
        FfiDiffLineKind.ADDED -> "+"
        FfiDiffLineKind.REMOVED -> "-"
        FfiDiffLineKind.CONTEXT -> " "
        FfiDiffLineKind.HUNK_HEADER, FfiDiffLineKind.META -> ""
    }

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(shape)
            .background(colors.code, shape)
            .background(tintBg, shape)
            .border(OrbitSpacing.hairline, colors.hairline.copy(alpha = 0.4f), shape)
            .clickable(enabled = line.kind != FfiDiffLineKind.META) { onTapQuote() }
            .padding(horizontal = OrbitSpacing.sm, vertical = OrbitSpacing.xs / 2),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (line.kind != FfiDiffLineKind.META && line.kind != FfiDiffLineKind.HUNK_HEADER) {
            Text(
                text = "$oldNumStr $newNumStr │ $gutterSign ",
                style = typography.code,
                color = if (line.kind == FfiDiffLineKind.CONTEXT) colors.fgMuted else fg,
                maxLines = 1,
                softWrap = false,
            )
        }
        Box(
            modifier = Modifier
                .weight(1f)
                .orbitSyncedHorizontalPanViewport(horizontalPanState),
        ) {
            Text(
                text = line.content,
                style = typography.code,
                color = fg,
                maxLines = 1,
                softWrap = false,
                modifier = Modifier.padding(end = OrbitSpacing.sm),
            )
        }
    }
}

@Composable
private fun ShowAllDiffLinesRow(
    totalLines: Int,
    onExpandAll: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val shape = RoundedCornerShape(bottomStart = OrbitSpacing.md, bottomEnd = OrbitSpacing.md)

    Box(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = OrbitSpacing.touchTarget)
            .clip(shape)
            .background(colors.code, shape)
            .border(OrbitSpacing.hairline, colors.hairline, shape)
            .clickable { onExpandAll() }
            .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
        contentAlignment = Alignment.Center,
    ) {
        Text(
            text = stringResource(R.string.w2_tools_git_show_all_lines, totalLines),
            style = typography.subheadMedium,
            color = colors.primary,
            maxLines = 1,
            softWrap = false,
        )
    }
}
