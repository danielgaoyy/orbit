package dev.orbit.android.ui.shell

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
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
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
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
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
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitProviderIcon
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitSubagentAvatar
import dev.orbit.android.ui.theme.OrbitSubagentAvatarAsset
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.assignOrbitSubagentAvatars
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import uniffi.orbit_ffi_uniffi.FfiBriefingDecision
import uniffi.orbit_ffi_uniffi.FfiBriefingDecisionKind
import uniffi.orbit_ffi_uniffi.FfiBriefingWaitItem
import uniffi.orbit_ffi_uniffi.FfiBriefingWaitKind
import uniffi.orbit_ffi_uniffi.FfiBriefingWorker
import uniffi.orbit_ffi_uniffi.FfiBriefingWorkerState
import uniffi.orbit_ffi_uniffi.FfiPermissionRequestId
import uniffi.orbit_ffi_uniffi.FfiPersonalAgentActivityEntry
import uniffi.orbit_ffi_uniffi.FfiPersonalAgentBriefing

private fun compactElapsedFromMs(epochMs: Long): String {
    if (epochMs <= 0L) return ""
    val deltaSecs = ((System.currentTimeMillis() - epochMs) / 1000L).coerceAtLeast(0L)
    return when {
        deltaSecs < 60L -> "now"
        deltaSecs < 3600L -> "${deltaSecs / 60L}m"
        deltaSecs < 86_400L -> "${deltaSecs / 3600L}h"
        else -> "${deltaSecs / 86_400L}d"
    }
}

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
    var draft by rememberSaveable { mutableStateOf("") }
    var listening by remember { mutableStateOf(false) }
    var briefing by remember { mutableStateOf<FfiPersonalAgentBriefing?>(null) }

    val sessions = ui.fleetSessions
    val pending = ui.overviewPendingDecisions
    val summary =
        OverviewSafetyReducer.summarizeFleet(
            ui.hosts,
            sessions.count { it.second.isForegroundRunning() },
            pending.size,
        )
    val primaryRouterHostId = remember(ui.routerHosts) {
        ui.routerHosts.firstOrNull { it.activeRouterAgentId != null && it.online }?.hostId
            ?: ui.routerHosts.firstOrNull { it.routerEnabled && it.online }?.hostId
    }

    val avatarAssignments = remember(pending, sessions) {
        val seeds = LinkedHashSet<String>()
        pending.forEach { seeds.add(it.agentId) }
        sessions.forEach { (_, agent) -> seeds.add(agent.agentId) }
        assignOrbitSubagentAvatars(seeds.toList())
    }

    LaunchedEffect(ui.hosts, ui.sidebarView, ui.totalPendingApprovals, primaryRouterHostId) {
        delay(150)
        store.refreshOverviewPendingDecisions()
        briefing = store.fetchPersonalAgentBriefing(primaryRouterHostId)
    }
    LaunchedEffect(ui.hosts.map { it.hostId }) { store.refreshRouterAndMesh() }

    Column(
        Modifier.fillMaxSize()
            .background(colors.canvas)
            .statusBarsPadding()
            .navigationBarsPadding()
            .imePadding()
            .padding(horizontal = OrbitSpacing.lg),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .height(OrbitSpacing.topBarHeight),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
        ) {
            IconButton(onClick = {
                haptics.perform(OrbitHapticTier.SELECTION)
                onSidebar()
            }) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.PanelLeft,
                    contentDescription = stringResource(R.string.nav_open_drawer),
                    tint = colors.fgPrimary,
                    size = OrbitSpacing.iconMd,
                )
            }
            OrbitLucideIcon(
                iconRes = OrbitLucideIcons.Bot,
                contentDescription = null,
                tint = colors.fgPrimary,
                size = OrbitSpacing.iconMd,
            )
            Text(
                text = stringResource(R.string.overview_title),
                modifier = Modifier.weight(1f).padding(start = 4.dp),
                style = type.title,
                color = colors.fgPrimary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            IconButton(onClick = {
                haptics.perform(OrbitHapticTier.SELECTION)
                onSearch()
            }) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.Search,
                    contentDescription = stringResource(R.string.nav_global_search),
                    tint = colors.fgSecondary,
                    size = OrbitSpacing.iconMd,
                )
            }
            IconButton(onClick = {
                haptics.perform(OrbitHapticTier.SELECTION)
                onSettings()
            }) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.Settings,
                    contentDescription = stringResource(R.string.nav_settings),
                    tint = colors.fgSecondary,
                    size = OrbitSpacing.iconMd,
                )
            }
        }
        HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)
        ui.lastError?.let {
            Text(
                text = it,
                color = colors.dangerRemoved,
                style = type.meta,
                modifier = Modifier.padding(top = OrbitSpacing.xs),
            )
        }
        LazyColumn(
            Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(8.dp),
            contentPadding = PaddingValues(vertical = 12.dp),
        ) {
            item {
                Text(
                    when {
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
                    style = type.body,
                    color = colors.fgSecondary,
                )
                if (ui.hosts.isEmpty()) {
                    TextButton(onClick = onPair) { Text(stringResource(R.string.nav_pair_host)) }
                }
                if (summary.tone == OverviewHealthTone.OFFLINE) {
                    TextButton(onClick = { ui.hosts.forEach { store.reconnectHost(it.hostId) } }) {
                        Text(stringResource(R.string.overview_reconnect))
                    }
                }
            }
            val since = briefing?.sinceLastVisit
            if (since != null && (since.completed > 0u || since.autoHandled > 0u)) {
                item(key = "since_last_visit") {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(10.dp))
                            .background(colors.surfaceRecessed)
                            .border(OrbitSpacing.hairline, colors.hairline, RoundedCornerShape(10.dp))
                            .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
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
                            style = type.metaMedium,
                            color = colors.fgPrimary,
                        )
                    }
                }
            }
            if (pending.isNotEmpty()) {
                item { Text(stringResource(R.string.overview_needs_decision), style = type.title) }
                items(
                    items = pending,
                    key = { "${it.hostId}::${it.agentId}::${it.permission.requestId}" },
                ) { row ->
                    val badgeText = when {
                        row.isPlanApproval -> stringResource(R.string.plan_review_title)
                        row.isSafeLowRisk -> stringResource(R.string.overview_risk_safe)
                        row.riskLevel != null -> stringResource(
                            R.string.overview_risk_level,
                            row.riskLevel.name.lowercase().replaceFirstChar { it.uppercase() },
                        )
                        else -> null
                    }
                    val badgeColor = when {
                        row.isPlanApproval -> colors.primary
                        row.isSafeLowRisk -> colors.directAdded
                        row.riskLevel == uniffi.orbit_ffi_uniffi.GuardianRiskLevel.HIGH ||
                            row.riskLevel == uniffi.orbit_ffi_uniffi.GuardianRiskLevel.CRITICAL -> colors.dangerRemoved
                        row.riskLevel == uniffi.orbit_ffi_uniffi.GuardianRiskLevel.MEDIUM -> colors.warning
                        else -> colors.fgSecondary
                    }
                    val commandPreview = row.permission.commandOrPath
                        .trim()
                        .takeIf { it.isNotEmpty() && it != row.permission.title.trim() }
                    OverviewRow(
                        title = row.permission.title,
                        detail = row.hostName + " · " + row.agentTitle,
                        badge = badgeText,
                        badgeColor = badgeColor,
                        codePreview = commandPreview,
                        avatarSeed = row.agentId,
                        avatarAsset = avatarAssignments[row.agentId],
                        avatarStatusColor = colors.warning,
                    ) {
                        store.markAgentReadOnCore(row.hostId, row.agentId)
                        store.selectHostAndAgent(row.hostId, row.agentId)
                    }
                }
                val safe = pending.filter { it.isSafeLowRisk }
                if (safe.isNotEmpty()) {
                    item {
                        Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            TextButton(
                                onClick = {
                                    haptics.perform(OrbitHapticTier.SUCCESS)
                                    safe
                                        .groupBy { it.hostId }
                                        .forEach { (host, rows) ->
                                            store.resolvePermissionsBatchSafe(
                                                host,
                                                rows.map { it.agentId to it.permission },
                                            )
                                        }
                                },
                            ) {
                                Text(stringResource(R.string.overview_batch_approve_safe, safe.size))
                            }
                            Text(
                                text = stringResource(R.string.overview_batch_approve_hint),
                                style = type.meta,
                                color = colors.fgMuted,
                                modifier = Modifier.padding(horizontal = 4.dp),
                            )
                        }
                    }
                }
            }
            val (active, recent) = sessions.partition { it.second.isForegroundRunning() }
            listOf(R.string.overview_active_sessions to active, R.string.recent_sessions to recent)
                .forEach { (label, rows) ->
                    if (rows.isNotEmpty()) {
                        item {
                            Text(
                                text = stringResource(label),
                                style = type.metaMedium,
                                color = colors.fgMuted,
                                modifier = Modifier.padding(top = OrbitSpacing.xs),
                            )
                        }
                    }
                    items(rows, key = { (h, ag) -> "${label}_${h}_${ag.agentId}" }) { (host, agent) ->
                        val statusDot = when {
                            agent.isAwaitingPermission -> colors.warning
                            agent.isForegroundRunning() -> colors.directAdded
                            else -> null
                        }
                        OverviewRow(
                            title = agent.title.ifBlank { agent.providerLabel },
                            detail = listOfNotNull(
                                ui.hosts.find { it.hostId == host }?.displayName,
                                agent.statusLabel,
                            ).joinToString(" · "),
                            avatarSeed = agent.agentId,
                            avatarAsset = avatarAssignments[agent.agentId],
                            avatarStatusColor = statusDot,
                        ) {
                            store.markAgentReadOnCore(host, agent.agentId)
                            store.selectHostAndAgent(host, agent.agentId)
                        }
                    }
                }
        }
        if (ui.hosts.isNotEmpty()) {
            if (listening) {
                Text(stringResource(R.string.composer_voice_listening), style = type.meta)
            }
            Row(
                Modifier.fillMaxWidth().padding(vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                OutlinedTextField(
                    value = draft,
                    onValueChange = { draft = it },
                    modifier = Modifier.weight(1f),
                    maxLines = 4,
                    placeholder = {
                        Text(
                            stringResource(R.string.overview_composer_placeholder),
                            style = type.body,
                        )
                    },
                )
                ComposerAction(
                    draft.isNotBlank(),
                    false,
                    true,
                    { draft = listOf(draft, it).filter(String::isNotBlank).joinToString(" ") },
                    { listening = it },
                    {
                        val sent = draft
                        store.sendPersonalAgentPrompt(sent) { if (draft == sent) draft = "" }
                    },
                    {},
                    { if (it == dev.orbit.android.ui.composer.VoiceNavigation.SEARCH) onSearch() },
                )
            }
        }
    }
}

/**
 * Persistent `304.dp` trailing Personal Agent Briefing Rail for wide screens (`>= 1024.dp`) (`H-07`, `H-08`).
 * Backed directly by `store.fetchPersonalAgentBriefing()` with deterministic `OrbitSubagentAvatar` assignments.
 */
@Composable
internal fun PersonalAgentBriefingRail(
    ui: OrbitUiState,
    store: OrbitAndroidStore,
    onClose: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val scope = rememberCoroutineScope()

    var briefing by remember { mutableStateOf<FfiPersonalAgentBriefing?>(null) }
    var activityEntries by remember { mutableStateOf<List<FfiPersonalAgentActivityEntry>>(emptyList()) }
    var refreshNonce by remember { mutableIntStateOf(0) }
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

    val primaryRouterHostId = remember(ui.routerHosts, ui.selectedHostId) {
        ui.routerHosts.firstOrNull { it.activeRouterAgentId != null && it.online }?.hostId
            ?: ui.routerHosts.firstOrNull { it.routerEnabled && it.online }?.hostId
            ?: ui.selectedHostId
    }

    LaunchedEffect(
        refreshNonce,
        ui.selectedHostId,
        ui.hosts.size,
        ui.hostDetail?.revision,
        ui.totalPendingApprovals,
        primaryRouterHostId,
    ) {
        val fetched = store.fetchPersonalAgentBriefing(primaryRouterHostId)
        briefing = fetched
        val activityHost = fetched?.personalAgent?.hostId?.takeIf { it.isNotBlank() }
            ?: primaryRouterHostId
            ?: ui.selectedHostId
        if (!activityHost.isNullOrBlank()) {
            when (val outcome = store.fetchPersonalAgentActivity(hostId = activityHost, limit = 30u)) {
                is OrbitScopedOutcome.Success -> activityEntries = outcome.value
                is OrbitScopedOutcome.Failure, OrbitScopedOutcome.Stale -> Unit
            }
        }
    }

    val needsYou = briefing?.needsYou.orEmpty()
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
    val waitingItems = briefing?.waiting.orEmpty()
    val briefingHosts = briefing?.hosts.orEmpty()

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
                    style = typography.title,
                )
            },
            text = {
                Text(
                    text = "Plans and high-risk actions always require individual review.",
                    style = typography.subhead,
                )
            },
            confirmButton = {
                TextButton(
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
                                        val rid = item.requestId?.takeIf { it.isNotBlank() } ?: return@mapNotNull null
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
                                    if (outcome is OrbitScopedOutcome.Success) {
                                        totalResolved += outcome.value.resolvedCount.toLong()
                                    }
                                }
                                if (totalResolved > 0L) {
                                    haptics.perform(OrbitHapticTier.SUCCESS)
                                    store.showToast("Approved $totalResolved")
                                    store.reloadFleet()
                                    store.refreshSelectedHost()
                                }
                                refreshNonce++
                            } finally {
                                isBatchApproving = false
                            }
                        }
                    },
                ) {
                    Text(
                        text = "Approve All",
                        color = colors.primary,
                        style = typography.subheadSemiBold,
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
        Box(
            modifier = Modifier
                .width(OrbitSpacing.hairline)
                .fillMaxHeight()
                .background(colors.hairline),
        )
        Column(
            modifier = Modifier
                .weight(1f)
                .fillMaxHeight()
                .statusBarsPadding()
                .navigationBarsPadding(),
        ) {
            // Rail Header
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .height(OrbitSpacing.topBarHeight)
                    .padding(horizontal = OrbitSpacing.md),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.Bot,
                    contentDescription = null,
                    tint = colors.fgPrimary,
                    size = 16.dp,
                )
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = stringResource(R.string.wave1_shell_briefing_title),
                        style = typography.subheadSemiBold,
                        color = colors.fgPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    val counts = briefing?.counts
                    if (counts != null) {
                        Text(
                            text = "${counts.hostsOnline}/${counts.hostsTotal} · ${counts.running} active",
                            style = typography.meta,
                            color = colors.fgMuted,
                            maxLines = 1,
                        )
                    }
                }
                Box(
                    modifier = Modifier
                        .size(32.dp)
                        .clip(CircleShape)
                        .clickable {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            refreshNonce++
                        },
                    contentAlignment = Alignment.Center,
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.RefreshCw,
                        contentDescription = stringResource(R.string.nav_refresh),
                        tint = colors.fgSecondary,
                        size = 14.dp,
                    )
                }
                Box(
                    modifier = Modifier
                        .size(32.dp)
                        .clip(CircleShape)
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
                        size = 14.dp,
                    )
                }
            }
            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

            LazyColumn(
                modifier = Modifier.weight(1f).fillMaxWidth(),
                contentPadding = PaddingValues(OrbitSpacing.md),
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
            ) {
                val since = briefing?.sinceLastVisit
                if (!awayDismissed && since != null && (since.completed > 0u || since.autoHandled > 0u)) {
                    item(key = "rail_away_banner") {
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(10.dp))
                                .background(colors.surfaceRecessed)
                                .border(OrbitSpacing.hairline, colors.hairline, RoundedCornerShape(10.dp))
                                .padding(horizontal = OrbitSpacing.sm, vertical = 8.dp),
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
                                style = typography.metaMedium,
                                color = colors.fgPrimary,
                                modifier = Modifier.weight(1f),
                            )
                            Box(
                                modifier = Modifier
                                    .size(22.dp)
                                    .clip(CircleShape)
                                    .clickable { awayDismissed = true },
                                contentAlignment = Alignment.Center,
                            ) {
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.X,
                                    contentDescription = stringResource(R.string.nav_close),
                                    tint = colors.fgMuted,
                                    size = 11.dp,
                                )
                            }
                        }
                    }
                }

                // Section 1: Needs You (with batch Approve action for safe low-risk decisions, `H-07`)
                if (needsYou.isNotEmpty()) {
                    item(key = "rail_hdr_needs_you") {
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
                                    Box(
                                        modifier = Modifier
                                            .height(22.dp)
                                            .clip(CircleShape)
                                            .background(colors.primary, CircleShape)
                                            .clickable(enabled = !isBatchApproving) {
                                                haptics.perform(OrbitHapticTier.ACTION)
                                                confirmBatchApprove = true
                                            }
                                            .padding(horizontal = 8.dp),
                                        contentAlignment = Alignment.Center,
                                    ) {
                                        Text(
                                            text = "Approve ${batchEligibleItems.size}",
                                            style = typography.metaSemiBold.copy(fontSize = 11.sp),
                                            color = colors.onPrimary,
                                            maxLines = 1,
                                        )
                                    }
                                }
                            } else {
                                null
                            },
                        )
                    }
                    if (!collapsedNeedsYou) {
                        itemsIndexed(
                            items = needsYou,
                            key = { idx, decision -> "rail_ny_${decision.key}_$idx" },
                        ) { _, decision ->
                            BriefingDecisionCard(
                                decision = decision,
                                avatarAsset = avatarMap[decision.agentId],
                                onAllow = {
                                    decision.requestId?.takeIf { it.isNotBlank() }?.let { reqId ->
                                        haptics.perform(OrbitHapticTier.SUCCESS)
                                        store.resolvePermissionForHost(
                                            decision.hostId,
                                            decision.agentId,
                                            reqId,
                                            "allow",
                                        )
                                        refreshNonce++
                                    }
                                },
                                onDeny = {
                                    decision.requestId?.takeIf { it.isNotBlank() }?.let { reqId ->
                                        haptics.perform(OrbitHapticTier.WARNING)
                                        store.resolvePermissionForHost(
                                            decision.hostId,
                                            decision.agentId,
                                            reqId,
                                            "deny",
                                        )
                                        refreshNonce++
                                    }
                                },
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
                    item(key = "rail_hdr_in_progress") {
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
                        val visibleInProgress = if (showAllInProgress) inProgressWorkers else inProgressWorkers.take(5)
                        itemsIndexed(
                            items = visibleInProgress,
                            key = { idx, w -> "rail_ip_${w.hostId}_${w.agentId}_$idx" },
                        ) { _, worker ->
                            BriefingWorkerRow(
                                worker = worker,
                                avatarAsset = avatarMap[worker.agentId],
                                showHost = briefingHosts.size > 1,
                                onClick = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    store.markAgentReadOnCore(worker.hostId, worker.agentId)
                                    store.selectHostAndAgent(worker.hostId, worker.agentId)
                                },
                            )
                        }
                        if (inProgressWorkers.size > 5) {
                            item(key = "rail_ip_more") {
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
                    item(key = "rail_hdr_waiting") {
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
                        itemsIndexed(
                            items = waitingItems,
                            key = { idx, item -> "rail_wait_${item.key}_$idx" },
                        ) { _, waitItem ->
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
                    item(key = "rail_hdr_completed") {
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
                                Text(
                                    text = "Archive Done",
                                    style = typography.metaMedium.copy(fontSize = 11.sp),
                                    color = if (isArchivingDone) colors.fgMuted else colors.fgSecondary,
                                    maxLines = 1,
                                    modifier = Modifier
                                        .clip(RoundedCornerShape(6.dp))
                                        .clickable(enabled = !isArchivingDone) {
                                            haptics.perform(OrbitHapticTier.ACTION)
                                            isArchivingDone = true
                                            val targets = completedWorkers.map { it.hostId to it.agentId }
                                            store.archiveAgentsForHosts(targets)
                                            scope.launch {
                                                try {
                                                    delay(260)
                                                    refreshNonce++
                                                } finally {
                                                    isArchivingDone = false
                                                }
                                            }
                                        }
                                        .padding(horizontal = 6.dp, vertical = 2.dp),
                                )
                            },
                        )
                    }
                    if (!collapsedCompleted) {
                        val visibleCompleted = if (showAllCompleted) completedWorkers else completedWorkers.take(6)
                        itemsIndexed(
                            items = visibleCompleted,
                            key = { idx, w -> "rail_done_${w.hostId}_${w.agentId}_$idx" },
                        ) { _, worker ->
                            BriefingWorkerRow(
                                worker = worker,
                                avatarAsset = avatarMap[worker.agentId],
                                showHost = briefingHosts.size > 1,
                                onClick = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    store.markAgentReadOnCore(worker.hostId, worker.agentId)
                                    store.selectHostAndAgent(worker.hostId, worker.agentId)
                                },
                            )
                        }
                        if (completedWorkers.size > 6) {
                            item(key = "rail_done_more") {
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
                if (activityEntries.isNotEmpty()) {
                    item(key = "rail_hdr_handled") {
                        BriefingSectionHeader(
                            title = "Handled for You",
                            count = activityEntries.size,
                            accent = null,
                            collapsed = collapsedHandled,
                            onToggle = {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                collapsedHandled = !collapsedHandled
                            },
                        )
                    }
                    if (!collapsedHandled) {
                        val visibleActivity = if (showAllActivity) activityEntries else activityEntries.take(5)
                        itemsIndexed(
                            items = visibleActivity,
                            key = { idx, entry -> "rail_act_${entry.seq}_${entry.timestampMs}_$idx" },
                        ) { _, entry ->
                            val entryKey = "${entry.seq}:${entry.timestampMs}"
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
                        if (activityEntries.size > 5) {
                            item(key = "rail_act_more") {
                                BriefingShowMoreRow(
                                    expanded = showAllActivity,
                                    hiddenCount = activityEntries.size - 5,
                                    onToggle = {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        showAllActivity = !showAllActivity
                                    },
                                )
                            }
                        }
                    }
                }

                // Section 6: Hosts (strictly when > 1 host per `.interface-design/system.md`)
                if (briefingHosts.size > 1) {
                    item(key = "rail_hdr_hosts") {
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
                        items(briefingHosts, key = { "rail_host_${it.hostId}" }) { bHost ->
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(RoundedCornerShape(8.dp))
                                    .clickable {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        store.selectHost(bHost.hostId)
                                    }
                                    .padding(horizontal = 6.dp, vertical = 6.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                Box(
                                    modifier = Modifier
                                        .size(7.dp)
                                        .clip(CircleShape)
                                        .background(if (bHost.online) colors.directAdded else colors.fgMuted),
                                )
                                Text(
                                    text = bHost.name,
                                    style = typography.subheadMedium,
                                    color = colors.fgPrimary,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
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
                                    color = if (bHost.online) colors.directAdded else colors.fgMuted,
                                )
                            }
                        }
                    }
                }

                // Calm empty state
                if (needsYou.isEmpty() &&
                    inProgressWorkers.isEmpty() &&
                    waitingItems.isEmpty() &&
                    completedWorkers.isEmpty() &&
                    activityEntries.isEmpty()
                ) {
                    item(key = "rail_all_quiet") {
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
                                tint = colors.fgMuted,
                                size = 22.dp,
                            )
                            Text(
                                text = stringResource(R.string.wave1_shell_briefing_all_quiet),
                                style = typography.subhead,
                                color = colors.fgMuted,
                            )
                        }
                    }
                }
            }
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
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(vertical = 2.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Row(
            modifier = Modifier
                .weight(1f)
                .clip(RoundedCornerShape(6.dp))
                .clickable(onClick = onToggle)
                .padding(vertical = 2.dp),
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
                color = accent ?: colors.fgMuted,
                maxLines = 1,
            )
            Text(
                text = count.toString(),
                style = typography.meta,
                color = accent ?: colors.fgMuted,
                maxLines = 1,
            )
        }
        trailingAction?.invoke()
        Box(
            modifier = Modifier
                .size(22.dp)
                .clip(CircleShape)
                .clickable(onClick = onToggle),
            contentAlignment = Alignment.Center,
        ) {
            OrbitLucideIcon(
                iconRes = if (collapsed) OrbitLucideIcons.ChevronRight else OrbitLucideIcons.ChevronDown,
                contentDescription = null,
                tint = colors.fgMuted,
                size = 13.dp,
            )
        }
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
            .clip(RoundedCornerShape(8.dp))
            .clickable(onClick = onToggle)
            .padding(horizontal = 6.dp, vertical = 4.dp),
        contentAlignment = Alignment.CenterStart,
    ) {
        Text(
            text = if (expanded) "Show less" else "Show $hiddenCount more",
            style = typography.metaMedium,
            color = colors.fgMuted,
        )
    }
}

private fun briefingActorDisplayLabel(actor: String): String = when (actor.trim().lowercase()) {
    "personal_agent" -> "Personal Agent"
    "guardian_tier1" -> "Guardian"
    else -> "Rule"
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
    val shape = RoundedCornerShape(10.dp)

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(shape)
            .background(colors.surfaceRecessed, shape)
            .border(OrbitSpacing.hairline, colors.hairline, shape)
            .clickable(onClick = onToggleExpand)
            .padding(horizontal = 8.dp, vertical = 7.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.Top,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            OrbitLucideIcon(
                iconRes = if (isDenied) OrbitLucideIcons.X else OrbitLucideIcons.Check,
                contentDescription = null,
                tint = decisionColor,
                size = 12.dp,
                modifier = Modifier.padding(top = 3.dp),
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
                        style = typography.subheadMedium.copy(fontSize = 12.5.sp),
                        color = colors.fgPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f),
                    )
                    val elapsed = compactElapsedFromMs(entry.timestampMs)
                    if (elapsed.isNotEmpty()) {
                        Text(
                            text = elapsed,
                            style = typography.meta,
                            color = colors.fgMuted,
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
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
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
                        color = colors.fgMuted,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
            if (onOpenAgent != null) {
                Box(
                    modifier = Modifier
                        .size(24.dp)
                        .clip(CircleShape)
                        .clickable(onClick = onOpenAgent),
                    contentAlignment = Alignment.Center,
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.ArrowUpRight,
                        contentDescription = stringResource(R.string.wave1_shell_briefing_open),
                        tint = colors.fgMuted,
                        size = 12.dp,
                    )
                }
            }
        }
        if (expanded && entry.reason.isNotBlank()) {
            Text(
                text = entry.reason.trim(),
                style = typography.meta,
                color = colors.fgMuted,
                modifier = Modifier.padding(start = 18.dp),
            )
        }
    }
}

@Composable
private fun BriefingDecisionCard(
    decision: FfiBriefingDecision,
    avatarAsset: OrbitSubagentAvatarAsset?,
    onAllow: () -> Unit,
    onDeny: () -> Unit,
    onOpen: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val isHighRisk = decision.riskLevel?.lowercase() in setOf("high", "critical")
    val borderAccent = if (decision.kind == FfiBriefingDecisionKind.ERROR || isHighRisk) {
        colors.dangerRemoved
    } else {
        colors.warning
    }
    val shape = RoundedCornerShape(12.dp)
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(shape)
            .background(colors.elevated, shape)
            .border(1.dp, borderAccent.copy(alpha = 0.55f), shape)
            .clickable(onClick = onOpen)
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
                Text(
                    text = listOf(decision.hostName, compactElapsedFromMs(decision.updatedAtMs))
                        .filter { it.isNotBlank() }
                        .joinToString(" · "),
                    style = typography.meta,
                    color = colors.fgMuted,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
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
                    .clip(RoundedCornerShape(8.dp))
                    .background(colors.surfaceRecessed)
                    .padding(horizontal = 8.dp, vertical = 6.dp),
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
                            color = colors.fgMuted,
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
            }
        }
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.End),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            if (decision.kind == FfiBriefingDecisionKind.PERMISSION && !decision.requestId.isNullOrBlank()) {
                Box(
                    modifier = Modifier
                        .height(28.dp)
                        .clip(CircleShape)
                        .background(colors.dangerRemoved.copy(alpha = 0.12f), CircleShape)
                        .clickable(onClick = onDeny)
                        .padding(horizontal = 10.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text = stringResource(R.string.wave1_shell_briefing_deny),
                        style = typography.metaSemiBold,
                        color = colors.dangerRemoved,
                    )
                }
                Box(
                    modifier = Modifier
                        .height(28.dp)
                        .clip(CircleShape)
                        .background(colors.primary, CircleShape)
                        .clickable(onClick = onAllow)
                        .padding(horizontal = 10.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text = stringResource(R.string.wave1_shell_briefing_allow),
                        style = typography.metaSemiBold,
                        color = colors.onPrimary,
                    )
                }
            }
            Box(
                modifier = Modifier
                    .height(28.dp)
                    .clip(CircleShape)
                    .background(colors.subtleFill, CircleShape)
                    .clickable(onClick = onOpen)
                    .padding(horizontal = 10.dp),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = stringResource(R.string.wave1_shell_briefing_open),
                    style = typography.metaMedium,
                    color = colors.fgPrimary,
                )
            }
        }
    }
}

@Composable
private fun BriefingWorkerRow(
    worker: FfiBriefingWorker,
    avatarAsset: OrbitSubagentAvatarAsset?,
    showHost: Boolean,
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
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = 40.dp)
            .clip(RoundedCornerShape(10.dp))
            .clickable(onClick = onClick)
            .padding(horizontal = 6.dp, vertical = 5.dp),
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
                    style = typography.subheadMedium.copy(fontSize = 13.sp, fontWeight = FontWeight.Medium),
                    color = colors.fgPrimary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                val elapsed = compactElapsedFromMs(worker.updatedAtMs)
                if (elapsed.isNotEmpty()) {
                    Text(
                        text = elapsed,
                        style = typography.meta,
                        color = colors.fgMuted,
                        maxLines = 1,
                    )
                }
            }
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                OrbitProviderIcon(provider = worker.provider, size = 11.dp)
                val stateLabel = worker.state.name.lowercase().replaceFirstChar { it.uppercase() }
                val meta = buildList {
                    add(OrbitFormatters.providerShortLabel(worker.provider))
                    add(stateLabel)
                    if (showHost && worker.hostName.isNotBlank()) add(worker.hostName)
                }.joinToString(" · ")
                val stateColor = when (worker.state) {
                    FfiBriefingWorkerState.ERROR -> colors.dangerRemoved
                    FfiBriefingWorkerState.AWAITING -> colors.warning
                    else -> colors.fgMuted
                }
                Text(
                    text = meta,
                    style = typography.meta,
                    color = stateColor,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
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
            .clip(RoundedCornerShape(10.dp))
            .clickable(onClick = onClick)
            .padding(horizontal = 6.dp, vertical = 6.dp),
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
                    style = typography.meta,
                    color = colors.fgMuted,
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
    onClick: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val shape = RoundedCornerShape(12.dp)
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(shape)
            .background(colors.elevated, shape)
            .border(0.5.dp, colors.hairline, shape)
            .clickable(onClick = onClick)
            .heightIn(min = 48.dp)
            .padding(12.dp),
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
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(
                    title,
                    style = OrbitTheme.typography.subheadMedium,
                    color = colors.fgPrimary,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                if (!badge.isNullOrBlank()) {
                    Text(
                        text = badge,
                        style = OrbitTheme.typography.metaSemiBold,
                        color = badgeColor,
                        maxLines = 1,
                        modifier = Modifier
                            .background(badgeColor.copy(alpha = 0.14f), RoundedCornerShape(6.dp))
                            .padding(horizontal = 6.dp, vertical = 2.dp),
                    )
                }
            }
            Text(
                detail,
                style = OrbitTheme.typography.meta,
                color = colors.fgSecondary,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
            if (!codePreview.isNullOrBlank()) {
                Text(
                    text = codePreview,
                    style = OrbitTheme.typography.code,
                    color = colors.fgMuted,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}

@Composable
internal fun HostConnectionBanner(ui: OrbitUiState, store: OrbitAndroidStore) {
    val host = ui.selectedHost ?: return
    val state = host.connectionState
    if (
        state == uniffi.orbit_ffi_uniffi.FfiConnectionState.ONLINE_DIRECT ||
            state == uniffi.orbit_ffi_uniffi.FfiConnectionState.ONLINE_RELAY
    ) {
        return
    }
    val offline = state == uniffi.orbit_ffi_uniffi.FfiConnectionState.DISCONNECTED
    Row(
        Modifier.fillMaxWidth()
            .background(OrbitTheme.colors.surfaceRecessed)
            .padding(horizontal = 12.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        OrbitLucideIcon(
            iconRes = if (offline) OrbitLucideIcons.WifiOff else OrbitLucideIcons.RefreshCw,
            contentDescription = null,
            tint = if (offline) OrbitTheme.colors.dangerRemoved else OrbitTheme.colors.warning,
            size = 14.dp,
        )
        Text(
            stringResource(
                if (offline) R.string.stage_offline_banner else R.string.stage_connecting_banner,
                host.displayName,
            ),
            Modifier.weight(1f).padding(vertical = 8.dp),
            style = OrbitTheme.typography.meta,
            color = OrbitTheme.colors.fgPrimary,
        )
        if (offline) {
            TextButton(onClick = { store.reconnectHost(host.hostId) }) {
                Text(stringResource(R.string.overview_reconnect))
            }
        }
    }
}
