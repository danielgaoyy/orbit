package dev.orbit.android.ui.sheets

import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.IconButton
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitScopedOutcome
import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.store.confirmProjectMemory
import dev.orbit.android.store.deleteProjectMemory
import dev.orbit.android.store.fetchExternalMcpServers
import dev.orbit.android.store.fetchManagedSkills
import dev.orbit.android.store.fetchPlugins
import dev.orbit.android.store.fetchProjectMemories
import dev.orbit.android.store.fetchSandboxConfig
import dev.orbit.android.store.setPluginEnabled
import dev.orbit.android.store.toggleExternalMcpServer
import dev.orbit.android.ui.theme.OrbitGroupedInsetCard
import dev.orbit.android.ui.theme.OrbitGroupedSectionHeader
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import kotlinx.coroutines.launch
import uniffi.orbit_ffi_uniffi.FfiExternalMcpServerRecord
import uniffi.orbit_ffi_uniffi.FfiInstalledPlugin
import uniffi.orbit_ffi_uniffi.FfiManagedSkillRecord
import uniffi.orbit_ffi_uniffi.FfiMcpServerScope
import uniffi.orbit_ffi_uniffi.FfiMcpTransportKind
import uniffi.orbit_ffi_uniffi.FfiMemoryCategory
import uniffi.orbit_ffi_uniffi.FfiMemoryStatus
import uniffi.orbit_ffi_uniffi.FfiProjectMemoryItem
import uniffi.orbit_ffi_uniffi.FfiSandboxMode
import uniffi.orbit_ffi_uniffi.FfiSandboxPolicy
import uniffi.orbit_ffi_uniffi.FfiSkillSource

// ---------------------------------------------------------------------------
// Group 4 — Context & Extensions: MCP Servers, Skills, Memory, Plugins, Sandbox
// ---------------------------------------------------------------------------

@Composable
internal fun SettingsMcpSubpage(
    store: OrbitAndroidStore?,
    liveUi: OrbitUiState?,
    hostId: String,
    rootEpoch: Int,
    onShowToast: (String) -> Unit,
    onBack: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val coroutineScope = rememberCoroutineScope()

    val hostCwds = remember(
        liveUi?.selectedHostId,
        liveUi?.activeCwd,
        liveUi?.projects,
        liveUi?.hostDetail,
        hostId,
    ) {
        collectHostScopedCwds(liveUi, hostId)
    }
    var includeProject by remember(hostId, rootEpoch) { mutableStateOf(hostCwds.isNotEmpty()) }
    var selectedCwd by remember(hostId, rootEpoch) {
        mutableStateOf(hostCwds.firstOrNull().orEmpty())
    }
    LaunchedEffect(hostCwds) {
        if (selectedCwd.isBlank() || selectedCwd !in hostCwds) {
            selectedCwd = hostCwds.firstOrNull().orEmpty()
        }
        if (hostCwds.isEmpty()) {
            includeProject = false
        }
    }

    val effectiveCwd = remember(includeProject, selectedCwd, hostCwds) {
        if (includeProject && selectedCwd.isNotBlank() && selectedCwd in hostCwds) {
            selectedCwd
        } else {
            null
        }
    }

    var servers by remember(hostId, rootEpoch) { mutableStateOf<List<FfiExternalMcpServerRecord>>(emptyList()) }
    var isLoading by remember(hostId, rootEpoch) { mutableStateOf(false) }
    var errorMsg by remember(hostId, rootEpoch) { mutableStateOf<String?>(null) }
    var togglingId by remember(hostId, rootEpoch) { mutableStateOf<String?>(null) }
    var requestSeq by remember(hostId, rootEpoch) { mutableIntStateOf(0) }

    suspend fun loadServers(showSpinner: Boolean) {
        if (store == null || hostId.isBlank()) {
            servers = emptyList()
            errorMsg = null
            isLoading = false
            return
        }
        requestSeq += 1
        val mySeq = requestSeq
        if (showSpinner && servers.isEmpty()) {
            isLoading = true
        }
        try {
            when (val outcome = store.fetchExternalMcpServers(hostId = hostId, cwd = effectiveCwd)) {
                is OrbitScopedOutcome.Success -> {
                    if (mySeq == requestSeq) {
                        servers = outcome.value
                        errorMsg = null
                    }
                }

                is OrbitScopedOutcome.Failure -> {
                    if (mySeq == requestSeq) {
                        errorMsg = outcome.message
                    }
                }

                OrbitScopedOutcome.Stale -> Unit
            }
        } finally {
            if (mySeq == requestSeq) {
                isLoading = false
            }
        }
    }

    LaunchedEffect(store, hostId, rootEpoch, effectiveCwd) {
        loadServers(showSpinner = true)
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(colors.groupedCanvas),
    ) {
        OrbitSettingsTopBar(
            title = stringResource(R.string.w2_settings_item_mcp),
            onBack = onBack,
        )

        OrbitSettingsPullRefreshContainer(
            scopeKey = "mcp:$hostId:$rootEpoch:${effectiveCwd.orEmpty()}",
            onRefresh = { loadServers(showSpinner = false) },
            modifier = Modifier.weight(1f),
        ) {
            LazyColumn(
                modifier = Modifier
                    .fillMaxSize()
                    .navigationBarsPadding(),
                contentPadding = PaddingValues(
                    start = OrbitSpacing.lg,
                    end = OrbitSpacing.lg,
                    top = OrbitSpacing.sm,
                    bottom = OrbitSpacing.xxl,
                ),
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
            ) {
                if (hostId.isBlank() || store == null) {
                    item(key = "mcp_no_host") {
                        OrbitSettingsMessageCard(text = stringResource(R.string.w2_settings_no_host_selected))
                    }
                    return@LazyColumn
                }

                if (hostCwds.isNotEmpty()) {
                    item(key = "mcp_scope_chips") {
                        ExtensionScopeChipsRow(
                            includeProject = includeProject,
                            onSelectIncludeProject = { next ->
                                if (next != includeProject) {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    includeProject = next
                                }
                            },
                            hostCwds = hostCwds,
                            selectedCwd = selectedCwd,
                            onSelectCwd = { nextCwd ->
                                if (nextCwd != selectedCwd) {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    selectedCwd = nextCwd
                                }
                            },
                        )
                    }
                }

                errorMsg?.let { err ->
                    item(key = "mcp_error") {
                        OrbitSettingsMessageCard(text = err, isError = true)
                    }
                }

                if (isLoading && servers.isEmpty()) {
                    item(key = "mcp_loading") {
                        OrbitSettingsLoadingCard()
                    }
                } else if (servers.isEmpty()) {
                    item(key = "mcp_empty") {
                        OrbitSettingsMessageCard(text = stringResource(R.string.w2_settings_mcp_empty))
                    }
                } else {
                    item(key = "mcp_list_card") {
                        OrbitGroupedInsetCard {
                            servers.forEachIndexed { idx, server ->
                                if (idx > 0) OrbitSettingsCardDivider()
                                McpServerRow(
                                    server = server,
                                    busy = togglingId == server.id,
                                    onToggle = { nextEnabled ->
                                        if (togglingId != null) return@McpServerRow
                                        val targetCwd = effectiveCwd
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        togglingId = server.id
                                        coroutineScope.launch {
                                            try {
                                                when (
                                                    val res = store.toggleExternalMcpServer(
                                                        hostId = hostId,
                                                        serverId = server.id,
                                                        enabled = nextEnabled,
                                                        cwd = targetCwd,
                                                    )
                                                ) {
                                                    is OrbitScopedOutcome.Success -> {
                                                        if (effectiveCwd == targetCwd) {
                                                            requestSeq += 1
                                                            servers = res.value
                                                            errorMsg = null
                                                        }
                                                    }

                                                    is OrbitScopedOutcome.Failure -> {
                                                        onShowToast(res.message)
                                                    }

                                                    OrbitScopedOutcome.Stale -> Unit
                                                }
                                            } finally {
                                                if (togglingId == server.id) {
                                                    togglingId = null
                                                }
                                            }
                                        }
                                    },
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
private fun McpServerRow(
    server: FfiExternalMcpServerRecord,
    busy: Boolean,
    onToggle: (Boolean) -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val transportSummary = remember(server.transport) {
        when (val t = server.transport) {
            is FfiMcpTransportKind.Stdio -> {
                if (t.args.isEmpty()) t.command else "${t.command} ${t.args.joinToString(" ")}"
            }

            is FfiMcpTransportKind.StreamableHttp -> t.url
        }
    }

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = OrbitSpacing.touchTarget)
            .toggleable(
                value = server.enabled,
                enabled = server.editable && !busy,
                role = Role.Switch,
                onValueChange = onToggle,
            )
            .padding(horizontal = OrbitSpacing.lg, vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
    ) {
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Text(
                    text = server.name,
                    style = typography.subheadSemiBold,
                    color = colors.fgPrimary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f, fill = false),
                )
                OrbitSettingsBadgePill(
                    label = mcpScopeLabel(server.scope),
                    color = colors.fgSecondary,
                    backgroundColor = colors.subtleFill,
                )
            }

            if (transportSummary.isNotBlank()) {
                Text(
                    text = transportSummary,
                    style = typography.code,
                    color = colors.fgTertiary,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            }

            server.lastProbe?.let { probe ->
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(5.dp),
                ) {
                    OrbitLucideIcon(
                        iconRes = if (probe.ok) OrbitLucideIcons.CircleCheck else OrbitLucideIcons.TriangleAlert,
                        contentDescription = null,
                        tint = if (probe.ok) colors.directAdded else colors.warning,
                        size = 13.dp,
                    )
                    Text(
                        text = if (probe.ok) {
                            stringResource(
                                R.string.w2_settings_mcp_probe_ok,
                                probe.tools.size,
                                probe.latencyMs.toLong(),
                            )
                        } else {
                            probe.error?.takeIf { it.isNotBlank() } ?: "Probe error"
                        },
                        style = typography.meta,
                        color = if (probe.ok) colors.directAdded else colors.warning,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
        }

        if (busy) {
            CircularProgressIndicator(
                modifier = Modifier.size(20.dp),
                strokeWidth = 2.dp,
                color = colors.primary,
            )
        } else {
            Switch(
                checked = server.enabled,
                enabled = server.editable,
                onCheckedChange = null,
                colors = orbitSettingsSwitchColors(colors),
            )
        }
    }
}

private fun mcpScopeLabel(scope: FfiMcpServerScope): String = when (scope) {
    FfiMcpServerScope.ORBIT_USER -> "Orbit"
    FfiMcpServerScope.PROJECT_DOT_MCP -> "Project"
    FfiMcpServerScope.CLAUDE_USER -> "Claude"
    FfiMcpServerScope.CODEX_USER -> "Codex"
    FfiMcpServerScope.ANTIGRAVITY_USER -> "Antigravity"
}

// ---------------------------------------------------------------------------
// Group 4 — Skills (Read-only)
// ---------------------------------------------------------------------------

@Composable
internal fun SettingsSkillsSubpage(
    store: OrbitAndroidStore?,
    liveUi: OrbitUiState?,
    hostId: String,
    rootEpoch: Int,
    onBack: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()

    val hostCwds = remember(
        liveUi?.selectedHostId,
        liveUi?.activeCwd,
        liveUi?.projects,
        liveUi?.hostDetail,
        hostId,
    ) {
        collectHostScopedCwds(liveUi, hostId)
    }
    var includeProject by remember(hostId, rootEpoch) { mutableStateOf(hostCwds.isNotEmpty()) }
    var selectedCwd by remember(hostId, rootEpoch) {
        mutableStateOf(hostCwds.firstOrNull().orEmpty())
    }
    LaunchedEffect(hostCwds) {
        if (selectedCwd.isBlank() || selectedCwd !in hostCwds) {
            selectedCwd = hostCwds.firstOrNull().orEmpty()
        }
        if (hostCwds.isEmpty()) {
            includeProject = false
        }
    }

    val effectiveCwd = remember(includeProject, selectedCwd, hostCwds) {
        if (includeProject && selectedCwd.isNotBlank() && selectedCwd in hostCwds) {
            selectedCwd
        } else {
            null
        }
    }

    var skills by remember(hostId, rootEpoch) { mutableStateOf<List<FfiManagedSkillRecord>>(emptyList()) }
    var isLoading by remember(hostId, rootEpoch) { mutableStateOf(false) }
    var errorMsg by remember(hostId, rootEpoch) { mutableStateOf<String?>(null) }
    var requestSeq by remember(hostId, rootEpoch) { mutableIntStateOf(0) }

    suspend fun loadSkills(showSpinner: Boolean) {
        if (store == null || hostId.isBlank()) {
            skills = emptyList()
            errorMsg = null
            isLoading = false
            return
        }
        requestSeq += 1
        val mySeq = requestSeq
        if (showSpinner && skills.isEmpty()) {
            isLoading = true
        }
        try {
            when (val outcome = store.fetchManagedSkills(hostId = hostId, cwd = effectiveCwd)) {
                is OrbitScopedOutcome.Success -> {
                    if (mySeq == requestSeq) {
                        skills = outcome.value
                        errorMsg = null
                    }
                }

                is OrbitScopedOutcome.Failure -> {
                    if (mySeq == requestSeq) {
                        errorMsg = outcome.message
                    }
                }

                OrbitScopedOutcome.Stale -> Unit
            }
        } finally {
            if (mySeq == requestSeq) {
                isLoading = false
            }
        }
    }

    LaunchedEffect(store, hostId, rootEpoch, effectiveCwd) {
        loadSkills(showSpinner = true)
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(colors.groupedCanvas),
    ) {
        OrbitSettingsTopBar(
            title = stringResource(R.string.w2_settings_item_skills),
            onBack = onBack,
            trailing = {
                OrbitSettingsBadgePill(
                    label = stringResource(R.string.w2_settings_readonly_badge),
                    color = colors.fgSecondary,
                    backgroundColor = colors.subtleFill,
                )
            },
        )

        OrbitSettingsPullRefreshContainer(
            scopeKey = "skills:$hostId:$rootEpoch:${effectiveCwd.orEmpty()}",
            onRefresh = { loadSkills(showSpinner = false) },
            modifier = Modifier.weight(1f),
        ) {
            LazyColumn(
                modifier = Modifier
                    .fillMaxSize()
                    .navigationBarsPadding(),
                contentPadding = PaddingValues(
                    start = OrbitSpacing.lg,
                    end = OrbitSpacing.lg,
                    top = OrbitSpacing.sm,
                    bottom = OrbitSpacing.xxl,
                ),
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
            ) {
                if (hostId.isBlank() || store == null) {
                    item(key = "skills_no_host") {
                        OrbitSettingsMessageCard(text = stringResource(R.string.w2_settings_no_host_selected))
                    }
                    return@LazyColumn
                }

                if (hostCwds.isNotEmpty()) {
                    item(key = "skills_scope_chips") {
                        ExtensionScopeChipsRow(
                            includeProject = includeProject,
                            onSelectIncludeProject = { next ->
                                if (next != includeProject) {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    includeProject = next
                                }
                            },
                            hostCwds = hostCwds,
                            selectedCwd = selectedCwd,
                            onSelectCwd = { nextCwd ->
                                if (nextCwd != selectedCwd) {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    selectedCwd = nextCwd
                                }
                            },
                        )
                    }
                }

                errorMsg?.let { err ->
                    item(key = "skills_error") {
                        OrbitSettingsMessageCard(text = err, isError = true)
                    }
                }

                if (isLoading && skills.isEmpty()) {
                    item(key = "skills_loading") {
                        OrbitSettingsLoadingCard()
                    }
                } else if (skills.isEmpty()) {
                    item(key = "skills_empty") {
                        OrbitSettingsMessageCard(text = stringResource(R.string.w2_settings_skills_empty))
                    }
                } else {
                    item(key = "skills_list_card") {
                        OrbitGroupedInsetCard {
                            skills.forEachIndexed { idx, skill ->
                                if (idx > 0) OrbitSettingsCardDivider()
                                SkillRecordRow(skill = skill)
                            }
                        }
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun SkillRecordRow(skill: FfiManagedSkillRecord) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val triggerText = remember(skill.isCommand, skill.slug, skill.argumentHint, skill.triggers) {
        when {
            skill.isCommand -> {
                val hint = skill.argumentHint?.takeIf { it.isNotBlank() }?.let { " $it" }.orEmpty()
                "/${skill.slug}$hint"
            }

            skill.triggers.isNotEmpty() -> skill.triggers.joinToString(" · ")
            else -> ""
        }
    }
    val hasBadges = skill.approxTokens > 0u || skill.hasScripts || skill.hasReferences

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = OrbitSpacing.touchTarget)
            .padding(horizontal = OrbitSpacing.lg, vertical = 12.dp),
        verticalArrangement = Arrangement.spacedBy(5.dp),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Text(
                text = skill.name,
                style = typography.subheadSemiBold,
                color = if (skill.enabled) colors.fgPrimary else colors.fgTertiary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
            OrbitSettingsBadgePill(
                label = skillSourceLabel(skill.source),
                color = colors.fgSecondary,
                backgroundColor = colors.subtleFill,
            )
            if (!skill.enabled) {
                OrbitSettingsBadgePill(
                    label = stringResource(R.string.w2_settings_state_off),
                    color = colors.fgTertiary,
                    backgroundColor = colors.subtleFill,
                )
            }
        }

        if (triggerText.isNotBlank()) {
            Text(
                text = triggerText,
                style = typography.code,
                color = colors.info,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }

        if (skill.description.isNotBlank()) {
            Text(
                text = skill.description,
                style = typography.meta,
                color = colors.fgSecondary,
                maxLines = 3,
                overflow = TextOverflow.Ellipsis,
            )
        }

        if (hasBadges) {
            FlowRow(
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                if (skill.approxTokens > 0u) {
                    OrbitSettingsBadgePill(
                        label = stringResource(R.string.w2_settings_skills_tokens, skill.approxTokens.toInt()),
                        color = colors.fgTertiary,
                        backgroundColor = colors.subtleFill,
                    )
                }
                if (skill.hasScripts) {
                    OrbitSettingsBadgePill(
                        label = stringResource(R.string.w2_settings_skills_scripts),
                        color = colors.directAdded,
                    )
                }
                if (skill.hasReferences) {
                    OrbitSettingsBadgePill(
                        label = stringResource(R.string.w2_settings_skills_refs),
                        color = colors.relay,
                    )
                }
            }
        }
    }
}

private fun skillSourceLabel(source: FfiSkillSource): String = when (source) {
    FfiSkillSource.ORBIT_USER -> "Orbit"
    FfiSkillSource.ORBIT_PROJECT -> "Project"
    FfiSkillSource.CLAUDE_USER -> "Claude"
    FfiSkillSource.CLAUDE_PROJECT -> "Claude Proj"
    FfiSkillSource.CODEX_USER -> "Codex"
    FfiSkillSource.ANTIGRAVITY_USER -> "Antigravity"
    FfiSkillSource.BUILTIN -> "Built-in"
}

// ---------------------------------------------------------------------------
// Group 4 — Project Memory (Confirm + Delete, Strictly Host-Scoped CWD)
// ---------------------------------------------------------------------------

@Composable
internal fun SettingsMemorySubpage(
    store: OrbitAndroidStore?,
    liveUi: OrbitUiState?,
    hostId: String,
    rootEpoch: Int,
    onShowToast: (String) -> Unit,
    onBack: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val haptics = rememberOrbitHaptics()
    val coroutineScope = rememberCoroutineScope()

    val hostCwds = remember(
        liveUi?.selectedHostId,
        liveUi?.activeCwd,
        liveUi?.projects,
        liveUi?.hostDetail,
        hostId,
    ) {
        collectHostScopedCwds(liveUi, hostId)
    }
    var selectedCwd by remember(hostId, rootEpoch) {
        mutableStateOf(hostCwds.firstOrNull().orEmpty())
    }
    LaunchedEffect(hostCwds) {
        if (selectedCwd.isBlank() || selectedCwd !in hostCwds) {
            selectedCwd = hostCwds.firstOrNull().orEmpty()
        }
    }

    var statusFilter by remember(hostId, rootEpoch) { mutableStateOf<FfiMemoryStatus?>(null) }
    var memories by remember(hostId, rootEpoch) { mutableStateOf<List<FfiProjectMemoryItem>>(emptyList()) }
    var isLoading by remember(hostId, rootEpoch) { mutableStateOf(false) }
    var errorMsg by remember(hostId, rootEpoch) { mutableStateOf<String?>(null) }
    var busyMemoryId by remember(hostId, rootEpoch) { mutableStateOf<String?>(null) }
    var pendingDelete by remember { mutableStateOf<FfiProjectMemoryItem?>(null) }
    var requestSeq by remember(hostId, rootEpoch) { mutableIntStateOf(0) }

    suspend fun loadMemories(showSpinner: Boolean) {
        if (store == null || hostId.isBlank() || selectedCwd.isBlank()) {
            memories = emptyList()
            errorMsg = null
            isLoading = false
            return
        }
        requestSeq += 1
        val mySeq = requestSeq
        if (showSpinner && memories.isEmpty()) {
            isLoading = true
        }
        try {
            when (
                val outcome = store.fetchProjectMemories(
                    hostId = hostId,
                    cwd = selectedCwd,
                    status = statusFilter,
                    limit = 100u,
                )
            ) {
                is OrbitScopedOutcome.Success -> {
                    if (mySeq == requestSeq) {
                        memories = outcome.value
                        errorMsg = null
                    }
                }

                is OrbitScopedOutcome.Failure -> {
                    if (mySeq == requestSeq) {
                        errorMsg = outcome.message
                    }
                }

                OrbitScopedOutcome.Stale -> Unit
            }
        } finally {
            if (mySeq == requestSeq) {
                isLoading = false
            }
        }
    }

    LaunchedEffect(store, hostId, rootEpoch, selectedCwd, statusFilter) {
        loadMemories(showSpinner = true)
    }

    pendingDelete?.let { target ->
        AlertDialog(
            onDismissRequest = { pendingDelete = null },
            containerColor = colors.elevated,
            title = {
                Text(
                    text = stringResource(R.string.w2_settings_memory_delete_title),
                    style = typography.title,
                    color = colors.fgPrimary,
                )
            },
            text = {
                Text(
                    text = stringResource(R.string.w2_settings_memory_delete_msg, target.title),
                    style = typography.subhead,
                    color = colors.fgSecondary,
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        pendingDelete = null
                        val targetCwd = selectedCwd
                        if (store == null || targetCwd.isBlank()) return@TextButton
                        haptics.perform(OrbitHapticTier.WARNING)
                        busyMemoryId = target.id
                        coroutineScope.launch {
                            try {
                                when (
                                    val res = store.deleteProjectMemory(
                                        hostId = hostId,
                                        cwd = targetCwd,
                                        memoryId = target.id,
                                    )
                                ) {
                                    is OrbitScopedOutcome.Success -> {
                                        if (selectedCwd == targetCwd) {
                                            requestSeq += 1
                                            memories = memories.filterNot { it.id == target.id }
                                        }
                                        onShowToast(context.getString(R.string.w2_settings_memory_deleted_toast))
                                    }

                                    is OrbitScopedOutcome.Failure -> {
                                        onShowToast(res.message)
                                    }

                                    OrbitScopedOutcome.Stale -> Unit
                                }
                            } finally {
                                if (busyMemoryId == target.id) {
                                    busyMemoryId = null
                                }
                            }
                        }
                    },
                ) {
                    Text(
                        text = stringResource(R.string.w2_settings_action_delete),
                        color = colors.dangerRemoved,
                        style = typography.subheadSemiBold,
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { pendingDelete = null }) {
                    Text(
                        text = stringResource(R.string.w2_settings_action_cancel),
                        color = colors.fgSecondary,
                    )
                }
            },
        )
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(colors.groupedCanvas),
    ) {
        OrbitSettingsTopBar(
            title = stringResource(R.string.w2_settings_item_memory),
            onBack = onBack,
        )

        OrbitSettingsPullRefreshContainer(
            scopeKey = "memory:$hostId:$rootEpoch:$selectedCwd:${statusFilter?.name.orEmpty()}",
            onRefresh = { loadMemories(showSpinner = false) },
            modifier = Modifier.weight(1f),
        ) {
            LazyColumn(
                modifier = Modifier
                    .fillMaxSize()
                    .navigationBarsPadding(),
                contentPadding = PaddingValues(
                    start = OrbitSpacing.lg,
                    end = OrbitSpacing.lg,
                    top = OrbitSpacing.sm,
                    bottom = OrbitSpacing.xxl,
                ),
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
            ) {
                if (hostId.isBlank() || store == null) {
                    item(key = "memory_no_host") {
                        OrbitSettingsMessageCard(text = stringResource(R.string.w2_settings_no_host_selected))
                    }
                    return@LazyColumn
                }

                if (hostCwds.isEmpty()) {
                    item(key = "memory_no_cwd") {
                        OrbitSettingsMessageCard(text = stringResource(R.string.w2_settings_memory_no_cwd))
                    }
                    return@LazyColumn
                }

                if (hostCwds.size > 1) {
                    item(key = "memory_cwd_selector") {
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .selectableGroup()
                                .horizontalScroll(rememberScrollState()),
                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                        ) {
                            hostCwds.forEach { dir ->
                                ExtensionFilterPill(
                                    label = OrbitFormatters.shortPath(dir),
                                    selected = dir == selectedCwd,
                                    onClick = {
                                        if (dir != selectedCwd) {
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            selectedCwd = dir
                                        }
                                    },
                                )
                            }
                        }
                    }
                }

                item(key = "memory_status_filters") {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .selectableGroup()
                            .horizontalScroll(rememberScrollState()),
                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                    ) {
                        val options: List<Pair<FfiMemoryStatus?, Int>> = listOf(
                            null to R.string.w2_settings_memory_filter_all,
                            FfiMemoryStatus.CONFIRMED to R.string.w2_settings_memory_status_confirmed,
                            FfiMemoryStatus.HYPOTHESIS to R.string.w2_settings_memory_status_hypothesis,
                            FfiMemoryStatus.NEEDS_REVALIDATION to R.string.w2_settings_memory_status_revalidate,
                        )
                        options.forEach { (status, labelRes) ->
                            ExtensionFilterPill(
                                label = stringResource(labelRes),
                                selected = statusFilter == status,
                                onClick = {
                                    if (statusFilter != status) {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        statusFilter = status
                                    }
                                },
                            )
                        }
                    }
                }

                errorMsg?.let { err ->
                    item(key = "memory_error") {
                        OrbitSettingsMessageCard(text = err, isError = true)
                    }
                }

                if (isLoading && memories.isEmpty()) {
                    item(key = "memory_loading") {
                        OrbitSettingsLoadingCard()
                    }
                } else if (memories.isEmpty()) {
                    item(key = "memory_empty") {
                        OrbitSettingsMessageCard(text = stringResource(R.string.w2_settings_memory_empty))
                    }
                } else {
                    item(key = "memory_list_card") {
                        OrbitGroupedInsetCard {
                            memories.forEachIndexed { idx, item ->
                                if (idx > 0) OrbitSettingsCardDivider()
                                ProjectMemoryRow(
                                    item = item,
                                    busy = busyMemoryId == item.id,
                                    onConfirm = {
                                        if (busyMemoryId != null) return@ProjectMemoryRow
                                        val targetCwd = selectedCwd
                                        haptics.perform(OrbitHapticTier.ACTION)
                                        busyMemoryId = item.id
                                        coroutineScope.launch {
                                            try {
                                                when (
                                                    val res = store.confirmProjectMemory(
                                                        hostId = hostId,
                                                        cwd = targetCwd,
                                                        memoryId = item.id,
                                                    )
                                                ) {
                                                    is OrbitScopedOutcome.Success -> {
                                                        val updated = res.value
                                                        if (selectedCwd == targetCwd) {
                                                            requestSeq += 1
                                                            val activeFilter = statusFilter
                                                            memories = if (activeFilter != null && activeFilter != updated.status) {
                                                                memories.filterNot { it.id == updated.id }
                                                            } else {
                                                                memories.map { if (it.id == updated.id) updated else it }
                                                            }
                                                        }
                                                        onShowToast(context.getString(R.string.w2_settings_memory_confirmed_toast))
                                                    }

                                                    is OrbitScopedOutcome.Failure -> {
                                                        onShowToast(res.message)
                                                    }

                                                    OrbitScopedOutcome.Stale -> Unit
                                                }
                                            } finally {
                                                if (busyMemoryId == item.id) {
                                                    busyMemoryId = null
                                                }
                                            }
                                        }
                                    },
                                    onRequestDelete = {
                                        if (busyMemoryId == null) {
                                            pendingDelete = item
                                        }
                                    },
                                )
                            }
                        }
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun ProjectMemoryRow(
    item: FfiProjectMemoryItem,
    busy: Boolean,
    onConfirm: () -> Unit,
    onRequestDelete: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography

    val (statusLabel, statusColor) = when (item.status) {
        FfiMemoryStatus.CONFIRMED ->
            stringResource(R.string.w2_settings_memory_status_confirmed) to colors.directAdded

        FfiMemoryStatus.HYPOTHESIS ->
            stringResource(R.string.w2_settings_memory_status_hypothesis) to colors.warning

        FfiMemoryStatus.NEEDS_REVALIDATION ->
            stringResource(R.string.w2_settings_memory_status_revalidate) to colors.relay
    }

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = OrbitSpacing.lg, vertical = 12.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Text(
                text = item.title,
                style = typography.subheadSemiBold,
                color = colors.fgPrimary,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
            OrbitSettingsBadgePill(label = statusLabel, color = statusColor)
        }

        if (item.content.isNotBlank()) {
            Text(
                text = item.content,
                style = typography.meta,
                color = colors.fgSecondary,
                maxLines = 4,
                overflow = TextOverflow.Ellipsis,
            )
        }

        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        ) {
            FlowRow(
                modifier = Modifier.weight(1f),
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                OrbitSettingsBadgePill(
                    label = memoryCategoryLabel(item.category),
                    color = colors.fgSecondary,
                    backgroundColor = colors.subtleFill,
                )
                item.tags.take(2).forEach { tag ->
                    OrbitSettingsBadgePill(
                        label = "#$tag",
                        color = colors.fgTertiary,
                        backgroundColor = colors.subtleFill,
                    )
                }
            }
            if (busy) {
                CircularProgressIndicator(
                    modifier = Modifier.size(16.dp),
                    strokeWidth = 2.dp,
                    color = colors.primary,
                )
            } else {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                ) {
                    if (item.status != FfiMemoryStatus.CONFIRMED) {
                        OrbitCompactActionPill(
                            onClick = onConfirm,
                            containerColor = colors.successBg,
                            minVisualHeight = 32.dp,
                            horizontalPadding = 10.dp,
                            verticalPadding = 6.dp,
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.Check,
                                contentDescription = null,
                                tint = colors.directAdded,
                                size = 13.dp,
                            )
                            Text(
                                text = stringResource(R.string.w2_settings_action_confirm),
                                style = typography.metaSemiBold,
                                color = colors.directAdded,
                            )
                        }
                    }
                    IconButton(onClick = onRequestDelete) {
                        Box(
                            modifier = Modifier
                                .size(32.dp)
                                .clip(CircleShape)
                                .background(colors.dangerBg, CircleShape),
                            contentAlignment = Alignment.Center,
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.Trash2,
                                contentDescription = stringResource(R.string.w2_settings_action_delete),
                                tint = colors.dangerRemoved,
                                size = 14.dp,
                            )
                        }
                    }
                }
            }
        }
    }
}

private fun memoryCategoryLabel(category: FfiMemoryCategory): String = when (category) {
    FfiMemoryCategory.ARCHITECTURE -> "Architecture"
    FfiMemoryCategory.CONVENTION -> "Convention"
    FfiMemoryCategory.DEBUGGING -> "Debugging"
    FfiMemoryCategory.WORKFLOW -> "Workflow"
    FfiMemoryCategory.DECISION -> "Decision"
    FfiMemoryCategory.PREFERENCE -> "Preference"
}

// ---------------------------------------------------------------------------
// Group 4 — Plugins (WASM Extensions Toggle)
// ---------------------------------------------------------------------------

@Composable
internal fun SettingsPluginsSubpage(
    store: OrbitAndroidStore?,
    hostId: String,
    rootEpoch: Int,
    onShowToast: (String) -> Unit,
    onBack: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val coroutineScope = rememberCoroutineScope()

    var plugins by remember(hostId, rootEpoch) { mutableStateOf<List<FfiInstalledPlugin>>(emptyList()) }
    var isLoading by remember(hostId, rootEpoch) { mutableStateOf(false) }
    var errorMsg by remember(hostId, rootEpoch) { mutableStateOf<String?>(null) }
    var busyPluginId by remember(hostId, rootEpoch) { mutableStateOf<String?>(null) }
    var requestSeq by remember(hostId, rootEpoch) { mutableIntStateOf(0) }

    suspend fun loadPlugins(showSpinner: Boolean) {
        if (store == null || hostId.isBlank()) {
            plugins = emptyList()
            errorMsg = null
            isLoading = false
            return
        }
        requestSeq += 1
        val mySeq = requestSeq
        if (showSpinner && plugins.isEmpty()) {
            isLoading = true
        }
        try {
            when (val outcome = store.fetchPlugins(hostId = hostId)) {
                is OrbitScopedOutcome.Success -> {
                    if (mySeq == requestSeq) {
                        plugins = outcome.value
                        errorMsg = null
                    }
                }

                is OrbitScopedOutcome.Failure -> {
                    if (mySeq == requestSeq) {
                        errorMsg = outcome.message
                    }
                }

                OrbitScopedOutcome.Stale -> Unit
            }
        } finally {
            if (mySeq == requestSeq) {
                isLoading = false
            }
        }
    }

    LaunchedEffect(store, hostId, rootEpoch) {
        loadPlugins(showSpinner = true)
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(colors.groupedCanvas),
    ) {
        OrbitSettingsTopBar(
            title = stringResource(R.string.w2_settings_item_plugins),
            onBack = onBack,
        )

        OrbitSettingsPullRefreshContainer(
            scopeKey = "plugins:$hostId:$rootEpoch",
            onRefresh = { loadPlugins(showSpinner = false) },
            modifier = Modifier.weight(1f),
        ) {
            LazyColumn(
                modifier = Modifier
                    .fillMaxSize()
                    .navigationBarsPadding(),
                contentPadding = PaddingValues(
                    start = OrbitSpacing.lg,
                    end = OrbitSpacing.lg,
                    top = OrbitSpacing.sm,
                    bottom = OrbitSpacing.xxl,
                ),
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
            ) {
                if (hostId.isBlank() || store == null) {
                    item(key = "plugins_no_host") {
                        OrbitSettingsMessageCard(text = stringResource(R.string.w2_settings_no_host_selected))
                    }
                    return@LazyColumn
                }

                errorMsg?.let { err ->
                    item(key = "plugins_error") {
                        OrbitSettingsMessageCard(text = err, isError = true)
                    }
                }

                if (isLoading && plugins.isEmpty()) {
                    item(key = "plugins_loading") {
                        OrbitSettingsLoadingCard()
                    }
                } else if (plugins.isEmpty()) {
                    item(key = "plugins_empty") {
                        OrbitSettingsMessageCard(text = stringResource(R.string.w2_settings_plugins_empty))
                    }
                } else {
                    item(key = "plugins_list_card") {
                        OrbitGroupedInsetCard {
                            plugins.forEachIndexed { idx, plugin ->
                                if (idx > 0) OrbitSettingsCardDivider()
                                val manifest = plugin.manifest
                                val togglePlugin: (Boolean) -> Unit = { nextEnabled ->
                                    if (busyPluginId == null) {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        busyPluginId = manifest.id
                                        coroutineScope.launch {
                                            try {
                                                when (
                                                    val res = store.setPluginEnabled(
                                                        hostId = hostId,
                                                        pluginId = manifest.id,
                                                        enabled = nextEnabled,
                                                    )
                                                ) {
                                                    is OrbitScopedOutcome.Success -> {
                                                        requestSeq += 1
                                                        plugins = plugins.map { entry ->
                                                            if (entry.manifest.id == manifest.id) {
                                                                entry.copy(enabled = nextEnabled)
                                                            } else {
                                                                entry
                                                            }
                                                        }
                                                    }

                                                    is OrbitScopedOutcome.Failure -> {
                                                        onShowToast(res.message)
                                                    }

                                                    OrbitScopedOutcome.Stale -> Unit
                                                }
                                            } finally {
                                                if (busyPluginId == manifest.id) {
                                                    busyPluginId = null
                                                }
                                            }
                                        }
                                    }
                                }
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .heightIn(min = OrbitSpacing.touchTarget)
                                        .toggleable(
                                            value = plugin.enabled,
                                            enabled = busyPluginId == null,
                                            role = Role.Switch,
                                            onValueChange = togglePlugin,
                                        )
                                        .padding(horizontal = OrbitSpacing.lg, vertical = 12.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                                ) {
                                    Column(
                                        modifier = Modifier.weight(1f),
                                        verticalArrangement = Arrangement.spacedBy(4.dp),
                                    ) {
                                        Row(
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                                        ) {
                                            Text(
                                                text = manifest.name,
                                                style = typography.subheadSemiBold,
                                                color = colors.fgPrimary,
                                                maxLines = 1,
                                                overflow = TextOverflow.Ellipsis,
                                                modifier = Modifier.weight(1f, fill = false),
                                            )
                                            OrbitSettingsBadgePill(
                                                label = "v${manifest.version}",
                                                color = colors.fgSecondary,
                                                backgroundColor = colors.subtleFill,
                                            )
                                        }
                                        if (manifest.description.isNotBlank()) {
                                            Text(
                                                text = manifest.description,
                                                style = typography.meta,
                                                color = colors.fgSecondary,
                                                maxLines = 3,
                                                overflow = TextOverflow.Ellipsis,
                                            )
                                        }
                                        Text(
                                            text = stringResource(
                                                R.string.w2_settings_plugins_caps,
                                                manifest.mcpOps.size,
                                                manifest.capabilities.hookEvents.size,
                                            ),
                                            style = typography.code,
                                            color = colors.fgTertiary,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                    }

                                    if (busyPluginId == manifest.id) {
                                        CircularProgressIndicator(
                                            modifier = Modifier.size(20.dp),
                                            strokeWidth = 2.dp,
                                            color = colors.primary,
                                        )
                                    } else {
                                        Switch(
                                            checked = plugin.enabled,
                                            enabled = busyPluginId == null,
                                            onCheckedChange = null,
                                            colors = orbitSettingsSwitchColors(colors),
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

// ---------------------------------------------------------------------------
// Group 4 — OS Sandbox (Read-only)
// ---------------------------------------------------------------------------

@Composable
internal fun SettingsSandboxSubpage(
    store: OrbitAndroidStore?,
    hostId: String,
    rootEpoch: Int,
    onBack: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography

    var policy by remember(hostId, rootEpoch) { mutableStateOf<FfiSandboxPolicy?>(null) }
    var loadedOnce by remember(hostId, rootEpoch) { mutableStateOf(false) }
    var isLoading by remember(hostId, rootEpoch) { mutableStateOf(false) }
    var errorMsg by remember(hostId, rootEpoch) { mutableStateOf<String?>(null) }
    var requestSeq by remember(hostId, rootEpoch) { mutableIntStateOf(0) }

    suspend fun loadSandbox(showSpinner: Boolean) {
        if (store == null || hostId.isBlank()) {
            policy = null
            loadedOnce = true
            errorMsg = null
            isLoading = false
            return
        }
        requestSeq += 1
        val mySeq = requestSeq
        if (showSpinner && !loadedOnce) {
            isLoading = true
        }
        try {
            when (val outcome = store.fetchSandboxConfig(hostId = hostId)) {
                is OrbitScopedOutcome.Success -> {
                    if (mySeq == requestSeq) {
                        policy = outcome.value
                        loadedOnce = true
                        errorMsg = null
                    }
                }

                is OrbitScopedOutcome.Failure -> {
                    if (mySeq == requestSeq) {
                        errorMsg = outcome.message
                        loadedOnce = true
                    }
                }

                OrbitScopedOutcome.Stale -> Unit
            }
        } finally {
            if (mySeq == requestSeq) {
                isLoading = false
            }
        }
    }

    LaunchedEffect(store, hostId, rootEpoch) {
        loadSandbox(showSpinner = true)
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(colors.groupedCanvas),
    ) {
        OrbitSettingsTopBar(
            title = stringResource(R.string.w2_settings_item_sandbox),
            onBack = onBack,
            trailing = {
                OrbitSettingsBadgePill(
                    label = stringResource(R.string.w2_settings_readonly_badge),
                    color = colors.fgSecondary,
                    backgroundColor = colors.subtleFill,
                )
            },
        )

        OrbitSettingsPullRefreshContainer(
            scopeKey = "sandbox:$hostId:$rootEpoch",
            onRefresh = { loadSandbox(showSpinner = false) },
            modifier = Modifier.weight(1f),
        ) {
            LazyColumn(
                modifier = Modifier
                    .fillMaxSize()
                    .navigationBarsPadding(),
                contentPadding = PaddingValues(
                    start = OrbitSpacing.lg,
                    end = OrbitSpacing.lg,
                    top = OrbitSpacing.sm,
                    bottom = OrbitSpacing.xxl,
                ),
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
            ) {
                if (hostId.isBlank() || store == null) {
                    item(key = "sandbox_no_host") {
                        OrbitSettingsMessageCard(text = stringResource(R.string.w2_settings_no_host_selected))
                    }
                    return@LazyColumn
                }

                errorMsg?.let { err ->
                    item(key = "sandbox_error") {
                        OrbitSettingsMessageCard(text = err, isError = true)
                    }
                }

                if (isLoading && !loadedOnce) {
                    item(key = "sandbox_loading") {
                        OrbitSettingsLoadingCard()
                    }
                    return@LazyColumn
                }

                val activePolicy = policy
                if (activePolicy == null) {
                    item(key = "sandbox_default_notice") {
                        OrbitSettingsMessageCard(text = stringResource(R.string.w2_settings_sandbox_default_notice))
                    }
                    return@LazyColumn
                }

                item(key = "sandbox_overview") {
                    val modeLabel = when (activePolicy.mode) {
                        FfiSandboxMode.OFF -> stringResource(R.string.w2_settings_sandbox_mode_off)
                        FfiSandboxMode.WORKSPACE_WRITE -> stringResource(R.string.w2_settings_sandbox_mode_workspace)
                        FfiSandboxMode.STRICT_READ_ONLY -> stringResource(R.string.w2_settings_sandbox_mode_readonly)
                    }
                    val modeColor = when (activePolicy.mode) {
                        FfiSandboxMode.OFF -> colors.warning
                        FfiSandboxMode.WORKSPACE_WRITE -> colors.directAdded
                        FfiSandboxMode.STRICT_READ_ONLY -> colors.info
                    }
                    OrbitGroupedInsetCard {
                        OrbitSettingsKeyValueRow(
                            label = stringResource(R.string.w2_settings_sandbox_mode_label),
                            value = modeLabel,
                            valueColor = modeColor,
                        )
                        OrbitSettingsCardDivider()
                        OrbitSettingsKeyValueRow(
                            label = stringResource(R.string.w2_settings_sandbox_network_label),
                            value = stringResource(
                                if (activePolicy.allowNetwork) {
                                    R.string.w2_settings_state_enabled
                                } else {
                                    R.string.w2_settings_state_off
                                },
                            ),
                            valueColor = if (activePolicy.allowNetwork) colors.directAdded else colors.fgTertiary,
                        )
                    }
                }

                if (activePolicy.writableRoots.isNotEmpty()) {
                    item(key = "sandbox_writable_roots") {
                        SandboxStringListSection(
                            title = stringResource(R.string.w2_settings_sandbox_writable_roots),
                            entries = activePolicy.writableRoots,
                        )
                    }
                }

                if (activePolicy.deniedReadPaths.isNotEmpty()) {
                    item(key = "sandbox_denied_reads") {
                        SandboxStringListSection(
                            title = stringResource(R.string.w2_settings_sandbox_denied_reads),
                            entries = activePolicy.deniedReadPaths,
                        )
                    }
                }

                if (activePolicy.allowedDomains.isNotEmpty()) {
                    item(key = "sandbox_allowed_domains") {
                        SandboxStringListSection(
                            title = stringResource(R.string.w2_settings_sandbox_allowed_domains),
                            entries = activePolicy.allowedDomains,
                        )
                    }
                }

                if (activePolicy.deniedDomains.isNotEmpty()) {
                    item(key = "sandbox_denied_domains") {
                        SandboxStringListSection(
                            title = stringResource(R.string.w2_settings_sandbox_denied_domains),
                            entries = activePolicy.deniedDomains,
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun SandboxStringListSection(
    title: String,
    entries: List<String>,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    Column {
        OrbitGroupedSectionHeader(
            title = title,
            modifier = Modifier.semantics { heading() },
        )
        OrbitGroupedInsetCard {
            entries.forEachIndexed { idx, entry ->
                if (idx > 0) OrbitSettingsCardDivider()
                Text(
                    text = entry,
                    style = typography.code,
                    color = colors.fgPrimary,
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
                )
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Shared Group-4 Scope & Filter Pills
// ---------------------------------------------------------------------------

@Composable
private fun ExtensionScopeChipsRow(
    includeProject: Boolean,
    onSelectIncludeProject: (Boolean) -> Unit,
    hostCwds: List<String>,
    selectedCwd: String,
    onSelectCwd: (String) -> Unit,
) {
    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .selectableGroup()
                .horizontalScroll(rememberScrollState()),
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
        ) {
            ExtensionFilterPill(
                label = stringResource(R.string.w2_settings_ext_scope_project),
                selected = includeProject,
                onClick = { onSelectIncludeProject(true) },
            )
            ExtensionFilterPill(
                label = stringResource(R.string.w2_settings_ext_scope_host),
                selected = !includeProject,
                onClick = { onSelectIncludeProject(false) },
            )
        }
        if (includeProject && hostCwds.size > 1) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .selectableGroup()
                    .horizontalScroll(rememberScrollState()),
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
            ) {
                hostCwds.forEach { dir ->
                    ExtensionFilterPill(
                        label = OrbitFormatters.shortPath(dir),
                        selected = dir == selectedCwd,
                        onClick = { onSelectCwd(dir) },
                    )
                }
            }
        }
    }
}

@Composable
private fun ExtensionFilterPill(
    label: String,
    selected: Boolean,
    onClick: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    OrbitCompactActionPill(
        onClick = onClick,
        selected = selected,
        role = Role.RadioButton,
        containerColor = if (selected) colors.primary else colors.elevated,
        borderColor = if (selected) Color.Transparent else colors.hairline,
        minVisualHeight = 32.dp,
        horizontalPadding = 12.dp,
        verticalPadding = 6.dp,
    ) {
        Text(
            text = label,
            style = typography.metaSemiBold,
            color = if (selected) colors.onPrimary else colors.fgSecondary,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
    }
}
