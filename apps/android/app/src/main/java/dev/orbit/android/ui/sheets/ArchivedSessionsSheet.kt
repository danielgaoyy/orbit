package dev.orbit.android.ui.sheets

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
import androidx.compose.foundation.layout.fillMaxHeight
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
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.orbit.android.R
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.ui.shell.OrbitHostLabelInput
import dev.orbit.android.ui.shell.formatCompactHostCardLabel
import dev.orbit.android.ui.shell.formatCompactHostLabel
import dev.orbit.android.ui.shell.resolveDisambiguatedHostLabels
import dev.orbit.android.ui.theme.OrbitGroupedInsetCard
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitProviderIcon
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import uniffi.orbit_ffi_uniffi.FfiAgentCard
import uniffi.orbit_ffi_uniffi.FfiHostCard

data class ArchivedSessionEntry(
    val hostId: String,
    val hostName: String,
    val agent: FfiAgentCard,
)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ArchivedSessionsSheet(
    archivedEntries: List<ArchivedSessionEntry>,
    showHostBadge: Boolean,
    onUnarchive: (hostId: String, agentId: String) -> Unit,
    onDeletePermanently: (hostId: String, agentId: String) -> Unit,
    onDismiss: () -> Unit,
    hosts: List<FfiHostCard> = emptyList(),
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val keyboardController = LocalSoftwareKeyboardController.current
    val searchFocusRequester = remember { FocusRequester() }
    val searchInteraction = remember { MutableInteractionSource() }
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)

    var searchQuery by remember { mutableStateOf("") }
    var confirmDeleteEntry by remember { mutableStateOf<ArchivedSessionEntry?>(null) }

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

    val filtered = remember(archivedEntries, compactHostLabels, searchQuery) {
        val unique = archivedEntries.distinctBy { "${it.hostId}::${it.agent.agentId}" }
        val q = searchQuery.trim().lowercase()
        if (q.isEmpty()) {
            unique
        } else {
            unique.filter { entry ->
                val ag = entry.agent
                val compactHost = compactHostLabels[entry.hostId].orEmpty()
                ag.title.lowercase().contains(q) ||
                    ag.cwd.lowercase().contains(q) ||
                    entry.hostName.lowercase().contains(q) ||
                    compactHost.lowercase().contains(q) ||
                    OrbitFormatters.providerLabel(ag.provider).lowercase().contains(q) ||
                    (ag.handle?.lowercase()?.contains(q) == true)
            }
        }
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

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = colors.groupedCanvas,
        contentColor = colors.fgPrimary,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .fillMaxHeight(0.92f)
                .imePadding()
                .navigationBarsPadding(),
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = OrbitSpacing.lg)
                    .padding(bottom = OrbitSpacing.sm),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                Column(
                    modifier = Modifier.weight(1f),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    Text(
                        text = stringResource(R.string.nav_archived),
                        style = typography.title,
                        color = colors.fgPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    Text(
                        text = stringResource(
                            R.string.wave1_shell_archived_subtitle_count,
                            archivedEntries.size,
                        ),
                        style = typography.meta,
                        color = colors.fgMuted,
                        maxLines = 1,
                    )
                }
                OrbitSheetCloseButton(onClick = onDismiss)
            }

            // Search bar (inset card contrast over groupedCanvas)
            if (archivedEntries.isNotEmpty()) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.xs)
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
                            onClick = { searchQuery = "" },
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

            Spacer(modifier = Modifier.height(OrbitSpacing.xs))

            if (filtered.isEmpty()) {
                Box(
                    modifier = Modifier
                        .weight(1f)
                        .fillMaxWidth()
                        .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.md),
                    contentAlignment = Alignment.TopCenter,
                ) {
                    OrbitGroupedInsetCard(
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
                                    if (searchQuery.isEmpty()) {
                                        R.string.wave1_shell_archived_empty_title
                                    } else {
                                        R.string.wave1_shell_archived_no_matches
                                    },
                                ),
                                style = typography.subheadSemiBold,
                                color = colors.fgPrimary,
                            )
                            if (searchQuery.isEmpty()) {
                                Text(
                                    text = stringResource(R.string.wave1_shell_archived_empty_hint),
                                    style = typography.meta,
                                    color = colors.fgMuted,
                                    textAlign = TextAlign.Center,
                                )
                            }
                        }
                    }
                }
            } else {
                LazyColumn(
                    modifier = Modifier.weight(1f),
                    contentPadding = PaddingValues(
                        horizontal = OrbitSpacing.lg,
                        vertical = OrbitSpacing.sm,
                    ),
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                ) {
                    items(
                        items = filtered,
                        key = { "${it.hostId}::${it.agent.agentId}" },
                        contentType = { "archived_session" },
                    ) { entry ->
                        val agent = entry.agent
                        val compactHostLabel = compactHostLabels[entry.hostId]
                            ?.takeIf { it.isNotBlank() }
                            ?: formatCompactHostLabel(entry.hostName)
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
                        OrbitGroupedInsetCard {
                            Column(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .semantics(mergeDescendants = true) {}
                                    .padding(
                                        horizontal = OrbitSpacing.md,
                                        vertical = 10.dp,
                                    ),
                                verticalArrangement = Arrangement.spacedBy(3.dp),
                            ) {
                                val timeLabel = remember(agent.archivedAtRfc3339, agent.updatedAtRfc3339) {
                                    OrbitFormatters.compactRelativeTime(
                                        agent.archivedAtRfc3339 ?: agent.updatedAtRfc3339,
                                    )
                                }
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                ) {
                                    Text(
                                        text = agent.title.trim().ifEmpty {
                                            OrbitFormatters.providerLabel(agent.provider)
                                        },
                                        style = typography.subheadMedium,
                                        color = colors.fgPrimary,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                        modifier = Modifier.weight(1f),
                                    )
                                    if (timeLabel.isNotEmpty()) {
                                        Text(
                                            text = timeLabel,
                                            style = typography.meta,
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
                                    if (showHostBadge && compactHostLabel.isNotBlank()) {
                                        Box(
                                            modifier = Modifier
                                                .widthIn(max = 120.dp)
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

                            HorizontalDivider(
                                thickness = OrbitSpacing.hairline,
                                color = colors.hairline,
                            )

                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(
                                        horizontal = OrbitSpacing.md,
                                        vertical = OrbitSpacing.xs,
                                    ),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                            ) {
                                Spacer(modifier = Modifier.weight(1f))
                                Button(
                                    onClick = {
                                        haptics.perform(OrbitHapticTier.SUCCESS)
                                        onUnarchive(entry.hostId, agent.agentId)
                                        onDismiss()
                                    },
                                    shape = CircleShape,
                                    colors = ButtonDefaults.buttonColors(
                                        containerColor = colors.primary,
                                        contentColor = colors.onPrimary,
                                    ),
                                    contentPadding = PaddingValues(horizontal = 14.dp, vertical = 8.dp),
                                    modifier = Modifier.heightIn(min = 40.dp),
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.RotateCcw,
                                        contentDescription = null,
                                        tint = colors.onPrimary,
                                        size = 13.dp,
                                    )
                                    Spacer(modifier = Modifier.size(6.dp))
                                    Text(
                                        text = stringResource(R.string.wave1_shell_archived_restore),
                                        style = typography.metaSemiBold,
                                        color = colors.onPrimary,
                                        maxLines = 1,
                                    )
                                }

                                FilledTonalIconButton(
                                    onClick = {
                                        haptics.perform(OrbitHapticTier.WARNING)
                                        confirmDeleteEntry = entry
                                    },
                                    shape = CircleShape,
                                    colors = IconButtonDefaults.filledTonalIconButtonColors(
                                        containerColor = colors.dangerBg,
                                        contentColor = colors.dangerRemoved,
                                    ),
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.Trash2,
                                        contentDescription = stringResource(R.string.nav_delete),
                                        tint = colors.dangerRemoved,
                                        size = 15.dp,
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
