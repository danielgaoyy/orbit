package dev.orbit.android.ui.shell

import android.os.SystemClock
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.border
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
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.sizeIn
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.material3.pulltorefresh.PullToRefreshDefaults
import androidx.compose.material3.pulltorefresh.rememberPullToRefreshState
import androidx.compose.material3.ripple
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusManager
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.SoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitScopedOutcome
import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.store.OverviewHealthTone
import dev.orbit.android.store.OverviewSafetyReducer
import dev.orbit.android.store.fetchPersonalAgentActivity
import dev.orbit.android.store.fetchPersonalAgentBriefing
import dev.orbit.android.store.isForegroundRunning
import dev.orbit.android.store.markAgentReadOnCore
import dev.orbit.android.store.runScopedCoreRpc
import dev.orbit.android.ui.composer.ComposerAction
import dev.orbit.android.ui.composer.VoiceNavigation
import dev.orbit.android.ui.theme.OrbitChromeTokens
import dev.orbit.android.ui.theme.OrbitFloatingHeaderIconButton
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitHeaderFeatherVeil
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitMotion
import dev.orbit.android.ui.theme.OrbitProviderIcon
import dev.orbit.android.ui.theme.OrbitRadius
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitSubagentAvatar
import dev.orbit.android.ui.theme.OrbitSubagentAvatarAsset
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.assignOrbitSubagentAvatars
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import uniffi.orbit_ffi_uniffi.FfiBriefingDecision
import uniffi.orbit_ffi_uniffi.FfiBriefingDecisionKind
import uniffi.orbit_ffi_uniffi.FfiBriefingHost
import uniffi.orbit_ffi_uniffi.FfiBriefingWaitItem
import uniffi.orbit_ffi_uniffi.FfiBriefingWaitKind
import uniffi.orbit_ffi_uniffi.FfiBriefingWorker
import uniffi.orbit_ffi_uniffi.FfiBriefingWorkerState
import uniffi.orbit_ffi_uniffi.FfiHostCard
import uniffi.orbit_ffi_uniffi.FfiPermissionRequestId
import uniffi.orbit_ffi_uniffi.FfiPersonalAgentActivityEntry
import uniffi.orbit_ffi_uniffi.FfiPersonalAgentBriefing
import uniffi.orbit_ffi_uniffi.GuardianRiskLevel

private const val OVERVIEW_AUTO_REFRESH_DEBOUNCE_MS = 150L
private const val BRIEFING_AUTO_REFRESH_DEBOUNCE_MS = 180L
private const val PULL_REFRESH_MIN_SETTLE_MS = 160L
private const val PULL_REFRESH_MAX_WAIT_MS = 10_000L
private const val POST_ARCHIVE_RECONCILE_DELAY_MS = 350L
private const val POST_BATCH_RECONCILE_DELAY_MS = 300L

private val HIGH_RISK_LABELS = setOf("high", "critical")
private val CompactControlRipple = ripple(bounded = true)

private class OverviewGenerationCounter {
    var current: Long = 0L
        private set

    fun next(): Long {
        current += 1L
        return current
    }
}

/**
 * Bounded, non-looping pull-to-refresh guard ensuring the indicator always settles
 * within `[minSettleMs, maxWaitMs]` and never leaks across scope changes or disposal.
 */
private class OverviewPullRefreshGuard(
    private val minSettleMs: Long = PULL_REFRESH_MIN_SETTLE_MS,
    private val maxWaitMs: Long = PULL_REFRESH_MAX_WAIT_MS,
) {
    private var epoch: Long = 0L
    private var activeScopeKey: String = ""
    private var refreshing: Boolean = false
    private var disposed: Boolean = false

    fun onScopeChanged(nextScopeKey: String, onRefreshingChanged: (Boolean) -> Unit) {
        val clean = nextScopeKey.trim()
        if (clean == activeScopeKey && !refreshing) return
        activeScopeKey = clean
        epoch += 1L
        if (refreshing) {
            refreshing = false
            onRefreshingChanged(false)
        }
    }

    fun dispose(onRefreshingChanged: (Boolean) -> Unit) {
        disposed = true
        epoch += 1L
        if (refreshing) {
            refreshing = false
            onRefreshingChanged(false)
        }
    }

    fun trigger(
        coroutineScope: CoroutineScope,
        scopeKey: String,
        onRefreshingChanged: (Boolean) -> Unit,
        work: suspend () -> Unit,
    ) {
        if (disposed) return
        val clean = scopeKey.trim()
        if (refreshing && activeScopeKey == clean) return
        epoch += 1L
        val myEpoch = epoch
        activeScopeKey = clean
        refreshing = true
        onRefreshingChanged(true)

        coroutineScope.launch {
            val startedMs = SystemClock.elapsedRealtime()
            try {
                withTimeoutOrNull(maxWaitMs) {
                    work()
                }
            } catch (ce: CancellationException) {
                throw ce
            } catch (_: Throwable) {
                // Bounded settle always clears the refresh indicator even if an RPC fails.
            } finally {
                val elapsed = SystemClock.elapsedRealtime() - startedMs
                val remaining = minSettleMs - elapsed
                if (remaining > 0L && !disposed && epoch == myEpoch) {
                    delay(remaining)
                }
                if (!disposed && epoch == myEpoch) {
                    refreshing = false
                    onRefreshingChanged(false)
                }
            }
        }
    }
}

private fun compactElapsedFromMs(epochMs: Long): String {
    if (epochMs <= 0L) return ""
    val deltaSecs = ((System.currentTimeMillis() - epochMs) / 1000L).coerceAtLeast(0L)
    return when {
        deltaSecs < 60L -> "now"
        deltaSecs < 3_600L -> "${deltaSecs / 60L}m"
        deltaSecs < 86_400L -> "${deltaSecs / 3_600L}h"
        deltaSecs < 604_800L -> "${deltaSecs / 86_400L}d"
        else -> "${deltaSecs / 604_800L}w"
    }
}

private fun buildCompactHostLabelMap(
    uiHosts: List<FfiHostCard>,
    briefingHosts: List<FfiBriefingHost> = emptyList(),
): Map<String, String> {
    if (uiHosts.isEmpty() && briefingHosts.isEmpty()) return emptyMap()
    val uiHostIds = uiHosts.mapTo(HashSet(uiHosts.size)) { it.hostId }
    val extraBriefing = briefingHosts.filter { it.hostId !in uiHostIds }
    if (extraBriefing.isEmpty()) {
        return uiHosts.associate { host ->
            host.hostId to formatCompactHostCardLabel(host, uiHosts)
        }
    }
    val inputs = buildList(uiHosts.size + extraBriefing.size) {
        uiHosts.forEach { host ->
            val primaryEndpoint = host.customDirectEndpoint
                ?.trim()
                ?.takeIf { it.isNotEmpty() }
                ?: host.directEndpoints.firstOrNull { ep ->
                    val trimmed = ep.trim()
                    if (trimmed.isEmpty()) return@firstOrNull false
                    val lower = trimmed.lowercase()
                    !lower.contains("198.18.") && !lower.contains("198.19.") && !lower.contains("169.254.")
                }?.trim()
                ?: host.directEndpoints.firstOrNull { it.isNotBlank() }?.trim()
                ?: host.relayUrl?.trim()?.takeIf { it.isNotEmpty() }
            add(
                OrbitHostLabelInput(
                    hostId = host.hostId,
                    displayName = host.displayName,
                    hostname = host.hostname,
                    fallbackEndpoint = primaryEndpoint,
                ),
            )
        }
        extraBriefing.forEach { bh ->
            add(
                OrbitHostLabelInput(
                    hostId = bh.hostId,
                    displayName = bh.name,
                ),
            )
        }
    }
    return resolveDisambiguatedHostLabels(inputs)
}

private fun resolveCompactHostLabel(
    hostId: String,
    rawName: String,
    labelMap: Map<String, String>,
): String = labelMap[hostId]?.takeIf { it.isNotBlank() } ?: formatCompactHostLabel(rawName)

private fun FfiBriefingDecision.stableKey(): String =
    key.ifBlank { "${hostId}::${agentId}::${requestId.orEmpty()}::${kind}" }

private fun FfiBriefingWaitItem.stableKey(): String =
    key.ifBlank { "${hostId}::${agentId}::${kind}::${title}" }

private fun FfiPersonalAgentActivityEntry.stableKey(): String =
    "${seq}::${timestampMs}"

private fun Modifier.dismissKeyboardOnUnconsumedTap(
    focusManager: FocusManager,
    keyboardController: SoftwareKeyboardController?,
): Modifier = pointerInput(focusManager, keyboardController) {
    awaitEachGesture {
        val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Final)
        if (down.isConsumed) return@awaitEachGesture
        val up = waitForUpOrCancellation(pass = PointerEventPass.Final)
        if (up != null && !up.isConsumed) {
            focusManager.clearFocus()
            keyboardController?.hide()
        }
    }
}

@Composable
private fun guardianRiskLabel(level: GuardianRiskLevel): String = when (level) {
    GuardianRiskLevel.LOW -> stringResource(R.string.w2_settings_risk_low)
    GuardianRiskLevel.MEDIUM -> stringResource(R.string.w2_settings_risk_medium)
    GuardianRiskLevel.HIGH -> stringResource(R.string.model_picker_effort_high)
    GuardianRiskLevel.CRITICAL -> "Critical"
}

@Composable
private fun briefingWorkerStateLabel(state: FfiBriefingWorkerState): String = when (state) {
    FfiBriefingWorkerState.RUNNING -> stringResource(R.string.wave1_shell_scripts_running)
    FfiBriefingWorkerState.AWAITING -> stringResource(R.string.wave1_shell_sidebar_status_approval)
    FfiBriefingWorkerState.ERROR -> stringResource(R.string.wave1_shell_sidebar_status_error)
    FfiBriefingWorkerState.DONE -> stringResource(R.string.w2_auto_status_completed)
    FfiBriefingWorkerState.IDLE -> stringResource(R.string.subagent_status_idle)
}

@Composable
private fun briefingActorDisplayLabel(actor: String): String = when (actor.trim().lowercase()) {
    "personal_agent" -> stringResource(R.string.header_personal_agent)
    "guardian_tier1" -> "Guardian"
    else -> "Rule"
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun OverviewScreen(
    ui: OrbitUiState,
    store: OrbitAndroidStore,
    onSidebar: () -> Unit,
    onSearch: () -> Unit,
    onSettings: () -> Unit,
    onPair: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val type = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val scope = rememberCoroutineScope()
    val density = LocalDensity.current
    val focusManager = LocalFocusManager.current
    val keyboardController = LocalSoftwareKeyboardController.current
    val listState = rememberLazyListState()
    val pullRefreshState = rememberPullToRefreshState()
    val refreshGuard = remember { OverviewPullRefreshGuard() }
    val generationCounter = remember { OverviewGenerationCounter() }

    var briefing by remember { mutableStateOf<FfiPersonalAgentBriefing?>(null) }
    var hasLoadedBriefing by remember { mutableStateOf(false) }
    var isRefreshing by remember { mutableStateOf(false) }
    var isBatchApproving by remember { mutableStateOf(false) }
    var headerHeightPx by remember { mutableIntStateOf(0) }

    val headerClearanceDp = if (headerHeightPx > 0) {
        with(density) { headerHeightPx.toDp() }
    } else {
        OrbitChromeTokens.TopBarTotalHeight
    }
    val showHeaderDivider by remember { derivedStateOf { listState.canScrollBackward } }
    val showComposerDivider by remember { derivedStateOf { listState.canScrollForward } }
    val headerDividerAlpha by animateFloatAsState(
        targetValue = if (showHeaderDivider) 1f else 0f,
        animationSpec = OrbitMotion.uiSpecCurrent(),
        label = "overviewHeaderDividerAlpha",
    )

    val hostIds = remember(ui.hosts) { ui.hosts.map { it.hostId } }
    val hostRefreshKey = remember(ui.hosts) {
        ui.hosts.map { host ->
            Triple(host.hostId, host.connectionState, host.agentCount to host.pendingApprovalCount)
        }
    }
    val hostLabelById = remember(ui.hosts) { buildCompactHostLabelMap(ui.hosts) }
    val isMultiHost = ui.hosts.size > 1

    val pending = remember(ui.overviewPendingDecisions) {
        ui.overviewPendingDecisions.distinctBy {
            "${it.hostId}::${it.agentId}::${it.permission.requestId}"
        }
    }
    val safePending = remember(pending) { pending.filter { it.isSafeLowRisk } }
    val partitionedSessions = remember(ui.fleetSessions) {
        ui.fleetSessions
            .distinctBy { (hostId, agent) -> "$hostId::${agent.agentId}" }
            .partition { it.second.isForegroundRunning() }
    }
    val activeSessions = partitionedSessions.first
    val recentSessions = partitionedSessions.second

    val summary = remember(ui.hosts, activeSessions.size, pending.size) {
        OverviewSafetyReducer.summarizeFleet(
            ui.hosts,
            activeSessions.size,
            pending.size,
        )
    }
    val primaryRouterHostId = remember(ui.routerHosts) {
        ui.routerHosts.firstOrNull { it.activeRouterAgentId != null && it.online }?.hostId
            ?: ui.routerHosts.firstOrNull { it.routerEnabled && it.online }?.hostId
    }
    val avatarAssignments = remember(pending, activeSessions, recentSessions) {
        val seeds = LinkedHashSet<String>()
        pending.forEach { seeds.add(it.agentId) }
        activeSessions.forEach { (_, agent) -> seeds.add(agent.agentId) }
        recentSessions.forEach { (_, agent) -> seeds.add(agent.agentId) }
        assignOrbitSubagentAvatars(seeds.toList())
    }
    val refreshScopeKey = remember(hostIds, primaryRouterHostId) {
        "${hostIds.joinToString(",")}|${primaryRouterHostId.orEmpty()}"
    }

    suspend fun loadOverviewBriefing(routerHostId: String?) {
        val gen = generationCounter.next()
        try {
            val fetched = store.fetchPersonalAgentBriefing(routerHostId)
            if (generationCounter.current == gen) {
                briefing = fetched
            }
        } catch (ce: CancellationException) {
            throw ce
        } catch (_: Throwable) {
            // Preserve the last known briefing snapshot on transient RPC failure.
        } finally {
            if (generationCounter.current == gen) {
                hasLoadedBriefing = true
            }
        }
    }

    LaunchedEffect(refreshScopeKey) {
        refreshGuard.onScopeChanged(refreshScopeKey) { isRefreshing = it }
    }
    DisposableEffect(refreshGuard) {
        onDispose { refreshGuard.dispose { isRefreshing = it } }
    }

    LaunchedEffect(hostRefreshKey, ui.totalPendingApprovals, primaryRouterHostId) {
        if (hasLoadedBriefing) {
            delay(OVERVIEW_AUTO_REFRESH_DEBOUNCE_MS)
        }
        store.refreshOverviewPendingDecisions()
        loadOverviewBriefing(primaryRouterHostId)
    }
    LaunchedEffect(hostIds) {
        store.refreshRouterAndMesh()
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(colors.canvas)
            .statusBarsPadding()
            .navigationBarsPadding()
            .imePadding(),
    ) {
        Box(
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth(),
        ) {
            PullToRefreshBox(
                isRefreshing = isRefreshing,
                onRefresh = {
                    haptics.perform(OrbitHapticTier.SELECTION)
                    refreshGuard.trigger(
                        coroutineScope = scope,
                        scopeKey = refreshScopeKey,
                        onRefreshingChanged = { isRefreshing = it },
                    ) {
                        store.reloadFleet()
                        store.refreshRouterAndMesh()
                        store.refreshOverviewPendingDecisions()
                        loadOverviewBriefing(primaryRouterHostId)
                    }
                },
                state = pullRefreshState,
                modifier = Modifier.fillMaxSize(),
                indicator = {
                    PullToRefreshDefaults.Indicator(
                        state = pullRefreshState,
                        isRefreshing = isRefreshing,
                        containerColor = colors.elevated,
                        color = colors.primary,
                        modifier = Modifier
                            .align(Alignment.TopCenter)
                            .padding(top = headerClearanceDp),
                    )
                },
            ) {
                LazyColumn(
                    state = listState,
                    modifier = Modifier
                        .fillMaxSize()
                        .dismissKeyboardOnUnconsumedTap(focusManager, keyboardController),
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                    contentPadding = PaddingValues(
                        start = OrbitSpacing.lg,
                        end = OrbitSpacing.lg,
                        top = headerClearanceDp + OrbitSpacing.sm,
                        bottom = OrbitSpacing.md,
                    ),
                ) {
                    val lastError = ui.lastError?.takeIf { it.isNotBlank() }
                    if (lastError != null) {
                        item(key = "overview_error", contentType = "error") {
                            Box(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(RoundedCornerShape(OrbitRadius.md))
                                    .background(colors.dangerBg)
                                    .border(
                                        OrbitSpacing.hairline,
                                        colors.dangerRemoved.copy(alpha = 0.28f),
                                        RoundedCornerShape(OrbitRadius.md),
                                    )
                                    .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                            ) {
                                Text(
                                    text = lastError,
                                    color = colors.dangerRemoved,
                                    style = type.meta,
                                )
                            }
                        }
                    }

                    item(key = "overview_status", contentType = "status") {
                        Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs)) {
                            Text(
                                text = when {
                                    ui.hosts.isEmpty() -> stringResource(R.string.overview_status_empty)
                                    summary.tone == OverviewHealthTone.ATTENTION ->
                                        stringResource(
                                            R.string.overview_status_attention,
                                            pending.size,
                                            stringResource(
                                                if (pending.size == 1) R.string.overview_decision_singular
                                                else R.string.overview_decision_plural,
                                            ),
                                        )
                                    summary.tone == OverviewHealthTone.OFFLINE ->
                                        stringResource(R.string.overview_status_offline)
                                    summary.tone == OverviewHealthTone.ACTIVE ->
                                        stringResource(
                                            R.string.overview_status_working,
                                            summary.runningAgentCount,
                                            stringResource(
                                                if (summary.runningAgentCount == 1)
                                                    R.string.overview_agent_singular
                                                else R.string.overview_agent_plural,
                                            ),
                                            summary.onlineHostCount,
                                        )
                                    else ->
                                        stringResource(
                                            R.string.overview_status_calm,
                                            summary.onlineHostCount,
                                            stringResource(
                                                if (summary.onlineHostCount == 1)
                                                    R.string.overview_host_singular
                                                else R.string.overview_host_plural,
                                            ),
                                        )
                                },
                                style = type.body.copy(fontFeatureSettings = "tnum"),
                                color = colors.fgSecondary,
                            )
                            if (ui.hosts.isEmpty()) {
                                TextButton(onClick = onPair) {
                                    Text(
                                        text = stringResource(R.string.nav_pair_host),
                                        style = type.subheadSemiBold,
                                        color = colors.primary,
                                    )
                                }
                            }
                            if (summary.tone == OverviewHealthTone.OFFLINE) {
                                TextButton(
                                    onClick = {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        ui.hosts.forEach { store.reconnectHost(it.hostId) }
                                    },
                                ) {
                                    Text(
                                        text = stringResource(R.string.overview_reconnect),
                                        style = type.subheadSemiBold,
                                        color = colors.primary,
                                    )
                                }
                            }
                        }
                    }

                    val since = briefing?.sinceLastVisit
                    if (since != null && (since.completed > 0u || since.autoHandled > 0u)) {
                        item(key = "since_last_visit", contentType = "banner") {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(RoundedCornerShape(10.dp))
                                    .background(colors.surfaceRecessed)
                                    .border(
                                        OrbitSpacing.hairline,
                                        colors.hairline,
                                        RoundedCornerShape(10.dp),
                                    )
                                    .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                            ) {
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.Sparkles,
                                    contentDescription = null,
                                    tint = colors.fgSecondary,
                                    size = 14.dp,
                                )
                                Text(
                                    text = stringResource(
                                        R.string.wave1_shell_briefing_while_away,
                                        since.completed.toInt(),
                                        since.autoHandled.toInt(),
                                    ),
                                    style = type.metaMedium.copy(fontFeatureSettings = "tnum"),
                                    color = colors.fgPrimary,
                                )
                            }
                        }
                    }

                    if (pending.isNotEmpty()) {
                        item(key = "hdr_needs_decision", contentType = "header") {
                            Text(
                                text = stringResource(R.string.overview_needs_decision),
                                style = type.title,
                                color = colors.fgPrimary,
                                modifier = Modifier
                                    .padding(top = OrbitSpacing.sm, bottom = OrbitSpacing.xs)
                                    .semantics { heading() },
                            )
                        }
                        items(
                            items = pending,
                            key = { "ov_dec_${it.hostId}::${it.agentId}::${it.permission.requestId}" },
                            contentType = { "decision" },
                        ) { row ->
                            val badgeText = when {
                                row.isPlanApproval -> stringResource(R.string.plan_review_title)
                                row.isSafeLowRisk -> stringResource(R.string.overview_risk_safe)
                                row.riskLevel != null -> stringResource(
                                    R.string.overview_risk_level,
                                    guardianRiskLabel(row.riskLevel),
                                )
                                else -> null
                            }
                            val badgeColor = when {
                                row.isPlanApproval -> colors.primary
                                row.isSafeLowRisk -> colors.directAdded
                                row.riskLevel == GuardianRiskLevel.HIGH ||
                                    row.riskLevel == GuardianRiskLevel.CRITICAL -> colors.dangerRemoved
                                row.riskLevel == GuardianRiskLevel.MEDIUM -> colors.warning
                                else -> colors.fgSecondary
                            }
                            val commandPreview = row.permission.commandOrPath
                                .trim()
                                .takeIf { it.isNotEmpty() && it != row.permission.title.trim() }
                            val compactHost = if (isMultiHost) {
                                resolveCompactHostLabel(row.hostId, row.hostName, hostLabelById)
                            } else {
                                null
                            }
                            OverviewRow(
                                title = row.permission.title,
                                detail = row.agentTitle,
                                badge = badgeText,
                                badgeColor = badgeColor,
                                codePreview = commandPreview,
                                avatarSeed = row.agentId,
                                avatarAsset = avatarAssignments[row.agentId],
                                avatarStatusColor = colors.warning,
                                hostLabel = compactHost,
                            ) {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                store.markAgentReadOnCore(row.hostId, row.agentId)
                                store.selectHostAndAgent(row.hostId, row.agentId)
                            }
                        }
                        if (safePending.isNotEmpty()) {
                            item(key = "ov_batch_approve_safe", contentType = "batch_approve") {
                                Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                    TextButton(
                                        enabled = !isBatchApproving,
                                        onClick = {
                                            if (isBatchApproving) return@TextButton
                                            isBatchApproving = true
                                            haptics.perform(OrbitHapticTier.SUCCESS)
                                            val grouped = safePending.groupBy { it.hostId }
                                            grouped.forEach { (host, rows) ->
                                                store.resolvePermissionsBatchSafe(
                                                    host,
                                                    rows.map { it.agentId to it.permission },
                                                )
                                            }
                                            scope.launch {
                                                try {
                                                    delay(POST_BATCH_RECONCILE_DELAY_MS)
                                                    store.refreshOverviewPendingDecisions()
                                                    loadOverviewBriefing(primaryRouterHostId)
                                                } finally {
                                                    isBatchApproving = false
                                                }
                                            }
                                        },
                                    ) {
                                        if (isBatchApproving) {
                                            CircularProgressIndicator(
                                                modifier = Modifier.size(14.dp),
                                                strokeWidth = 1.75.dp,
                                                color = colors.primary,
                                            )
                                            Spacer(Modifier.width(OrbitSpacing.sm))
                                        }
                                        Text(
                                            text = stringResource(
                                                R.string.overview_batch_approve_safe,
                                                safePending.size,
                                            ),
                                            style = type.subheadSemiBold.copy(fontFeatureSettings = "tnum"),
                                            color = if (isBatchApproving) colors.fgTertiary else colors.primary,
                                        )
                                    }
                                    Text(
                                        text = stringResource(R.string.overview_batch_approve_hint),
                                        style = type.meta,
                                        color = colors.fgSecondary,
                                        modifier = Modifier.padding(horizontal = OrbitSpacing.xs),
                                    )
                                }
                            }
                        }
                    }

                    if (activeSessions.isNotEmpty()) {
                        item(key = "hdr_active_sessions", contentType = "header") {
                            Text(
                                text = stringResource(R.string.overview_active_sessions),
                                style = type.metaMedium,
                                color = colors.fgTertiary,
                                modifier = Modifier
                                    .padding(top = OrbitSpacing.sm, bottom = OrbitSpacing.xs)
                                    .semantics { heading() },
                            )
                        }
                        items(
                            items = activeSessions,
                            key = { (host, agent) -> "ov_active_${host}::${agent.agentId}" },
                            contentType = { "session" },
                        ) { (host, agent) ->
                            val statusDot = when {
                                agent.isAwaitingPermission -> colors.warning
                                agent.isForegroundRunning() -> colors.directAdded
                                else -> null
                            }
                            OverviewRow(
                                title = agent.title.ifBlank { agent.providerLabel },
                                detail = agent.statusLabel,
                                avatarSeed = agent.agentId,
                                avatarAsset = avatarAssignments[agent.agentId],
                                avatarStatusColor = statusDot,
                                hostLabel = if (isMultiHost) hostLabelById[host] else null,
                            ) {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                store.markAgentReadOnCore(host, agent.agentId)
                                store.selectHostAndAgent(host, agent.agentId)
                            }
                        }
                    }

                    if (recentSessions.isNotEmpty()) {
                        item(key = "hdr_recent_sessions", contentType = "header") {
                            Text(
                                text = stringResource(R.string.recent_sessions),
                                style = type.metaMedium,
                                color = colors.fgTertiary,
                                modifier = Modifier
                                    .padding(top = OrbitSpacing.sm, bottom = OrbitSpacing.xs)
                                    .semantics { heading() },
                            )
                        }
                        items(
                            items = recentSessions,
                            key = { (host, agent) -> "ov_recent_${host}::${agent.agentId}" },
                            contentType = { "session" },
                        ) { (host, agent) ->
                            val statusDot = when {
                                agent.isAwaitingPermission -> colors.warning
                                agent.isForegroundRunning() -> colors.directAdded
                                else -> null
                            }
                            OverviewRow(
                                title = agent.title.ifBlank { agent.providerLabel },
                                detail = agent.statusLabel,
                                avatarSeed = agent.agentId,
                                avatarAsset = avatarAssignments[agent.agentId],
                                avatarStatusColor = statusDot,
                                hostLabel = if (isMultiHost) hostLabelById[host] else null,
                            ) {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                store.markAgentReadOnCore(host, agent.agentId)
                                store.selectHostAndAgent(host, agent.agentId)
                            }
                        }
                    }

                    if (ui.hosts.isNotEmpty() &&
                        pending.isEmpty() &&
                        activeSessions.isEmpty() &&
                        recentSessions.isEmpty()
                    ) {
                        if (!hasLoadedBriefing) {
                            item(key = "ov_loading", contentType = "loading") {
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .padding(vertical = OrbitSpacing.xl),
                                    horizontalArrangement = Arrangement.spacedBy(
                                        OrbitSpacing.sm,
                                        Alignment.CenterHorizontally,
                                    ),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    CircularProgressIndicator(
                                        modifier = Modifier.size(16.dp),
                                        strokeWidth = 1.75.dp,
                                        color = colors.fgTertiary,
                                    )
                                    Text(
                                        text = stringResource(R.string.w2_settings_loading),
                                        style = type.subhead,
                                        color = colors.fgTertiary,
                                    )
                                }
                            }
                        } else {
                            item(key = "ov_empty", contentType = "empty") {
                                Column(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .padding(vertical = OrbitSpacing.xl),
                                    horizontalAlignment = Alignment.CenterHorizontally,
                                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.CheckCheck,
                                        contentDescription = null,
                                        tint = colors.fgTertiary,
                                        size = 22.dp,
                                    )
                                    Text(
                                        text = stringResource(R.string.overview_no_active_sessions),
                                        style = type.subhead,
                                        color = colors.fgTertiary,
                                    )
                                }
                            }
                        }
                    }
                }
            }

            // Floating M3 tonal header overlay aligned with OrbitChromeTokens (0dp parity with sidebar)
            OrbitHeaderFeatherVeil(
                height = headerClearanceDp + 14.dp,
                modifier = Modifier.align(Alignment.TopCenter),
            )
            Column(
                modifier = Modifier
                    .align(Alignment.TopCenter)
                    .fillMaxWidth()
                    .onSizeChanged { headerHeightPx = it.height },
            ) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = OrbitChromeTokens.TopBarTotalHeight)
                        .padding(
                            horizontal = OrbitSpacing.sm,
                            vertical = OrbitChromeTokens.TopBarVerticalPadding,
                        ),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                ) {
                    OrbitFloatingHeaderIconButton(
                        onClick = {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            onSidebar()
                        },
                        contentDescription = stringResource(R.string.nav_open_drawer),
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.PanelLeft,
                            contentDescription = null,
                            tint = colors.fgPrimary,
                            size = OrbitSpacing.iconMd,
                        )
                    }
                    Row(
                        modifier = Modifier
                            .weight(1f)
                            .padding(horizontal = OrbitSpacing.xs),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.Bot,
                            contentDescription = null,
                            tint = colors.fgPrimary,
                            size = OrbitSpacing.iconMd,
                        )
                        Text(
                            text = stringResource(R.string.overview_title),
                            style = type.title,
                            color = colors.fgPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier
                                .weight(1f)
                                .semantics { heading() },
                        )
                    }
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        OrbitFloatingHeaderIconButton(
                            onClick = {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                onSearch()
                            },
                            contentDescription = stringResource(R.string.nav_global_search),
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.Search,
                                contentDescription = null,
                                tint = colors.fgPrimary,
                                size = OrbitSpacing.iconMd,
                            )
                        }
                        OrbitFloatingHeaderIconButton(
                            onClick = {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                onSettings()
                            },
                            contentDescription = stringResource(R.string.nav_settings),
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.Settings,
                                contentDescription = null,
                                tint = colors.fgPrimary,
                                size = OrbitSpacing.iconMd,
                            )
                        }
                    }
                }
                HorizontalDivider(
                    thickness = OrbitSpacing.hairline,
                    color = colors.hairline,
                    modifier = Modifier.graphicsLayer { alpha = headerDividerAlpha },
                )
            }
        }

        if (ui.hosts.isNotEmpty()) {
            OverviewComposerBar(
                showTopDivider = showComposerDivider,
                onSend = { prompt, onSent -> store.sendPersonalAgentPrompt(prompt, onSent) },
                onSearch = onSearch,
            )
        }
    }
}

/**
 * Isolated bottom composer bar so typing `draft` never recomposes [OverviewScreen]'s list.
 */
@Composable
private fun OverviewComposerBar(
    showTopDivider: Boolean,
    onSend: (prompt: String, onSent: () -> Unit) -> Unit,
    onSearch: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val type = OrbitTheme.typography
    val focusManager = LocalFocusManager.current
    val keyboardController = LocalSoftwareKeyboardController.current
    var draft by rememberSaveable { mutableStateOf("") }
    var listening by remember { mutableStateOf(false) }

    val topDividerAlpha by animateFloatAsState(
        targetValue = if (showTopDivider) 1f else 0f,
        animationSpec = OrbitMotion.uiSpecCurrent(),
        label = "overviewComposerDividerAlpha",
    )

    fun submitDraft() {
        val sent = draft
        if (sent.isBlank()) return
        focusManager.clearFocus()
        keyboardController?.hide()
        onSend(sent) {
            if (draft == sent) draft = ""
        }
    }

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .background(colors.canvas),
    ) {
        HorizontalDivider(
            thickness = OrbitSpacing.hairline,
            color = colors.hairline,
            modifier = Modifier.graphicsLayer { alpha = topDividerAlpha },
        )
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.sm),
            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
        ) {
            if (listening) {
                Text(
                    text = stringResource(R.string.composer_voice_listening),
                    style = type.meta,
                    color = colors.fgSecondary,
                )
            }
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                OutlinedTextField(
                    value = draft,
                    onValueChange = { draft = it },
                    modifier = Modifier.weight(1f),
                    maxLines = 4,
                    textStyle = type.body.copy(color = colors.fgPrimary),
                    shape = RoundedCornerShape(OrbitRadius.composer),
                    colors = OutlinedTextFieldDefaults.colors(
                        focusedBorderColor = colors.borderStrong,
                        unfocusedBorderColor = colors.borderDefault,
                        focusedContainerColor = colors.elevated,
                        unfocusedContainerColor = colors.elevated,
                        cursorColor = colors.primary,
                        focusedTextColor = colors.fgPrimary,
                        unfocusedTextColor = colors.fgPrimary,
                        focusedPlaceholderColor = colors.fgTertiary,
                        unfocusedPlaceholderColor = colors.fgTertiary,
                    ),
                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
                    keyboardActions = KeyboardActions(onSend = { submitDraft() }),
                    placeholder = {
                        Text(
                            text = stringResource(R.string.overview_composer_placeholder),
                            style = type.body,
                            color = colors.fgTertiary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    },
                )
                ComposerAction(
                    hasDraft = draft.isNotBlank(),
                    running = false,
                    enabled = true,
                    onDictated = {
                        draft = listOf(draft, it).filter(String::isNotBlank).joinToString(" ")
                    },
                    onListening = { listening = it },
                    onSubmit = { submitDraft() },
                    onInterrupt = {},
                    onNavigate = { if (it == VoiceNavigation.SEARCH) onSearch() },
                )
            }
        }
    }
}

/**
 * Persistent `304.dp` trailing Personal Agent Briefing Rail for wide screens (`>= 1024.dp`) (`H-07`, `H-08`),
 * also reusable inside a `ModalBottomSheet` with [embeddedInSheet] `= true`.
 * Backed directly by `store.fetchPersonalAgentBriefing()` with deterministic `OrbitSubagentAvatar` assignments.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun PersonalAgentBriefingRail(
    ui: OrbitUiState,
    store: OrbitAndroidStore,
    onClose: () -> Unit,
    modifier: Modifier = Modifier,
    embeddedInSheet: Boolean = false,
    showLeadingDivider: Boolean = !embeddedInSheet,
    applySystemBarInsets: Boolean = !embeddedInSheet,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val scope = rememberCoroutineScope()
    val density = LocalDensity.current
    val listState = rememberLazyListState()
    val pullRefreshState = rememberPullToRefreshState()
    val refreshGuard = remember { OverviewPullRefreshGuard() }
    val generationCounter = remember { OverviewGenerationCounter() }

    var briefing by remember { mutableStateOf<FfiPersonalAgentBriefing?>(null) }
    var activityEntries by remember { mutableStateOf<List<FfiPersonalAgentActivityEntry>>(emptyList()) }
    var hasLoadedBriefing by remember { mutableStateOf(false) }
    var isRefreshing by remember { mutableStateOf(false) }
    var briefingLoadError by remember { mutableStateOf<String?>(null) }
    var activityLoadError by remember { mutableStateOf<String?>(null) }
    var resolvingDecisions by remember { mutableStateOf<Map<String, String>>(emptyMap()) }
    var awayDismissed by rememberSaveable { mutableStateOf(false) }
    var collapsedNeedsYou by rememberSaveable { mutableStateOf(false) }
    var collapsedInProgress by rememberSaveable { mutableStateOf(false) }
    var collapsedWaiting by rememberSaveable { mutableStateOf(false) }
    var collapsedCompleted by rememberSaveable { mutableStateOf(false) }
    var collapsedHandled by rememberSaveable { mutableStateOf(false) }
    var collapsedHosts by rememberSaveable { mutableStateOf(false) }
    var showAllInProgress by rememberSaveable { mutableStateOf(false) }
    var showAllCompleted by rememberSaveable { mutableStateOf(false) }
    var showAllActivity by rememberSaveable { mutableStateOf(false) }
    var expandedActivityKeys by remember { mutableStateOf<Set<String>>(emptySet()) }
    var confirmBatchApprove by remember { mutableStateOf(false) }
    var isBatchApproving by remember { mutableStateOf(false) }
    var isArchivingDone by remember { mutableStateOf(false) }
    var headerHeightPx by remember { mutableIntStateOf(0) }

    val headerClearanceDp = if (headerHeightPx > 0) {
        with(density) { headerHeightPx.toDp() }
    } else {
        OrbitChromeTokens.TopBarTotalHeight
    }
    val showHeaderDivider by remember { derivedStateOf { listState.canScrollBackward } }
    val headerDividerAlpha by animateFloatAsState(
        targetValue = if (showHeaderDivider) 1f else 0f,
        animationSpec = OrbitMotion.uiSpecCurrent(),
        label = "briefingHeaderDividerAlpha",
    )

    val primaryRouterHostId = remember(ui.routerHosts, ui.selectedHostId) {
        ui.routerHosts.firstOrNull { it.activeRouterAgentId != null && it.online }?.hostId
            ?: ui.routerHosts.firstOrNull { it.routerEnabled && it.online }?.hostId
            ?: ui.selectedHostId
    }
    val hostRefreshKey = remember(ui.hosts) {
        ui.hosts.map { host ->
            Triple(host.hostId, host.connectionState, host.agentCount to host.pendingApprovalCount)
        }
    }
    val refreshScopeKey = remember(ui.selectedHostId, primaryRouterHostId, ui.hosts.size) {
        "${ui.selectedHostId.orEmpty()}|${primaryRouterHostId.orEmpty()}|${ui.hosts.size}"
    }

    suspend fun loadBriefingAndActivity(showErrorOnFailure: Boolean) {
        val gen = generationCounter.next()
        val routerHost = primaryRouterHostId
        val selectedHost = ui.selectedHostId
        val fetched = try {
            val result = store.fetchPersonalAgentBriefing(routerHost)
            if (generationCounter.current == gen) {
                briefing = result
                briefingLoadError = null
                hasLoadedBriefing = true
            }
            result
        } catch (ce: CancellationException) {
            throw ce
        } catch (t: Throwable) {
            if (generationCounter.current == gen) {
                val errMsg = t.message?.takeIf { it.isNotBlank() } ?: "Failed to load briefing"
                if (briefing == null) {
                    briefingLoadError = errMsg
                } else if (showErrorOnFailure) {
                    store.showToast(errMsg)
                }
                hasLoadedBriefing = true
            }
            return
        }

        if (generationCounter.current != gen) return
        val activityHost = fetched?.personalAgent?.hostId?.takeIf { it.isNotBlank() }
            ?: routerHost
            ?: selectedHost
        if (!activityHost.isNullOrBlank()) {
            when (val outcome = store.fetchPersonalAgentActivity(hostId = activityHost, limit = 30u)) {
                is OrbitScopedOutcome.Success -> {
                    if (generationCounter.current == gen) {
                        activityEntries = outcome.value
                        activityLoadError = null
                    }
                }
                is OrbitScopedOutcome.Failure -> {
                    if (generationCounter.current == gen) {
                        activityLoadError = outcome.message
                    }
                }
                OrbitScopedOutcome.Stale -> Unit
            }
        } else if (generationCounter.current == gen) {
            activityEntries = emptyList()
            activityLoadError = null
        }
    }

    fun triggerManualRefresh() {
        haptics.perform(OrbitHapticTier.SELECTION)
        refreshGuard.trigger(
            coroutineScope = scope,
            scopeKey = refreshScopeKey,
            onRefreshingChanged = { isRefreshing = it },
        ) {
            store.reloadFleet()
            store.refreshRouterAndMesh()
            store.refreshOverviewPendingDecisions()
            loadBriefingAndActivity(showErrorOnFailure = true)
        }
    }

    fun resolveSingleDecision(decision: FfiBriefingDecision, action: String) {
        val decisionKey = decision.stableKey()
        if (decisionKey in resolvingDecisions) return
        val reqId = decision.requestId?.takeIf { it.isNotBlank() } ?: return
        resolvingDecisions = resolvingDecisions + (decisionKey to action)
        scope.launch {
            try {
                val outcome = store.runScopedCoreRpc(
                    hostId = decision.hostId,
                    fallbackError = "Failed to resolve approval",
                ) { activeCore, resolvedHostId ->
                    activeCore.resolvePermission(resolvedHostId, decision.agentId, reqId, action)
                }
                when (outcome) {
                    is OrbitScopedOutcome.Success -> {
                        haptics.perform(
                            if (action == "allow") OrbitHapticTier.SUCCESS else OrbitHapticTier.WARNING,
                        )
                        store.reloadFleet()
                        store.refreshSelectedHost()
                        store.refreshOverviewPendingDecisions()
                        loadBriefingAndActivity(showErrorOnFailure = false)
                    }
                    is OrbitScopedOutcome.Failure -> {
                        store.showToast(outcome.message)
                    }
                    OrbitScopedOutcome.Stale -> Unit
                }
            } finally {
                resolvingDecisions = resolvingDecisions - decisionKey
            }
        }
    }

    LaunchedEffect(refreshScopeKey) {
        refreshGuard.onScopeChanged(refreshScopeKey) { isRefreshing = it }
    }
    DisposableEffect(refreshGuard) {
        onDispose { refreshGuard.dispose { isRefreshing = it } }
    }

    LaunchedEffect(
        ui.selectedHostId,
        hostRefreshKey,
        ui.hostDetail?.revision,
        ui.totalPendingApprovals,
        primaryRouterHostId,
    ) {
        if (hasLoadedBriefing) {
            delay(BRIEFING_AUTO_REFRESH_DEBOUNCE_MS)
        }
        loadBriefingAndActivity(showErrorOnFailure = false)
    }

    val needsYou = remember(briefing) {
        briefing?.needsYou.orEmpty().distinctBy { it.stableKey() }
    }
    val batchEligibleItems = remember(needsYou) {
        needsYou.filter { item ->
            item.batchEligible &&
                !item.humanOnly &&
                item.kind == FfiBriefingDecisionKind.PERMISSION &&
                !item.requestId.isNullOrBlank()
        }
    }
    val allWorkers = remember(briefing) {
        val out = mutableListOf<FfiBriefingWorker>()
        val seen = HashSet<String>()
        fun addWorker(w: FfiBriefingWorker) {
            val k = "${w.hostId}::${w.agentId}"
            if (seen.add(k)) out.add(w)
        }
        briefing?.missions?.forEach { m ->
            addWorker(m.root)
            m.workers.forEach { addWorker(it) }
        }
        briefing?.otherActive?.forEach { addWorker(it) }
        out
    }
    // Never silently drop AWAITING or ERROR workers (`H-07` parity with iOS & HarmonyOS).
    val inProgressWorkers = remember(allWorkers) {
        allWorkers.filter {
            it.state == FfiBriefingWorkerState.RUNNING ||
                it.state == FfiBriefingWorkerState.AWAITING
        }
    }
    val completedWorkers = remember(allWorkers) {
        allWorkers.filter {
            it.state == FfiBriefingWorkerState.DONE ||
                it.state == FfiBriefingWorkerState.IDLE ||
                it.state == FfiBriefingWorkerState.ERROR
        }
    }
    val visibleInProgress = remember(inProgressWorkers, showAllInProgress) {
        if (showAllInProgress) inProgressWorkers else inProgressWorkers.take(5)
    }
    val visibleCompleted = remember(completedWorkers, showAllCompleted) {
        if (showAllCompleted) completedWorkers else completedWorkers.take(6)
    }
    val waitingItems = remember(briefing) {
        briefing?.waiting.orEmpty().distinctBy { it.stableKey() }
    }
    val uniqueActivityEntries = remember(activityEntries) {
        activityEntries.distinctBy { it.stableKey() }
    }
    val visibleActivity = remember(uniqueActivityEntries, showAllActivity) {
        if (showAllActivity) uniqueActivityEntries else uniqueActivityEntries.take(5)
    }
    val briefingHosts = remember(briefing) {
        briefing?.hosts.orEmpty().distinctBy { it.hostId }
    }
    val hostLabelById = remember(ui.hosts, briefingHosts) {
        buildCompactHostLabelMap(ui.hosts, briefingHosts)
    }
    val showInlineHost = briefingHosts.size > 1 || ui.hosts.size > 1

    if (confirmBatchApprove && batchEligibleItems.isNotEmpty()) {
        val targets = batchEligibleItems
        AlertDialog(
            onDismissRequest = { confirmBatchApprove = false },
            containerColor = colors.surfaceOverlay,
            titleContentColor = colors.fgPrimary,
            textContentColor = colors.fgSecondary,
            title = {
                Text(
                    text = "Approve ${targets.size} low-risk requests?",
                    style = typography.title.copy(fontFeatureSettings = "tnum"),
                )
            },
            text = {
                Text(
                    text = stringResource(R.string.overview_batch_approve_hint),
                    style = typography.subhead,
                )
            },
            confirmButton = {
                TextButton(
                    enabled = !isBatchApproving,
                    onClick = {
                        confirmBatchApprove = false
                        if (isBatchApproving) return@TextButton
                        isBatchApproving = true
                        scope.launch {
                            try {
                                var totalResolved = 0L
                                val grouped = targets.groupBy { it.hostId }
                                for ((hid, items) in grouped) {
                                    val reqIds = items.mapNotNull { item ->
                                        val rid = item.requestId?.takeIf { it.isNotBlank() }
                                            ?: return@mapNotNull null
                                        FfiPermissionRequestId(
                                            agentId = item.agentId,
                                            permissionRequestId = rid,
                                        )
                                    }
                                    if (reqIds.isEmpty()) continue
                                    val outcome = store.runScopedCoreRpc(
                                        hostId = hid,
                                        fallbackError = "Batch approval failed",
                                    ) { activeCore, resolvedHostId ->
                                        activeCore.resolvePermissionsBatch(resolvedHostId, reqIds, "allow")
                                    }
                                    when (outcome) {
                                        is OrbitScopedOutcome.Success -> {
                                            totalResolved += outcome.value.resolvedCount.toLong()
                                        }
                                        is OrbitScopedOutcome.Failure -> {
                                            store.showToast(outcome.message)
                                        }
                                        OrbitScopedOutcome.Stale -> Unit
                                    }
                                }
                                if (totalResolved > 0L) {
                                    haptics.perform(OrbitHapticTier.SUCCESS)
                                    store.showToast("Approved $totalResolved")
                                    store.reloadFleet()
                                    store.refreshSelectedHost()
                                    store.refreshOverviewPendingDecisions()
                                }
                                loadBriefingAndActivity(showErrorOnFailure = false)
                            } finally {
                                isBatchApproving = false
                            }
                        }
                    },
                ) {
                    Text(
                        text = stringResource(R.string.overview_batch_approve_safe, targets.size),
                        color = colors.primary,
                        style = typography.subheadSemiBold.copy(fontFeatureSettings = "tnum"),
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { confirmBatchApprove = false }) {
                    Text(
                        text = stringResource(R.string.nav_cancel),
                        color = colors.fgSecondary,
                        style = typography.subheadMedium,
                    )
                }
            },
        )
    }

    val avatarMap = remember(needsYou, allWorkers) {
        val seeds = LinkedHashSet<String>()
        needsYou.forEach { seeds.add(it.agentId) }
        allWorkers.forEach { seeds.add(it.agentId) }
        assignOrbitSubagentAvatars(seeds.toList())
    }

    Row(modifier = modifier.fillMaxHeight().background(colors.canvas)) {
        if (showLeadingDivider) {
            Box(
                modifier = Modifier
                    .width(OrbitSpacing.hairline)
                    .fillMaxHeight()
                    .background(colors.hairline),
            )
        }
        val railBoxModifier = Modifier
            .weight(1f)
            .fillMaxHeight()
            .let { base ->
                if (applySystemBarInsets) {
                    base.statusBarsPadding().navigationBarsPadding()
                } else {
                    base
                }
            }
        Box(modifier = railBoxModifier) {
            PullToRefreshBox(
                isRefreshing = isRefreshing,
                onRefresh = { triggerManualRefresh() },
                state = pullRefreshState,
                modifier = Modifier.fillMaxSize(),
                indicator = {
                    PullToRefreshDefaults.Indicator(
                        state = pullRefreshState,
                        isRefreshing = isRefreshing,
                        containerColor = colors.elevated,
                        color = colors.primary,
                        modifier = Modifier
                            .align(Alignment.TopCenter)
                            .padding(top = headerClearanceDp),
                    )
                },
            ) {
                LazyColumn(
                    state = listState,
                    modifier = Modifier.fillMaxSize(),
                    contentPadding = PaddingValues(
                        start = OrbitSpacing.md,
                        end = OrbitSpacing.md,
                        top = headerClearanceDp + OrbitSpacing.sm,
                        bottom = if (embeddedInSheet) OrbitSpacing.xl else OrbitSpacing.md,
                    ),
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                ) {
                    val since = briefing?.sinceLastVisit
                    if (!awayDismissed && since != null && (since.completed > 0u || since.autoHandled > 0u)) {
                        item(key = "rail_away_banner", contentType = "banner") {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = OrbitSpacing.touchTarget)
                                    .clip(RoundedCornerShape(10.dp))
                                    .background(colors.surfaceRecessed)
                                    .border(
                                        OrbitSpacing.hairline,
                                        colors.hairline,
                                        RoundedCornerShape(10.dp),
                                    )
                                    .padding(
                                        start = OrbitSpacing.md,
                                        end = 2.dp,
                                        top = 6.dp,
                                        bottom = 6.dp,
                                    ),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                            ) {
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.Bot,
                                    contentDescription = null,
                                    tint = colors.fgSecondary,
                                    size = 13.dp,
                                )
                                Text(
                                    text = stringResource(
                                        R.string.wave1_shell_briefing_while_away,
                                        since.completed.toInt(),
                                        since.autoHandled.toInt(),
                                    ),
                                    style = typography.metaMedium.copy(fontFeatureSettings = "tnum"),
                                    color = colors.fgPrimary,
                                    modifier = Modifier.weight(1f),
                                )
                                BriefingCompactIconButton(
                                    contentDescription = stringResource(R.string.nav_close),
                                    onClick = {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        awayDismissed = true
                                    },
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.X,
                                        contentDescription = null,
                                        tint = colors.fgTertiary,
                                        size = 13.dp,
                                    )
                                }
                            }
                        }
                    }

                    val loadErr = briefingLoadError
                    if (loadErr != null && briefing == null) {
                        item(key = "rail_briefing_error", contentType = "error") {
                            Column(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(RoundedCornerShape(OrbitRadius.md))
                                    .background(colors.dangerBg)
                                    .border(
                                        OrbitSpacing.hairline,
                                        colors.dangerRemoved.copy(alpha = 0.28f),
                                        RoundedCornerShape(OrbitRadius.md),
                                    )
                                    .padding(OrbitSpacing.md),
                                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                            ) {
                                Text(
                                    text = loadErr,
                                    style = typography.meta,
                                    color = colors.dangerRemoved,
                                )
                                TextButton(onClick = { triggerManualRefresh() }) {
                                    Text(
                                        text = stringResource(R.string.w2_tools_git_retry),
                                        style = typography.subheadSemiBold,
                                        color = colors.primary,
                                    )
                                }
                            }
                        }
                    }

                    // Section 1: Needs You (with batch Approve action for safe low-risk decisions, `H-07`)
                    if (needsYou.isNotEmpty()) {
                        item(key = "rail_hdr_needs_you", contentType = "header") {
                            val approveSafeA11y = stringResource(
                                R.string.overview_batch_approve_safe,
                                batchEligibleItems.size,
                            )
                            val allowWord = stringResource(R.string.wave1_shell_briefing_allow)
                            BriefingSectionHeader(
                                title = stringResource(R.string.wave1_shell_briefing_needs_you),
                                count = needsYou.size,
                                accent = colors.warning,
                                collapsed = collapsedNeedsYou,
                                onToggle = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    collapsedNeedsYou = !collapsedNeedsYou
                                },
                                trailingAction = if (batchEligibleItems.isNotEmpty()) {
                                    {
                                        BriefingCompactPillButton(
                                            label = "$allowWord ${batchEligibleItems.size}",
                                            containerColor = colors.primary,
                                            contentColor = colors.onPrimary,
                                            enabled = !isBatchApproving,
                                            busy = isBatchApproving,
                                            minVisualHeight = 32.dp,
                                            horizontalPadding = 10.dp,
                                            verticalPadding = 6.dp,
                                            accessibilityLabel = approveSafeA11y,
                                            modifier = Modifier.widthIn(max = 132.dp),
                                            onClick = {
                                                haptics.perform(OrbitHapticTier.ACTION)
                                                confirmBatchApprove = true
                                            },
                                        )
                                    }
                                } else {
                                    null
                                },
                            )
                        }
                        if (!collapsedNeedsYou) {
                            items(
                                items = needsYou,
                                key = { decision -> "rail_ny_${decision.stableKey()}" },
                                contentType = { "decision" },
                            ) { decision ->
                                val dKey = decision.stableKey()
                                val compactHost = if (showInlineHost) {
                                    resolveCompactHostLabel(
                                        decision.hostId,
                                        decision.hostName,
                                        hostLabelById,
                                    )
                                } else {
                                    null
                                }
                                BriefingDecisionCard(
                                    decision = decision,
                                    hostLabel = compactHost,
                                    avatarAsset = avatarMap[decision.agentId],
                                    resolvingAction = resolvingDecisions[dKey],
                                    onAllow = { resolveSingleDecision(decision, "allow") },
                                    onDeny = { resolveSingleDecision(decision, "deny") },
                                    onOpen = {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        store.markAgentReadOnCore(decision.hostId, decision.agentId)
                                        store.selectHostAndAgent(decision.hostId, decision.agentId)
                                    },
                                )
                            }
                        }
                    }

                    // Section 2: In Progress (RUNNING + AWAITING workers)
                    if (inProgressWorkers.isNotEmpty()) {
                        item(key = "rail_hdr_in_progress", contentType = "header") {
                            BriefingSectionHeader(
                                title = stringResource(R.string.wave1_shell_briefing_in_progress),
                                count = inProgressWorkers.size,
                                accent = colors.directAdded,
                                collapsed = collapsedInProgress,
                                onToggle = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    collapsedInProgress = !collapsedInProgress
                                },
                            )
                        }
                        if (!collapsedInProgress) {
                            items(
                                items = visibleInProgress,
                                key = { w -> "rail_ip_${w.hostId}::${w.agentId}" },
                                contentType = { "worker" },
                            ) { worker ->
                                val compactHost = if (showInlineHost) {
                                    resolveCompactHostLabel(
                                        worker.hostId,
                                        worker.hostName,
                                        hostLabelById,
                                    )
                                } else {
                                    null
                                }
                                BriefingWorkerRow(
                                    worker = worker,
                                    hostLabel = compactHost,
                                    avatarAsset = avatarMap[worker.agentId],
                                    onClick = {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        store.markAgentReadOnCore(worker.hostId, worker.agentId)
                                        store.selectHostAndAgent(worker.hostId, worker.agentId)
                                    },
                                )
                            }
                            if (inProgressWorkers.size > 5) {
                                item(key = "rail_ip_more", contentType = "show_more") {
                                    BriefingShowMoreRow(
                                        expanded = showAllInProgress,
                                        hiddenCount = inProgressWorkers.size - 5,
                                        onToggle = {
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            showAllInProgress = !showAllInProgress
                                        },
                                    )
                                }
                            }
                        }
                    }

                    // Section 3: Waiting (timers / goals / background)
                    if (waitingItems.isNotEmpty()) {
                        item(key = "rail_hdr_waiting", contentType = "header") {
                            BriefingSectionHeader(
                                title = stringResource(R.string.wave1_shell_briefing_waiting),
                                count = waitingItems.size,
                                accent = null,
                                collapsed = collapsedWaiting,
                                onToggle = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    collapsedWaiting = !collapsedWaiting
                                },
                            )
                        }
                        if (!collapsedWaiting) {
                            items(
                                items = waitingItems,
                                key = { item -> "rail_wait_${item.stableKey()}" },
                                contentType = { "wait" },
                            ) { waitItem ->
                                BriefingWaitRow(
                                    item = waitItem,
                                    onClick = {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        store.markAgentReadOnCore(waitItem.hostId, waitItem.agentId)
                                        store.selectHostAndAgent(waitItem.hostId, waitItem.agentId)
                                    },
                                )
                            }
                        }
                    }

                    // Section 4: Completed (DONE + IDLE + ERROR workers, with Archive Done action)
                    if (completedWorkers.isNotEmpty()) {
                        item(key = "rail_hdr_completed", contentType = "header") {
                            BriefingSectionHeader(
                                title = stringResource(R.string.wave1_shell_briefing_completed),
                                count = completedWorkers.size,
                                accent = null,
                                collapsed = collapsedCompleted,
                                onToggle = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    collapsedCompleted = !collapsedCompleted
                                },
                                trailingAction = {
                                    BriefingCompactPillButton(
                                        label = "Archive Done",
                                        containerColor = colors.subtleFill,
                                        contentColor = colors.fgSecondary,
                                        enabled = !isArchivingDone,
                                        busy = isArchivingDone,
                                        minVisualHeight = 32.dp,
                                        horizontalPadding = 10.dp,
                                        verticalPadding = 6.dp,
                                        textStyle = typography.metaMedium,
                                        modifier = Modifier.widthIn(max = 132.dp),
                                        onClick = {
                                            if (isArchivingDone) return@BriefingCompactPillButton
                                            haptics.perform(OrbitHapticTier.ACTION)
                                            isArchivingDone = true
                                            val targets = completedWorkers.map { it.hostId to it.agentId }
                                            store.archiveAgentsForHosts(targets)
                                            scope.launch {
                                                try {
                                                    delay(POST_ARCHIVE_RECONCILE_DELAY_MS)
                                                    loadBriefingAndActivity(showErrorOnFailure = false)
                                                } finally {
                                                    isArchivingDone = false
                                                }
                                            }
                                        },
                                    )
                                },
                            )
                        }
                        if (!collapsedCompleted) {
                            items(
                                items = visibleCompleted,
                                key = { w -> "rail_done_${w.hostId}::${w.agentId}" },
                                contentType = { "worker" },
                            ) { worker ->
                                val compactHost = if (showInlineHost) {
                                    resolveCompactHostLabel(
                                        worker.hostId,
                                        worker.hostName,
                                        hostLabelById,
                                    )
                                } else {
                                    null
                                }
                                BriefingWorkerRow(
                                    worker = worker,
                                    hostLabel = compactHost,
                                    avatarAsset = avatarMap[worker.agentId],
                                    onClick = {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        store.markAgentReadOnCore(worker.hostId, worker.agentId)
                                        store.selectHostAndAgent(worker.hostId, worker.agentId)
                                    },
                                )
                            }
                            if (completedWorkers.size > 6) {
                                item(key = "rail_done_more", contentType = "show_more") {
                                    BriefingShowMoreRow(
                                        expanded = showAllCompleted,
                                        hiddenCount = completedWorkers.size - 6,
                                        onToggle = {
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            showAllCompleted = !showAllCompleted
                                        },
                                    )
                                }
                            }
                        }
                    }

                    // Section 5: Handled for You (`listPersonalAgentActivity`, `H-07`)
                    val actErr = activityLoadError
                    if (uniqueActivityEntries.isNotEmpty() || actErr != null) {
                        item(key = "rail_hdr_handled", contentType = "header") {
                            BriefingSectionHeader(
                                title = "Handled for You",
                                count = uniqueActivityEntries.size,
                                accent = null,
                                collapsed = collapsedHandled,
                                onToggle = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    collapsedHandled = !collapsedHandled
                                },
                            )
                        }
                        if (!collapsedHandled) {
                            if (uniqueActivityEntries.isEmpty() && actErr != null) {
                                item(key = "rail_act_error", contentType = "error") {
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .clip(RoundedCornerShape(OrbitRadius.md))
                                            .background(colors.surfaceRecessed)
                                            .border(
                                                OrbitSpacing.hairline,
                                                colors.hairline,
                                                RoundedCornerShape(OrbitRadius.md),
                                            )
                                            .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                    ) {
                                        Text(
                                            text = actErr,
                                            style = typography.meta,
                                            color = colors.fgTertiary,
                                            maxLines = 2,
                                            overflow = TextOverflow.Ellipsis,
                                            modifier = Modifier.weight(1f),
                                        )
                                        BriefingCompactPillButton(
                                            label = stringResource(R.string.w2_tools_git_retry),
                                            containerColor = colors.subtleFill,
                                            contentColor = colors.fgPrimary,
                                            minVisualHeight = 32.dp,
                                            horizontalPadding = 10.dp,
                                            verticalPadding = 6.dp,
                                            onClick = { triggerManualRefresh() },
                                        )
                                    }
                                }
                            } else {
                                items(
                                    items = visibleActivity,
                                    key = { entry -> "rail_act_${entry.stableKey()}" },
                                    contentType = { "activity" },
                                ) { entry ->
                                    val entryKey = entry.stableKey()
                                    val isExpanded = entryKey in expandedActivityKeys
                                    BriefingActivityRow(
                                        entry = entry,
                                        expanded = isExpanded,
                                        onToggleExpand = {
                                            if (entry.reason.isNotBlank()) {
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                expandedActivityKeys = if (isExpanded) {
                                                    expandedActivityKeys - entryKey
                                                } else {
                                                    expandedActivityKeys + entryKey
                                                }
                                            }
                                        },
                                        onOpenAgent = entry.agentId?.takeIf { it.isNotBlank() }?.let { targetAgentId ->
                                            {
                                                val targetHost = entry.hostId?.takeIf { it.isNotBlank() }
                                                    ?: primaryRouterHostId
                                                    ?: ui.selectedHostId
                                                if (!targetHost.isNullOrBlank()) {
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                    store.markAgentReadOnCore(targetHost, targetAgentId)
                                                    store.selectHostAndAgent(targetHost, targetAgentId)
                                                }
                                            }
                                        },
                                    )
                                }
                                if (uniqueActivityEntries.size > 5) {
                                    item(key = "rail_act_more", contentType = "show_more") {
                                        BriefingShowMoreRow(
                                            expanded = showAllActivity,
                                            hiddenCount = uniqueActivityEntries.size - 5,
                                            onToggle = {
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                showAllActivity = !showAllActivity
                                            },
                                        )
                                    }
                                }
                            }
                        }
                    }

                    // Section 6: Hosts (strictly when > 1 host per `docs/design/desktop-design-system.md`)
                    if (briefingHosts.size > 1) {
                        item(key = "rail_hdr_hosts", contentType = "header") {
                            BriefingSectionHeader(
                                title = stringResource(R.string.wave1_shell_briefing_hosts),
                                count = briefingHosts.size,
                                accent = null,
                                collapsed = collapsedHosts,
                                onToggle = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    collapsedHosts = !collapsedHosts
                                },
                            )
                        }
                        if (!collapsedHosts) {
                            items(
                                items = briefingHosts,
                                key = { "rail_host_${it.hostId}" },
                                contentType = { "host" },
                            ) { bHost ->
                                val compactHost = resolveCompactHostLabel(
                                    bHost.hostId,
                                    bHost.name,
                                    hostLabelById,
                                )
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .heightIn(min = OrbitSpacing.touchTarget)
                                        .clip(RoundedCornerShape(OrbitRadius.md))
                                        .semantics(mergeDescendants = true) {}
                                        .clickable(role = Role.Button) {
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            store.selectHost(bHost.hostId)
                                        }
                                        .padding(horizontal = OrbitSpacing.sm, vertical = 10.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                ) {
                                    Box(
                                        modifier = Modifier
                                            .size(7.dp)
                                            .clip(CircleShape)
                                            .background(if (bHost.online) colors.directAdded else colors.fgMuted),
                                    )
                                    Text(
                                        text = compactHost,
                                        style = typography.subheadMedium,
                                        color = colors.fgPrimary,
                                        maxLines = 1,
                                        overflow = TextOverflow.MiddleEllipsis,
                                        modifier = Modifier.weight(1f),
                                    )
                                    if (bHost.isPersonalAgentHost) {
                                        OrbitLucideIcon(
                                            iconRes = OrbitLucideIcons.Bot,
                                            contentDescription = null,
                                            tint = colors.fgSecondary,
                                            size = 13.dp,
                                        )
                                    }
                                    Text(
                                        text = stringResource(
                                            if (bHost.online) R.string.wave1_shell_briefing_online
                                            else R.string.wave1_shell_briefing_offline,
                                        ),
                                        style = typography.meta,
                                        color = if (bHost.online) colors.directAdded else colors.fgTertiary,
                                        maxLines = 1,
                                    )
                                }
                            }
                        }
                    }

                    // Initial loading state vs calm empty state
                    val hasAnySection = needsYou.isNotEmpty() ||
                        inProgressWorkers.isNotEmpty() ||
                        waitingItems.isNotEmpty() ||
                        completedWorkers.isNotEmpty() ||
                        uniqueActivityEntries.isNotEmpty()
                    if (!hasAnySection && briefingLoadError == null && activityLoadError == null) {
                        if (!hasLoadedBriefing) {
                            item(key = "rail_loading", contentType = "loading") {
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .padding(vertical = OrbitSpacing.xl),
                                    horizontalArrangement = Arrangement.spacedBy(
                                        OrbitSpacing.sm,
                                        Alignment.CenterHorizontally,
                                    ),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    CircularProgressIndicator(
                                        modifier = Modifier.size(16.dp),
                                        strokeWidth = 1.75.dp,
                                        color = colors.fgTertiary,
                                    )
                                    Text(
                                        text = stringResource(R.string.w2_settings_loading),
                                        style = typography.subhead,
                                        color = colors.fgTertiary,
                                    )
                                }
                            }
                        } else {
                            item(key = "rail_all_quiet", contentType = "empty") {
                                Column(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .padding(vertical = OrbitSpacing.xl),
                                    horizontalAlignment = Alignment.CenterHorizontally,
                                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.CheckCheck,
                                        contentDescription = null,
                                        tint = colors.fgTertiary,
                                        size = 22.dp,
                                    )
                                    Text(
                                        text = stringResource(R.string.wave1_shell_briefing_all_quiet),
                                        style = typography.subhead,
                                        color = colors.fgTertiary,
                                    )
                                }
                            }
                        }
                    }
                }
            }

            // Floating M3 tonal header overlay aligned with OrbitChromeTokens
            OrbitHeaderFeatherVeil(
                height = headerClearanceDp + 14.dp,
                modifier = Modifier.align(Alignment.TopCenter),
            )
            Column(
                modifier = Modifier
                    .align(Alignment.TopCenter)
                    .fillMaxWidth()
                    .onSizeChanged { headerHeightPx = it.height },
            ) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = OrbitChromeTokens.TopBarTotalHeight)
                        .padding(
                            start = OrbitSpacing.md,
                            end = OrbitSpacing.xs,
                            top = OrbitChromeTokens.TopBarVerticalPadding,
                            bottom = OrbitChromeTokens.TopBarVerticalPadding,
                        ),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.Bot,
                        contentDescription = null,
                        tint = colors.fgPrimary,
                        size = OrbitSpacing.iconSm,
                    )
                    Column(modifier = Modifier.weight(1f)) {
                        Text(
                            text = stringResource(R.string.wave1_shell_briefing_title),
                            style = typography.subheadSemiBold,
                            color = colors.fgPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.semantics { heading() },
                        )
                        val counts = briefing?.counts
                        if (counts != null) {
                            val activeLabel = stringResource(
                                R.string.wave1_shell_active_count,
                                counts.running.toInt(),
                            )
                            Text(
                                text = "${counts.hostsOnline}/${counts.hostsTotal} · $activeLabel",
                                style = typography.meta.copy(fontFeatureSettings = "tnum"),
                                color = colors.fgTertiary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        OrbitFloatingHeaderIconButton(
                            onClick = { triggerManualRefresh() },
                            contentDescription = stringResource(R.string.nav_refresh),
                            enabled = !isRefreshing,
                        ) {
                            if (isRefreshing) {
                                CircularProgressIndicator(
                                    modifier = Modifier.size(15.dp),
                                    strokeWidth = 1.75.dp,
                                    color = colors.primary,
                                )
                            } else {
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.RefreshCw,
                                    contentDescription = null,
                                    tint = colors.fgPrimary,
                                    size = 15.dp,
                                )
                            }
                        }
                        OrbitFloatingHeaderIconButton(
                            onClick = {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                onClose()
                            },
                            contentDescription = stringResource(R.string.nav_close),
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.X,
                                contentDescription = null,
                                tint = colors.fgPrimary,
                                size = 15.dp,
                            )
                        }
                    }
                }
                HorizontalDivider(
                    thickness = OrbitSpacing.hairline,
                    color = colors.hairline,
                    modifier = Modifier.graphicsLayer { alpha = headerDividerAlpha },
                )
            }
        }
    }
}

@Composable
private fun BriefingCompactIconButton(
    contentDescription: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    visualSize: Dp = 28.dp,
    content: @Composable () -> Unit,
) {
    val interactionSource = remember { MutableInteractionSource() }
    Box(
        modifier = modifier
            .size(OrbitSpacing.touchTarget)
            .semantics(mergeDescendants = true) {
                this.contentDescription = contentDescription
            }
            .clickable(
                interactionSource = interactionSource,
                indication = null,
                enabled = enabled,
                role = Role.Button,
                onClick = onClick,
            ),
        contentAlignment = Alignment.Center,
    ) {
        Box(
            modifier = Modifier
                .size(visualSize)
                .clip(CircleShape)
                .indication(interactionSource, CompactControlRipple),
            contentAlignment = Alignment.Center,
        ) {
            content()
        }
    }
}

@Composable
private fun BriefingCompactPillButton(
    label: String,
    containerColor: Color,
    contentColor: Color,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    busy: Boolean = false,
    minVisualHeight: Dp = 36.dp,
    horizontalPadding: Dp = 12.dp,
    verticalPadding: Dp = 8.dp,
    accessibilityLabel: String? = null,
    textStyle: TextStyle = OrbitTheme.typography.metaSemiBold,
) {
    val interactionSource = remember { MutableInteractionSource() }
    val interactive = enabled && !busy
    val effectiveContainer = if (interactive) containerColor else containerColor.copy(alpha = 0.55f)
    val effectiveContent = if (interactive || busy) contentColor else contentColor.copy(alpha = 0.55f)

    Box(
        modifier = modifier
            .sizeIn(minWidth = OrbitSpacing.touchTarget, minHeight = OrbitSpacing.touchTarget)
            .semantics(mergeDescendants = true) {
                if (!accessibilityLabel.isNullOrBlank()) {
                    contentDescription = accessibilityLabel
                }
            }
            .clickable(
                interactionSource = interactionSource,
                indication = null,
                enabled = interactive,
                role = Role.Button,
                onClick = onClick,
            ),
        contentAlignment = Alignment.Center,
    ) {
        Row(
            modifier = Modifier
                .heightIn(min = minVisualHeight)
                .clip(CircleShape)
                .background(effectiveContainer, CircleShape)
                .indication(interactionSource, CompactControlRipple)
                .padding(horizontal = horizontalPadding, vertical = verticalPadding),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            if (busy) {
                CircularProgressIndicator(
                    modifier = Modifier.size(12.dp),
                    strokeWidth = 1.6.dp,
                    color = effectiveContent,
                )
            }
            Text(
                text = label,
                style = textStyle.copy(fontFeatureSettings = "tnum"),
                color = effectiveContent,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

@Composable
private fun BriefingSectionHeader(
    title: String,
    count: Int,
    accent: Color?,
    collapsed: Boolean,
    onToggle: () -> Unit,
    trailingAction: (@Composable () -> Unit)? = null,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val labelColor = accent ?: colors.fgTertiary
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
    ) {
        Row(
            modifier = Modifier
                .weight(1f)
                .heightIn(min = OrbitSpacing.touchTarget)
                .clip(RoundedCornerShape(OrbitRadius.md))
                .semantics(mergeDescendants = true) {
                    heading()
                    stateDescription = if (collapsed) "Collapsed" else "Expanded"
                }
                .clickable(role = Role.Button, onClick = onToggle)
                .padding(horizontal = OrbitSpacing.xs, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Row(
                modifier = Modifier.weight(1f, fill = trailingAction == null),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                if (accent != null) {
                    Box(
                        modifier = Modifier
                            .size(6.dp)
                            .clip(CircleShape)
                            .background(accent),
                    )
                }
                Text(
                    text = title,
                    style = typography.metaMedium,
                    color = labelColor,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f, fill = false),
                )
                Text(
                    text = count.toString(),
                    style = typography.meta.copy(fontFeatureSettings = "tnum"),
                    color = labelColor,
                    maxLines = 1,
                )
            }
            OrbitLucideIcon(
                iconRes = if (collapsed) OrbitLucideIcons.ChevronRight else OrbitLucideIcons.ChevronDown,
                contentDescription = null,
                tint = colors.fgTertiary,
                size = 13.dp,
            )
        }
        trailingAction?.invoke()
    }
}

@Composable
private fun BriefingShowMoreRow(
    expanded: Boolean,
    hiddenCount: Int,
    onToggle: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    Box(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = OrbitSpacing.touchTarget)
            .clip(RoundedCornerShape(OrbitRadius.md))
            .clickable(role = Role.Button, onClick = onToggle)
            .padding(horizontal = OrbitSpacing.sm, vertical = 12.dp),
        contentAlignment = Alignment.CenterStart,
    ) {
        Text(
            text = if (expanded) {
                stringResource(R.string.wave1_shell_sidebar_show_less)
            } else {
                stringResource(R.string.w2_auto_show_more_history, hiddenCount)
            },
            style = typography.metaMedium.copy(fontFeatureSettings = "tnum"),
            color = colors.fgTertiary,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

@Composable
private fun BriefingActivityRow(
    entry: FfiPersonalAgentActivityEntry,
    expanded: Boolean,
    onToggleExpand: () -> Unit,
    onOpenAgent: (() -> Unit)?,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val isDenied = entry.decision.equals("deny", ignoreCase = true)
    val decisionColor = if (isDenied) colors.dangerRemoved else colors.directAdded
    val hasReason = entry.reason.isNotBlank()
    val shape = RoundedCornerShape(10.dp)

    val rowModifier = Modifier
        .fillMaxWidth()
        .heightIn(min = OrbitSpacing.touchTarget)
        .clip(shape)
        .background(colors.surfaceRecessed, shape)
        .border(OrbitSpacing.hairline, colors.hairline, shape)
        .let { base ->
            if (hasReason) {
                base
                    .semantics {
                        stateDescription = if (expanded) "Expanded" else "Collapsed"
                    }
                    .clickable(role = Role.Button, onClick = onToggleExpand)
            } else {
                base
            }
        }
        .padding(
            start = 10.dp,
            end = if (onOpenAgent != null) 2.dp else 10.dp,
            top = 10.dp,
            bottom = 10.dp,
        )

    Column(
        modifier = rowModifier,
        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            OrbitLucideIcon(
                iconRes = if (isDenied) OrbitLucideIcons.X else OrbitLucideIcons.Check,
                contentDescription = null,
                tint = decisionColor,
                size = 12.dp,
            )
            Column(
                modifier = Modifier.weight(1f),
                verticalArrangement = Arrangement.spacedBy(2.dp),
            ) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Text(
                        text = entry.agentTitle.ifBlank { entry.agentId.orEmpty().ifBlank { "Agent" } },
                        style = typography.subheadMedium,
                        color = colors.fgPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f),
                    )
                    val elapsed = compactElapsedFromMs(entry.timestampMs)
                    if (elapsed.isNotEmpty()) {
                        Text(
                            text = elapsed,
                            style = typography.meta.copy(fontFeatureSettings = "tnum"),
                            color = colors.fgTertiary,
                            maxLines = 1,
                        )
                    }
                }
                if (entry.summary.isNotBlank()) {
                    Text(
                        text = entry.summary.trim(),
                        style = typography.meta,
                        color = colors.fgSecondary,
                        maxLines = if (expanded) 4 else 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                ) {
                    Text(
                        text = if (isDenied) "Denied" else "Allowed",
                        style = typography.metaMedium,
                        color = decisionColor,
                        maxLines = 1,
                    )
                    Text(
                        text = "·",
                        style = typography.meta,
                        color = colors.fgMuted,
                    )
                    Text(
                        text = briefingActorDisplayLabel(entry.actor),
                        style = typography.meta,
                        color = colors.fgTertiary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
            if (onOpenAgent != null) {
                BriefingCompactIconButton(
                    contentDescription = stringResource(R.string.wave1_shell_briefing_open),
                    onClick = onOpenAgent,
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.ArrowUpRight,
                        contentDescription = null,
                        tint = colors.fgTertiary,
                        size = 13.dp,
                    )
                }
            }
        }
        if (expanded && hasReason) {
            Text(
                text = entry.reason.trim(),
                style = typography.meta,
                color = colors.fgSecondary,
                modifier = Modifier.padding(
                    start = 18.dp,
                    end = if (onOpenAgent != null) OrbitSpacing.sm else 0.dp,
                ),
            )
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun BriefingDecisionCard(
    decision: FfiBriefingDecision,
    hostLabel: String?,
    avatarAsset: OrbitSubagentAvatarAsset?,
    resolvingAction: String?,
    onAllow: () -> Unit,
    onDeny: () -> Unit,
    onOpen: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val isResolving = resolvingAction != null
    val isHighRisk = decision.riskLevel?.lowercase() in HIGH_RISK_LABELS
    val borderAccent = if (decision.kind == FfiBriefingDecisionKind.ERROR || isHighRisk) {
        colors.dangerRemoved
    } else {
        colors.warning
    }
    val shape = RoundedCornerShape(OrbitRadius.lg)
    val cleanHost = hostLabel?.trim()?.takeIf { it.isNotEmpty() }
    val elapsed = compactElapsedFromMs(decision.updatedAtMs)

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(shape)
            .background(colors.elevated, shape)
            .border(1.dp, borderAccent.copy(alpha = 0.55f), shape)
            .clickable(role = Role.Button, onClick = onOpen)
            .padding(OrbitSpacing.md),
        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        ) {
            OrbitSubagentAvatar(
                seed = decision.agentId,
                size = 24.dp,
                assetOverride = avatarAsset,
                statusDotColor = borderAccent,
            )
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = decision.agentTitle.ifBlank { decision.agentId },
                    style = typography.subheadMedium,
                    color = colors.fgPrimary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                if (cleanHost != null || elapsed.isNotEmpty()) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                    ) {
                        if (cleanHost != null) {
                            Text(
                                text = cleanHost,
                                style = typography.meta,
                                color = colors.fgTertiary,
                                maxLines = 1,
                                overflow = TextOverflow.MiddleEllipsis,
                                modifier = Modifier.weight(1f, fill = false),
                            )
                        }
                        if (cleanHost != null && elapsed.isNotEmpty()) {
                            Text(
                                text = "·",
                                style = typography.meta,
                                color = colors.fgMuted,
                                maxLines = 1,
                            )
                        }
                        if (elapsed.isNotEmpty()) {
                            Text(
                                text = elapsed,
                                style = typography.meta.copy(fontFeatureSettings = "tnum"),
                                color = colors.fgTertiary,
                                maxLines = 1,
                            )
                        }
                    }
                }
            }
        }
        if (decision.summary.isNotBlank()) {
            Text(
                text = decision.summary.trim(),
                style = typography.meta,
                color = colors.fgSecondary,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
        }
        decision.routerRecommendation?.let { rec ->
            val recDeny = rec.decision.equals("deny", ignoreCase = true)
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(OrbitRadius.md))
                    .background(colors.surfaceRecessed)
                    .padding(horizontal = OrbitSpacing.sm, vertical = 6.dp),
                verticalAlignment = Alignment.Top,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.Bot,
                    contentDescription = null,
                    tint = if (recDeny) colors.dangerRemoved else colors.directAdded,
                    size = 12.dp,
                    modifier = Modifier.padding(top = 2.dp),
                )
                Column(verticalArrangement = Arrangement.spacedBy(1.dp)) {
                    Text(
                        text = stringResource(
                            if (recDeny) R.string.wave1_shell_briefing_pa_recommends_deny
                            else R.string.wave1_shell_briefing_pa_recommends_allow,
                        ),
                        style = typography.metaMedium,
                        color = if (recDeny) colors.dangerRemoved else colors.directAdded,
                    )
                    if (rec.reason.isNotBlank()) {
                        Text(
                            text = rec.reason.trim(),
                            style = typography.meta,
                            color = colors.fgSecondary,
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
            }
        }
        FlowRow(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm, Alignment.End),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            if (decision.kind == FfiBriefingDecisionKind.PERMISSION && !decision.requestId.isNullOrBlank()) {
                BriefingCompactPillButton(
                    label = stringResource(R.string.wave1_shell_briefing_deny),
                    containerColor = colors.dangerBg,
                    contentColor = colors.dangerRemoved,
                    enabled = !isResolving,
                    busy = resolvingAction == "deny",
                    onClick = onDeny,
                )
                BriefingCompactPillButton(
                    label = stringResource(R.string.wave1_shell_briefing_allow),
                    containerColor = colors.primary,
                    contentColor = colors.onPrimary,
                    enabled = !isResolving,
                    busy = resolvingAction == "allow",
                    onClick = onAllow,
                )
            }
            BriefingCompactPillButton(
                label = stringResource(R.string.wave1_shell_briefing_open),
                containerColor = colors.tonalContainer,
                contentColor = colors.fgPrimary,
                textStyle = typography.metaMedium,
                onClick = onOpen,
            )
        }
    }
}

@Composable
private fun BriefingWorkerRow(
    worker: FfiBriefingWorker,
    hostLabel: String?,
    avatarAsset: OrbitSubagentAvatarAsset?,
    onClick: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val statusColor = when (worker.state) {
        FfiBriefingWorkerState.RUNNING -> colors.directAdded
        FfiBriefingWorkerState.AWAITING -> colors.warning
        FfiBriefingWorkerState.ERROR -> colors.dangerRemoved
        FfiBriefingWorkerState.DONE -> colors.fgMuted
        FfiBriefingWorkerState.IDLE -> null
    }
    val stateColor = when (worker.state) {
        FfiBriefingWorkerState.ERROR -> colors.dangerRemoved
        FfiBriefingWorkerState.AWAITING -> colors.warning
        else -> colors.fgTertiary
    }
    val cleanHost = hostLabel?.trim()?.takeIf { it.isNotEmpty() }

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = OrbitSpacing.touchTarget)
            .clip(RoundedCornerShape(10.dp))
            .semantics(mergeDescendants = true) {}
            .clickable(role = Role.Button, onClick = onClick)
            .padding(horizontal = OrbitSpacing.sm, vertical = OrbitSpacing.sm),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
    ) {
        OrbitSubagentAvatar(
            seed = worker.agentId,
            size = 24.dp,
            assetOverride = avatarAsset,
            statusDotColor = statusColor,
        )
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(1.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Text(
                    text = worker.title.ifBlank { worker.agentId },
                    style = typography.subheadMedium,
                    color = colors.fgPrimary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                val elapsed = compactElapsedFromMs(worker.updatedAtMs)
                if (elapsed.isNotEmpty()) {
                    Text(
                        text = elapsed,
                        style = typography.meta.copy(fontFeatureSettings = "tnum"),
                        color = colors.fgTertiary,
                        maxLines = 1,
                    )
                }
            }
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
            ) {
                OrbitProviderIcon(provider = worker.provider, size = 11.dp)
                val providerAndState =
                    "${OrbitFormatters.providerShortLabel(worker.provider)} · ${briefingWorkerStateLabel(worker.state)}"
                Text(
                    text = providerAndState,
                    style = typography.meta,
                    color = stateColor,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                if (cleanHost != null) {
                    Text(
                        text = "·",
                        style = typography.meta,
                        color = colors.fgMuted,
                        maxLines = 1,
                    )
                    Text(
                        text = cleanHost,
                        style = typography.meta,
                        color = colors.fgTertiary,
                        maxLines = 1,
                        overflow = TextOverflow.MiddleEllipsis,
                        modifier = Modifier.weight(1f, fill = false),
                    )
                }
            }
        }
    }
}

@Composable
private fun BriefingWaitRow(
    item: FfiBriefingWaitItem,
    onClick: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val iconRes = when (item.kind) {
        FfiBriefingWaitKind.TIMER -> OrbitLucideIcons.AlarmClock
        FfiBriefingWaitKind.GOAL -> OrbitLucideIcons.Target
        FfiBriefingWaitKind.BACKGROUND -> OrbitLucideIcons.Clock
    }
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = OrbitSpacing.touchTarget)
            .clip(RoundedCornerShape(10.dp))
            .semantics(mergeDescendants = true) {}
            .clickable(role = Role.Button, onClick = onClick)
            .padding(horizontal = OrbitSpacing.sm, vertical = OrbitSpacing.sm),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
    ) {
        OrbitLucideIcon(
            iconRes = iconRes,
            contentDescription = null,
            tint = colors.fgSecondary,
            size = 14.dp,
        )
        Column(modifier = Modifier.weight(1f)) {
            Text(
                text = item.title,
                style = typography.subheadMedium,
                color = colors.fgPrimary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            if (item.detail.isNotBlank()) {
                Text(
                    text = item.detail,
                    style = typography.meta.copy(fontFeatureSettings = "tnum"),
                    color = colors.fgTertiary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}

@Composable
internal fun OverviewRow(
    title: String,
    detail: String,
    badge: String? = null,
    badgeColor: Color = OrbitTheme.colors.fgSecondary,
    codePreview: String? = null,
    avatarSeed: String? = null,
    avatarAsset: OrbitSubagentAvatarAsset? = null,
    avatarStatusColor: Color? = null,
    hostLabel: String? = null,
    onClick: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val shape = RoundedCornerShape(OrbitRadius.lg)
    val cleanHost = hostLabel?.trim()?.takeIf { it.isNotEmpty() }
    val cleanDetail = detail.trim()

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = OrbitSpacing.touchTarget)
            .clip(shape)
            .background(colors.elevated, shape)
            .border(OrbitSpacing.hairline, colors.hairline, shape)
            .semantics(mergeDescendants = true) {}
            .clickable(role = Role.Button, onClick = onClick)
            .padding(OrbitSpacing.md),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        if (!avatarSeed.isNullOrBlank()) {
            OrbitSubagentAvatar(
                seed = avatarSeed,
                size = 28.dp,
                assetOverride = avatarAsset,
                statusDotColor = avatarStatusColor,
            )
        }
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(3.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                Text(
                    text = title,
                    style = typography.subheadMedium,
                    color = colors.fgPrimary,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                if (!badge.isNullOrBlank()) {
                    Text(
                        text = badge,
                        style = typography.metaSemiBold,
                        color = badgeColor,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier
                            .background(badgeColor.copy(alpha = 0.14f), RoundedCornerShape(OrbitRadius.sm))
                            .padding(horizontal = 6.dp, vertical = 2.dp),
                    )
                }
            }
            if (cleanHost != null && cleanDetail.isNotEmpty()) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                ) {
                    Text(
                        text = cleanHost,
                        style = typography.meta,
                        color = colors.fgTertiary,
                        maxLines = 1,
                        overflow = TextOverflow.MiddleEllipsis,
                        modifier = Modifier.widthIn(max = 140.dp),
                    )
                    Text(
                        text = "·",
                        style = typography.meta,
                        color = colors.fgMuted,
                        maxLines = 1,
                    )
                    Text(
                        text = cleanDetail,
                        style = typography.meta,
                        color = colors.fgSecondary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f),
                    )
                }
            } else if (cleanHost != null) {
                Text(
                    text = cleanHost,
                    style = typography.meta,
                    color = colors.fgTertiary,
                    maxLines = 1,
                    overflow = TextOverflow.MiddleEllipsis,
                )
            } else if (cleanDetail.isNotEmpty()) {
                Text(
                    text = cleanDetail,
                    style = typography.meta,
                    color = colors.fgSecondary,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            if (!codePreview.isNullOrBlank()) {
                Text(
                    text = codePreview,
                    style = typography.code,
                    color = colors.fgSecondary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}
