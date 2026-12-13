package dev.orbit.android.ui.sheets

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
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
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.IconButton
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
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.ui.shell.OrbitHostLabelInput
import dev.orbit.android.ui.shell.formatCompactHostCardLabel
import dev.orbit.android.ui.shell.formatCompactHostLabel
import dev.orbit.android.ui.shell.resolveDisambiguatedHostLabels
import dev.orbit.android.ui.theme.OrbitGroupedInsetCard
import dev.orbit.android.ui.theme.OrbitGroupedSectionHeader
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
import uniffi.orbit_ffi_uniffi.FfiAgentCard
import uniffi.orbit_ffi_uniffi.FfiHostCard

data class ArchivedSessionEntry(
    val hostId: String,
    val hostName: String,
    val agent: FfiAgentCard,
)

/**
 * Standalone full-screen Archived Sessions page (launched from Sidebar Filter menu or `/archive`).
 * No half-sheet modal drawer — aligned with HarmonyOS `OrbitArchivedSessionsPage` & iOS `.fullScreenCover`.
 */
@Composable
fun ArchivedSessionsPage(
    archivedEntries: List<ArchivedSessionEntry>,
    hosts: List<FfiHostCard>,
    onRestoreInPlace: (hostId: String, agentId: String) -> Unit,
    onRestoreAndOpen: (hostId: String, agentId: String) -> Unit,
    onDeletePermanently: (hostId: String, agentId: String) -> Unit,
    onDeleteBatch: (targets: List<Pair<String, String>>) -> Unit,
    onRefresh: suspend () -> Unit,
    onDismiss: () -> Unit,
) {
    BackHandler(onBack = onDismiss)
    ArchivedSessionsBody(
        archivedEntries = archivedEntries,
        hosts = hosts,
        onRestoreInPlace = onRestoreInPlace,
        onRestoreAndOpen = { hostId, agentId ->
            onRestoreAndOpen(hostId, agentId)
            onDismiss()
        },
        onDeletePermanently = onDeletePermanently,
        onDeleteBatch = onDeleteBatch,
        onRefresh = onRefresh,
        onBack = onDismiss,
        backContentDescription = stringResource(R.string.nav_close),
    )
}

/**
 * Settings Group 2 (`Fleet & Sync`) full-screen pushed subpage for Archived Sessions.
 */
@Composable
internal fun SettingsArchivedSessionsSubpage(
    store: OrbitAndroidStore?,
    liveUi: OrbitUiState?,
    hosts: List<FfiHostCard>,
    onRestoreAndOpenComplete: () -> Unit,
    onBack: () -> Unit,
) {
    val effectiveHosts = liveUi?.hosts ?: hosts
    val hostsById = remember(effectiveHosts) { effectiveHosts.associateBy { it.hostId } }
    val compactHostLabels = remember(effectiveHosts) {
        effectiveHosts.associate { host -> host.hostId to formatCompactHostCardLabel(host, effectiveHosts) }
    }
    val archivedEntries = remember(
        effectiveHosts,
        compactHostLabels,
        liveUi?.hostDetail,
        liveUi?.hostDetailsByHostId,
    ) {
        liveUi?.allArchivedAgents.orEmpty().map { (targetHostId, agent) ->
            ArchivedSessionEntry(
                hostId = targetHostId,
                hostName = hostsById[targetHostId]?.let {
                    compactHostLabels[it.hostId] ?: formatCompactHostCardLabel(it, effectiveHosts)
                } ?: targetHostId,
                agent = agent,
            )
        }
    }

    LaunchedEffect(store) {
        store?.refreshAllHostsCachedDetails()
    }

    ArchivedSessionsBody(
        archivedEntries = archivedEntries,
        hosts = effectiveHosts,
        onRestoreInPlace = { hostId, agentId ->
            store?.unarchiveAgent(agentId, hostId = hostId, openAfterRestore = false)
        },
        onRestoreAndOpen = { hostId, agentId ->
            store?.unarchiveAgent(agentId, hostId = hostId, openAfterRestore = true)
            onRestoreAndOpenComplete()
        },
        onDeletePermanently = { hostId, agentId ->
            store?.deleteAgentPermanently(agentId, hostId = hostId)
        },
        onDeleteBatch = { targets ->
            store?.deleteArchivedAgentsBatch(targets)
        },
        onRefresh = {
            store?.refreshAllHostsForArchived()
        },
        onBack = onBack,
        backContentDescription = stringResource(R.string.w2_settings_back),
    )
}

@Composable
private fun ArchivedSessionsBody(
    archivedEntries: List<ArchivedSessionEntry>,
    hosts: List<FfiHostCard>,
    onRestoreInPlace: (hostId: String, agentId: String) -> Unit,
    onRestoreAndOpen: (hostId: String, agentId: String) -> Unit,
    onDeletePermanently: (hostId: String, agentId: String) -> Unit,
    onDeleteBatch: (targets: List<Pair<String, String>>) -> Unit,
    onRefresh: suspend () -> Unit,
    onBack: () -> Unit,
    backContentDescription: String,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val keyboardController = LocalSoftwareKeyboardController.current
    val searchFocusRequester = remember { FocusRequester() }
    val searchInteraction = remember { MutableInteractionSource() }

    var searchQuery by remember { mutableStateOf("") }
    var selectedHostFilter by remember { mutableStateOf("") }
    var selectedProjectFilter by remember { mutableStateOf("") }
    var confirmDeleteEntry by remember { mutableStateOf<ArchivedSessionEntry?>(null) }
    var confirmBatchTargets by remember { mutableStateOf<List<Pair<String, String>>?>(null) }

    val compactHostLabels = remember(hosts, archivedEntries) {
        if (hosts.isNotEmpty()) {
            hosts.associate { host -> host.hostId to formatCompactHostCardLabel(host, hosts) }
        } else {
            resolveDisambiguatedHostLabels(
                archivedEntries.map { entry ->
                    OrbitHostLabelInput(hostId = entry.hostId, displayName = entry.hostName)
                },
            )
        }
    }
    val hostsById = remember(hosts) { hosts.associateBy { it.hostId } }
    val validHostIds = remember(hosts) { hosts.mapTo(HashSet()) { it.hostId } }

    val entryById = remember(archivedEntries) {
        val map = LinkedHashMap<String, ArchivedSessionEntry>(archivedEntries.size)
        for (entry in archivedEntries) {
            val key = "${entry.hostId}::${entry.agent.agentId}"
            if (key !in map) {
                map[key] = entry
            }
        }
        map
    }

    val projection = remember(
        archivedEntries,
        compactHostLabels,
        hostsById,
        validHostIds,
        searchQuery,
        selectedHostFilter,
        selectedProjectFilter,
    ) {
        val inputs = archivedEntries.map { entry ->
            val ag = entry.agent
            val hostCard = hostsById[entry.hostId]
            val tsRaw = ag.archivedAtRfc3339?.takeIf { it.isNotBlank() } ?: ag.updatedAtRfc3339
            ArchivedSessionProjectionInput(
                id = "${entry.hostId}::${ag.agentId}",
                hostId = entry.hostId,
                hostCompactLabel = compactHostLabels[entry.hostId].orEmpty(),
                hostDisplayName = hostCard?.displayName ?: entry.hostName,
                hostname = hostCard?.hostname.orEmpty(),
                agentId = ag.agentId,
                title = ag.title,
                cwd = ag.cwd,
                handle = ag.handle,
                model = ag.model,
                providerLabel = OrbitFormatters.providerLabel(ag.provider),
                timestampMs = OrbitFormatters.parseRfc3339EpochMs(tsRaw),
            )
        }
        projectArchivedSessions(
            items = inputs,
            query = searchQuery,
            hostFilterId = selectedHostFilter,
            projectFilter = selectedProjectFilter,
            validHostIds = validHostIds.takeIf { it.isNotEmpty() },
        )
    }

    val hasActiveFilter = searchQuery.trim().isNotEmpty() ||
        projection.effectiveHostFilterId.isNotEmpty() ||
        projection.effectiveProjectFilter.isNotEmpty()
    val showHostMeta = hosts.size > 1 && projection.effectiveHostFilterId.isEmpty()
    val avatars = remember(projection.filteredIds) {
        if (projection.filteredIds.isEmpty()) emptyMap() else assignOrbitSubagentAvatars(projection.filteredIds)
    }

    confirmDeleteEntry?.let { entry ->
        val agent = entry.agent
        val displayTitle = agent.title.trim().ifEmpty {
            stringResource(R.string.wave1_shell_untitled_session)
        }
        AlertDialog(
            onDismissRequest = { confirmDeleteEntry = null },
            containerColor = colors.surfaceOverlay,
            titleContentColor = colors.fgPrimary,
            textContentColor = colors.fgSecondary,
            title = {
                Text(
                    text = stringResource(R.string.wave1_shell_archived_delete_title),
                    style = typography.title,
                )
            },
            text = {
                Text(
                    text = stringResource(R.string.wave1_shell_archived_delete_body, displayTitle),
                    style = typography.subhead,
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        haptics.perform(OrbitHapticTier.WARNING)
                        onDeletePermanently(entry.hostId, agent.agentId)
                        confirmDeleteEntry = null
                    },
                ) {
                    Text(
                        text = stringResource(R.string.wave1_shell_archived_delete_forever),
                        color = colors.dangerRemoved,
                        style = typography.subheadSemiBold,
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { confirmDeleteEntry = null }) {
                    Text(
                        text = stringResource(R.string.nav_cancel),
                        color = colors.fgSecondary,
                        style = typography.subheadMedium,
                    )
                }
            },
        )
    }

    confirmBatchTargets?.let { targets ->
        val isSubset = targets.size < projection.totalCount
        AlertDialog(
            onDismissRequest = { confirmBatchTargets = null },
            containerColor = colors.surfaceOverlay,
            titleContentColor = colors.fgPrimary,
            textContentColor = colors.fgSecondary,
            title = {
                Text(
                    text = if (isSubset) {
                        stringResource(R.string.w2_archived_delete_filtered_confirm_title, targets.size)
                    } else {
                        stringResource(R.string.w2_archived_empty_confirm_title)
                    },
                    style = typography.title,
                )
            },
            text = {
                Text(
                    text = stringResource(R.string.w2_archived_batch_confirm_body, targets.size),
                    style = typography.subhead,
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        haptics.perform(OrbitHapticTier.WARNING)
                        onDeleteBatch(targets)
                        confirmBatchTargets = null
                    },
                ) {
                    Text(
                        text = if (isSubset) {
                            stringResource(R.string.w2_archived_delete_filtered_action, targets.size)
                        } else {
                            stringResource(R.string.w2_archived_empty_action)
                        },
                        color = colors.dangerRemoved,
                        style = typography.subheadSemiBold,
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { confirmBatchTargets = null }) {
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
        modifier = Modifier
            .fillMaxSize()
            .background(colors.groupedCanvas)
            .imePadding()
            .navigationBarsPadding(),
    ) {
        OrbitSettingsTopBar(
            title = stringResource(R.string.nav_archived),
            onBack = {
                keyboardController?.hide()
                onBack()
            },
            backContentDescription = backContentDescription,
        )

        OrbitSettingsPullRefreshContainer(
            scopeKey = "archived::${projection.effectiveHostFilterId}",
            onRefresh = onRefresh,
            modifier = Modifier.weight(1f),
        ) {
            Box(
                modifier = Modifier.fillMaxSize(),
                contentAlignment = Alignment.TopCenter,
            ) {
                LazyColumn(
                    modifier = Modifier
                        .fillMaxSize()
                        .widthIn(max = 740.dp),
                    contentPadding = PaddingValues(
                        start = OrbitSpacing.lg,
                        end = OrbitSpacing.lg,
                        top = OrbitSpacing.xs,
                        bottom = OrbitSpacing.xl,
                    ),
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                ) {
                    // Search bar
                    if (projection.totalCount > 0 || searchQuery.isNotEmpty()) {
                        item(key = "archived_search") {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = OrbitSpacing.touchTarget)
                                    .clip(CircleShape)
                                    .background(colors.elevated, CircleShape)
                                    .border(OrbitSpacing.hairline, colors.borderDefault, CircleShape)
                                    .clickable(
                                        interactionSource = searchInteraction,
                                        indication = null,
                                    ) {
                                        searchFocusRequester.requestFocus()
                                    }
                                    .padding(start = OrbitSpacing.md, end = OrbitSpacing.xs),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                            ) {
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.Search,
                                    contentDescription = null,
                                    tint = colors.fgMuted,
                                    size = 16.dp,
                                )
                                Box(
                                    modifier = Modifier
                                        .weight(1f)
                                        .padding(vertical = 8.dp),
                                    contentAlignment = Alignment.CenterStart,
                                ) {
                                    if (searchQuery.isEmpty()) {
                                        Text(
                                            text = stringResource(R.string.wave1_shell_archived_search_placeholder),
                                            style = typography.subhead,
                                            color = colors.fgMuted,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                    }
                                    BasicTextField(
                                        value = searchQuery,
                                        onValueChange = { searchQuery = it },
                                        singleLine = true,
                                        textStyle = typography.subhead.copy(color = colors.fgPrimary),
                                        cursorBrush = SolidColor(colors.primary),
                                        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
                                        keyboardActions = KeyboardActions(
                                            onSearch = { keyboardController?.hide() },
                                        ),
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .focusRequester(searchFocusRequester),
                                    )
                                }
                                if (searchQuery.isNotEmpty()) {
                                    IconButton(
                                        onClick = {
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            searchQuery = ""
                                        },
                                        modifier = Modifier.size(40.dp),
                                    ) {
                                        OrbitLucideIcon(
                                            iconRes = OrbitLucideIcons.X,
                                            contentDescription = stringResource(R.string.wave1_shell_sidebar_clear_search),
                                            tint = colors.fgMuted,
                                            size = 14.dp,
                                        )
                                    }
                                } else {
                                    Spacer(modifier = Modifier.size(OrbitSpacing.sm))
                                }
                            }
                        }
                    }

                    // Multi-host filter chips
                    if (hosts.size > 1 && projection.totalCount > 0) {
                        item(key = "archived_host_chips") {
                            ArchivedFilterChipStrip(
                                allLabel = stringResource(R.string.w2_archived_filter_all_hosts),
                                selectedKey = projection.effectiveHostFilterId,
                                options = hosts.map { host ->
                                    host.hostId to (compactHostLabels[host.hostId] ?: host.displayName)
                                },
                                onSelect = { nextHost ->
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    selectedHostFilter = nextHost
                                    selectedProjectFilter = ""
                                },
                            )
                        }
                    }

                    // Project filter chips
                    if (projection.projectOptions.size > 1 && projection.totalCount > 0) {
                        item(key = "archived_project_chips") {
                            ArchivedFilterChipStrip(
                                allLabel = stringResource(R.string.w2_archived_filter_all_projects),
                                selectedKey = projection.effectiveProjectFilter,
                                options = projection.projectOptions.map { folder -> folder to folder },
                                onSelect = { nextProject ->
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    selectedProjectFilter = nextProject
                                },
                            )
                        }
                    }

                    // Summary & batch delete action bar
                    if (projection.filteredCount > 0) {
                        item(key = "archived_summary_bar") {
                            val isSubset = projection.filteredCount < projection.totalCount
                            val countText = if (isSubset) {
                                stringResource(
                                    R.string.w2_archived_filtered_count,
                                    projection.filteredCount,
                                    projection.totalCount,
                                )
                            } else {
                                stringResource(
                                    R.string.wave1_shell_archived_subtitle_count,
                                    projection.filteredCount,
                                )
                            }
                            val actionLabel = if (isSubset) {
                                stringResource(R.string.w2_archived_delete_filtered_action, projection.filteredCount)
                            } else {
                                stringResource(R.string.w2_archived_empty_action)
                            }
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(horizontal = OrbitSpacing.xs),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                            ) {
                                Text(
                                    text = countText,
                                    style = typography.metaMedium.copy(fontFeatureSettings = "tnum"),
                                    color = colors.fgMuted,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                    modifier = Modifier.weight(1f),
                                )
                                Row(
                                    modifier = Modifier
                                        .clip(CircleShape)
                                        .background(colors.dangerBg, CircleShape)
                                        .clickable(role = Role.Button) {
                                            haptics.perform(OrbitHapticTier.WARNING)
                                            val targets = projection.filteredIds.mapNotNull { rowId ->
                                                entryById[rowId]?.let { it.hostId to it.agent.agentId }
                                            }
                                            if (targets.isNotEmpty()) {
                                                confirmBatchTargets = targets
                                            }
                                        }
                                        .padding(horizontal = OrbitSpacing.md, vertical = 6.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(5.dp),
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.Trash2,
                                        contentDescription = null,
                                        tint = colors.dangerRemoved,
                                        size = 13.dp,
                                    )
                                    Text(
                                        text = actionLabel,
                                        style = typography.metaSemiBold,
                                        color = colors.dangerRemoved,
                                        maxLines = 1,
                                    )
                                }
                            }
                        }
                    }

                    // Time-bucketed sections or Empty state
                    if (projection.sections.isEmpty()) {
                        item(key = "archived_empty") {
                            OrbitGroupedInsetCard(
                                modifier = Modifier.padding(top = OrbitSpacing.md),
                                contentPadding = PaddingValues(OrbitSpacing.xl),
                            ) {
                                Column(
                                    modifier = Modifier.fillMaxWidth(),
                                    horizontalAlignment = Alignment.CenterHorizontally,
                                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.Archive,
                                        contentDescription = null,
                                        tint = colors.fgMuted,
                                        size = 26.dp,
                                    )
                                    Text(
                                        text = stringResource(
                                            if (hasActiveFilter) {
                                                R.string.wave1_shell_archived_no_matches
                                            } else {
                                                R.string.wave1_shell_archived_empty_title
                                            },
                                        ),
                                        style = typography.subheadSemiBold,
                                        color = colors.fgPrimary,
                                        textAlign = TextAlign.Center,
                                    )
                                    if (!hasActiveFilter) {
                                        Text(
                                            text = stringResource(R.string.wave1_shell_archived_empty_hint),
                                            style = typography.meta,
                                            color = colors.fgMuted,
                                            textAlign = TextAlign.Center,
                                        )
                                    } else {
                                        Row(
                                            modifier = Modifier
                                                .padding(top = OrbitSpacing.xs)
                                                .clip(CircleShape)
                                                .background(colors.subtleFill, CircleShape)
                                                .clickable(role = Role.Button) {
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                    searchQuery = ""
                                                    selectedHostFilter = ""
                                                    selectedProjectFilter = ""
                                                }
                                                .padding(horizontal = OrbitSpacing.md, vertical = 8.dp),
                                            verticalAlignment = Alignment.CenterVertically,
                                        ) {
                                            Text(
                                                text = stringResource(R.string.w2_archived_clear_filters),
                                                style = typography.metaSemiBold,
                                                color = colors.primary,
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        items(
                            items = projection.sections,
                            key = { "bucket_${it.bucket.name}" },
                            contentType = { "archived_bucket" },
                        ) { section ->
                            val sectionTitle = when (section.bucket) {
                                ArchivedTimeBucket.TODAY -> stringResource(R.string.w2_archived_bucket_today)
                                ArchivedTimeBucket.THIS_WEEK -> stringResource(R.string.w2_archived_bucket_this_week)
                                ArchivedTimeBucket.EARLIER -> stringResource(R.string.w2_archived_bucket_earlier)
                            }
                            Column(
                                modifier = Modifier.padding(top = OrbitSpacing.xs),
                                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                            ) {
                                OrbitGroupedSectionHeader(
                                    title = sectionTitle,
                                    modifier = Modifier.semantics { heading() },
                                    trailing = {
                                        Text(
                                            text = section.ids.size.toString(),
                                            style = typography.metaSemiBold.copy(fontFeatureSettings = "tnum"),
                                            color = colors.fgMuted,
                                            maxLines = 1,
                                        )
                                    },
                                )
                                OrbitGroupedInsetCard {
                                    section.ids.forEachIndexed { idx, rowId ->
                                        val entry = entryById[rowId] ?: return@forEachIndexed
                                        if (idx > 0) {
                                            OrbitSettingsInsetDivider(startPaddingDp = 54)
                                        }
                                        val compactHost = compactHostLabels[entry.hostId]
                                            ?.takeIf { it.isNotBlank() }
                                            ?: formatCompactHostLabel(entry.hostName)
                                        ArchivedSessionRow(
                                            entry = entry,
                                            compactHostLabel = compactHost,
                                            showHostMeta = showHostMeta,
                                            avatar = avatars[rowId],
                                            onTapOpen = {
                                                keyboardController?.hide()
                                                haptics.perform(OrbitHapticTier.SUCCESS)
                                                onRestoreAndOpen(entry.hostId, entry.agent.agentId)
                                            },
                                            onRestoreInPlace = {
                                                haptics.perform(OrbitHapticTier.SUCCESS)
                                                onRestoreInPlace(entry.hostId, entry.agent.agentId)
                                            },
                                            onRequestDelete = {
                                                haptics.perform(OrbitHapticTier.WARNING)
                                                confirmDeleteEntry = entry
                                            },
                                        )
                                    }
                                }
                            }
                        }
                    }

                    item(key = "archived_bottom_spacer") {
                        Spacer(modifier = Modifier.height(OrbitSpacing.md))
                    }
                }
            }
        }
    }
}

@Composable
private fun ArchivedFilterChipStrip(
    allLabel: String,
    selectedKey: String,
    options: List<Pair<String, String>>,
    onSelect: (String) -> Unit,
) {
    LazyRow(
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
        contentPadding = PaddingValues(vertical = 2.dp),
    ) {
        item(key = "chip_all") {
            ArchivedFilterChip(
                label = allLabel,
                selected = selectedKey.isEmpty(),
                onClick = { onSelect("") },
            )
        }
        items(
            items = options,
            key = { "chip_${it.first}" },
        ) { (key, label) ->
            ArchivedFilterChip(
                label = label,
                selected = selectedKey == key,
                onClick = { onSelect(key) },
            )
        }
    }
}

@Composable
private fun ArchivedFilterChip(
    label: String,
    selected: Boolean,
    onClick: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    Box(
        modifier = Modifier
            .heightIn(min = 32.dp)
            .clip(CircleShape)
            .background(if (selected) colors.primary else colors.elevated, CircleShape)
            .border(
                width = OrbitSpacing.hairline,
                color = if (selected) Color.Transparent else colors.hairline,
                shape = CircleShape,
            )
            .clickable(role = Role.Tab, onClick = onClick)
            .semantics { this.selected = selected }
            .padding(horizontal = OrbitSpacing.md, vertical = 6.dp),
        contentAlignment = Alignment.Center,
    ) {
        Text(
            text = label,
            style = if (selected) typography.metaSemiBold else typography.metaMedium,
            color = if (selected) colors.onPrimary else colors.fgSecondary,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

@Composable
private fun ArchivedSessionRow(
    entry: ArchivedSessionEntry,
    compactHostLabel: String,
    showHostMeta: Boolean,
    avatar: OrbitSubagentAvatarAsset?,
    onTapOpen: () -> Unit,
    onRestoreInPlace: () -> Unit,
    onRequestDelete: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val agent = entry.agent

    val displayTitle = agent.title.trim().ifEmpty {
        OrbitFormatters.providerLabel(agent.provider)
    }
    val metaParts = remember(agent.model, agent.provider, agent.effort) {
        buildList {
            val modelClean = agent.model
                ?.trim()
                ?.takeIf { it.isNotEmpty() && !it.equals("default", ignoreCase = true) }
            add(modelClean ?: OrbitFormatters.providerShortLabel(agent.provider))
            agent.effort?.let { add(OrbitFormatters.compactEffortLabel(it)) }
        }.joinToString(" ")
    }
    val cwdShort = remember(agent.cwd) { OrbitFormatters.shortPath(agent.cwd) }
    val timeLabel = remember(agent.archivedAtRfc3339, agent.updatedAtRfc3339) {
        OrbitFormatters.compactRelativeTime(
            agent.archivedAtRfc3339 ?: agent.updatedAtRfc3339,
        )
    }
    val openHint = stringResource(R.string.w2_archived_restore_open_a11y)

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = 60.dp)
            .clickable(role = Role.Button, onClickLabel = openHint, onClick = onTapOpen)
            .padding(
                start = OrbitSpacing.md,
                end = OrbitSpacing.sm,
                top = 10.dp,
                bottom = 10.dp,
            ),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
    ) {
        OrbitSubagentAvatar(
            seed = agent.agentId,
            size = 28.dp,
            assetOverride = avatar,
        )

        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(3.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
            ) {
                Text(
                    text = displayTitle,
                    style = typography.subheadMedium,
                    color = colors.fgPrimary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                if (timeLabel.isNotEmpty()) {
                    Text(
                        text = timeLabel,
                        style = typography.meta.copy(fontFeatureSettings = "tnum"),
                        color = colors.fgMuted,
                        maxLines = 1,
                    )
                }
            }

            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(5.dp),
            ) {
                OrbitProviderIcon(
                    provider = agent.provider,
                    size = 11.dp,
                )
                Text(
                    text = metaParts,
                    style = typography.meta,
                    color = colors.fgSecondary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                if (showHostMeta && compactHostLabel.isNotBlank()) {
                    Box(
                        modifier = Modifier
                            .widthIn(max = 110.dp)
                            .clip(RoundedCornerShape(4.dp))
                            .background(colors.subtleFill, RoundedCornerShape(4.dp))
                            .padding(horizontal = 5.dp, vertical = 1.dp),
                    ) {
                        Text(
                            text = compactHostLabel,
                            style = typography.metaMedium,
                            color = colors.fgSecondary,
                            maxLines = 1,
                            overflow = TextOverflow.MiddleEllipsis,
                        )
                    }
                }
                if (cwdShort.isNotEmpty()) {
                    Text(
                        text = "·",
                        style = typography.meta,
                        color = colors.fgMuted,
                    )
                    Text(
                        text = cwdShort,
                        style = typography.meta,
                        color = colors.fgMuted,
                        maxLines = 1,
                        overflow = TextOverflow.MiddleEllipsis,
                        modifier = Modifier.weight(1f, fill = false),
                    )
                }
            }
        }

        // Trailing in-place Restore capsule
        Box(
            modifier = Modifier
                .heightIn(min = 32.dp)
                .clip(CircleShape)
                .background(colors.subtleFill, CircleShape)
                .clickable(role = Role.Button, onClick = onRestoreInPlace)
                .padding(horizontal = 12.dp, vertical = 6.dp),
            contentAlignment = Alignment.Center,
        ) {
            Text(
                text = stringResource(R.string.wave1_shell_archived_restore),
                style = typography.metaSemiBold,
                color = colors.primary,
                maxLines = 1,
            )
        }

        // Trailing permanent delete button
        val deleteA11y = stringResource(R.string.nav_delete)
        Box(
            modifier = Modifier
                .size(36.dp)
                .clip(CircleShape)
                .clickable(role = Role.Button, onClick = onRequestDelete)
                .semantics { contentDescription = deleteA11y },
            contentAlignment = Alignment.Center,
        ) {
            OrbitLucideIcon(
                iconRes = OrbitLucideIcons.Trash2,
                contentDescription = null,
                tint = colors.fgMuted,
                size = 15.dp,
            )
        }
    }
}
