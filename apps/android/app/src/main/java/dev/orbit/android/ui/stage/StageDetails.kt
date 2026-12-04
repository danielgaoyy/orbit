package dev.orbit.android.ui.stage

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.store.PlanApprovalSpec
import dev.orbit.android.store.isAsyncWorkRunning
import dev.orbit.android.store.isForegroundRunning
import dev.orbit.android.store.isSessionInFlight
import dev.orbit.android.ui.sheets.loadSavedDefaultPermissionMode
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitSubagentAvatar
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.orbitSubagentAvatarForSlug
import kotlinx.coroutines.delay
import uniffi.orbit_ffi_uniffi.FfiAgentMessageDeliveryStatus
import uniffi.orbit_ffi_uniffi.FfiAgentMessageKind
import uniffi.orbit_ffi_uniffi.FfiAgentMessageVisibility
import uniffi.orbit_ffi_uniffi.FfiProviderSubagentEvent
import uniffi.orbit_ffi_uniffi.FfiSessionMode
import uniffi.orbit_ffi_uniffi.FfiTimelineItem
import uniffi.orbit_ffi_uniffi.FfiToolStatus
import uniffi.orbit_ffi_uniffi.PlanApprovalAction
import uniffi.orbit_ffi_uniffi.SessionMode

@Composable
internal fun StageLineage(ui: OrbitUiState, store: OrbitAndroidStore) {
    val agent = ui.activeAgent ?: return
    val host = ui.selectedHostId ?: return
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val members = ui.hostDetail?.agents.orEmpty().filter { it.agentId != agent.agentId }
    val children =
        members.filter { it.parentAgentId == agent.agentId && (it.parentHostId ?: host) == host }
    val peers =
        members.filter {
            it.workspaceId == agent.workspaceId &&
                it.parentAgentId == agent.parentAgentId &&
                it.parentHostId == agent.parentHostId &&
                agent.workspaceId.isNotBlank()
        }
    val providerChildren =
        ui.agentStage?.insights?.subagents.orEmpty().filter {
            it.childAgentId == null && it.providerSubagentId != null
        }
    var selectedProviderChild by remember { mutableStateOf<String?>(null) }
    selectedProviderChild?.let { id ->
        val activeSubagent = providerChildren.firstOrNull { it.providerSubagentId == id }
        val isSubagentRunning = activeSubagent?.status == FfiToolStatus.RUNNING
        val subagentLastSeq = activeSubagent?.lastSeq ?: 0uL
        var events by remember(host, agent.agentId, id) {
            mutableStateOf<List<FfiProviderSubagentEvent>>(emptyList())
        }
        var error by remember(host, agent.agentId, id) { mutableStateOf<String?>(null) }
        var opened by remember(host, agent.agentId, id) { mutableStateOf(false) }

        // Key ONLY on subagent-specific state (never parent agentStage.revision) with debounce (`P1-5`).
        LaunchedEffect(host, agent.agentId, id, activeSubagent?.status, subagentLastSeq) {
            if (opened) {
                delay(500L)
            }
            try {
                val shouldOpen = !opened
                events = store.providerTimeline(host, agent.agentId, id, shouldOpen)
                opened = true
                error = null
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                error = e.localizedMessage
            }
        }

        // Calm periodic refresh while the provider subagent is actively running.
        LaunchedEffect(host, agent.agentId, id, isSubagentRunning) {
            if (!isSubagentRunning) return@LaunchedEffect
            while (true) {
                delay(3_000L)
                try {
                    events = store.providerTimeline(host, agent.agentId, id, false)
                    error = null
                } catch (e: kotlinx.coroutines.CancellationException) {
                    throw e
                } catch (e: Exception) {
                    error = e.localizedMessage
                }
            }
        }
        dev.orbit.android.ui.sheets.ToolSheet(
            R.string.stage_lineage_subagents,
            { selectedProviderChild = null },
        ) {
            error?.let { Text(it, color = colors.dangerRemoved) }
            LazyColumn {
                items(events.size) { i ->
                    Text(
                        events[i].summaryText,
                        style = typography.body,
                        color = colors.fgPrimary,
                        modifier = Modifier.padding(vertical = 4.dp),
                    )
                }
            }
        }
    }
    if (
        children.isEmpty() &&
            peers.isEmpty() &&
            providerChildren.isEmpty() &&
            agent.parentAgentId == null
    ) {
        return
    }

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .horizontalScroll(rememberScrollState())
            .padding(horizontal = OrbitSpacing.lg, vertical = 4.dp),
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        agent.parentAgentId?.let { parent ->
            val parentCard = members.find { it.agentId == parent }
            val pillShape = CircleShape
            Row(
                modifier = Modifier
                    .clip(pillShape)
                    .background(colors.subtleFill, pillShape)
                    .border(OrbitSpacing.hairline, colors.hairline, pillShape)
                    .clickable { store.selectHostAndAgent(agent.parentHostId ?: host, parent) }
                    .padding(horizontal = 10.dp, vertical = 5.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(5.dp),
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.CornerDownRight,
                    contentDescription = null,
                    tint = colors.fgMuted,
                    size = 12.dp,
                )
                Text(
                    text = stringResource(R.string.stage_lineage_parent) +
                        " · " +
                        (parentCard?.title?.ifBlank { parentCard.providerLabel } ?: parent),
                    style = typography.metaMedium,
                    color = colors.fgSecondary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }

        providerChildren.forEach { child ->
            val pillShape = CircleShape
            Row(
                modifier = Modifier
                    .clip(pillShape)
                    .background(colors.subtleFill, pillShape)
                    .border(OrbitSpacing.hairline, colors.hairline, pillShape)
                    .clickable { selectedProviderChild = child.providerSubagentId }
                    .padding(horizontal = 8.dp, vertical = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                OrbitSubagentAvatar(
                    seed = child.id,
                    size = 18.dp,
                    assetOverride = orbitSubagentAvatarForSlug(child.avatarSlug),
                )
                Text(
                    text = child.role.ifBlank { child.id },
                    style = typography.metaMedium,
                    color = colors.fgSecondary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }

        listOf(R.string.stage_lineage_subagents to children, R.string.stage_lineage_peers to peers)
            .forEach { (label, rows) ->
                rows.forEach { row ->
                    val isRowActive = if (label == R.string.stage_lineage_subagents) {
                        row.isSessionInFlight()
                    } else {
                        row.isForegroundRunning() || row.isAsyncWorkRunning()
                    }
                    val statusDot = when {
                        row.isAwaitingPermission -> colors.warning
                        isRowActive -> colors.primary
                        else -> null
                    }
                    val borderCol = if (row.isAwaitingPermission) {
                        colors.warning.copy(alpha = 0.55f)
                    } else {
                        colors.hairline
                    }
                    val pillShape = CircleShape
                    Row(
                        modifier = Modifier
                            .clip(pillShape)
                            .background(colors.subtleFill, pillShape)
                            .border(OrbitSpacing.hairline, borderCol, pillShape)
                            .clickable { store.selectHostAndAgent(host, row.agentId) }
                            .padding(horizontal = 8.dp, vertical = 4.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        OrbitSubagentAvatar(
                            seed = row.agentId,
                            size = 18.dp,
                            statusDotColor = statusDot,
                        )
                        Text(
                            text = row.title.ifBlank {
                                stringResource(label) + " · " + row.providerLabel
                            },
                            style = typography.metaMedium,
                            color = if (row.isAwaitingPermission) colors.warning else colors.fgSecondary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
            }
    }
}

@Composable
internal fun AgentMessageBody(
    message: FfiTimelineItem.AgentMessage,
    onInterruptDeliver: (() -> Unit)? = null,
    onOpenSourceAgent: ((hostId: String, agentId: String) -> Unit)? = null,
    currentHostId: String? = null,
) {
    if (message.visibility == FfiAgentMessageVisibility.HIDDEN) return

    val resolvedSourceTitle = (message.displaySourceTitle ?: message.sourceTitle)?.takeIf { it.isNotBlank() }
    // Delegated incoming direct message -> right-aligned "From <source>" bubble (`H-12`)
    if (message.visibility == FfiAgentMessageVisibility.DIRECT_PROMPT_BUBBLE ||
        (message.kind == FfiAgentMessageKind.DIRECT_MESSAGE && resolvedSourceTitle != null)
    ) {
        DelegatedPromptBubbleRow(
            message = message,
            onOpenSourceAgent = onOpenSourceAgent,
            currentHostId = currentHostId,
            onInterruptDeliver = onInterruptDeliver,
        )
        return
    }

    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val cleanBody = message.cleanText
    val useRawBlocks = canRenderAgentMessageBlocks(message)
    val displayText = cleanBody ?: message.text
    Column(
        modifier = Modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
    ) {
        if (resolvedSourceTitle != null) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(5.dp),
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.Bot,
                    contentDescription = null,
                    tint = colors.fgMuted,
                    size = 12.dp,
                )
                Text(
                    text = stringResource(R.string.stage_w1_from_source, resolvedSourceTitle),
                    style = typography.metaMedium,
                    color = colors.fgMuted,
                )
            }
        }
        MarkdownBlocks(
            blocks = if (useRawBlocks) message.blocks else emptyList(),
            fallbackText = displayText,
        )
        message.deliveryStatus?.let { status ->
            val label = when (status) {
                FfiAgentMessageDeliveryStatus.QUEUED -> R.string.stage_delivery_queued
                FfiAgentMessageDeliveryStatus.DISPATCHED -> R.string.stage_delivery_dispatched
                FfiAgentMessageDeliveryStatus.SETTLED -> R.string.stage_delivery_settled
                FfiAgentMessageDeliveryStatus.DROPPED -> R.string.stage_delivery_dropped
            }
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(
                    stringResource(label),
                    Modifier
                        .border(0.5.dp, colors.hairline, RoundedCornerShape(6.dp))
                        .padding(horizontal = 8.dp, vertical = 2.dp),
                    style = typography.meta,
                    color = if (status == FfiAgentMessageDeliveryStatus.DROPPED) colors.dangerRemoved else colors.fgSecondary,
                )
                if (status == FfiAgentMessageDeliveryStatus.QUEUED && onInterruptDeliver != null) {
                    TextButton(
                        onClick = onInterruptDeliver,
                        contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp),
                    ) {
                        Text(
                            stringResource(R.string.stage_interrupt_deliver),
                            style = typography.metaMedium,
                            color = colors.primary,
                        )
                    }
                }
            }
        }
    }
}

@Composable
internal fun PlanReview(plan: PlanApprovalSpec, store: OrbitAndroidStore) =
    key(plan.requestId) {
        val context = LocalContext.current
        var expanded by rememberSaveable(plan.requestId) { mutableStateOf(false) }
        var edits by rememberSaveable(plan.requestId) { mutableStateOf(plan.planMarkdown) }
        var feedback by rememberSaveable(plan.requestId) { mutableStateOf("") }
        var modeExplicitlySelected by remember(plan.requestId) { mutableStateOf(false) }
        var mode by remember(plan.requestId) {
            val saved = loadSavedDefaultPermissionMode(context)
            mutableStateOf<SessionMode>(
                when (saved) {
                    FfiSessionMode.Auto -> SessionMode.Auto
                    FfiSessionMode.AcceptEdits -> SessionMode.AcceptEdits
                    FfiSessionMode.FullAccess -> SessionMode.FullAccess
                    else -> SessionMode.Default
                }
            )
        }
        var editing by rememberSaveable(plan.requestId) { mutableStateOf(false) }
        val isEdited = remember(plan.planMarkdown, edits) {
            plan.planMarkdown.replace("\r\n", "\n").trim() != edits.replace("\r\n", "\n").trim()
        }
        val canRequestChanges = feedback.isNotBlank() || isEdited
        Surface(
            onClick = { expanded = true },
            modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp),
            color = OrbitTheme.colors.elevated,
            shape = RoundedCornerShape(12.dp),
            border = BorderStroke(0.5.dp, OrbitTheme.colors.hairline),
        ) {
            Column(Modifier.heightIn(min = 48.dp).padding(12.dp)) {
                Text(
                    stringResource(R.string.plan_review_title),
                    style = OrbitTheme.typography.subheadMedium,
                )
                Text(
                    edits
                        .lineSequence()
                        .firstOrNull { it.isNotBlank() }
                        .orEmpty()
                        .trimStart('#', ' '),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    style = OrbitTheme.typography.meta,
                    color = OrbitTheme.colors.fgSecondary,
                )
            }
        }
        if (expanded)
            AlertDialog(
                onDismissRequest = { expanded = false },
                title = { Text(stringResource(R.string.plan_review_title)) },
                text = {
                    Column(
                        modifier = Modifier.verticalScroll(rememberScrollState()),
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        TextButton(onClick = { editing = !editing }) {
                            Text(
                                stringResource(
                                    if (editing) R.string.plan_tab_preview
                                    else R.string.plan_tab_edit
                                )
                            )
                        }
                        if (!editing) MarkdownBlocks(blocks = emptyList(), fallbackText = edits)
                        else
                            OutlinedTextField(
                                edits,
                                { edits = it },
                                modifier = Modifier.fillMaxWidth(),
                                label = { Text(stringResource(R.string.plan_tab_edit)) },
                            )
                        OutlinedTextField(
                            feedback,
                            { feedback = it },
                            modifier = Modifier.fillMaxWidth(),
                            label = { Text(stringResource(R.string.plan_feedback_placeholder)) },
                        )
                        TextButton(
                            onClick = {
                                if (!modeExplicitlySelected) {
                                    modeExplicitlySelected = true
                                } else {
                                    mode = when (mode) {
                                        SessionMode.Default -> SessionMode.Auto
                                        SessionMode.Auto -> SessionMode.AcceptEdits
                                        SessionMode.AcceptEdits -> SessionMode.FullAccess
                                        else -> SessionMode.Default
                                    }
                                }
                            }
                        ) {
                            val modeFfi = when (mode) {
                                SessionMode.Auto -> FfiSessionMode.Auto
                                SessionMode.AcceptEdits -> FfiSessionMode.AcceptEdits
                                SessionMode.FullAccess -> FfiSessionMode.FullAccess
                                else -> FfiSessionMode.Default
                            }
                            val modeSummary =
                                if (modeExplicitlySelected) {
                                    OrbitFormatters.sessionModeLabel(modeFfi)
                                } else {
                                    stringResource(R.string.plan_mode_restore_previous)
                                }
                            Text(
                                stringResource(R.string.plan_switch_mode) +
                                    " · " +
                                    modeSummary
                            )
                        }
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            OutlinedButton(
                                enabled = canRequestChanges,
                                onClick = {
                                    store.resolvePlanApproval(
                                        plan.requestId,
                                        PlanApprovalAction.REQUEST_CHANGES,
                                        plan.planMarkdown,
                                        edits,
                                        feedback,
                                    )
                                    expanded = false
                                },
                                modifier = Modifier.weight(1f),
                            ) {
                                Text(stringResource(R.string.plan_request_changes), maxLines = 1)
                            }
                            TextButton(
                                onClick = {
                                    store.resolvePlanApproval(
                                        plan.requestId,
                                        PlanApprovalAction.DISMISS,
                                        plan.planMarkdown,
                                        edits,
                                        "",
                                    )
                                    expanded = false
                                }
                            ) {
                                Text(
                                    stringResource(R.string.plan_dismiss),
                                    color = OrbitTheme.colors.dangerRemoved,
                                )
                            }
                        }
                    }
                },
                confirmButton = {
                    TextButton(
                        onClick = {
                            store.resolvePlanApproval(
                                plan.requestId,
                                PlanApprovalAction.APPROVE_AND_BUILD,
                                plan.planMarkdown,
                                edits,
                                feedback,
                                if (modeExplicitlySelected) mode else null,
                            )
                            expanded = false
                        }
                    ) {
                        Text(stringResource(R.string.plan_approve_build))
                    }
                },
                dismissButton = {
                    TextButton(onClick = { expanded = false }) {
                        Text(stringResource(R.string.nav_cancel))
                    }
                },
            )
    }
