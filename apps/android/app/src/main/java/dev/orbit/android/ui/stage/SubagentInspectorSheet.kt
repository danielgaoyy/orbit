package dev.orbit.android.ui.stage

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.os.SystemClock
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import androidx.compose.foundation.indication
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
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
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.material3.ripple
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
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
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Velocity
import androidx.compose.ui.unit.dp
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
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
import dev.orbit.android.ui.shell.formatCompactHostCardLabel
import dev.orbit.android.ui.theme.OrbitCompactDropdownMenu
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitMenuActionRow
import dev.orbit.android.ui.theme.OrbitMenuDivider
import dev.orbit.android.ui.theme.OrbitMotion
import dev.orbit.android.ui.theme.OrbitProviderIcon
import dev.orbit.android.ui.theme.OrbitRadius
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitSubagentAvatar
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.orbitSubagentAvatarForSlug
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.abs
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.channels.Channel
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

private val NoOpRewindHandler: (ULong, String) -> Unit = { _, _ -> }
private val SteerActionRipple = ripple(bounded = true)
private const val TIMELINE_EVENT_DEBOUNCE_MS = 120L
private const val HOST_EVENT_DEBOUNCE_MS = 200L
private const val PROVIDER_STALLED_CHECK_INTERVAL_MS = 15_000L
private const val PROVIDER_STALLED_SILENCE_MS = 12_000L

private fun computeTailTurnSignature(
    turns: List<FfiStageTurn>,
    tailRow: StageDisplayRow?,
): String {
    val lastTurn = turns.lastOrNull()
    val turnSig = if (lastTurn == null) {
        "empty"
    } else {
        buildString(64) {
            append(turns.size)
            append(':')
            append(lastTurn.key)
            append(':')
            append(lastTurn.foldedSteps.size)
            append(':')
            append(lastTurn.liveSegments.size)
            append(':')
            append(lastTurn.displaySegments?.size ?: 0)
            append(':')
            append(lastTurn.notices.size)
            append(':')
            append(lastTurn.turnDiffs.size)
            append(':')
            append(lastTurn.latestVisibleProgressMs ?: 0L)
            append(':')
            append(lastTurn.latestActivityMs ?: 0L)
            append(':')
            append(lastTurn.workSummaryLiveLabel.length)
            append(':')
            append(lastTurn.workSummaryLiveDetail?.length ?: 0)
            append(':')
            append(lastTurn.footerReplyText?.length ?: 0)
            append(':')
            append(if (lastTurn.hasActiveItem) 1 else 0)
            append(':')
            append(lastTurn.completedAtMs ?: 0L)
        }
    }
    val rowSig = when (tailRow) {
        is StageDisplayRow.MarkdownBlock -> "mb:${tailRow.blockVersion}:${tailRow.fallbackText.length}"
        is StageDisplayRow.Tool ->
            "tl:${tailRow.item.status}:${tailRow.item.summaryTitle.length}:" +
                "${tailRow.item.previewBody?.length ?: 0}:${tailRow.item.diffFiles.size}"
        is StageDisplayRow.StepGroup ->
            "sg:${tailRow.items.size}:${tailRow.workSummaryLiveLabel.length}:" +
                "${tailRow.unrecoveredFailureCount}:${tailRow.isActive}:${tailRow.isTrailingLatest}"
        is StageDisplayRow.Thinking -> "th:${tailRow.item.text.length}:${tailRow.isActive}"
        is StageDisplayRow.AgentMessage ->
            "am:${tailRow.message.text.length}:${tailRow.message.cleanText?.length ?: 0}:" +
                "${tailRow.message.blocks.size}"
        is StageDisplayRow.Notice -> "nt:${tailRow.notice.message.length}"
        is StageDisplayRow.Diagram -> "dg:${tailRow.block.contentHash}:${tailRow.block.rawCode.length}"
        is StageDisplayRow.ChangesBar -> "cb:${tailRow.diffs.size}"
        is StageDisplayRow.TurnFooter -> "tf:${tailRow.replyText.length}:${tailRow.completedAtMs}"
        is StageDisplayRow.Prompt -> "pr:${tailRow.anchorSeq}"
        is StageDisplayRow.Wakeup -> "wk:${tailRow.label.length}"
        is StageDisplayRow.Compaction -> "cp:${tailRow.label.length}"
        is StageDisplayRow.Working -> "wg:${tailRow.label.length}"
        null -> "none"
    }
    return "$turnSig|$rowSig"
}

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
 * - Surfaces a restrained semantic context header (at most 2 trailing circular M3 controls so
 *   title/metadata stay legible on narrow phones and large font scales), scoped `PlanReview` +
 *   `StickyDecisionBar`, and `OmniComposer`-parity inline Steer dock for managed subagents without
 *   leaking global main-Stage state.
 */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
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
    val view = LocalView.current
    val focusManager = LocalFocusManager.current
    val keyboardController = LocalSoftwareKeyboardController.current
    val composeHaptics = LocalHapticFeedback.current
    val orbitHaptics = rememberOrbitHaptics()
    val uriHandler = LocalUriHandler.current
    val externalLinkOpener = LocalExternalLinkOpener.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val coroutineScope = rememberCoroutineScope()
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val listState = key(target.scopeKey) { rememberLazyListState() }

    var scopedStage by remember(target.scopeKey) { mutableStateOf<FfiAgentStage?>(null) }
    var parentFallbackStage by remember(target.scopeKey) { mutableStateOf<FfiAgentStage?>(null) }
    var providerTurns by remember(target.scopeKey) { mutableStateOf<List<FfiStageTurn>>(emptyList()) }
    var providerEmptyPrompt by remember(target.scopeKey) { mutableStateOf("") }
    var isLoading by remember(target.scopeKey) { mutableStateOf(true) }
    var manualRefreshNonce by remember(target.scopeKey) { mutableIntStateOf(0) }
    var steerText by remember(target.scopeKey) { mutableStateOf("") }
    var isSendingSteer by remember(target.scopeKey) { mutableStateOf(false) }
    var actionsMenuExpanded by remember(target.scopeKey) { mutableStateOf(false) }

    // Non-snapshot reload & gesture coordination state (zero composition invalidations).
    val loadGeneration = remember(target.scopeKey) { AtomicInteger(0) }
    val pendingSubscribe = remember(target.scopeKey) { AtomicBoolean(false) }
    val hasRetriedProviderEmpty = remember(target.scopeKey) { AtomicBoolean(false) }
    val wasTargetHostOnline = remember(target.scopeKey) { AtomicReference<Boolean?>(null) }
    val lastEventReloadAtMs = remember(target.scopeKey) { AtomicLong(0L) }
    val dismissedImeInCurrentDrag = remember(target.scopeKey) { AtomicBoolean(false) }
    val reloadSignals = remember(target.scopeKey) { Channel<Unit>(Channel.CONFLATED) }

    DisposableEffect(reloadSignals) {
        onDispose { reloadSignals.close() }
    }

    val requestReload: (Boolean) -> Unit = remember(target.scopeKey, pendingSubscribe, reloadSignals) {
        { subscribe ->
            if (subscribe) {
                pendingSubscribe.set(true)
            }
            reloadSignals.trySend(Unit)
        }
    }

    var galleryRequest by remember(target.scopeKey) { mutableStateOf<PromptGalleryRequest?>(null) }
    var nativeMediaRequest by remember(target.scopeKey) { mutableStateOf<OrbitNativeMediaRequest?>(null) }
    var mathLightbox by remember(target.scopeKey) { mutableStateOf<MathLightboxRequest?>(null) }
    var inlineFilePreview by remember(target.scopeKey) { mutableStateOf<StageFilePreviewRequest?>(null) }

    val managedChildId = target.childAgentId?.trim()?.takeIf { it.isNotEmpty() }
    val providerSubagentId = target.providerSubagentId?.trim()?.takeIf { it.isNotEmpty() }
    val isProviderSubagent = managedChildId == null && providerSubagentId != null

    val targetHostDetail = ui.detailForHost(target.effectiveHostId)
    val parentHostDetail = ui.detailForHost(target.resolvedParentHostId)
    val targetHostState = remember(ui.hosts, target.effectiveHostId) {
        ui.hosts.firstOrNull { it.hostId == target.effectiveHostId }?.connectionState
    }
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
    val directiveParentAgentId = when {
        isProviderSubagent -> target.parentAgentId.trim().takeIf { it.isNotEmpty() }
        managedChild != null -> managedChild.parentAgentId?.trim()?.takeIf { it.isNotEmpty() }
        else -> target.parentAgentId.trim().takeIf { it.isNotEmpty() }
    }
    val preferredDirectiveParentHostId = when {
        isProviderSubagent -> target.resolvedParentHostId.takeIf { it.isNotEmpty() }
        managedChild != null -> managedChild.parentHostId?.trim()?.takeIf { it.isNotEmpty() }
            ?: target.resolvedParentHostId.takeIf { it.isNotEmpty() }
        else -> target.resolvedParentHostId.takeIf { it.isNotEmpty() }
    }
    val (directiveParentHostId, resolvedDirectiveParentCard) = remember(
        directiveParentAgentId,
        preferredDirectiveParentHostId,
        parentAgentCard,
        isParentCurrentlySelected,
        ui.activeAgent,
        ui.hostDetail,
        ui.hostDetailsByHostId,
    ) {
        val (hostMatch, cardMatch) = resolveParentAgentCard(
            ui = ui,
            parentHostId = preferredDirectiveParentHostId,
            parentAgentId = directiveParentAgentId,
        )
        val fallbackCard = cardMatch
            ?: parentAgentCard?.takeIf { it.agentId == directiveParentAgentId }
            ?: ui.activeAgent?.takeIf { isParentCurrentlySelected && it.agentId == directiveParentAgentId }
        hostMatch to fallbackCard
    }
    val directiveParentTitle = resolvedDirectiveParentCard?.title?.trim()?.takeIf { it.isNotEmpty() }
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
    val workspaceMatchesActive = remember(
        target.effectiveHostId,
        ui.selectedHostId,
        effectiveCwd,
        ui.activeCwd,
    ) {
        target.effectiveHostId == ui.selectedHostId &&
            effectiveCwd.isNotBlank() &&
            OrbitFormatters.pathsEquivalent(effectiveCwd, ui.activeCwd)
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

    val remoteHostBadge = remember(target.hostId, target.parentHostId, ui.hosts, managedChildId) {
        if (managedChildId == null) {
            null
        } else {
            val childHost = target.hostId.trim()
            val parentHost = target.resolvedParentHostId
            if (childHost.isNotEmpty() && parentHost.isNotEmpty() && childHost != parentHost) {
                val matched = ui.hosts.firstOrNull { it.hostId == childHost }
                if (matched != null) {
                    formatCompactHostCardLabel(matched, ui.hosts)
                        .ifBlank { childHost.take(8) }
                } else {
                    childHost.take(8)
                }
            } else {
                null
            }
        }
    }

    val latestIsRunning by rememberUpdatedState(isRunning)
    val latestIsParentCurrentlySelected by rememberUpdatedState(isParentCurrentlySelected)
    val latestSanitizedFallbackPrompt by rememberUpdatedState(sanitizedFallbackPrompt)
    val latestResolvedFallbackPrompt by rememberUpdatedState(resolvedFallbackPrompt)
    val latestOnDismiss by rememberUpdatedState(onDismiss)
    val latestOnOpenDiffFile by rememberUpdatedState(onOpenDiffFile)
    val latestWorkspaceMatchesActive by rememberUpdatedState(workspaceMatchesActive)
    val latestEffectiveCwd by rememberUpdatedState(effectiveCwd)
    val latestWorkspaceFiles by rememberUpdatedState(
        if (workspaceMatchesActive) ui.workspaceFiles else emptyList(),
    )

    suspend fun executeReloadOnce(subscribe: Boolean) {
        val gen = loadGeneration.incrementAndGet()
        if (managedChildId != null) {
            val loaded = store.fetchScopedAgentStage(
                hostId = target.hostId,
                agentId = managedChildId,
                open = subscribe,
            )
            if (gen != loadGeneration.get()) return
            if (loaded != null && (loaded.turns.isNotEmpty() || scopedStage?.turns.isNullOrEmpty())) {
                scopedStage = loaded
            }
            isLoading = false
        } else if (providerSubagentId != null) {
            val turns = store.fetchProviderSubagentTurns(
                hostId = target.resolvedParentHostId,
                parentAgentId = target.parentAgentId,
                subagentId = providerSubagentId,
                fallbackPrompt = latestSanitizedFallbackPrompt,
                open = subscribe,
            )
            if (gen != loadGeneration.get()) return
            if (isProjectedProviderSubagentPromptOnly(turns, providerSubagentId)) {
                if (providerTurns.isEmpty()) {
                    val synthetic = (turns.firstOrNull()?.userPrompt as? FfiTimelineItem.UserPrompt)
                        ?.text?.trim().orEmpty()
                    providerEmptyPrompt = synthetic.ifEmpty { latestResolvedFallbackPrompt }
                } else if (!subscribe && hasRetriedProviderEmpty.compareAndSet(false, true)) {
                    executeReloadOnce(subscribe = true)
                    return
                }
            } else if (turns.isEmpty()) {
                if (providerTurns.isEmpty()) {
                    providerEmptyPrompt = latestResolvedFallbackPrompt
                } else if (!subscribe && hasRetriedProviderEmpty.compareAndSet(false, true)) {
                    executeReloadOnce(subscribe = true)
                    return
                }
            } else {
                hasRetriedProviderEmpty.set(false)
                providerEmptyPrompt = ""
                providerTurns = turns
            }
            if (!latestIsParentCurrentlySelected && (latestIsRunning || parentFallbackStage != null)) {
                val loadedParent = store.fetchScopedAgentStage(
                    hostId = target.resolvedParentHostId,
                    agentId = target.parentAgentId,
                    open = false,
                )
                if (gen != loadGeneration.get()) return
                if (loadedParent != null) {
                    parentFallbackStage = loadedParent
                }
            }
            isLoading = false
        } else {
            isLoading = false
        }
    }

    // Single conflated sequential reload processor (OR-merges subscribe=true so background
    // event refreshes never discard an active subscription request; lifecycle-aware).
    LaunchedEffect(target.scopeKey, lifecycleOwner) {
        lifecycleOwner.repeatOnLifecycle(Lifecycle.State.STARTED) {
            while (true) {
                reloadSignals.receiveCatching().getOrNull() ?: break
                val shouldSubscribe = pendingSubscribe.getAndSet(false)
                try {
                    executeReloadOnce(subscribe = shouldSubscribe)
                    lastEventReloadAtMs.set(SystemClock.elapsedRealtime())
                } catch (ce: CancellationException) {
                    if (shouldSubscribe) {
                        pendingSubscribe.set(true)
                    }
                    reloadSignals.trySend(Unit)
                    throw ce
                }
            }
        }
    }

    // Initial load & manual refresh
    LaunchedEffect(target.scopeKey, manualRefreshNonce) {
        if (manualRefreshNonce == 0) {
            isLoading = true
        }
        hasRetriedProviderEmpty.set(false)
        requestReload(true)
    }

    // Re-subscribe when the target host reconnects after a drop
    LaunchedEffect(target.scopeKey, isTargetHostOnline) {
        val prev = wasTargetHostOnline.getAndSet(isTargetHostOnline)
        if (prev == false && isTargetHostOnline) {
            hasRetriedProviderEmpty.set(false)
            requestReload(true)
        }
    }

    // Live updates driven by Core TimelineChanged events for this scoped subagent (or parent for provider-native)
    LaunchedEffect(target.scopeKey, managedChildId, providerSubagentId, lifecycleOwner) {
        lifecycleOwner.repeatOnLifecycle(Lifecycle.State.STARTED) {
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
                    delay(TIMELINE_EVENT_DEBOUNCE_MS)
                    requestReload(false)
                }
        }
    }

    // Live descriptor updates for provider-native subagents
    LaunchedEffect(target.scopeKey, providerSubagentId, lifecycleOwner) {
        if (providerSubagentId == null) return@LaunchedEffect
        lifecycleOwner.repeatOnLifecycle(Lifecycle.State.STARTED) {
            store.hostChangeEvents
                .filter { it == target.resolvedParentHostId }
                .conflate()
                .collect {
                    delay(HOST_EVENT_DEBOUNCE_MS)
                    requestReload(false)
                }
        }
    }

    // Stalled-stream safety net: fires ONLY when a provider-native subagent is actively running
    // on an online host in the foreground and no event-driven reload occurred for >= 12s.
    LaunchedEffect(target.scopeKey, providerSubagentId, isRunning, isTargetHostOnline, lifecycleOwner) {
        if (providerSubagentId == null || !isRunning || !isTargetHostOnline) return@LaunchedEffect
        lifecycleOwner.repeatOnLifecycle(Lifecycle.State.STARTED) {
            while (true) {
                delay(PROVIDER_STALLED_CHECK_INTERVAL_MS)
                val lastAt = lastEventReloadAtMs.get()
                if (lastAt > 0L && SystemClock.elapsedRealtime() - lastAt >= PROVIDER_STALLED_SILENCE_MS) {
                    requestReload(false)
                }
            }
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
                } else {
                    dismissedImeInCurrentDrag.set(false)
                    if (!canForward) {
                        pinnedToBottom = true
                    }
                }
            }
    }
    val tailRow = stageRows.lastOrNull()
    val tailTurnSignature = remember(displayTurns, tailRow) {
        computeTailTurnSignature(displayTurns, tailRow)
    }
    val streamScrollKey = remember(
        scopedStage?.latestSeq,
        stageRows.size,
        tailRow?.stableKey,
        tailTurnSignature,
    ) {
        "${scopedStage?.latestSeq ?: 0uL}:${stageRows.size}:${tailRow?.stableKey.orEmpty()}:$tailTurnSignature"
    }
    LaunchedEffect(target.scopeKey, streamScrollKey) {
        if (pinnedToBottom && !listState.isScrollInProgress && stageRows.isNotEmpty()) {
            listState.scrollToItem(stageRows.lastIndex, scrollOffset = 100_000)
        }
    }

    // Dismiss keyboard on unconsumed taps or genuine user-initiated scroll inside the transcript (`H-61`).
    val dismissKeyboardOnCanvasTap = remember(view, focusManager, keyboardController, dismissedImeInCurrentDrag) {
        Modifier.pointerInput(view, focusManager, keyboardController, dismissedImeInCurrentDrag) {
            awaitEachGesture {
                val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Final)
                if (down.isConsumed) return@awaitEachGesture
                val up = waitForUpOrCancellation(pass = PointerEventPass.Final)
                dismissedImeInCurrentDrag.set(false)
                if (up != null && !up.isConsumed) {
                    focusManager.clearFocus()
                    val imeVisible = ViewCompat.getRootWindowInsets(view)
                        ?.isVisible(WindowInsetsCompat.Type.ime())
                        ?: true
                    if (imeVisible) {
                        keyboardController?.hide()
                    }
                }
            }
        }
    }
    val transcriptNestedScrollConnection = remember(
        view,
        focusManager,
        keyboardController,
        listState,
        dismissedImeInCurrentDrag,
    ) {
        object : NestedScrollConnection {
            override fun onPreScroll(available: Offset, source: NestedScrollSource): Offset {
                if (source == NestedScrollSource.UserInput) {
                    if (abs(available.y) > 2f && dismissedImeInCurrentDrag.compareAndSet(false, true)) {
                        val imeVisible = ViewCompat.getRootWindowInsets(view)
                            ?.isVisible(WindowInsetsCompat.Type.ime())
                            ?: true
                        if (imeVisible) {
                            focusManager.clearFocus()
                            keyboardController?.hide()
                        }
                    }
                    if (available.y > 0f && listState.canScrollBackward) {
                        pinnedToBottom = false
                    }
                }
                return Offset.Zero
            }

            override fun onPostScroll(
                consumed: Offset,
                available: Offset,
                source: NestedScrollSource,
            ): Offset {
                if (source == NestedScrollSource.UserInput &&
                    (consumed.y < 0f || available.y < 0f) &&
                    !listState.canScrollForward
                ) {
                    pinnedToBottom = true
                }
                return Offset.Zero
            }

            override suspend fun onPostFling(consumed: Velocity, available: Velocity): Velocity {
                dismissedImeInCurrentDrag.set(false)
                return Velocity.Zero
            }
        }
    }

    val toolbarArgb = colors.canvas.toArgb()
    val stageLinkHandler: (String) -> Unit = remember(
        target.effectiveHostId,
        uriHandler,
        externalLinkOpener,
        context,
        colors.isDark,
        toolbarArgb,
        store,
    ) {
        { rawHref ->
            val cwdSnapshot = latestEffectiveCwd
            openStageLink(
                rawHref = rawHref,
                activeCwd = cwdSnapshot,
                workspaceFiles = latestWorkspaceFiles,
                uriHandler = uriHandler,
                onOpenWorkspaceFile = { path, startLine, endLine ->
                    if (target.effectiveHostId.isNotBlank()) {
                        if (startLine == null && isDirectImagePreviewPath(path)) {
                            galleryRequest = PromptGalleryRequest(
                                hostId = target.effectiveHostId,
                                cwd = cwdSnapshot,
                                items = listOf(
                                    PromptGalleryItem(
                                        path = path,
                                        label = OrbitFormatters.shortPath(path),
                                    ),
                                ),
                                initialIndex = 0,
                            )
                        } else {
                            inlineFilePreview = StageFilePreviewRequest(
                                hostId = target.effectiveHostId,
                                cwd = cwdSnapshot,
                                path = path,
                                startLine = startLine,
                                endLine = endLine,
                            )
                        }
                    }
                },
                onCopyFallback = { fallback ->
                    val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                    cm?.setPrimaryClip(ClipData.newPlainText("orbit_link", fallback))
                    store.showToast(context.getString(R.string.stage_w1_copied_link))
                },
                onOpenExternalUrl = { url ->
                    externalLinkOpener?.invoke(url, OrbitExternalLinkMode.SMART)
                        ?: openExternalLink(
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

    // Hoisted & remembered CompositionLocal and StageDisplayRowItem callbacks so typing in
    // steerText or flipping canScrollForward never invalidates visible transcript rows.
    val mathLightboxHandler: (String, String) -> Unit = remember(target.scopeKey) {
        { tex, mathMl ->
            mathLightbox = MathLightboxRequest(tex = tex, mathMl = mathMl)
        }
    }
    val onOpenImageGallery: (List<PromptGalleryItem>, Int) -> Unit = remember(
        target.effectiveHostId,
        effectiveCwd,
    ) {
        { items, idx ->
            if (target.effectiveHostId.isNotBlank()) {
                galleryRequest = PromptGalleryRequest(
                    hostId = target.effectiveHostId,
                    cwd = effectiveCwd,
                    items = items,
                    initialIndex = idx,
                )
            }
        }
    }
    val onCopyPrompt: (String) -> Unit = remember(context, store) {
        { text ->
            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
            cm?.setPrimaryClip(ClipData.newPlainText("user_prompt", text))
            store.showToast(context.getString(R.string.stage_w1_copied_prompt))
        }
    }
    val onCopyReply: (String) -> Unit = remember(context, store) {
        { replyText ->
            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
            cm?.setPrimaryClip(ClipData.newPlainText("assistant_reply", replyText))
            store.showToast(context.getString(R.string.stage_w1_copied_reply))
        }
    }
    val onOpenDiffFileRow: (String) -> Unit = remember(target.effectiveHostId, effectiveCwd) {
        { filePath ->
            if (target.effectiveHostId.isNotBlank() && isDirectImagePreviewPath(filePath)) {
                galleryRequest = PromptGalleryRequest(
                    hostId = target.effectiveHostId,
                    cwd = effectiveCwd,
                    items = listOf(
                        PromptGalleryItem(
                            path = filePath,
                            label = OrbitFormatters.shortPath(filePath),
                        ),
                    ),
                    initialIndex = 0,
                )
            } else {
                val openDiff = latestOnOpenDiffFile
                if (openDiff != null && latestWorkspaceMatchesActive) {
                    latestOnDismiss()
                    openDiff(filePath)
                } else if (target.effectiveHostId.isNotBlank()) {
                    inlineFilePreview = StageFilePreviewRequest(
                        hostId = target.effectiveHostId,
                        cwd = effectiveCwd,
                        path = filePath,
                        startLine = null,
                        endLine = null,
                    )
                }
            }
        }
    }
    val onQuoteDiffLine: (String, String, String) -> Unit = remember(
        managedChildId,
        isManagedArchived,
        context,
        store,
    ) {
        { path, lineLabel, content ->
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
        }
    }
    val onInterruptDeliver: (() -> Unit)? = remember(
        managedChildId,
        isManagedArchived,
        target.hostId,
        store,
    ) {
        if (managedChildId != null && !isManagedArchived) {
            {
                store.interruptAgentAndContinue(
                    hostIdOverride = target.hostId,
                    agentIdOverride = managedChildId,
                )
            }
        } else {
            null
        }
    }
    val onOpenSourceAgent: (String, String) -> Unit = remember(store) {
        { hId, aId ->
            latestOnDismiss()
            store.selectHostAndAgent(hId, aId)
        }
    }

    fun submitSteer() {
        val childId = managedChildId ?: return
        if (isManagedArchived) return
        val clean = steerText.trim()
        if (clean.isEmpty() || isSendingSteer) return
        orbitHaptics.perform(OrbitHapticTier.ACTION)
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
                requestReload(false)
            }
        }
    }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = colors.canvas,
        contentColor = colors.fgPrimary,
        contentWindowInsets = { WindowInsets(0, 0, 0, 0) },
    ) {
        val subagentInlineMediaCtx = remember(store, target.effectiveHostId, effectiveCwd) {
            if (target.effectiveHostId.isBlank()) {
                null
            } else {
                OrbitInlineMediaContext(
                    store = store,
                    hostId = target.effectiveHostId,
                    cwd = effectiveCwd,
                    onOpenImage = { req -> galleryRequest = req },
                    onOpenMedia = { req -> nativeMediaRequest = req },
                )
            }
        }
        CompositionLocalProvider(
            LocalStageLinkHandler provides stageLinkHandler,
            LocalMathLightboxHandler provides mathLightboxHandler,
            LocalInlineMediaContext provides subagentInlineMediaCtx,
        ) {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .fillMaxHeight(0.92f)
                    .navigationBarsPadding()
                    .imePadding(),
            ) {
                // Restrained semantic context header (at most 2 trailing circular M3 icon controls)
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(
                            start = OrbitSpacing.lg,
                            end = OrbitSpacing.md,
                            top = OrbitSpacing.xs,
                            bottom = OrbitSpacing.xs,
                        ),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                ) {
                    OrbitSubagentAvatar(
                        seed = target.effectiveAgentId,
                        size = 28.dp,
                        assetOverride = orbitSubagentAvatarForSlug(target.avatarSlug),
                        statusDotColor = statusDotColor,
                        modifier = Modifier.clearAndSetSemantics {},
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
                        val worktreeBranch = managedChild?.worktreeBranch?.takeIf { it.isNotBlank() }
                        val hasMetaRow = effectiveProvider != null ||
                            runtimeMetaSummary.isNotBlank() ||
                            worktreeBranch != null ||
                            !remoteHostBadge.isNullOrBlank()
                        if (hasMetaRow) {
                            FlowRow(
                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                                verticalArrangement = Arrangement.spacedBy(3.dp),
                            ) {
                                if (effectiveProvider != null || runtimeMetaSummary.isNotBlank()) {
                                    Row(
                                        modifier = Modifier.align(Alignment.CenterVertically),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(5.dp),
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
                                            )
                                        }
                                    }
                                }
                                if (worktreeBranch != null) {
                                    val chipShape = RoundedCornerShape(OrbitRadius.xs)
                                    Row(
                                        modifier = Modifier
                                            .align(Alignment.CenterVertically)
                                            .clip(chipShape)
                                            .background(colors.subtleFill, chipShape)
                                            .padding(horizontal = 5.dp, vertical = 1.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(3.dp),
                                    ) {
                                        OrbitLucideIcon(
                                            iconRes = OrbitLucideIcons.GitBranch,
                                            contentDescription = null,
                                            tint = colors.fgSecondary,
                                            size = 10.dp,
                                        )
                                        Text(
                                            text = worktreeBranch,
                                            style = typography.code,
                                            color = colors.fgSecondary,
                                            maxLines = 1,
                                            overflow = TextOverflow.MiddleEllipsis,
                                            modifier = Modifier.widthIn(max = 96.dp),
                                        )
                                    }
                                }
                                if (!remoteHostBadge.isNullOrBlank()) {
                                    val chipShape = RoundedCornerShape(OrbitRadius.xs)
                                    Text(
                                        text = remoteHostBadge,
                                        style = typography.meta,
                                        color = colors.fgSecondary,
                                        maxLines = 1,
                                        overflow = TextOverflow.MiddleEllipsis,
                                        modifier = Modifier
                                            .align(Alignment.CenterVertically)
                                            .clip(chipShape)
                                            .background(colors.subtleFill, chipShape)
                                            .padding(horizontal = 5.dp, vertical = 1.dp)
                                            .widthIn(max = 88.dp),
                                    )
                                }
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
                                    color = if (!isManagedArchived && managedChild?.isAwaitingPermission == true) {
                                        colors.warning
                                    } else {
                                        colors.fgSecondary
                                    },
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                        }
                    }

                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Box {
                            FilledTonalIconButton(
                                onClick = {
                                    orbitHaptics.perform(OrbitHapticTier.SELECTION)
                                    actionsMenuExpanded = true
                                },
                                shape = CircleShape,
                                colors = IconButtonDefaults.filledTonalIconButtonColors(
                                    containerColor = if (actionsMenuExpanded) {
                                        colors.tonalContainerHigh
                                    } else {
                                        colors.tonalContainer
                                    },
                                    contentColor = if (actionsMenuExpanded) {
                                        colors.fgPrimary
                                    } else {
                                        colors.fgSecondary
                                    },
                                ),
                            ) {
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.Ellipsis,
                                    contentDescription = stringResource(R.string.nav_more_actions),
                                    size = OrbitSpacing.iconSm,
                                )
                            }

                            OrbitCompactDropdownMenu(
                                expanded = actionsMenuExpanded,
                                onDismissRequest = { actionsMenuExpanded = false },
                                width = 224.dp,
                            ) {
                                if (managedChildId != null && onFocusManagedChild != null && !isAlreadyFocused) {
                                    OrbitMenuActionRow(
                                        title = stringResource(R.string.subagent_open_thread),
                                        lucideIconRes = OrbitLucideIcons.ArrowUpRight,
                                        onClick = {
                                            actionsMenuExpanded = false
                                            onDismiss()
                                            onFocusManagedChild(target.hostId, managedChildId)
                                        },
                                    )
                                }
                                OrbitMenuActionRow(
                                    title = stringResource(R.string.nav_refresh),
                                    lucideIconRes = OrbitLucideIcons.RefreshCw,
                                    onClick = {
                                        actionsMenuExpanded = false
                                        manualRefreshNonce += 1
                                    },
                                )
                                val stopChildId = if (canStopManaged) managedChildId else null
                                if (stopChildId != null) {
                                    OrbitMenuDivider()
                                    OrbitMenuActionRow(
                                        title = stringResource(R.string.composer_stop),
                                        lucideIconRes = OrbitLucideIcons.CircleStop,
                                        isDestructive = true,
                                        onClick = {
                                            actionsMenuExpanded = false
                                            store.interruptAgent(target.hostId, stopChildId)
                                        },
                                    )
                                }
                            }
                        }

                        FilledTonalIconButton(
                            onClick = {
                                orbitHaptics.perform(OrbitHapticTier.SELECTION)
                                onDismiss()
                            },
                            shape = CircleShape,
                            colors = IconButtonDefaults.filledTonalIconButtonColors(
                                containerColor = colors.tonalContainer,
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

                HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

                // Unified Main-Stage Conversation Stream
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .weight(1f),
                ) {
                    if (stageRows.isEmpty()) {
                        if (!isLoading && providerEmptyPrompt.isNotBlank()) {
                            Box(
                                modifier = Modifier
                                    .fillMaxSize()
                                    .then(dismissKeyboardOnCanvasTap)
                                    .verticalScroll(rememberScrollState())
                                    .padding(
                                        start = OrbitSpacing.lg,
                                        end = OrbitSpacing.lg,
                                        top = OrbitSpacing.md + OrbitSpacing.sm,
                                        bottom = OrbitSpacing.lg,
                                    ),
                                contentAlignment = Alignment.TopStart,
                            ) {
                                DelegatedDirectiveCard(
                                    stableKey = "provider_empty_prompt:${target.scopeKey}",
                                    bodyText = providerEmptyPrompt,
                                    sourceTitle = directiveParentTitle,
                                    sourceAgentId = directiveParentAgentId,
                                    sourceHostId = directiveParentHostId,
                                    currentAgentId = target.effectiveAgentId,
                                    onOpenSourceAgent = onOpenSourceAgent,
                                    onCopyPrompt = onCopyPrompt,
                                )
                            }
                        } else {
                            Column(
                                modifier = Modifier
                                    .fillMaxSize()
                                    .then(dismissKeyboardOnCanvasTap)
                                    .padding(horizontal = OrbitSpacing.xl),
                                verticalArrangement = Arrangement.Center,
                                horizontalAlignment = Alignment.CenterHorizontally,
                            ) {
                                if (isLoading) {
                                    CircularProgressIndicator(
                                        modifier = Modifier.size(20.dp),
                                        strokeWidth = 2.dp,
                                        color = colors.fgSecondary,
                                    )
                                    Spacer(modifier = Modifier.height(OrbitSpacing.sm))
                                    Text(
                                        text = stringResource(R.string.subagent_loading),
                                        style = typography.meta,
                                        color = colors.fgSecondary,
                                    )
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
                                        tint = colors.fgSecondary,
                                        size = 26.dp,
                                    )
                                    Spacer(modifier = Modifier.height(OrbitSpacing.sm))
                                    Text(
                                        text = stringResource(R.string.subagent_empty_messages),
                                        style = typography.subhead,
                                        color = colors.fgSecondary,
                                    )
                                }
                            }
                        }
                    } else {
                        LazyColumn(
                            state = listState,
                            modifier = Modifier
                                .fillMaxSize()
                                .then(dismissKeyboardOnCanvasTap)
                                .nestedScroll(transcriptNestedScrollConnection),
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
                                        stepDisplayMode = ui.stepDisplayMode,
                                        isProviderSubagent = isProviderSubagent,
                                        parentHostId = directiveParentHostId,
                                        parentAgentId = directiveParentAgentId,
                                        parentAgentTitle = directiveParentTitle,
                                        onOpenImageGallery = onOpenImageGallery,
                                        onOpenFileBadge = stageLinkHandler,
                                        onCopyPrompt = onCopyPrompt,
                                        onCopyReply = onCopyReply,
                                        onRequestRewind = NoOpRewindHandler,
                                        onOpenDiffFile = onOpenDiffFileRow,
                                        onQuoteDiffLine = onQuoteDiffLine,
                                        onInterruptDeliver = onInterruptDeliver,
                                        onOpenSourceAgent = onOpenSourceAgent,
                                    )
                                }
                            }
                        }

                        androidx.compose.animation.AnimatedVisibility(
                            visible = canScrollForward,
                            enter = fadeIn(OrbitMotion.uiSpecCurrent<Float>()),
                            exit = fadeOut(OrbitMotion.exitSpecCurrent<Float>()),
                            modifier = Modifier
                                .align(Alignment.BottomCenter)
                                .padding(bottom = OrbitSpacing.xs),
                        ) {
                            OrbitJumpToBottomButton(
                                isRunning = isRunning,
                                onClick = {
                                    composeHaptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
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
                            )
                        }
                    }
                }

                // Scoped Plan Review & Permission / Question Decision Bar
                // (own gates for managed children; parent fallback gates for active provider-native subagents)
                if (decisionStage != null && decisionHostId.isNotBlank() && decisionAgentId.isNotBlank()) {
                    pendingPlanSpec?.let { plan ->
                        Box(modifier = Modifier.padding(horizontal = OrbitSpacing.xs)) {
                            PlanReview(
                                plan = plan,
                                store = store,
                                hostIdOverride = decisionHostId,
                                agentIdOverride = decisionAgentId,
                            )
                        }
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

                // Scoped Steer / Message dock matching OmniComposer surface, radius & 16dp horizontal edge
                if (managedChildId != null && !isManagedArchived) {
                    val hasDraft = steerText.isNotBlank()
                    val showStopSlot = !hasDraft && !isSendingSteer && canStopManaged
                    val canTriggerAction = (hasDraft && !isSendingSteer) || showStopSlot
                    val actionContentDesc = stringResource(
                        if (showStopSlot) R.string.composer_stop else R.string.composer_send,
                    )
                    val actionBg = when {
                        showStopSlot -> colors.dangerBg
                        hasDraft || isSendingSteer -> colors.primary
                        else -> colors.tonalContainer
                    }
                    val actionFg = when {
                        showStopSlot -> colors.dangerRemoved
                        hasDraft || isSendingSteer -> colors.onPrimary
                        else -> colors.fgMuted
                    }
                    val actionInteractionSource = remember { MutableInteractionSource() }

                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.sm),
                    ) {
                        Surface(
                            shape = RoundedCornerShape(OrbitRadius.composer),
                            color = colors.elevated,
                            tonalElevation = 0.dp,
                            shadowElevation = if (colors.isDark) 3.dp else 4.dp,
                            border = BorderStroke(1.dp, colors.borderDefault),
                            modifier = Modifier.fillMaxWidth(),
                        ) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(start = OrbitSpacing.lg, end = OrbitSpacing.xs),
                                verticalAlignment = Alignment.Bottom,
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                            ) {
                                BasicTextField(
                                    value = steerText,
                                    onValueChange = { steerText = it },
                                    enabled = !isSendingSteer,
                                    singleLine = false,
                                    maxLines = 4,
                                    textStyle = typography.subhead.copy(color = colors.fgPrimary),
                                    cursorBrush = SolidColor(colors.primary),
                                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
                                    keyboardActions = KeyboardActions(onSend = { submitSteer() }),
                                    modifier = Modifier.weight(1f),
                                    decorationBox = { innerTextField ->
                                        Box(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .heightIn(min = OrbitSpacing.touchTarget)
                                                .padding(vertical = 12.dp),
                                            contentAlignment = Alignment.CenterStart,
                                        ) {
                                            if (steerText.isEmpty()) {
                                                Text(
                                                    text = stringResource(R.string.subagent_steer_placeholder),
                                                    style = typography.subhead,
                                                    color = colors.fgMuted,
                                                    maxLines = 1,
                                                    overflow = TextOverflow.Ellipsis,
                                                )
                                            }
                                            innerTextField()
                                        }
                                    },
                                )

                                // Single stationary circular action slot (34dp circle inside 48dp M3 touch target)
                                Box(
                                    modifier = Modifier
                                        .size(OrbitSpacing.touchTarget)
                                        .semantics(mergeDescendants = true) {
                                            contentDescription = actionContentDesc
                                        }
                                        .clickable(
                                            interactionSource = actionInteractionSource,
                                            indication = null,
                                            enabled = canTriggerAction,
                                            role = Role.Button,
                                        ) {
                                            if (showStopSlot) {
                                                orbitHaptics.perform(OrbitHapticTier.WARNING)
                                                store.interruptAgent(target.hostId, managedChildId)
                                            } else {
                                                submitSteer()
                                            }
                                        },
                                    contentAlignment = Alignment.Center,
                                ) {
                                    Box(
                                        modifier = Modifier
                                            .size(34.dp)
                                            .clip(CircleShape)
                                            .background(actionBg, CircleShape)
                                            .indication(actionInteractionSource, SteerActionRipple),
                                        contentAlignment = Alignment.Center,
                                    ) {
                                        when {
                                            isSendingSteer -> {
                                                CircularProgressIndicator(
                                                    modifier = Modifier.size(14.dp),
                                                    strokeWidth = 1.8.dp,
                                                    color = actionFg,
                                                )
                                            }
                                            showStopSlot -> {
                                                OrbitLucideIcon(
                                                    iconRes = OrbitLucideIcons.Square,
                                                    contentDescription = null,
                                                    tint = actionFg,
                                                    size = 12.dp,
                                                )
                                            }
                                            else -> {
                                                OrbitLucideIcon(
                                                    iconRes = OrbitLucideIcons.ArrowUp,
                                                    contentDescription = null,
                                                    tint = actionFg,
                                                    size = OrbitSpacing.iconSm,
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

    galleryRequest?.let { req ->
        PromptImageGalleryDialog(
            request = req,
            store = store,
            onDismiss = { galleryRequest = null },
        )
    }

    nativeMediaRequest?.let { req ->
        OrbitNativeMediaDialog(
            request = req,
            onDismiss = { nativeMediaRequest = null },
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
