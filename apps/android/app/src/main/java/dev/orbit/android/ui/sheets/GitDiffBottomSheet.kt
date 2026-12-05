package dev.orbit.android.ui.sheets

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.material3.pulltorefresh.PullToRefreshDefaults
import androidx.compose.material3.pulltorefresh.rememberPullToRefreshState
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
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
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.input.pointer.PointerEvent
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerInputChange
import androidx.compose.ui.node.CompositionLocalConsumerModifierNode
import androidx.compose.ui.node.ModifierNodeElement
import androidx.compose.ui.node.PointerInputModifierNode
import androidx.compose.ui.node.currentValueOf
import androidx.compose.ui.platform.InspectorInfo
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.LocalViewConfiguration
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.LayoutDirection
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
import dev.orbit.android.ui.shell.OrbitDrawerGestureArbitration
import dev.orbit.android.ui.shell.OrbitDrawerPanLock
import dev.orbit.android.ui.theme.LocalOrbitDrawerGestureLock
import dev.orbit.android.ui.theme.OrbitDrawerGestureLockState
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.orbitHorizontalScrollDrawerArbitration
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import kotlin.math.abs
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import uniffi.orbit_ffi_uniffi.FfiDiffFile
import uniffi.orbit_ffi_uniffi.FfiDiffLine
import uniffi.orbit_ffi_uniffi.FfiDiffLineKind
import uniffi.orbit_ffi_uniffi.FfiGitReview

private const val INITIAL_DIFF_LINE_LIMIT = 120

/**
 * Coordinates [OrbitSyncedHorizontalPanState] containers with `ModalNavigationDrawer` gestures
 * at [PointerEventPass.Initial] without consuming pointer events (`A22`, safe no-op inside modal sheets).
 */
internal fun Modifier.orbitSyncedPanDrawerArbitration(
    panState: OrbitSyncedHorizontalPanState,
): Modifier = this.then(OrbitSyncedPanArbitrationElement(panState))

private data class OrbitSyncedPanArbitrationElement(
    val panState: OrbitSyncedHorizontalPanState,
) : ModifierNodeElement<OrbitSyncedPanArbitrationNode>() {
    override fun create(): OrbitSyncedPanArbitrationNode = OrbitSyncedPanArbitrationNode(panState)

    override fun update(node: OrbitSyncedPanArbitrationNode) {
        if (node.panState !== panState) {
            node.panState = panState
            node.resetGesture()
        }
    }

    override fun InspectorInfo.inspectableProperties() {
        name = "orbitSyncedPanDrawerArbitration"
    }
}

private class OrbitSyncedPanArbitrationNode(
    var panState: OrbitSyncedHorizontalPanState,
) : Modifier.Node(), PointerInputModifierNode, CompositionLocalConsumerModifierNode {
    private var activeLockOwner: OrbitDrawerGestureLockState? = null
    private var activeLockToken: Int = 0
    private var trackingGesture: Boolean = false
    private var primaryPointerId: Long = -1L
    private var startX: Float = 0f
    private var startY: Float = 0f
    private var decision: OrbitDrawerPanLock = OrbitDrawerPanLock.UNDECIDED

    private fun acquireLock(lockState: OrbitDrawerGestureLockState) {
        if (activeLockOwner === lockState && activeLockToken > 0) return
        releaseActiveLock()
        activeLockOwner = lockState
        activeLockToken = lockState.acquireLock()
    }

    private fun releaseActiveLock() {
        val owner = activeLockOwner
        val token = activeLockToken
        activeLockOwner = null
        activeLockToken = 0
        if (owner != null && token > 0) {
            owner.releaseLock(token)
        }
    }

    fun resetGesture() {
        trackingGesture = false
        primaryPointerId = -1L
        decision = OrbitDrawerPanLock.UNDECIDED
        releaseActiveLock()
    }

    override fun onPointerEvent(
        pointerEvent: PointerEvent,
        pass: PointerEventPass,
        bounds: IntSize,
    ) {
        if (pass != PointerEventPass.Initial) return
        val lockState = currentValueOf(LocalOrbitDrawerGestureLock)
        if (lockState == null) {
            if (trackingGesture || activeLockToken > 0) resetGesture()
            return
        }

        val changes = pointerEvent.changes
        var firstPressed: PointerInputChange? = null
        var primaryChange: PointerInputChange? = null
        for (i in changes.indices) {
            val change = changes[i]
            if (change.pressed) {
                if (firstPressed == null) firstPressed = change
                if (trackingGesture && change.id.value == primaryPointerId) primaryChange = change
            }
        }

        if (firstPressed == null) {
            if (trackingGesture || activeLockToken > 0) resetGesture()
            return
        }

        if (!trackingGesture) {
            trackingGesture = true
            primaryPointerId = firstPressed.id.value
            startX = firstPressed.position.x
            startY = firstPressed.position.y
            if (panState.clampedOffsetPx() > OrbitDrawerGestureArbitration.LEFT_EDGE_EPSILON_PX) {
                decision = OrbitDrawerPanLock.LOCK_TO_HORIZONTAL_SCROLL
                acquireLock(lockState)
            } else {
                decision = OrbitDrawerPanLock.UNDECIDED
            }
            return
        }

        if (decision != OrbitDrawerPanLock.UNDECIDED) {
            if (decision == OrbitDrawerPanLock.LOCK_TO_HORIZONTAL_SCROLL) {
                acquireLock(lockState)
            }
            return
        }

        val active = primaryChange ?: firstPressed.also {
            primaryPointerId = it.id.value
            startX = it.position.x
            startY = it.position.y
        }
        val dx = active.position.x - startX
        val dy = active.position.y - startY
        val slopPx = (currentValueOf(LocalViewConfiguration).touchSlop * 0.5f).coerceAtLeast(1f)
        if (abs(dx) < slopPx && abs(dy) < slopPx) return

        val isRtl = currentValueOf(LocalLayoutDirection) == LayoutDirection.Rtl
        decision = OrbitDrawerGestureArbitration.evaluateOpenStart(
            hasHorizontalScrollRange = true,
            leadingScrollOffsetPx = panState.clampedOffsetPx(),
            dx = dx,
            dy = dy,
            isRtl = isRtl,
        )
        if (decision == OrbitDrawerPanLock.LOCK_TO_HORIZONTAL_SCROLL) {
            acquireLock(lockState)
        }
    }

    override fun onCancelPointerInput() {
        resetGesture()
    }

    override fun onDetach() {
        resetGesture()
    }
}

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
            isInlinePane = false,
            modifier = Modifier
                .fillMaxWidth()
                .fillMaxHeight(0.92f)
                .imePadding()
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
            isInlinePane = true,
            modifier = Modifier
                .width(360.dp)
                .fillMaxHeight()
                .background(colors.groupedCanvas)
                .statusBarsPadding()
                .imePadding()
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
    isInlinePane: Boolean = false,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val context = LocalContext.current
    val density = LocalDensity.current
    val configuration = LocalConfiguration.current
    val keyboardController = LocalSoftwareKeyboardController.current
    val textMeasurer = rememberTextMeasurer()
    val scope = rememberCoroutineScope()
    val pullRefreshState = rememberPullToRefreshState()

    val isHighFontScale = density.fontScale >= 1.35f
    val isNarrowViewport = isInlinePane || configuration.screenWidthDp <= 390
    val useCompactGutter = isNarrowViewport || isHighFontScale

    // Project ONLY consumed store fields so 20–40 Hz streaming chat tokens never recompose the diff inspector (`A22-01`).
    val storeSnapshot = if (store != null) {
        val snapshotFlow = remember(store) {
            store.state
                .map { it.selectedHostId to it.gitMutationBusy }
                .distinctUntilChanged()
        }
        val initialSnapshot = remember(store) {
            store.state.value.let { it.selectedHostId to it.gitMutationBusy }
        }
        snapshotFlow.collectAsStateWithLifecycle(initialValue = initialSnapshot).value
    } else {
        null
    }
    val activeHostId = storeSnapshot?.first ?: gitReview?.hostId
    val storeGitMutationBusy = storeSnapshot?.second == true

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
    val untrackedPaths = remember(effectiveReview?.changedFiles) {
        effectiveReview?.changedFiles
            ?.asSequence()
            ?.filter { it.untracked }
            ?.mapTo(HashSet()) { it.path }
            ?: emptySet()
    }
    val autoCollapsedByPath = remember(effectiveFiles) {
        HashMap<String, Boolean>(effectiveFiles.size).apply {
            for (f in effectiveFiles) {
                put(f.path, shouldAutoCollapseDiffFile(f.path))
            }
        }
    }
    val lineDigitsByPath = remember(visibleFiles) {
        HashMap<String, Int>(visibleFiles.size).apply {
            for (f in visibleFiles) {
                var maxLineNum = 0u
                for (ln in f.lines) {
                    val o = ln.oldLine ?: 0u
                    val n = ln.newLine ?: 0u
                    if (o > maxLineNum) maxLineNum = o
                    if (n > maxLineNum) maxLineNum = n
                }
                put(f.path, maxOf(3, maxLineNum.coerceAtLeast(1u).toString().length))
            }
        }
    }
    val queryMatchedChipKeys = remember(queryMatchedFiles) {
        buildStableUniqueKeys(queryMatchedFiles.size) { "chip:${queryMatchedFiles[it].path}" }
    }
    val visibleFileKeys = remember(visibleFiles) {
        buildStableUniqueKeys(visibleFiles.size) { visibleFiles[it].path }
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
                // Pending centralized i18n keys (`A22-12`): w2_tools_git_unstage_failed, w2_tools_git_stage_failed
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
                        // Pending centralized i18n keys (`A22-12`): w2_tools_git_unstaged_all,
                        // w2_tools_git_unstaged_files, w2_tools_git_staged_all, w2_tools_git_staged_files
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

    val anyVisibleExpanded by remember(visibleFiles, autoCollapsedByPath) {
        derivedStateOf {
            visibleFiles.any { f ->
                !(collapsedOverrides[f.path] ?: (autoCollapsedByPath[f.path] == true))
            }
        }
    }

    val canMutate = store != null &&
        activeHostId != null &&
        effectiveReview?.isGitRepo == true &&
        !localMutationBusy &&
        !storeGitMutationBusy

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
                                color = colors.fgTertiary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        BasicTextField(
                            value = remoteDraft,
                            onValueChange = { remoteDraft = it },
                            singleLine = true,
                            enabled = !pushing,
                            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Next),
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
                                color = colors.fgTertiary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        BasicTextField(
                            value = branchDraft,
                            onValueChange = { branchDraft = it },
                            singleLine = true,
                            enabled = !pushing,
                            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                            keyboardActions = KeyboardActions(
                                onDone = { keyboardController?.hide() },
                            ),
                            textStyle = typography.code.copy(color = colors.fgPrimary),
                            cursorBrush = SolidColor(colors.primary),
                            modifier = Modifier.fillMaxWidth(),
                        )
                    }
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(min = OrbitSpacing.touchTarget)
                            .clip(RoundedCornerShape(8.dp))
                            .toggleable(
                                value = setUpstream,
                                enabled = !pushing,
                                role = Role.Switch,
                                onValueChange = { next ->
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    setUpstream = next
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
                            checked = setUpstream,
                            onCheckedChange = null,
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
                        overflow = TextOverflow.MiddleEllipsis,
                        modifier = Modifier
                            .weight(1f, fill = false)
                            .semantics { heading() },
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
                    color = colors.fgTertiary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }

            if (onClose != null) {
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
        }

        // Unstaged / Staged Native Material 3 Single-Choice Segmented Control (`A22-12`)
        val activeSegContainer = if (colors.isDark) colors.tonalContainerHigh else colors.elevated
        val stageSegments = listOf(
            false to stringResource(R.string.git_unstaged),
            true to stringResource(R.string.git_staged),
        )
        SingleChoiceSegmentedButtonRow(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.xs),
        ) {
            stageSegments.forEachIndexed { index, (isStaged, label) ->
                val selected = stagedMode == isStaged
                SegmentedButton(
                    selected = selected,
                    onClick = {
                        haptics.perform(OrbitHapticTier.SELECTION)
                        onSetStagedMode(isStaged)
                    },
                    shape = SegmentedButtonDefaults.itemShape(index = index, count = stageSegments.size),
                    colors = SegmentedButtonDefaults.colors(
                        activeContainerColor = activeSegContainer,
                        activeContentColor = colors.fgPrimary,
                        inactiveContainerColor = colors.code,
                        inactiveContentColor = colors.fgSecondary,
                        activeBorderColor = colors.borderStrong,
                        inactiveBorderColor = colors.hairline,
                    ),
                    icon = {},
                    modifier = Modifier.heightIn(min = OrbitSpacing.touchTarget),
                ) {
                    Text(
                        text = label,
                        style = if (selected) typography.subheadSemiBold else typography.subheadMedium,
                        maxLines = 1,
                        softWrap = false,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
        }

        // Compact Git Action Strip (Stage/Unstage All · Changes/Commit · Direct Push)
        if (effectiveReview?.isGitRepo == true) {
            val actionStripScroll = rememberScrollState()
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .orbitHorizontalScrollDrawerArbitration(actionStripScroll)
                    .horizontalScroll(actionStripScroll)
                    .padding(horizontal = OrbitSpacing.lg),
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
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

        // Instant File Filter Search + Collapse All / Expand Code Action + Virtualized File Jump Chips
        if (effectiveFiles.isNotEmpty()) {
            val filterShape = RoundedCornerShape(10.dp)
            val searchBox: @Composable (Modifier) -> Unit = { boxModifier ->
                Box(
                    modifier = boxModifier.heightIn(min = OrbitSpacing.touchTarget),
                    contentAlignment = Alignment.CenterStart,
                ) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(min = 40.dp)
                            .clip(filterShape)
                            .background(colors.elevated, filterShape)
                            .border(OrbitSpacing.hairline, colors.hairline, filterShape)
                            .padding(
                                start = OrbitSpacing.md,
                                end = if (fileSearchQuery.isNotEmpty()) 44.dp else OrbitSpacing.md,
                                top = OrbitSpacing.sm,
                                bottom = OrbitSpacing.sm,
                            ),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.Search,
                            contentDescription = null,
                            tint = colors.fgTertiary,
                            size = 15.dp,
                        )
                        Box(modifier = Modifier.weight(1f), contentAlignment = Alignment.CenterStart) {
                            if (fileSearchQuery.isEmpty()) {
                                Text(
                                    text = stringResource(R.string.w2_tools_git_filter_placeholder),
                                    style = typography.subhead,
                                    color = colors.fgTertiary,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                            BasicTextField(
                                value = fileSearchQuery,
                                onValueChange = { fileSearchQuery = it },
                                singleLine = true,
                                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
                                keyboardActions = KeyboardActions(
                                    onSearch = { keyboardController?.hide() },
                                ),
                                textStyle = typography.subhead.copy(color = colors.fgPrimary),
                                cursorBrush = SolidColor(colors.primary),
                                modifier = Modifier.fillMaxWidth(),
                            )
                        }
                    }
                    if (fileSearchQuery.isNotEmpty()) {
                        OrbitCompactIconAction(
                            iconRes = OrbitLucideIcons.X,
                            contentDescription = stringResource(R.string.w2_tools_files_clear_search_a11y),
                            tint = colors.fgTertiary,
                            iconSize = 14.dp,
                            onClick = {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                fileSearchQuery = ""
                            },
                            modifier = Modifier.align(Alignment.CenterEnd),
                        )
                    }
                }
            }

            val collapseToggleButton: @Composable () -> Unit = {
                val toggleActionShape = RoundedCornerShape(10.dp)
                Box(
                    modifier = Modifier
                        .minimumInteractiveComponentSize()
                        .heightIn(min = 40.dp)
                        .clip(toggleActionShape)
                        .background(colors.elevated, toggleActionShape)
                        .border(OrbitSpacing.hairline, colors.hairline, toggleActionShape)
                        .clickable(role = Role.Button) {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            if (anyVisibleExpanded) {
                                visibleFiles.forEach { f -> collapsedOverrides[f.path] = true }
                                codePanState.reset()
                            } else {
                                val allAutoCollapsed = visibleFiles.all { autoCollapsedByPath[it.path] == true }
                                visibleFiles.forEach { f ->
                                    collapsedOverrides[f.path] = if (allAutoCollapsed) {
                                        false
                                    } else {
                                        autoCollapsedByPath[f.path] == true
                                    }
                                }
                            }
                        }
                        .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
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
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }

            if (isHighFontScale) {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.xs),
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                ) {
                    searchBox(Modifier.fillMaxWidth())
                    collapseToggleButton()
                }
            } else {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = OrbitSpacing.lg),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                ) {
                    searchBox(Modifier.weight(1f))
                    collapseToggleButton()
                }
            }

            if (queryMatchedFiles.isNotEmpty()) {
                val chipListState = rememberLazyListState()
                LazyRow(
                    state = chipListState,
                    modifier = Modifier
                        .fillMaxWidth()
                        .orbitHorizontalScrollDrawerArbitration(chipListState),
                    contentPadding = PaddingValues(horizontal = OrbitSpacing.lg),
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    item(key = "chip:all", contentType = "filter_chip_all") {
                        FileFilterChip(
                            label = stringResource(R.string.w2_tools_git_all_files, queryMatchedFiles.size),
                            additions = 0u,
                            deletions = 0u,
                            selected = selectedPath == null,
                            onClick = {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                onSelectPath(null)
                            },
                        )
                    }
                    itemsIndexed(
                        items = queryMatchedFiles,
                        key = { idx, _ -> queryMatchedChipKeys[idx] },
                        contentType = { _, _ -> "filter_chip_file" },
                    ) { _, df ->
                        FileFilterChip(
                            label = OrbitFormatters.shortPath(df.path),
                            additions = df.additions,
                            deletions = df.deletions,
                            selected = selectedPath == df.path,
                            onClick = {
                                haptics.perform(OrbitHapticTier.SELECTION)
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
                                    tint = colors.fgTertiary,
                                    size = 24.dp,
                                )
                                Text(
                                    text = stringResource(R.string.w2_tools_git_no_matching_files),
                                    style = typography.subhead,
                                    color = colors.fgSecondary,
                                )
                            }
                            else -> {
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.CircleCheck,
                                    contentDescription = null,
                                    tint = colors.fgTertiary,
                                    size = 24.dp,
                                )
                                Text(
                                    text = stringResource(R.string.w2_tools_git_working_tree_clean),
                                    style = typography.subhead,
                                    color = colors.fgSecondary,
                                )
                            }
                        }
                    }
                }
            } else {
                val codeStyle = typography.code
                val signWidthDp = remember(codeStyle, density.density, density.fontScale) {
                    val measuredPx = textMeasurer.measure(
                        text = "+ ",
                        style = codeStyle.copy(fontWeight = FontWeight.SemiBold),
                        maxLines = 1,
                        softWrap = false,
                    ).size.width
                    with(density) { measuredPx.toDp() }
                }
                val gutterWidthByDigits = remember(lineDigitsByPath, useCompactGutter, codeStyle, density.density, density.fontScale) {
                    val distinctDigits = HashSet<Int>(lineDigitsByPath.values)
                    HashMap<Int, Dp>(distinctDigits.size).apply {
                        for (digits in distinctDigits) {
                            val d = "8".repeat(digits)
                            val sample = if (useCompactGutter) "$d │ " else "$d $d │ "
                            val measuredPx = textMeasurer.measure(
                                text = sample,
                                style = codeStyle,
                                maxLines = 1,
                                softWrap = false,
                            ).size.width
                            put(digits, with(density) { measuredPx.toDp() } + 2.dp)
                        }
                    }
                }

                LazyColumn(
                    modifier = Modifier
                        .fillMaxSize()
                        .orbitSyncedPanDrawerArbitration(codePanState)
                        .orbitSyncedHorizontalPanContainer(codePanState),
                    contentPadding = PaddingValues(OrbitSpacing.lg),
                ) {
                    visibleFiles.forEachIndexed { fileIdx, file ->
                        val fileKey = visibleFileKeys[fileIdx]
                        val autoCollapsed = autoCollapsedByPath[file.path] == true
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
                        val isUntracked = file.path in untrackedPaths
                        val fileLineDigits = lineDigitsByPath[file.path] ?: 4
                        val fileGutterNumbersWidth = gutterWidthByDigits[fileLineDigits] ?: 48.dp

                        // 1. Flattened File Header Item (sibling clickable areas, zero nested button-in-button)
                        item(
                            key = "hdr:$fileKey",
                            contentType = "diff_header",
                        ) {
                            DiffFileHeaderRow(
                                file = file,
                                isCollapsed = isCollapsed,
                                isAutoGenerated = autoCollapsed,
                                hasBodyBelow = displayedLines.isNotEmpty() || hasShowAllRow,
                                stagedMode = stagedMode,
                                showQuickActions = canMutate,
                                compactLayout = useCompactGutter,
                                onToggleCollapse = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    val nextCollapsed = !isCollapsed
                                    collapsedOverrides[file.path] = nextCollapsed
                                    if (nextCollapsed) {
                                        codePanState.reset()
                                    }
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
                                key = { idx, _ -> "ln:$fileKey:$idx" },
                                contentType = { _, _ -> "diff_line" },
                            ) { idx, ln ->
                                val isLastItemInCard = !hasShowAllRow && idx == displayedLines.lastIndex
                                VirtualizedDiffLineRow(
                                    line = ln,
                                    lineDigits = fileLineDigits,
                                    compactGutter = useCompactGutter,
                                    gutterNumbersWidth = fileGutterNumbersWidth,
                                    signWidth = signWidthDp,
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
                                key = "more:$fileKey",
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
                            key = "sp:$fileKey",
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
            .minimumInteractiveComponentSize()
            .heightIn(min = 32.dp)
            .clip(shape)
            .background(if (selected) colors.elevated else Color.Transparent, shape)
            .border(
                OrbitSpacing.hairline,
                if (selected) colors.primary else colors.hairline,
                shape,
            )
            .semantics(mergeDescendants = true) {}
            .selectable(
                selected = selected,
                role = Role.Tab,
                onClick = onClick,
            )
            .padding(horizontal = 12.dp, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
    ) {
        Text(
            text = label,
            style = typography.codeMedium,
            color = if (selected) colors.fgPrimary else colors.fgSecondary,
            maxLines = 1,
            softWrap = false,
            overflow = TextOverflow.MiddleEllipsis,
        )
        if (additions > 0u) {
            Text("+$additions", style = typography.metaMedium, color = colors.directAdded, maxLines = 1, softWrap = false)
        }
        if (deletions > 0u) {
            Text("-$deletions", style = typography.metaMedium, color = colors.dangerRemoved, maxLines = 1, softWrap = false)
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun DiffFileHeaderRow(
    file: FfiDiffFile,
    isCollapsed: Boolean,
    isAutoGenerated: Boolean,
    hasBodyBelow: Boolean,
    stagedMode: Boolean,
    showQuickActions: Boolean,
    compactLayout: Boolean,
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
    val hasDiffCounts = file.additions > 0u || file.deletions > 0u
    val discardBg = colors.dangerRemoved.copy(alpha = if (colors.isDark) 0.16f else 0.10f)

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(shape)
            .background(colors.elevated, shape)
            .border(OrbitSpacing.hairline, colors.hairline, shape),
    ) {
        if (compactLayout && (showQuickActions || hasDiffCounts)) {
            // Narrow-phone / 360dp inline pane / high-fontScale two-line layout so filenames stay readable (`A22-07`).
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = OrbitSpacing.touchTarget)
                    .semantics(mergeDescendants = true) {}
                    .clickable(role = Role.Button) { onToggleCollapse() }
                    .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
            ) {
                OrbitLucideIcon(
                    iconRes = if (isCollapsed) OrbitLucideIcons.ChevronRight else OrbitLucideIcons.ChevronDown,
                    contentDescription = null,
                    tint = colors.fgTertiary,
                    size = 14.dp,
                )
                Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(1.dp)) {
                    Text(
                        text = file.path,
                        style = typography.codeMedium,
                        color = colors.fgPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.MiddleEllipsis,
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
                            color = colors.fgTertiary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
            }
            FlowRow(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(start = OrbitSpacing.md, end = OrbitSpacing.sm, bottom = OrbitSpacing.xs),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs, Alignment.CenterVertically),
                itemVerticalAlignment = Alignment.CenterVertically,
            ) {
                Row(
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                    verticalAlignment = Alignment.CenterVertically,
                    modifier = Modifier.padding(vertical = OrbitSpacing.xs),
                ) {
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
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                    ) {
                        if (!stagedMode) {
                            OrbitCompactIconAction(
                                iconRes = OrbitLucideIcons.Trash2,
                                contentDescription = stringResource(R.string.w2_tools_git_discard),
                                tint = colors.dangerRemoved,
                                containerColor = discardBg,
                                iconSize = 14.dp,
                                onClick = onRequestDiscard,
                            )
                        }
                        GitPillButton(
                            label = stringResource(
                                if (stagedMode) R.string.git_unstage_file else R.string.git_stage_file,
                            ),
                            onClick = onToggleStage,
                        )
                    }
                }
            }
        } else {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = OrbitSpacing.touchTarget)
                    .padding(horizontal = OrbitSpacing.sm, vertical = 4.dp),
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                // Sibling clickable header collapse area (zero nested click targets!)
                Row(
                    modifier = Modifier
                        .weight(1f)
                        .heightIn(min = OrbitSpacing.touchTarget)
                        .clip(RoundedCornerShape(8.dp))
                        .semantics(mergeDescendants = true) {}
                        .clickable(role = Role.Button) { onToggleCollapse() }
                        .padding(horizontal = OrbitSpacing.xs, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                ) {
                    OrbitLucideIcon(
                        iconRes = if (isCollapsed) OrbitLucideIcons.ChevronRight else OrbitLucideIcons.ChevronDown,
                        contentDescription = null,
                        tint = colors.fgTertiary,
                        size = 14.dp,
                    )
                    Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(1.dp)) {
                        Text(
                            text = file.path,
                            style = typography.codeMedium,
                            color = colors.fgPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.MiddleEllipsis,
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
                                color = colors.fgTertiary,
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
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                    ) {
                        if (!stagedMode) {
                            OrbitCompactIconAction(
                                iconRes = OrbitLucideIcons.Trash2,
                                contentDescription = stringResource(R.string.w2_tools_git_discard),
                                tint = colors.dangerRemoved,
                                containerColor = discardBg,
                                iconSize = 14.dp,
                                onClick = onRequestDiscard,
                            )
                        }
                        GitPillButton(
                            label = stringResource(
                                if (stagedMode) R.string.git_unstage_file else R.string.git_stage_file,
                            ),
                            onClick = onToggleStage,
                        )
                    }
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
    lineDigits: Int,
    compactGutter: Boolean,
    gutterNumbersWidth: Dp,
    signWidth: Dp,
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
    val indicatorColor = when (line.kind) {
        FfiDiffLineKind.ADDED -> colors.directAdded
        FfiDiffLineKind.REMOVED -> colors.dangerRemoved
        FfiDiffLineKind.HUNK_HEADER -> colors.info
        else -> Color.Transparent
    }
    val signColor = when (line.kind) {
        FfiDiffLineKind.ADDED -> colors.directAdded
        FfiDiffLineKind.REMOVED -> colors.dangerRemoved
        else -> colors.fgTertiary
    }
    // High-contrast code text (>15:1) over subtle diff tint; reserve semantic ink for sign + 2dp indicator (`A22-10`).
    val codeFg = when (line.kind) {
        FfiDiffLineKind.HUNK_HEADER -> colors.info
        FfiDiffLineKind.META -> colors.fgTertiary
        FfiDiffLineKind.ADDED,
        FfiDiffLineKind.REMOVED,
        FfiDiffLineKind.CONTEXT -> colors.fgPrimary
    }

    val shape = if (isBottomRounded) {
        RoundedCornerShape(bottomStart = OrbitSpacing.md, bottomEnd = OrbitSpacing.md)
    } else {
        RoundedCornerShape(0.dp)
    }

    val showGutter = line.kind != FfiDiffLineKind.META && line.kind != FfiDiffLineKind.HUNK_HEADER
    val gutterNumbersText = remember(line.oldLine, line.newLine, line.kind, lineDigits, compactGutter) {
        if (!showGutter) {
            ""
        } else if (compactGutter) {
            val num = (line.newLine ?: line.oldLine)?.toString()?.padStart(lineDigits, ' ')
                ?: " ".repeat(lineDigits)
            "$num │ "
        } else {
            val blank = " ".repeat(lineDigits)
            val oldNumStr = line.oldLine?.toString()?.padStart(lineDigits, ' ') ?: blank
            val newNumStr = line.newLine?.toString()?.padStart(lineDigits, ' ') ?: blank
            "$oldNumStr $newNumStr │ "
        }
    }
    val gutterSign = when (line.kind) {
        FfiDiffLineKind.ADDED -> "+ "
        FfiDiffLineKind.REMOVED -> "- "
        FfiDiffLineKind.CONTEXT -> "  "
        FfiDiffLineKind.HUNK_HEADER, FfiDiffLineKind.META -> ""
    }
    val displayContent = remember(line.content) {
        if (line.content.length > CODE_MAX_DISPLAY_LINE_CHARS) {
            clipSafeUtf16(line.content, CODE_MAX_DISPLAY_LINE_CHARS) + "…"
        } else {
            line.content
        }
    }

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(shape)
            .background(colors.code, shape)
            .background(tintBg, shape)
            .drawBehind {
                if (indicatorColor != Color.Transparent) {
                    drawRect(
                        color = indicatorColor,
                        topLeft = Offset.Zero,
                        size = Size(2.dp.toPx(), size.height),
                    )
                }
            }
            .border(OrbitSpacing.hairline, colors.hairline.copy(alpha = 0.4f), shape)
            .clickable(enabled = line.kind != FfiDiffLineKind.META, role = Role.Button) { onTapQuote() }
            .padding(horizontal = OrbitSpacing.sm, vertical = 2.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (showGutter) {
            Text(
                text = gutterNumbersText,
                style = typography.code,
                color = colors.fgTertiary,
                maxLines = 1,
                softWrap = false,
                textAlign = TextAlign.End,
                modifier = Modifier.width(gutterNumbersWidth),
            )
            Text(
                text = gutterSign,
                style = typography.code,
                fontWeight = if (line.kind == FfiDiffLineKind.CONTEXT) FontWeight.Normal else FontWeight.SemiBold,
                color = signColor,
                maxLines = 1,
                softWrap = false,
                modifier = Modifier.width(signWidth),
            )
        }
        Box(
            modifier = Modifier
                .weight(1f)
                .orbitSyncedHorizontalPanViewport(horizontalPanState),
        ) {
            Text(
                text = displayContent,
                style = typography.code,
                color = codeFg,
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
            .clickable(role = Role.Button) { onExpandAll() }
            .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
        contentAlignment = Alignment.Center,
    ) {
        Text(
            text = stringResource(R.string.w2_tools_git_show_all_lines, totalLines),
            style = typography.subheadTabular,
            color = colors.primary,
            maxLines = 1,
            softWrap = false,
            overflow = TextOverflow.Ellipsis,
        )
    }
}
