package dev.orbit.android.ui.stage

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
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.store.PlanApprovalReducer
import dev.orbit.android.store.PlanApprovalSpec
import dev.orbit.android.store.fetchProviderSubagentTurns
import dev.orbit.android.store.fetchScopedAgentStage
import dev.orbit.android.store.isForegroundRunning
import dev.orbit.android.store.isSessionInFlight
import dev.orbit.android.store.sendPromptWithBehavior
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitProviderIcon
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitSubagentAvatar
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.orbitSubagentAvatarForSlug
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.flow.filter
import kotlinx.coroutines.launch
import uniffi.orbit_ffi_uniffi.FfiActiveTurnBehavior
import uniffi.orbit_ffi_uniffi.FfiAgentCard
import uniffi.orbit_ffi_uniffi.FfiAgentStage
import uniffi.orbit_ffi_uniffi.FfiConnectionState
import uniffi.orbit_ffi_uniffi.FfiProviderSubagentDescriptor
import uniffi.orbit_ffi_uniffi.FfiProviderSubagentStatus
import uniffi.orbit_ffi_uniffi.FfiStageTurn
import uniffi.orbit_ffi_uniffi.FfiTimelineItem

@Immutable
data class SubagentInspectorTarget(
    val hostId: String,
    val parentHostId: String,
    val parentAgentId: String,
    val childAgentId: String? = null,
    val providerSubagentId: String? = null,
    val title: String,
    val fallbackPrompt: String? = null,
    val avatarSlug: String? = null,
) {
    val resolvedParentHostId: String
        get() = parentHostId.trim().ifEmpty { hostId.trim() }

    val effectiveHostId: String
        get() = if (!childAgentId.isNullOrBlank()) hostId.trim() else resolvedParentHostId

    val effectiveAgentId: String
        get() = childAgentId?.trim()?.takeIf { it.isNotEmpty() }
            ?: providerSubagentId?.trim()?.takeIf { it.isNotEmpty() }
            ?: parentAgentId.trim()

    val scopeKey: String
        get() = "subagent::${effectiveHostId}::${parentAgentId}::${childAgentId.orEmpty()}::${providerSubagentId.orEmpty()}"
}

/**
 * Unified Subagent Inspector Sheet aligned 1:1 with Desktop `SubagentTab`:
 * - Directly reuses `projectTurnsToStageRows` + `StageDisplayRowItem` (the exact same row renderer
 *   as `StreamStageScreen`) for BOTH Orbit-managed child subagents AND provider-native subagents
 *   (`fetchProviderSubagentTurns`).
 * - Surfaces Desktop-parity semantic context header, scoped `PlanReview` + `StickyDecisionBar`,
 *   and inline Steer bar for managed subagents without leaking global main-Stage state.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SubagentInspectorSheet(
    target: SubagentInspectorTarget,
    ui: OrbitUiState,
    store: OrbitAndroidStore,
    onFocusManagedChild: ((hostId: String, agentId: String) -> Unit)? = null,
    onOpenDiffFile: ((String) -> Unit)? = null,
    onDismiss: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val uriHandler = LocalUriHandler.current
    val coroutineScope = rememberCoroutineScope()
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val listState = key(target.scopeKey) { rememberLazyListState() }

    var scopedStage by remember(target.scopeKey) { mutableStateOf<FfiAgentStage?>(null) }
    var parentFallbackStage by remember(target.scopeKey) { mutableStateOf<FfiAgentStage?>(null) }
    var providerTurns by remember(target.scopeKey) { mutableStateOf<List<FfiStageTurn>>(emptyList()) }
    var providerEmptyPrompt by remember(target.scopeKey) { mutableStateOf("") }
    var isLoading by remember(target.scopeKey) { mutableStateOf(true) }
    var manualRefreshNonce by remember(target.scopeKey) { mutableIntStateOf(0) }
    var loadGeneration by remember(target.scopeKey) { mutableIntStateOf(0) }
    var hasRetriedProviderEmpty by remember(target.scopeKey) { mutableStateOf(false) }
    var wasTargetHostOnline by remember(target.scopeKey) { mutableStateOf<Boolean?>(null) }
    var steerText by remember(target.scopeKey) { mutableStateOf("") }
    var isSendingSteer by remember(target.scopeKey) { mutableStateOf(false) }

    var galleryRequest by remember(target.scopeKey) { mutableStateOf<PromptGalleryRequest?>(null) }
    var mathLightbox by remember(target.scopeKey) { mutableStateOf<MathLightboxRequest?>(null) }
    var inlineFilePreview by remember(target.scopeKey) { mutableStateOf<StageFilePreviewRequest?>(null) }

    val managedChildId = target.childAgentId?.trim()?.takeIf { it.isNotEmpty() }
    val providerSubagentId = target.providerSubagentId?.trim()?.takeIf { it.isNotEmpty() }

    val targetHostDetail = ui.detailForHost(target.effectiveHostId)
    val parentHostDetail = ui.detailForHost(target.resolvedParentHostId)
    val targetHostState = ui.hosts.firstOrNull { it.hostId == target.effectiveHostId }?.connectionState
    val isTargetHostOnline = targetHostState == FfiConnectionState.ONLINE_DIRECT ||
        targetHostState == FfiConnectionState.ONLINE_RELAY
    val isParentCurrentlySelected = target.resolvedParentHostId == ui.selectedHostId &&
        target.parentAgentId == ui.selectedAgentId &&
        !ui.isNewSessionMode

    val managedChild: FfiAgentCard? = remember(targetHostDetail, scopedStage, managedChildId) {
        if (managedChildId == null) null
        else targetHostDetail?.agents?.firstOrNull { it.agentId == managedChildId } ?: scopedStage?.agent
    }
    val isManagedArchived = managedChild?.archivedAtRfc3339 != null
    val parentAgentCard: FfiAgentCard? = remember(parentHostDetail, target.parentAgentId) {
        parentHostDetail?.agents?.firstOrNull { it.agentId == target.parentAgentId }
    }
    val providerDescriptor: FfiProviderSubagentDescriptor? = remember(
        parentHostDetail,
        target.parentAgentId,
        providerSubagentId,
    ) {
        if (providerSubagentId == null) null
        else parentHostDetail?.providerSubagents?.get(target.parentAgentId)
            ?.firstOrNull { it.subagentId == providerSubagentId }
    }

    val effectiveCwd = remember(
        managedChild,
        parentAgentCard,
        target.effectiveHostId,
        ui.selectedHostId,
        ui.activeCwd,
    ) {
        managedChild?.cwd?.takeIf { it.isNotBlank() }
            ?: parentAgentCard?.cwd?.takeIf { it.isNotBlank() }
            ?: if (target.effectiveHostId == ui.selectedHostId) ui.activeCwd else ""
    }

    val effectiveProvider = managedChild?.provider ?: parentAgentCard?.provider

    val sanitizedFallbackPrompt = remember(target.fallbackPrompt) {
        sanitizedProviderFallbackPrompt(target.fallbackPrompt)
    }
    val resolvedFallbackPrompt = sanitizedFallbackPrompt.orEmpty()

    val isRunning = remember(
        managedChild,
        isManagedArchived,
        providerDescriptor,
        parentAgentCard,
        isParentCurrentlySelected,
        ui.activeAgent,
    ) {
        when {
            managedChild != null -> !isManagedArchived &&
                managedChild.isForegroundRunning() &&
                !managedChild.isAwaitingPermission
            providerDescriptor != null -> {
                val effectiveParent = parentAgentCard ?: if (isParentCurrentlySelected) ui.activeAgent else null
                val parentActive = effectiveParent?.let {
                    it.archivedAtRfc3339 == null && it.isSessionInFlight()
                } ?: false
                providerDescriptor.status == FfiProviderSubagentStatus.RUNNING && parentActive
            }
            else -> false
        }
    }

    val canStopManaged = managedChildId != null &&
        managedChild != null &&
        !isManagedArchived &&
        (managedChild.isForegroundRunning() || managedChild.isAwaitingPermission)

    val isAlreadyFocused = managedChildId != null &&
        target.hostId == ui.selectedHostId &&
        managedChildId == ui.selectedAgentId &&
        !ui.isNewSessionMode

    val statusDotColor = when {
        !isManagedArchived && managedChild?.isAwaitingPermission == true -> colors.warning
        isRunning -> colors.directAdded
        providerDescriptor?.status == FfiProviderSubagentStatus.FAILED -> colors.dangerRemoved
        else -> null
    }

    val statusLabel = when {
        managedChild != null -> when {
            isManagedArchived -> stringResource(R.string.w2_auto_status_completed)
            managedChild.isAwaitingPermission -> stringResource(R.string.stage_w1_subagent_needs_approval)
            isRunning -> stringResource(R.string.w2_auto_status_running)
            managedChild.statusLabel.isNotBlank() -> managedChild.statusLabel
            else -> stringResource(R.string.subagent_status_idle)
        }
        providerDescriptor != null -> when (providerDescriptor.status) {
            FfiProviderSubagentStatus.RUNNING -> stringResource(
                if (isRunning) R.string.w2_auto_status_running else R.string.w2_auto_status_completed,
            )
            FfiProviderSubagentStatus.COMPLETED -> stringResource(R.string.w2_auto_status_completed)
            FfiProviderSubagentStatus.FAILED -> stringResource(R.string.w2_auto_status_failed)
            FfiProviderSubagentStatus.CANCELED -> stringResource(R.string.w2_auto_status_canceled)
        }
        else -> ""
    }

    val runtimeMetaSummary = remember(managedChild, parentAgentCard, targetHostDetail, parentHostDetail) {
        if (managedChild != null) {
            val catalog = OrbitFormatters.catalogFor(targetHostDetail, managedChild.provider)
            val modelLabel = OrbitFormatters.modelLabel(catalog, managedChild.model)
            val effortLabel = managedChild.effort?.let { OrbitFormatters.compactEffortLabel(it) }.orEmpty()
            val modelWithEffort = listOf(modelLabel, effortLabel).filter { it.isNotBlank() }.joinToString(" ")
            listOf(managedChild.providerLabel, modelWithEffort).filter { it.isNotBlank() }.joinToString(" · ")
        } else {
            parentAgentCard?.providerLabel.orEmpty()
        }
    }

    val remoteHostBadge = remember(target, ui.hosts, managedChildId) {
        if (managedChildId == null) null
        else {
            val childHost = target.hostId.trim()
            val parentHost = target.resolvedParentHostId
            if (childHost.isNotEmpty() && parentHost.isNotEmpty() && childHost != parentHost) {
                ui.hosts.firstOrNull { it.hostId == childHost }?.let { h ->
                    h.displayName.ifBlank { h.hostname }
                } ?: childHost
            } else {
                null
            }
        }
    }

    val latestIsRunning by rememberUpdatedState(isRunning)
    val latestIsParentCurrentlySelected by rememberUpdatedState(isParentCurrentlySelected)

    suspend fun reloadOnce(subscribe: Boolean) {
        val gen = loadGeneration + 1
        loadGeneration = gen
        if (managedChildId != null) {
            val loaded = store.fetchScopedAgentStage(
                hostId = target.hostId,
                agentId = managedChildId,
                open = subscribe,
            )
            if (gen != loadGeneration) return
            if (loaded != null && (loaded.turns.isNotEmpty() || scopedStage?.turns.isNullOrEmpty())) {
                scopedStage = loaded
            }
            isLoading = false
        } else if (providerSubagentId != null) {
            val turns = store.fetchProviderSubagentTurns(
                hostId = target.resolvedParentHostId,
                parentAgentId = target.parentAgentId,
                subagentId = providerSubagentId,
                fallbackPrompt = sanitizedFallbackPrompt,
                open = subscribe,
            )
            if (gen != loadGeneration) return
            if (isProjectedProviderSubagentPromptOnly(turns, providerSubagentId)) {
                if (providerTurns.isEmpty()) {
                    val synthetic = (turns.firstOrNull()?.userPrompt as? FfiTimelineItem.UserPrompt)
                        ?.text?.trim().orEmpty()
                    providerEmptyPrompt = synthetic.ifEmpty { resolvedFallbackPrompt }
                } else if (!subscribe && !hasRetriedProviderEmpty) {
                    hasRetriedProviderEmpty = true
                    reloadOnce(subscribe = true)
                    return
                }
            } else if (turns.isEmpty()) {
                if (providerTurns.isEmpty()) {
                    providerEmptyPrompt = resolvedFallbackPrompt
                } else if (!subscribe && !hasRetriedProviderEmpty) {
                    hasRetriedProviderEmpty = true
                    reloadOnce(subscribe = true)
                    return
                }
            } else {
                hasRetriedProviderEmpty = false
                providerEmptyPrompt = ""
                providerTurns = turns
            }
            if (!latestIsParentCurrentlySelected && (latestIsRunning || parentFallbackStage != null)) {
                val loadedParent = store.fetchScopedAgentStage(
                    hostId = target.resolvedParentHostId,
                    agentId = target.parentAgentId,
                    open = false,
                )
                if (gen != loadGeneration) return
                if (loadedParent != null) {
                    parentFallbackStage = loadedParent
                }
            }
            isLoading = false
        } else {
            isLoading = false
        }
    }

    // Initial load & manual refresh
    LaunchedEffect(target.scopeKey, manualRefreshNonce) {
        if (manualRefreshNonce == 0) {
            isLoading = true
        }
        hasRetriedProviderEmpty = false
        reloadOnce(subscribe = true)
    }

    // Re-subscribe when the target host reconnects after a drop
    LaunchedEffect(target.scopeKey, isTargetHostOnline) {
        val prev = wasTargetHostOnline
        wasTargetHostOnline = isTargetHostOnline
        if (prev == false && isTargetHostOnline) {
            hasRetriedProviderEmpty = false
            reloadOnce(subscribe = true)
        }
    }

    // Live updates driven by Core TimelineChanged events for this scoped subagent (or parent for provider-native)
    LaunchedEffect(target.scopeKey, managedChildId, providerSubagentId) {
        store.timelineChangeEvents
            .filter { (hId, aId) ->
                when {
                    managedChildId != null -> hId == target.hostId && aId == managedChildId
                    providerSubagentId != null -> hId == target.resolvedParentHostId && aId == target.parentAgentId
                    else -> false
                }
            }
            .conflate()
            .collect {
                delay(120L)
                reloadOnce(subscribe = false)
            }
    }

    // Live descriptor updates for provider-native subagents
    LaunchedEffect(target.scopeKey, providerSubagentId) {
        if (providerSubagentId == null) return@LaunchedEffect
        store.hostChangeEvents
            .filter { it == target.resolvedParentHostId }
            .conflate()
            .collect {
                delay(200L)
                reloadOnce(subscribe = false)
            }
    }

    // Calm fallback refresh while a provider-native subagent is running
    LaunchedEffect(target.scopeKey, providerSubagentId, isRunning) {
        if (providerSubagentId == null || !isRunning) return@LaunchedEffect
        while (true) {
            delay(2_500L)
            reloadOnce(subscribe = false)
        }
    }

    val displayTurns = if (managedChildId != null) scopedStage?.turns.orEmpty() else providerTurns

    // Managed children show their own gates; active provider-native subagents surface parent fallback gates.
    val decisionHostId = if (managedChildId != null) target.hostId else target.resolvedParentHostId
    val decisionAgentId = managedChildId ?: target.parentAgentId
    val decisionStage = when {
        managedChildId != null && !isManagedArchived -> scopedStage
        providerSubagentId != null && isRunning -> {
            if (isParentCurrentlySelected) ui.agentStage else parentFallbackStage
        }
        else -> null
    }
    val pendingPermissions = decisionStage?.pendingPermissions.orEmpty()
    val pendingQuestions = decisionStage?.pendingQuestions.orEmpty()
    val pendingPlanSpec: PlanApprovalSpec? = remember(decisionStage, pendingPermissions) {
        if (decisionStage == null) {
            null
        } else {
            val stagePlan = decisionStage.pendingPlanApproval
            if (stagePlan != null) {
                PlanApprovalSpec(
                    requestId = stagePlan.requestId,
                    headerTitle = stagePlan.planTitle?.takeIf { it.isNotBlank() } ?: stagePlan.title,
                    planMarkdown = stagePlan.planMarkdown,
                )
            } else {
                pendingPermissions
                    .filterIsInstance<FfiTimelineItem.PermissionRequest>()
                    .firstNotNullOfOrNull { PlanApprovalReducer.detectPlanApproval(it) }
            }
        }
    }
    val nonPlanPermissions = remember(pendingPermissions, pendingPlanSpec) {
        val planReqId = pendingPlanSpec?.requestId
        if (planReqId == null) pendingPermissions
        else pendingPermissions.filterNot {
            it is FfiTimelineItem.PermissionRequest && it.requestId == planReqId
        }
    }

    val activeTurnKey = remember(
        displayTurns,
        managedChild,
        isManagedArchived,
        pendingPermissions.size,
        pendingQuestions.size,
        isRunning,
        managedChildId,
    ) {
        if (managedChildId != null) {
            if (isManagedArchived) {
                null
            } else {
                resolveActiveTurnKey(
                    turns = displayTurns,
                    activeAgent = managedChild,
                    hasPendingPermissions = pendingPermissions.isNotEmpty(),
                    hasPendingQuestions = pendingQuestions.isNotEmpty(),
                    serverActiveTurnKey = null,
                )
            }
        } else {
            val last = displayTurns.lastOrNull()
            if (last != null && isRunning) last.key else null
        }
    }

    val stageRows = remember(displayTurns, activeTurnKey, isRunning) {
        projectTurnsToStageRows(
            turns = displayTurns,
            activeTurnKey = activeTurnKey,
            isAgentBusy = isRunning,
        )
    }

    val canScrollForward by remember(listState) {
        derivedStateOf { listState.canScrollForward }
    }
    var pinnedToBottom by remember(target.scopeKey) { mutableStateOf(true) }
    LaunchedEffect(listState, target.scopeKey) {
        snapshotFlow { listState.isScrollInProgress to listState.canScrollForward }
            .collect { (inProgress, canForward) ->
                if (inProgress) {
                    pinnedToBottom = !canForward
                } else if (!canForward) {
                    pinnedToBottom = true
                }
            }
    }
    val tailBlockVersion = (stageRows.lastOrNull() as? StageDisplayRow.MarkdownBlock)?.blockVersion ?: 0
    val streamScrollKey = remember(
        scopedStage?.latestSeq,
        stageRows.size,
        stageRows.lastOrNull()?.stableKey,
        tailBlockVersion,
    ) {
        "${scopedStage?.latestSeq ?: 0uL}:${stageRows.size}:${stageRows.lastOrNull()?.stableKey.orEmpty()}:$tailBlockVersion"
    }
    LaunchedEffect(target.scopeKey, streamScrollKey) {
        if (pinnedToBottom && stageRows.isNotEmpty()) {
            listState.scrollToItem(stageRows.lastIndex, scrollOffset = 100_000)
        }
    }

    val toolbarArgb = colors.canvas.toArgb()
    val stageLinkHandler: (String) -> Unit = remember(
        effectiveCwd,
        target.effectiveHostId,
        uriHandler,
        context,
        colors.isDark,
        toolbarArgb,
        store,
    ) {
        { rawHref ->
            openStageLink(
                rawHref = rawHref,
                activeCwd = effectiveCwd,
                workspaceFiles = emptyList(),
                uriHandler = uriHandler,
                onOpenWorkspaceFile = { path, startLine, endLine ->
                    if (target.effectiveHostId.isNotBlank()) {
                        inlineFilePreview = StageFilePreviewRequest(
                            hostId = target.effectiveHostId,
                            cwd = effectiveCwd,
                            path = path,
                            startLine = startLine,
                            endLine = endLine,
                        )
                    }
                },
                onCopyFallback = { fallback ->
                    val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                    cm?.setPrimaryClip(ClipData.newPlainText("orbit_link", fallback))
                    store.showToast(context.getString(R.string.stage_w1_copied_link))
                },
                onOpenExternalUrl = { url ->
                    openExternalLink(
                        context = context,
                        rawUrl = url,
                        isDark = colors.isDark,
                        toolbarColorArgb = toolbarArgb,
                        mode = OrbitExternalLinkMode.SMART,
                    )
                },
            )
        }
    }

    fun submitSteer() {
        val childId = managedChildId ?: return
        if (isManagedArchived) return
        val clean = steerText.trim()
        if (clean.isEmpty() || isSendingSteer) return
        isSendingSteer = true
        steerText = ""
        val behavior = if (isRunning) FfiActiveTurnBehavior.STEER else FfiActiveTurnBehavior.QUEUE
        coroutineScope.launch {
            val outcome = store.sendPromptWithBehavior(
                hostId = target.hostId,
                agentId = childId,
                prompt = clean,
                behavior = behavior,
            )
            isSendingSteer = false
            val err = outcome.errorOrNull()
            if (!err.isNullOrBlank()) {
                if (steerText.isBlank()) steerText = clean
                store.showToast(err)
            } else if (outcome.isStale) {
                if (steerText.isBlank()) steerText = clean
            } else {
                reloadOnce(subscribe = false)
            }
        }
    }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = colors.canvas,
        contentColor = colors.fgPrimary,
    ) {
        CompositionLocalProvider(
            LocalStageLinkHandler provides stageLinkHandler,
            LocalMathLightboxHandler provides { tex, mathMl ->
                mathLightbox = MathLightboxRequest(tex = tex, mathMl = mathMl)
            },
        ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .fillMaxHeight(0.92f)
                .navigationBarsPadding()
                .imePadding(),
        ) {
            // Desktop-parity semantic context header
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.sm),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                OrbitSubagentAvatar(
                    seed = target.effectiveAgentId,
                    size = 28.dp,
                    assetOverride = orbitSubagentAvatarForSlug(target.avatarSlug),
                    statusDotColor = statusDotColor,
                )

                Column(
                    modifier = Modifier.weight(1f),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    Text(
                        text = target.title.ifBlank { target.effectiveAgentId },
                        style = typography.subheadSemiBold,
                        color = colors.fgPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        if (effectiveProvider != null) {
                            OrbitProviderIcon(provider = effectiveProvider, size = 12.dp)
                        }
                        if (runtimeMetaSummary.isNotBlank()) {
                            Text(
                                text = runtimeMetaSummary,
                                style = typography.meta,
                                color = colors.fgSecondary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f, fill = false),
                            )
                        }
                        managedChild?.worktreeBranch?.takeIf { it.isNotBlank() }?.let { branch ->
                            Row(
                                modifier = Modifier
                                    .clip(RoundedCornerShape(4.dp))
                                    .background(colors.subtleFill)
                                    .padding(horizontal = 5.dp, vertical = 1.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(3.dp),
                            ) {
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.GitBranch,
                                    contentDescription = null,
                                    tint = colors.fgMuted,
                                    size = 10.dp,
                                )
                                Text(
                                    text = branch,
                                    style = typography.code,
                                    color = colors.fgMuted,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                    modifier = Modifier.widthIn(max = 96.dp),
                                )
                            }
                        }
                        if (!remoteHostBadge.isNullOrBlank()) {
                            Text(
                                text = remoteHostBadge,
                                style = typography.meta,
                                color = colors.fgMuted,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier
                                    .clip(RoundedCornerShape(4.dp))
                                    .background(colors.subtleFill)
                                    .padding(horizontal = 5.dp, vertical = 1.dp)
                                    .widthIn(max = 88.dp),
                            )
                        }
                    }
                    if (statusLabel.isNotBlank()) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(5.dp),
                        ) {
                            if (statusDotColor != null) {
                                Box(
                                    modifier = Modifier
                                        .size(6.dp)
                                        .clip(CircleShape)
                                        .background(statusDotColor),
                                )
                            }
                            Text(
                                text = statusLabel,
                                style = typography.meta,
                                color = if (!isManagedArchived && managedChild?.isAwaitingPermission == true) colors.warning else colors.fgMuted,
                                maxLines = 1,
                            )
                        }
                    }
                }

                val stopChildId = if (canStopManaged) managedChildId else null
                if (stopChildId != null) {
                    Box(
                        modifier = Modifier
                            .size(44.dp)
                            .clip(CircleShape)
                            .background(colors.dangerRemoved.copy(alpha = 0.12f), CircleShape)
                            .clickable {
                                store.interruptAgent(target.hostId, stopChildId)
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.CircleStop,
                            contentDescription = stringResource(R.string.composer_stop),
                            tint = colors.dangerRemoved,
                            size = 15.dp,
                        )
                    }
                }

                if (managedChildId != null && onFocusManagedChild != null && !isAlreadyFocused) {
                    Box(
                        modifier = Modifier
                            .heightIn(min = 44.dp)
                            .clip(CircleShape)
                            .background(colors.subtleFill, CircleShape)
                            .clickable {
                                onDismiss()
                                onFocusManagedChild(target.hostId, managedChildId)
                            }
                            .padding(horizontal = 12.dp, vertical = 10.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            text = stringResource(R.string.subagent_open_thread),
                            style = typography.metaMedium,
                            color = colors.primary,
                            maxLines = 1,
                        )
                    }
                }

                Box(
                    modifier = Modifier
                        .size(44.dp)
                        .clip(CircleShape)
                        .background(colors.subtleFill, CircleShape)
                        .clickable { manualRefreshNonce += 1 },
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
                        .size(44.dp)
                        .clip(CircleShape)
                        .background(colors.subtleFill, CircleShape)
                        .clickable(onClick = onDismiss),
                    contentAlignment = Alignment.Center,
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.X,
                        contentDescription = stringResource(R.string.nav_close),
                        tint = colors.fgSecondary,
                        size = 15.dp,
                    )
                }
            }

            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

            // Unified Main-Stage Conversation Stream
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .weight(1f),
            ) {
                if (stageRows.isEmpty()) {
                    Column(
                        modifier = Modifier
                            .fillMaxSize()
                            .padding(horizontal = OrbitSpacing.xl),
                        verticalArrangement = Arrangement.Center,
                        horizontalAlignment = Alignment.CenterHorizontally,
                    ) {
                        if (isLoading) {
                            CircularProgressIndicator(
                                modifier = Modifier.size(20.dp),
                                strokeWidth = 2.dp,
                                color = colors.fgMuted,
                            )
                            Spacer(modifier = Modifier.height(OrbitSpacing.sm))
                            Text(
                                text = stringResource(R.string.subagent_loading),
                                style = typography.meta,
                                color = colors.fgMuted,
                            )
                        } else if (providerEmptyPrompt.isNotBlank()) {
                            SelectionContainer {
                                Text(
                                    text = providerEmptyPrompt,
                                    style = typography.body,
                                    color = colors.fgSecondary,
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .verticalScroll(rememberScrollState()),
                                )
                            }
                        } else if (isRunning) {
                            CircularProgressIndicator(
                                modifier = Modifier.size(20.dp),
                                strokeWidth = 2.dp,
                                color = colors.primary,
                            )
                            Spacer(modifier = Modifier.height(OrbitSpacing.sm))
                            Text(
                                text = stringResource(R.string.stage_w1_working),
                                style = typography.subhead,
                                color = colors.fgSecondary,
                            )
                        } else {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.Users,
                                contentDescription = null,
                                tint = colors.fgMuted,
                                size = 26.dp,
                            )
                            Spacer(modifier = Modifier.height(OrbitSpacing.sm))
                            Text(
                                text = stringResource(R.string.subagent_empty_messages),
                                style = typography.subhead,
                                color = colors.fgMuted,
                            )
                        }
                    }
                } else {
                    LazyColumn(
                        state = listState,
                        modifier = Modifier.fillMaxSize(),
                        contentPadding = PaddingValues(
                            start = OrbitSpacing.lg,
                            end = OrbitSpacing.lg,
                            top = OrbitSpacing.md,
                            bottom = OrbitSpacing.lg,
                        ),
                        verticalArrangement = Arrangement.Top,
                    ) {
                        items(
                            items = stageRows,
                            key = { it.stableKey },
                            contentType = { it.contentType },
                        ) { row ->
                            Box(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(top = row.topSpacingDp),
                            ) {
                                StageDisplayRowItem(
                                    row = row,
                                    hostId = target.effectiveHostId,
                                    agentId = target.effectiveAgentId,
                                    activeCwd = effectiveCwd,
                                    store = store,
                                    allowRewind = false,
                                    onOpenImageGallery = { items, idx ->
                                        if (target.effectiveHostId.isNotBlank()) {
                                            galleryRequest = PromptGalleryRequest(
                                                hostId = target.effectiveHostId,
                                                cwd = effectiveCwd,
                                                items = items,
                                                initialIndex = idx,
                                            )
                                        }
                                    },
                                    onOpenFileBadge = { path -> stageLinkHandler(path) },
                                    onCopyPrompt = { text ->
                                        val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                                        cm?.setPrimaryClip(ClipData.newPlainText("user_prompt", text))
                                        store.showToast(context.getString(R.string.stage_w1_copied_prompt))
                                    },
                                    onCopyReply = { replyText ->
                                        val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                                        cm?.setPrimaryClip(ClipData.newPlainText("assistant_reply", replyText))
                                        store.showToast(context.getString(R.string.stage_w1_copied_reply))
                                    },
                                    onRequestRewind = { _, _ -> },
                                    onOpenDiffFile = { filePath ->
                                        if (
                                            onOpenDiffFile != null &&
                                            target.effectiveHostId == ui.selectedHostId &&
                                            effectiveCwd.isNotBlank() &&
                                            OrbitFormatters.pathsEquivalent(effectiveCwd, ui.activeCwd)
                                        ) {
                                            onDismiss()
                                            onOpenDiffFile(filePath)
                                        } else if (target.effectiveHostId.isNotBlank()) {
                                            inlineFilePreview = StageFilePreviewRequest(
                                                hostId = target.effectiveHostId,
                                                cwd = effectiveCwd,
                                                path = filePath,
                                                startLine = null,
                                                endLine = null,
                                            )
                                        }
                                    },
                                    onQuoteDiffLine = { path, lineLabel, content ->
                                        val shortPath = OrbitFormatters.shortPath(path)
                                        val formatted = buildString {
                                            append("> `").append(shortPath).append(':').append(lineLabel).append("`\n")
                                            append("> ").append(content.trim())
                                        }
                                        if (managedChildId != null && !isManagedArchived) {
                                            steerText = if (steerText.isBlank()) {
                                                "$formatted\n"
                                            } else {
                                                "${steerText.trimEnd()}\n$formatted\n"
                                            }
                                            store.showToast(
                                                "${context.getString(R.string.w2_tools_term_quote)} $shortPath:$lineLabel",
                                            )
                                        } else {
                                            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                                            cm?.setPrimaryClip(ClipData.newPlainText("quoted_diff", formatted))
                                            store.showToast(context.getString(R.string.header_copied_quote))
                                        }
                                    },
                                    onInterruptDeliver = if (managedChildId != null && !isManagedArchived) {
                                        {
                                            store.interruptAgentAndContinue(
                                                hostIdOverride = target.hostId,
                                                agentIdOverride = managedChildId,
                                            )
                                        }
                                    } else {
                                        null
                                    },
                                    onOpenSourceAgent = { hId, aId ->
                                        onDismiss()
                                        store.selectHostAndAgent(hId, aId)
                                    },
                                )
                            }
                        }
                    }

                    if (canScrollForward) {
                        OrbitJumpToBottomButton(
                            isRunning = isRunning,
                            onClick = {
                                pinnedToBottom = true
                                coroutineScope.launch {
                                    if (stageRows.isNotEmpty()) {
                                        listState.animateScrollToItem(
                                            stageRows.lastIndex,
                                            scrollOffset = 100_000,
                                        )
                                    }
                                }
                            },
                            modifier = Modifier
                                .align(Alignment.BottomCenter)
                                .padding(bottom = OrbitSpacing.sm),
                        )
                    }
                }
            }

            // Scoped Plan Review & Permission / Question Decision Bar
            // (own gates for managed children; parent fallback gates for active provider-native subagents)
            if (decisionStage != null && decisionHostId.isNotBlank() && decisionAgentId.isNotBlank()) {
                pendingPlanSpec?.let { plan ->
                    PlanReview(
                        plan = plan,
                        store = store,
                        hostIdOverride = decisionHostId,
                        agentIdOverride = decisionAgentId,
                    )
                }
                if (nonPlanPermissions.isNotEmpty() || pendingQuestions.isNotEmpty()) {
                    StickyDecisionBar(
                        pendingPermissions = nonPlanPermissions,
                        pendingQuestions = pendingQuestions,
                        onResolvePermission = { reqId, decision ->
                            store.resolvePermissionForHost(
                                hostId = decisionHostId,
                                agentId = decisionAgentId,
                                requestId = reqId,
                                decision = decision,
                            )
                        },
                        onAnswerQuestion = { reqId, answers ->
                            store.answerQuestionForHost(
                                hostId = decisionHostId,
                                agentId = decisionAgentId,
                                requestId = reqId,
                                answers = answers,
                            )
                        },
                    )
                }
            }

            // Scoped Steer / Message input for active/idle (non-archived) managed subagents
            if (managedChildId != null && !isManagedArchived) {
                HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                ) {
                    OutlinedTextField(
                        value = steerText,
                        onValueChange = { steerText = it },
                        placeholder = {
                            Text(
                                text = stringResource(R.string.subagent_steer_placeholder),
                                style = typography.subhead,
                                color = colors.fgMuted,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        },
                        singleLine = false,
                        maxLines = 4,
                        textStyle = typography.subhead.copy(color = colors.fgPrimary),
                        shape = RoundedCornerShape(22.dp),
                        colors = OutlinedTextFieldDefaults.colors(
                            focusedBorderColor = colors.borderDefault,
                            unfocusedBorderColor = colors.hairline,
                            focusedContainerColor = colors.subtleFill,
                            unfocusedContainerColor = colors.subtleFill,
                        ),
                        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
                        keyboardActions = KeyboardActions(onSend = { submitSteer() }),
                        modifier = Modifier.weight(1f),
                    )
                    val canSend = steerText.isNotBlank() && !isSendingSteer
                    Box(
                        modifier = Modifier
                            .size(44.dp)
                            .clip(CircleShape)
                            .background(
                                if (canSend) colors.primary else colors.subtleFill,
                                CircleShape,
                            )
                            .clickable(enabled = canSend) { submitSteer() },
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.Send,
                            contentDescription = stringResource(R.string.composer_send),
                            tint = if (canSend) colors.onPrimary else colors.fgMuted,
                            size = 16.dp,
                        )
                    }
                }
            }
        }
        }
    }

    galleryRequest?.let { req ->
        PromptImageGalleryDialog(
            request = req,
            store = store,
            onDismiss = { galleryRequest = null },
        )
    }

    mathLightbox?.let { req ->
        OrbitMediaLightboxDialog(
            content = OrbitMediaLightboxContent.Math(
                title = stringResource(R.string.stage_w1_math_label),
                tex = req.tex,
                mathMl = req.mathMl,
            ),
            onDismiss = { mathLightbox = null },
        )
    }

    inlineFilePreview?.let { req ->
        StageFileLinkPreviewDialog(
            request = req,
            store = store,
            onDismiss = { inlineFilePreview = null },
        )
    }
}
