package dev.orbit.android.ui.shell

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import androidx.compose.animation.animateColorAsState
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.indication
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.displayCutout
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.union
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.ripple
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.Placeable
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.TextStyle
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
import dev.orbit.android.store.isForegroundRunning
import dev.orbit.android.store.isSessionInFlight
import dev.orbit.android.store.isTimerWaiting
import dev.orbit.android.ui.theme.OrbitChromeTokens
import dev.orbit.android.ui.theme.OrbitColors
import dev.orbit.android.ui.theme.OrbitCompactDropdownMenu
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitMenuActionRow
import dev.orbit.android.ui.theme.OrbitMenuDivider
import dev.orbit.android.ui.theme.OrbitMenuOptionRow
import dev.orbit.android.ui.theme.OrbitMenuSectionHeader
import dev.orbit.android.ui.theme.OrbitMotion
import dev.orbit.android.ui.theme.OrbitProviderIcon
import dev.orbit.android.ui.theme.OrbitRadius
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.OrbitTypographyScale
import dev.orbit.android.ui.theme.rememberAmbientMotionActive
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import dev.orbit.android.ui.theme.rememberReducedMotionEnabled
import java.util.Locale
import uniffi.orbit_ffi_uniffi.FfiAgentCard
import uniffi.orbit_ffi_uniffi.FfiConnectionState
import uniffi.orbit_ffi_uniffi.FfiFleetSidebar
import uniffi.orbit_ffi_uniffi.FfiHostCard
import uniffi.orbit_ffi_uniffi.FfiHostDetail
import uniffi.orbit_ffi_uniffi.FfiProviderKind
import uniffi.orbit_ffi_uniffi.FfiProviderModelCatalog
import uniffi.orbit_ffi_uniffi.FfiSidebarConversation
import uniffi.orbit_ffi_uniffi.FfiSidebarProjectGroup
import uniffi.orbit_ffi_uniffi.FfiWorkspaceSummary

private const val MAX_VISIBLE_THREADS_PER_PROJECT = 5
private const val SIDEBAR_TITLE_PROTECT_MAX_UNITS = 6
private const val SIDEBAR_HOST_SHORT_MAX_UNITS = 6
private const val SIDEBAR_SEGMENT_FLOOR_MIN_UNITS = 8
private val SIDEBAR_ROW_SEGMENT_MIN_WIDTH = 44.dp
private val CLAUDE_PREFIX_REGEX = Regex("^Claude\\s+", RegexOption.IGNORE_CASE)
private val FooterControlRipple = ripple(bounded = true)

private const val CONTENT_TYPE_SECTION_HEADER = "section_header"
private const val CONTENT_TYPE_CONVERSATION_ROW = "conversation_row"
private const val CONTENT_TYPE_SECTION_DIVIDER = "section_divider"
private const val CONTENT_TYPE_PROJECTS_HEADER = "projects_header"
private const val CONTENT_TYPE_EMPTY_STATE = "empty_state"
private const val CONTENT_TYPE_PROJECT_HEADER = "project_header"
private const val CONTENT_TYPE_SHOW_MORE = "show_more"

@Immutable
private data class SidebarRowTextStyles(
    val conversationTitle: TextStyle,
    val conversationTitleSelected: TextStyle,
    val conversationMeta: TextStyle,
    val conversationMetaMedium: TextStyle,
    val conversationMetaTabular: TextStyle,
    val projectInlineHost: TextStyle,
)

private fun buildSidebarRowTextStyles(typography: OrbitTypographyScale): SidebarRowTextStyles =
    SidebarRowTextStyles(
        conversationTitle = typography.subheadMedium.copy(
            fontSize = 14.sp,
            lineHeight = 19.sp,
            fontWeight = FontWeight.Medium,
        ),
        conversationTitleSelected = typography.subheadMedium.copy(
            fontSize = 14.sp,
            lineHeight = 19.sp,
            fontWeight = FontWeight.SemiBold,
        ),
        conversationMeta = typography.meta.copy(
            fontSize = 12.sp,
            lineHeight = 16.sp,
        ),
        conversationMetaMedium = typography.meta.copy(
            fontSize = 12.sp,
            lineHeight = 16.sp,
            fontWeight = FontWeight.Medium,
        ),
        conversationMetaTabular = typography.meta.copy(
            fontSize = 12.sp,
            lineHeight = 16.sp,
            fontFeatureSettings = "tnum",
        ),
        projectInlineHost = typography.meta.copy(
            fontSize = 11.sp,
            lineHeight = 14.sp,
        ),
    )

@Immutable
internal data class FleetHealthSummary(
    val total: Int,
    val online: Int,
    val connecting: Int,
    val offline: Int,
    val shouldShowPill: Boolean,
)

internal fun computeFleetHealthSummary(hosts: List<FfiHostCard>): FleetHealthSummary {
    var online = 0
    var connecting = 0
    var offline = 0
    for (host in hosts) {
        when (host.connectionState) {
            FfiConnectionState.ONLINE_DIRECT, FfiConnectionState.ONLINE_RELAY -> online += 1
            FfiConnectionState.CONNECTING_DIRECT, FfiConnectionState.CONNECTING_RELAY -> connecting += 1
            FfiConnectionState.DISCONNECTED -> offline += 1
        }
    }
    val total = hosts.size
    return FleetHealthSummary(
        total = total,
        online = online,
        connecting = connecting,
        offline = offline,
        shouldShowPill = total > 1 || offline > 0 || connecting > 0,
    )
}

@Immutable
internal data class MultiHostSidebarProjection(
    val projectGroups: List<FfiSidebarProjectGroup>,
    val needsAttentionItems: List<FfiSidebarConversation>,
    val pinnedItems: List<FfiSidebarConversation>,
)

internal fun projectMultiHostSidebar(
    sidebarView: FfiFleetSidebar?,
    normalizedQuery: String,
): MultiHostSidebarProjection {
    if (sidebarView == null) {
        return MultiHostSidebarProjection(
            projectGroups = emptyList(),
            needsAttentionItems = emptyList(),
            pinnedItems = emptyList(),
        )
    }
    val projectGroups = sidebarView.projects
        .asSequence()
        .filter { !(it.isHomeWorkspace && it.conversations.isEmpty()) }
        .distinctBy { it.id }
        .toList()
    if (normalizedQuery.isNotEmpty()) {
        return MultiHostSidebarProjection(
            projectGroups = projectGroups,
            needsAttentionItems = emptyList(),
            pinnedItems = emptyList(),
        )
    }
    val needsAttention = sidebarView.needsAttention.distinctBy { "${it.hostId}::${it.agent.agentId}" }
    val attentionKeys = needsAttention.mapTo(HashSet(needsAttention.size)) {
        "${it.hostId}::${it.agent.agentId}"
    }
    val pinned = sidebarView.pinnedConversations
        .asSequence()
        .distinctBy { "${it.hostId}::${it.agent.agentId}" }
        .filter { conv -> "${conv.hostId}::${conv.agent.agentId}" !in attentionKeys }
        .toList()
    return MultiHostSidebarProjection(
        projectGroups = projectGroups,
        needsAttentionItems = needsAttention,
        pinnedItems = pinned,
    )
}

internal fun isSidebarConversationSelected(
    hostId: String,
    agentId: String,
    selectedHostId: String?,
    selectedAgentId: String?,
    isNewSessionMode: Boolean,
    showGlobalOverview: Boolean,
): Boolean = !isNewSessionMode &&
    !showGlobalOverview &&
    hostId == selectedHostId &&
    agentId == selectedAgentId

internal fun isSidebarProjectActive(
    groupHostId: String,
    groupPrimaryCwd: String,
    selectedHostId: String?,
    activeCwd: String,
): Boolean = groupHostId == selectedHostId &&
    OrbitFormatters.pathsEquivalent(groupPrimaryCwd, activeCwd)

private fun hostStatusColor(
    state: FfiConnectionState,
    colors: OrbitColors,
): Color = when (state) {
    FfiConnectionState.ONLINE_DIRECT -> colors.directAdded
    FfiConnectionState.ONLINE_RELAY -> colors.relay
    FfiConnectionState.CONNECTING_DIRECT, FfiConnectionState.CONNECTING_RELAY -> colors.warning
    FfiConnectionState.DISCONNECTED -> colors.dangerRemoved
}

@Composable
private fun localizedHostConnectionLabel(
    state: FfiConnectionState,
    viaSsh: Boolean,
): String = when (state) {
    FfiConnectionState.CONNECTING_DIRECT, FfiConnectionState.CONNECTING_RELAY ->
        stringResource(R.string.wave1_shell_sidebar_fleet_connecting)
    FfiConnectionState.DISCONNECTED ->
        stringResource(R.string.wave1_shell_sidebar_fleet_offline)
    FfiConnectionState.ONLINE_DIRECT, FfiConnectionState.ONLINE_RELAY ->
        OrbitFormatters.topBarConnectionLabel(state, viaSsh)
}

private fun resolveCompactModelLabel(
    agent: FfiAgentCard,
    catalog: FfiProviderModelCatalog?,
): String {
    val raw = agent.model?.trim().orEmpty()
    if (raw.isEmpty() || raw.equals("default", ignoreCase = true)) {
        return ""
    }
    if (agent.provider == FfiProviderKind.ACP) {
        return raw
    }
    val resolvedCatalog = catalog ?: OrbitFormatters.catalogFor(null, agent.provider)
    val formatted = OrbitFormatters.modelLabel(resolvedCatalog, raw).trim()
    val compact = if (agent.provider == FfiProviderKind.CLAUDE_CODE) {
        formatted.replace(CLAUDE_PREFIX_REGEX, "").trim()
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

internal fun isAgentStatusError(agent: FfiAgentCard): Boolean {
    if (!agent.isForegroundRunning() && agent.attentionLabel == "error") {
        return true
    }
    val lower = agent.statusLabel.trim().lowercase(Locale.ROOT)
    return lower.contains("error") || lower.contains("fail")
}

private fun isAgentStatusStopped(agent: FfiAgentCard): Boolean {
    val lower = agent.statusLabel.trim().lowercase(Locale.ROOT)
    return lower.contains("cancel") || lower.contains("interrupt") || lower.contains("stopped") || lower.contains("closed")
}

private fun estimateCompactDisplayUnits(text: String): Int {
    val clean = text.trim()
    var units = 0
    var i = 0
    while (i < clean.length) {
        val code = clean[i].code
        if (code in 0xD800..0xDBFF && i + 1 < clean.length) {
            val next = clean[i + 1].code
            if (next in 0xDC00..0xDFFF) {
                units += 2
                i += 2
                continue
            }
        }
        units += if (code <= 0x7F) 1 else 2
        i += 1
    }
    return units
}

private enum class CollapsedProjectSignal {
    NONE,
    APPROVAL,
    ERROR,
    RUNNING,
    TIMER,
    UNREAD,
    COUNT,
}

private fun resolveCollapsedProjectSignal(
    isCollapsed: Boolean,
    conversations: List<FfiSidebarConversation>,
): CollapsedProjectSignal {
    if (!isCollapsed || conversations.isEmpty()) return CollapsedProjectSignal.NONE
    var hasError = false
    var hasRunning = false
    var hasTimer = false
    var hasUnread = false
    for (conv in conversations) {
        val agent = conv.agent
        if (agent.isAwaitingPermission) return CollapsedProjectSignal.APPROVAL
        if (!hasError && isAgentStatusError(agent)) hasError = true
        if (!hasRunning && (agent.isForegroundRunning() || agent.isAsyncWorkRunning())) hasRunning = true
        if (!hasTimer && agent.isTimerWaiting()) hasTimer = true
        if (!hasUnread && effectiveDrawerConversationUnread(conv, isSelected = false)) hasUnread = true
    }
    return when {
        hasError -> CollapsedProjectSignal.ERROR
        hasRunning -> CollapsedProjectSignal.RUNNING
        hasTimer -> CollapsedProjectSignal.TIMER
        hasUnread -> CollapsedProjectSignal.UNREAD
        else -> CollapsedProjectSignal.COUNT
    }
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
            (ws.sourceCwd?.let { OrbitFormatters.pathsEquivalent(it, group.primaryCwd) } == true) ||
            (ws.projectRoot?.let { OrbitFormatters.pathsEquivalent(it, group.primaryCwd) } == true)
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
    onConnectLocalDaemon: () -> Unit,
    onSelectProjectDir: (hostId: String, dir: String) -> Unit,
    onPinProject: (hostId: String, name: String, dir: String) -> Unit,
    onUnpinProject: (String) -> Unit,
    onOpenDirectoryBrowserForHost: (hostId: String) -> Unit,
    onSelectAgent: (hostId: String, agentId: String) -> Unit,
    onArchiveAgent: (hostId: String, agentId: String) -> Unit,
    onNewSession: () -> Unit,
    onNewSessionInWorkspace: (hostId: String, cwd: String, provider: FfiProviderKind?) -> Unit,
    onInspectGitDiffAtCwd: (hostId: String, cwd: String) -> Unit,
    onOpenTerminalAtCwd: (hostId: String, cwd: String) -> Unit,
    onCopiedPath: () -> Unit,
    onOpenPairHost: () -> Unit,
    onOpenSettings: () -> Unit,
    onOpenHostsSettings: () -> Unit,
    onReconnectHost: (hostId: String) -> Unit = {},
    onEnsureHostDetail: (hostId: String) -> Unit = {},
    onOpenAutomations: () -> Unit = {},
    @Suppress("UNUSED_PARAMETER") onOpenWorkspaceBoard: () -> Unit = {},
    onOpenArchived: () -> Unit = {},
    onOpenPersonalAgent: () -> Unit = {},
    onMarkAgentRead: (hostId: String, agentId: String) -> Unit = { _, _ -> },
    onRenameProject: (group: FfiSidebarProjectGroup, newName: String) -> Unit = { _, _ -> },
    onRequestCreateWorkspace: (group: FfiSidebarProjectGroup) -> Unit = {},
    onArchiveWorkspace: (hostId: String, workspaceId: String) -> Unit = { _, _ -> },
    onUnarchiveWorkspace: (hostId: String, workspaceId: String) -> Unit = { _, _ -> },
    onRemoveProject: (group: FfiSidebarProjectGroup) -> Unit = {},
    isAutomationsSelected: Boolean = false,
    isDrawerVisible: Boolean = true,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val rowTextStyles = remember(typography) { buildSidebarRowTextStyles(typography) }
    val haptics = rememberOrbitHaptics()
    val reducedMotion = rememberReducedMotionEnabled()
    val animateSpinners = rememberAmbientMotionActive(isVisible = isDrawerVisible)
    val context = LocalContext.current
    val focusManager = LocalFocusManager.current
    val keyboardController = LocalSoftwareKeyboardController.current
    val latestUiState = rememberUpdatedState(ui)

    val dismissSearchIme = remember(focusManager, keyboardController) {
        {
            keyboardController?.hide()
            focusManager.clearFocus(force = false)
        }
    }

    LaunchedEffect(isDrawerVisible) {
        if (!isDrawerVisible) {
            keyboardController?.hide()
            focusManager.clearFocus(force = true)
        }
    }

    val copyPathToClipboard: (String) -> Unit = remember(context, onCopiedPath) {
        { path ->
            val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
            clipboard?.setPrimaryClip(ClipData.newPlainText("Workspace Path", path))
            onCopiedPath()
        }
    }

    val hasHosts = ui.hosts.isNotEmpty()
    val isMultiHost = ui.hosts.size > 1
    val hostsById = remember(ui.hosts) { ui.hosts.associateBy { it.hostId } }
    val compactHostLabels = remember(ui.hosts) {
        if (ui.hosts.isEmpty()) {
            emptyMap()
        } else {
            ui.hosts.associate { host -> host.hostId to formatCompactHostCardLabel(host, ui.hosts) }
        }
    }
    val providerCatalogsByHost = remember(
        ui.hosts,
        ui.selectedHostId,
        ui.hostDetail?.host?.hostId,
        ui.hostDetail?.providerCatalogs,
        ui.hostDetailsByHostId,
    ) {
        val map = HashMap<String, Map<FfiProviderKind, FfiProviderModelCatalog>>(ui.hosts.size)
        for (host in ui.hosts) {
            val catalogs = ui.detailForHost(host.hostId)?.providerCatalogs.orEmpty()
            if (catalogs.isNotEmpty()) {
                map[host.hostId] = catalogs.associateBy { it.provider }
            }
        }
        map
    }
    val fleetHealth = remember(ui.hosts) { computeFleetHealthSummary(ui.hosts) }
    val searchQuery = ui.drawerSearchQuery
    val normalizedQuery = remember(searchQuery) { searchQuery.trim().lowercase(Locale.ROOT) }

    var expandedMoreProjectIds by remember { mutableStateOf(emptySet<String>()) }
    var filterMenuExpanded by remember { mutableStateOf(false) }
    var addWorkspaceHostMenuExpanded by remember { mutableStateOf(false) }
    var renameProjectTarget by remember { mutableStateOf<FfiSidebarProjectGroup?>(null) }
    var removeProjectTarget by remember { mutableStateOf<FfiSidebarProjectGroup?>(null) }

    val sidebarProjection = remember(ui.sidebarView, normalizedQuery) {
        projectMultiHostSidebar(ui.sidebarView, normalizedQuery)
    }
    val projectGroups = sidebarProjection.projectGroups
    val needsAttentionItems = sidebarProjection.needsAttentionItems
    val pinnedItems = sidebarProjection.pinnedItems

    val hasActiveFilterOrCustomSort =
        ui.sidebarProjectSort != OrbitSidebarProjectSort.RECENT ||
            ui.sidebarThreadFilter != OrbitSidebarThreadFilter.ALL

    val automationCount = remember(
        ui.hosts,
        ui.selectedHostId,
        ui.hostDetail?.host?.hostId,
        ui.hostDetail?.schedules,
        ui.hostDetail?.conditionalTimers,
        ui.hostDetail?.goalRuns,
        ui.hostDetail?.workflowRuns,
        ui.hostDetailsByHostId,
    ) {
        var total = 0
        for (host in ui.hosts) {
            val d = ui.detailForHost(host.hostId) ?: continue
            total += d.schedules.size + d.conditionalTimers.size + d.goalRuns.size + d.workflowRuns.size
        }
        total
    }
    val archivedCount = remember(
        ui.hosts,
        ui.selectedHostId,
        ui.hostDetail?.host?.hostId,
        ui.hostDetail?.archivedAgents,
        ui.hostDetailsByHostId,
    ) {
        ui.totalArchivedAgentsCount
    }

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

    Column(
        modifier = modifier
            .fillMaxHeight()
            .background(colors.drawer)
            .windowInsetsPadding(
                WindowInsets.statusBars
                    .union(WindowInsets.displayCutout)
                    .union(WindowInsets.navigationBars)
                    .only(WindowInsetsSides.Top + WindowInsetsSides.Start),
            ),
    ) {
        // 1. Single-Row Top Bar (Parity-3: exact 0dp alignment with OrbitStageTopBar via OrbitChromeTokens)
        SidebarTopSearchBar(
            searchQuery = searchQuery,
            hasHosts = hasHosts,
            reducedMotion = reducedMotion,
            onSearchQueryChange = onSearchQueryChange,
            onDismissIme = dismissSearchIme,
            onNewSession = {
                dismissSearchIme()
                haptics.perform(OrbitHapticTier.ACTION)
                onNewSession()
            },
        )

        // 2. Main Sidebar Body
        if (!hasHosts) {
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
                        .clip(RoundedCornerShape(OrbitRadius.xl))
                        .background(colors.elevated)
                        .border(OrbitSpacing.hairline, colors.hairline, RoundedCornerShape(OrbitRadius.xl))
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
                        Button(
                            onClick = {
                                dismissSearchIme()
                                haptics.perform(OrbitHapticTier.ACTION)
                                onConnectLocalDaemon()
                            },
                            shape = RoundedCornerShape(OrbitRadius.lg),
                            colors = ButtonDefaults.buttonColors(
                                containerColor = colors.primary,
                                contentColor = colors.onPrimary,
                            ),
                            contentPadding = PaddingValues(horizontal = OrbitSpacing.md, vertical = 10.dp),
                            modifier = Modifier
                                .fillMaxWidth()
                                .heightIn(min = OrbitSpacing.touchTarget),
                        ) {
                            Text(
                                text = stringResource(R.string.stage_connect_local),
                                style = typography.subheadSemiBold,
                                maxLines = 2,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }
                    FilledTonalButton(
                        onClick = {
                            dismissSearchIme()
                            haptics.perform(OrbitHapticTier.ACTION)
                            onOpenPairHost()
                        },
                        shape = RoundedCornerShape(OrbitRadius.lg),
                        colors = ButtonDefaults.filledTonalButtonColors(
                            containerColor = MaterialTheme.colorScheme.secondaryContainer,
                            contentColor = MaterialTheme.colorScheme.onSecondaryContainer,
                        ),
                        contentPadding = PaddingValues(horizontal = OrbitSpacing.md, vertical = 10.dp),
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(min = OrbitSpacing.touchTarget),
                    ) {
                        Text(
                            text = stringResource(R.string.wave1_shell_sidebar_pair_remote),
                            style = typography.subheadSemiBold,
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
            }
        } else {
            // 2a. Top Global Nav in exact Desktop/Harmony order (`H-02`):
            //     (1) Automations  ->  (2) Personal Agent
            //     Collapses while searching so matches stay visible above the soft keyboard.
            if (normalizedQuery.isEmpty()) {
                val personalAgentNeedsYouCount = ui.personalAgentNeedsYouCount.toInt()
                val automationsBadgeA11y = if (automationCount > 0) {
                    stringResource(R.string.wave1_shell_active_count, automationCount)
                } else {
                    null
                }
                val approvalsBadgeA11y = if (personalAgentNeedsYouCount > 0) {
                    val unit = stringResource(
                        if (personalAgentNeedsYouCount == 1) {
                            R.string.overview_decision_singular
                        } else {
                            R.string.overview_decision_plural
                        },
                    )
                    stringResource(R.string.overview_status_attention, personalAgentNeedsYouCount, unit)
                } else {
                    null
                }
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = OrbitSpacing.sm),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    SidebarPrimaryNavRow(
                        iconRes = OrbitLucideIcons.Clock,
                        label = stringResource(R.string.nav_automations),
                        selected = isAutomationsSelected,
                        badgeText = if (automationCount > 0) automationCount.toString() else null,
                        badgeA11ySummary = automationsBadgeA11y,
                        badgeAccent = false,
                        onClick = {
                            dismissSearchIme()
                            haptics.perform(OrbitHapticTier.SELECTION)
                            onOpenAutomations()
                        },
                    )
                    SidebarPrimaryNavRow(
                        iconRes = OrbitLucideIcons.Bot,
                        label = stringResource(R.string.overview_title),
                        selected = !isAutomationsSelected &&
                            (ui.showGlobalOverview || ui.isActiveAgentPersonalAgent),
                        badgeText = if (personalAgentNeedsYouCount > 0) personalAgentNeedsYouCount.toString() else null,
                        badgeA11ySummary = approvalsBadgeA11y,
                        badgeAccent = true,
                        onClick = {
                            dismissSearchIme()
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
            }

            // 2b. Unified Scrollable Multi-Host Feed: Needs Attention -> Pinned -> Projects -> Conversations
            LazyColumn(
                modifier = Modifier
                    .weight(1f)
                    .fillMaxWidth(),
                contentPadding = PaddingValues(
                    top = 2.dp,
                    bottom = OrbitSpacing.md,
                ),
            ) {
                if (needsAttentionItems.isNotEmpty()) {
                    item(
                        key = "section::needs_attention",
                        contentType = CONTENT_TYPE_SECTION_HEADER,
                    ) {
                        DrawerSectionHeaderRow(
                            title = stringResource(R.string.wave1_shell_sidebar_needs_attention),
                            accent = colors.warning,
                        )
                    }
                    sidebarConversationItems(
                        items = needsAttentionItems,
                        keyPrefix = "attn",
                        selectedHostId = ui.selectedHostId,
                        selectedAgentId = ui.selectedAgentId,
                        isNewSessionMode = ui.isNewSessionMode,
                        showGlobalOverview = ui.showGlobalOverview,
                        isMultiHost = isMultiHost,
                        compactHostLabels = compactHostLabels,
                        providerCatalogsByHost = providerCatalogsByHost,
                        forcePinned = false,
                        showWorkspaceHint = true,
                        indentStart = OrbitSpacing.md,
                        animateSpinners = animateSpinners,
                        rowTextStyles = rowTextStyles,
                        onDismissIme = dismissSearchIme,
                        onSelectAgent = onSelectAgent,
                        onTogglePinThread = onTogglePinThread,
                        onMarkAgentRead = onMarkAgentRead,
                        onMarkAgentUnread = onMarkAgentUnread,
                        onNewSessionInWorkspace = onNewSessionInWorkspace,
                        onInspectGitDiffAtCwd = onInspectGitDiffAtCwd,
                        onOpenTerminalAtCwd = onOpenTerminalAtCwd,
                        onCopyPath = copyPathToClipboard,
                        onArchiveAgent = onArchiveAgent,
                    )
                }

                if (pinnedItems.isNotEmpty()) {
                    item(
                        key = "section::pinned",
                        contentType = CONTENT_TYPE_SECTION_HEADER,
                    ) {
                        DrawerSectionHeaderRow(
                            title = stringResource(R.string.wave1_shell_sidebar_pinned),
                        )
                    }
                    sidebarConversationItems(
                        items = pinnedItems,
                        keyPrefix = "pin",
                        selectedHostId = ui.selectedHostId,
                        selectedAgentId = ui.selectedAgentId,
                        isNewSessionMode = ui.isNewSessionMode,
                        showGlobalOverview = ui.showGlobalOverview,
                        isMultiHost = isMultiHost,
                        compactHostLabels = compactHostLabels,
                        providerCatalogsByHost = providerCatalogsByHost,
                        forcePinned = true,
                        showWorkspaceHint = true,
                        indentStart = OrbitSpacing.md,
                        animateSpinners = animateSpinners,
                        rowTextStyles = rowTextStyles,
                        onDismissIme = dismissSearchIme,
                        onSelectAgent = onSelectAgent,
                        onTogglePinThread = onTogglePinThread,
                        onMarkAgentRead = onMarkAgentRead,
                        onMarkAgentUnread = onMarkAgentUnread,
                        onNewSessionInWorkspace = onNewSessionInWorkspace,
                        onInspectGitDiffAtCwd = onInspectGitDiffAtCwd,
                        onOpenTerminalAtCwd = onOpenTerminalAtCwd,
                        onCopyPath = copyPathToClipboard,
                        onArchiveAgent = onArchiveAgent,
                    )
                }

                if (needsAttentionItems.isNotEmpty() || pinnedItems.isNotEmpty()) {
                    item(
                        key = "divider::before_projects",
                        contentType = CONTENT_TYPE_SECTION_DIVIDER,
                    ) {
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

                // Projects Section Header with Sort/Filter + Multi-Host Add Workspace Picker
                item(
                    key = "section::projects_header",
                    contentType = CONTENT_TYPE_PROJECTS_HEADER,
                ) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(min = OrbitSpacing.touchTarget)
                            .padding(start = OrbitSpacing.lg, end = OrbitSpacing.sm),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text(
                            text = stringResource(R.string.wave1_shell_sidebar_projects),
                            style = typography.metaMedium,
                            color = colors.fgTertiary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier
                                .weight(1f)
                                .semantics { heading() },
                        )

                        Box {
                            val filterA11y = stringResource(R.string.wave1_shell_sidebar_sort_filter_a11y)
                            val openFilterMenu = {
                                dismissSearchIme()
                                haptics.perform(OrbitHapticTier.SELECTION)
                                filterMenuExpanded = true
                            }
                            if (hasActiveFilterOrCustomSort) {
                                FilledTonalIconButton(
                                    onClick = openFilterMenu,
                                    shape = CircleShape,
                                    colors = IconButtonDefaults.filledTonalIconButtonColors(
                                        containerColor = colors.tonalContainerHigh,
                                        contentColor = colors.primary,
                                    ),
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.ListFilter,
                                        contentDescription = filterA11y,
                                        size = OrbitSpacing.iconSm,
                                    )
                                }
                            } else {
                                IconButton(
                                    onClick = openFilterMenu,
                                    colors = IconButtonDefaults.iconButtonColors(
                                        contentColor = colors.fgSecondary,
                                    ),
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.ListFilter,
                                        contentDescription = filterA11y,
                                        size = OrbitSpacing.iconSm,
                                    )
                                }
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
                                OrbitMenuDivider()
                                OrbitMenuActionRow(
                                    title = stringResource(R.string.nav_archived),
                                    lucideIconRes = OrbitLucideIcons.Archive,
                                    trailingBadge = if (archivedCount > 0) {
                                        {
                                            Text(
                                                text = archivedCount.toString(),
                                                style = typography.metaSemiBold.copy(fontFeatureSettings = "tnum"),
                                                color = colors.fgSecondary,
                                                maxLines = 1,
                                            )
                                        }
                                    } else {
                                        null
                                    },
                                    onClick = {
                                        filterMenuExpanded = false
                                        dismissSearchIme()
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        onOpenArchived()
                                    },
                                )
                            }
                        }

                        Box {
                            IconButton(
                                onClick = {
                                    dismissSearchIme()
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    when (ui.hosts.size) {
                                        0 -> onOpenPairHost()
                                        1 -> onOpenDirectoryBrowserForHost(ui.hosts.first().hostId)
                                        else -> addWorkspaceHostMenuExpanded = true
                                    }
                                },
                                colors = IconButtonDefaults.iconButtonColors(
                                    contentColor = colors.fgSecondary,
                                ),
                            ) {
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.FolderPlus,
                                    contentDescription = stringResource(R.string.wave1_shell_sidebar_add_workspace_a11y),
                                    size = OrbitSpacing.iconSm,
                                )
                            }
                            OrbitCompactDropdownMenu(
                                expanded = addWorkspaceHostMenuExpanded,
                                onDismissRequest = { addWorkspaceHostMenuExpanded = false },
                                width = 248.dp,
                                maxHeight = 280.dp,
                            ) {
                                OrbitMenuSectionHeader(
                                    title = stringResource(R.string.wave1_shell_sidebar_add_project_from),
                                )
                                ui.hosts.forEach { host ->
                                    val hostDot = hostStatusColor(host.connectionState, colors)
                                    val hostSub = localizedHostConnectionLabel(
                                        state = host.connectionState,
                                        viaSsh = host.viaSshTunnel,
                                    )
                                    val compactTitle = compactHostLabels[host.hostId]
                                        ?: formatCompactHostCardLabel(host, ui.hosts)
                                    OrbitMenuOptionRow(
                                        title = compactTitle,
                                        subtitle = hostSub,
                                        selected = host.hostId == ui.selectedHostId,
                                        leading = {
                                            Box(
                                                modifier = Modifier
                                                    .size(6.dp)
                                                    .clip(CircleShape)
                                                    .background(hostDot),
                                            )
                                        },
                                        onClick = {
                                            addWorkspaceHostMenuExpanded = false
                                            onOpenDirectoryBrowserForHost(host.hostId)
                                        },
                                    )
                                }
                            }
                        }
                    }
                }

                if (projectGroups.isEmpty()) {
                    item(
                        key = "empty::projects",
                        contentType = CONTENT_TYPE_EMPTY_STATE,
                    ) {
                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.md),
                            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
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
                                color = colors.fgTertiary,
                            )
                            if (normalizedQuery.isNotEmpty()) {
                                TextButton(
                                    onClick = { onSearchQueryChange("") },
                                    contentPadding = PaddingValues(horizontal = OrbitSpacing.sm, vertical = 10.dp),
                                    modifier = Modifier.heightIn(min = OrbitSpacing.touchTarget),
                                ) {
                                    Text(
                                        text = stringResource(R.string.wave1_shell_sidebar_clear_search),
                                        style = typography.subheadSemiBold,
                                        color = colors.primary,
                                    )
                                }
                            } else if (ui.sidebarThreadFilter != OrbitSidebarThreadFilter.ALL) {
                                TextButton(
                                    onClick = { onSetThreadFilter(OrbitSidebarThreadFilter.ALL) },
                                    contentPadding = PaddingValues(horizontal = OrbitSpacing.sm, vertical = 10.dp),
                                    modifier = Modifier.heightIn(min = OrbitSpacing.touchTarget),
                                ) {
                                    Text(
                                        text = stringResource(R.string.wave1_shell_sidebar_show_all),
                                        style = typography.subheadSemiBold,
                                        color = colors.primary,
                                    )
                                }
                            }
                        }
                    }
                } else {
                    projectGroups.forEach { group ->
                        val groupHostId = group.hostId
                        val groupHost = hostsById[groupHostId]
                        val groupCompactHostLabel = groupHost?.let { host ->
                            compactHostLabels[groupHostId] ?: formatCompactHostCardLabel(host, ui.hosts)
                        }
                        val isCollapsed = normalizedQuery.isEmpty() &&
                            ui.collapsedProjectIds.contains(group.id)
                        val isActiveProject = isSidebarProjectActive(
                            groupHostId = groupHostId,
                            groupPrimaryCwd = group.primaryCwd,
                            selectedHostId = ui.selectedHostId,
                            activeCwd = ui.activeCwd,
                        )

                        item(
                            key = "proj::${group.id}",
                            contentType = CONTENT_TYPE_PROJECT_HEADER,
                        ) {
                            ProjectTreeHeaderRow(
                                group = group,
                                inlineHostLabel = if (isMultiHost) groupCompactHostLabel else null,
                                reconnectHostLabel = groupCompactHostLabel,
                                hostState = groupHost?.connectionState,
                                resolveHostDetail = { latestUiState.value.detailForHost(groupHostId) },
                                isCollapsed = isCollapsed,
                                isActiveWorkspace = isActiveProject && ui.isNewSessionMode,
                                animateSpinners = animateSpinners,
                                inlineHostTextStyle = rowTextStyles.projectInlineHost,
                                onDismissIme = dismissSearchIme,
                                onToggleCollapse = { onToggleProjectCollapsed(group.id) },
                                onOpenMenu = { onEnsureHostDetail(groupHostId) },
                                onReconnectHost = if (groupHost?.connectionState == FfiConnectionState.DISCONNECTED) {
                                    { onReconnectHost(groupHostId) }
                                } else {
                                    null
                                },
                                onNewSessionHere = {
                                    onNewSessionInWorkspace(groupHostId, group.primaryCwd, null)
                                },
                                onSelectWorkspace = {
                                    onSelectProjectDir(groupHostId, group.primaryCwd)
                                },
                                onRequestCreateWorkspace = { onRequestCreateWorkspace(group) },
                                onRequestRenameProject = { renameProjectTarget = group },
                                onArchiveWorkspace = { wsId -> onArchiveWorkspace(groupHostId, wsId) },
                                onUnarchiveWorkspace = { wsId -> onUnarchiveWorkspace(groupHostId, wsId) },
                                onTogglePin = {
                                    val pinnedId = group.pinnedProjectId
                                    if (pinnedId != null) {
                                        onUnpinProject(pinnedId)
                                    } else {
                                        onPinProject(groupHostId, group.name, group.primaryCwd)
                                    }
                                },
                                onInspectGitDiff = {
                                    onInspectGitDiffAtCwd(groupHostId, group.primaryCwd)
                                },
                                onOpenTerminalHere = {
                                    onOpenTerminalAtCwd(groupHostId, group.primaryCwd)
                                },
                                onCopyPath = { copyPathToClipboard(group.primaryCwd) },
                                onRequestRemoveProject = { removeProjectTarget = group },
                            )
                        }

                        if (!isCollapsed) {
                            val isMoreExpanded = normalizedQuery.isNotEmpty() ||
                                expandedMoreProjectIds.contains(group.id)
                            val uniqueConversations = group.conversations
                                .distinctBy { "${it.hostId}::${it.agent.agentId}" }
                            val visibleThreads = if (isMoreExpanded) {
                                uniqueConversations
                            } else {
                                uniqueConversations.take(MAX_VISIBLE_THREADS_PER_PROJECT)
                            }
                            val hiddenCount = (uniqueConversations.size - MAX_VISIBLE_THREADS_PER_PROJECT)
                                .coerceAtLeast(0)

                            sidebarConversationItems(
                                items = visibleThreads,
                                keyPrefix = "thread::${group.id}",
                                selectedHostId = ui.selectedHostId,
                                selectedAgentId = ui.selectedAgentId,
                                isNewSessionMode = ui.isNewSessionMode,
                                showGlobalOverview = ui.showGlobalOverview,
                                isMultiHost = false,
                                compactHostLabels = compactHostLabels,
                                providerCatalogsByHost = providerCatalogsByHost,
                                forcePinned = false,
                                showWorkspaceHint = false,
                                indentStart = 18.dp,
                                animateSpinners = animateSpinners,
                                rowTextStyles = rowTextStyles,
                                onDismissIme = dismissSearchIme,
                                onSelectAgent = onSelectAgent,
                                onTogglePinThread = onTogglePinThread,
                                onMarkAgentRead = onMarkAgentRead,
                                onMarkAgentUnread = onMarkAgentUnread,
                                onNewSessionInWorkspace = onNewSessionInWorkspace,
                                onInspectGitDiffAtCwd = onInspectGitDiffAtCwd,
                                onOpenTerminalAtCwd = onOpenTerminalAtCwd,
                                onCopyPath = copyPathToClipboard,
                                onArchiveAgent = onArchiveAgent,
                            )

                            if (hiddenCount > 0) {
                                item(
                                    key = "more::${group.id}",
                                    contentType = CONTENT_TYPE_SHOW_MORE,
                                ) {
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .padding(horizontal = OrbitSpacing.sm)
                                            .heightIn(min = OrbitChromeTokens.MenuMinRowHeight)
                                            .clip(RoundedCornerShape(OrbitRadius.lg))
                                            .clickable(role = Role.Button) {
                                                dismissSearchIme()
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                expandedMoreProjectIds = if (isMoreExpanded) {
                                                    expandedMoreProjectIds - group.id
                                                } else {
                                                    expandedMoreProjectIds + group.id
                                                }
                                            }
                                            .padding(
                                                start = 40.dp,
                                                end = OrbitSpacing.md,
                                                top = OrbitChromeTokens.MenuRowVerticalPadding,
                                                bottom = OrbitChromeTokens.MenuRowVerticalPadding,
                                            ),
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
                                            style = typography.metaMedium.copy(fontFeatureSettings = "tnum"),
                                            color = colors.fgTertiary,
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
        }

        // 3. Desktop-Parity Thumb-Zone Bottom Dock (extracted for Strong Skipping + scoped bottom/IME insets)
        FleetDrawerFooterDock(
            hasHosts = hasHosts,
            fleetHealth = fleetHealth,
            onOpenPairHost = {
                dismissSearchIme()
                haptics.perform(OrbitHapticTier.ACTION)
                onOpenPairHost()
            },
            onOpenSettings = {
                dismissSearchIme()
                haptics.perform(OrbitHapticTier.SELECTION)
                onOpenSettings()
            },
            onOpenHostsSettings = {
                dismissSearchIme()
                haptics.perform(OrbitHapticTier.SELECTION)
                onOpenHostsSettings()
            },
        )
    }
}

private fun LazyListScope.sidebarConversationItems(
    items: List<FfiSidebarConversation>,
    keyPrefix: String,
    selectedHostId: String?,
    selectedAgentId: String?,
    isNewSessionMode: Boolean,
    showGlobalOverview: Boolean,
    isMultiHost: Boolean,
    compactHostLabels: Map<String, String>,
    providerCatalogsByHost: Map<String, Map<FfiProviderKind, FfiProviderModelCatalog>>,
    forcePinned: Boolean,
    showWorkspaceHint: Boolean,
    indentStart: Dp,
    animateSpinners: Boolean,
    rowTextStyles: SidebarRowTextStyles,
    onDismissIme: () -> Unit,
    onSelectAgent: (hostId: String, agentId: String) -> Unit,
    onTogglePinThread: (hostId: String, agentId: String) -> Unit,
    onMarkAgentRead: (hostId: String, agentId: String) -> Unit,
    onMarkAgentUnread: (hostId: String, agentId: String) -> Unit,
    onNewSessionInWorkspace: (hostId: String, cwd: String, provider: FfiProviderKind?) -> Unit,
    onInspectGitDiffAtCwd: (hostId: String, cwd: String) -> Unit,
    onOpenTerminalAtCwd: (hostId: String, cwd: String) -> Unit,
    onCopyPath: (String) -> Unit,
    onArchiveAgent: (hostId: String, agentId: String) -> Unit,
) {
    items(
        items = items,
        key = { conv -> "$keyPrefix::${conv.hostId}::${conv.agent.agentId}" },
        contentType = { CONTENT_TYPE_CONVERSATION_ROW },
    ) { conv ->
        val agent = conv.agent
        val convHostId = conv.hostId
        val isSelected = isSidebarConversationSelected(
            hostId = convHostId,
            agentId = agent.agentId,
            selectedHostId = selectedHostId,
            selectedAgentId = selectedAgentId,
            isNewSessionMode = isNewSessionMode,
            showGlobalOverview = showGlobalOverview,
        )
        val rowUnread = effectiveDrawerConversationUnread(conv, isSelected)
        val catalog = providerCatalogsByHost[convHostId]?.get(agent.provider)
        val modelLabel = remember(agent.provider, agent.model, catalog) {
            resolveCompactModelLabel(agent, catalog)
        }
        ConversationTreeRow(
            agent = agent,
            modelLabel = modelLabel,
            hostLabel = if (isMultiHost) compactHostLabels[convHostId] else null,
            selected = isSelected,
            isUnread = rowUnread,
            isPinned = forcePinned || conv.isPinned,
            isWorktree = conv.isWorktree,
            showWorkspaceHint = showWorkspaceHint,
            indentStart = indentStart,
            animateSpinners = animateSpinners,
            textStyles = rowTextStyles,
            onDismissIme = onDismissIme,
            onSelect = { onSelectAgent(convHostId, agent.agentId) },
            onTogglePin = { onTogglePinThread(convHostId, agent.agentId) },
            onMarkRead = if (rowUnread) {
                { onMarkAgentRead(convHostId, agent.agentId) }
            } else {
                null
            },
            onMarkUnread = if (!rowUnread && !isSelected) {
                { onMarkAgentUnread(convHostId, agent.agentId) }
            } else {
                null
            },
            onNewSessionInWorkspace = {
                onNewSessionInWorkspace(convHostId, agent.cwd, agent.provider)
            },
            onInspectGitDiff = { onInspectGitDiffAtCwd(convHostId, agent.cwd) },
            onOpenTerminalHere = { onOpenTerminalAtCwd(convHostId, agent.cwd) },
            onCopyWorkspacePath = { onCopyPath(agent.cwd) },
            onArchive = { onArchiveAgent(convHostId, agent.agentId) },
        )
    }
}

@Composable
private fun SidebarTopSearchBar(
    searchQuery: String,
    hasHosts: Boolean,
    reducedMotion: Boolean,
    onSearchQueryChange: (String) -> Unit,
    onDismissIme: () -> Unit,
    onNewSession: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val searchFocusRequester = remember { FocusRequester() }
    var isSearchFocused by remember { mutableStateOf(false) }
    val searchLabel = stringResource(R.string.nav_search)
    val searchTextStyle = remember(typography.subhead, colors.fgPrimary) {
        typography.subhead.copy(color = colors.fgPrimary)
    }

    val containerColor by animateColorAsState(
        targetValue = if (isSearchFocused && hasHosts) {
            colors.elevated
        } else {
            MaterialTheme.colorScheme.secondaryContainer
        },
        animationSpec = OrbitMotion.uiSpec(reducedMotion),
        label = "sidebar_search_container",
    )
    val borderColor by animateColorAsState(
        targetValue = if (isSearchFocused && hasHosts) {
            colors.borderStrong
        } else {
            colors.hairline
        },
        animationSpec = OrbitMotion.uiSpec(reducedMotion),
        label = "sidebar_search_border",
    )

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(
                start = OrbitSpacing.md,
                end = OrbitSpacing.sm,
                top = OrbitChromeTokens.TopBarVerticalPadding,
                bottom = OrbitChromeTokens.TopBarVerticalPadding,
            )
            .heightIn(min = OrbitChromeTokens.TopBarHeight),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
    ) {
        Box(
            modifier = Modifier
                .weight(1f)
                .heightIn(min = OrbitChromeTokens.TopBarHeight),
            contentAlignment = Alignment.Center,
        ) {
            BasicTextField(
                value = searchQuery,
                onValueChange = onSearchQueryChange,
                enabled = hasHosts,
                singleLine = true,
                textStyle = searchTextStyle,
                cursorBrush = SolidColor(colors.primary),
                keyboardOptions = KeyboardOptions(
                    imeAction = ImeAction.Search,
                    autoCorrectEnabled = false,
                ),
                keyboardActions = KeyboardActions(
                    onSearch = { onDismissIme() },
                ),
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = OrbitChromeTokens.TopBarHeight)
                    .focusRequester(searchFocusRequester)
                    .onFocusChanged { isSearchFocused = it.isFocused }
                    .semantics { contentDescription = searchLabel },
                decorationBox = { innerTextField ->
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(min = OrbitChromeTokens.TopBarHeight),
                        contentAlignment = Alignment.Center,
                    ) {
                        Surface(
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(vertical = 4.dp)
                                .heightIn(min = OrbitChromeTokens.ChromeButtonVisualSize),
                            shape = CircleShape,
                            color = containerColor,
                            border = BorderStroke(
                                width = if (isSearchFocused && hasHosts) 1.dp else OrbitSpacing.hairline,
                                color = borderColor,
                            ),
                        ) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(
                                        start = OrbitSpacing.md,
                                        end = if (searchQuery.isNotEmpty()) 44.dp else OrbitSpacing.md,
                                        top = 6.dp,
                                        bottom = 6.dp,
                                    )
                                    .alpha(if (hasHosts) 1f else 0.55f),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                            ) {
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.Search,
                                    contentDescription = null,
                                    tint = if (isSearchFocused && hasHosts) colors.fgPrimary else colors.fgTertiary,
                                    size = OrbitSpacing.iconSm,
                                )
                                Box(
                                    modifier = Modifier.weight(1f),
                                    contentAlignment = Alignment.CenterStart,
                                ) {
                                    if (searchQuery.isEmpty()) {
                                        Text(
                                            text = searchLabel,
                                            style = typography.subhead,
                                            color = colors.fgTertiary,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                            modifier = Modifier.clearAndSetSemantics {},
                                        )
                                    }
                                    innerTextField()
                                }
                            }
                        }
                    }
                },
            )
            if (searchQuery.isNotEmpty()) {
                IconButton(
                    onClick = { onSearchQueryChange("") },
                    modifier = Modifier.align(Alignment.CenterEnd),
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.X,
                        contentDescription = stringResource(R.string.wave1_shell_sidebar_clear_search),
                        tint = colors.fgSecondary,
                        size = OrbitSpacing.iconSm,
                    )
                }
            }
        }

        FilledTonalIconButton(
            onClick = onNewSession,
            enabled = hasHosts,
            shape = CircleShape,
            colors = IconButtonDefaults.filledTonalIconButtonColors(
                containerColor = MaterialTheme.colorScheme.secondaryContainer,
                contentColor = MaterialTheme.colorScheme.onSecondaryContainer,
                disabledContainerColor = MaterialTheme.colorScheme.secondaryContainer.copy(alpha = 0.45f),
                disabledContentColor = colors.fgTertiary.copy(alpha = 0.55f),
            ),
        ) {
            OrbitLucideIcon(
                iconRes = OrbitLucideIcons.SquarePen,
                contentDescription = stringResource(R.string.nav_new_session),
                size = OrbitSpacing.iconSm,
            )
        }
    }
}

@Composable
private fun FleetDrawerFooterDock(
    hasHosts: Boolean,
    fleetHealth: FleetHealthSummary,
    onOpenPairHost: () -> Unit,
    onOpenSettings: () -> Unit,
    onOpenHostsSettings: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .windowInsetsPadding(
                WindowInsets.navigationBars
                    .union(WindowInsets.ime)
                    .only(WindowInsetsSides.Bottom),
            ),
    ) {
        HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)
        BoxWithConstraints(
            modifier = Modifier
                .fillMaxWidth()
                .padding(
                    start = OrbitSpacing.md,
                    end = 10.dp,
                    top = OrbitChromeTokens.TopBarVerticalPadding,
                    bottom = OrbitChromeTokens.TopBarVerticalPadding,
                ),
        ) {
            val dockWidth = maxWidth
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .height(IntrinsicSize.Min),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
            ) {
                if (!hasHosts) {
                    DrawerFooterPill(
                        onClick = onOpenPairHost,
                        horizontalPadding = OrbitSpacing.md,
                        contentSpacing = OrbitSpacing.sm,
                        fillWidth = true,
                        modifier = Modifier
                            .weight(1f)
                            .fillMaxHeight()
                            .widthIn(min = OrbitSpacing.touchTarget),
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.QrCode,
                            contentDescription = null,
                            tint = colors.fgPrimary,
                            size = OrbitSpacing.iconSm,
                        )
                        Text(
                            text = stringResource(R.string.nav_pair_host),
                            style = typography.subheadSemiBold,
                            color = colors.fgPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }

                    DrawerFooterCircleButton(
                        iconRes = OrbitLucideIcons.Settings,
                        contentDescription = stringResource(R.string.nav_settings),
                        onClick = onOpenSettings,
                    )
                } else {
                    DrawerFooterPill(
                        onClick = onOpenSettings,
                        horizontalPadding = OrbitSpacing.md,
                        contentSpacing = OrbitSpacing.sm,
                        fillWidth = true,
                        modifier = Modifier
                            .weight(1f)
                            .fillMaxHeight()
                            .widthIn(min = OrbitSpacing.touchTarget),
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.Settings,
                            contentDescription = null,
                            tint = colors.fgPrimary,
                            size = OrbitSpacing.iconSm,
                        )
                        Text(
                            text = stringResource(R.string.nav_settings),
                            style = typography.subheadMedium,
                            color = colors.fgPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }

                    if (fleetHealth.shouldShowPill) {
                        val pillDotColor = when {
                            fleetHealth.offline == fleetHealth.total -> colors.dangerRemoved
                            fleetHealth.offline > 0 || fleetHealth.connecting > 0 -> colors.warning
                            else -> colors.directAdded
                        }
                        val offlineWord = stringResource(R.string.wave1_shell_sidebar_fleet_offline)
                        val connectingWord = stringResource(R.string.wave1_shell_sidebar_fleet_connecting)
                        val onlineWord = stringResource(R.string.wave1_shell_briefing_online)
                        val pillLabel = when {
                            fleetHealth.total > 1 -> "${fleetHealth.online}/${fleetHealth.total}"
                            fleetHealth.offline > 0 -> offlineWord
                            else -> connectingWord
                        }
                        val manageHostsA11y = stringResource(R.string.wave1_shell_sidebar_manage_hosts_a11y)
                        val totalHostsLabel = stringResource(R.string.header_hosts_count, fleetHealth.total)
                        val healthA11ySummary = buildList {
                            if (fleetHealth.total > 1) {
                                add(totalHostsLabel)
                                add("${fleetHealth.online} $onlineWord")
                                if (fleetHealth.offline > 0) add("${fleetHealth.offline} $offlineWord")
                                if (fleetHealth.connecting > 0) add("${fleetHealth.connecting} $connectingWord")
                            } else if (fleetHealth.offline > 0) {
                                add(offlineWord)
                            } else {
                                add(connectingWord)
                            }
                        }.joinToString(", ")

                        val ratioFraction = if (fleetHealth.total > 1) 0.44f else 0.40f
                        val remainingForHealth = (dockWidth - OrbitSpacing.touchTarget - 8.dp)
                            .coerceAtLeast(0.dp)
                        val maxHealthWidth = (dockWidth * ratioFraction)
                            .coerceAtMost(remainingForHealth)

                        if (maxHealthWidth >= 48.dp) {
                            DrawerFooterPill(
                                onClick = onOpenHostsSettings,
                                horizontalPadding = OrbitSpacing.md,
                                contentSpacing = 6.dp,
                                a11yContentDescription = manageHostsA11y,
                                a11yStateDescription = healthA11ySummary,
                                a11yClickLabel = manageHostsA11y,
                                modifier = Modifier
                                    .fillMaxHeight()
                                    .widthIn(min = OrbitSpacing.touchTarget, max = maxHealthWidth),
                            ) {
                                Box(
                                    modifier = Modifier
                                        .size(6.dp)
                                        .clip(CircleShape)
                                        .background(pillDotColor),
                                )
                                Text(
                                    text = pillLabel,
                                    style = typography.metaSemiBold.copy(fontFeatureSettings = "tnum"),
                                    color = colors.fgSecondary,
                                    maxLines = 1,
                                    softWrap = false,
                                    overflow = TextOverflow.Ellipsis,
                                    modifier = Modifier.clearAndSetSemantics {},
                                )
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun DrawerFooterPill(
    onClick: () -> Unit,
    horizontalPadding: Dp,
    contentSpacing: Dp,
    modifier: Modifier = Modifier,
    fillWidth: Boolean = false,
    a11yContentDescription: String? = null,
    a11yStateDescription: String? = null,
    a11yClickLabel: String? = null,
    content: @Composable RowScope.() -> Unit,
) {
    val interactionSource = remember { MutableInteractionSource() }
    val surfaceWidthModifier = if (fillWidth) Modifier.fillMaxWidth() else Modifier
    Box(
        modifier = modifier
            .heightIn(min = OrbitSpacing.touchTarget)
            .semantics(mergeDescendants = true) {
                if (a11yContentDescription != null) {
                    contentDescription = a11yContentDescription
                }
                if (a11yStateDescription != null) {
                    stateDescription = a11yStateDescription
                }
            }
            .clickable(
                interactionSource = interactionSource,
                indication = null,
                onClickLabel = a11yClickLabel,
                role = Role.Button,
                onClick = onClick,
            ),
        contentAlignment = Alignment.Center,
    ) {
        Surface(
            modifier = surfaceWidthModifier
                .fillMaxHeight()
                .padding(vertical = 2.dp)
                .heightIn(min = 44.dp),
            shape = CircleShape,
            color = MaterialTheme.colorScheme.secondaryContainer,
            contentColor = MaterialTheme.colorScheme.onSecondaryContainer,
        ) {
            Row(
                modifier = Modifier
                    .fillMaxHeight()
                    .indication(interactionSource, FooterControlRipple)
                    .padding(horizontal = horizontalPadding, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(contentSpacing),
                content = content,
            )
        }
    }
}

@Composable
private fun DrawerFooterCircleButton(
    iconRes: Int,
    contentDescription: String,
    onClick: () -> Unit,
    badgeDotColor: Color? = null,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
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
                role = Role.Button,
                onClick = onClick,
            ),
        contentAlignment = Alignment.Center,
    ) {
        Box(
            modifier = Modifier.size(44.dp),
            contentAlignment = Alignment.Center,
        ) {
            Surface(
                modifier = Modifier.fillMaxSize(),
                shape = CircleShape,
                color = MaterialTheme.colorScheme.secondaryContainer,
                contentColor = MaterialTheme.colorScheme.onSecondaryContainer,
            ) {
                Box(
                    modifier = Modifier
                        .fillMaxSize()
                        .indication(interactionSource, FooterControlRipple),
                    contentAlignment = Alignment.Center,
                ) {
                    OrbitLucideIcon(
                        iconRes = iconRes,
                        contentDescription = null,
                        tint = colors.fgPrimary,
                        size = OrbitSpacing.iconSm,
                    )
                }
            }
            if (badgeDotColor != null) {
                // Placed outside the clipped Surface so press ripples never muddy the badge or lid.
                Box(
                    modifier = Modifier
                        .align(Alignment.TopEnd)
                        .padding(top = 1.dp, end = 1.dp)
                        .size(9.dp)
                        .background(colors.drawer, CircleShape)
                        .padding(1.5.dp)
                        .background(badgeDotColor, CircleShape),
                )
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
    badgeA11ySummary: String?,
    badgeAccent: Boolean,
    onClick: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val containerColor = if (selected) {
        MaterialTheme.colorScheme.secondaryContainer
    } else {
        Color.Transparent
    }
    val contentColor = if (selected) {
        MaterialTheme.colorScheme.onSecondaryContainer
    } else {
        colors.fgSecondary
    }
    Surface(
        selected = selected,
        onClick = onClick,
        shape = RoundedCornerShape(OrbitRadius.lg),
        color = containerColor,
        contentColor = contentColor,
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = OrbitChromeTokens.MenuMinRowHeight)
            .semantics(mergeDescendants = true) {
                this.selected = selected
                role = Role.Button
                if (badgeA11ySummary != null) {
                    stateDescription = badgeA11ySummary
                }
            },
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        ) {
            OrbitLucideIcon(
                iconRes = iconRes,
                contentDescription = null,
                tint = if (selected) colors.fgPrimary else colors.fgSecondary,
                size = OrbitSpacing.iconSm,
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
                val badgeBg = when {
                    badgeAccent && colors.isDark -> colors.warningBg
                    badgeAccent -> colors.warning.copy(alpha = 0.11f)
                    selected -> colors.tonalContainerHigh
                    else -> colors.tonalContainer
                }
                Box(
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(badgeBg)
                        .padding(horizontal = 7.dp, vertical = 2.dp),
                ) {
                    Text(
                        text = badgeText,
                        style = typography.metaSemiBold.copy(fontFeatureSettings = "tnum"),
                        color = if (badgeAccent) colors.warning else colors.fgSecondary,
                        maxLines = 1,
                        modifier = if (badgeA11ySummary != null) {
                            Modifier.clearAndSetSemantics {}
                        } else {
                            Modifier
                        },
                    )
                }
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
            .padding(horizontal = OrbitSpacing.lg, vertical = 4.dp)
            .semantics(mergeDescendants = true) { heading() },
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            text = title,
            style = typography.metaMedium,
            color = accent ?: colors.fgTertiary,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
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
                    color = colors.fgTertiary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = OrbitSpacing.touchTarget)
                        .clip(RoundedCornerShape(OrbitRadius.lg))
                        .background(colors.surfaceRecessed)
                        .border(OrbitSpacing.hairline, colors.borderDefault, RoundedCornerShape(OrbitRadius.lg))
                        .padding(horizontal = 12.dp, vertical = 10.dp),
                    contentAlignment = Alignment.CenterStart,
                ) {
                    val placeholder = stringResource(R.string.wave1_shell_sidebar_rename_placeholder)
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
                        decorationBox = { innerTextField ->
                            Box(contentAlignment = Alignment.CenterStart) {
                                if (nameDraft.isEmpty()) {
                                    Text(
                                        text = placeholder,
                                        style = typography.subhead,
                                        color = colors.fgTertiary,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                }
                                innerTextField()
                            }
                        },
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
                    color = if (nameDraft.trim().isNotEmpty()) colors.primary else colors.fgTertiary,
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

/**
 * 2-child flush-left layout (Parity-4) pairing the project title with its adjacent compact host
 * label (`6.dp` gap) with zero `SubcomposeLayout` overhead and zero rigid `84.dp` cap:
 * - When both fit, places them flush-left and leaves trailing slack on the end edge.
 * - When constrained, protects short titles (`<= 6` display units) first, and otherwise assigns
 *   higher shrink weight (`2:1`) to longer host labels while preserving readable floors.
 */
@Composable
private fun FlushLeftProjectHostLabelLayout(
    projectName: String,
    hostLabel: String,
    modifier: Modifier = Modifier,
    gap: Dp = 6.dp,
    titleContent: @Composable () -> Unit,
    hostContent: @Composable () -> Unit,
) {
    val titleUnits = remember(projectName) { estimateCompactDisplayUnits(projectName) }
    val hostUnits = remember(hostLabel) { estimateCompactDisplayUnits(hostLabel) }
    Layout(
        modifier = modifier,
        content = {
            titleContent()
            hostContent()
        },
    ) { measurables, constraints ->
        val titleMeasurable = measurables.getOrNull(0)
        val hostMeasurable = measurables.getOrNull(1)
        if (titleMeasurable == null || hostMeasurable == null) {
            val single = (titleMeasurable ?: hostMeasurable)
                ?.measure(constraints.copy(minWidth = 0, minHeight = 0))
            val w = (single?.width ?: 0).coerceIn(constraints.minWidth, constraints.maxWidth)
            val h = (single?.height ?: 0).coerceIn(constraints.minHeight, constraints.maxHeight)
            layout(w, h) {
                single?.placeRelative(0, (h - single.height) / 2)
            }
        } else {
            val gapPx = gap.roundToPx()
            if (!constraints.hasBoundedWidth) {
                val loose = constraints.copy(minWidth = 0, minHeight = 0)
                val titlePlaceable = titleMeasurable.measure(loose)
                val hostPlaceable = hostMeasurable.measure(loose)
                val w = (titlePlaceable.width + gapPx + hostPlaceable.width)
                    .coerceAtLeast(constraints.minWidth)
                val h = maxOf(titlePlaceable.height, hostPlaceable.height)
                    .coerceIn(constraints.minHeight, constraints.maxHeight)
                layout(w, h) {
                    titlePlaceable.placeRelative(0, (h - titlePlaceable.height) / 2)
                    hostPlaceable.placeRelative(
                        x = titlePlaceable.width + gapPx,
                        y = (h - hostPlaceable.height) / 2,
                    )
                }
            } else {
                val totalWidth = constraints.maxWidth
                val available = (totalWidth - gapPx).coerceAtLeast(0)
                val titleNatural = titleMeasurable.maxIntrinsicWidth(constraints.maxHeight).coerceAtLeast(0)
                val hostNatural = hostMeasurable.maxIntrinsicWidth(constraints.maxHeight).coerceAtLeast(0)
                val floorPx = SIDEBAR_ROW_SEGMENT_MIN_WIDTH.roundToPx()

                val targetTitleMax: Int = when {
                    titleNatural + hostNatural <= available -> titleNatural.coerceAtMost(available)
                    titleUnits <= SIDEBAR_TITLE_PROTECT_MAX_UNITS -> {
                        val hostFloor = minOf(hostNatural, floorPx, (available * 0.42f).toInt())
                        minOf(titleNatural, (available - hostFloor).coerceAtLeast(0))
                    }
                    else -> {
                        val overflow = (titleNatural + hostNatural - available).coerceAtLeast(0)
                        val titleShrink = 1
                        val hostShrink = if (hostUnits <= SIDEBAR_HOST_SHORT_MAX_UNITS) 1 else 2
                        val totalShrink = titleShrink + hostShrink
                        val rawTitleCut = (overflow * titleShrink) / totalShrink
                        val rawHostCut = overflow - rawTitleCut
                        val titleFloor = if (titleUnits >= SIDEBAR_SEGMENT_FLOOR_MIN_UNITS) {
                            minOf(titleNatural, floorPx)
                        } else {
                            minOf(titleNatural, 28.dp.roundToPx())
                        }
                        val hostFloor = if (hostUnits >= SIDEBAR_SEGMENT_FLOOR_MIN_UNITS) {
                            minOf(hostNatural, floorPx)
                        } else {
                            minOf(hostNatural, 24.dp.roundToPx())
                        }
                        val floorSum = titleFloor + hostFloor
                        val effTitleFloor = if (floorSum <= available) {
                            titleFloor
                        } else {
                            (available * 0.60f).toInt()
                        }
                        val effHostFloor = if (floorSum <= available) {
                            hostFloor
                        } else {
                            (available - effTitleFloor).coerceAtLeast(0)
                        }
                        var targetTitle = (titleNatural - rawTitleCut).coerceAtLeast(effTitleFloor)
                        var targetHost = (hostNatural - rawHostCut).coerceAtLeast(effHostFloor)
                        val used = targetTitle + targetHost
                        if (used > available) {
                            val extra = used - available
                            val hostCanGive = (targetHost - effHostFloor).coerceAtLeast(0)
                            val hostTake = minOf(extra, hostCanGive)
                            targetHost -= hostTake
                            val remain = extra - hostTake
                            if (remain > 0) {
                                targetTitle = (targetTitle - remain).coerceAtLeast(0)
                            }
                        } else if (used < available) {
                            val spare = available - used
                            val titleWants = (titleNatural - targetTitle).coerceAtLeast(0)
                            targetTitle += minOf(spare, titleWants)
                        }
                        targetTitle.coerceIn(0, available)
                    }
                }

                val titlePlaceable = titleMeasurable.measure(
                    constraints.copy(minWidth = 0, maxWidth = targetTitleMax, minHeight = 0),
                )
                val hostMax = (available - titlePlaceable.width).coerceAtLeast(0)
                val hostPlaceable = hostMeasurable.measure(
                    constraints.copy(minWidth = 0, maxWidth = hostMax, minHeight = 0),
                )
                val h = maxOf(titlePlaceable.height, hostPlaceable.height)
                    .coerceIn(constraints.minHeight, constraints.maxHeight)
                layout(totalWidth, h) {
                    titlePlaceable.placeRelative(0, (h - titlePlaceable.height) / 2)
                    if (hostPlaceable.width > 0) {
                        hostPlaceable.placeRelative(
                            x = titlePlaceable.width + gapPx,
                            y = (h - hostPlaceable.height) / 2,
                        )
                    }
                }
            }
        }
    }
}

/**
 * Slack-redistributing 2-child layout for conversation Line 2 metadata so a short model tag
 * (e.g. `Opus`) yields unused width to `host · repo` rather than splitting strictly 50/50.
 */
@Composable
private fun ConversationLine2Layout(
    modifier: Modifier = Modifier,
    gap: Dp = 4.dp,
    primaryContent: @Composable () -> Unit,
    hintContent: @Composable () -> Unit,
) {
    Layout(
        modifier = modifier,
        content = {
            primaryContent()
            hintContent()
        },
    ) { measurables, constraints ->
        val primaryMeasurable = measurables.getOrNull(0)
        val hintMeasurable = measurables.getOrNull(1)
        if (primaryMeasurable == null || hintMeasurable == null) {
            val single = (primaryMeasurable ?: hintMeasurable)
                ?.measure(constraints.copy(minWidth = 0, minHeight = 0))
            val w = (single?.width ?: 0).coerceIn(constraints.minWidth, constraints.maxWidth)
            val h = (single?.height ?: 0).coerceIn(constraints.minHeight, constraints.maxHeight)
            layout(w, h) {
                single?.placeRelative(0, (h - single.height) / 2)
            }
        } else {
            val gapPx = gap.roundToPx()
            if (!constraints.hasBoundedWidth) {
                val loose = constraints.copy(minWidth = 0, minHeight = 0)
                val primaryPlaceable = primaryMeasurable.measure(loose)
                val hintPlaceable = hintMeasurable.measure(loose)
                val w = (primaryPlaceable.width + gapPx + hintPlaceable.width)
                    .coerceAtLeast(constraints.minWidth)
                val h = maxOf(primaryPlaceable.height, hintPlaceable.height)
                    .coerceIn(constraints.minHeight, constraints.maxHeight)
                layout(w, h) {
                    primaryPlaceable.placeRelative(0, (h - primaryPlaceable.height) / 2)
                    hintPlaceable.placeRelative(
                        x = primaryPlaceable.width + gapPx,
                        y = (h - hintPlaceable.height) / 2,
                    )
                }
            } else {
                val totalWidth = constraints.maxWidth
                val available = (totalWidth - gapPx).coerceAtLeast(0)
                val primaryNatural = primaryMeasurable.maxIntrinsicWidth(constraints.maxHeight).coerceAtLeast(0)
                val hintNatural = hintMeasurable.maxIntrinsicWidth(constraints.maxHeight).coerceAtLeast(0)
                val primaryBudget = (available * 0.52f).toInt()
                val hintBudget = available - primaryBudget

                val primaryPlaceable: Placeable
                val hintPlaceable: Placeable
                when {
                    primaryNatural + hintNatural <= available -> {
                        primaryPlaceable = primaryMeasurable.measure(
                            constraints.copy(minWidth = 0, maxWidth = primaryNatural.coerceAtMost(available), minHeight = 0),
                        )
                        hintPlaceable = hintMeasurable.measure(
                            constraints.copy(minWidth = 0, maxWidth = (available - primaryPlaceable.width).coerceAtLeast(0), minHeight = 0),
                        )
                    }
                    primaryNatural <= primaryBudget -> {
                        primaryPlaceable = primaryMeasurable.measure(
                            constraints.copy(minWidth = 0, maxWidth = primaryNatural, minHeight = 0),
                        )
                        hintPlaceable = hintMeasurable.measure(
                            constraints.copy(minWidth = 0, maxWidth = (available - primaryPlaceable.width).coerceAtLeast(0), minHeight = 0),
                        )
                    }
                    hintNatural <= hintBudget -> {
                        hintPlaceable = hintMeasurable.measure(
                            constraints.copy(minWidth = 0, maxWidth = hintNatural, minHeight = 0),
                        )
                        primaryPlaceable = primaryMeasurable.measure(
                            constraints.copy(minWidth = 0, maxWidth = (available - hintPlaceable.width).coerceAtLeast(0), minHeight = 0),
                        )
                    }
                    else -> {
                        primaryPlaceable = primaryMeasurable.measure(
                            constraints.copy(minWidth = 0, maxWidth = primaryBudget, minHeight = 0),
                        )
                        hintPlaceable = hintMeasurable.measure(
                            constraints.copy(minWidth = 0, maxWidth = (available - primaryPlaceable.width).coerceAtLeast(0), minHeight = 0),
                        )
                    }
                }
                val h = maxOf(primaryPlaceable.height, hintPlaceable.height)
                    .coerceIn(constraints.minHeight, constraints.maxHeight)
                layout(totalWidth, h) {
                    primaryPlaceable.placeRelative(0, (h - primaryPlaceable.height) / 2)
                    if (hintPlaceable.width > 0) {
                        hintPlaceable.placeRelative(
                            x = primaryPlaceable.width + gapPx,
                            y = (h - hintPlaceable.height) / 2,
                        )
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun ProjectTreeHeaderRow(
    group: FfiSidebarProjectGroup,
    inlineHostLabel: String?,
    reconnectHostLabel: String?,
    hostState: FfiConnectionState?,
    resolveHostDetail: () -> FfiHostDetail?,
    isCollapsed: Boolean,
    isActiveWorkspace: Boolean,
    animateSpinners: Boolean,
    inlineHostTextStyle: TextStyle,
    onDismissIme: () -> Unit,
    onToggleCollapse: () -> Unit,
    onOpenMenu: () -> Unit,
    onReconnectHost: (() -> Unit)?,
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
    var menuExpanded by remember { mutableStateOf(false) }

    val collapsedSignal = remember(isCollapsed, group.conversations) {
        resolveCollapsedProjectSignal(isCollapsed, group.conversations)
    }
    val moreActionsLabel = stringResource(R.string.nav_more_actions)
    val collapsedSignalA11y = when (collapsedSignal) {
        CollapsedProjectSignal.APPROVAL -> stringResource(R.string.wave1_shell_sidebar_status_approval)
        CollapsedProjectSignal.ERROR -> stringResource(R.string.wave1_shell_sidebar_status_error)
        CollapsedProjectSignal.RUNNING -> stringResource(R.string.wave1_shell_sidebar_status_running)
        CollapsedProjectSignal.TIMER -> stringResource(R.string.w2_auto_detail_timer)
        CollapsedProjectSignal.UNREAD -> null
        CollapsedProjectSignal.COUNT -> null
        CollapsedProjectSignal.NONE -> null
    }
    val rowBg = when {
        menuExpanded -> colors.tonalContainerHigh
        isActiveWorkspace -> colors.activeRowFill
        else -> Color.Transparent
    }

    Box(modifier = Modifier.padding(horizontal = OrbitSpacing.sm, vertical = 1.dp)) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = OrbitChromeTokens.MenuMinRowHeight)
                .clip(RoundedCornerShape(OrbitRadius.lg))
                .background(rowBg)
                .semantics(mergeDescendants = true) {
                    if (isActiveWorkspace) {
                        selected = true
                    }
                    if (collapsedSignalA11y != null) {
                        stateDescription = collapsedSignalA11y
                    }
                }
                .combinedClickable(
                    onClick = {
                        onDismissIme()
                        haptics.perform(OrbitHapticTier.SELECTION)
                        onToggleCollapse()
                    },
                    onLongClickLabel = moreActionsLabel,
                    onLongClick = {
                        onDismissIme()
                        onOpenMenu()
                        menuExpanded = true
                    },
                )
                .padding(start = OrbitSpacing.sm, end = 0.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            OrbitLucideIcon(
                iconRes = if (isCollapsed) OrbitLucideIcons.Folder else OrbitLucideIcons.FolderOpen,
                contentDescription = null,
                tint = if (isActiveWorkspace) colors.primary else colors.fgSecondary,
                size = OrbitSpacing.iconSm,
            )
            if (!inlineHostLabel.isNullOrBlank()) {
                FlushLeftProjectHostLabelLayout(
                    projectName = group.name,
                    hostLabel = inlineHostLabel,
                    gap = 6.dp,
                    modifier = Modifier.weight(1f),
                    titleContent = {
                        Text(
                            text = group.name,
                            style = if (isActiveWorkspace) typography.subheadSemiBold else typography.subheadMedium,
                            color = colors.fgPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    },
                    hostContent = {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(4.dp),
                        ) {
                            if (hostState != null) {
                                Box(
                                    modifier = Modifier
                                        .size(6.dp)
                                        .clip(CircleShape)
                                        .background(hostStatusColor(hostState, colors)),
                                )
                            }
                            Text(
                                text = inlineHostLabel,
                                style = inlineHostTextStyle,
                                color = colors.fgTertiary,
                                maxLines = 1,
                                overflow = TextOverflow.MiddleEllipsis,
                            )
                        }
                    },
                )
            } else {
                Text(
                    text = group.name,
                    style = if (isActiveWorkspace) typography.subheadSemiBold else typography.subheadMedium,
                    color = colors.fgPrimary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
            }

            when (collapsedSignal) {
                CollapsedProjectSignal.APPROVAL -> {
                    Box(
                        modifier = Modifier
                            .size(6.dp)
                            .clip(CircleShape)
                            .background(colors.warning),
                    )
                }
                CollapsedProjectSignal.ERROR -> {
                    Box(
                        modifier = Modifier
                            .size(6.dp)
                            .clip(CircleShape)
                            .background(colors.dangerRemoved),
                    )
                }
                CollapsedProjectSignal.RUNNING -> {
                    if (animateSpinners) {
                        CircularProgressIndicator(
                            modifier = Modifier.size(12.dp),
                            strokeWidth = 1.6.dp,
                            color = colors.fgSecondary,
                        )
                    } else {
                        Box(
                            modifier = Modifier
                                .size(6.dp)
                                .clip(CircleShape)
                                .background(colors.fgSecondary),
                        )
                    }
                }
                CollapsedProjectSignal.TIMER -> {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.AlarmClock,
                        contentDescription = null,
                        tint = colors.fgTertiary,
                        size = 12.dp,
                    )
                }
                CollapsedProjectSignal.UNREAD -> {
                    Box(
                        modifier = Modifier
                            .size(6.dp)
                            .clip(CircleShape)
                            .background(colors.info),
                    )
                }
                CollapsedProjectSignal.COUNT -> {
                    Text(
                        text = group.conversations.size.toString(),
                        style = typography.meta,
                        color = colors.fgTertiary,
                        maxLines = 1,
                    )
                }
                CollapsedProjectSignal.NONE -> Unit
            }

            IconButton(
                onClick = {
                    onDismissIme()
                    haptics.perform(OrbitHapticTier.ACTION)
                    onNewSessionHere()
                },
                colors = IconButtonDefaults.iconButtonColors(
                    contentColor = colors.fgSecondary,
                ),
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.Plus,
                    contentDescription = stringResource(R.string.wave1_shell_sidebar_new_session_here),
                    size = OrbitSpacing.iconSm,
                )
            }
        }

        // Desktop-parity grouped Project long-press menu (`H-03`, `H-33`, `H-60`)
        OrbitCompactDropdownMenu(
            expanded = menuExpanded,
            onDismissRequest = { menuExpanded = false },
            width = 256.dp,
            maxHeight = 380.dp,
        ) {
            val detail = resolveHostDetail()
            val activeWorkspaces = remember(group.id, group.workspaceIds, group.primaryCwd, detail?.revision) {
                projectWorkspacesForGroup(group, detail?.workspaces.orEmpty())
            }
            val archivedWorkspaces = remember(group.id, group.workspaceIds, group.primaryCwd, detail?.revision) {
                projectWorkspacesForGroup(group, detail?.archivedWorkspaces.orEmpty())
            }

            OrbitMenuSectionHeader(
                title = group.name,
                trailing = inlineHostLabel,
            )
            if (onReconnectHost != null && !reconnectHostLabel.isNullOrBlank()) {
                OrbitMenuActionRow(
                    title = stringResource(R.string.wave1_shell_sidebar_reconnect_host, reconnectHostLabel),
                    lucideIconRes = OrbitLucideIcons.RefreshCw,
                    onClick = {
                        menuExpanded = false
                        onReconnectHost()
                    },
                )
                OrbitMenuDivider()
            }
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
                activeWorkspaces.forEach { ws ->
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
                archivedWorkspaces.forEach { ws ->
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
 * - `minHeight = 48.dp` (Material 3 touch target) with symmetric vertical padding (`6.dp`)
 * - Line 1 (14sp Medium): single-line title + compact trailing elapsed meta (12sp tertiary, tabular-nums)
 * - Line 2 (12sp): `[OrbitProviderIcon 11.dp][Model][Effort]` + optional `· [Status]` / `· [Host · Workspace]`
 * - Left status gutter priority: Awaiting Permission (warning) > Error (danger dot) >
 *   Foreground / Async Running (compact spinner) > Manual Unread (blue dot) >
 *   Armed Timer (clock) > Unread (blue dot) > Worktree (branch) > empty (zero idle gray dots).
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun ConversationTreeRow(
    agent: FfiAgentCard,
    modelLabel: String,
    hostLabel: String?,
    selected: Boolean,
    isUnread: Boolean,
    isPinned: Boolean,
    isWorktree: Boolean = false,
    showWorkspaceHint: Boolean,
    indentStart: Dp,
    animateSpinners: Boolean,
    textStyles: SidebarRowTextStyles,
    onDismissIme: () -> Unit,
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
    val haptics = rememberOrbitHaptics()
    var menuExpanded by remember { mutableStateOf(false) }

    val resolvedTitle = remember(agent.title, agent.provider) {
        agent.title.trim().ifEmpty { OrbitFormatters.providerLabel(agent.provider) }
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
    val hintText = remember(showWorkspaceHint, agent.cwd, hostLabel) {
        if (!showWorkspaceHint) {
            ""
        } else {
            val shortCwd = OrbitFormatters.shortPath(agent.cwd)
            buildList {
                hostLabel?.trim()?.takeIf { it.isNotEmpty() }?.let { add(it) }
                if (shortCwd.isNotEmpty() && shortCwd != "~") add(shortCwd)
            }.joinToString(" · ")
        }
    }

    val isError = isAgentStatusError(agent)
    val isStopped = !isError && isAgentStatusStopped(agent)
    val hasWorktree = isWorktree || !agent.worktreeBranch.isNullOrBlank()
    val showSpinner = agent.isForegroundRunning() || agent.isAsyncWorkRunning()
    val isManualUnread = isUnread && agent.attentionLabel == "manual_unread"
    val showTimerGlyph = agent.isTimerWaiting()
    val gutterOccupiedByStatus = agent.isAwaitingPermission ||
        isError ||
        showSpinner ||
        isUnread ||
        showTimerGlyph

    // Keep actionable & terminal prose visible; live "Working" is conveyed by the leading spinner
    // and announced via TalkBack stateDescription to preserve horizontal space for host/repo.
    val statusText: String? = when {
        agent.isAwaitingPermission -> stringResource(R.string.wave1_shell_sidebar_status_approval)
        isError -> stringResource(R.string.wave1_shell_sidebar_status_error)
        isStopped -> stringResource(R.string.wave1_shell_sidebar_status_stopped)
        else -> null
    }
    val statusColor = when {
        agent.isAwaitingPermission -> colors.warning
        isError -> colors.dangerRemoved
        else -> colors.fgTertiary
    }

    val runningA11y = if (showSpinner && statusText == null) {
        stringResource(R.string.wave1_shell_sidebar_status_running)
    } else {
        null
    }
    val timerA11y = if (showTimerGlyph && statusText == null) {
        stringResource(R.string.w2_auto_detail_timer)
    } else {
        null
    }
    val worktreeA11y = if (hasWorktree) {
        stringResource(R.string.w2_tools_board_peer_worktree)
    } else {
        null
    }
    val a11yStateSummary = buildList {
        runningA11y?.let { add(it) }
        timerA11y?.let { add(it) }
        worktreeA11y?.let { add(it) }
    }.joinToString(", ")

    val moreActionsLabel = stringResource(R.string.nav_more_actions)
    val rowBg = when {
        menuExpanded -> colors.tonalContainerHigh
        agent.isAwaitingPermission && !selected -> {
            if (colors.isDark) colors.warningBg.copy(alpha = 0.65f) else colors.warning.copy(alpha = 0.08f)
        }
        selected -> colors.activeRowFill
        else -> Color.Transparent
    }

    Box(modifier = Modifier.padding(horizontal = OrbitSpacing.sm, vertical = 1.dp)) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = OrbitChromeTokens.MenuMinRowHeight)
                .clip(RoundedCornerShape(OrbitRadius.lg))
                .background(rowBg)
                .semantics(mergeDescendants = true) {
                    this.selected = selected
                    if (a11yStateSummary.isNotEmpty()) {
                        stateDescription = a11yStateSummary
                    }
                }
                .combinedClickable(
                    onClick = {
                        onDismissIme()
                        haptics.perform(OrbitHapticTier.SELECTION)
                        onSelect()
                    },
                    onLongClickLabel = moreActionsLabel,
                    onLongClick = {
                        onDismissIme()
                        menuExpanded = true
                    },
                )
                .padding(start = indentStart, end = OrbitSpacing.md, top = 6.dp, bottom = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        ) {
            // Left status gutter: Awaiting > Error > Running > ManualUnread > ArmedTimer > Unread > Worktree > Empty
            Box(
                modifier = Modifier.width(16.dp),
                contentAlignment = Alignment.Center,
            ) {
                when {
                    agent.isAwaitingPermission -> {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.TriangleAlert,
                            contentDescription = null,
                            tint = colors.warning,
                            size = 13.dp,
                        )
                    }
                    isError -> {
                        Box(
                            modifier = Modifier
                                .size(6.dp)
                                .clip(CircleShape)
                                .background(colors.dangerRemoved),
                        )
                    }
                    showSpinner -> {
                        if (animateSpinners) {
                            CircularProgressIndicator(
                                modifier = Modifier.size(12.dp),
                                strokeWidth = 1.6.dp,
                                color = colors.fgSecondary,
                            )
                        } else {
                            Box(
                                modifier = Modifier
                                    .size(6.dp)
                                    .clip(CircleShape)
                                    .background(colors.fgSecondary),
                            )
                        }
                    }
                    isManualUnread -> {
                        Box(
                            modifier = Modifier
                                .size(6.dp)
                                .clip(CircleShape)
                                .background(colors.info),
                        )
                    }
                    showTimerGlyph -> {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.AlarmClock,
                            contentDescription = null,
                            tint = colors.fgTertiary,
                            size = 12.dp,
                        )
                    }
                    isUnread -> {
                        Box(
                            modifier = Modifier
                                .size(6.dp)
                                .clip(CircleShape)
                                .background(colors.info),
                        )
                    }
                    hasWorktree -> {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.GitBranch,
                            contentDescription = null,
                            tint = colors.fgTertiary,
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
                // Line 1: 14sp Medium single-line title + optional worktree badge + compact trailing elapsed meta (12sp tertiary, tnum)
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Text(
                        text = resolvedTitle,
                        style = if (selected) textStyles.conversationTitleSelected else textStyles.conversationTitle,
                        color = colors.fgPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f),
                    )
                    if (hasWorktree && gutterOccupiedByStatus) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.GitBranch,
                            contentDescription = null,
                            tint = colors.fgTertiary,
                            size = 11.dp,
                        )
                    }
                    if (compactTime.isNotEmpty()) {
                        Text(
                            text = compactTime,
                            style = textStyles.conversationMetaTabular,
                            color = colors.fgTertiary,
                            maxLines = 1,
                        )
                    }
                }

                // Line 2: 12sp [OrbitProviderIcon 11.dp][Model][Effort] + optional · [Status] + optional · [Host · Workspace]
                val primaryMetaRow: @Composable () -> Unit = {
                    Row(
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
                                style = textStyles.conversationMeta,
                                color = colors.fgSecondary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f, fill = false),
                            )
                            if (effortLabel.isNotEmpty()) {
                                Text(
                                    text = effortLabel,
                                    style = textStyles.conversationMeta,
                                    color = colors.fgTertiary,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                        } else {
                            Text(
                                text = fallbackLabel,
                                style = textStyles.conversationMeta,
                                color = colors.fgSecondary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f, fill = false),
                            )
                        }

                        if (statusText != null) {
                            Text(
                                text = "·",
                                style = textStyles.conversationMeta,
                                color = colors.fgFaint,
                                maxLines = 1,
                                modifier = Modifier.clearAndSetSemantics {},
                            )
                            Text(
                                text = statusText,
                                style = if (agent.isAwaitingPermission) {
                                    textStyles.conversationMetaMedium
                                } else {
                                    textStyles.conversationMeta
                                },
                                color = statusColor,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }
                }

                if (hintText.isNotEmpty()) {
                    ConversationLine2Layout(
                        modifier = Modifier.fillMaxWidth(),
                        gap = 4.dp,
                        primaryContent = primaryMetaRow,
                        hintContent = {
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(4.dp),
                            ) {
                                Text(
                                    text = "·",
                                    style = textStyles.conversationMeta,
                                    color = colors.fgFaint,
                                    maxLines = 1,
                                    modifier = Modifier.clearAndSetSemantics {},
                                )
                                Text(
                                    text = hintText,
                                    style = textStyles.conversationMeta,
                                    color = colors.fgTertiary,
                                    maxLines = 1,
                                    overflow = TextOverflow.MiddleEllipsis,
                                )
                            }
                        },
                    )
                } else {
                    Box(
                        modifier = Modifier.fillMaxWidth(),
                        contentAlignment = Alignment.CenterStart,
                    ) {
                        primaryMetaRow()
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
            OrbitMenuSectionHeader(
                title = resolvedTitle,
                trailing = hostLabel,
            )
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
            OrbitMenuDivider()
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
            // Reversible archive action stays neutral (never tinted error red).
            OrbitMenuActionRow(
                title = stringResource(R.string.wave1_shell_sidebar_archive_session),
                lucideIconRes = OrbitLucideIcons.Archive,
                isDestructive = false,
                onClick = {
                    menuExpanded = false
                    onArchive()
                },
            )
        }
    }
}
