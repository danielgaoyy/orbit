package dev.orbit.android.ui.shell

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
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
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
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import dev.orbit.android.R
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitSidebarProjectSort
import dev.orbit.android.store.OrbitSidebarThreadFilter
import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.store.isAsyncWorkRunning
import dev.orbit.android.store.isBackgroundWaiting
import dev.orbit.android.store.isForegroundRunning
import dev.orbit.android.store.isSessionInFlight
import dev.orbit.android.store.isTimerWaiting
import dev.orbit.android.ui.theme.OrbitColors
import dev.orbit.android.ui.theme.OrbitCompactDropdownMenu
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitMenuActionRow
import dev.orbit.android.ui.theme.OrbitMenuDivider
import dev.orbit.android.ui.theme.OrbitMenuOptionRow
import dev.orbit.android.ui.theme.OrbitMenuScrollContainer
import dev.orbit.android.ui.theme.OrbitMenuSectionHeader
import dev.orbit.android.ui.theme.OrbitMotion
import dev.orbit.android.ui.theme.OrbitProviderIcon
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.ProvideOrbitLongPressConfiguration
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import dev.orbit.android.ui.theme.rememberReducedMotionEnabled
import uniffi.orbit_ffi_uniffi.FfiAgentCard
import uniffi.orbit_ffi_uniffi.FfiConnectionState
import uniffi.orbit_ffi_uniffi.FfiHostDetail
import uniffi.orbit_ffi_uniffi.FfiProviderKind
import uniffi.orbit_ffi_uniffi.FfiSidebarConversation
import uniffi.orbit_ffi_uniffi.FfiSidebarProjectGroup
import uniffi.orbit_ffi_uniffi.FfiWorkspaceSummary

private const val MAX_VISIBLE_THREADS_PER_PROJECT = 5

private fun hostStatusColor(
    state: FfiConnectionState,
    colors: OrbitColors,
): Color = when (state) {
    FfiConnectionState.ONLINE_DIRECT -> colors.directAdded
    FfiConnectionState.ONLINE_RELAY -> colors.relay
    FfiConnectionState.CONNECTING_DIRECT, FfiConnectionState.CONNECTING_RELAY -> colors.warning
    FfiConnectionState.DISCONNECTED -> colors.dangerRemoved
}

private fun resolveCompactModelLabel(
    agent: FfiAgentCard,
    hostDetail: FfiHostDetail?,
): String {
    val raw = agent.model?.trim().orEmpty()
    if (raw.isEmpty() || raw.equals("default", ignoreCase = true)) {
        return ""
    }
    if (agent.provider == FfiProviderKind.ACP) {
        return raw
    }
    val catalog = OrbitFormatters.catalogFor(hostDetail, agent.provider)
    val formatted = OrbitFormatters.modelLabel(catalog, raw).trim()
    val compact = if (agent.provider == FfiProviderKind.CLAUDE_CODE) {
        formatted.replace(Regex("^Claude\\s+", RegexOption.IGNORE_CASE), "").trim()
    } else {
        formatted
    }
    return compact.takeIf { it.isNotEmpty() && !it.equals("default", ignoreCase = true) }.orEmpty()
}

private fun resolveAgentFallbackName(agent: FfiAgentCard): String {
    if (agent.provider == FfiProviderKind.ACP) {
        val direct = agent.acpAgentId?.trim().orEmpty()
        if (direct.isNotEmpty()) return direct
        val fromLabel = (agent.labels["orbit.acp_agent_id"] ?: agent.labels["acp_agent_id"])?.trim().orEmpty()
        if (fromLabel.isNotEmpty()) return fromLabel
    }
    return OrbitFormatters.providerShortLabel(agent.provider)
}

private fun isAgentStatusError(agent: FfiAgentCard): Boolean {
    val lower = agent.statusLabel.trim().lowercase()
    return lower.contains("error") || lower.contains("fail")
}

private fun isAgentStatusStopped(agent: FfiAgentCard): Boolean {
    val lower = agent.statusLabel.trim().lowercase()
    return lower.contains("cancel") || lower.contains("interrupt") || lower.contains("stopped") || lower.contains("closed")
}

private fun projectWorkspacesForGroup(
    group: FfiSidebarProjectGroup,
    workspaces: List<FfiWorkspaceSummary>,
): List<FfiWorkspaceSummary> {
    if (workspaces.isEmpty()) return emptyList()
    val idSet = group.workspaceIds.toHashSet()
    return workspaces.filter { ws ->
        ws.workspaceId in idSet ||
            OrbitFormatters.pathsEquivalent(ws.cwd, group.primaryCwd) ||
            (ws.sourceCwd != null && OrbitFormatters.pathsEquivalent(ws.sourceCwd!!, group.primaryCwd)) ||
            (ws.projectRoot != null && OrbitFormatters.pathsEquivalent(ws.projectRoot!!, group.primaryCwd))
    }
}

@Composable
fun FleetDrawerContent(
    ui: OrbitUiState,
    onSearchQueryChange: (String) -> Unit,
    onSetProjectSort: (OrbitSidebarProjectSort) -> Unit,
    onSetThreadFilter: (OrbitSidebarThreadFilter) -> Unit,
    onToggleProjectCollapsed: (String) -> Unit,
    onTogglePinThread: (String, String) -> Unit,
    onMarkAgentUnread: (String, String) -> Unit = { _, _ -> },
    onSelectHost: (String) -> Unit,
    onConnectLocalDaemon: () -> Unit,
    onSelectProjectDir: (String) -> Unit,
    onPinProject: (String, String) -> Unit,
    onUnpinProject: (String) -> Unit,
    onOpenDirectoryBrowser: () -> Unit,
    onSelectAgent: (String) -> Unit,
    onArchiveAgent: (String) -> Unit,
    onNewSession: () -> Unit,
    onNewSessionInWorkspace: (String, FfiProviderKind?) -> Unit,
    onInspectGitDiffAtCwd: (String) -> Unit,
    onOpenTerminalAtCwd: (String) -> Unit,
    onCopiedPath: () -> Unit,
    onOpenPairHost: () -> Unit,
    onOpenSettings: () -> Unit,
    onOpenAutomations: () -> Unit = {},
    onOpenWorkspaceBoard: () -> Unit = {},
    onOpenArchived: () -> Unit = {},
    onOpenPersonalAgent: () -> Unit = {},
    onMarkAgentRead: (hostId: String, agentId: String) -> Unit = { _, _ -> },
    onRenameProject: (group: FfiSidebarProjectGroup, newName: String) -> Unit = { _, _ -> },
    onRequestCreateWorkspace: (group: FfiSidebarProjectGroup) -> Unit = {},
    onArchiveWorkspace: (hostId: String, workspaceId: String) -> Unit = { _, _ -> },
    onUnarchiveWorkspace: (hostId: String, workspaceId: String) -> Unit = { _, _ -> },
    onRemoveProject: (group: FfiSidebarProjectGroup) -> Unit = {},
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val context = LocalContext.current

    fun copyPathToClipboard(path: String) {
        val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
        clipboard?.setPrimaryClip(ClipData.newPlainText("Workspace Path", path))
        onCopiedPath()
    }

    val hostId = ui.selectedHostId
    val searchQuery = ui.drawerSearchQuery
    val normalizedQuery = remember(searchQuery) { searchQuery.trim().lowercase() }

    var expandedMoreProjectIds by remember(hostId) { mutableStateOf(emptySet<String>()) }
    var filterMenuExpanded by remember { mutableStateOf(false) }
    var hostMenuExpanded by remember { mutableStateOf(false) }
    var renameProjectTarget by remember { mutableStateOf<FfiSidebarProjectGroup?>(null) }
    var removeProjectTarget by remember { mutableStateOf<FfiSidebarProjectGroup?>(null) }

    val projectGroups = remember(ui.sidebarView, hostId) {
        if (hostId == null) {
            emptyList()
        } else {
            ui.sidebarView?.projects.orEmpty().filter {
                it.hostId == hostId && !(it.isHomeWorkspace && it.conversations.isEmpty())
            }
        }
    }

    val needsAttentionItems = remember(ui.sidebarView, hostId, normalizedQuery) {
        if (hostId == null || normalizedQuery.isNotEmpty()) {
            emptyList()
        } else {
            ui.sidebarView?.needsAttention.orEmpty().filter { it.hostId == hostId }
        }
    }

    val pinnedItems = remember(ui.sidebarView, hostId, normalizedQuery) {
        if (hostId == null || normalizedQuery.isNotEmpty()) {
            emptyList()
        } else {
            ui.sidebarView?.pinnedConversations.orEmpty().filter { it.hostId == hostId }
        }
    }

    val hasActiveFilterOrCustomSort =
        ui.sidebarProjectSort != OrbitSidebarProjectSort.RECENT ||
            ui.sidebarThreadFilter != OrbitSidebarThreadFilter.ALL

    val automationCount = remember(ui.hostDetail) {
        val d = ui.hostDetail ?: return@remember 0
        d.schedules.size + d.conditionalTimers.size + d.goalRuns.size + d.workflowRuns.size
    }
    val archivedCount = ui.hostDetail?.archivedAgents?.size ?: 0

    // Rename Project Dialog (`H-03`)
    renameProjectTarget?.let { group ->
        RenameProjectDialog(
            group = group,
            onConfirm = { newName ->
                renameProjectTarget = null
                onRenameProject(group, newName)
            },
            onDismiss = { renameProjectTarget = null },
        )
    }

    // Remove Project Confirmation Dialog (`H-03`)
    removeProjectTarget?.let { group ->
        val runningCount = remember(group) {
            group.conversations.count { conv ->
                val ag = conv.agent
                ag.archivedAtRfc3339 == null && (ag.isForegroundRunning() || ag.isAwaitingPermission)
            }
        }
        AlertDialog(
            onDismissRequest = { removeProjectTarget = null },
            containerColor = colors.surfaceOverlay,
            titleContentColor = colors.fgPrimary,
            textContentColor = colors.fgSecondary,
            title = {
                Text(
                    text = stringResource(R.string.wave1_shell_sidebar_remove_project_title),
                    style = typography.title,
                )
            },
            text = {
                Text(
                    text = if (runningCount > 0) {
                        stringResource(
                            R.string.wave1_shell_sidebar_remove_project_running_body,
                            group.name,
                            runningCount,
                        )
                    } else {
                        stringResource(R.string.wave1_shell_sidebar_remove_project_body, group.name)
                    },
                    style = typography.subhead,
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        haptics.perform(OrbitHapticTier.WARNING)
                        removeProjectTarget = null
                        val pinnedId = group.pinnedProjectId
                        if (pinnedId != null) {
                            onUnpinProject(pinnedId)
                        }
                        onRemoveProject(group)
                    },
                ) {
                    Text(
                        text = stringResource(R.string.nav_delete),
                        color = colors.dangerRemoved,
                        style = typography.subheadSemiBold,
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { removeProjectTarget = null }) {
                    Text(
                        text = stringResource(R.string.nav_cancel),
                        color = colors.fgSecondary,
                        style = typography.subheadMedium,
                    )
                }
            },
        )
    }

    // Unified 300ms long-press threshold across all sidebar rows (`H-32`)
    ProvideOrbitLongPressConfiguration(OrbitMotion.LONG_PRESS_DURATION_MS) {
        Column(
            modifier = modifier
                .fillMaxHeight()
                .background(colors.drawer)
                .statusBarsPadding()
                .navigationBarsPadding(),
        ) {
            // 1. Single-Row Top Bar: [ Search Pill ] + [ Quick Compose Circle ]
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                Row(
                    modifier = Modifier
                        .weight(1f)
                        .heightIn(min = 42.dp)
                        .clip(RoundedCornerShape(21.dp))
                        .background(colors.subtleFill)
                        .padding(start = OrbitSpacing.md, end = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.Search,
                        contentDescription = null,
                        tint = colors.fgMuted,
                        size = 16.dp,
                    )
                    Box(modifier = Modifier.weight(1f), contentAlignment = Alignment.CenterStart) {
                        if (searchQuery.isEmpty()) {
                            Text(
                                text = stringResource(R.string.nav_search),
                                style = typography.subhead,
                                color = colors.fgMuted,
                                maxLines = 1,
                            )
                        }
                        BasicTextField(
                            value = searchQuery,
                            onValueChange = onSearchQueryChange,
                            singleLine = true,
                            textStyle = typography.subhead.copy(color = colors.fgPrimary),
                            cursorBrush = SolidColor(colors.primary),
                            modifier = Modifier.fillMaxWidth(),
                        )
                    }
                    if (searchQuery.isNotEmpty()) {
                        Box(
                            modifier = Modifier
                                .size(36.dp)
                                .clip(CircleShape)
                                .clickable { onSearchQueryChange("") },
                            contentAlignment = Alignment.Center,
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.X,
                                contentDescription = stringResource(R.string.wave1_shell_sidebar_clear_search),
                                tint = colors.fgMuted,
                                size = 15.dp,
                            )
                        }
                    }
                }

                val canCompose = ui.selectedHostId != null
                Box(
                    modifier = Modifier
                        .size(42.dp)
                        .clip(CircleShape)
                        .background(colors.subtleFill)
                        .alpha(if (canCompose) 1f else 0.45f)
                        .clickable(enabled = canCompose) {
                            haptics.perform(OrbitHapticTier.ACTION)
                            onNewSession()
                        },
                    contentAlignment = Alignment.Center,
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.SquarePen,
                        contentDescription = stringResource(R.string.nav_new_session),
                        tint = colors.fgPrimary,
                        size = 16.dp,
                    )
                }
            }

            // 2. Main Sidebar Body
            if (ui.hosts.isEmpty()) {
                Box(
                    modifier = Modifier
                        .weight(1f)
                        .fillMaxWidth()
                        .padding(OrbitSpacing.lg),
                    contentAlignment = Alignment.Center,
                ) {
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(16.dp))
                            .background(colors.elevated)
                            .border(OrbitSpacing.hairline, colors.hairline, RoundedCornerShape(16.dp))
                            .padding(OrbitSpacing.lg),
                        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                    ) {
                        Text(
                            text = stringResource(R.string.wave1_shell_sidebar_no_hosts_title),
                            style = typography.bodySemiBold,
                            color = colors.fgPrimary,
                        )
                        Text(
                            text = stringResource(R.string.wave1_shell_sidebar_no_hosts_body),
                            style = typography.subhead,
                            color = colors.fgSecondary,
                        )
                        if (ui.localDaemonUri != null) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = 44.dp)
                                    .clip(RoundedCornerShape(10.dp))
                                    .background(colors.primary)
                                    .clickable {
                                        haptics.perform(OrbitHapticTier.ACTION)
                                        onConnectLocalDaemon()
                                    }
                                    .padding(horizontal = OrbitSpacing.md),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.Center,
                            ) {
                                Text(
                                    text = stringResource(R.string.stage_connect_local),
                                    style = typography.subheadSemiBold,
                                    color = colors.onPrimary,
                                )
                            }
                        }
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .heightIn(min = 44.dp)
                                .clip(RoundedCornerShape(10.dp))
                                .background(colors.subtleFill)
                                .clickable {
                                    haptics.perform(OrbitHapticTier.ACTION)
                                    onOpenPairHost()
                                }
                                .padding(horizontal = OrbitSpacing.md),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.Center,
                        ) {
                            Text(
                                text = stringResource(R.string.wave1_shell_sidebar_pair_remote),
                                style = typography.subheadSemiBold,
                                color = colors.fgPrimary,
                            )
                        }
                    }
                }
            } else {
                // 2a. Top Global Nav in exact Desktop/Harmony order (`H-02`):
                //     (1) Automations  ->  (2) Personal Agent
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = OrbitSpacing.sm),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    SidebarPrimaryNavRow(
                        iconRes = OrbitLucideIcons.Clock,
                        label = stringResource(R.string.nav_automations),
                        selected = false,
                        badgeText = if (automationCount > 0) automationCount.toString() else null,
                        badgeAccent = false,
                        onClick = {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            onOpenAutomations()
                        },
                    )
                    SidebarPrimaryNavRow(
                        iconRes = OrbitLucideIcons.Bot,
                        label = stringResource(R.string.overview_title),
                        selected = ui.showGlobalOverview || ui.isActiveAgentPersonalAgent,
                        badgeText = if (ui.totalPendingApprovals > 0u) ui.totalPendingApprovals.toString() else null,
                        badgeAccent = true,
                        onClick = {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            onOpenPersonalAgent()
                        },
                    )
                    HorizontalDivider(
                        thickness = OrbitSpacing.hairline,
                        color = colors.hairline,
                        modifier = Modifier.padding(
                            horizontal = OrbitSpacing.sm,
                            vertical = OrbitSpacing.xs,
                        ),
                    )
                }

                // 2b. Optional bounded Needs Attention / Pinned section above the pinned Projects header
                if ((needsAttentionItems.isNotEmpty() || pinnedItems.isNotEmpty()) && hostId != null) {
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(max = 180.dp)
                            .verticalScroll(rememberScrollState()),
                    ) {
                        if (needsAttentionItems.isNotEmpty()) {
                            DrawerSectionHeaderRow(
                                title = stringResource(R.string.wave1_shell_sidebar_needs_attention),
                                accent = colors.warning,
                            )
                            needsAttentionItems.forEach { conv ->
                                val agent = conv.agent
                                val isSelected = !ui.isNewSessionMode &&
                                    !ui.showGlobalOverview &&
                                    agent.agentId == ui.selectedAgentId
                                val rowUnread = effectiveDrawerConversationUnread(conv, isSelected)
                                ConversationTreeRow(
                                    agent = agent,
                                    hostDetail = ui.hostDetail,
                                    selected = isSelected,
                                    isUnread = rowUnread,
                                    isPinned = conv.isPinned,
                                    isWorktree = conv.isWorktree,
                                    showWorkspaceHint = true,
                                    indentStart = 12.dp,
                                    onSelect = { onSelectAgent(agent.agentId) },
                                    onTogglePin = { onTogglePinThread(hostId, agent.agentId) },
                                    onMarkRead = if (rowUnread) {
                                        { onMarkAgentRead(hostId, agent.agentId) }
                                    } else {
                                        null
                                    },
                                    onMarkUnread = if (!rowUnread && !isSelected) {
                                        { onMarkAgentUnread(hostId, agent.agentId) }
                                    } else {
                                        null
                                    },
                                    onNewSessionInWorkspace = { onNewSessionInWorkspace(agent.cwd, agent.provider) },
                                    onInspectGitDiff = { onInspectGitDiffAtCwd(agent.cwd) },
                                    onOpenTerminalHere = { onOpenTerminalAtCwd(agent.cwd) },
                                    onCopyWorkspacePath = { copyPathToClipboard(agent.cwd) },
                                    onArchive = { onArchiveAgent(agent.agentId) },
                                )
                            }
                        }
                        if (pinnedItems.isNotEmpty()) {
                            DrawerSectionHeaderRow(
                                title = stringResource(R.string.wave1_shell_sidebar_pinned),
                            )
                            pinnedItems.forEach { conv ->
                                val agent = conv.agent
                                val isSelected = !ui.isNewSessionMode &&
                                    !ui.showGlobalOverview &&
                                    agent.agentId == ui.selectedAgentId
                                val rowUnread = effectiveDrawerConversationUnread(conv, isSelected)
                                ConversationTreeRow(
                                    agent = agent,
                                    hostDetail = ui.hostDetail,
                                    selected = isSelected,
                                    isUnread = rowUnread,
                                    isPinned = true,
                                    isWorktree = conv.isWorktree,
                                    showWorkspaceHint = true,
                                    indentStart = 12.dp,
                                    onSelect = { onSelectAgent(agent.agentId) },
                                    onTogglePin = { onTogglePinThread(hostId, agent.agentId) },
                                    onMarkRead = if (rowUnread) {
                                        { onMarkAgentRead(hostId, agent.agentId) }
                                    } else {
                                        null
                                    },
                                    onMarkUnread = if (!rowUnread && !isSelected) {
                                        { onMarkAgentUnread(hostId, agent.agentId) }
                                    } else {
                                        null
                                    },
                                    onNewSessionInWorkspace = { onNewSessionInWorkspace(agent.cwd, agent.provider) },
                                    onInspectGitDiff = { onInspectGitDiffAtCwd(agent.cwd) },
                                    onOpenTerminalHere = { onOpenTerminalAtCwd(agent.cwd) },
                                    onCopyWorkspacePath = { copyPathToClipboard(agent.cwd) },
                                    onArchive = { onArchiveAgent(agent.agentId) },
                                )
                            }
                        }
                        HorizontalDivider(
                            thickness = OrbitSpacing.hairline,
                            color = colors.hairline,
                            modifier = Modifier.padding(
                                horizontal = OrbitSpacing.md,
                                vertical = OrbitSpacing.xs,
                            ),
                        )
                    }
                }

                // 2c. Pinned / Fixed Projects Header anchored above scrollable LazyColumn (`H-02`)
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(start = OrbitSpacing.lg, end = OrbitSpacing.xs),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(
                        text = stringResource(R.string.wave1_shell_sidebar_projects),
                        style = typography.metaMedium,
                        color = colors.fgMuted,
                        modifier = Modifier.weight(1f),
                    )

                    Box {
                        Box(
                            modifier = Modifier
                                .size(38.dp)
                                .clip(CircleShape)
                                .clickable {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    filterMenuExpanded = true
                                },
                            contentAlignment = Alignment.Center,
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.ListFilter,
                                contentDescription = stringResource(R.string.wave1_shell_sidebar_sort_filter_a11y),
                                tint = if (hasActiveFilterOrCustomSort) colors.primary else colors.fgSecondary,
                                size = 15.dp,
                            )
                        }
                        OrbitCompactDropdownMenu(
                            expanded = filterMenuExpanded,
                            onDismissRequest = { filterMenuExpanded = false },
                            width = 232.dp,
                        ) {
                            OrbitMenuSectionHeader(title = stringResource(R.string.wave1_shell_sidebar_sort_by))
                            OrbitSidebarProjectSort.entries.forEach { sort ->
                                OrbitMenuOptionRow(
                                    title = sort.label,
                                    lucideIconRes = when (sort) {
                                        OrbitSidebarProjectSort.RECENT -> OrbitLucideIcons.Clock
                                        OrbitSidebarProjectSort.NAME -> OrbitLucideIcons.ArrowDownAZ
                                        OrbitSidebarProjectSort.MANUAL -> OrbitLucideIcons.ArrowUpDown
                                    },
                                    selected = ui.sidebarProjectSort == sort,
                                    onClick = {
                                        filterMenuExpanded = false
                                        onSetProjectSort(sort)
                                    },
                                )
                            }
                            OrbitMenuDivider()
                            OrbitMenuSectionHeader(title = stringResource(R.string.wave1_shell_sidebar_show))
                            OrbitSidebarThreadFilter.entries.forEach { filter ->
                                OrbitMenuOptionRow(
                                    title = filter.label,
                                    lucideIconRes = when (filter) {
                                        OrbitSidebarThreadFilter.ALL -> OrbitLucideIcons.List
                                        OrbitSidebarThreadFilter.ACTIVE_AND_UNREAD -> OrbitLucideIcons.CircleDot
                                    },
                                    selected = ui.sidebarThreadFilter == filter,
                                    onClick = {
                                        filterMenuExpanded = false
                                        onSetThreadFilter(filter)
                                    },
                                )
                            }
                        }
                    }

                    Box(
                        modifier = Modifier
                            .size(38.dp)
                            .clip(CircleShape)
                            .alpha(if (hostId != null) 1f else 0.4f)
                            .clickable(enabled = hostId != null) {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                onOpenDirectoryBrowser()
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.FolderPlus,
                            contentDescription = stringResource(R.string.wave1_shell_sidebar_add_workspace_a11y),
                            tint = colors.fgSecondary,
                            size = 15.dp,
                        )
                    }
                }

                // 2d. Scrollable Projects -> Conversations Tree
                LazyColumn(
                    modifier = Modifier
                        .weight(1f)
                        .fillMaxWidth(),
                    contentPadding = PaddingValues(
                        top = 2.dp,
                        bottom = OrbitSpacing.md,
                    ),
                ) {
                    if (projectGroups.isEmpty()) {
                        item(key = "empty_projects") {
                            Column(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.md),
                                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                            ) {
                                val emptyMessage = when {
                                    normalizedQuery.isNotEmpty() ->
                                        stringResource(R.string.wave1_shell_sidebar_no_matching)
                                    ui.sidebarThreadFilter == OrbitSidebarThreadFilter.ACTIVE_AND_UNREAD ->
                                        stringResource(R.string.wave1_shell_sidebar_no_active_unread)
                                    else ->
                                        stringResource(R.string.wave1_shell_sidebar_no_projects)
                                }
                                Text(
                                    text = emptyMessage,
                                    style = typography.subhead,
                                    color = colors.fgMuted,
                                )
                                if (normalizedQuery.isNotEmpty()) {
                                    Text(
                                        text = stringResource(R.string.wave1_shell_sidebar_clear_search),
                                        style = typography.subheadSemiBold,
                                        color = colors.primary,
                                        modifier = Modifier
                                            .clip(RoundedCornerShape(8.dp))
                                            .clickable { onSearchQueryChange("") }
                                            .padding(vertical = 6.dp),
                                    )
                                } else if (ui.sidebarThreadFilter != OrbitSidebarThreadFilter.ALL) {
                                    Text(
                                        text = stringResource(R.string.wave1_shell_sidebar_show_all),
                                        style = typography.subheadSemiBold,
                                        color = colors.primary,
                                        modifier = Modifier
                                            .clip(RoundedCornerShape(8.dp))
                                            .clickable { onSetThreadFilter(OrbitSidebarThreadFilter.ALL) }
                                            .padding(vertical = 6.dp),
                                    )
                                }
                            }
                        }
                    } else if (hostId != null) {
                        val allActiveWorkspaces = ui.hostDetail?.workspaces.orEmpty()
                        val allArchivedWorkspaces = ui.hostDetail?.archivedWorkspaces.orEmpty()

                        projectGroups.forEachIndexed { groupIdx, group ->
                            val isCollapsed = normalizedQuery.isEmpty() &&
                                ui.collapsedProjectIds.contains(group.id)
                            val isActiveProject = OrbitFormatters.pathsEquivalent(group.primaryCwd, ui.activeCwd)
                            val groupActiveWs = projectWorkspacesForGroup(group, allActiveWorkspaces)
                            val groupArchivedWs = projectWorkspacesForGroup(group, allArchivedWorkspaces)

                            item(key = "proj_${group.id}_$groupIdx") {
                                ProjectTreeHeaderRow(
                                    group = group,
                                    activeWorkspaces = groupActiveWs,
                                    archivedWorkspaces = groupArchivedWs,
                                    isCollapsed = isCollapsed,
                                    isActiveWorkspace = isActiveProject && ui.isNewSessionMode,
                                    onToggleCollapse = { onToggleProjectCollapsed(group.id) },
                                    onNewSessionHere = { onNewSessionInWorkspace(group.primaryCwd, null) },
                                    onSelectWorkspace = { onSelectProjectDir(group.primaryCwd) },
                                    onRequestCreateWorkspace = { onRequestCreateWorkspace(group) },
                                    onRequestRenameProject = { renameProjectTarget = group },
                                    onArchiveWorkspace = { wsId -> onArchiveWorkspace(group.hostId, wsId) },
                                    onUnarchiveWorkspace = { wsId -> onUnarchiveWorkspace(group.hostId, wsId) },
                                    onTogglePin = {
                                        val pinnedId = group.pinnedProjectId
                                        if (pinnedId != null) {
                                            onUnpinProject(pinnedId)
                                        } else {
                                            onPinProject(group.name, group.primaryCwd)
                                        }
                                    },
                                    onInspectGitDiff = { onInspectGitDiffAtCwd(group.primaryCwd) },
                                    onOpenTerminalHere = { onOpenTerminalAtCwd(group.primaryCwd) },
                                    onCopyPath = { copyPathToClipboard(group.primaryCwd) },
                                    onRequestRemoveProject = { removeProjectTarget = group },
                                )
                            }

                            if (!isCollapsed) {
                                val isMoreExpanded = normalizedQuery.isNotEmpty() ||
                                    expandedMoreProjectIds.contains(group.id)
                                val visibleThreads = if (isMoreExpanded) {
                                    group.conversations
                                } else {
                                    group.conversations.take(MAX_VISIBLE_THREADS_PER_PROJECT)
                                }
                                val hiddenCount = (group.conversations.size - MAX_VISIBLE_THREADS_PER_PROJECT)
                                    .coerceAtLeast(0)

                                itemsIndexed(
                                    items = visibleThreads,
                                    key = { idx, conv -> "thread_${group.id}_${groupIdx}_${conv.agent.agentId}_$idx" },
                                ) { _, conv ->
                                    val agent = conv.agent
                                    val isSelected = !ui.isNewSessionMode &&
                                        !ui.showGlobalOverview &&
                                        agent.agentId == ui.selectedAgentId
                                    val rowUnread = effectiveDrawerConversationUnread(conv, isSelected)
                                    ConversationTreeRow(
                                        agent = agent,
                                        hostDetail = ui.hostDetail,
                                        selected = isSelected,
                                        isUnread = rowUnread,
                                        isPinned = conv.isPinned,
                                        isWorktree = conv.isWorktree,
                                        showWorkspaceHint = false,
                                        indentStart = 18.dp,
                                        onSelect = { onSelectAgent(agent.agentId) },
                                        onTogglePin = { onTogglePinThread(hostId, agent.agentId) },
                                        onMarkRead = if (rowUnread) {
                                            { onMarkAgentRead(hostId, agent.agentId) }
                                        } else {
                                            null
                                        },
                                        onMarkUnread = if (!rowUnread && !isSelected) {
                                            { onMarkAgentUnread(hostId, agent.agentId) }
                                        } else {
                                            null
                                        },
                                        onNewSessionInWorkspace = {
                                            onNewSessionInWorkspace(agent.cwd, agent.provider)
                                        },
                                        onInspectGitDiff = { onInspectGitDiffAtCwd(agent.cwd) },
                                        onOpenTerminalHere = { onOpenTerminalAtCwd(agent.cwd) },
                                        onCopyWorkspacePath = { copyPathToClipboard(agent.cwd) },
                                        onArchive = { onArchiveAgent(agent.agentId) },
                                    )
                                }

                                if (hiddenCount > 0) {
                                    item(key = "more_${group.id}_$groupIdx") {
                                        Row(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .padding(horizontal = OrbitSpacing.sm)
                                                .heightIn(min = 38.dp)
                                                .clip(RoundedCornerShape(10.dp))
                                                .clickable {
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                    expandedMoreProjectIds = if (isMoreExpanded) {
                                                        expandedMoreProjectIds - group.id
                                                    } else {
                                                        expandedMoreProjectIds + group.id
                                                    }
                                                }
                                                .padding(start = 40.dp, end = OrbitSpacing.md),
                                            verticalAlignment = Alignment.CenterVertically,
                                        ) {
                                            Text(
                                                text = if (isMoreExpanded) {
                                                    stringResource(R.string.wave1_shell_sidebar_show_less)
                                                } else {
                                                    stringResource(
                                                        R.string.wave1_shell_sidebar_show_more,
                                                        hiddenCount,
                                                    )
                                                },
                                                style = typography.metaMedium,
                                                color = colors.fgMuted,
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // 3. Unified Thumb-Zone Bottom Dock (`H-04`):
            //    [ Host Switcher Capsule ] [ Archived ] [ Settings ]
            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                Box(modifier = Modifier.weight(1f)) {
                    val activeHost = ui.selectedHost
                    val dotColor = if (activeHost != null) {
                        hostStatusColor(activeHost.connectionState, colors)
                    } else {
                        colors.fgMuted
                    }
                    val statusSummary = if (activeHost != null) {
                        val connLabel = OrbitFormatters.topBarConnectionLabel(
                            activeHost.connectionState,
                            activeHost.viaSshTunnel,
                        )
                        val ping = activeHost.lastPingMs?.let { " · ${it}ms" }.orEmpty()
                        "$connLabel$ping"
                    } else {
                        stringResource(R.string.wave1_shell_sidebar_tap_to_pair)
                    }

                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(min = 44.dp)
                            .clip(RoundedCornerShape(22.dp))
                            .background(colors.subtleFill)
                            .clickable {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                if (ui.hosts.isEmpty()) {
                                    onOpenPairHost()
                                } else {
                                    hostMenuExpanded = true
                                }
                            }
                            .padding(horizontal = OrbitSpacing.md, vertical = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                    ) {
                        Box(
                            modifier = Modifier
                                .size(7.dp)
                                .clip(CircleShape)
                                .background(dotColor),
                        )
                        Column(
                            modifier = Modifier.weight(1f),
                            verticalArrangement = Arrangement.spacedBy(1.dp),
                        ) {
                            Text(
                                text = activeHost?.displayName
                                    ?: stringResource(R.string.wave1_shell_sidebar_no_host_short),
                                style = typography.subheadSemiBold,
                                color = colors.fgPrimary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                            Text(
                                text = statusSummary,
                                style = typography.meta,
                                color = colors.fgMuted,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        if (ui.otherHostsPendingApprovals > 0u) {
                            Box(
                                modifier = Modifier
                                    .clip(RoundedCornerShape(10.dp))
                                    .background(colors.warning.copy(alpha = 0.18f))
                                    .padding(horizontal = 6.dp, vertical = 2.dp),
                            ) {
                                Text(
                                    text = ui.otherHostsPendingApprovals.toString(),
                                    style = typography.metaSemiBold,
                                    color = colors.warning,
                                )
                            }
                        }
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.ChevronsUpDown,
                            contentDescription = stringResource(R.string.wave1_shell_sidebar_switch_host_a11y),
                            tint = colors.fgMuted,
                            size = 14.dp,
                        )
                    }

                    OrbitCompactDropdownMenu(
                        expanded = hostMenuExpanded,
                        onDismissRequest = { hostMenuExpanded = false },
                        width = 264.dp,
                    ) {
                        OrbitMenuSectionHeader(title = stringResource(R.string.wave1_shell_sidebar_hosts))
                        OrbitMenuScrollContainer(maxHeight = 220.dp) {
                            ui.hosts.forEach { host ->
                                val isSelected = host.hostId == ui.selectedHostId
                                val hostDot = hostStatusColor(host.connectionState, colors)
                                val hostSub = buildString {
                                    append(
                                        OrbitFormatters.topBarConnectionLabel(
                                            host.connectionState,
                                            host.viaSshTunnel,
                                        ),
                                    )
                                    host.lastPingMs?.let { append(" · ${it}ms") }
                                }
                                OrbitMenuOptionRow(
                                    title = host.displayName,
                                    subtitle = hostSub,
                                    selected = isSelected,
                                    leading = {
                                        Box(
                                            modifier = Modifier
                                                .size(7.dp)
                                                .clip(CircleShape)
                                                .background(hostDot),
                                        )
                                    },
                                    trailingBadge = if (host.pendingApprovalCount > 0u) {
                                        {
                                            Box(
                                                modifier = Modifier
                                                    .clip(CircleShape)
                                                    .background(colors.warning.copy(alpha = 0.16f))
                                                    .padding(horizontal = 6.dp, vertical = 1.dp),
                                            ) {
                                                Text(
                                                    text = host.pendingApprovalCount.toString(),
                                                    style = typography.metaSemiBold,
                                                    color = colors.warning,
                                                )
                                            }
                                        }
                                    } else {
                                        null
                                    },
                                    onClick = {
                                        hostMenuExpanded = false
                                        onSelectHost(host.hostId)
                                    },
                                )
                            }
                        }
                        OrbitMenuDivider()
                        OrbitMenuActionRow(
                            title = stringResource(R.string.wave1_shell_sidebar_pair_new_host),
                            lucideIconRes = OrbitLucideIcons.QrCode,
                            onClick = {
                                hostMenuExpanded = false
                                onOpenPairHost()
                            },
                        )
                        if (ui.localDaemonUri != null) {
                            OrbitMenuActionRow(
                                title = stringResource(R.string.wave1_shell_sidebar_connect_local_host),
                                lucideIconRes = OrbitLucideIcons.Zap,
                                onClick = {
                                    hostMenuExpanded = false
                                    onConnectLocalDaemon()
                                },
                            )
                        }
                    }
                }

                // Archived Threads Circle Button (`H-04`)
                if (ui.hosts.isNotEmpty()) {
                    Box(
                        modifier = Modifier
                            .size(44.dp)
                            .clip(CircleShape)
                            .background(colors.subtleFill)
                            .clickable {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                onOpenArchived()
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.Archive,
                            contentDescription = stringResource(R.string.nav_archived),
                            tint = colors.fgPrimary,
                            size = 17.dp,
                        )
                        if (archivedCount > 0) {
                            Box(
                                modifier = Modifier
                                    .align(Alignment.TopEnd)
                                    .padding(top = 8.dp, end = 8.dp)
                                    .size(6.dp)
                                    .clip(CircleShape)
                                    .background(colors.fgMuted),
                            )
                        }
                    }
                }

                // Settings Circle Button (`H-04`)
                Box(
                    modifier = Modifier
                        .size(44.dp)
                        .clip(CircleShape)
                        .background(colors.subtleFill)
                        .clickable {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            onOpenSettings()
                        },
                    contentAlignment = Alignment.Center,
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.Settings,
                        contentDescription = stringResource(R.string.nav_settings),
                        tint = colors.fgPrimary,
                        size = 17.dp,
                    )
                }
            }
        }
    }
}

@Composable
private fun SidebarPrimaryNavRow(
    iconRes: Int,
    label: String,
    selected: Boolean,
    badgeText: String?,
    badgeAccent: Boolean,
    onClick: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = 38.dp)
            .clip(RoundedCornerShape(10.dp))
            .background(if (selected) colors.subtleFill else Color.Transparent)
            .clickable(onClick = onClick)
            .padding(horizontal = OrbitSpacing.sm, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
    ) {
        OrbitLucideIcon(
            iconRes = iconRes,
            contentDescription = null,
            tint = if (selected) colors.fgPrimary else colors.fgSecondary,
            size = 15.dp,
        )
        Text(
            text = label,
            style = if (selected) typography.subheadSemiBold else typography.subheadMedium,
            color = if (selected) colors.fgPrimary else colors.fgSecondary,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f),
        )
        if (!badgeText.isNullOrBlank()) {
            Box(
                modifier = Modifier
                    .clip(RoundedCornerShape(8.dp))
                    .background(
                        if (badgeAccent) colors.warning.copy(alpha = 0.16f) else colors.subtleFill,
                    )
                    .padding(horizontal = 6.dp, vertical = 2.dp),
            ) {
                Text(
                    text = badgeText,
                    style = typography.metaSemiBold,
                    color = if (badgeAccent) colors.warning else colors.fgMuted,
                    maxLines = 1,
                )
            }
        }
    }
}

@Composable
private fun DrawerSectionHeaderRow(
    title: String,
    accent: Color? = null,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = OrbitSpacing.lg, vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            text = title,
            style = typography.metaMedium,
            color = accent ?: colors.fgMuted,
        )
    }
}

@Composable
private fun RenameProjectDialog(
    group: FfiSidebarProjectGroup,
    onConfirm: (String) -> Unit,
    onDismiss: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    var nameDraft by remember(group.id) { mutableStateOf(group.name) }
    val focusRequester = remember { FocusRequester() }

    LaunchedEffect(Unit) {
        runCatching { focusRequester.requestFocus() }
    }

    fun submit() {
        val clean = nameDraft.trim()
        if (clean.isEmpty()) return
        haptics.perform(OrbitHapticTier.SUCCESS)
        onConfirm(clean)
    }

    AlertDialog(
        onDismissRequest = onDismiss,
        containerColor = colors.surfaceOverlay,
        titleContentColor = colors.fgPrimary,
        textContentColor = colors.fgSecondary,
        title = {
            Text(
                text = stringResource(R.string.wave1_shell_sidebar_rename_project),
                style = typography.title,
            )
        },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                Text(
                    text = OrbitFormatters.compactPath(group.primaryCwd),
                    style = typography.code,
                    color = colors.fgMuted,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(10.dp))
                        .background(colors.surfaceRecessed)
                        .border(OrbitSpacing.hairline, colors.borderDefault, RoundedCornerShape(10.dp))
                        .padding(horizontal = 12.dp, vertical = 10.dp),
                ) {
                    if (nameDraft.isEmpty()) {
                        Text(
                            text = stringResource(R.string.wave1_shell_sidebar_rename_placeholder),
                            style = typography.subhead,
                            color = colors.fgMuted,
                        )
                    }
                    BasicTextField(
                        value = nameDraft,
                        onValueChange = { nameDraft = it },
                        singleLine = true,
                        textStyle = typography.subhead.copy(color = colors.fgPrimary),
                        cursorBrush = SolidColor(colors.primary),
                        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                        keyboardActions = KeyboardActions(onDone = { submit() }),
                        modifier = Modifier
                            .fillMaxWidth()
                            .focusRequester(focusRequester),
                    )
                }
            }
        },
        confirmButton = {
            TextButton(
                enabled = nameDraft.trim().isNotEmpty(),
                onClick = { submit() },
            ) {
                Text(
                    text = stringResource(R.string.wave1_shell_sidebar_rename_action),
                    color = if (nameDraft.trim().isNotEmpty()) colors.primary else colors.fgMuted,
                    style = typography.subheadSemiBold,
                )
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text(
                    text = stringResource(R.string.nav_cancel),
                    color = colors.fgSecondary,
                    style = typography.subheadMedium,
                )
            }
        },
    )
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun ProjectTreeHeaderRow(
    group: FfiSidebarProjectGroup,
    activeWorkspaces: List<FfiWorkspaceSummary>,
    archivedWorkspaces: List<FfiWorkspaceSummary>,
    isCollapsed: Boolean,
    isActiveWorkspace: Boolean,
    onToggleCollapse: () -> Unit,
    onNewSessionHere: () -> Unit,
    onSelectWorkspace: () -> Unit,
    onRequestCreateWorkspace: () -> Unit,
    onRequestRenameProject: () -> Unit,
    onArchiveWorkspace: (String) -> Unit,
    onUnarchiveWorkspace: (String) -> Unit,
    onTogglePin: () -> Unit,
    onInspectGitDiff: () -> Unit,
    onOpenTerminalHere: () -> Unit,
    onCopyPath: () -> Unit,
    onRequestRemoveProject: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val composeHaptics = LocalHapticFeedback.current
    val reducedMotion = rememberReducedMotionEnabled()
    var menuExpanded by remember { mutableStateOf(false) }
    val collapsedHasApproval = isCollapsed && group.conversations.any { it.agent.isAwaitingPermission }
    val collapsedHasRunning = isCollapsed && !collapsedHasApproval &&
        group.conversations.any { it.agent.isForegroundRunning() || it.agent.isAsyncWorkRunning() }
    val collapsedHasUnread = isCollapsed && !collapsedHasApproval && !collapsedHasRunning &&
        group.conversations.any { effectiveDrawerConversationUnread(it, isSelected = false) }

    Box(modifier = Modifier.padding(horizontal = OrbitSpacing.sm, vertical = 1.dp)) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = 40.dp)
                .clip(RoundedCornerShape(10.dp))
                .background(if (isActiveWorkspace) colors.subtleFill else Color.Transparent)
                .combinedClickable(
                    onClick = {
                        haptics.perform(OrbitHapticTier.SELECTION)
                        onToggleCollapse()
                    },
                    onLongClick = {
                        composeHaptics.performHapticFeedback(HapticFeedbackType.LongPress)
                        menuExpanded = true
                    },
                )
                .padding(start = 8.dp, end = 0.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            OrbitLucideIcon(
                iconRes = if (isCollapsed) OrbitLucideIcons.Folder else OrbitLucideIcons.FolderOpen,
                contentDescription = null,
                tint = if (isActiveWorkspace) colors.primary else colors.fgSecondary,
                size = 15.dp,
            )
            Text(
                text = group.name,
                style = if (isActiveWorkspace) typography.subheadSemiBold else typography.subheadMedium,
                color = colors.fgPrimary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
            when {
                collapsedHasApproval -> {
                    Box(
                        modifier = Modifier
                            .size(7.dp)
                            .clip(CircleShape)
                            .background(colors.warning),
                    )
                }
                collapsedHasRunning -> {
                    if (reducedMotion) {
                        Box(
                            modifier = Modifier
                                .size(7.dp)
                                .clip(CircleShape)
                                .background(colors.fgSecondary),
                        )
                    } else {
                        CircularProgressIndicator(
                            modifier = Modifier.size(12.dp),
                            strokeWidth = 1.6.dp,
                            color = colors.fgSecondary,
                        )
                    }
                }
                collapsedHasUnread -> {
                    Box(
                        modifier = Modifier
                            .size(7.dp)
                            .clip(CircleShape)
                            .background(colors.info),
                    )
                }
                isCollapsed && group.conversations.isNotEmpty() -> {
                    Text(
                        text = group.conversations.size.toString(),
                        style = typography.meta,
                        color = colors.fgMuted,
                        maxLines = 1,
                    )
                }
            }
            Box(
                modifier = Modifier
                    .size(38.dp)
                    .clip(CircleShape)
                    .clickable {
                        haptics.perform(OrbitHapticTier.ACTION)
                        onNewSessionHere()
                    },
                contentAlignment = Alignment.Center,
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.Plus,
                    contentDescription = stringResource(R.string.wave1_shell_sidebar_new_session_here),
                    tint = colors.fgSecondary,
                    size = 15.dp,
                )
            }
        }

        // Desktop-parity grouped Project long-press menu (`H-03`, `H-33`, `H-60`)
        OrbitCompactDropdownMenu(
            expanded = menuExpanded,
            onDismissRequest = { menuExpanded = false },
            width = 256.dp,
        ) {
            OrbitMenuScrollContainer(maxHeight = 360.dp) {
                OrbitMenuActionRow(
                    title = stringResource(R.string.wave1_shell_sidebar_new_session_here),
                    lucideIconRes = OrbitLucideIcons.Plus,
                    onClick = {
                        menuExpanded = false
                        onNewSessionHere()
                    },
                )
                OrbitMenuActionRow(
                    title = stringResource(R.string.wave1_shell_sidebar_select_workspace),
                    lucideIconRes = OrbitLucideIcons.FolderOpen,
                    onClick = {
                        menuExpanded = false
                        onSelectWorkspace()
                    },
                )
                OrbitMenuActionRow(
                    title = stringResource(R.string.wave1_shell_sidebar_create_workspace),
                    lucideIconRes = OrbitLucideIcons.FolderPlus,
                    onClick = {
                        menuExpanded = false
                        onRequestCreateWorkspace()
                    },
                )
                OrbitMenuActionRow(
                    title = stringResource(R.string.wave1_shell_sidebar_rename_project),
                    lucideIconRes = OrbitLucideIcons.Pencil,
                    onClick = {
                        menuExpanded = false
                        onRequestRenameProject()
                    },
                )

                if (activeWorkspaces.isNotEmpty()) {
                    OrbitMenuDivider()
                    OrbitMenuSectionHeader(
                        title = stringResource(R.string.wave1_shell_sidebar_workspaces_section),
                        trailing = activeWorkspaces.size.toString(),
                    )
                    activeWorkspaces.take(4).forEach { ws ->
                        val wsLabel = ws.title.trim().ifEmpty { OrbitFormatters.shortPath(ws.cwd) }
                        OrbitMenuActionRow(
                            title = stringResource(R.string.wave1_shell_sidebar_archive_workspace, wsLabel),
                            lucideIconRes = OrbitLucideIcons.Archive,
                            subtitle = ws.gitBranch,
                            onClick = {
                                menuExpanded = false
                                onArchiveWorkspace(ws.workspaceId)
                            },
                        )
                    }
                }

                if (archivedWorkspaces.isNotEmpty()) {
                    OrbitMenuDivider()
                    OrbitMenuSectionHeader(
                        title = stringResource(R.string.wave1_shell_sidebar_archived_workspaces_section),
                        trailing = archivedWorkspaces.size.toString(),
                    )
                    archivedWorkspaces.take(4).forEach { ws ->
                        val wsLabel = ws.title.trim().ifEmpty { OrbitFormatters.shortPath(ws.cwd) }
                        OrbitMenuActionRow(
                            title = stringResource(R.string.wave1_shell_sidebar_restore_workspace, wsLabel),
                            lucideIconRes = OrbitLucideIcons.RotateCcw,
                            subtitle = ws.gitBranch,
                            onClick = {
                                menuExpanded = false
                                onUnarchiveWorkspace(ws.workspaceId)
                            },
                        )
                    }
                }

                OrbitMenuDivider()
                OrbitMenuActionRow(
                    title = stringResource(R.string.nav_diff_review),
                    lucideIconRes = OrbitLucideIcons.FileDiff,
                    onClick = {
                        menuExpanded = false
                        onInspectGitDiff()
                    },
                )
                OrbitMenuActionRow(
                    title = stringResource(R.string.nav_terminal),
                    lucideIconRes = OrbitLucideIcons.SquareTerminal,
                    onClick = {
                        menuExpanded = false
                        onOpenTerminalHere()
                    },
                )
                OrbitMenuActionRow(
                    title = stringResource(
                        if (group.pinnedProjectId != null) R.string.wave1_shell_sidebar_unpin_project
                        else R.string.wave1_shell_sidebar_pin_project,
                    ),
                    lucideIconRes = if (group.pinnedProjectId != null) OrbitLucideIcons.PinOff else OrbitLucideIcons.Pin,
                    onClick = {
                        menuExpanded = false
                        onTogglePin()
                    },
                )
                OrbitMenuActionRow(
                    title = stringResource(R.string.nav_copy_path),
                    lucideIconRes = OrbitLucideIcons.Copy,
                    onClick = {
                        menuExpanded = false
                        onCopyPath()
                    },
                )

                OrbitMenuDivider()
                OrbitMenuActionRow(
                    title = stringResource(R.string.wave1_shell_sidebar_remove_project),
                    lucideIconRes = OrbitLucideIcons.Trash2,
                    isDestructive = true,
                    onClick = {
                        menuExpanded = false
                        onRequestRemoveProject()
                    },
                )
            }
        }
    }
}

private fun effectiveDrawerConversationUnread(
    conv: FfiSidebarConversation,
    isSelected: Boolean,
): Boolean {
    val agent = conv.agent
    if (isSelected || agent.isForegroundRunning() || agent.isAwaitingPermission) return false
    if (agent.attentionLabel == "manual_unread" || agent.attentionLabel == "error") return true
    if (agent.isSessionInFlight()) return false
    return conv.isUnread
}

/**
 * Strict 2-line Sidebar conversation row (`H-01`):
 * - `minHeight = 40.dp`
 * - Line 1 (14sp Medium): single-line title + compact trailing elapsed meta (12sp muted, tabular-nums)
 * - Line 2 (12sp): `[OrbitProviderIcon 11.dp][Model][Effort]` + optional `· [Status]` / `· [Workspace]`
 * - Left status gutter priority: Awaiting Permission (warning) > Error (danger dot) >
 *   Foreground / Async Running (compact spinner) > Manual Unread (7dp blue dot) >
 *   Armed Timer (clock) > Unread (7dp blue dot) > Worktree (branch) > empty (zero idle gray dots).
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun ConversationTreeRow(
    agent: FfiAgentCard,
    hostDetail: FfiHostDetail?,
    selected: Boolean,
    isUnread: Boolean,
    isPinned: Boolean,
    isWorktree: Boolean = false,
    showWorkspaceHint: Boolean,
    indentStart: Dp,
    onSelect: () -> Unit,
    onTogglePin: () -> Unit,
    onMarkRead: (() -> Unit)? = null,
    onMarkUnread: (() -> Unit)? = null,
    onNewSessionInWorkspace: () -> Unit,
    onInspectGitDiff: () -> Unit,
    onOpenTerminalHere: () -> Unit,
    onCopyWorkspacePath: () -> Unit,
    onArchive: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val composeHaptics = LocalHapticFeedback.current
    val reducedMotion = rememberReducedMotionEnabled()
    var menuExpanded by remember { mutableStateOf(false) }

    val modelLabel = remember(agent.provider, agent.model, hostDetail?.revision) {
        resolveCompactModelLabel(agent, hostDetail)
    }
    val fallbackLabel = remember(agent.provider, agent.acpAgentId, agent.labels) {
        resolveAgentFallbackName(agent)
    }
    val effortLabel = remember(agent.effort) {
        agent.effort?.let { OrbitFormatters.compactEffortLabel(it) }.orEmpty()
    }
    val compactTime = remember(agent.lastHumanPromptAtRfc3339, agent.updatedAtRfc3339) {
        OrbitFormatters.compactRelativeTime(
            agent.lastHumanPromptAtRfc3339?.takeIf { it.isNotBlank() } ?: agent.updatedAtRfc3339,
        )
    }

    val hasWorktree = isWorktree || !agent.worktreeBranch.isNullOrBlank()
    val showSpinner = agent.isForegroundRunning() || agent.isAsyncWorkRunning()
    val isManualUnread = isUnread && agent.attentionLabel == "manual_unread"
    val showTimerGlyph = agent.isTimerWaiting()
    val gutterOccupiedByStatus = agent.isAwaitingPermission ||
        isAgentStatusError(agent) ||
        showSpinner ||
        isUnread ||
        showTimerGlyph

    val statusText: String? = when {
        agent.isAwaitingPermission -> stringResource(R.string.wave1_shell_sidebar_status_approval)
        isAgentStatusError(agent) -> stringResource(R.string.wave1_shell_sidebar_status_error)
        showSpinner -> stringResource(R.string.wave1_shell_sidebar_status_running)
        isAgentStatusStopped(agent) -> stringResource(R.string.wave1_shell_sidebar_status_stopped)
        else -> null
    }
    val statusColor = when {
        agent.isAwaitingPermission -> colors.warning
        isAgentStatusError(agent) -> colors.dangerRemoved
        else -> colors.fgMuted
    }

    val rowBg = when {
        agent.isAwaitingPermission && !selected -> colors.warning.copy(alpha = 0.07f)
        selected -> colors.subtleFill
        else -> Color.Transparent
    }

    Box(modifier = Modifier.padding(horizontal = OrbitSpacing.sm, vertical = 1.dp)) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = 40.dp)
                .clip(RoundedCornerShape(10.dp))
                .background(rowBg)
                .combinedClickable(
                    onClick = {
                        haptics.perform(OrbitHapticTier.SELECTION)
                        onSelect()
                    },
                    onLongClick = {
                        composeHaptics.performHapticFeedback(HapticFeedbackType.LongPress)
                        menuExpanded = true
                    },
                )
                .padding(start = indentStart, end = OrbitSpacing.md, top = 6.dp, bottom = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            // Left 5-state status gutter: Awaiting > Running > Unread (7dp blue) > ArmedTimer/Waiting > Worktree > Empty
            Box(
                modifier = Modifier.width(16.dp),
                contentAlignment = Alignment.Center,
            ) {
                when {
                    agent.isAwaitingPermission -> {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.TriangleAlert,
                            contentDescription = stringResource(R.string.wave1_shell_sidebar_status_approval),
                            tint = colors.warning,
                            size = 13.dp,
                        )
                    }
                    isAgentStatusError(agent) -> {
                        Box(
                            modifier = Modifier
                                .size(7.dp)
                                .clip(CircleShape)
                                .background(colors.dangerRemoved),
                        )
                    }
                    showSpinner -> {
                        if (reducedMotion) {
                            Box(
                                modifier = Modifier
                                    .size(7.dp)
                                    .clip(CircleShape)
                                    .background(colors.fgSecondary),
                            )
                        } else {
                            CircularProgressIndicator(
                                modifier = Modifier.size(12.dp),
                                strokeWidth = 1.6.dp,
                                color = colors.fgSecondary,
                            )
                        }
                    }
                    isManualUnread -> {
                        Box(
                            modifier = Modifier
                                .size(7.dp)
                                .clip(CircleShape)
                                .background(colors.info),
                        )
                    }
                    showTimerGlyph -> {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.AlarmClock,
                            contentDescription = null,
                            tint = colors.fgMuted,
                            size = 12.dp,
                        )
                    }
                    isUnread -> {
                        Box(
                            modifier = Modifier
                                .size(7.dp)
                                .clip(CircleShape)
                                .background(colors.info),
                        )
                    }
                    hasWorktree -> {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.GitBranch,
                            contentDescription = null,
                            tint = colors.fgMuted,
                            size = 12.dp,
                        )
                    }
                    else -> Spacer(modifier = Modifier.size(1.dp))
                }
            }

            // Strict 2-line column
            Column(
                modifier = Modifier.weight(1f),
                verticalArrangement = Arrangement.spacedBy(2.dp),
            ) {
                // Line 1: 14sp Medium single-line title + optional worktree badge + compact trailing elapsed meta (12sp muted)
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Text(
                        text = agent.title.trim().ifEmpty { OrbitFormatters.providerLabel(agent.provider) },
                        style = typography.subheadMedium.copy(
                            fontSize = 14.sp,
                            lineHeight = 19.sp,
                            fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Medium,
                        ),
                        color = colors.fgPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f),
                    )
                    if (hasWorktree && gutterOccupiedByStatus) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.GitBranch,
                            contentDescription = null,
                            tint = colors.fgMuted,
                            size = 11.dp,
                        )
                    }
                    if (compactTime.isNotEmpty()) {
                        Text(
                            text = compactTime,
                            style = typography.meta.copy(fontSize = 12.sp, lineHeight = 16.sp),
                            color = colors.fgMuted,
                            maxLines = 1,
                        )
                    }
                }

                // Line 2: 12sp [OrbitProviderIcon 11.dp][Model][Effort] + optional · [Status]
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    OrbitProviderIcon(
                        provider = agent.provider,
                        size = 11.dp,
                    )
                    if (modelLabel.isNotEmpty()) {
                        Text(
                            text = modelLabel,
                            style = typography.meta.copy(fontSize = 12.sp, lineHeight = 16.sp),
                            color = colors.fgSecondary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.weight(1f, fill = false),
                        )
                        if (effortLabel.isNotEmpty()) {
                            Text(
                                text = effortLabel,
                                style = typography.meta.copy(fontSize = 12.sp, lineHeight = 16.sp),
                                color = colors.fgMuted,
                                maxLines = 1,
                            )
                        }
                    } else {
                        Text(
                            text = fallbackLabel,
                            style = typography.meta.copy(fontSize = 12.sp, lineHeight = 16.sp),
                            color = colors.fgSecondary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.weight(1f, fill = false),
                        )
                    }

                    if (statusText != null) {
                        Text(
                            text = "·",
                            style = typography.meta.copy(fontSize = 12.sp, lineHeight = 16.sp),
                            color = colors.fgMuted,
                            maxLines = 1,
                        )
                        Text(
                            text = statusText,
                            style = typography.meta.copy(
                                fontSize = 12.sp,
                                lineHeight = 16.sp,
                                fontWeight = if (agent.isAwaitingPermission) FontWeight.Medium else FontWeight.Normal,
                            ),
                            color = statusColor,
                            maxLines = 1,
                        )
                    }

                    if (showWorkspaceHint) {
                        val shortCwd = OrbitFormatters.shortPath(agent.cwd)
                        if (shortCwd.isNotEmpty() && shortCwd != "~") {
                            Text(
                                text = "·",
                                style = typography.meta.copy(fontSize = 12.sp, lineHeight = 16.sp),
                                color = colors.fgMuted,
                                maxLines = 1,
                            )
                            Text(
                                text = shortCwd,
                                style = typography.meta.copy(fontSize = 12.sp, lineHeight = 16.sp),
                                color = colors.fgMuted,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f, fill = false),
                            )
                        }
                    }
                }
            }
        }

        // Compact grouped conversation context menu (`H-33`, `H-60`)
        OrbitCompactDropdownMenu(
            expanded = menuExpanded,
            onDismissRequest = { menuExpanded = false },
            width = 248.dp,
        ) {
            OrbitMenuActionRow(
                title = stringResource(
                    if (isPinned) R.string.wave1_shell_sidebar_unpin_conv
                    else R.string.wave1_shell_sidebar_pin_conv,
                ),
                lucideIconRes = if (isPinned) OrbitLucideIcons.PinOff else OrbitLucideIcons.Pin,
                onClick = {
                    menuExpanded = false
                    onTogglePin()
                },
            )
            if (onMarkRead != null) {
                OrbitMenuActionRow(
                    title = stringResource(R.string.wave1_shell_sidebar_mark_read),
                    lucideIconRes = OrbitLucideIcons.CircleCheck,
                    onClick = {
                        menuExpanded = false
                        onMarkRead()
                    },
                )
            } else if (onMarkUnread != null) {
                OrbitMenuActionRow(
                    title = stringResource(R.string.wave1_shell_sidebar_mark_unread),
                    lucideIconRes = OrbitLucideIcons.Circle,
                    onClick = {
                        menuExpanded = false
                        onMarkUnread()
                    },
                )
            }
            OrbitMenuActionRow(
                title = stringResource(R.string.wave1_shell_sidebar_new_session_here),
                lucideIconRes = OrbitLucideIcons.Plus,
                onClick = {
                    menuExpanded = false
                    onNewSessionInWorkspace()
                },
            )
            OrbitMenuActionRow(
                title = stringResource(R.string.nav_diff_review),
                lucideIconRes = OrbitLucideIcons.FileDiff,
                onClick = {
                    menuExpanded = false
                    onInspectGitDiff()
                },
            )
            OrbitMenuActionRow(
                title = stringResource(R.string.nav_terminal),
                lucideIconRes = OrbitLucideIcons.SquareTerminal,
                onClick = {
                    menuExpanded = false
                    onOpenTerminalHere()
                },
            )
            OrbitMenuActionRow(
                title = stringResource(R.string.nav_copy_path),
                lucideIconRes = OrbitLucideIcons.Copy,
                onClick = {
                    menuExpanded = false
                    onCopyWorkspacePath()
                },
            )
            OrbitMenuDivider()
            OrbitMenuActionRow(
                title = stringResource(R.string.wave1_shell_sidebar_archive_session),
                lucideIconRes = OrbitLucideIcons.Archive,
                isDestructive = true,
                onClick = {
                    menuExpanded = false
                    onArchive()
                },
            )
        }
    }
}
