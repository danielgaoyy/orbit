package dev.orbit.android.ui.sheets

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
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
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
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import dev.orbit.android.R
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.ui.theme.OrbitGroupedInsetCard
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitProviderIcon
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import uniffi.orbit_ffi_uniffi.FfiAgentCard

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
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)

    var searchQuery by remember { mutableStateOf("") }
    var confirmDeleteEntry by remember { mutableStateOf<ArchivedSessionEntry?>(null) }

    val filtered = remember(archivedEntries, searchQuery) {
        val q = searchQuery.trim().lowercase()
        if (q.isEmpty()) {
            archivedEntries
        } else {
            archivedEntries.filter { entry ->
                val ag = entry.agent
                ag.title.lowercase().contains(q) ||
                    ag.cwd.lowercase().contains(q) ||
                    entry.hostName.lowercase().contains(q) ||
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
                Box(
                    modifier = Modifier
                        .size(36.dp)
                        .clip(CircleShape)
                        .background(colors.subtleFill, CircleShape)
                        .clickable {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            onDismiss()
                        },
                    contentAlignment = Alignment.Center,
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.X,
                        contentDescription = stringResource(R.string.nav_close),
                        tint = colors.fgSecondary,
                        size = 16.dp,
                    )
                }
            }

            // Search bar (inset card contrast over groupedCanvas)
            if (archivedEntries.isNotEmpty()) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.xs)
                        .heightIn(min = 42.dp)
                        .clip(CircleShape)
                        .background(colors.elevated, CircleShape)
                        .border(OrbitSpacing.hairline, colors.borderDefault, CircleShape)
                        .padding(horizontal = OrbitSpacing.md),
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
                            modifier = Modifier.fillMaxWidth(),
                        )
                    }
                    if (searchQuery.isNotEmpty()) {
                        Box(
                            modifier = Modifier
                                .size(28.dp)
                                .clip(CircleShape)
                                .clickable { searchQuery = "" },
                            contentAlignment = Alignment.Center,
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.X,
                                contentDescription = stringResource(R.string.wave1_shell_sidebar_clear_search),
                                tint = colors.fgMuted,
                                size = 14.dp,
                            )
                        }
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
                    items(filtered, key = { "${it.hostId}::${it.agent.agentId}" }) { entry ->
                        val agent = entry.agent
                        OrbitGroupedInsetCard {
                            Column(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(
                                        horizontal = OrbitSpacing.md,
                                        vertical = OrbitSpacing.sm + 2.dp,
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
                                        style = typography.subheadMedium.copy(
                                            fontSize = 14.sp,
                                            lineHeight = 19.sp,
                                            fontWeight = FontWeight.Medium,
                                        ),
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
                                    val metaParts = buildList {
                                        val modelClean = agent.model
                                            ?.trim()
                                            ?.takeIf { it.isNotEmpty() && !it.equals("default", ignoreCase = true) }
                                        add(modelClean ?: OrbitFormatters.providerShortLabel(agent.provider))
                                        agent.effort?.let { add(OrbitFormatters.compactEffortLabel(it)) }
                                    }.joinToString(" ")
                                    Text(
                                        text = metaParts,
                                        style = typography.meta.copy(fontSize = 12.sp),
                                        color = colors.fgSecondary,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                    if (showHostBadge && entry.hostName.isNotBlank()) {
                                        Box(
                                            modifier = Modifier
                                                .clip(RoundedCornerShape(4.dp))
                                                .background(colors.subtleFill, RoundedCornerShape(4.dp))
                                                .padding(horizontal = 5.dp, vertical = 1.dp),
                                        ) {
                                            Text(
                                                text = entry.hostName,
                                                style = typography.meta.copy(fontSize = 10.sp),
                                                color = colors.fgSecondary,
                                                maxLines = 1,
                                                overflow = TextOverflow.Ellipsis,
                                            )
                                        }
                                    }
                                    val cwdShort = OrbitFormatters.shortPath(agent.cwd)
                                    if (cwdShort.isNotEmpty()) {
                                        Text(
                                            text = "·",
                                            style = typography.meta,
                                            color = colors.fgMuted,
                                        )
                                        Text(
                                            text = cwdShort,
                                            style = typography.meta.copy(fontSize = 12.sp),
                                            color = colors.fgMuted,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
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
                                        vertical = OrbitSpacing.xs + 2.dp,
                                    ),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                            ) {
                                Spacer(modifier = Modifier.weight(1f))
                                Row(
                                    modifier = Modifier
                                        .height(32.dp)
                                        .clip(CircleShape)
                                        .background(colors.primary, CircleShape)
                                        .clickable {
                                            haptics.perform(OrbitHapticTier.SUCCESS)
                                            onUnarchive(entry.hostId, agent.agentId)
                                            onDismiss()
                                        }
                                        .padding(horizontal = 12.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(5.dp),
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.RotateCcw,
                                        contentDescription = null,
                                        tint = colors.onPrimary,
                                        size = 13.dp,
                                    )
                                    Text(
                                        text = stringResource(R.string.wave1_shell_archived_restore),
                                        style = typography.metaSemiBold,
                                        color = colors.onPrimary,
                                    )
                                }

                                Box(
                                    modifier = Modifier
                                        .size(36.dp)
                                        .clip(CircleShape)
                                        .background(colors.dangerRemoved.copy(alpha = 0.10f), CircleShape)
                                        .clickable {
                                            haptics.perform(OrbitHapticTier.WARNING)
                                            confirmDeleteEntry = entry
                                        },
                                    contentAlignment = Alignment.Center,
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
