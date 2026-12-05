package dev.orbit.android.ui.stage

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.BorderStroke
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
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.store.PlanApprovalSpec
import dev.orbit.android.store.isAsyncWorkRunning
import dev.orbit.android.store.isForegroundRunning
import dev.orbit.android.ui.sheets.loadSavedDefaultPermissionMode
import dev.orbit.android.ui.theme.OrbitCompactDropdownMenu
import dev.orbit.android.ui.theme.OrbitGroupedInsetCard
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitMenuOptionRow
import dev.orbit.android.ui.theme.OrbitMotion
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitSubagentAvatar
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.orbitHorizontalScrollDrawerArbitration
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import dev.orbit.android.ui.theme.rememberReducedMotion
import uniffi.orbit_ffi_uniffi.FfiAgentCard
import uniffi.orbit_ffi_uniffi.FfiAgentMessageDeliveryStatus
import uniffi.orbit_ffi_uniffi.FfiAgentMessageKind
import uniffi.orbit_ffi_uniffi.FfiAgentMessageVisibility
import uniffi.orbit_ffi_uniffi.FfiSessionMode
import uniffi.orbit_ffi_uniffi.FfiTimelineItem
import uniffi.orbit_ffi_uniffi.PlanApprovalAction
import uniffi.orbit_ffi_uniffi.SessionMode

@Immutable
private data class StageLineagePeerItem(
    val agentId: String,
    val label: String?,
    val providerLabel: String,
    val isAwaitingPermission: Boolean,
    val isRowActive: Boolean,
)

@Immutable
private data class StageLineagePeerList(
    val items: List<StageLineagePeerItem>,
)

@Suppress("UNUSED_PARAMETER")
@Composable
internal fun StageLineage(
    ui: OrbitUiState,
    store: OrbitAndroidStore,
    onOpenDiffFile: ((String) -> Unit)? = null,
    onInspectSubagent: ((SubagentInspectorTarget) -> Unit)? = null,
) {
    val agent = ui.activeAgent ?: return
    val host = ui.selectedHostId ?: return
    val onSelectPeer = remember(store) {
        { hostId: String, agentId: String -> store.selectHostAndAgent(hostId, agentId) }
    }
    StageLineageStrip(
        hostId = host,
        activeAgent = agent,
        agents = ui.hostDetail?.agents.orEmpty(),
        onSelectPeer = onSelectPeer,
    )
}

@Composable
internal fun StageLineageStrip(
    hostId: String,
    activeAgent: FfiAgentCard,
    agents: List<FfiAgentCard>,
    onSelectPeer: (hostId: String, agentId: String) -> Unit,
    modifier: Modifier = Modifier,
) {
    // Mobile Header v2: focused child subagents use leading `<` back chevron + subtitle in OrbitStageTopBar,
    // and standalone parent subagents surface via Header Overview (`LayoutList`), `••• -> Subagents`, and bottom
    // `StageActivityWave`. Render the compact top strip ONLY for genuine multi-peer Mission Workspaces (0dp tax otherwise).
    if (activeAgent.parentAgentId != null || activeAgent.workspaceId.isBlank()) {
        return
    }
    val peerList = remember(
        agents,
        activeAgent.agentId,
        activeAgent.workspaceId,
        activeAgent.parentAgentId,
        activeAgent.parentHostId,
    ) {
        val projected = agents.mapNotNull { candidate ->
            if (candidate.agentId == activeAgent.agentId ||
                candidate.workspaceId != activeAgent.workspaceId ||
                candidate.parentAgentId != activeAgent.parentAgentId ||
                candidate.parentHostId != activeAgent.parentHostId ||
                candidate.archivedAtRfc3339 != null
            ) {
                null
            } else {
                val explicitLabel = candidate.handle?.takeIf { it.isNotBlank() }?.let { "@$it" }
                    ?: candidate.title.takeIf { it.isNotBlank() }
                StageLineagePeerItem(
                    agentId = candidate.agentId,
                    label = explicitLabel,
                    providerLabel = candidate.providerLabel,
                    isAwaitingPermission = candidate.isAwaitingPermission,
                    isRowActive = candidate.isForegroundRunning() || candidate.isAsyncWorkRunning(),
                )
            }
        }
        StageLineagePeerList(projected)
    }
    if (peerList.items.isEmpty()) {
        return
    }
    StageLineagePeerRow(
        hostId = hostId,
        peerList = peerList,
        onSelectPeer = onSelectPeer,
        modifier = modifier,
    )
}

@Composable
private fun StageLineagePeerRow(
    hostId: String,
    peerList: StageLineagePeerList,
    onSelectPeer: (hostId: String, agentId: String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val scrollState = rememberScrollState()
    val fallbackPeersPrefix = stringResource(R.string.stage_lineage_peers)
    val needsApprovalLabel = stringResource(R.string.stage_w1_subagent_needs_approval)
    val workingLabel = stringResource(R.string.wave1_shell_sidebar_status_running)

    Row(
        modifier = modifier
            .fillMaxWidth()
            .orbitHorizontalScrollDrawerArbitration(scrollState)
            .horizontalScroll(scrollState)
            .padding(horizontal = OrbitSpacing.lg, vertical = 4.dp),
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        peerList.items.forEach { peer ->
            key(peer.agentId) {
                val statusDot = when {
                    peer.isAwaitingPermission -> colors.warning
                    peer.isRowActive -> colors.directAdded
                    else -> null
                }
                val borderCol = if (peer.isAwaitingPermission) {
                    colors.warning.copy(alpha = 0.55f)
                } else {
                    colors.hairline
                }
                val statusA11y = when {
                    peer.isAwaitingPermission -> needsApprovalLabel
                    peer.isRowActive -> workingLabel
                    else -> null
                }
                val pillShape = CircleShape
                Row(
                    modifier = Modifier
                        .minimumInteractiveComponentSize()
                        .clip(pillShape)
                        .background(colors.subtleFill, pillShape)
                        .border(OrbitSpacing.hairline, borderCol, pillShape)
                        .semantics(mergeDescendants = true) {
                            if (statusA11y != null) {
                                stateDescription = statusA11y
                            }
                        }
                        .clickable(role = Role.Button) {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            onSelectPeer(hostId, peer.agentId)
                        }
                        .heightIn(min = 36.dp)
                        .padding(horizontal = 10.dp, vertical = 6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    OrbitSubagentAvatar(
                        seed = peer.agentId,
                        size = 18.dp,
                        statusDotColor = statusDot,
                    )
                    Text(
                        text = peer.label ?: "$fallbackPeersPrefix · ${peer.providerLabel}",
                        style = typography.metaMedium,
                        color = if (peer.isAwaitingPermission) colors.warning else colors.fgSecondary,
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
private fun localizedPlanModeLabel(mode: SessionMode): String = when (mode) {
    SessionMode.Auto -> stringResource(R.string.composer_perm_auto)
    SessionMode.AcceptEdits -> stringResource(R.string.composer_perm_accept_edits)
    SessionMode.FullAccess -> stringResource(R.string.composer_perm_full_access)
    else -> stringResource(R.string.composer_perm_always_ask)
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
internal fun PlanReview(
    plan: PlanApprovalSpec,
    store: OrbitAndroidStore,
    hostIdOverride: String? = null,
    agentIdOverride: String? = null,
) =
    key(plan.requestId) {
        val context = LocalContext.current
        val colors = OrbitTheme.colors
        val typography = OrbitTheme.typography
        val haptics = rememberOrbitHaptics()
        val reducedMotion = rememberReducedMotion()

        var expanded by rememberSaveable(plan.requestId) { mutableStateOf(false) }
        var editing by rememberSaveable(plan.requestId) { mutableStateOf(false) }
        // Keep potentially large plan markdown and freeform feedback in memory (never in saved
        // instance state Bundle) to prevent TransactionTooLargeException.
        var edits by remember(plan.requestId) { mutableStateOf(plan.planMarkdown) }
        var feedback by remember(plan.requestId) { mutableStateOf("") }
        var modeExplicitlySelected by remember(plan.requestId) { mutableStateOf(false) }
        var modeMenuExpanded by remember(plan.requestId) { mutableStateOf(false) }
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
        val isEdited = remember(plan.planMarkdown, edits) {
            plan.planMarkdown.replace("\r\n", "\n").trim() != edits.replace("\r\n", "\n").trim()
        }
        val canRequestChanges = feedback.isNotBlank() || isEdited
        val previewHeadline = remember(edits) {
            edits
                .lineSequence()
                .firstOrNull { it.isNotBlank() }
                .orEmpty()
                .trimStart('#', ' ')
        }

        Surface(
            onClick = {
                haptics.perform(OrbitHapticTier.SELECTION)
                expanded = true
            },
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.xs),
            color = colors.elevated,
            contentColor = colors.fgPrimary,
            shape = RoundedCornerShape(12.dp),
            border = BorderStroke(OrbitSpacing.hairline, colors.hairline),
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = OrbitSpacing.touchTarget)
                    .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Column(
                    modifier = Modifier.weight(1f),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    Text(
                        text = stringResource(R.string.plan_review_title),
                        style = typography.subheadMedium,
                        color = colors.fgPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    if (previewHeadline.isNotEmpty()) {
                        Text(
                            text = previewHeadline,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            style = typography.meta,
                            color = colors.fgSecondary,
                        )
                    }
                }
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.ChevronRight,
                    contentDescription = null,
                    tint = colors.fgMuted,
                    size = 16.dp,
                )
            }
        }

        if (expanded) {
            val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
            val modeChevronRotation = animateFloatAsState(
                targetValue = if (modeMenuExpanded) 180f else 0f,
                animationSpec = OrbitMotion.uiSpec(reducedMotion),
                label = "plan_mode_chevron",
            )
            ModalBottomSheet(
                onDismissRequest = {
                    modeMenuExpanded = false
                    expanded = false
                },
                sheetState = sheetState,
                containerColor = colors.groupedCanvas,
                contentColor = colors.fgPrimary,
            ) {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .fillMaxHeight(0.90f)
                        .imePadding()
                        .navigationBarsPadding()
                        .padding(horizontal = OrbitSpacing.lg),
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                ) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text(
                            text = stringResource(R.string.plan_review_title),
                            style = typography.title,
                            color = colors.fgPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.weight(1f),
                        )
                        FilledTonalIconButton(
                            onClick = {
                                haptics.perform(OrbitHapticTier.ACTION)
                                modeMenuExpanded = false
                                expanded = false
                            },
                            shape = CircleShape,
                            colors = IconButtonDefaults.filledTonalIconButtonColors(
                                containerColor = colors.tonalContainer,
                                contentColor = colors.fgPrimary,
                            ),
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.X,
                                contentDescription = stringResource(R.string.nav_close),
                                size = 18.dp,
                            )
                        }
                    }

                    val segColors = SegmentedButtonDefaults.colors(
                        activeContainerColor = colors.primary,
                        activeContentColor = colors.onPrimary,
                        inactiveContainerColor = colors.elevated,
                        inactiveContentColor = colors.fgSecondary,
                        activeBorderColor = colors.primary,
                        inactiveBorderColor = colors.hairline,
                    )
                    SingleChoiceSegmentedButtonRow(
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        SegmentedButton(
                            selected = !editing,
                            onClick = {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                editing = false
                            },
                            shape = SegmentedButtonDefaults.itemShape(index = 0, count = 2),
                            colors = segColors,
                            icon = {},
                        ) {
                            Text(
                                text = stringResource(R.string.plan_tab_preview),
                                style = typography.subheadMedium,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        SegmentedButton(
                            selected = editing,
                            onClick = {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                editing = true
                            },
                            shape = SegmentedButtonDefaults.itemShape(index = 1, count = 2),
                            colors = segColors,
                            icon = {},
                        ) {
                            Text(
                                text = stringResource(R.string.plan_tab_edit),
                                style = typography.subheadMedium,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }

                    Column(
                        modifier = Modifier
                            .weight(1f)
                            .fillMaxWidth()
                            .verticalScroll(rememberScrollState()),
                        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                    ) {
                        if (!editing) {
                            OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                                MarkdownBlocks(blocks = emptyList(), fallbackText = edits)
                            }
                        } else {
                            OutlinedTextField(
                                value = edits,
                                onValueChange = { edits = it },
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = 180.dp),
                                textStyle = typography.code.copy(color = colors.fgPrimary),
                                label = {
                                    Text(
                                        text = stringResource(R.string.plan_tab_edit),
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                },
                            )
                        }

                        OutlinedTextField(
                            value = feedback,
                            onValueChange = { feedback = it },
                            modifier = Modifier.fillMaxWidth(),
                            minLines = 2,
                            maxLines = 5,
                            label = {
                                Text(
                                    text = stringResource(R.string.plan_feedback_placeholder),
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            },
                        )

                        val modeSummary = if (modeExplicitlySelected) {
                            localizedPlanModeLabel(mode)
                        } else {
                            stringResource(R.string.plan_mode_restore_previous)
                        }
                        Box(modifier = Modifier.fillMaxWidth()) {
                            Surface(
                                onClick = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    modeMenuExpanded = true
                                },
                                modifier = Modifier.fillMaxWidth(),
                                shape = RoundedCornerShape(12.dp),
                                color = colors.elevated,
                                contentColor = colors.fgPrimary,
                                border = BorderStroke(OrbitSpacing.hairline, colors.borderDefault),
                            ) {
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .heightIn(min = OrbitSpacing.touchTarget)
                                        .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.Shield,
                                        contentDescription = null,
                                        tint = colors.fgSecondary,
                                        size = 16.dp,
                                    )
                                    Text(
                                        text = stringResource(R.string.plan_switch_mode),
                                        style = typography.subheadMedium,
                                        color = colors.fgSecondary,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                    Text(
                                        text = modeSummary,
                                        style = typography.subheadSemiBold,
                                        color = colors.fgPrimary,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                        modifier = Modifier.weight(1f),
                                    )
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.ChevronDown,
                                        contentDescription = null,
                                        tint = colors.fgMuted,
                                        size = 16.dp,
                                        modifier = Modifier.graphicsLayer {
                                            rotationZ = modeChevronRotation.value
                                        },
                                    )
                                }
                            }

                            OrbitCompactDropdownMenu(
                                expanded = modeMenuExpanded,
                                onDismissRequest = { modeMenuExpanded = false },
                                width = 280.dp,
                            ) {
                                OrbitMenuOptionRow(
                                    title = stringResource(R.string.plan_mode_restore_previous),
                                    selected = !modeExplicitlySelected,
                                    onClick = {
                                        modeExplicitlySelected = false
                                        modeMenuExpanded = false
                                    },
                                )
                                OrbitMenuOptionRow(
                                    title = stringResource(R.string.composer_perm_always_ask),
                                    subtitle = stringResource(R.string.composer_perm_always_ask_hint),
                                    selected = modeExplicitlySelected && mode == SessionMode.Default,
                                    onClick = {
                                        mode = SessionMode.Default
                                        modeExplicitlySelected = true
                                        modeMenuExpanded = false
                                    },
                                )
                                OrbitMenuOptionRow(
                                    title = stringResource(R.string.composer_perm_auto),
                                    subtitle = stringResource(R.string.composer_perm_auto_hint),
                                    selected = modeExplicitlySelected && mode == SessionMode.Auto,
                                    onClick = {
                                        mode = SessionMode.Auto
                                        modeExplicitlySelected = true
                                        modeMenuExpanded = false
                                    },
                                )
                                OrbitMenuOptionRow(
                                    title = stringResource(R.string.composer_perm_accept_edits),
                                    subtitle = stringResource(R.string.composer_perm_accept_edits_hint),
                                    selected = modeExplicitlySelected && mode == SessionMode.AcceptEdits,
                                    onClick = {
                                        mode = SessionMode.AcceptEdits
                                        modeExplicitlySelected = true
                                        modeMenuExpanded = false
                                    },
                                )
                                OrbitMenuOptionRow(
                                    title = stringResource(R.string.composer_perm_full_access),
                                    subtitle = stringResource(R.string.composer_perm_full_access_hint),
                                    selected = modeExplicitlySelected && mode == SessionMode.FullAccess,
                                    onClick = {
                                        mode = SessionMode.FullAccess
                                        modeExplicitlySelected = true
                                        modeMenuExpanded = false
                                    },
                                )
                            }
                        }
                    }

                    HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(bottom = OrbitSpacing.md),
                        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                    ) {
                        Button(
                            onClick = {
                                haptics.perform(OrbitHapticTier.SUCCESS)
                                store.resolvePlanApproval(
                                    plan.requestId,
                                    PlanApprovalAction.APPROVE_AND_BUILD,
                                    plan.planMarkdown,
                                    edits,
                                    feedback,
                                    if (modeExplicitlySelected) mode else null,
                                    hostIdOverride = hostIdOverride,
                                    agentIdOverride = agentIdOverride,
                                )
                                modeMenuExpanded = false
                                expanded = false
                            },
                            modifier = Modifier
                                .fillMaxWidth()
                                .heightIn(min = OrbitSpacing.touchTarget),
                            colors = ButtonDefaults.buttonColors(
                                containerColor = colors.primary,
                                contentColor = colors.onPrimary,
                            ),
                        ) {
                            Text(
                                text = stringResource(R.string.plan_approve_build),
                                style = typography.subheadSemiBold,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }

                        FlowRow(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                        ) {
                            OutlinedButton(
                                enabled = canRequestChanges,
                                onClick = {
                                    haptics.perform(OrbitHapticTier.ACTION)
                                    store.resolvePlanApproval(
                                        plan.requestId,
                                        PlanApprovalAction.REQUEST_CHANGES,
                                        plan.planMarkdown,
                                        edits,
                                        feedback,
                                        hostIdOverride = hostIdOverride,
                                        agentIdOverride = agentIdOverride,
                                    )
                                    modeMenuExpanded = false
                                    expanded = false
                                },
                                modifier = Modifier.heightIn(min = OrbitSpacing.touchTarget),
                            ) {
                                Text(
                                    text = stringResource(R.string.plan_request_changes),
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                            TextButton(
                                onClick = {
                                    haptics.perform(OrbitHapticTier.WARNING)
                                    store.resolvePlanApproval(
                                        plan.requestId,
                                        PlanApprovalAction.DISMISS,
                                        plan.planMarkdown,
                                        edits,
                                        "",
                                        hostIdOverride = hostIdOverride,
                                        agentIdOverride = agentIdOverride,
                                    )
                                    modeMenuExpanded = false
                                    expanded = false
                                },
                                modifier = Modifier.heightIn(min = OrbitSpacing.touchTarget),
                            ) {
                                Text(
                                    text = stringResource(R.string.plan_dismiss),
                                    color = colors.dangerRemoved,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                            TextButton(
                                onClick = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    modeMenuExpanded = false
                                    expanded = false
                                },
                                modifier = Modifier.heightIn(min = OrbitSpacing.touchTarget),
                            ) {
                                Text(
                                    text = stringResource(R.string.nav_cancel),
                                    color = colors.fgSecondary,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                        }
                    }
                }
            }
        }
    }
